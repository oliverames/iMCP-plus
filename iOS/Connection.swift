import CryptoKit
import Foundation
import Network
import OSLog
import os
import Security
import UIKit

/// What the phone keeps after pairing: its device ID and key, and which Mac it paired with.
struct PhoneCredentials: Codable, Equatable, Sendable {
    var device: String
    var key: Data
    /// The Mac's Bonjour service name.
    var service: String
    var tailnetHost: String?
    var tailnetPort: UInt16?
    var funnelURL: String?
    var cloudflareURL: String?
    /// What the Mac last told this phone to use. Once present, it decides the routes and their order,
    /// and the baked-in bootstrap above is never consulted again.
    var configuration: MobileConfiguration?

    private static let account = "pairing"
    private static let keychainService = "co.dododo.iMCP.iOS"

    /// The pairing as last read or saved, for a Keychain read that fails while one exists.
    private static let lastLoaded = OSAllocatedUnfairLock<PhoneCredentials?>(initialState: nil)

    static func load() -> PhoneCredentials? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecSuccess, let data = result as? Data,
            let stored = try? JSONDecoder().decode(PhoneCredentials.self, from: data)
        {
            lastLoaded.withLock { $0 = stored }
            return stored
        }
        // Only a phone with no saved pairing uses the built-in one. A read that fails for another
        // reason, such as the Keychain being unavailable for a moment, must not swap in a different
        // device: the Mac refuses it as unpaired.
        guard status == errSecItemNotFound else {
            Logger(subsystem: "co.dododo.iMCP.iOS", category: "pairing").error(
                "Couldn't read the pairing from the Keychain (\(status, privacy: .public))"
            )
            return lastLoaded.withLock { $0 }
        }
        // Only `delete()` forgets a pairing this process has held, so a missing item here means
        // another one was removed outside the app: keep using the pairing already in hand.
        if let held = lastLoaded.withLock({ $0 }) { return held }
        guard !MobileAppGroup.defaults.bool(forKey: DevBootstrap.iosUnpairedDefaultsKey),
            DevBootstrap.isConfigured,
            let keyData = DevBootstrap.deviceKeyData
        else {
            return nil
        }
        return PhoneCredentials(
            device: DevBootstrap.deviceID,
            key: keyData,
            service: DevBootstrap.macBonjourService,
            tailnetHost: DevBootstrap.tailnetHost,
            tailnetPort: DevBootstrap.tailnetMobilePort,
            funnelURL: DevBootstrap.funnelMobileURL,
            cloudflareURL: DevBootstrap.cloudflareMobileURL
        )
    }

    /// Updates the saved pairing in place, so a read at the same moment never finds it missing:
    /// a phone that found none would dial as the built-in device, which the Mac refuses as unpaired.
    func save() throws {
        let data = try JSONEncoder().encode(self)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecAttrAccount as String: Self.account,
        ]
        // Background delivery can run while the phone is locked after its first unlock.
        let attributes: [String: Any] = [
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: data,
        ]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw MobileError("The Keychain refused the pairing (\(status)).")
        }
        Self.lastLoaded.withLock { $0 = self }
    }

    static func delete() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        lastLoaded.withLock { $0 = nil }
    }

    var macName: String {
        if let name = configuration?.macName, !name.isEmpty { return name }
        return service.hasPrefix("iMCP on ") ? String(service.dropFirst("iMCP on ".count)) : service
    }

    var endpoint: NWEndpoint {
        .service(name: service, type: MobileLink.serviceType, domain: "local.", interface: nil)
    }

    private var routes: MobilePhoneRoutes {
        get {
            MobilePhoneRoutes(
                service: service,
                tailnetHost: tailnetHost,
                tailnetPort: tailnetPort,
                funnelURL: funnelURL,
                cloudflareURL: cloudflareURL,
                configuration: configuration
            )
        }
        set {
            service = newValue.service
            tailnetHost = newValue.tailnetHost
            tailnetPort = newValue.tailnetPort
            funnelURL = newValue.funnelURL
            cloudflareURL = newValue.cloudflareURL
            configuration = newValue.configuration
        }
    }

    /// The endpoints to try for `mode`, in order. The Mac's configuration decides once the phone has one;
    /// until then the addresses from pairing or the bootstrap are used.
    func candidates(for mode: MobileTransportMode) -> [MobileTransportCandidate] {
        routes.candidates(for: mode)
    }

    /// Follows `configuration` if it is newer than the one this phone holds, or returns nil.
    func applying(_ configuration: MobileConfiguration) -> PhoneCredentials? {
        guard let updated = routes.applying(configuration) else { return nil }
        var copy = self
        copy.routes = updated
        return copy
    }

    /// Takes what the Mac says in its welcome.
    func updating(from welcome: MobileWelcome) -> PhoneCredentials {
        var copy = self
        copy.routes = routes.updating(from: welcome)
        return copy
    }
}

/// Keeps the device connected to the paired Mac and serves the mobile tools on that connection.
///
/// The phone dials the Mac, because iOS suspends apps and can't accept connections reliably.
/// While the app is open, it reconnects whenever the connection drops.
/// When iOS wakes the app in the background, it connects once,
/// waits until the Mac has pulled the queued changes, and disconnects.
@MainActor
final class PhoneConnection: ObservableObject {
    static let shared = PhoneConnection()

    enum Phase: Equatable {
        case unpaired
        case searching
        case connected
        case failed(String)
        /// A Mac answered and has no pairing for this device. It stays until a connection succeeds.
        case refused(String)
    }

    private static let transportModeDefaultsKey = "mobile.transportMode"

    @Published private(set) var phase: Phase = .unpaired
    @Published private(set) var credentials: PhoneCredentials? = PhoneCredentials.load()
    @Published private(set) var queuedBatches = 0
    @Published private(set) var activeTransport: MobileTransportMode?
    @Published private(set) var transportMode: MobileTransportMode
    /// The Mac this device is currently connected to (may differ from the paired Mac during hub failover).
    @Published private(set) var connectedMacName: String?
    @Published private(set) var connectedMacID: String?
    @Published private(set) var connectedActivityHistoryEnabled: Bool?

    private let log = Logger(subsystem: "co.dododo.iMCP.iOS", category: "connection")
    private var loop: Task<Void, Never>?
    private var channel: (any MobileTransportChannel)?
    /// Watches for the network changing under an open connection, while the app is open.
    private var pathMonitor: NWPathMonitor?
    private var networkWatch = MobileNetworkWatch()
    /// Whether the current network path has Wi-Fi or wired Ethernet (Bonjour only works on local interfaces).
    private var hasLocalInterface: Bool?
    private var leftForeground: ContinuousClock.Instant?

    /// The Mac this device is currently talking to, or the paired Mac when disconnected.
    var displayMacName: String {
        if phase == .connected, let name = connectedMacName, !name.isEmpty { return name }
        return credentials?.macName ?? "Your Mac"
    }

    /// True when connected through the hub to another of the owner's Macs instead of the originally paired Mac.
    var isConnectedToAlternateMac: Bool {
        guard phase == .connected, let current = credentials else { return false }
        if let connectedMacID, let pairedMacID = current.configuration?.mac {
            return connectedMacID != pairedMacID
        }
        if let connectedMacName, !connectedMacName.isEmpty {
            return connectedMacName != current.macName
        }
        return false
    }

    private init() {
        // The phone always connects automatically while the hub is the only way in (2026-12-07); a choice made
        // with the old picker is ignored but kept.
        // let storedMode =
        //     MobileAppGroup.defaults.string(forKey: Self.transportModeDefaultsKey)
        //     .flatMap(MobileTransportMode.init(rawValue:)) ?? .automatic
        self.transportMode = .automatic
        phase = credentials == nil ? .unpaired : .searching
    }

    static var deviceName: String { UIDevice.current.name }

    private var version: String { Bundle.main.shortVersionString ?? "unknown" }

    // MARK: - Transport Configuration

    func setTransportMode(_ mode: MobileTransportMode) {
        guard mode != transportMode else { return }
        transportMode = mode
        MobileAppGroup.defaults.set(mode.rawValue, forKey: Self.transportModeDefaultsKey)
        restartIfNeeded()
    }

    func updateEndpoints(
        tailnetHost: String?,
        tailnetPort: UInt16?,
        funnelURL: String?,
        cloudflareURL: String?
    ) throws {
        guard var current = credentials else { return }
        let trimmedHost = tailnetHost?.trimmingCharacters(in: .whitespacesAndNewlines)
        current.tailnetHost = (trimmedHost?.isEmpty == false) ? trimmedHost : nil
        current.tailnetPort = (tailnetPort ?? 0) > 0 ? tailnetPort : nil
        current.funnelURL = MobileLink.normalizedWebSocketURL(funnelURL)
        current.cloudflareURL = MobileLink.normalizedWebSocketURL(cloudflareURL)
        try current.save()
        credentials = current
        restartIfNeeded()
    }

    private func restartIfNeeded() {
        guard credentials != nil, loop != nil else { return }
        redial()
    }

    // MARK: - Configuration

    /// Applies a configuration that the Mac pushed with `config_apply`.
    /// Returns the revision this phone holds afterwards, which the Mac shows.
    func applyConfiguration(_ configuration: MobileConfiguration) -> MobileConfigApplyResponse {
        guard let current = credentials else {
            return MobileConfigApplyResponse(revision: 0, applied: false)
        }
        func applyDomains() {
            if let domains = configuration.features.domains, !domains.isEmpty {
                let times = configuration.features.domainTimes ?? [:]
                Task { await PhoneBackend.shared.applyDomainPreferences(domains, times: times) }
            }
        }
        if !configuration.macName.isEmpty { connectedMacName = configuration.macName }
        if let mac = configuration.mac { connectedMacID = mac }
        connectedActivityHistoryEnabled = configuration.features.activityHistory
        if configuration.features.activityHistory { PhoneActivityStore.shared.noteChecked() }
        if let held = current.configuration, !configuration.isFromSameMac(as: held) {
            // Another of the owner's Macs, reached through the hub. The phone takes its synced switches
            // and keeps its own Mac's routes.
            applyDomains()
            return MobileConfigApplyResponse(revision: configuration.revision, applied: false)
        }
        guard let updated = current.applying(configuration) else {
            let currentRevision = current.configuration?.revision ?? 0
            // The welcome on reconnect saved this same revision before the Mac could read phone status;
            // apply its domain preferences here (timestamp-guarded so newer local toggles stay intact).
            if configuration.revision == currentRevision {
                applyDomains()
            }
            return MobileConfigApplyResponse(revision: currentRevision, applied: false)
        }
        do {
            try updated.save()
        } catch {
            log.error("Couldn't save the Mac's configuration: \(error.localizedDescription, privacy: .public)")
            return MobileConfigApplyResponse(revision: current.configuration?.revision ?? 0, applied: false)
        }
        credentials = updated
        applyDomains()
        return MobileConfigApplyResponse(revision: configuration.revision, applied: true)
    }

    /// Reconnects so the Mac sends its configuration again, and waits for the result.
    /// Returns an error message, or nil when the phone connected.
    func refreshConfiguration(limit: Duration = .seconds(10)) async -> String? {
        guard credentials != nil else { return "This device isn't paired with a Mac." }
        redial()
        let deadline = ContinuousClock.now.advanced(by: limit)
        while ContinuousClock.now < deadline {
            if phase == .connected { return nil }
            try? await Task.sleep(for: .milliseconds(250))
        }
        if case .failed(let message) = phase { return message }
        if case .refused(let message) = phase { return message }
        return "The Mac didn't answer. The phone keeps the configuration it has."
    }

    // MARK: - Connection

    /// The one dial in flight. The foreground loop, a background flush, and a refresh
    /// all join it instead of dialing their own, because the Mac treats two connections
    /// from one device as a conflict and the extra dial only delays the first.
    private var dialTask: Task<Void, Error>?
    /// Serves the Mac's calls on the current channel, until the channel closes.
    private var serveTask: Task<Void, Error>?
    private var connectionID = UUID()
    @Published private(set) var lastConnected: Date?
    @Published private(set) var isRefreshing = false

    /// Whether the phone holds a connection to the Mac right now.
    var isConnected: Bool { channel != nil }

    /// Whether the last Mac to answer had no pairing for this device.
    var isRefused: Bool {
        if case .refused = phase { return true }
        return false
    }

    /// Connects and reconnects until `stop()`.
    /// When the loop is already running but waiting out a backoff, it retries now.
    func start() {
        guard credentials != nil else { return }
        if loop != nil {
            reconnectNow()
            return
        }
        loop = Task { [weak self] in
            var delay: Duration = .seconds(1)
            while !Task.isCancelled, let self, self.credentials != nil {
                do {
                    try await self.ensureConnected(total: .seconds(30))
                    delay = .seconds(1)
                    try await self.serveTask?.value
                } catch {
                    if Task.isCancelled { break }
                    if error is MobileNotPairedError {
                        self.phase = .refused(error.localizedDescription)
                    } else if !self.isRefused {
                        self.phase = .failed(error.localizedDescription)
                    }
                    self.log.error("Connection failed: \(error.localizedDescription, privacy: .public)")
                }
                await self.refreshQueue()
                try? await Task.sleep(for: delay)
                // The other Mac may know this phone, or learn of it, so a refused phone keeps trying, less often.
                delay = min(delay * 2, self.isRefused ? .seconds(60) : .seconds(10))
                if self.credentials != nil, self.channel == nil, !self.isRefused { self.phase = .searching }
            }
        }
    }

    /// The app came to the front. A connection that iOS suspended may be dead without saying so, so after more than
    /// a moment away it is made again instead of trusted.
    func resume() {
        let away = leftForeground.map { $0.duration(to: .now) } ?? .zero
        leftForeground = nil
        watchNetwork()
        if channel != nil, away > .seconds(30) { redial() } else { start() }
    }

    func leaveForeground() {
        leftForeground = .now
    }

    private func redial() {
        stop()
        start()
        watchNetwork()
    }

    private func watchNetwork() {
        guard pathMonitor == nil, credentials != nil else { return }
        let monitor = NWPathMonitor()
        pathMonitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            let names = path.status == .satisfied ? path.availableInterfaces.map(\.name) : []
            let local =
                path.status == .satisfied && (path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet))
            Task { @MainActor in
                self?.hasLocalInterface = local
                self?.networkChanged(to: names)
            }
        }
        monitor.start(queue: .global(qos: .utility))
    }

    /// Dials again when the network that the connection was using is gone, and at once when a network comes back.
    private func networkChanged(to names: [String]) {
        guard pathMonitor != nil else { return }
        switch networkWatch.networkChanged(to: names, isConnected: channel != nil, isDialing: dialTask != nil) {
        case .keep: break
        case .redial: redial()
        case .reconnect: reconnectNow()
        }
    }

    func stop() {
        pathMonitor?.cancel()
        pathMonitor = nil
        networkWatch = MobileNetworkWatch()
        loop?.cancel()
        loop = nil
        dialTask?.cancel()
        dialTask = nil
        serveTask?.cancel()
        serveTask = nil
        activeTransport = nil
        connectedMacName = nil
        connectedMacID = nil
        connectedActivityHistoryEnabled = nil
        let channel = self.channel
        self.channel = nil
        connectionID = UUID()
        Task { await channel?.disconnect() }
    }

    /// Returns once a channel is open, joining a dial that is already running.
    private func ensureConnected(total: Duration) async throws {
        if channel != nil { return }
        if let dialTask { return try await dialTask.value }
        guard let credentials else { throw MobileError("This device isn't paired with a Mac.") }
        if !isRefused { phase = .searching }
        let task = Task { try await self.establish(credentials, total: total) }
        dialTask = task
        defer { if dialTask == task { dialTask = nil } }
        try await task.value
    }

    private func establish(_ credentials: PhoneCredentials, total: Duration) async throws {
        let result = try await dial(
            credentials.candidates(for: transportMode),
            mode: transportMode,
            device: credentials.device,
            key: SymmetricKey(data: credentials.key),
            total: total
        )
        try Task.checkCancellation()
        // A Siri tool call dials this route first, so it doesn't wait out a route that is down.
        MacRouteMemory.noteWorked(result.transport)
        let updated = credentials.updating(from: result.welcome)
        if updated != credentials {
            try? updated.save()
            self.credentials = updated
        }
        adopt(result.channel, transport: result.transport, welcome: result.welcome)
    }

    /// Makes `channel` the connection and serves the Mac's calls on it until it closes.
    private func adopt(_ channel: any MobileTransportChannel, transport: MobileTransportMode, welcome: MobileWelcome) {
        let id = UUID()
        connectionID = id
        self.channel = channel
        activeTransport = transport
        connectedMacName = welcome.macDisplayName
        connectedMacID = welcome.configuration?.mac
        connectedActivityHistoryEnabled = welcome.configuration?.features.activityHistory
        lastConnected = Date()
        phase = .connected
        // The welcome carried the Mac's configuration, but its domain
        // preferences do not apply here: the welcome is built before the Mac
        // reads this phone's status, so they can be stale either way. The
        // `config_apply` the Mac sends next, after that read, applies them.
        let tools = PhoneBackend.shared.tools
        let version = self.version
        serveTask = Task { [weak self] in
            do {
                try await MobilePeer.serve(channel, tools: tools, version: version)
                self?.connectionEnded(id)
            } catch {
                self?.connectionEnded(id)
                throw error
            }
        }
    }

    private func connectionEnded(_ id: UUID) {
        guard connectionID == id else { return }
        channel = nil
        activeTransport = nil
        connectedMacName = nil
        connectedMacID = nil
        connectedActivityHistoryEnabled = nil
        if credentials != nil, phase == .connected { phase = .searching }
    }

    /// Retries now instead of waiting out the backoff.
    private func reconnectNow() {
        guard credentials != nil, channel == nil, dialTask == nil else { return }
        loop?.cancel()
        loop = nil
        start()
    }

    func refreshQueue() async {
        queuedBatches = await PhoneBackend.shared.pendingBatches
    }

    /// Pull to refresh: collects changes, reuses the open connection (or retries the
    /// dial now), and returns within `limit` whatever the Mac or HealthKit is doing,
    /// leaving the status on screen to say what happened.
    func refresh(limit: Duration = .seconds(12)) async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        if channel != nil {
            // Re-establish on explicit pull-to-refresh so failover switches back if the primary Mac returned
            // and the answering Mac immediately runs status reconciliation and activity sync.
            redial()
        } else {
            reconnectNow()
        }
        var collected = false
        Task { @MainActor in
            await PhoneBackend.shared.syncAll()
            collected = true
        }
        let deadline = ContinuousClock.now.advanced(by: limit)
        while ContinuousClock.now < deadline {
            let queued = await PhoneBackend.shared.pendingBatches
            queuedBatches = queued
            if collected, channel != nil, queued == 0 { break }
            if collected, channel == nil, case .failed = phase { break }
            if collected, channel == nil, isRefused, dialTask == nil { break }
            try? await Task.sleep(for: .milliseconds(250))
        }
        await refreshQueue()
    }

    // MARK: - Background

    private var flushing: Task<Bool, Never>?

    /// Connects long enough for the Mac to pull queued changes.
    /// Returns whether the queue emptied before `timeout`.
    /// Calls that arrive during a flush share it rather than dialing again.
    @discardableResult
    func flush(timeout: Duration = .seconds(20)) async -> Bool {
        if let flushing { return await flushing.value }
        let task = Task { await performFlush(timeout: timeout) }
        flushing = task
        let flushed = await task.value
        flushing = nil
        return flushed
    }

    private func performFlush(timeout: Duration) async -> Bool {
        guard credentials != nil else { return false }
        if await PhoneBackend.shared.pendingBatches == 0 { return true }
        // Whoever holds the connection (the foreground loop, or this flush) serves the Mac's pulls.
        let owned = channel == nil && loop == nil
        do {
            try await ensureConnected(total: .seconds(20))
        } catch {
            log.error("Background sync couldn't reach the Mac: \(error.localizedDescription, privacy: .public)")
            return false
        }
        let emptied = await waitForEmptyQueue(timeout: timeout)
        if owned, loop == nil {
            // A flush that opened the connection closes it; a foreground loop keeps its own.
            stop()
        }
        await refreshQueue()
        return emptied
    }

    private func waitForEmptyQueue(timeout: Duration) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline, !Task.isCancelled {
            if await PhoneBackend.shared.pendingBatches == 0 { return true }
            try? await Task.sleep(for: .milliseconds(500))
        }
        return false
    }

    // MARK: - Pairing

    /// A pairing link or code waiting for the person to confirm it. Nothing is dialled until then.
    @Published private(set) var pendingPairing: MobilePairingReview?
    @Published private(set) var isPairing = false

    /// Asks before pairing with the Mac that `code` names: a link can name any server,
    /// and pairing replaces the Mac this device works for.
    func requestPairing(_ code: MobilePairingCode) {
        // A second link while a question is showing must not swap the Mac the person is about to confirm.
        guard !isPairing, pendingPairing == nil else { return }
        pendingPairing = MobilePairingReview(code: code, currentMac: credentials?.macName)
    }

    func cancelPairing() {
        pendingPairing = nil
    }

    /// Starts pairing with the Mac the person just confirmed. The request clears at once, so the
    /// question doesn't come back; the task finishes when pairing does.
    func confirmPairing() -> Task<Void, Error>? {
        guard let review = pendingPairing, !isPairing else { return nil }
        pendingPairing = nil
        isPairing = true
        return Task {
            defer { self.isPairing = false }
            try await self.pair(review.code)
        }
    }

    /// Pairs with the Mac that shows `code`, then keeps serving on that connection.
    /// Only `confirmPairing()` calls this. The saved pairing changes only after the new one
    /// succeeds; a failure reconnects to the Mac this device was already paired with.
    private func pair(_ code: MobilePairingCode) async throws {
        let previous = credentials
        // The Mac treats two connections from one device as a conflict, so the current one
        // closes while the new pairing is tried.
        stop()
        // `stop()` ended the network watch, and only coming back to the front starts it again.
        func watchNetworkInForeground() {
            if leftForeground == nil { watchNetwork() }
        }
        func restorePrevious() {
            guard previous != nil else { return }
            start()
            watchNetworkInForeground()
        }
        let device = credentials?.device ?? UUID().uuidString
        let candidates = transportMode.candidates(for: code)
        let result: DialResult
        do {
            result = try await dial(
                candidates,
                mode: transportMode,
                pairing: code,
                device: device,
                key: nil
            )
        } catch {
            restorePrevious()
            throw error
        }
        let channel = result.channel
        guard let key = result.deviceKey else {
            await channel.disconnect()
            restorePrevious()
            throw MobileError("Pairing didn't produce a device key. Show a new code and try again.")
        }
        let credentials = PhoneCredentials(
            device: device,
            key: key.withUnsafeBytes { Data($0) },
            service: code.service,
            tailnetHost: code.tailnetHost,
            tailnetPort: code.tailnetPort,
            funnelURL: code.funnelURL,
            cloudflareURL: code.cloudflareURL,
            configuration: nil
        ).updating(from: result.welcome)
        do {
            try credentials.save()
        } catch {
            await channel.disconnect()
            restorePrevious()
            throw error
        }
        MobileAppGroup.defaults.removeObject(forKey: DevBootstrap.iosUnpairedDefaultsKey)
        // A new Mac has a new cache, which resets the outbox on its first pull.
        self.credentials = credentials
        adopt(channel, transport: result.transport, welcome: result.welcome)
        loop = Task { [weak self] in
            try? await self?.serveTask?.value
            guard !Task.isCancelled, let self, self.credentials != nil else { return }
            self.loop = nil
            self.start()
        }
        watchNetworkInForeground()
    }

    /// Forgets the Mac, asks it to forget this phone if it's reachable,
    /// and clears queued changes.
    func unpair() async {
        let credentials = self.credentials
        stop()
        // Clear local state first so the UI is unpaired at once; the best-effort
        // revoke and outbox wipe run in the background with a short total budget.
        PhoneCredentials.delete()
        // The Mac's notes and contacts in Spotlight belong to the pairing.
        Task { await MacEntityIndex.removeAll() }
        MobileAppGroup.defaults.set(true, forKey: DevBootstrap.iosUnpairedDefaultsKey)
        // Return to automatic so the next pairing uses the baked remote routes
        // (Cloudflare/Tailscale) instead of a stale local-only choice.
        MobileAppGroup.defaults.removeObject(forKey: Self.transportModeDefaultsKey)
        transportMode = .automatic
        self.credentials = nil
        self.activeTransport = nil
        phase = .unpaired
        await refreshQueue()
        if let credentials {
            let mode = transportMode
            Task { [weak self] in
                let candidates = credentials.candidates(for: mode)
                if let result = try? await self?.dial(
                    candidates,
                    mode: mode,
                    device: credentials.device,
                    key: SymmetricKey(data: credentials.key),
                    revoke: true,
                    timeout: .seconds(2),
                    total: .seconds(2)
                ) {
                    await result.channel.disconnect()
                }
                try? await PhoneBackend.shared.openOutbox().deleteAll()
                PhoneActivityStore.shared.reset()
            }
        }
    }

    // MARK: - Multi-Transport Dialer

    private struct DialResult {
        var channel: any MobileTransportChannel
        var transport: MobileTransportMode
        var welcome: MobileWelcome
        var deviceKey: SymmetricKey?
    }

    private func dial(
        _ candidates: [MobileTransportCandidate],
        mode: MobileTransportMode,
        pairing: MobilePairingCode? = nil,
        device: String,
        key: SymmetricKey?,
        revoke: Bool = false,
        timeout: Duration = .seconds(15),
        total: Duration? = nil
    ) async throws -> DialResult {
        guard !candidates.isEmpty else {
            throw MobileError(
                "No endpoint is configured for \(mode.shortLabel). Configure it in Connection Settings or pair again."
            )
        }
        var lastError: Error?
        let deadline = total.map { ContinuousClock.now.advanced(by: $0) }
        // The route that last connected is tried first, so a phone that reaches the Mac
        // over Cloudflare or Tailscale doesn't wait out a local network that can't see it.
        let ordered = MacRouteMemory.ordered(candidates)
        for candidate in ordered {
            if Task.isCancelled { throw CancellationError() }
            // A route that can't be seen (local discovery behind a firewall, a tunnel that is down)
            // costs its timeout; keep each one short enough that the next is still tried in time.
            var candidateTimeout: Duration =
                candidate.mode == .localOnly ? min(timeout, .seconds(4)) : min(timeout, .seconds(8))
            if let deadline {
                // The whole dial has a budget, so a dead first path can't use it all.
                let remaining = ContinuousClock.now.duration(to: deadline)
                if remaining < .seconds(1) { break }
                candidateTimeout = min(candidateTimeout, remaining)
            }
            do {
                switch candidate {
                case .bonjour(let service):
                    if hasLocalInterface == false {
                        throw MobileError("Local network isn't available on this connection.")
                    }
                    let endpoint = NWEndpoint.service(
                        name: service,
                        type: MobileLink.serviceType,
                        domain: "local.",
                        interface: nil
                    )
                    do {
                        let session = try await connectNW(
                            endpoint: endpoint,
                            pairing: pairing,
                            device: device,
                            key: key,
                            revoke: revoke,
                            timeout: candidateTimeout
                        )
                        return DialResult(
                            channel: session.channel,
                            transport: .localOnly,
                            welcome: session.welcome,
                            deviceKey: session.deviceKey
                        )
                    } catch {
                        guard pairing == nil else { throw error }
                        let browseTimeout: Duration
                        if let deadline {
                            let remaining = ContinuousClock.now.duration(to: deadline)
                            if remaining < .seconds(1) { throw error }
                            browseTimeout = min(.seconds(2), remaining)
                        } else {
                            browseTimeout = .seconds(2)
                        }
                        let discovered = await discoverBonjourEndpoints(
                            excludingService: service,
                            timeout: browseTimeout
                        )
                        for altEndpoint in discovered {
                            if Task.isCancelled { throw CancellationError() }
                            var altTimeout = min(candidateTimeout, .seconds(4))
                            if let deadline {
                                let remaining = ContinuousClock.now.duration(to: deadline)
                                if remaining < .seconds(1) { break }
                                altTimeout = min(altTimeout, remaining)
                            }
                            if let session = try? await connectNW(
                                endpoint: altEndpoint,
                                pairing: nil,
                                device: device,
                                key: key,
                                revoke: revoke,
                                timeout: altTimeout
                            ) {
                                return DialResult(
                                    channel: session.channel,
                                    transport: .localOnly,
                                    welcome: session.welcome,
                                    deviceKey: session.deviceKey
                                )
                            }
                        }
                        throw error
                    }

                case .tailscaleVPN(let host, let port):
                    guard let nwPort = NWEndpoint.Port(rawValue: port) else {
                        throw MobileError("Invalid Tailscale port \(port).")
                    }
                    let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: nwPort)
                    do {
                        let session = try await connectNW(
                            endpoint: endpoint,
                            pairing: pairing,
                            device: device,
                            key: key,
                            revoke: revoke,
                            timeout: candidateTimeout
                        )
                        return DialResult(
                            channel: session.channel,
                            transport: .tailscaleVPN,
                            welcome: session.welcome,
                            deviceKey: session.deviceKey
                        )
                    } catch {
                        // The bootstrap's address is a fallback for a phone that hasn't learned the Mac's configuration.
                        if credentials?.configuration == nil,
                            let fallbackIP = DevBootstrap.tailnetIP,
                            host == DevBootstrap.tailnetHost,
                            fallbackIP != host
                        {
                            let ipEndpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(fallbackIP), port: nwPort)
                            let session = try await connectNW(
                                endpoint: ipEndpoint,
                                pairing: pairing,
                                device: device,
                                key: key,
                                revoke: revoke,
                                timeout: candidateTimeout
                            )
                            return DialResult(
                                channel: session.channel,
                                transport: .tailscaleVPN,
                                welcome: session.welcome,
                                deviceKey: session.deviceKey
                            )
                        }
                        throw error
                    }

                case .tailscaleFunnel(let url), .cloudflare(let url):
                    let creds: MobileDialer.Credentials
                    if let pairing {
                        creds = MobileWebSocketDialer.pairing(pairing, device: device, name: Self.deviceName)
                    } else if let key {
                        creds = MobileWebSocketDialer.paired(
                            device: device,
                            name: Self.deviceName,
                            key: key,
                            revoke: revoke
                        )
                    } else {
                        throw MobileError("Missing device credentials.")
                    }
                    let session = try await MobileWebSocketDialer.connect(
                        to: url,
                        with: creds,
                        timeout: candidateTimeout
                    )
                    return DialResult(
                        channel: session.channel,
                        transport: candidate.mode,
                        welcome: session.welcome,
                        deviceKey: session.deviceKey
                    )
                }
            } catch {
                // A Mac that answered says more than a route that didn't.
                if !(lastError is MobileNotPairedError) { lastError = error }
            }
        }
        throw lastError ?? MobileError("Couldn't reach the Mac.")
    }

    private func connectNW(
        endpoint: NWEndpoint,
        pairing: MobilePairingCode?,
        device: String,
        key: SymmetricKey?,
        revoke: Bool,
        timeout: Duration
    ) async throws -> MobileDialer.Session {
        let creds: MobileDialer.Credentials
        if let pairing {
            creds = MobileDialer.pairing(pairing, device: device, name: Self.deviceName)
        } else if let key {
            creds = MobileDialer.paired(device: device, name: Self.deviceName, key: key, revoke: revoke)
        } else {
            throw MobileError("Missing device credentials.")
        }
        return try await MobileDialer.connect(to: endpoint, with: creds, timeout: timeout)
    }

    /// Browses `_imcp-mobile._tcp` on `local.` to find a paired Mac whose Bonjour name differs from `excludingService`.
    /// Stops as soon as a matching Mac appears instead of waiting out the full timeout.
    private func discoverBonjourEndpoints(excludingService: String, timeout: Duration) async -> [NWEndpoint] {
        let descriptor = NWBrowser.Descriptor.bonjour(type: MobileLink.serviceType, domain: "local.")
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = false
        let browser = NWBrowser(for: descriptor, using: parameters)
        final class DiscoveryState: @unchecked Sendable {
            private let lock = NSLock()
            private var seen: [NWEndpoint] = []
            private var continuation: CheckedContinuation<[NWEndpoint], Never>?
            private var finished = false

            func setContinuation(_ continuation: CheckedContinuation<[NWEndpoint], Never>) -> [NWEndpoint]? {
                lock.withLock {
                    if finished { return seen }
                    if !seen.isEmpty {
                        finished = true
                        return seen
                    }
                    self.continuation = continuation
                    return nil
                }
            }

            func add(_ endpoints: [NWEndpoint]) -> Bool {
                let toResume: (CheckedContinuation<[NWEndpoint], Never>, [NWEndpoint])? = lock.withLock {
                    guard !finished else { return nil }
                    for endpoint in endpoints where !seen.contains(endpoint) {
                        seen.append(endpoint)
                    }
                    guard !seen.isEmpty, let continuation else { return nil }
                    finished = true
                    self.continuation = nil
                    return (continuation, seen)
                }
                if let (continuation, results) = toResume {
                    continuation.resume(returning: results)
                    return true
                }
                return false
            }

            func finish() {
                let toResume: (CheckedContinuation<[NWEndpoint], Never>, [NWEndpoint])? = lock.withLock {
                    guard !finished else { return nil }
                    finished = true
                    guard let continuation else { return nil }
                    self.continuation = nil
                    return (continuation, seen)
                }
                toResume?.0.resume(returning: toResume!.1)
            }
        }
        let state = DiscoveryState()
        let timeoutTask = Task {
            try? await Task.sleep(for: timeout)
            state.finish()
        }
        defer {
            timeoutTask.cancel()
            browser.cancel()
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if let immediate = state.setContinuation(continuation) {
                    continuation.resume(returning: immediate)
                    return
                }
                browser.browseResultsChangedHandler = { results, _ in
                    let endpoints = results.compactMap { result -> NWEndpoint? in
                        if case .service(let name, _, _, _) = result.endpoint, name == excludingService {
                            return nil
                        }
                        return result.endpoint
                    }
                    if state.add(endpoints) { browser.cancel() }
                }
                browser.start(queue: .global())
            }
        } onCancel: {
            browser.cancel()
            state.finish()
        }
    }
}
