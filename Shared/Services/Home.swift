import AppKit
import Foundation
import MCP
import OSLog
import ServiceManagement
import os

/// What iMCP needs from the launch agent that runs iMCP Helper.
/// `SMAppService` implements it; tests use a recording stand-in.
protocol HomeAgentControlling: Sendable {
    var status: SMAppService.Status { get }
    func register() throws
    func unregister() async throws
    func openLoginItemsSettings()
}

struct SMAppServiceAgent: HomeAgentControlling {
    let plistName: String

    private var service: SMAppService { SMAppService.agent(plistName: plistName) }
    var status: SMAppService.Status { service.status }
    func register() throws { try service.register() }
    func unregister() async throws { try await service.unregister() }
    func openLoginItemsSettings() { SMAppService.openSystemSettingsLoginItems() }
}

/// Serves the Home tools by calling the Catalyst helper that holds HomeKit access.
///
/// HomeKit is not available to native macOS apps,
/// so the helper runs as a separate Mac Catalyst app that iMCP embeds,
/// and implements the same tool definitions from `HomeTools`.
/// iMCP registers the helper as a per-user launch agent with `SMAppService`,
/// so launchd starts it in the user's login session, where macOS can show permission prompts,
/// and connects to its Mach service with XPC.
/// Each side requires the other's code signature (same team, expected identifier),
/// so nothing has to be paired and no key is stored.
actor HomeService: Service, HomeBackend {
    static let shared = HomeService()

    /// Why Home can't be used yet, in words for Settings.
    enum SetupError: ClientReadableError, Equatable {
        case notBundled
        case needsApproval
        case unsignedBuild
        case outdatedHelper
        /// The helper didn't answer at all: launchd didn't start it, or its signature failed the requirement.
        case notAnswering
        case notReady(String)
        case registrationFailed(String)
        case accessNotRequested
        case accessDenied

        /// Whether the person has to give Home access before Home can be turned on.
        var needsHomeAccess: Bool { self == .accessNotRequested || self == .accessDenied }

        /// Whether registering the launch agent again can fix it: launchd bound the helper to another copy of iMCP.
        var isFixedByRegisteringAgain: Bool { self == .outdatedHelper || self == .notAnswering }

        var errorDescription: String? {
            switch self {
            case .notBundled:
                "This build of iMCP+ doesn't include iMCP+ Helper. Use a build that embeds it, which needs a team with the HomeKit capability."
            case .needsApproval:
                "Allow iMCP+ in System Settings > General > Login Items & Extensions, then turn Home on again."
            case .unsignedBuild:
                "This build of iMCP+ isn't signed with a developer team, so it can't verify iMCP+ Helper. Sign it with your team, then turn Home on again."
            case .outdatedHelper:
                "iMCP+ Helper doesn't match this version of iMCP+, even after iMCP+ registered it again. Reinstall iMCP+."
            case .notAnswering:
                "iMCP+ Helper didn't answer, even after iMCP+ registered it again. Check that it is signed with the same team as iMCP+."
            case .notReady(let detail):
                "HomeKit isn't ready in iMCP+ Helper: \(detail) If macOS asks to allow Home access for iMCP+, allow it, then turn Home on again."
            case .registrationFailed(let message):
                "iMCP+ couldn't register iMCP+ Helper: \(message)"
            case .accessNotRequested:
                HomeAccessGate.notRequestedMessage
            case .accessDenied:
                "Turn on iMCP+ in System Settings > Privacy & Security > HomeKit, then turn Home on again."
            }
        }
    }

    /// A failure of the XPC connection, not of a tool.
    private struct ConnectionLost: Error {}
    /// A read took longer than `readLimit`.
    private struct ReadTimedOut: Error {}

    /// How many seconds a Home read can take in all, connecting and trying again included.
    /// Each step has its own limit, but together they came to more than three minutes (#149).
    static let readLimit: Double = 45

    private let log = Logger.service("home")
    private let bundleURL: URL
    private let appBundleIdentifier: String
    private let agent: any HomeAgentControlling
    /// Asks the person before each change to the home. See `HomeConfirmation`.
    private let confirmer: any OutboundConfirming
    private var connection: NSXPCConnection?
    private var connecting: Task<Void, Error>?
    private var linking: Task<Void, Error>?
    /// Whether HomeKit was ready on this connection. The engines use the connection without it.
    private var isHomeKitReady = false
    /// The last reason that Home couldn't start, for Settings.
    private(set) var lastFailure: String?
    /// Runs when iMCP Helper may be a new process: its connection was interrupted,
    /// or iMCP connected again after a connection ended. The helper's engines may have changed with it.
    private var helperRestarted: (@Sendable () -> Void)?
    /// Whether iMCP has connected to the helper before, so that a later connection counts as a restart.
    private var hasConnected = false
    /// Whether the helper that answered was a launch agent loaded by hand, because macOS refused to register it.
    /// Settings then shows it as on, since its tools run.
    private let isHandLoaded = OSAllocatedUnfairLock(initialState: false)
    /// Stands in for asking a launch agent that was loaded by hand, in tests.
    private let loadedAgentAnswers: (@Sendable () async -> Bool)?
    private let readLimit: Double
    /// Whether the connection in progress has reached the helper and only waits for HomeKit to load.
    private let isWaitingForHomeKit = OSAllocatedUnfairLock(initialState: false)

    /// Sets what runs when iMCP Helper may have restarted, such as listing the engines' tools again.
    func setHelperRestartHandler(_ handler: @escaping @Sendable () -> Void) {
        helperRestarted = handler
    }

    /// Creates a service for the iMCP at `bundleURL`.
    /// Tests pass their own bundle and agent.
    init(
        bundleURL: URL = Bundle.main.bundleURL,
        appBundleIdentifier: String = Bundle.main.bundleIdentifier ?? HomeHelperIdentity.defaultAppBundleIdentifier,
        agent: (any HomeAgentControlling)? = nil,
        confirmer: any OutboundConfirming = MacOutboundConfirmer(),
        loadedAgentAnswers: (@Sendable () async -> Bool)? = nil,
        readLimit: Double = HomeService.readLimit
    ) {
        self.loadedAgentAnswers = loadedAgentAnswers
        self.readLimit = readLimit
        self.bundleURL = bundleURL
        self.appBundleIdentifier = appBundleIdentifier
        self.confirmer = confirmer
        self.agent =
            agent
            ?? SMAppServiceAgent(plistName: HomeHelperIdentity.agentPlistName(appBundleIdentifier: appBundleIdentifier))
    }

    // MARK: - Service

    nonisolated var tools: [Tool] { return HomeTools.tools(backend: self) }

    var isActivated: Bool { connection != nil && isHomeKitReady }

    func activate() async throws {
        if isActivated { return }
        if let connecting { return try await connecting.value }
        let task = Task { try await self.connect() }
        connecting = task
        defer { connecting = nil }
        do {
            try await task.value
            lastFailure = nil
        } catch {
            lastFailure = error.localizedDescription
            throw error
        }
    }

    /// How long ``canAnswer()`` waits for a helper that isn't connected yet, and how long it then says no at once.
    private static let answerCheckLimit: Duration = .seconds(3)
    private static let answerCheckPause: Duration = .seconds(60)
    private var answerCheckFailed: ContinuousClock.Instant?
    private var answerCheck: Task<Void, Never>?
    /// The check's own try to reach the helper, which a real call waits for instead of opening a second connection.
    private var probing: Task<Void, Error>?

    /// Whether this Mac's own Home tools can run now, connecting to the helper first if it is on.
    /// It never registers the helper or asks for Home access. A phone may be waiting to answer instead, so a helper
    /// that takes long counts as no, and the check goes on for the next call.
    func canAnswer() async -> Bool {
        if isActivated { return true }
        if let answerCheckFailed, answerCheckFailed.duration(to: .now) < Self.answerCheckPause { return false }
        let deadline = ContinuousClock.now + Self.answerCheckLimit
        if answerCheck == nil {
            answerCheck = Task {
                await checkAnswer()
                answerCheck = nil
            }
        }
        while !isActivated, answerCheck != nil, !Task.isCancelled, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        answerCheckFailed = isActivated ? nil : .now
        return isActivated
    }

    private func checkAnswer() async {
        do {
            if connection == nil {
                if let linking {
                    try await linking.value
                } else {
                    let task = Task { try await self.probe() }
                    probing = task
                    defer { probing = nil }
                    try await task.value
                }
            }
            guard let link = connection else { return }
            try await waitUntilReady(over: link)
            isHomeKitReady = connection === link
        } catch {
            log.notice("Home can't answer on this Mac: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Connects to a helper that is on, and leaves one that doesn't answer as it is.
    private func probe() async throws {
        guard await findLoadedAgent() else { throw HomeError("iMCP+ Helper is off.") }
        try await connectToLoadedAgent(timeout: Self.loadedAgentTimeout)
    }

    /// Turns Home on for the user. Returns false when macOS needs the user to allow the helper first,
    /// which `activate()` has already sent them to System Settings for.
    func activateAskingUser() async throws -> Bool {
        do {
            try await activate()
            return true
        } catch SetupError.needsApproval {
            return false
        }
    }

    // MARK: - Registration

    /// The agent's state, which Settings shows.
    nonisolated func state() -> HomeHelperLocator.State {
        let state = HomeHelperLocator.state(
            isBundled: HomeHelperLocator.isBundled(in: bundleURL, appBundleIdentifier: appBundleIdentifier),
            status: agent.status
        )
        return state == .notRegistered && isHandLoaded.withLock({ $0 }) ? .registered : state
    }

    /// Registers the launch agent if it isn't, and sends the user to Login Items if macOS wants approval.
    func register() throws {
        switch state() {
        case .notBundled: throw SetupError.notBundled
        case .registered: return
        case .needsApproval:
            agent.openLoginItemsSettings()
            throw SetupError.needsApproval
        case .notRegistered:
            do { try agent.register() } catch {
                // Registering can report requiresApproval as an error when the user hasn't allowed it yet.
                if agent.status == .requiresApproval {
                    agent.openLoginItemsSettings()
                    throw SetupError.needsApproval
                }
                throw SetupError.registrationFailed(error.localizedDescription)
            }
            if agent.status == .requiresApproval {
                agent.openLoginItemsSettings()
                throw SetupError.needsApproval
            }
        }
    }

    /// Turns the helper on from Settings. Where macOS refuses to register it,
    /// a launch agent that its owner loaded by hand counts, as it does for a tool call.
    func turnOn() async throws {
        do { try register() } catch let error as SetupError {
            guard case .registrationFailed = error, await findLoadedAgent() else { throw error }
        }
    }

    /// Whether the helper is on, after asking a launch agent that was loaded by hand if none is registered.
    /// It registers nothing, so opening Settings doesn't turn on a helper that the person turned off.
    @discardableResult
    func findLoadedAgent() async -> Bool {
        guard state() == .notRegistered else { return state() == .registered }
        let answers: Bool
        if let loadedAgentAnswers {
            answers = await loadedAgentAnswers()
        } else {
            let found = try? await openLoadedAgent(timeout: Self.loadedAgentTimeout)
            found?.invalidate()
            answers = found != nil
        }
        if answers { isHandLoaded.withLock { $0 = true } }
        return answers
    }

    /// Ends the connection and unregisters the launch agent, which stops the helper.
    /// This replaces unpairing: there is no key to forget, so the clean slate is an unregistered agent.
    /// Register again (or turn Home on) to start over.
    func unregister() async throws {
        drop(connection)
        do { try await agent.unregister() } catch {
            // An agent that wasn't registered has nothing to remove.
            if agent.status != .notRegistered, agent.status != .notFound {
                throw SetupError.registrationFailed(error.localizedDescription)
            }
        }
    }

    // MARK: - HomeBackend

    /// Calls a Home tool in iMCP Helper.
    ///
    /// A change is approved on the Mac first:
    /// the helper acts on whatever it receives, so the approval can't wait until then.
    /// A change with too many parts, or with arguments that the helper would refuse,
    /// is refused before anything is looked up.
    /// Then this connects before it asks, so that the person isn't asked about a change
    /// that can't be sent, and so that the window can name what the change refers to.
    nonisolated func call(_ tool: String, _ input: [String: Value]) async throws -> Value {
        guard let definition = tools.first(where: { $0.name == tool }) else {
            throw HomeError("Unknown Home tool: \(tool)")
        }
        guard definition.isWrite else { return try await read(tool, input) }
        return try await change(definition, input)
    }

    private func change(_ definition: Tool, _ input: [String: Value]) async throws -> Value {
        let tool = definition.name
        try HomeConfirmation.checkItemCount(of: input)
        try ToolInputValidator.validate(input, schema: definition.inputSchema)
        try await activate()
        let names = try await HomeConfirmation.names(for: input) { try await read($0, $1) }
        return try await HomeConfirmation.approve(
            try HomeConfirmation.request(
                tool: tool,
                input: input,
                names: names,
                clientName: ToolCallContext.clientName
            ),
            tool: tool,
            confirmer: confirmer,
            connect: { try await activate() },
            areWritesEnabled: { areWritesEnabled() },
            send: { try await send(tool, input) }
        )
    }

    /// Approves one Home write that the paired iPhone will perform, with names resolved by the caller.
    func approveHomeWrite(tool: String, input: [String: Value], names: HomeConfirmation.Names) async throws {
        try await HomeConfirmation.approve(
            try HomeConfirmation.request(
                tool: tool,
                input: input,
                names: names,
                clientName: ToolCallContext.clientName
            ),
            tool: tool,
            confirmer: confirmer,
            connect: {},
            areWritesEnabled: { areWritesEnabled() },
            send: {}
        )
    }

    /// Runs a read for at most `readLimit`, and logs how long each step took.
    /// It stays off the actor, so that a system call that blocks the actor can't hold up the limit.
    nonisolated private func read(_ tool: String, _ input: [String: Value]) async throws -> Value {
        let steps = HomeCallSteps()
        defer { log.notice("\(tool, privacy: .public): \(steps.summary, privacy: .public)") }
        do {
            return try await NotesTranscription.withTimeout(
                seconds: readLimit,
                sleep: { try await Task.sleep(for: $0) },
                timeoutError: ReadTimedOut()
            ) {
                steps.begin(.connect)
                try await self.activate()
                return try await self.send(tool, input, steps: steps)
            }
        } catch is ReadTimedOut {
            let reason =
                switch steps.current {
                case .call, .retry: "iMCP+ Helper was still working on the call."
                case .connect, .reconnect, nil:
                    isWaitingForHomeKit.withLock { $0 }
                        ? "HomeKit was still loading in iMCP+ Helper."
                        : "iMCP+ was still connecting to iMCP+ Helper."
                }
            log.error("\(tool, privacy: .public) timed out: \(reason, privacy: .public)")
            throw HomeError("\(tool) had no answer after \(Int(readLimit)) seconds. \(reason) Try again in a minute.")
        }
    }

    /// Sends a call to the connected helper, and reconnects for a read whose connection was lost.
    private func send(_ tool: String, _ input: [String: Value], steps: HomeCallSteps? = nil) async throws -> Value {
        guard let active = connection else { throw HomeError("iMCP+ Helper is not connected.") }
        steps?.begin(.call)
        do { return try await send(tool, input, over: active) } catch is ConnectionLost {
            drop(active)
            // A lost response does not prove that a write failed. Never duplicate a write.
            guard tools.first(where: { $0.name == tool })?.annotations.readOnlyHint == true else {
                throw HomeError(
                    "The iMCP+ Helper connection was lost. The write may have completed. Inspect the home before retrying."
                )
            }
            steps?.begin(.reconnect)
            try await activate()
            steps?.begin(.retry)
            guard let renewed = connection else { throw HomeError("iMCP+ Helper could not reconnect.") }
            do { return try await send(tool, input, over: renewed) } catch is ConnectionLost {
                drop(renewed)
                throw HomeError("iMCP+ Helper stopped answering. Turn Home off and on again.")
            }
        }
    }

    // MARK: - Connection

    private func send(_ tool: String, _ input: [String: Value], over connection: NSXPCConnection) async throws
        -> Value
    {
        let request = try JSONEncoder().encode(HomeXPCRequest(tool: tool, arguments: input))
        let reply = try await Self.ask(connection, timeout: .seconds(30)) { proxy, reply in
            proxy.callTool(request, reply: reply)
        }
        let response: HomeXPCResponse
        do { response = try JSONDecoder().decode(HomeXPCResponse.self, from: reply) } catch {
            throw HomeError("iMCP+ Helper returned an unreadable response.")
        }
        if let message = response.error { throw HomeError(message) }
        guard let text = response.result, let data = text.data(using: .utf8) else {
            throw HomeError("iMCP+ Helper returned no JSON text.")
        }
        do { return try JSONDecoder().decode(Value.self, from: data) } catch {
            throw HomeError("iMCP+ Helper returned invalid JSON: \(error.localizedDescription)")
        }
    }

    /// Calls the helper and returns its reply, or throws `ConnectionLost` if XPC fails first.
    /// Sends one message. With a `timeout`, no answer in time counts as a lost connection:
    /// when launchd can't start the helper, a message can go unanswered with no error at all.
    private static func ask(
        _ connection: NSXPCConnection,
        timeout: Duration? = nil,
        _ call: (any HomeHelperXPC, @escaping @Sendable (Data) -> Void) -> Void
    ) async throws -> Data {
        try Task.checkCancellation()
        final class TimerHolder: @unchecked Sendable {
            private let lock = NSLock()
            private var workItem: DispatchWorkItem?
            private var onCancel: (() -> Void)?
            private var cancelled = false

            func set(workItem: DispatchWorkItem?, onCancel: @escaping () -> Void) {
                let shouldCancel = lock.withLock { () -> Bool in
                    if cancelled { return true }
                    self.workItem = workItem
                    self.onCancel = onCancel
                    return false
                }
                if shouldCancel {
                    workItem?.cancel()
                    onCancel()
                }
            }

            func clearTimer() {
                let item = lock.withLock { () -> DispatchWorkItem? in
                    let current = workItem
                    workItem = nil
                    onCancel = nil
                    return current
                }
                item?.cancel()
            }

            func cancel() {
                let (item, handler) = lock.withLock { () -> (DispatchWorkItem?, (() -> Void)?) in
                    cancelled = true
                    let result = (workItem, onCancel)
                    workItem = nil
                    onCancel = nil
                    return result
                }
                item?.cancel()
                handler?()
            }
        }
        let holder = TimerHolder()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let once = ResumeOnce(continuation)
                var timer: DispatchWorkItem?
                if let timeout {
                    let seconds = Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18
                    let item = DispatchWorkItem {
                        once.resume(throwing: ConnectionLost())
                    }
                    timer = item
                    DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: item)
                }
                holder.set(workItem: timer) {
                    once.resume(throwing: CancellationError())
                }
                let lost: @Sendable (Error) -> Void = { _ in
                    holder.clearTimer()
                    once.resume(throwing: ConnectionLost())
                }
                guard let proxy = connection.remoteObjectProxyWithErrorHandler(lost) as? any HomeHelperXPC
                else {
                    holder.clearTimer()
                    once.resume(throwing: ConnectionLost())
                    return
                }
                call(proxy) { data in
                    holder.clearTimer()
                    once.resume(returning: data)
                }
            }
        } onCancel: {
            holder.cancel()
        }
    }

    private func connect() async throws {
        isWaitingForHomeKit.withLock { $0 = false }
        let start = ContinuousClock.now
        let link = try await openLink()
        isWaitingForHomeKit.withLock { $0 = true }
        let linked = ContinuousClock.now
        // The connection stays open when HomeKit isn't ready, since the engines work without it.
        try await waitUntilReady(over: link)
        isHomeKitReady = true
        let linking = start.duration(to: linked).loggedMilliseconds
        let loading = linked.duration(to: .now).loggedMilliseconds
        log.notice("Connected to iMCP Helper in \(linking) ms, and HomeKit was ready after \(loading) ms more.")
    }

    /// The connection to the helper, opened and checked without waiting for HomeKit.
    private func openLink() async throws -> NSXPCConnection {
        if let probing { _ = try? await probing.value }
        if connection == nil {
            if let linking {
                try await linking.value
            } else {
                // The task keeps the connection in the actor, since a connection can't leave a task.
                let task = Task { try await self.makeLink() }
                linking = task
                defer { linking = nil }
                try await task.value
            }
        }
        guard let connection else { throw HomeError("iMCP+ Helper is not connected.") }
        return connection
    }

    private func makeLink() async throws {
        do {
            try await makeLinkOnce(timeout: Self.firstAnswerTimeout)
        } catch let error as SetupError where error.isFixedByRegisteringAgain {
            // The person may have turned Home off meanwhile.
            guard state() == .registered else { throw error }
            // launchd keeps the helper bound to the iMCP copy that registered it. After an install,
            // or a copy that went missing, it can start an old helper or fail to start one at all
            // (EX_CONFIG), until the helper is registered again. That used to be done by hand with
            // Unregister and Register in Home settings; doing it here makes it automatic.
            log.notice(
                "iMCP+ Helper didn't answer (\(error.localizedDescription, privacy: .public)); registering it again"
            )
            try await registerAgain()
            try await makeLinkOnce(timeout: .seconds(30))
        }
    }

    /// How long iMCP waits for the helper before it registers the helper again.
    /// A helper that starts normally answers within a few seconds.
    static let firstAnswerTimeout: Duration = .seconds(12)

    /// Unregisters the launch agent and registers it again, so that launchd binds the helper inside this copy of iMCP.
    private func registerAgain() async throws {
        drop(connection)
        do { try await agent.unregister() } catch {
            log.error("Unregistering iMCP Helper failed: \(error.localizedDescription, privacy: .public)")
        }
        try register()
    }

    private func makeLinkOnce(timeout: Duration) async throws {
        do {
            try register()
        } catch let error as SetupError {
            // A Mac that refuses third-party background items (SIP and AMFI off, as on Home Server) can't register
            // the agent, so its owner loads it with launchctl instead. Try the helper's Mach service before giving up.
            guard case .registrationFailed = error else { throw error }
            // When nothing loaded by hand answers either, report why registering failed.
            guard (try? await connectToLoadedAgent(timeout: Self.loadedAgentTimeout)) != nil else { throw error }
            isHandLoaded.withLock { $0 = true }
            log.notice("iMCP Helper couldn't be registered, but a launch agent loaded by hand answered")
            return
        }
        try await connectToLoadedAgent(timeout: timeout)
    }

    /// How long iMCP waits for a launch agent that was loaded by hand, when registering it failed.
    static let loadedAgentTimeout: Duration = .seconds(5)

    /// Connects to the helper's Mach service and keeps the connection once it answers.
    private func connectToLoadedAgent(timeout: Duration) async throws {
        connection = try await openLoadedAgent(timeout: timeout)
        isHomeKitReady = false
        if hasConnected { helperRestarted?() }
        hasConnected = true
    }

    /// Opens a connection to the helper's Mach service and waits until it answers.
    private func openLoadedAgent(timeout: Duration) async throws -> NSXPCConnection {
        let helperURL = HomeHelperLocator.embeddedHelperURL(in: bundleURL)
        guard let helperIdentifier = HomeHelperLocator.helperBundleIdentifier(at: helperURL),
            let team = HomeHelperIdentity.ownTeamIdentifier(),
            let requirement = HomeHelperIdentity.helperRequirement(helperBundleIdentifier: helperIdentifier, team: team)
        else { throw SetupError.unsignedBuild }
        let newConnection = NSXPCConnection(
            machServiceName: HomeHelperIdentity.machServiceName(appBundleIdentifier: appBundleIdentifier),
            options: []
        )
        newConnection.remoteObjectInterface = NSXPCInterface(with: HomeHelperXPC.self)
        // The requirement checks the helper's signature before any message is accepted.
        newConnection.setCodeSigningRequirement(requirement)
        newConnection.invalidationHandler = { [weak self, weak newConnection] in
            guard let self, let newConnection else { return }
            Task { await self.connectionEnded(newConnection) }
        }
        // The helper exited, for example when launchd restarted it after an update.
        // The connection reaches the new process with its next message, but what iMCP learned from the old one is stale.
        newConnection.interruptionHandler = { [weak self, weak newConnection] in
            guard let self, let newConnection else { return }
            Task { await self.connectionInterrupted(newConnection) }
        }
        newConnection.resume()
        do {
            try await waitUntilAnswering(over: newConnection, timeout: timeout)
        } catch {
            newConnection.invalidate()
            throw error
        }
        return newConnection
    }

    /// Reads the helper's status until it answers with this protocol version, for at most `timeout`.
    private func waitUntilAnswering(over connection: NSXPCConnection, timeout: Duration) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while true {
            do {
                let reply = try await Self.ask(connection, timeout: .seconds(3)) { proxy, reply in
                    proxy.status(reply: reply)
                }
                let status = try JSONDecoder().decode(HomeXPCStatus.self, from: reply)
                guard status.protocolVersion == HomeHelperIdentity.protocolVersion else {
                    throw SetupError.outdatedHelper
                }
                return
            } catch is ConnectionLost {
                // The helper may still be starting, or its signature failed the requirement.
            }
            guard clock.now < deadline else {
                throw SetupError.notAnswering
            }
            try await Task.sleep(for: .milliseconds(500))
        }
    }

    /// What iMCP Helper says about HomeKit now, without waiting for it to be ready.
    func homeKitStatus() async throws -> HomeXPCStatus {
        let link = try await openLink()
        do {
            let reply = try await Self.ask(link, timeout: .seconds(15)) { proxy, reply in proxy.status(reply: reply) }
            return try JSONDecoder().decode(HomeXPCStatus.self, from: reply)
        } catch is ConnectionLost {
            drop(link)
            throw SetupError.notReady("it didn't answer.")
        }
    }

    /// Has iMCP Helper ask macOS for Home access, registering the helper first if needed.
    /// Only Allow in iMCP calls this, and `carryOverHomeAccess` for Home that was already on.
    func requestHomeAccess() async throws -> HomeXPCStatus {
        let link = try await openLink()
        do {
            let reply = try await Self.ask(link, timeout: .seconds(30)) { proxy, reply in
                proxy.requestHomeAccess(reply: reply)
            }
            return try JSONDecoder().decode(HomeXPCStatus.self, from: reply)
        } catch is ConnectionLost {
            drop(link)
            throw SetupError.notReady("it didn't answer.")
        }
    }

    /// Home that was on before iMCP had an Allow button already asked macOS for access,
    /// so the first launch afterwards passes that on, once. Everyone else presses Allow.
    func carryOverHomeAccess(isHomeOn: Bool) async {
        let key = "homeAccessCarriedOver"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        if isHomeOn {
            do { _ = try await requestHomeAccess() } catch {
                // The next launch tries again.
                log.error("Couldn't carry over Home access: \(error.localizedDescription, privacy: .public)")
                return
            }
        }
        UserDefaults.standard.set(true, forKey: key)
    }

    // MARK: - Terminal

    /// Asks the helper to find or run one of the person's own command-line tools.
    func terminal(_ request: TerminalRequest) async throws -> TerminalResponse {
        let link = try await openLink()
        let data = try JSONEncoder().encode(request)
        let reply: Data
        let xpcTimeout = Duration.seconds(max(request.timeoutSeconds, TerminalLimits.defaultTimeout) + 15)
        do {
            reply = try await Self.ask(link, timeout: xpcTimeout) { proxy, reply in
                proxy.terminal(data, reply: reply)
            }
        } catch is ConnectionLost {
            drop(link)
            // A lost response does not prove that a command didn't run. Never send it again.
            throw TerminalError(
                "The iMCP+ Helper connection was lost. The command may have run. Check before trying again."
            )
        }
        do { return try JSONDecoder().decode(TerminalResponse.self, from: reply) } catch {
            throw TerminalError("iMCP+ Helper returned an unreadable response.")
        }
    }

    // MARK: - Staging files for Messages

    /// Asks the helper to run one staging request, which the sandboxed app can't do itself.
    func stageFile(_ request: StageFileRequest) async throws -> StageFileResponse {
        let link = try await openLink()
        let data = try JSONEncoder().encode(request)
        let reply: Data
        do {
            reply = try await Self.ask(link, timeout: .seconds(60)) { proxy, reply in
                proxy.stageFile(data, reply: reply)
            }
        } catch is ConnectionLost {
            drop(link)
            throw EngineError("The iMCP+ Helper connection was lost. Nothing was sent.")
        }
        do { return try JSONDecoder().decode(StageFileResponse.self, from: reply) } catch {
            throw EngineError("iMCP+ Helper returned an unreadable response.")
        }
    }

    /// Asks the helper to rename one voice memo, which the sandboxed app can't write to.
    func voiceMemoRename(_ request: VoiceMemoRenameRequest) async throws -> VoiceMemoRenameResponse {
        let link = try await openLink()
        let data = try JSONEncoder().encode(request)
        let reply: Data
        do {
            reply = try await Self.ask(link, timeout: .seconds(30)) { proxy, reply in
                proxy.voiceMemoRename(data, reply: reply)
            }
        } catch is ConnectionLost {
            drop(link)
            throw EngineError(
                "The iMCP+ Helper connection was lost. Check the title with voice_memos_fetch before trying again."
            )
        }
        do { return try JSONDecoder().decode(VoiceMemoRenameResponse.self, from: reply) } catch {
            throw EngineError("iMCP+ Helper returned an unreadable response.")
        }
    }

    /// Asks the helper to sign a shortcut file, which fails with an HTTP 400 inside the sandboxed app.
    func signShortcut(_ request: ShortcutSignRequest) async throws -> ShortcutSignResponse {
        let link = try await openLink()
        let data = try JSONEncoder().encode(request)
        let reply: Data
        do {
            reply = try await Self.ask(link, timeout: .seconds(60)) { proxy, reply in
                proxy.signShortcut(data, reply: reply)
            }
        } catch is ConnectionLost {
            drop(link)
            throw EngineError("The iMCP+ Helper connection was lost. Nothing was added to Shortcuts.")
        }
        do { return try JSONDecoder().decode(ShortcutSignResponse.self, from: reply) } catch {
            throw EngineError("iMCP+ Helper returned an unreadable response.")
        }
    }

    /// Asks the helper for the colors that the person gave these Finder tags, which the sandboxed app can't read.
    func tagColors(_ names: [String]) async throws -> [String: Int] {
        let link = try await openLink()
        let data = try JSONEncoder().encode(TagColorsRequest(names: names))
        let reply: Data
        do {
            reply = try await Self.ask(link, timeout: .seconds(15)) { proxy, reply in
                proxy.tagColors(data, reply: reply)
            }
        } catch is ConnectionLost {
            drop(link)
            throw EngineError("The iMCP+ Helper connection was lost.")
        }
        let response: TagColorsResponse
        do { response = try JSONDecoder().decode(TagColorsResponse.self, from: reply) } catch {
            throw EngineError("iMCP+ Helper returned an unreadable response.")
        }
        if let error = response.error { throw EngineError(error) }
        return response.colors ?? [:]
    }

    /// Asks the helper to control playback in Music through MediaPlayer. It returns nil when the request can't have
    /// reached the helper, and throws when the connection was lost after the request was sent.
    func musicPlayback(_ request: MusicPlaybackRequest) async throws -> MusicPlaybackResponse? {
        let data = try JSONEncoder().encode(request)
        guard let link = try? await openLink() else { return nil }
        let reply: Data
        do {
            reply = try await Self.ask(link, timeout: .seconds(10)) { proxy, reply in
                proxy.musicPlayback(data, reply: reply)
            }
        } catch is ConnectionLost {
            drop(link)
            throw EngineError(
                "The iMCP+ Helper connection was lost. Music may have made the change. Check music_now_playing before trying again."
            )
        }
        do { return try JSONDecoder().decode(MusicPlaybackResponse.self, from: reply) } catch {
            throw EngineError("iMCP+ Helper returned an unreadable response.")
        }
    }

    /// Reads the helper's status until HomeKit is ready, for at most 30 seconds.
    /// It doesn't wait for access that nobody asked for, or that was refused.
    private func waitUntilReady(over connection: NSXPCConnection) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(30)
        var detail = "it didn't answer."
        while true {
            do {
                let reply = try await Self.ask(connection, timeout: .seconds(3)) { proxy, reply in
                    proxy.status(reply: reply)
                }
                let status = try JSONDecoder().decode(HomeXPCStatus.self, from: reply)
                guard status.protocolVersion == HomeHelperIdentity.protocolVersion else {
                    throw SetupError.outdatedHelper
                }
                if status.homeKitReady { return }
                if status.access == .notRequested { throw SetupError.accessNotRequested }
                if status.access == .denied { throw SetupError.accessDenied }
                detail = status.detail ?? "it is still loading."
            } catch is ConnectionLost {
                // The helper may still be starting, or its signature failed the requirement.
                detail = "it didn't answer. Check that it is signed with the same team as iMCP+."
            }
            guard clock.now < deadline else { throw SetupError.notReady(detail) }
            try await Task.sleep(for: .milliseconds(500))
        }
    }

    private func connectionInterrupted(_ interrupted: NSXPCConnection) {
        guard connection === interrupted else { return }
        // A new helper process has no HomeKit window yet.
        isHomeKitReady = false
        helperRestarted?()
    }

    private func connectionEnded(_ ended: NSXPCConnection) {
        if connection === ended {
            connection = nil
            isHomeKitReady = false
        }
    }

    private func drop(_ dropped: NSXPCConnection?) {
        guard let dropped else { return }
        if connection === dropped {
            connection = nil
            isHomeKitReady = false
        }
        dropped.invalidate()
    }
}

/// The steps of one Home read and when each began, for the log and for what a timeout says.
final class HomeCallSteps: Sendable {
    enum Step: String, Sendable {
        case connect, call, reconnect, retry
    }

    private let began = OSAllocatedUnfairLock<[(step: Step, at: ContinuousClock.Instant)]>(initialState: [])

    func begin(_ step: Step) {
        let now = ContinuousClock.now
        began.withLock { $0.append((step, now)) }
    }

    var current: Step? { began.withLock { $0.last?.step } }

    /// Each step with its milliseconds, such as "connect 0 ms, call 82 ms". The last one runs until now.
    var summary: String {
        let steps = began.withLock { $0 }
        let ends = steps.dropFirst().map(\.at) + [.now]
        return zip(steps, ends)
            .map { "\($0.step.rawValue) \($0.at.duration(to: $1).loggedMilliseconds) ms" }
            .joined(separator: ", ")
    }
}

/// Resumes a continuation once, whichever of an XPC reply and an XPC error comes first.
private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Data, Error>?

    init(_ continuation: CheckedContinuation<Data, Error>) { self.continuation = continuation }

    func resume(returning data: Data) { take()?.resume(returning: data) }
    func resume(throwing error: Error) { take()?.resume(throwing: error) }

    private func take() -> CheckedContinuation<Data, Error>? {
        lock.lock()
        defer { lock.unlock() }
        defer { continuation = nil }
        return continuation
    }
}

/// What the person approves before iMCP+ sends a change to iMCP+ Helper or the iPhone:
/// the change, and what it refers to, by name where the export has one.
enum HomeConfirmation {
    /// The window's title and button for a Home tool, such as "Run Scene" for `scenes_execute`.
    static func action(for tool: String) -> String {
        switch tool {
        case "accessories_identify": "Identify Accessory"
        case "accessories_rename": "Rename Accessory"
        case "services_rename": "Rename Service"
        case "accessories_assign_room": "Move Accessories"
        case "accessories_remove": "Remove Accessory"
        case "rooms_create": "Create Room"
        case "rooms_rename": "Rename Room"
        case "rooms_remove": "Remove Room"
        case "zones_create": "Create Zone"
        case "zones_update": "Change Zone"
        case "zones_remove": "Remove Zone"
        case "characteristics_write": "Change Accessory"
        case "scenes_create": "Create Scene"
        case "scenes_update": "Change Scene"
        case "scenes_execute": "Run Scene"
        case "scenes_remove": "Remove Scene"
        case "automations_create": "Create Automation"
        case "automations_update": "Change Automation"
        case "automations_remove": "Remove Automation"
        default: "Change Home"
        }
    }

    /// Asks the person to approve `request`, then sends the change
    /// if "Allow tools that make changes" is still on.
    ///
    /// The person can turn the setting off while the window is open,
    /// and the caller can cancel while `connect` runs,
    /// so both are checked after approval, once `connect` has finished,
    /// immediately before `send`.
    static func approve<T>(
        _ request: OutboundConfirmationRequest,
        tool: String,
        confirmer: any OutboundConfirming,
        connect: () async throws -> Void,
        areWritesEnabled: () -> Bool,
        send: () async throws -> T,
        isolation: isolated (any Actor)? = #isolation
    ) async throws -> T {
        try await confirmer.approve(request) {
            try await connect()
            guard areWritesEnabled() else { throw WritesDisabledError(tool: tool) }
            // `connect` can wait for a shared connection task, which finishes even if this call is cancelled.
            try Task.checkCancellation()
            return try await send()
        }
    }

    /// The most characters that one line of the window shows.
    /// A change with a longer line is refused rather than cut short.
    static let lineLength = 1000

    /// The most UTF-8 bytes that one line of the window shows.
    /// One character can have any number of combining marks, so `lineLength` alone doesn't limit a line.
    static let lineByteCount = 4 * lineLength

    /// The most arguments that a change can have. Each has a row in the window, and the rows don't scroll.
    static let detailCount = 10

    /// The most keys that a change can have in all of its objects.
    static let keyCount = 600

    /// The most values that a change can have, counting each string, number, true or false, null,
    /// and empty list or object in every list and object,
    /// so that the person can read the whole change before the window times out.
    /// A change with more is refused before anything is looked up.
    static let itemCount = 500

    /// The most characters that the window's body shows.
    /// A change with a longer body is refused rather than cut short.
    static let bodyLength = 20_000

    /// The most UTF-8 bytes of text from the change and the client that the window shows,
    /// in its rows and its body together.
    static let textByteCount = 4 * bodyLength

    /// Throws when `input` has more than `detailCount` arguments, `keyCount` keys, or `itemCount` values.
    static func checkItemCount(of input: [String: Value]) throws {
        let tooMany = HomeError("This change has too many parts for iMCP+ to show, so nothing was changed.")
        guard input.count <= detailCount else { throw tooMany }
        var remainingKeys = keyCount
        var remainingItems = itemCount
        func count(_ value: Value) throws {
            switch value {
            case .array(let items) where !items.isEmpty:
                try items.forEach(count)
            case .object(let object) where !object.isEmpty:
                remainingKeys -= object.count
                guard remainingKeys >= 0 else { throw tooMany }
                try object.values.forEach(count)
            default:
                remainingItems -= 1
                guard remainingItems >= 0 else { throw tooMany }
            }
        }
        try count(.object(input))
    }

    /// The identifiers in `input`, read the way the helper reads them, so any spelling of a UUID counts.
    static func identifiers(in input: [String: Value]) -> [UUID] {
        func collect(_ value: Value) -> [UUID] {
            switch value {
            case .string(let text): UUID(uuidString: text).map { [$0] } ?? []
            case .array(let items): items.flatMap(collect)
            case .object(let object): object.keys.sorted().flatMap { object[$0].map(collect) ?? [] }
            default: []
            }
        }
        return collect(.object(input))
    }

    /// Names by identifier for a change with `input`, from the export of each home that `read` returns.
    ///
    /// A failed lookup throws, so the person is never asked about a change that can't be named.
    /// What a complete export doesn't name keeps its identifier.
    static func names(
        for input: [String: Value],
        read: (_ tool: String, _ input: [String: Value]) async throws -> Value,
        isolation: isolated (any Actor)? = #isolation
    ) async throws -> Names {
        guard !identifiers(in: input).isEmpty else { return [:] }
        do {
            guard let homes = try await read("homes_list", [:]).objectValue?["homes"]?.arrayValue else {
                throw HomeError("The answer has no list of homes.")
            }
            var names = Names()
            for home in homes {
                guard let id = home.objectValue?["id"]?.stringValue else {
                    throw HomeError("The answer has a home without an identifier.")
                }
                let export = try await read("home_export", ["home": .string(id)])
                names.merge(Self.names(in: export))
            }
            return names
        } catch let error as CancellationError {
            throw error
        } catch {
            throw HomeError(
                "iMCP+ couldn't look up what this change refers to, so nothing was changed. \(error.localizedDescription)"
            )
        }
    }

    /// What a home's export says about its identifiers.
    struct Names: Equatable, ExpressibleByDictionaryLiteral {
        fileprivate(set) var names: [UUID: String]
        /// HomeKit's type of each characteristic, which unlike its description isn't in the system's language.
        fileprivate(set) var characteristicTypes: [UUID: String] = [:]
        /// The actions of each scene, as `scenes_list` gives them.
        fileprivate(set) var sceneActions: [UUID: [Value]] = [:]

        init(_ names: [UUID: String] = [:]) { self.names = names }

        init(dictionaryLiteral elements: (UUID, String)...) {
            names = Dictionary(elements) { first, _ in first }
        }

        subscript(id: UUID) -> String? { names[id] }

        fileprivate mutating func merge(_ other: Names) {
            names.merge(other.names) { first, _ in first }
            characteristicTypes.merge(other.characteristicTypes) { first, _ in first }
            sceneActions.merge(other.sceneActions) { first, _ in first }
        }

        /// What `value` means for a characteristic whose codes a person can't be expected to know,
        /// such as "Unlock" for a lock's target state 0, or `nil`.
        fileprivate func meaning(of value: Value, for characteristic: String?) -> String? {
            let code: Int?
            switch value {
            case .bool(let flag): code = flag ? 1 : 0
            case .int(let number): code = number
            case .double(let number): code = Int(exactly: number)
            default: code = nil
            }
            guard let code, let id = characteristic.flatMap(UUID.init(uuidString:)),
                let type = characteristicTypes[id]?.uppercased()
            else { return nil }
            // The raw values of HMCharacteristicTypeTargetLockMechanismState, TargetDoorState,
            // TargetSecuritySystemState and PowerState. HomeKit isn't available to the Mac app.
            let meanings: [String]
            switch type {
            case "0000001E-0000-1000-8000-0026BB765291": meanings = ["Unlock", "Lock"]
            case "00000032-0000-1000-8000-0026BB765291": meanings = ["Open", "Close"]
            case "00000067-0000-1000-8000-0026BB765291":
                meanings = ["Arm (home)", "Arm (away)", "Arm (night)", "Disarm"]
            case "00000025-0000-1000-8000-0026BB765291": meanings = ["Off", "On"]
            default: return nil
            }
            return meanings.indices.contains(code) ? meanings[code] : nil
        }
    }

    /// Names by identifier in a `home_export` result.
    ///
    /// Homes, rooms, zones, accessories, services, scenes, and automations have their own names.
    /// A characteristic is named by its accessory, its service, and what it is,
    /// such as "Front Door › Lock › Lock Target State".
    static func names(in export: Value) -> Names {
        var names = Names()
        for detail in export.objectValue?["accessories"]?.arrayValue ?? [] {
            let accessory = detail.objectValue?["accessory"]?.objectValue?["name"]?.stringValue
            for service in detail.objectValue?["services"]?.arrayValue ?? [] {
                let serviceName = service.objectValue?["service"]?.objectValue?["name"]?.stringValue
                for characteristic in service.objectValue?["characteristics"]?.arrayValue ?? [] {
                    guard let id = characteristic.objectValue?["id"]?.stringValue.flatMap(UUID.init(uuidString:))
                    else { continue }
                    let kind = characteristic.objectValue?["description"]?.stringValue
                    names.names[id] = [accessory, serviceName, kind].compactMap { $0 }.joined(separator: " › ")
                    names.characteristicTypes[id] = characteristic.objectValue?["type"]?.stringValue
                }
            }
        }
        for scene in export.objectValue?["scenes"]?.arrayValue ?? [] {
            guard let id = scene.objectValue?["id"]?.stringValue.flatMap(UUID.init(uuidString:)) else { continue }
            names.sceneActions[id] = scene.objectValue?["actions"]?.arrayValue
        }
        func walk(_ value: Value) {
            switch value {
            case .object(let object):
                if let id = object["id"]?.stringValue.flatMap(UUID.init(uuidString:)),
                    let name = object["name"]?.stringValue, names[id] == nil
                {
                    names.names[id] = name
                }
                object.values.forEach(walk)
            case .array(let items):
                items.forEach(walk)
            default:
                break
            }
        }
        walk(export)
        return names
    }

    /// The request that names the change, with names for identifiers.
    ///
    /// Each argument has a row. A list or an object, such as a scene's actions, has a row that says
    /// how much there is, and the window's body, which scrolls, has a line for each part of it.
    /// Running a scene lists the scene's own actions there too, shortened if need be.
    /// Throws when the change has too many parts, as `checkItemCount(of:)` counts them,
    /// or when a line, the body, or all of the text is too long to show in full.
    static func request(
        tool: String,
        input: [String: Value],
        names: Names,
        clientName: String?
    ) throws -> OutboundConfirmationRequest {
        try checkItemCount(of: input)
        let tooLong = HomeError("This change is too long for iMCP+ to show in full, so nothing was changed.")
        func describe(_ value: Value) -> String {
            switch value {
            case .string(let text): UUID(uuidString: text).flatMap { names[$0] }.map { "\($0) (\(text))" } ?? text
            case .bool(let flag): flag ? "true" : "false"
            case .int(let number): String(number)
            case .double(let number): String(number)
            case .array(let items): items.map(describe).joined(separator: ", ")
            case .object(let object):
                object.keys.sorted().map { "\(label(for: $0)): \(describe($0, of: object))" }
                    .joined(separator: "; ")
            case .null: "none"
            }
        }
        // A characteristic's value says what its code means, and always the code itself.
        func describe(_ key: String, of object: [String: Value]) -> String {
            guard let value = object[key] else { return "" }
            guard key == "value",
                let meaning = names.meaning(of: value, for: object["characteristic"]?.stringValue)
            else { return describe(value) }
            return "\(meaning) (\(describe(value)))"
        }
        func line(_ text: String) throws -> String {
            let line = OutboundConfirmationRequest.sanitized(text, maxLength: .max)
            guard line.utf8.count <= lineByteCount, line.count <= lineLength else { throw tooLong }
            return line
        }
        var details: [OutboundConfirmationRequest.Detail] = []
        var sections: [String] = []
        for key in input.keys.sorted() {
            guard let value = input[key] else { continue }
            let label = label(for: key)
            let summary: String
            switch value {
            case .array(let items) where !items.isEmpty:
                summary = "\(items.count), listed below"
                let lines = try items.enumerated().map { try line("\($0.offset + 1). \(describe($0.element))") }
                sections.append((["\(label):"] + lines).joined(separator: "\n"))
            case .array:
                summary = "none"
            case .object(let object) where !object.isEmpty:
                summary = "Listed below"
                let lines = try object.keys.sorted().map {
                    try line("\(Self.label(for: $0)): \(describe($0, of: object))")
                }
                sections.append((["\(label):"] + lines).joined(separator: "\n"))
            default:
                summary = try line(describe(key, of: input))
            }
            details.append(.init(label: label, value: summary, maxLength: lineLength))
        }
        if tool == "scenes_execute", let id = input["scene"]?.stringValue.flatMap(UUID.init(uuidString:)),
            let actions = names.sceneActions[id], !actions.isEmpty
        {
            sections.append(Self.section(forActions: actions, names: names))
        }
        let body = sections.isEmpty ? nil : sections.joined(separator: "\n\n")
        guard (body?.count ?? 0) <= bodyLength else { throw tooLong }
        let request = OutboundConfirmationRequest(
            action: action(for: tool),
            clientName: clientName,
            details: details,
            body: body
        )
        // The labels and the client's name are cut to a number of characters, which can still be many bytes.
        let lines = [request.clientName ?? ""] + request.details.flatMap { [$0.label, $0.value] }
        guard lines.allSatisfy({ $0.utf8.count <= lineByteCount }),
            lines.reduce(request.body?.utf8.count ?? 0, { $0 + $1.utf8.count }) <= textByteCount
        else { throw tooLong }
        return request
    }

    /// The most characters of a scene's actions that the window shows.
    private static let sceneLength = bodyLength / 4

    /// A line for each action of a scene that is about to run.
    /// The person made or approved the scene, so what doesn't fit is counted rather than refused.
    private static func section(forActions actions: [Value], names: Names) -> String {
        var lines = ["What it does:"]
        var length = 0
        for (index, action) in actions.enumerated() {
            let object = action.objectValue ?? [:]
            var text = "Something that iMCP+ can't describe"
            if object["supported"] != .bool(false), let id = object["characteristic"]?.stringValue {
                let name = UUID(uuidString: id).flatMap { names[$0] } ?? object["accessoryName"]?.stringValue ?? id
                let target = object["target"] ?? .null
                let code: String
                switch target {
                case .string(let string): code = string
                case .bool(let flag): code = flag ? "true" : "false"
                case .int(let number): code = String(number)
                case .double(let number): code = number.formatted(.number.grouping(.never))
                default: code = "a value that iMCP+ can't show"
                }
                let meaning = names.meaning(of: target, for: id)
                text = "\(name): \(meaning.map { "\($0) (\(code))" } ?? code)"
            }
            let line = OutboundConfirmationRequest.sanitized("\(index + 1). \(text)", maxLength: 300)
            length += line.utf8.count
            guard length <= sceneLength else {
                lines.append("And \(actions.count - index) more, which don't fit here.")
                break
            }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }

    /// A label for an argument, such as "Add Rooms" for `add_rooms`.
    private static func label(for key: String) -> String {
        key.split(separator: "_").map { $0.capitalized }.joined(separator: " ")
    }
}
