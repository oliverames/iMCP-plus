import CryptoKit
import Foundation
import MCP
import OSLog
import os

private let log = Logger.server

// MARK: - Tailnet node

/// What iMCP needs to start its own node on a tailnet.
struct TailnetNodeConfiguration: Equatable, Sendable {
    /// The name that the node asks for on the tailnet.
    var hostname: String
    /// The directory where the node keeps its keys and state.
    var stateDirectory: URL
    /// A key that logs the node in without a browser.
    /// iMCP uses it for one start and doesn't keep it.
    var authKey: String?
}

/// iMCP's own node on a tailnet.
///
/// The app uses an embedded Tailscale node;
/// tests use a fake, so that they don't need a tailnet.
protocol TailnetNode: Sendable {
    func status() async throws -> TailnetStatus
    /// The device and user at a tailnet IP address.
    func whois(_ address: String) async throws -> TailnetPeer
    /// Listens for TCP connections on one of the node's tailnet addresses.
    func listen(on address: String, port: UInt16) async throws -> any TailnetListener
    func logout() async throws
    /// Publishes the node on the internet through Tailscale Funnel,
    /// forwarding HTTPS connections to `127.0.0.1` at the port.
    /// Returns the node's public host name.
    func enableFunnel(localPort: UInt16) async throws -> String
    /// Stops Funnel and clears its saved configuration.
    func disableFunnel() async throws
    /// Stops the node.
    /// The node's listeners and connections close.
    func close() async
}

protocol TailnetListener: Sendable {
    /// The next connection.
    /// Throws when the listener closes.
    func accept() async throws -> any TailnetConnection
}

/// A TCP connection that a peer opened to the node.
protocol TailnetConnection: MobileByteStream {
    /// The peer's tailnet IP address, without a port.
    var remoteAddress: String? { get }
}

/// The node itself, once it's on the tailnet.
struct TailnetSelf: Equatable, Sendable {
    var stableID: String
    var userID: Int64
    var ipv4Address: String
    var ipv6Address: String?
    /// The MagicDNS name, without the trailing dot.
    var dnsName: String?
    var isTagged: Bool

    /// The names that clients can use for the node in the `Host` header.
    var hostNames: [String] {
        var names = [ipv4Address]
        if let dnsName {
            names.append(dnsName)
            if let label = dnsName.split(separator: ".").first {
                names.append(String(label))
            }
        }
        return names
    }
}

/// The device and user at a tailnet address.
struct TailnetPeer: Equatable, Sendable {
    var stableID: String
    var deviceName: String
    var userID: Int64
    var isTagged: Bool
}

/// The parts of a node's status that iMCP reads.
struct TailnetStatus: Equatable, Sendable {
    enum State: Equatable, Sendable {
        case starting
        /// The node needs its owner to log in at the URL,
        /// once the control server provides one.
        case needsLogin(URL?)
        /// An admin of the tailnet must approve the node.
        case needsApproval
        case running(TailnetSelf)
        case stopped
    }

    var state: State
    /// The host names of the other nodes, by stable ID.
    var peerNames: [String: String] = [:]
    /// Whether the tailnet policy grants this node the `funnel` capability, when reported in status JSON.
    var funnelCapabilityGranted: Bool? = nil
    /// When the node's sign-in ends, or `nil` if it doesn't.
    var keyExpiry: Date? = nil

    init(state: State, peerNames: [String: String] = [:], funnelCapabilityGranted: Bool? = nil) {
        self.state = state
        self.peerNames = peerNames
        self.funnelCapabilityGranted = funnelCapabilityGranted
    }

    /// Reads the JSON encoding of a node's `ipnstate.Status`.
    init(json data: Data) throws {
        struct Node: Decodable {
            var ID: String?
            var HostName: String?
            var DNSName: String?
            var TailscaleIPs: [String]?
            var UserID: Int64?
            var Tags: [String]?
            var Capabilities: [String]?
            var KeyExpiry: String?
        }
        struct Status: Decodable {
            var BackendState: String
            var AuthURL: String?
            var TailscaleIPs: [String]?
            var selfNode: Node?
            var Peer: [String: Node]?

            enum CodingKeys: String, CodingKey {
                case BackendState, AuthURL, TailscaleIPs, Peer
                case selfNode = "Self"
            }
        }

        let status = try JSONDecoder().decode(Status.self, from: data)
        for peer in (status.Peer ?? [:]).values {
            if let id = peer.ID, !id.isEmpty, let name = peer.HostName, !name.isEmpty {
                peerNames[id] = name
            }
        }

        switch status.BackendState {
        case "NeedsLogin":
            let url = status.AuthURL.flatMap { $0.isEmpty ? nil : URL(string: $0) }
            state = .needsLogin(url)
        case "NeedsMachineAuth":
            state = .needsApproval
        case "Stopped":
            state = .stopped
        case "Running":
            let addresses = status.selfNode?.TailscaleIPs ?? status.TailscaleIPs ?? []
            guard let node = status.selfNode,
                let stableID = node.ID, !stableID.isEmpty,
                let userID = node.UserID, userID != 0,
                let ipv4 = addresses.first(where: { $0.contains(".") })
            else {
                state = .starting
                return
            }
            let dnsName = node.DNSName.map { $0.hasSuffix(".") ? String($0.dropLast()) : $0 }
            if let capabilities = node.Capabilities {
                funnelCapabilityGranted = capabilities.contains {
                    $0 == "funnel" || $0.hasSuffix("/funnel")
                }
            }
            keyExpiry = node.KeyExpiry.flatMap {
                (try? Date($0, strategy: .iso8601))
                    ?? (try? Date($0, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
            }
            state = .running(
                TailnetSelf(
                    stableID: stableID,
                    userID: userID,
                    ipv4Address: ipv4,
                    ipv6Address: addresses.first { $0.contains(":") },
                    dnsName: dnsName?.isEmpty == false ? dnsName : nil,
                    isTagged: !(node.Tags ?? []).isEmpty
                )
            )
        default:
            state = .starting
        }
    }
}

// MARK: - Remote access server

/// Serves MCP over HTTP to the owner's other devices on their tailnet.
///
/// iMCP runs its own Tailscale node, so the server's address belongs only to iMCP.
/// The server listens only on that node's tailnet IPv4 address.
/// Each request must come from an untagged device
/// that belongs to the same Tailscale user as the node,
/// and must carry an access token.
/// Sessions follow the 2025-11-25 Streamable HTTP transport.
///
/// When public access is on, the node also serves the internet through Tailscale Funnel.
/// Funnel forwards each request to a listener on 127.0.0.1,
/// which can't tell who sent it, so those requests get none of the tailnet's trust.
/// See `FunnelPolicy`.
/// What it takes to start a client's session again. The ID alone opens nothing: every request also needs its token.
struct RemoteSessionRecords: @unchecked Sendable {
    struct Record: Codable {
        let tokenID: UUID
        let deviceID: String?
        /// The client's own initialize request.
        let initialize: Data
        let startedAt: Date
    }

    static let key = "remoteSessions"
    static let maximumCount = 256
    static let maximumInitializeSize = 16_384
    var defaults: UserDefaults = .standard
    private let cache = OSAllocatedUnfairLock<(raw: Data, records: [String: Record])?>(initialState: nil)

    private var all: [String: Record] {
        guard let raw = defaults.data(forKey: Self.key) else {
            cache.withLock { $0 = nil }
            return [:]
        }
        if let hit = cache.withLock({ $0?.raw == raw ? $0?.records : nil }) {
            return hit
        }
        let decoded = (try? JSONDecoder().decode([String: Record].self, from: raw)) ?? [:]
        cache.withLock { $0 = (raw, decoded) }
        return decoded
    }

    private func save(_ records: [String: Record]) {
        guard let raw = try? JSONEncoder().encode(records) else { return }
        defaults.set(raw, forKey: Self.key)
        cache.withLock { $0 = (raw, records) }
    }

    func record(_ id: String) -> Record? { all[id] }

    func remember(_ record: Record, as id: String) {
        guard record.initialize.count <= Self.maximumInitializeSize else { return }
        var records = all
        records[id] = record
        for (old, _) in records.sorted(by: { $0.value.startedAt > $1.value.startedAt }).dropFirst(Self.maximumCount) {
            records[old] = nil
        }
        save(records)
    }

    func forget(where predicate: (String, Record) -> Bool) {
        let records = all
        let kept = records.filter { !predicate($0.key, $0.value) }
        if kept.count != records.count { save(kept) }
    }
}

private struct FixedSessionID: SessionIDGenerator {
    let id: String
    func makeSessionID() -> String { id }
}

actor RemoteAccessServer {
    enum State: Equatable, Sendable {
        case off
        case starting
        /// The node needs its owner to log in at the URL,
        /// or is waiting for the control server to provide one.
        case needsLogin(URL?)
        /// An admin of the tailnet must approve the node.
        case needsApproval
        case running(Endpoint)
        case loggingOut
        case failed(String)

        /// The state's name without its values,
        /// so that logs don't include a login URL or an error message.
        var name: String {
            switch self {
            case .off: "off"
            case .starting: "starting"
            case .needsLogin: "needsLogin"
            case .needsApproval: "needsApproval"
            case .running: "running"
            case .loggingOut: "loggingOut"
            case .failed: "failed"
            }
        }
    }

    /// Where clients reach the server.
    struct Endpoint: Equatable, Sendable {
        var url: String
        /// The node's MagicDNS name.
        var dnsName: String?
        var ipv4Address: String
        var ipv6Address: String?
        var funnel: Funnel = .off
        /// Whether the tailnet policy reports the `funnel` capability for this node.
        var funnelCapabilityGranted: Bool? = nil
        /// The public WebSocket URL for iMCP for iOS when Funnel is active.
        var mobileWebSocketURL: String? = nil
        /// When the node's Tailscale sign-in ends, or `nil` if it doesn't.
        var signInExpires: Date? = nil
    }

    /// Whether the server is open to the internet.
    enum Funnel: Equatable, Sendable {
        case off
        /// The URL that anyone on the internet can use, with a token.
        case active(url: String)
        /// Funnel didn't start. The tailnet server keeps running.
        case failed(String)
    }

    /// State of the loopback listener that the Cloudflare tunnel leads to (`127.0.0.1:<port>`).
    enum PublicLoopbackState: Equatable, Sendable {
        case stopped
        case listening(port: UInt16)
        case failed(String)
    }

    struct Configuration: Equatable, Sendable {
        var isEnabled: Bool
        var port: UInt16
        var hostname: String
        /// Whether to also serve the internet through Tailscale Funnel.
        var funnelEnabled = false
        /// The public hostname served through Cloudflare Tunnel, when Cloudflare Tunnel is enabled.
        var cloudflareHostname: String? = nil
        /// More hostnames that the same Cloudflare tunnel serves, such as its earlier addresses.
        var cloudflareAliasHostnames: [String] = []
        /// Optional TCP port on the tailnet address for direct iPhone/iPad connections.
        var mobilePort: UInt16? = nil
    }

    static let defaultPort: UInt16 = 4627
    static let maximumConnections = 32
    /// How many remote sessions are kept. An AI app such as claude.ai starts a new one every few
    /// minutes and rarely ends the old one, so a low limit drops sessions that are still in use.
    static let maximumSessions = 128
    /// How long a session with no requests and no open streams lasts.
    static let sessionIdleTimeout: TimeInterval = 60 * 60
    /// How often iMCP reads the node's status while the node is on the tailnet.
    static let refreshInterval: Duration = .seconds(15)
    /// How often iMCP reads the node's status while it starts or waits for a login.
    static let startingRefreshInterval: Duration = .seconds(1)

    private struct Session {
        let tokenID: UUID
        /// The stable ID of the device that started the session.
        let deviceID: String?
        let transport: StatefulHTTPServerTransport
        let server: MCP.Server
        let calls: ConnectionToolCalls
        var lastActivity: Date
        var openStreams: Int
        /// Requests received and not yet answered.
        var pendingCalls = 0
        /// Whether the next answered request also tells the client that the tool list changed.
        var announcesToolList = false
        /// Whether the session was started again under the ID of one that iMCP+ lost.
        let isRestored: Bool
    }

    /// The server that answers the requests of one caller that carry no session (MCP 2026-07-28 and later).
    private struct StatelessServer {
        let transport: StatelessHTTPServerTransport
        let server: MCP.Server
        let calls: ConnectionToolCalls
        var lastActivity: Date
    }

    /// A caller has one stateless server for each public name it uses, because the server names that site and its icons.
    private struct StatelessKey: Hashable {
        /// The access token or OAuth grant.
        let callerID: UUID
        /// The public name, or `nil` on the tailnet.
        let host: String?
    }

    private let tokenStore: AccessTokenStore
    private let stateDirectory: URL
    private let makeNode: @Sendable (TailnetNodeConfiguration) async throws -> any TailnetNode
    private let makeSessionServer: @Sendable (UUID, ConnectionToolCalls) async -> MCP.Server?
    /// A digest of the tool list a token or grant is offered now, or `nil` when it can't be told.
    private let toolListDigest: (@Sendable (UUID) async -> String?)?
    /// Where the digest of the list each token last fetched is kept. A grant keeps its own, which the Macs share.
    /// A grant whose app last fetched the list from an earlier iMCP still has it here.
    private let toolListDefaults: UserDefaults
    /// The sessions clients may still hold, kept across restarts so that an update doesn't cut them off.
    private let sessionRecords: RemoteSessionRecords?
    /// Sessions being restored, so that requests arriving together restore one only once.
    private var restoringSessions: [String: Task<Void, Never>] = [:]
    static let fetchedToolListsKey = "remoteToolListsFetched"
    /// How long iMCP trusts a whois answer before it asks again.
    private let peerLifetime: TimeInterval
    private let idleSessionTimeout: TimeInterval
    private let lateAnswerDelay: Duration
    private let makeLocalListener: @Sendable (PublicRoute) async throws -> any LocalForwardListener
    /// The OAuth authorization server for public access.
    private let oauthEndpoints: OAuthEndpoints

    private var configuration = Configuration(isEnabled: false, port: defaultPort, hostname: "")
    private var stateHandler: (@Sendable (State) -> Void)?
    private var tokenUsageHandler: (@Sendable () -> Void)?
    private var sessionStartedHandler: (@Sendable (ConnectionNotificationInfo) -> Void)?
    private var publicLoopbackHandler: (@Sendable (PublicLoopbackState) -> Void)?
    private var mobileTCPHandler: (@Sendable (any TailnetConnection) async -> Void)?
    private var mobileWebSocketHandler: (@Sendable (any MobileFrameWire, MobileTransportMode) async -> Void)?
    private var isMobileListening = false
    private var mobileConnections: [UUID: Task<Void, Never>] = [:]
    private var state: State = .off {
        didSet {
            guard state != oldValue else { return }
            log.info("Remote access state: \(self.state.name, privacy: .public)")
            stateHandler?(state)
        }
    }

    /// Counts node starts, so that work for a stopped node can tell that it's stale.
    private var generation = 0
    private var node: (any TailnetNode)?
    private var monitorTask: Task<Void, Never>?
    /// The node's identity, while the server listens on its address.
    private var identity: TailnetSelf?
    private var isListening = false
    /// The tasks that serve open connections.
    private var connections: [UUID: Task<Void, Never>] = [:]
    /// A connection that came through a public loopback listener.
    private struct PublicConnection {
        /// What the connection's current request has shown. One connection can carry the requests of several
        /// senders, because Cloudflare reuses it, so an earlier request says nothing about the next one.
        enum Standing {
            case unproven
            /// The request had a good token, or a paired phone proved itself.
            case proven
            /// Every slot was taken, so its request gets a 503.
            case refused
        }

        var standing: Standing
        /// Whether it took a slot that only a request with a token may use.
        var isReserved: Bool
        var task: Task<Void, Never>?
    }

    /// What one public route has open and counts, so that traffic on one route takes nothing from the other.
    private final class PublicRouteState {
        /// Counts listener stops, so that a listener that was starting then can tell that it's stale.
        var generation = 0
        var listener: (any LocalForwardListener)?
        var startingListener: Task<any LocalForwardListener, any Swift.Error>?
        var connections: [UUID: PublicConnection] = [:]
        /// Phones that connected and haven't proved yet that they're paired, oldest first.
        var unfinishedHandshakes: [UUID] = []
        /// Failed token counts, one per sender address where it's known (Cloudflare), and shared where it isn't (Funnel).
        var failedAuth = KeyedAuthLimiter()
        /// Following a paragraph's web link needs no token, and each one reads a note.
        var paragraphLinks = KeyedAuthLimiter(maximumFailures: 30)

        func connectionCount(_ standing: PublicConnection.Standing) -> Int {
            connections.values.count { $0.standing == standing }
        }
    }

    private let cloudflareRoute = PublicRouteState()
    private let funnelRoute = PublicRouteState()
    /// The node's public name, while Tailscale Funnel is on.
    private var tailscaleFunnelHost: String?
    /// The public hostname served through Cloudflare Tunnel, while Cloudflare Tunnel is on.
    private var cloudflareHost: String?
    /// More hostnames served through Cloudflare Tunnel, while it's on.
    private var cloudflareAliasHosts: Set<String> = []
    private var funnelState: Funnel = .off
    /// Whether this node start already turned Funnel on or decided not to.
    private var funnelConfigured = false
    /// Whether this node start already cleared the Funnel configuration that an earlier run left.
    private var funnelCleared = false
    /// Whether this node start asked for Funnel, so that a later stop clears what the request may have saved.
    private var funnelRequested = false
    /// The request to turn Funnel on, while it's in flight.
    private var funnelEnableTask: Task<String, any Error>?
    private var peers: [String: (peer: TailnetPeer?, expires: Date)] = [:]
    private var sessions: [String: Session] = [:]
    private var statelessServers: [StatelessKey: StatelessServer] = [:]
    /// Stateless servers that are starting, so that requests arriving together start one only once.
    private var startingStatelessServers: [StatelessKey: Task<MCP.HTTPResponse?, Never>] = [:]
    /// Counts the times that every session closed,
    /// so that a session that was starting then can tell that it's stale.
    private var sessionEpoch = 0
    /// Counts the times that only the tailnet's sessions closed.
    private var tailnetEpoch = 0
    /// Sessions that are starting, which count toward the session limit.
    private var pendingSessions = 0

    init(
        tokenStore: AccessTokenStore,
        stateDirectory: URL,
        makeNode: @escaping @Sendable (TailnetNodeConfiguration) async throws -> any TailnetNode,
        makeSessionServer: @escaping @Sendable (UUID) async -> MCP.Server?,
        toolListDigest: (@Sendable (UUID) async -> String?)? = nil,
        toolListDefaults: UserDefaults = .standard,
        sessionRecords: RemoteSessionRecords? = RemoteSessionRecords(),
        peerLifetime: TimeInterval = 60,
        idleSessionTimeout: TimeInterval = RemoteAccessServer.sessionIdleTimeout,
        lateAnswerDelay: Duration = .seconds(20),
        makeLocalListener: @escaping @Sendable (PublicRoute) async throws -> any LocalForwardListener = { _ in
            try await LoopbackListener.start()
        },
        oauth: OAuthAuthority = .shared
    ) {
        self.init(
            tokenStore: tokenStore,
            stateDirectory: stateDirectory,
            makeNode: makeNode,
            makeSessionServerWithCalls: { tokenID, _ in await makeSessionServer(tokenID) },
            toolListDigest: toolListDigest,
            toolListDefaults: toolListDefaults,
            sessionRecords: sessionRecords,
            peerLifetime: peerLifetime,
            idleSessionTimeout: idleSessionTimeout,
            lateAnswerDelay: lateAnswerDelay,
            makeLocalListener: makeLocalListener,
            oauth: oauth
        )
    }

    init(
        tokenStore: AccessTokenStore,
        stateDirectory: URL,
        makeNode: @escaping @Sendable (TailnetNodeConfiguration) async throws -> any TailnetNode,
        makeSessionServerWithCalls: @escaping @Sendable (UUID, ConnectionToolCalls) async -> MCP.Server?,
        toolListDigest: (@Sendable (UUID) async -> String?)? = nil,
        toolListDefaults: UserDefaults = .standard,
        sessionRecords: RemoteSessionRecords? = RemoteSessionRecords(),
        peerLifetime: TimeInterval = 60,
        idleSessionTimeout: TimeInterval = RemoteAccessServer.sessionIdleTimeout,
        lateAnswerDelay: Duration = .seconds(20),
        makeLocalListener: @escaping @Sendable (PublicRoute) async throws -> any LocalForwardListener = { _ in
            try await LoopbackListener.start()
        },
        oauth: OAuthAuthority = .shared
    ) {
        self.oauthEndpoints = OAuthEndpoints(authority: oauth)
        self.tokenStore = tokenStore
        self.stateDirectory = stateDirectory
        self.makeNode = makeNode
        self.makeSessionServer = makeSessionServerWithCalls
        self.toolListDigest = toolListDigest
        self.toolListDefaults = toolListDefaults
        self.sessionRecords = sessionRecords
        self.peerLifetime = peerLifetime
        self.idleSessionTimeout = idleSessionTimeout
        self.lateAnswerDelay = lateAnswerDelay
        self.makeLocalListener = makeLocalListener
    }

    func setHandlers(
        state: @escaping @Sendable (State) -> Void,
        tokenUsage: @escaping @Sendable () -> Void
    ) {
        stateHandler = state
        tokenUsageHandler = tokenUsage
        state(self.state)
    }

    /// Sets how iMCP learns that a remote client started a session, so it can tell the owner.
    func setSessionStartedHandler(_ handler: (@Sendable (ConnectionNotificationInfo) -> Void)?) {
        sessionStartedHandler = handler
    }

    /// Sets how iMCP notifies the Cloudflare tunnel controller when its loopback listener starts or stops.
    func setPublicLoopbackHandler(_ handler: (@Sendable (PublicLoopbackState) -> Void)?) {
        publicLoopbackHandler = handler
        if let port = cloudflareRoute.listener?.port, cloudflareHost != nil {
            handler?(.listening(port: port))
        }
    }

    /// Sets how iMCP asks its owner to approve an app that wants public access through OAuth.
    func setOAuthApprovalHandler(_ handler: OAuthEndpoints.ApprovalHandler?) {
        oauthEndpoints.setApprovalHandler(handler)
    }

    /// Sets how iMCP closes the owner's prompt for a request that a newer one from the same app replaced.
    func setOAuthCancelHandler(_ handler: OAuthEndpoints.CancelHandler?) {
        oauthEndpoints.setCancelHandler(handler)
    }

    /// Sets how iMCP trades sign-ins with the owner's other Macs right away, rather than at the next regular sync.
    func setPeerSyncHandler(_ handler: OAuthEndpoints.PeerSyncHandler?) {
        oauthEndpoints.setPeerSyncHandler(handler)
    }

    /// Sets the handlers for iPhone/iPad connections over Tailscale VPN and public WebSockets.
    func setMobileHandlers(
        tcp: (@Sendable (any TailnetConnection) async -> Void)?,
        webSocket: (@Sendable (any MobileFrameWire, MobileTransportMode) async -> Void)?
    ) {
        mobileTCPHandler = tcp
        mobileWebSocketHandler = webSocket
    }

    /// Starts the node when remote access is on, and stops it when it's off.
    /// A change to the port or host name restarts the node; a Cloudflare hostname change updates only the public pipeline.
    func configure(_ configuration: Configuration) async {
        guard configuration != self.configuration else { return }
        let previous = self.configuration
        self.configuration = configuration

        let tailscaleChanged =
            configuration.isEnabled != previous.isEnabled
            || configuration.port != previous.port
            || configuration.hostname != previous.hostname
            || configuration.funnelEnabled != previous.funnelEnabled
            || configuration.mobilePort != previous.mobilePort

        let normalizedCloudflare = configuration.cloudflareHostname
            .map(FunnelPolicy.normalizedHost)
            .flatMap { $0.isEmpty ? nil : $0 }
        cloudflareHost = normalizedCloudflare
        cloudflareAliasHosts =
            normalizedCloudflare == nil
            ? []
            : Set(configuration.cloudflareAliasHostnames.map(FunnelPolicy.normalizedHost).filter { !$0.isEmpty })

        if tailscaleChanged {
            if configuration.isEnabled {
                await startNode()
            } else {
                await stopNode()
                state = .off
            }
        }

        await syncCloudflareListener()
    }

    func stop() async {
        var off = configuration
        off.isEnabled = false
        off.cloudflareHostname = nil
        off.cloudflareAliasHostnames = []
        await configure(off)
    }

    // MARK: Node

    /// Starts the node again with an auth key, which logs it in without a browser.
    func logIn(authKey: String) async {
        guard configuration.isEnabled else { return }
        await startNode(authKey: authKey)
    }

    /// Starts the node again, such as to get a new login URL.
    func restartNode() async {
        guard configuration.isEnabled else { return }
        await startNode()
    }

    /// Logs the node out of the tailnet and starts it again, ready for another login.
    func logOut() async {
        guard configuration.isEnabled, let node else { return }
        let current = generation
        state = .loggingOut
        await closeTailnetSessions()
        do {
            try await node.logout()
        } catch {
            log.error("Couldn't log the remote access node out: \(error)")
            guard current == generation else { return }
            state = .failed("iMCP+ couldn't log out of Tailscale: \(error.localizedDescription)")
            return
        }
        // A new start asks the control server for a new login URL.
        guard current == generation else { return }
        await startNode()
    }

    private func startNode(authKey: String? = nil) async {
        await stopNode()
        guard configuration.port != 0 else {
            state = .failed("Choose a port from 1 to 65535.")
            return
        }
        state = .starting
        let current = generation
        let nodeConfiguration = TailnetNodeConfiguration(
            hostname: configuration.hostname,
            stateDirectory: stateDirectory,
            authKey: authKey
        )
        monitorTask = Task { [weak self] in
            await self?.runNode(nodeConfiguration, generation: current)
        }
    }

    private func stopNode() async {
        generation += 1
        monitorTask?.cancel()
        monitorTask = nil
        let node = self.node
        self.node = nil
        identity = nil
        isListening = false
        isMobileListening = false
        peers.removeAll()
        // A cancelled connection ends its stream and handles no more requests.
        // Each task closes its own connection, because closing it during a read isn't safe.
        for task in connections.values { task.cancel() }
        for task in mobileConnections.values { task.cancel() }
        // A request in flight can still save its configuration, so let it finish before clearing.
        if let pending = funnelEnableTask {
            _ = try? await pending.value
        }
        let hadFunnel = tailscaleFunnelHost != nil || funnelRequested
        tailscaleFunnelHost = nil
        funnelState = .off
        funnelConfigured = false
        funnelCleared = false
        funnelRequested = false
        shutdownPublicListener(for: .funnel)
        await closeTailnetSessions()
        if hadFunnel {
            // Funnel's configuration is saved with the node, so clear it,
            // or the public name would keep forwarding to a port that another process could take.
            await clearFunnel(node)
        }
        await node?.close()
    }

    private func runNode(_ nodeConfiguration: TailnetNodeConfiguration, generation current: Int) async {
        let node: any TailnetNode
        do {
            node = try await makeNode(nodeConfiguration)
        } catch {
            log.error("Remote access node failed to start: \(error)")
            guard current == generation else { return }
            state = .failed("iMCP+ couldn't start its Tailscale node: \(error.localizedDescription)")
            return
        }
        guard current == generation, !Task.isCancelled else {
            await node.close()
            return
        }
        self.node = node

        while current == generation, !Task.isCancelled {
            await refresh(node, generation: current)
            await revalidatePeers(node, generation: current)
            await closeIdleSessions()
            try? await Task.sleep(for: identity == nil ? Self.startingRefreshInterval : Self.refreshInterval)
        }
    }

    private func refresh(_ node: any TailnetNode, generation current: Int) async {
        let status: TailnetStatus
        do {
            status = try await node.status()
        } catch {
            log.error("Couldn't read the remote access node's status: \(error)")
            guard current == generation else { return }
            state = .failed("iMCP+ couldn't read its Tailscale node's status: \(error.localizedDescription)")
            return
        }
        guard current == generation, state != .loggingOut else { return }

        guard case .running(let me) = status.state else {
            if identity != nil {
                // The node left the tailnet, such as when its key expired.
                identity = nil
                peers.removeAll()
                await closeTailnetSessions()
            }
            switch status.state {
            case .needsLogin(let url): state = .needsLogin(url)
            case .needsApproval: state = .needsApproval
            case .starting, .stopped, .running: state = .starting
            }
            return
        }

        // An earlier run may have left Funnel on. Clear it before anything can return early.
        if !funnelCleared {
            funnelCleared = true
            await clearFunnel(node)
            guard current == generation else { return }
        }

        guard !me.isTagged else {
            if identity != nil {
                identity = nil
                peers.removeAll()
                await closeTailnetSessions()
            }
            state = .failed(
                "This node has tags, so iMCP+ can't tell which user owns it. Log out, then log in with your own account."
            )
            return
        }
        if let identity, identity != me {
            if identity.ipv4Address != me.ipv4Address {
                // The listener can't move to another address, so start over.
                await startNode()
                return
            }
            peers.removeAll()
            await closeTailnetSessions()
        }
        identity = me

        if !isListening {
            do {
                let listener = try await node.listen(on: me.ipv4Address, port: configuration.port)
                guard current == generation else { return }
                isListening = true
                acceptConnections(from: listener, node: node, generation: current)
                log.notice("Remote access listening on \(me.ipv4Address, privacy: .public):\(self.configuration.port)")
            } catch {
                log.error("Remote access listener failed: \(error)")
                guard current == generation else { return }
                state = .failed("iMCP+ couldn't listen on port \(configuration.port): \(error.localizedDescription)")
                return
            }
        }

        if !isMobileListening, let mobilePort = configuration.mobilePort, mobilePort > 0, mobileTCPHandler != nil {
            do {
                let mobileListener = try await node.listen(on: me.ipv4Address, port: mobilePort)
                guard current == generation else { return }
                isMobileListening = true
                acceptMobileConnections(from: mobileListener, node: node, generation: current)
                log.notice("Mobile tailnet listener active on \(me.ipv4Address, privacy: .public):\(mobilePort)")
            } catch {
                log.error("Mobile tailnet listener failed: \(error)")
            }
        }

        let needsFunnelRetry =
            configuration.funnelEnabled && tailscaleFunnelHost == nil && funnelEnableTask == nil
            && status.funnelCapabilityGranted == true
        // Tailscale accepts the setting without this permission, but then nobody can reach the address.
        // `nil` means that the status didn't say, so try.
        if configuration.funnelEnabled, status.funnelCapabilityGranted == false, funnelEnableTask == nil {
            funnelConfigured = false
            funnelState = .failed(
                "Your Tailscale policy doesn't let this Mac use Funnel. Allow it in Tailscale, and iMCP+ tries again."
            )
            if tailscaleFunnelHost != nil {
                tailscaleFunnelHost = nil
                await clearFunnel(node)
                guard current == generation else { return }
                shutdownPublicListener(for: .funnel)
            }
        } else if !funnelConfigured || needsFunnelRetry {
            funnelConfigured = true
            if configuration.funnelEnabled {
                await startFunnel(node, generation: current)
                guard current == generation else { return }
            }
        }

        let host = me.dnsName ?? me.ipv4Address
        state = .running(
            Endpoint(
                url: "http://\(host):\(configuration.port)/mcp",
                dnsName: me.dnsName,
                ipv4Address: me.ipv4Address,
                ipv6Address: me.ipv6Address,
                funnel: funnelState,
                funnelCapabilityGranted: status.funnelCapabilityGranted,
                mobileWebSocketURL: tailscaleFunnelHost.map(FunnelPolicy.mobileWebSocketURL(host:)),
                signInExpires: status.keyExpiry
            )
        )
    }

    /// Re-reads the live Tailscale node status right away, retrying Funnel if the tailnet now allows it.
    func refreshStatusNow() async {
        guard let node else { return }
        await refresh(node, generation: generation)
    }

    // MARK: Public Loopback & Funnel

    private func routeState(_ route: PublicRoute) -> PublicRouteState {
        switch route {
        case .cloudflare: cloudflareRoute
        case .funnel: funnelRoute
        }
    }

    private func ensurePublicListener(for route: PublicRoute) async throws -> any LocalForwardListener {
        let state = routeState(route)
        if let existing = state.listener { return existing }
        // Requests that arrive together must share one listener.
        if let starting = state.startingListener { return try await starting.value }
        let current = state.generation
        let starting = Task { try await openPublicListener(for: route, generation: current) }
        state.startingListener = starting
        defer {
            // After a stop, the start in the state is a newer one.
            if state.generation == current { state.startingListener = nil }
        }
        return try await starting.value
    }

    private func openPublicListener(
        for route: PublicRoute,
        generation current: Int
    ) async throws -> any LocalForwardListener {
        let local = try await makeLocalListener(route)
        let state = routeState(route)
        guard current == state.generation else {
            local.shutdown()
            throw CancellationError()
        }
        state.listener = local
        // Accept first, so that no public request meets a closed port.
        acceptFunnelConnections(from: local, route: route, publicGeneration: current)
        return local
    }

    private func shutdownPublicListener(for route: PublicRoute) {
        let state = routeState(route)
        state.generation += 1
        for connection in state.connections.values { connection.task?.cancel() }
        state.listener?.shutdown()
        state.listener = nil
        state.startingListener = nil
        state.failedAuth = KeyedAuthLimiter()
    }

    private func syncCloudflareListener() async {
        if cloudflareHost != nil {
            do {
                let local = try await ensurePublicListener(for: .cloudflare)
                publicLoopbackHandler?(.listening(port: local.port))
            } catch is CancellationError {
                // Cloudflare was turned off while the listener started, and that already reported it.
            } catch {
                log.error("Public access listener failed: \(error)")
                publicLoopbackHandler?(.failed(error.localizedDescription))
            }
            return
        }

        publicLoopbackHandler?(.stopped)
        shutdownPublicListener(for: .cloudflare)
        if !configuration.isEnabled {
            await closeAllSessions()
        }
    }

    /// Listens on 127.0.0.1 and asks Tailscale to forward public HTTPS connections to it.
    private func startFunnel(_ node: any TailnetNode, generation current: Int) async {
        let local: any LocalForwardListener
        do {
            local = try await ensurePublicListener(for: .funnel)
        } catch {
            log.error("Public access listener failed: \(error)")
            guard current == generation else { return }
            funnelState = .failed("iMCP+ couldn't listen for public connections: \(error.localizedDescription)")
            return
        }
        guard current == generation else { return }
        funnelRequested = true
        let port = local.port
        let enable = Task { try await node.enableFunnel(localPort: port) }
        funnelEnableTask = enable
        defer { funnelEnableTask = nil }
        do {
            let host = FunnelPolicy.normalizedHost(try await enable.value)
            guard current == generation else { return }
            tailscaleFunnelHost = host
            funnelState = .active(url: FunnelPolicy.publicURL(host: host))
            log.notice("Public access is on")
        } catch {
            log.error("Couldn't turn on Funnel: \(error)")
            guard current == generation else { return }
            shutdownPublicListener(for: .funnel)
            funnelState = .failed("Tailscale didn't turn on Funnel: \(error.localizedDescription)")
        }
    }

    private func clearFunnel(_ node: (any TailnetNode)?) async {
        do {
            try await node?.disableFunnel()
        } catch {
            log.error("Couldn't clear Funnel: \(error)")
        }
    }

    private func acceptFunnelConnections(
        from listener: any LocalForwardListener,
        route: PublicRoute,
        publicGeneration current: Int
    ) {
        Task { [weak self] in
            while true {
                let connection: any TailnetConnection
                do {
                    connection = try await listener.accept()
                } catch {
                    break
                }
                guard let self else {
                    await connection.close()
                    return
                }
                await self.acceptFunnel(connection, route: route, publicGeneration: current)
            }
        }
    }

    private func acceptFunnel(
        _ connection: any TailnetConnection,
        route: PublicRoute,
        publicGeneration current: Int
    ) async {
        let state = routeState(route)
        let hosts = publicHosts(on: route)
        let open = state.connectionCount(.unproven)
        let isRefused = open >= FunnelPolicy.maximumConnections
        guard current == state.generation, !hosts.isEmpty,
            !isRefused || state.connectionCount(.refused) < FunnelPolicy.maximumRefusedConnections
        else {
            if isRefused { logRefusal(on: route) }
            await connection.close()
            return
        }
        let id = UUID()
        // The last few slots are for requests that carry a token, so that a flood with none can't starve them.
        // A connection that takes one is served only if its request has a bearer token or renews one at
        // /token, and it waits less for that request.
        let reserved = FunnelPolicy.usesReservedSlot(openConnections: open)
        state.connections[id] = PublicConnection(standing: isRefused ? .refused : .unproven, isReserved: reserved)
        let store = tokenStore
        let oauth = oauthEndpoints.authority
        let http = HTTPServerConnection(
            connection,
            limits: .publicInternet,
            allowsLargerBody: { message in
                FunnelPolicy.carriesValidToken(
                    authorizationField: message.header(HTTPHeaderName.authorization),
                    host: message.header("Host"),
                    allowedHosts: hosts,
                    lookup: { store.token(secret: $0) != nil },
                    oauthLookup: { oauth.authenticate(accessToken: $0, resource: $1) != nil }
                )
            },
            idleTimeout: FunnelPolicy.idleTimeout,
            firstRequestTimeout: reserved ? FunnelPolicy.reservedFirstRequestTimeout : FunnelPolicy.firstRequestTimeout,
            requestDeadline: FunnelPolicy.requestDeadline,
            noticesClosedPeer: true
        )
        state.connections[id]?.task = Task {
            await http.serve(
                { request in
                    guard await self.mayServe(request, route: route, on: id) else {
                        let busy = ServedResponse.mcp(
                            .error(
                                statusCode: 503,
                                .invalidRequest("Service Unavailable: iMCP+ is busy. Try again shortly."),
                                headers: ["Retry-After": "5"]
                            )
                        )
                        return (busy, keepAlive: false)
                    }
                    let (response, authenticated) = await self.servePublic(request, route: route, on: id)
                    Self.logPublicRequest(request, statusCode: response.statusCode)
                    // Only a caller with a good token keeps the connection open between requests.
                    // Anonymous clients would otherwise hold the few public connection slots while they idle.
                    return (
                        response,
                        keepAlive: authenticated && !FunnelPolicy.closesConnection(afterStatus: response.statusCode)
                    )
                },
                onUpgrade: { message, rawConnection, leftover in
                    // The connection asks this first for every request.
                    await self.requestArrived(route: route, on: id)
                    return await self.handleFunnelMobileUpgrade(
                        id: id,
                        route: route,
                        message: message,
                        connection: rawConnection,
                        leftover: leftover
                    )
                },
                streamEnded: { sessionID in await self.streamEnded(sessionID: sessionID) }
            )
            self.publicConnectionClosed(id, route: route)
        }
    }

    /// Takes back what an earlier request on the connection proved.
    private func requestArrived(route: PublicRoute, on id: UUID) {
        let state = routeState(route)
        guard state.connections[id]?.standing == .proven else { return }
        // Counted before the write: reading the connections during it is an exclusivity violation, which ends the app.
        let open = state.connectionCount(.unproven)
        state.connections[id]?.isReserved = FunnelPolicy.usesReservedSlot(openConnections: open)
        state.connections[id]?.standing = .unproven
    }

    /// Whether the connection has a slot for this request.
    private func mayServe(_ request: HTTPRequestMessage, route: PublicRoute, on id: UUID) -> Bool {
        guard let connection = routeState(route).connections[id] else { return false }
        if connection.standing != .refused,
            !connection.isReserved
                || FunnelPolicy.mayUseReservedSlot(
                    method: request.method,
                    path: request.path,
                    authorization: request.header(HTTPHeaderName.authorization)
                )
        {
            return true
        }
        logRefusal(on: route)
        return false
    }

    /// Stops counting a connection against the slots for unknown senders.
    /// Past the limit for known ones it keeps its slot.
    private func connectionProved(_ id: UUID?, route: PublicRoute) {
        let state = routeState(route)
        guard let id, state.connections[id] != nil,
            state.connectionCount(.proven) < FunnelPolicy.maximumProvenConnections
        else { return }
        state.connections[id]?.standing = .proven
    }

    private func logRefusal(on route: PublicRoute) {
        let state = routeState(route)
        let unproven = state.connectionCount(.unproven)
        let proven = state.connectionCount(.proven)
        let phones = state.unfinishedHandshakes.count
        log.notice(
            "Turned away a public connection through \(route.rawValue, privacy: .public): \(unproven, privacy: .public) unproven are open, \(phones, privacy: .public) of them phones, and \(proven, privacy: .public) proven"
        )
    }

    /// Makes room for a phone that connects now by ending the oldest one that hasn't proved itself.
    private func handshakeStarted(_ id: UUID, route: PublicRoute) {
        let state = routeState(route)
        if state.unfinishedHandshakes.count >= FunnelPolicy.maximumUnfinishedHandshakes {
            log.notice("Ended the oldest phone connection that hadn't finished its handshake")
            let oldest = state.unfinishedHandshakes.removeFirst()
            state.connections[oldest]?.task?.cancel()
        }
        state.unfinishedHandshakes.append(id)
    }

    private func handshakeFinished(_ id: UUID, route: PublicRoute) {
        routeState(route).unfinishedHandshakes.removeAll { $0 == id }
        connectionProved(id, route: route)
    }

    private func handleFunnelMobileUpgrade(
        id: UUID,
        route: PublicRoute,
        message: HTTPRequestMessage,
        connection: any TailnetConnection,
        leftover: Data
    ) async -> Bool {
        guard message.path == MobileLink.mobileWebSocketPath,
            MobileWebSocketHandshake.isUpgradeRequest(method: message.method, headers: message.headers)
        else {
            return false
        }
        // An upgrade carries no bearer token, so it doesn't use a reserved slot.
        guard let slot = routeState(route).connections[id], slot.standing != .refused, !slot.isReserved else {
            return false
        }
        let hosts = publicHosts(on: route)
        // The answer to any other request on this route also covers an upgrade for a host that it doesn't serve.
        guard FunnelPolicy.matchedHost(in: message.header("Host"), allowedHosts: hosts) != nil else { return false }
        let validator = FunnelPolicy.originValidator(hosts: hosts)
        let request = MCP.HTTPRequest(
            method: message.method,
            headers: message.headers,
            body: nil,
            path: message.path
        )
        let context = HTTPValidationContext(
            method: message.method,
            sessionID: nil,
            isInitializeRequest: false,
            supportedProtocolVersions: MCP.Version.supported
        )
        if validator.validate(request, context: context) != nil {
            let reply = "HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            do {
                try await connection.send(Data(reply.utf8), timeout: .seconds(5))
            } catch {
                log.error(
                    "Couldn't send the 403 mobile upgrade reply: \(error.localizedDescription, privacy: .private)"
                )
            }
            await connection.close()
            return true
        }
        guard let handler = mobileWebSocketHandler,
            let clientKey = MobileWebSocketHandshake.header("Sec-WebSocket-Key", in: message.headers)
        else {
            let reply = "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            do {
                try await connection.send(Data(reply.utf8), timeout: .seconds(5))
            } catch {
                log.error(
                    "Couldn't send the 503 mobile upgrade reply: \(error.localizedDescription, privacy: .private)"
                )
            }
            await connection.close()
            return true
        }
        handshakeStarted(id, route: route)
        do {
            try await connection.send(
                MobileWebSocketHandshake.responseData(clientKey: clientKey),
                timeout: .seconds(5)
            )
        } catch {
            log.error("Couldn't send the mobile handshake response: \(error.localizedDescription, privacy: .private)")
            await connection.close()
            return true
        }
        let transportMode: MobileTransportMode = route == .cloudflare ? .cloudflare : .tailscaleFunnel
        let wire = HandshakeWire(wire: MobileServerWebSocketWire(stream: connection, initialBuffer: leftover)) {
            await self.handshakeFinished(id, route: route)
        }
        await handler(wire, transportMode)
        return true
    }

    /// How many public connections are open, for tests.
    var openPublicConnectionCount: Int { cloudflareRoute.connections.count + funnelRoute.connections.count }

    private func publicConnectionClosed(_ id: UUID, route: PublicRoute) {
        let state = routeState(route)
        state.connections.removeValue(forKey: id)
        state.unfinishedHandshakes.removeAll { $0 == id }
    }

    private func acceptMobileConnections(
        from listener: any TailnetListener,
        node: any TailnetNode,
        generation current: Int
    ) {
        Task { [weak self] in
            while true {
                let connection: any TailnetConnection
                do {
                    connection = try await listener.accept()
                } catch {
                    break
                }
                guard let self else {
                    await connection.close()
                    return
                }
                await self.acceptMobile(connection, node: node, generation: current)
            }
            await self?.mobileListenerEnded(generation: current)
        }
    }

    private func mobileListenerEnded(generation current: Int) {
        guard current == generation else { return }
        isMobileListening = false
    }

    private func acceptMobile(_ connection: any TailnetConnection, node: any TailnetNode, generation current: Int) async
    {
        guard current == generation,
            identity != nil,
            mobileConnections.count < Self.maximumConnections,
            let address = connection.remoteAddress,
            let handler = mobileTCPHandler
        else {
            await connection.close()
            return
        }
        guard await authorizedPeer(at: address, node: node, generation: current) != nil else {
            await connection.close()
            return
        }
        let id = UUID()
        mobileConnections[id] = Task {
            await handler(connection)
            self.mobileConnectionClosed(id)
        }
    }

    private func mobileConnectionClosed(_ id: UUID) {
        mobileConnections.removeValue(forKey: id)
    }

    private func acceptConnections(
        from listener: any TailnetListener,
        node: any TailnetNode,
        generation current: Int
    ) {
        Task { [weak self] in
            while true {
                let connection: any TailnetConnection
                do {
                    connection = try await listener.accept()
                } catch {
                    break
                }
                guard let self else {
                    await connection.close()
                    return
                }
                await self.accept(connection, node: node, generation: current)
            }
            await self?.listenerEnded(generation: current)
        }
    }

    /// Lets the next refresh listen again if the node is still running.
    private func listenerEnded(generation current: Int) {
        guard current == generation else { return }
        isListening = false
    }

    // MARK: Connections

    private func accept(_ connection: any TailnetConnection, node: any TailnetNode, generation current: Int) async {
        guard current == generation, identity != nil, connections.count < Self.maximumConnections,
            let address = connection.remoteAddress
        else {
            await connection.close()
            return
        }
        let id = UUID()
        // Without a deadline for the whole request, a client that sends it slowly could keep its place forever.
        let http = HTTPServerConnection(connection, requestDeadline: HTTPServerConnection.idleTimeout)
        connections[id] = Task {
            await http.serve(
                { request in
                    // Check the device for each request,
                    // because its owner or tags can change while the connection is open.
                    guard let peer = await self.authorizedPeer(at: address, node: node, generation: current) else {
                        let error = MCPError.invalidRequest(
                            "Forbidden: Only devices that belong to the owner of this node can connect."
                        )
                        return (ServedResponse.mcp(.error(statusCode: 403, error)), keepAlive: false)
                    }
                    let response = await self.respond(to: request, from: peer)
                    Self.logRequest(request, response: response, from: peer)
                    return (.mcp(response), keepAlive: true)
                },
                streamEnded: { sessionID in await self.streamEnded(sessionID: sessionID) }
            )
            self.connectionClosed(id)
        }
    }

    private func connectionClosed(_ id: UUID) {
        connections.removeValue(forKey: id)
    }

    /// Whether a peer may use the server:
    /// an untagged device that belongs to the same user as the node.
    static func isAuthorized(_ peer: TailnetPeer, for node: TailnetSelf) -> Bool {
        !node.isTagged && !peer.isTagged && !peer.stableID.isEmpty && peer.userID == node.userID
    }

    /// The device at an address, if it may use the server now.
    /// Returns `nil` if the node is stopped, changed, or not on the tailnet.
    /// When the answer changes, closes the sessions of the device that was there.
    private func authorizedPeer(at address: String, node: any TailnetNode, generation current: Int) async
        -> TailnetPeer?
    {
        guard current == generation, let identity else { return nil }
        let cached = peers[address]
        if let cached, cached.expires > Date() {
            return cached.peer
        }
        var authorized: TailnetPeer?
        var identified = true
        do {
            let peer = try await node.whois(address)
            if Self.isAuthorized(peer, for: identity) {
                authorized = peer
            } else {
                log.notice(
                    "Rejected remote request from \(address, privacy: .public): another user or a tagged device"
                )
            }
        } catch {
            log.error("Couldn't identify the remote device at \(address, privacy: .public): \(error)")
            identified = false
        }
        // Keep the decision only for the node that made it.
        guard current == generation, identity == self.identity else { return nil }
        // Don't keep a failed lookup, so that the next request asks again.
        peers[address] = identified ? (authorized, Date().addingTimeInterval(peerLifetime)) : nil
        if let previous = cached?.peer, previous.stableID != authorized?.stableID {
            // A device that lost access can't take its sessions up again if it gets access back.
            sessionRecords?.forget { _, record in record.deviceID == previous.stableID }
            await closeSessions { $0.deviceID == previous.stableID }
        }
        return authorized
    }

    /// Asks again about the devices whose answers expired,
    /// so that a device that loses access loses its open streams too.
    private func revalidatePeers(_ node: any TailnetNode, generation current: Int) async {
        let now = Date()
        for (address, entry) in peers where entry.expires <= now {
            if entry.peer == nil {
                peers.removeValue(forKey: address)
            } else {
                _ = await authorizedPeer(at: address, node: node, generation: current)
            }
        }
    }

    // MARK: Requests

    private var originValidator: OriginValidator {
        let port = configuration.port
        let hosts = identity?.hostNames ?? []
        return OriginValidator(
            allowedHosts: hosts.map { "\($0):\(port)" },
            allowedOrigins: hosts.map { "http://\($0):\(port)" }
        )
    }

    /// Logs a request without its body or credentials.
    private static func logRequest(
        _ request: HTTPRequestMessage,
        response: MCP.HTTPResponse,
        from peer: TailnetPeer
    ) {
        log.info(
            "Remote request from \(peer.deviceName, privacy: .public): \(request.logName, privacy: .public), token \(request.header(HTTPHeaderName.authorization) == nil ? "none" : "set", privacy: .public), accept \(request.header("Accept") ?? "-", privacy: .private) -> \(response.statusCode)"
        )
    }

    /// Logs a request that came through Funnel, without its body, credentials, or address.
    private static func logPublicRequest(_ request: HTTPRequestMessage, statusCode: Int) {
        log.info(
            "Public request: \(request.logName, privacy: .public), token \(request.header(HTTPHeaderName.authorization) == nil ? "none" : "set", privacy: .public) -> \(statusCode)"
        )
    }

    func respond(to message: HTTPRequestMessage, from peer: TailnetPeer) async -> MCP.HTTPResponse {
        guard message.path == "/mcp" else {
            return .error(statusCode: 404, .invalidRequest("Not Found: The MCP endpoint is /mcp."))
        }
        let request = MCP.HTTPRequest(
            method: message.method,
            headers: message.headers,
            body: message.body.isEmpty ? nil : message.body,
            path: message.path
        )
        let context = HTTPValidationContext(
            method: message.method,
            sessionID: nil,
            isInitializeRequest: false,
            supportedProtocolVersions: MCP.Version.supported
        )
        if let rejection = originValidator.validate(request, context: context) {
            return rejection
        }

        guard let token = Self.bearerToken(in: request).flatMap(tokenStore.token(secret:)) else {
            return Self.unauthorizedResponse
        }
        if let bound = token.boundDevice, bound.stableID != peer.stableID {
            return Self.rejectDevice(peer)
        }
        return await continueRequest(
            message,
            request,
            caller: Caller(
                id: token.id,
                name: token.name,
                token: token,
                permissions: token.permissions
            ),
            peer: peer,
            validator: originValidator
        )
    }

    /// The hosts that a public route serves now.
    private func publicHosts(on route: PublicRoute) -> Set<String> {
        switch route {
        case .cloudflare: cloudflareAliasHosts.union([cloudflareHost].compactMap { $0 })
        case .funnel: Set([tailscaleFunnelHost].compactMap { $0 })
        }
    }

    /// All active public hosts, on either route.
    var publicHosts: Set<String> { publicHosts(on: .cloudflare).union(publicHosts(on: .funnel)) }

    /// The primary public host to advertise for icons and origins, preferring the main Cloudflare host over earlier addresses.
    var preferredPublicHost: String? {
        cloudflareHost ?? tailscaleFunnelHost ?? cloudflareAliasHosts.sorted().first
    }

    /// The loopback port that the Cloudflare tunnel leads to, if active.
    var publicLoopbackPort: UInt16? { cloudflareRoute.listener?.port }

    /// Whether any public host is active, for tests.
    var hasFunnelHost: Bool { !publicHosts.isEmpty }

    /// Answers a request that came through a public route (Tailscale Funnel or Cloudflare Tunnel).
    ///
    /// The request is internet traffic, whatever its address says.
    /// The OAuth paths come first, because they are how an app gets a token,
    /// and they need none. Everything else needs an access token that isn't bound to a tailnet device,
    /// or an OAuth access token issued for this endpoint.
    /// The `Host` and `Origin` must name a host that the route serves, for every path.
    func respondPublic(to message: HTTPRequestMessage, on route: PublicRoute = .cloudflare) async -> ServedResponse {
        await servePublic(message, route: route).response
    }

    /// The sender address that rate limits and denial cooldowns count, or `""` where it isn't known.
    ///
    /// Tailscale Funnel hides the sender, so every Funnel request shares one count.
    /// Cloudflare sets `CF-Connecting-IP` on every request that it forwards, so the header is
    /// trusted only on the Cloudflare route, where Cloudflare replaces whatever the sender wrote.
    /// An IPv6 sender counts as its /64, because one subscriber holds a whole /64.
    func senderAddress(of message: HTTPRequestMessage, on route: PublicRoute) -> String {
        guard route == .cloudflare,
            let value = message.header("CF-Connecting-IP")?.trimmingCharacters(in: .whitespaces)
        else { return "" }
        var v4 = in_addr()
        if inet_pton(AF_INET, value, &v4) == 1 { return "v4:" + String(UInt32(bigEndian: v4.s_addr), radix: 16) }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, value, &v6) == 1 {
            return "v6:" + withUnsafeBytes(of: v6) { $0.prefix(8).map { String(format: "%02x", $0) }.joined() }
        }
        return ""
    }

    /// The answer to a request that crossed the internet unencrypted.
    /// Only a plain page visit is sent on to HTTPS. For anything else, a redirect would hide the mistake.
    private static func plainHTTPResponse(to message: HTTPRequestMessage, host: String) -> ServedResponse {
        if ["GET", "HEAD"].contains(message.method), message.path.hasPrefix("/"),
            !["Authorization", "Cookie", "Upgrade"].contains(where: { message.header($0) != nil })
        {
            let query = message.query.isEmpty ? "" : "?\(message.query)"
            return .raw(status: 308, headers: ["Location": "https://\(host)\(message.path)\(query)"], body: Data())
        }
        return .mcp(
            .error(
                statusCode: 403,
                .invalidRequest(
                    "Use https:// in this address, not http://. "
                        + "If you sent an access token, replace it in iMCP+, because it wasn't encrypted."
                )
            )
        )
    }

    /// Answers a public request, and says whether its caller presented a good token.
    private func servePublic(
        _ message: HTTPRequestMessage,
        route: PublicRoute,
        on connection: UUID? = nil
    ) async -> (response: ServedResponse, authenticated: Bool) {
        let hosts = publicHosts(on: route)
        guard !hosts.isEmpty else { return (.mcp(Self.unavailableResponse), false) }
        // Nothing is served, and no token is looked at, under a host that this route doesn't serve.
        guard let requestHost = FunnelPolicy.matchedHost(in: message.header("Host"), allowedHosts: hosts) else {
            return (.mcp(.error(statusCode: 421, .invalidRequest("Misdirected Request"))), false)
        }
        let validator = FunnelPolicy.originValidator(hosts: hosts)
        let state = routeState(route)
        let remote = senderAddress(of: message, on: route)

        // Cloudflare says how the sender connected. Funnel serves only HTTPS and sends no such header.
        if route == .cloudflare, message.header("X-Forwarded-Proto") == "http" {
            return (Self.plainHTTPResponse(to: message, host: requestHost), false)
        }

        // The icon needs no token.
        if let site = PublicSite.response(for: message) { return (site, false) }
        let request = MCP.HTTPRequest(
            method: message.method,
            headers: message.headers,
            body: message.body.isEmpty ? nil : message.body,
            path: message.path
        )
        let context = HTTPValidationContext(
            method: message.method,
            sessionID: nil,
            isInitializeRequest: false,
            supportedProtocolVersions: MCP.Version.supported
        )

        if NotesParagraphWebLinks.recordID(inPath: message.path) != nil {
            // Only the hub's own page may ask, so another site can't have a visitor's browser do it.
            if let rejection = validator.validate(request, context: context) { return (.mcp(rejection), false) }
            if let wait = state.paragraphLinks.admit(key: remote) {
                return (.raw(status: 429, headers: ["Retry-After": String(wait)], body: Data()), false)
            }
            return (
                await NotesParagraphWebLinks.response(
                    for: message,
                    service: .shared,
                    refusal: NotesParagraphLinkTools.clickRefusal(defaults: .standard),
                    mayRepair: NotesWriteTools.writesEnabled(in: .standard)
                ), false
            )
        }

        if OAuthEndpoints.handles(path: message.path) {
            // A browser's top-level navigation and a server-side client send no `Origin`,
            // and a page on another site does, so the check stops cross-site requests from browsers.
            // The discovery, registration and token paths also serve browser-based clients on other sites, which
            // send their own `Origin`. They take no cookie or bearer token, so for them only the `Host` is checked
            // here, and the response carries the CORS headers. `/authorize` keeps the full check.
            var checked = request
            if OAuthEndpoints.allowsCrossOrigin(path: message.path) {
                checked = MCP.HTTPRequest(
                    method: message.method,
                    headers: message.headers.filter { $0.key.lowercased() != "origin" },
                    body: request.body,
                    path: message.path
                )
            }
            if let rejection = validator.validate(checked, context: context) {
                return (.mcp(rejection), false)
            }
            return (
                await oauthEndpoints.handle(
                    message,
                    host: requestHost,
                    remote: remote,
                    allowsMetadataClients: route == .funnel
                ), false
            )
        }

        let resource = FunnelPolicy.publicURL(host: requestHost)
        let oauth = oauthEndpoints.authority
        // Another Mac may have issued this token seconds ago, so ask for its sign-ins before refusing it.
        if let token = FunnelPolicy.bearerToken(in: message.header(HTTPHeaderName.authorization)),
            token.hasPrefix(OAuthAuthority.accessPrefix),
            oauth.authenticate(accessToken: token, resource: resource) == nil,
            state.failedAuth.withLimiter(key: remote, { $0.retryAfter(now: Date()) }) == nil
        {
            await oauthEndpoints.syncPeers()
        }
        let decision = state.failedAuth.withLimiter(key: remote) { limiter in
            FunnelPolicy.authorize(
                authorizationField: message.header(HTTPHeaderName.authorization),
                lookup: tokenStore.token(secret:),
                oauthLookup: { oauth.authenticate(accessToken: $0, resource: resource) },
                limiter: &limiter
            )
        }
        let caller: Caller
        switch decision {
        case .allowed(let allowed):
            caller = Caller(
                id: allowed.id,
                name: allowed.name,
                token: allowed,
                permissions: allowed.permissions
            )
        case .allowedOAuth(let grant):
            caller = Caller(
                id: grant.id,
                name: grant.displayName,
                token: nil,
                permissions: grant.permissions,
                reusesEndedSessions: grant.knownApp?.client == .gemini
            )
        case .unauthorized:
            return (
                .mcp(
                    Self.publicUnauthorizedResponse(
                        host: requestHost,
                        presentedToken: message.header(HTTPHeaderName.authorization) != nil
                    )
                ), false
            )
        case .rateLimited(let retryAfter):
            return (
                .mcp(
                    .error(
                        statusCode: 429,
                        .invalidRequest("Too Many Requests: Try again later."),
                        headers: ["Retry-After": String(retryAfter)]
                    )
                ), false
            )
        case .boundToDevice:
            return (
                .mcp(
                    .error(
                        statusCode: 403,
                        .invalidRequest(
                            "Forbidden: This access token belongs to a device on the tailnet. Create a token for public access."
                        )
                    )
                ), false
            )
        }
        connectionProved(connection, route: route)
        guard message.path == "/mcp" else {
            return (.mcp(.error(statusCode: 404, .invalidRequest("Not Found: The MCP endpoint is /mcp."))), true)
        }
        if let rejection = validator.validate(request, context: context) {
            return (.mcp(rejection), true)
        }
        return (.mcp(await continueRequest(message, request, caller: caller, peer: nil, validator: validator)), true)
    }

    /// The `401` for a request through Funnel.
    /// It points clients to the protected resource metadata, so that an OAuth client can find the way to get a token.
    static func publicUnauthorizedResponse(host: String, presentedToken: Bool) -> MCP.HTTPResponse {
        var challenge = #"Bearer realm="iMCP""#
        if presentedToken { challenge += #", error="invalid_token""# }
        challenge +=
            #", resource_metadata="\#(OAuthEndpoints.resourceMetadataURL(host: host))", scope="\#(OAuthAuthority.scope)""#
        return .error(
            statusCode: 401,
            .invalidRequest("Unauthorized: Send an access token in the Authorization header."),
            headers: [HTTPHeaderName.wwwAuthenticate: challenge]
        )
    }

    /// Who is calling: an access token, or an OAuth grant.
    private struct Caller {
        var id: UUID
        var name: String
        /// The access token, which a tailnet device can bind itself to. `nil` for an OAuth grant.
        var token: AccessToken?
        var permissions: ToolPermissions
        /// Whether the app keeps a session ID from a connection its owner removed, and fails to connect on a 404.
        /// Gemini does: after a new sign-in, its first request carries the old connection's session.
        var reusesEndedSessions = false
    }

    /// Handles a request whose token and origin are checked.
    /// `peer` is `nil` for a request that came through Funnel.
    private func continueRequest(
        _ message: HTTPRequestMessage,
        _ request: MCP.HTTPRequest,
        caller: Caller,
        peer: TailnetPeer?,
        validator: OriginValidator
    ) async -> MCP.HTTPResponse {
        if request.statelessProtocolVersion != nil {
            return await answerStateless(message, request, caller: caller, peer: peer, validator: validator)
        }
        if let sessionID = request.value(forHeader: HTTPHeaderName.sessionID) {
            if caller.reusesEndedSessions,
                let owner = sessions[sessionID]?.tokenID ?? sessionRecords?.record(sessionID)?.tokenID,
                owner != caller.id, tokenStore.token(id: owner) == nil,
                !oauthEndpoints.authority.allGrants.contains(where: { $0.id == owner })
            {
                // Signing in again replaced the grant, so nothing can use its sessions any more.
                await closeSessions(forToken: owner)
            }
            // The client is starting over, so give it a new session: a restored one is already initialized.
            if sessions[sessionID] == nil, message.method == "POST", Self.isInitializeRequest(message.body) {
                return await startSession(with: request, caller: caller, peer: peer, validator: validator)
            }
            if sessions[sessionID] == nil {
                await restoreSession(sessionID, for: message, request, caller: caller, peer: peer, validator: validator)
            }
            // A session belongs to the token that started it.
            guard var session = sessions[sessionID], session.tokenID == caller.id else {
                log.notice("\(caller.name, privacy: .public) used a session this Mac doesn't have")
                return .error(statusCode: 404, .invalidRequest("Not Found: Session not found."))
            }
            session.lastActivity = Date()
            sessions[sessionID] = session
            let rpcMethod = message.method == "POST" ? Self.rpcMethod(of: message.body) : nil
            if rpcMethod != nil { sessions[sessionID]?.pendingCalls += 1 }
            let listDigest = rpcMethod == "tools/list" ? await toolListDigest?(caller.id) : nil
            var response = await session.transport.handleRequest(request)
            var reopensNotices = false
            if response.statusCode == 400, session.isRestored, message.method == "GET",
                request.value(forHeader: HTTPHeaderName.lastEventID)?.hasPrefix("g_") == true
            {
                // The client's listening stream was lost with the old session, so give it a new one.
                // An ID from the reply to one call keeps the 400: a new stream would never bring that reply.
                let headers = request.headers.filter {
                    $0.key.caseInsensitiveCompare(HTTPHeaderName.lastEventID) != .orderedSame
                }
                response = await session.transport.handleRequest(
                    MCP.HTTPRequest(method: request.method, headers: headers, body: request.body, path: request.path)
                )
                reopensNotices = true
            }
            if case .stream(let stream) = response.body {
                sessions[sessionID]?.openStreams += 1
                if rpcMethod != nil {
                    response = .stream(
                        tracking(stream, of: message.body, sessionID: sessionID, transport: session.transport),
                        headers: response.headers
                    )
                }
            } else if rpcMethod != nil {
                callAnswered(sessionID: sessionID)
            }
            if rpcMethod == "tools/list" {
                response = await notingToolList(response, digest: listDigest, by: caller.id)
            } else if rpcMethod != nil || reopensNotices, sessions[sessionID]?.announcesToolList == true,
                case .stream(let stream) = response.body
            {
                // A client that keeps no stream open for notices (claude.ai keeps none) hears it here.
                sessions[sessionID]?.announcesToolList = false
                response = .stream(Self.announcingToolListChange(before: stream), headers: response.headers)
                log.notice("Told \(caller.name, privacy: .public) that its tool list changed")
            }
            if message.method == "DELETE", response.statusCode == 200 {
                sessionRecords?.forget { id, _ in id == sessionID }
                await closeSessions { $0.transport === session.transport }
            }
            return response
        }

        guard message.method == "POST", Self.isInitializeRequest(message.body) else {
            return .error(statusCode: 400, .invalidRequest("Bad Request: Mcp-Session-Id header is required."))
        }
        return await startSession(with: request, caller: caller, peer: peer, validator: validator)
    }

    /// Answers a request of MCP 2026-07-28 or later, which has no session.
    ///
    /// The token and its permissions are checked on every request, as in a session.
    /// The server behind the answer is kept between requests only to save making it again.
    private func answerStateless(
        _ message: HTTPRequestMessage,
        _ request: MCP.HTTPRequest,
        caller: Caller,
        peer: TailnetPeer?,
        validator: OriginValidator
    ) async -> MCP.HTTPResponse {
        let context = HTTPValidationContext(
            method: message.method,
            sessionID: nil,
            isInitializeRequest: false,
            supportedProtocolVersions: MCP.Version.supported
        )
        if let rejection = validator.validate(request, context: context) { return rejection }

        let key = StatelessKey(callerID: caller.id, host: peer == nil ? Self.publicHost(of: request) : nil)
        if statelessServers[key] == nil {
            let starting =
                startingStatelessServers[key]
                ?? Task { await startStatelessServer(key, caller: caller, peer: peer) }
            startingStatelessServers[key] = starting
            let failure = await starting.value
            if startingStatelessServers[key] == starting {
                startingStatelessServers[key] = nil
            }
            if let failure { return failure }
            // Another device can have started it, and the token is that device's now.
            if let rejection = bindToken(of: caller, to: peer) { return rejection }
        }
        guard let running = statelessServers[key] else { return Self.unavailableResponse }
        statelessServers[key]?.lastActivity = Date()
        let rpcMethod = message.method == "POST" ? Self.rpcMethod(of: message.body) : nil
        let listsTools = rpcMethod == "tools/list"
        let listDigest = listsTools ? await toolListDigest?(caller.id) : nil
        let response = await Self.answering(request, before: lateAnswerDelay) {
            let response = await running.transport.handleRequest(request)
            return rpcMethod == "tools/call" ? Self.answeringLostCall(message.body, in: response) : response
        }
        statelessServers[key]?.lastActivity = Date()
        return listsTools ? await notingToolList(response, digest: listDigest, by: caller.id) : response
    }

    /// The answer to `request`, or, if it takes longer than `delay`, a stream that ends with that answer.
    ///
    /// Cloudflare gives up on a request that gets no response in about two minutes. A stream starts the response
    /// right away, and the connection keeps it busy until the answer is there. A client that doesn't take
    /// event streams waits for the plain answer.
    static func answering(
        _ request: MCP.HTTPRequest,
        before delay: Duration,
        with handle: @escaping @Sendable () async -> MCP.HTTPResponse
    ) async -> MCP.HTTPResponse {
        let accepted = request.value(forHeader: HTTPHeaderName.accept)?.lowercased() ?? ""
        guard request.method.uppercased() == "POST", accepted.contains("text/event-stream") else {
            return await handle()
        }
        let answer = Task { await handle() }
        let (firsts, first) = AsyncStream<MCP.HTTPResponse?>.makeStream()
        let relay = Task { first.yield(await answer.value) }
        let timer = Task {
            try await Task.sleep(for: delay)
            first.yield(nil)
        }
        defer {
            relay.cancel()
            timer.cancel()
        }
        let early: MCP.HTTPResponse?? = await withTaskCancellationHandler {
            for await response in firsts { return .some(response) }
            return .none
        } onCancel: {
            // The client left, so the call ends too.
            answer.cancel()
            first.finish()
        }
        guard let early else { return await answer.value }
        if let early { return early }

        let stream = AsyncThrowingStream<Data, Swift.Error> { continuation in
            let forwarding = Task {
                let response = await withTaskCancellationHandler {
                    await answer.value
                } onCancel: {
                    answer.cancel()
                }
                if case .stream(let events) = response.body {
                    do {
                        for try await event in events { continuation.yield(event) }
                    } catch {
                        continuation.finish(throwing: error)
                        return
                    }
                } else if let body = response.bodyData, !body.isEmpty {
                    continuation.yield(Self.serverSentEvent(body))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in forwarding.cancel() }
        }
        return .stream(
            stream,
            headers: [HTTPHeaderName.contentType: "text/event-stream", "Cache-Control": "no-cache, no-transform"]
        )
    }

    /// A JSON-RPC message as a server-sent event.
    private static func serverSentEvent(_ message: Data) -> Data {
        var event = Data("event: message\n".utf8)
        for line in message.split(whereSeparator: { $0 == 0x0A || $0 == 0x0D }) {
            event.append(Data("data: ".utf8) + line + Data("\n".utf8))
        }
        event.append(0x0A)
        return event
    }

    /// Starts the server for a caller's requests without a session, and returns the answer to give if it can't.
    private func startStatelessServer(
        _ key: StatelessKey,
        caller: Caller,
        peer: TailnetPeer?
    ) async -> MCP.HTTPResponse? {
        let epoch = self.epoch(for: peer)
        await closeIdleSessions()
        let calls = ConnectionToolCalls()
        guard epoch == self.epoch(for: peer), let server = await makeSessionServer(caller.id, calls),
            epoch == self.epoch(for: peer)
        else {
            calls.close()
            return Self.unavailableResponse
        }
        // The origin is checked before each request gets here.
        let transport = StatelessHTTPServerTransport(
            validators: [
                AcceptHeaderValidator(mode: .requiresJSON),
                ContentTypeValidator(),
                ProtocolVersionValidator(),
            ]
        )
        do {
            try await server.start(transport: Self.identified(transport, host: key.host))
        } catch {
            calls.close()
            log.error("Couldn't start a server for remote requests without a session: \(error)")
            return .error(statusCode: 500, .internalError("Internal error: The server couldn't start."))
        }
        // The token could be deleted or its access could end while the server started.
        guard epoch == self.epoch(for: peer), isCurrent(caller) else {
            calls.close()
            await server.stop()
            return Self.unavailableResponse
        }
        if let rejection = bindToken(of: caller, to: peer) {
            calls.close()
            await server.stop()
            return rejection
        }
        statelessServers[key] = StatelessServer(
            transport: transport,
            server: server,
            calls: calls,
            lastActivity: Date()
        )
        tokenUsageHandler?()
        announceStart(caller: caller, peer: peer)
        return nil
    }

    /// Whether the caller's token still exists. An OAuth grant is checked by the server's own permissions.
    private func isCurrent(_ caller: Caller) -> Bool {
        guard let token = caller.token else { return true }
        return tokenStore.token(id: token.id)?.secretHash == token.secretHash
    }

    /// Ties an access token to the tailnet device that uses it, and returns the answer to give if it can't.
    /// A request through Funnel has no device to bind the token to.
    private func bindToken(of caller: Caller, to peer: TailnetPeer?) -> MCP.HTTPResponse? {
        guard let peer, let token = caller.token else { return nil }
        do {
            try tokenStore.bind(token, to: .init(stableID: peer.stableID, name: peer.deviceName))
            return nil
        } catch AccessTokenStore.BindingError.differentDevice {
            return Self.rejectDevice(peer)
        } catch is AccessTokenStore.StorageError {
            // A binding that isn't saved could let another device claim the token later.
            log.error("Couldn't save a remote access token's device")
            return .error(statusCode: 503, .internalError("Service Unavailable: iMCP+ couldn't save the token."))
        } catch {
            return Self.unauthorizedResponse
        }
    }

    /// Tells the owner that a remote client connected.
    private func announceStart(caller: Caller, peer: TailnetPeer?) {
        sessionStartedHandler?(
            ConnectionNotificationInfo(
                clientName: ClientName.sanitized(caller.name),
                publisher: nil,
                isSigned: false,
                route: peer.map { .tailnet(device: ClientName.sanitized($0.deviceName)) } ?? .internet,
                trust: caller.token == nil ? .oauth : .accessToken,
                access: .init(caller.permissions)
            )
        )
        log.notice(
            "Remote session started with token \(caller.name, privacy: .public) from \(peer?.deviceName ?? "the internet", privacy: .public)"
        )
    }

    /// The public name that a request reached iMCP under.
    private static func publicHost(of request: MCP.HTTPRequest) -> String? {
        request.value(forHeader: "Host")?.split(separator: ":").first.map { $0.lowercased() }
    }

    /// Public HTTPS requests serve icons from that host; private tailnet HTTP falls back to a bundled data URI.
    private static func identified(_ transport: any Transport, host: String?) -> IdentityTransport {
        IdentityTransport(
            transport,
            origin: ServerIdentity.origin(forHost: host),
            fallbackIconDataURI: ServerIdentity.bundledIconDataURI()
        )
    }

    /// Starts a session again under the ID the client holds, when iMCP+ restarted or closed it since.
    /// Some clients, such as claude.ai's tool reload, show an error rather than start a new session.
    private func restoreSession(
        _ sessionID: String,
        for message: HTTPRequestMessage,
        _ request: MCP.HTTPRequest,
        caller: Caller,
        peer: TailnetPeer?,
        validator: OriginValidator
    ) async {
        let record = sessionRecords?.record(sessionID)
        let body: Data
        if let record {
            guard record.tokenID == caller.id, record.deviceID == peer?.stableID else { return }
            guard message.method != "DELETE" else {
                sessionRecords?.forget { id, _ in id == sessionID }
                return
            }
            body = record.initialize
        } else {
            // The ID opens nothing of the old session: the new one runs with this caller's own permissions.
            guard caller.reusesEndedSessions, message.method == "POST", UUID(uuidString: sessionID) != nil,
                let standIn = Self.standInInitialize(for: request, clientName: caller.name)
            else { return }
            body = standIn
        }
        if let running = restoringSessions[sessionID] { return await running.value }
        let replaced = [HTTPHeaderName.sessionID, HTTPHeaderName.accept, HTTPHeaderName.contentType]
            .map { $0.lowercased() }
        var headers = request.headers.filter { !replaced.contains($0.key.lowercased()) }
        headers[HTTPHeaderName.accept] = "application/json, text/event-stream"
        headers[HTTPHeaderName.contentType] = "application/json"
        let initialize = MCP.HTTPRequest(
            method: "POST",
            headers: headers,
            body: body,
            path: request.path
        )
        let restoring = Task {
            let response = await startSession(
                with: initialize,
                caller: caller,
                peer: peer,
                validator: validator,
                restoring: sessionID
            )
            // The server is ready once it has answered.
            if case .stream(let stream) = response.body {
                do { for try await _ in stream {} } catch {}
                streamEnded(sessionID: sessionID)
            }
        }
        restoringSessions[sessionID] = restoring
        await restoring.value
        if restoringSessions[sessionID] == restoring {
            restoringSessions[sessionID] = nil
        }
        if record == nil, sessions[sessionID]?.tokenID == caller.id {
            sessionRecords?.remember(
                .init(tokenID: caller.id, deviceID: peer?.stableID, initialize: body, startedAt: Date()),
                as: sessionID
            )
        }
    }

    /// The initialize request for a client that skips its own, in the protocol version its request names.
    private static func standInInitialize(for request: MCP.HTTPRequest, clientName: String) -> Data? {
        let version = request.value(forHeader: HTTPHeaderName.protocolVersion) ?? "2025-11-25"
        return try? JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0",
            "id": "restore",
            "method": "initialize",
            "params": [
                "protocolVersion": version,
                "capabilities": [String: Any](),
                "clientInfo": ["name": clientName, "version": "1"],
            ],
        ])
    }

    private func startSession(
        with request: MCP.HTTPRequest,
        caller: Caller,
        peer: TailnetPeer?,
        validator: OriginValidator,
        restoring restoredID: String? = nil
    ) async -> MCP.HTTPResponse {
        // Each wait below can outlast a shutdown or a change of node,
        // so check the epoch after each one.
        let epoch = self.epoch(for: peer)
        // Reserve a slot first, so that concurrent starts can't exceed the limit.
        pendingSessions += 1
        defer { pendingSessions -= 1 }
        // The node's loop also does this, but it doesn't run when Cloudflare Tunnel is the only route.
        await closeIdleSessions()
        if sessions.count + pendingSessions > Self.maximumSessions {
            // Make room by ending the session that has waited longest without a request,
            // passing over any that still owes a reply: closing it would lose that reply.
            // An open stream is not evidence of life: keep-alive writes can succeed into a
            // dead relay, stranding the session the client has already left.
            // Only sessions still starting (counted in pendingSessions, not yet in
            // `sessions`) can make room impossible.
            if let oldest = sessions.values.min(by: {
                ($0.pendingCalls > 0 ? 1 : 0, $0.lastActivity) < ($1.pendingCalls > 0 ? 1 : 0, $1.lastActivity)
            }) {
                log.notice("Evicting the stalest remote session to start a new one")
                await closeSessions { $0.transport === oldest.transport }
            } else {
                let establishedCount = sessions.count
                let startingCount = pendingSessions
                log.error(
                    "Refusing a remote session: \(establishedCount, privacy: .public) established and \(startingCount, privacy: .public) starting, limit \(Self.maximumSessions, privacy: .public)"
                )
                return .error(statusCode: 503, .internalError("Service Unavailable: Too many sessions."))
            }
        }
        let calls = ConnectionToolCalls()
        guard epoch == self.epoch(for: peer), let server = await makeSessionServer(caller.id, calls),
            epoch == self.epoch(for: peer)
        else {
            calls.close()
            return Self.unavailableResponse
        }

        let transport = StatefulHTTPServerTransport(
            sessionIDGenerator: restoredID.map { FixedSessionID(id: $0) as any SessionIDGenerator }
                ?? UUIDSessionIDGenerator(),
            validators: [
                validator,
                AcceptHeaderValidator(mode: .requiresEventStream),
                ContentTypeValidator(),
                ProtocolVersionValidator(),
                SessionValidator(),
            ]
        )
        let tokenID = caller.id
        do {
            try await server.start(
                transport: Self.identified(transport, host: peer == nil ? Self.publicHost(of: request) : nil)
            )
        } catch {
            calls.close()
            log.error("Couldn't start a remote session: \(error)")
            return .error(statusCode: 500, .internalError("Internal error: The session couldn't start."))
        }
        guard epoch == self.epoch(for: peer) else {
            calls.close()
            await server.stop()
            return Self.unavailableResponse
        }

        let response = await transport.handleRequest(request)
        guard epoch == self.epoch(for: peer) else {
            calls.close()
            await transport.disconnect()
            await server.stop()
            return Self.unavailableResponse
        }
        guard let sessionID = response.headers[HTTPHeaderName.sessionID] else {
            calls.close()
            await server.stop()
            return response
        }
        if let rejection = bindToken(of: caller, to: peer) {
            calls.close()
            await server.stop()
            return rejection
        }
        var openStreams = 0
        if case .stream = response.body { openStreams = 1 }
        sessions[sessionID] = Session(
            tokenID: tokenID,
            deviceID: peer?.stableID,
            transport: transport,
            server: server,
            calls: calls,
            lastActivity: Date(),
            openStreams: openStreams,
            isRestored: restoredID != nil
        )
        // A client that fetched another list last time, on an older build or under other settings,
        // is told to fetch it again. It is told on every new session until it does.
        if let digest = await toolListDigest?(tokenID), fetchedToolList(for: tokenID) != digest {
            sessions[sessionID]?.announcesToolList = true
        }
        tokenUsageHandler?()
        if restoredID != nil {
            log.notice("Restored a remote session of \(caller.name, privacy: .public)")
            return response
        }
        if let body = request.body {
            sessionRecords?.remember(
                .init(tokenID: tokenID, deviceID: peer?.stableID, initialize: body, startedAt: Date()),
                as: sessionID
            )
        }
        announceStart(caller: caller, peer: peer)
        return response
    }

    private static var unavailableResponse: MCP.HTTPResponse {
        .error(statusCode: 503, .internalError("Service Unavailable"))
    }

    private static var unauthorizedResponse: MCP.HTTPResponse {
        .error(
            statusCode: 401,
            .invalidRequest("Unauthorized: Send an iMCP+ access token in the Authorization header."),
            headers: [HTTPHeaderName.wwwAuthenticate: #"Bearer realm="iMCP""#]
        )
    }

    private static func rejectDevice(_ peer: TailnetPeer) -> MCP.HTTPResponse {
        log.notice(
            "Rejected remote request from \(peer.deviceName, privacy: .public), node \(peer.stableID, privacy: .public): access token is bound to another device"
        )
        return .error(statusCode: 403, .invalidRequest("Forbidden: This access token is bound to another device."))
    }

    /// The reply to a tool call that was still running when iMCP closed its connection,
    /// or `nil` for any other request.
    ///
    /// The server sends nothing for such a call, so the client would show an empty error, whether or not
    /// the call had done its work, and could make the same change twice.
    static func lostCallReply(to body: Data, isStateless: Bool = false) -> Data? {
        guard rpcMethod(of: body) == "tools/call",
            let call = try? JSONSerialization.jsonObject(with: body) as? [String: Any], let id = call["id"]
        else { return nil }
        let tool = (call["params"] as? [String: Any])?["name"] as? String ?? ""
        let check =
            tool.hasPrefix("messages_send")
            ? "The message may or may not have been sent. Look for it with messages_fetch before sending it again."
            : "If this tool changes anything, the change may or may not have been made. Check before calling it again."
        var result: [String: Any] = [
            "content": [
                ["type": "text", "text": "Error: iMCP+ closed this connection before the call ended. \(check)"]
            ],
            "isError": true,
        ]
        if isStateless { result["resultType"] = "complete" }
        return try? JSONSerialization.data(
            withJSONObject: ["jsonrpc": "2.0", "id": id, "result": result],
            options: [.sortedKeys, .withoutEscapingSlashes]
        )
    }

    /// `response` to the tool call in `body`, with ``lostCallReply(to:isStateless:)`` in place of the answer that
    /// a server without sessions gives, or leaves out, when it stops during the call.
    static func answeringLostCall(_ body: Data, in response: MCP.HTTPResponse) -> MCP.HTTPResponse {
        guard case .stream(let stream) = response.body else {
            // The transport's own 503: the call reached the server, which stopped before it answered.
            guard response.statusCode == 503, let reply = lostCallReply(to: body, isStateless: true) else {
                return response
            }
            return .data(reply, headers: [HTTPHeaderName.contentType: "application/json"])
        }
        let (result, continuation) = AsyncThrowingStream<Data, any Swift.Error>.makeStream()
        let task = Task {
            do {
                for try await event in stream { continuation.yield(event) }
                continuation.finish()
            } catch {
                // The transport ends a stream with an error only when it stopped before the answer.
                guard let reply = lostCallReply(to: body, isStateless: true) else {
                    return continuation.finish(throwing: error)
                }
                continuation.yield(serverSentEvent(reply))
                continuation.finish()
            }
        }
        continuation.onTermination = { _ in task.cancel() }
        return .stream(result, headers: response.headers)
    }

    /// Passes a reply stream on, and notes when the call it answers is done.
    /// A call whose session was closed before its answer gets ``lostCallReply(to:isStateless:)``.
    private func tracking(
        _ stream: AsyncThrowingStream<Data, any Error>,
        of body: Data,
        sessionID: String,
        transport: StatefulHTTPServerTransport
    ) -> AsyncThrowingStream<Data, any Error> {
        let (result, continuation) = AsyncThrowingStream<Data, any Error>.makeStream()
        let task = Task {
            defer { self.callAnswered(sessionID: sessionID) }
            do {
                // The stream ends right after the answer, so the last chunk tells whether there was one.
                var last: Data?
                for try await chunk in stream {
                    last = chunk
                    continuation.yield(chunk)
                }
                // While the session is there, the client cancelled the call or can still fetch the answer.
                if self.sessions[sessionID]?.transport !== transport, !(last.map(Self.holdsReply) ?? false),
                    let reply = Self.lostCallReply(to: body)
                {
                    log.notice("Told a client that its call was lost with its session")
                    continuation.yield(Self.serverSentEvent(reply))
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in task.cancel() }
        return result
    }

    private func callAnswered(sessionID: String) {
        guard let session = sessions[sessionID] else { return }
        sessions[sessionID]?.pendingCalls = max(0, session.pendingCalls - 1)
    }

    /// Called when a response stream to a client finishes. Internal so tests can end the stream `respond(to:from:)` returns.
    func streamEnded(sessionID: String?) {
        guard let sessionID, let session = sessions[sessionID] else { return }
        sessions[sessionID]?.openStreams = max(0, session.openStreams - 1)
        sessions[sessionID]?.lastActivity = Date()
    }

    private func closeIdleSessions() async {
        // An open stream does not keep a session alive on its own: the stream's keep-alive
        // writes can succeed into a relay whose client is gone, so the stream never ends.
        // Requests are the liveness signal (`lastActivity` moves on every request), and a
        // session silent past the timeout is closed whether or not its stream still reports
        // open; the client starts a new session on its next request.
        let cutoff = Date().addingTimeInterval(-idleSessionTimeout)
        await closeSessions { $0.lastActivity < cutoff && $0.pendingCalls == 0 }
        await closeStatelessServers { $1.lastActivity < cutoff && !$1.calls.isRunningCall }
    }

    /// Closes every session, including the ones that are starting.
    private func closeAllSessions() async {
        sessionEpoch += 1
        await closeSessions { _ in true }
        await closeStatelessServers { _, _ in true }
    }

    /// Closes the sessions that depend on the Tailscale node, including the ones that are starting.
    /// Those that came through Cloudflare don't, so they go on.
    private func closeTailnetSessions() async {
        guard cloudflareHost != nil else { return await closeAllSessions() }
        tailnetEpoch += 1
        await closeSessions { $0.deviceID != nil }
        await closeStatelessServers { key, _ in key.host == nil }
    }

    /// Changes when the sessions that `peer` may start are closed, or every public one if `peer` is `nil`.
    private func epoch(for peer: TailnetPeer?) -> Int {
        peer == nil ? sessionEpoch : sessionEpoch + tailnetEpoch
    }

    private func closeSessions(where predicate: (Session) -> Bool) async {
        let closing = sessions.filter { predicate($0.value) }
        for id in closing.keys {
            sessions.removeValue(forKey: id)
        }
        for (_, session) in closing {
            session.calls.close()
            await session.transport.disconnect()
            await session.server.stop()
        }
        if !closing.isEmpty {
            log.info("Closed \(closing.count) remote sessions")
        }
    }

    private func closeStatelessServers(where predicate: (StatelessKey, StatelessServer) -> Bool) async {
        let closing = statelessServers.filter(predicate)
        for key in closing.keys {
            statelessServers.removeValue(forKey: key)
        }
        for running in closing.values {
            running.calls.close()
            await running.transport.disconnect()
            await running.server.stop()
        }
    }

    /// Ends the sessions that use a token, after the token is deleted or re-rolled.
    func closeSessions(forToken id: UUID) async {
        sessionRecords?.forget { _, record in record.tokenID == id }
        await closeSessions { $0.tokenID == id }
        await closeStatelessServers { key, _ in key.callerID == id }
    }

    /// Tells clients to fetch their tool lists again.
    /// Pass a token to notify only the sessions that use it.
    func notifyToolListChanged(forToken id: UUID? = nil) async {
        for (sessionID, session) in sessions where id == nil || session.tokenID == id {
            sessions[sessionID]?.announcesToolList = true
        }
        let servers =
            sessions.values.filter { id == nil || $0.tokenID == id }.map(\.server)
            + statelessServers.filter { id == nil || $0.key.callerID == id }.map(\.value.server)
        for server in servers {
            do {
                try await server.notify(ToolListChangedNotification.message())
            } catch {
                log.debug("Couldn't notify a remote session of a tool list change: \(error)")
            }
            // The prompts and skills on offer follow the tools.
            try? await server.notify(PromptListChangedNotification.message())
            try? await server.notify(ResourceListChangedNotification.message())
        }
    }

    private static func bearerToken(in request: MCP.HTTPRequest) -> String? {
        FunnelPolicy.bearerToken(in: request.value(forHeader: HTTPHeaderName.authorization))
    }

    /// The digest of the list that a token or grant last fetched, or `nil` if it isn't known.
    private func fetchedToolList(for id: UUID) -> String? {
        oauthEndpoints.authority.grant(id: id)?.toolListDigest ?? fetchedToolLists[id.uuidString]
    }

    /// The digests that ``toolListDefaults`` holds, keyed by the id of the token or grant.
    private var fetchedToolLists: [String: String] {
        toolListDefaults.dictionary(forKey: Self.fetchedToolListsKey) as? [String: String] ?? [:]
    }

    /// The tokens and grants whose last fetched tool list isn't the current one.
    /// The others may still use an older copy, which iMCP can't see.
    func outdatedToolLists() async -> Set<UUID> {
        var outdated: Set<UUID> = []
        let noted = oauthEndpoints.authority.allGrants.filter { $0.toolListDigest != nil }.map(\.id)
        for id in Set(fetchedToolLists.keys.compactMap(UUID.init(uuidString:))).union(noted) {
            guard let fetched = fetchedToolList(for: id), let digest = await toolListDigest?(id) else { continue }
            if digest != fetched { outdated.insert(id) }
        }
        return outdated
    }

    /// The reply to `tools/list`, which notes that the client has the list with `digest` once it was sent.
    /// The connection asks a stream for more only after it has written what it got.
    private func notingToolList(_ response: MCP.HTTPResponse, digest: String?, by id: UUID) async -> MCP.HTTPResponse {
        guard let digest, response.statusCode == 200 else { return response }
        guard case .stream(let stream) = response.body else {
            // A plain body is written in one go right after this.
            if let body = response.bodyData, Self.holdsResult(body) { await toolListWasFetched(digest, by: id) }
            return response
        }
        let sent = OSAllocatedUnfairLock(initialState: false)
        let noting = AsyncThrowingStream<Data, any Swift.Error> {
            if sent.withLock({ $0 }), !Task.isCancelled {
                sent.withLock { $0 = false }
                await self.toolListWasFetched(digest, by: id)
            }
            for try await event in stream {
                if Self.holdsResult(event) { sent.withLock { $0 = true } }
                return event
            }
            return nil
        }
        return .stream(noting, headers: response.headers)
    }

    /// Whether a JSON-RPC message, or a server-sent event with one, is a reply that isn't an error.
    private static func holdsResult(_ message: Data) -> Bool {
        rpcMessage(in: message)?["result"] != nil
    }

    /// Whether a JSON-RPC message, or a server-sent event with one, answers a request, with a result or an error.
    private static func holdsReply(_ message: Data) -> Bool {
        guard let reply = rpcMessage(in: message) else { return false }
        return reply["result"] != nil || reply["error"] != nil
    }

    /// The JSON-RPC message in `message`, which is the message itself or a server-sent event with one.
    private static func rpcMessage(in message: Data) -> [String: Any]? {
        var json = message
        if message.first != UInt8(ascii: "{") {
            json = Data()
            for line in message.split(separator: 0x0A) where line.starts(with: "data:".utf8) {
                json.append(line.dropFirst(5))
            }
        }
        return try? JSONSerialization.jsonObject(with: json) as? [String: Any]
    }

    /// Records the tool list that a token or grant has, so its sessions are not told again.
    private func toolListWasFetched(_ digest: String, by id: UUID) async {
        if !oauthEndpoints.authority.noteToolList(digest: digest, grant: id) {
            var fetched = fetchedToolLists
            fetched[id.uuidString] = digest
            toolListDefaults.set(fetched, forKey: Self.fetchedToolListsKey)
        }
        log.notice("A remote client fetched the tool list")
        // The list can change again while the client gets this one.
        guard await toolListDigest?(id) == digest else { return }
        for (sessionID, session) in sessions where session.tokenID == id {
            sessions[sessionID]?.announcesToolList = false
        }
    }

    /// The method of a JSON-RPC request, or `nil` for a notification, a response, a batch or anything else.
    private static func rpcMethod(of body: Data) -> String? {
        guard let message = try? JSONSerialization.jsonObject(with: body) as? [String: Any], message["id"] != nil
        else { return nil }
        return message["method"] as? String
    }

    static let toolListChangedEvent = Data(
        "event: message\ndata: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\"}\n\n".utf8
    )

    /// The answer to a request, with the notice that the tool list changed sent ahead of it on the same stream.
    static func announcingToolListChange(
        before stream: AsyncThrowingStream<Data, Swift.Error>
    ) -> AsyncThrowingStream<Data, Swift.Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(toolListChangedEvent)
            let forwarding = Task {
                do {
                    for try await chunk in stream { continuation.yield(chunk) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in forwarding.cancel() }
        }
    }

    private static func isInitializeRequest(_ body: Data) -> Bool {
        let message = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        return message?["method"] as? String == "initialize"
    }

    // MARK: Host name

    /// A host name for the node, made from the Mac's name,
    /// such as `mattts-macbook-pro-imcp` for "Mattt's MacBook Pro".
    static func defaultHostname(computerName: String?) -> String {
        sanitizedHostname("\(computerName ?? "Mac") iMCP") ?? "imcp"
    }

    /// A DNS label made from a name, or `nil` if the name has no letters or digits.
    static func sanitizedHostname(_ name: String) -> String? {
        var label = ""
        for character in name.lowercased() {
            if character.isASCII, character.isLetter || character.isNumber {
                label.append(character)
            } else if character == "'" || character == "\u{2019}" {
                continue
            } else if !label.isEmpty, label.last != "-" {
                label.append("-")
            }
        }
        while label.last == "-" { label.removeLast() }
        label = String(label.prefix(63))
        while label.last == "-" { label.removeLast() }
        return label.isEmpty ? nil : label
    }
}

/// A phone's WebSocket that says when the phone has proved that it's paired.
private struct HandshakeWire: MobileFrameWire {
    let wire: MobileServerWebSocketWire
    let authenticated: @Sendable () async -> Void

    func sendFrame(_ data: Data) async throws { try await wire.sendFrame(data) }
    func receiveFrame() async throws -> Data? { try await wire.receiveFrame() }
    func close() async { await wire.close() }
    func peerAuthenticated() async {
        await wire.peerAuthenticated()
        await authenticated()
    }
}

// MARK: - HTTP connection

extension HTTPRequestMessage {
    private static let httpMethods: Set<String> = ["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"]

    private static let rpcMethods: Set<String> = [
        "initialize", "ping", "server/discover", "completion/complete", "logging/setLevel",
        "tools/list", "tools/call", "prompts/list", "prompts/get",
        "resources/list", "resources/read", "resources/templates/list",
        "resources/subscribe", "resources/unsubscribe", "subscriptions/listen",
        "notifications/initialized", "notifications/cancelled", "notifications/progress",
        "notifications/roots/list_changed",
    ]

    /// The JSON-RPC method in the body, if there is one.
    private var rpcMethod: String? {
        (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["method"] as? String
    }

    /// Whether the reply is a stream that stays open until the client closes it.
    var opensListeningStream: Bool {
        method == "GET" || rpcMethod == "subscriptions/listen"
    }

    /// The request in a log line: its method, path, JSON-RPC method and a short hash of its session,
    /// which matches the lines of one session without giving the session's ID away.
    ///
    /// The log keeps this as public text and anyone can send a request, so it only has names from fixed lists.
    /// Anything else that the client sent is "other".
    var logName: String {
        let isKnownPath =
            path == "/mcp" || OAuthEndpoints.handles(path: path) || PublicSite.handles(path: path)
        var name = "\(Self.httpMethods.contains(method) ? method : "other") \(isKnownPath ? path : "other path")"
        if let rpc = rpcMethod {
            name += " \(Self.rpcMethods.contains(rpc) ? rpc : "other method")"
        }
        guard let session = header(HTTPHeaderName.sessionID) else { return "\(name), no session" }
        let hash = SHA256.hash(data: Data(session.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
        return "\(name), session \(hash)"
    }
}

/// One client connection to the remote access server.
/// It reads a request, writes the response, and repeats while the client keeps the connection open.
final class HTTPServerConnection: @unchecked Sendable {
    typealias Handler = @Sendable (HTTPRequestMessage) async -> (ServedResponse, keepAlive: Bool)

    /// How long a connection can wait for a request.
    static let idleTimeout: Duration = .seconds(120)
    /// How long the peer has to accept each write.
    static let sendTimeout: Duration = .seconds(30)
    /// How often an open event stream gets a comment, so that a closed connection is noticed.
    static let keepAliveInterval: Duration = .seconds(25)

    private let connection: any TailnetConnection
    private let limits: HTTPRequestParser.Limits
    /// Whether a request's headers earn it the larger body that `limits` allows.
    private let allowsLargerBody: @Sendable (HTTPRequestMessage) -> Bool
    private let idleTimeout: Duration
    /// How long a new connection can wait for its first request, if shorter than `idleTimeout`.
    private let firstRequestTimeout: Duration?
    private var servedRequests = 0
    /// How long a request can take to arrive in full, from its first byte.
    /// Without it, a client that sends one byte at a time keeps the connection for as long as it likes.
    private let requestDeadline: Duration?
    /// Whether to read while a listening stream is open, so that one its client closed ends at once
    /// rather than at the next keep-alive. The connection must be able to read and write at the same time,
    /// and end a read when its task is cancelled.
    private let noticesClosedPeer: Bool
    // Only `serve(_:streamEnded:)` reads and writes the buffer, one request at a time.
    private var buffer = Data()

    init(
        _ connection: any TailnetConnection,
        limits: HTTPRequestParser.Limits = .tailnet,
        allowsLargerBody: @escaping @Sendable (HTTPRequestMessage) -> Bool = { _ in false },
        idleTimeout: Duration = HTTPServerConnection.idleTimeout,
        firstRequestTimeout: Duration? = nil,
        requestDeadline: Duration? = nil,
        noticesClosedPeer: Bool = false
    ) {
        self.connection = connection
        self.limits = limits
        self.allowsLargerBody = allowsLargerBody
        self.idleTimeout = idleTimeout
        self.firstRequestTimeout = firstRequestTimeout
        self.requestDeadline = requestDeadline
        self.noticesClosedPeer = noticesClosedPeer
    }

    typealias UpgradeHandler = @Sendable (HTTPRequestMessage, any TailnetConnection, Data) async -> Bool

    /// Serves requests until the client or the handler ends the connection, then closes it.
    func serve(
        _ handler: Handler,
        onUpgrade: UpgradeHandler? = nil,
        streamEnded: @Sendable (String?) async -> Void
    ) async {
        let upgraded = await serveRequests(handler, onUpgrade: onUpgrade, streamEnded: streamEnded)
        if !upgraded {
            // No read is in progress here, so closing can't affect a reused descriptor.
            await connection.close()
        }
    }

    private func serveRequests(
        _ handler: Handler,
        onUpgrade: UpgradeHandler?,
        streamEnded: @Sendable (String?) async -> Void
    ) async -> Bool {
        while let result = await readRequest() {
            // The server cancels the connection when it stops.
            guard !Task.isCancelled else { return false }
            switch result {
            case .request(let message, _):
                if let onUpgrade, await onUpgrade(message, connection, buffer) {
                    return true
                }
                servedRequests += 1
                let received = ContinuousClock.now
                let (response, keepAlive) = await handler(message)
                let shouldKeepAlive = keepAlive && message.keepAlive
                let written = await write(
                    response,
                    to: message,
                    keepAlive: shouldKeepAlive,
                    streamEnded: streamEnded
                )
                if let notice = Self.cutReplyNotice(
                    for: message,
                    delivered: written.delivered,
                    after: .now - received
                ) {
                    log.notice("\(notice, privacy: .public)")
                }
                guard written.isReusable, shouldKeepAlive else { return false }
            case .failure(let status, let reason):
                _ = await write(
                    .mcp(.error(statusCode: status, .invalidRequest(reason))),
                    to: nil,
                    keepAlive: false,
                    streamEnded: streamEnded
                )
                return false
            case .incomplete:
                return false
            }
        }
        return false
    }

    /// The next request, or `nil` when the connection closes or waits too long.
    private func readRequest() async -> HTTPRequestParser.Result? {
        var sentContinue = false
        // When the request's first byte arrived. Bytes left over from the last read count as arrived.
        var firstByte: ContinuousClock.Instant? = buffer.isEmpty ? nil : .now
        var parsedHead: HTTPRequestParser.ParsedHead?
        while true {
            if parsedHead == nil {
                switch HTTPRequestParser.parseHead(buffer, limits: limits, allowsLargerBody: allowsLargerBody) {
                case .head(let head):
                    parsedHead = head
                case .failure(let status, let reason):
                    return .failure(status: status, reason: reason)
                case .incomplete:
                    break
                }
            }
            if let head = parsedHead, buffer.count >= head.totalLength {
                let message = head.complete(from: buffer)
                let length = head.totalLength
                buffer =
                    buffer.count > length ? buffer.subdata(in: buffer.startIndex + length ..< buffer.endIndex) : Data()
                return .request(message, length: length)
            }
            if let head = parsedHead, head.expectsContinue, !sentContinue {
                sentContinue = true
                guard await send(HTTPResponseEncoder.continueResponse) else { return nil }
            }
            var timeout = idleTimeout
            // A client that connects and sends nothing doesn't hold the slot for the whole idle time.
            if servedRequests == 0, firstByte == nil, let firstRequestTimeout { timeout = firstRequestTimeout }
            if let requestDeadline, let firstByte {
                let remaining = requestDeadline - (.now - firstByte)
                // The request took too long. Close the connection.
                guard remaining > .zero else { return nil }
                timeout = min(timeout, remaining)
            }
            guard let data = await receive(timeout: timeout) else { return nil }
            firstByte = firstByte ?? .now
            buffer.append(data)
        }
    }

    private func receive(timeout: Duration) async -> Data? {
        guard let data = try? await connection.receive(timeout: timeout), !data.isEmpty else {
            return nil
        }
        return data
    }

    private func send(_ data: Data) async -> Bool {
        do {
            try await connection.send(data, timeout: Self.sendTimeout)
            return true
        } catch {
            log.debug("Couldn't send to a remote client: \(error.localizedDescription, privacy: .private)")
            return false
        }
    }

    /// What to log about a reply that the client didn't get in full, or `nil` if it missed nothing.
    /// A client closes its listening stream (`GET /mcp` or `subscriptions/listen`) when it's done with it,
    /// which loses no reply.
    static func cutReplyNotice(for request: HTTPRequestMessage, delivered: Bool, after elapsed: Duration) -> String? {
        guard !delivered, request.path != "/mcp" || !request.opensListeningStream else { return nil }
        let seconds = elapsed.formatted(.units(allowed: [.seconds], fractionalPart: .show(length: 1)))
        return "The reply to \(request.logName) was cut off after \(seconds)"
    }

    private struct Written {
        /// Whether the whole reply was written.
        var delivered: Bool
        /// Whether the connection can take another request.
        var isReusable: Bool
    }

    private func write(
        _ served: ServedResponse,
        to request: HTTPRequestMessage?,
        keepAlive: Bool,
        streamEnded: @Sendable (String?) async -> Void
    ) async -> Written {
        let response: MCP.HTTPResponse
        switch served {
        case .mcp(let mcp):
            response = mcp
        case .raw(let status, let headers, let body):
            var data = HTTPResponseEncoder.head(
                status: status,
                headers: headers,
                contentLength: body.count,
                keepAlive: keepAlive
            )
            data.append(body)
            let sent = await send(data)
            return Written(delivered: sent, isReusable: sent)
        }
        guard case .stream(let stream) = response.body else {
            let body = response.bodyData ?? Data()
            var data = HTTPResponseEncoder.head(
                status: response.statusCode,
                headers: response.headers,
                contentLength: body.count,
                keepAlive: keepAlive
            )
            data.append(body)
            let sent = await send(data)
            return Written(delivered: sent, isReusable: sent)
        }

        var headers = response.headers
        let sessionID = headers[HTTPHeaderName.sessionID]
        headers["X-Accel-Buffering"] = "no"
        // Only a listening stream ends when its client closes. A call goes on without its client,
        // which can still fetch the reply with `Last-Event-ID`.
        let watchesPeer = noticesClosedPeer && request?.method == "GET"
        let head = HTTPResponseEncoder.head(
            status: 200,
            headers: headers,
            contentLength: nil,
            keepAlive: keepAlive && !watchesPeer
        )
        var written = Written(delivered: false, isReusable: false)
        if await send(head) {
            written = await pipe(stream, watchesPeer: watchesPeer)
        }
        if !written.delivered { log.debug("A client closed its event stream") }
        await streamEnded(sessionID)
        return written
    }

    private actor SerialChunkWriter {
        private let send: @Sendable (Data) async -> Bool
        private var isFinished = false

        init(_ send: @escaping @Sendable (Data) async -> Bool) {
            self.send = send
        }

        func write(_ data: Data) async -> Bool {
            guard !isFinished else { return true }
            return await send(data)
        }

        /// Ends the body. Nothing can follow it.
        func finish() async -> Bool {
            isFinished = true
            return await send(HTTPResponseEncoder.lastChunk)
        }
    }

    /// Sends a stream's events as chunks, with a comment while the stream is quiet, then ends the body.
    private func pipe(_ stream: AsyncThrowingStream<Data, Swift.Error>, watchesPeer: Bool) async -> Written {
        let writer = SerialChunkWriter { [self] data in
            await self.send(data)
        }
        let ended = Written(delivered: false, isReusable: false)
        return await withTaskGroup(of: Written?.self) { group in
            group.addTask {
                do {
                    for try await event in stream {
                        guard await writer.write(HTTPResponseEncoder.chunk(event)) else { return ended }
                    }
                } catch {
                    log.debug("Remote event stream ended with an error: \(error)")
                }
                // A stream also ends when the server stops, before its reply.
                let delivered = !Task.isCancelled
                return Written(delivered: delivered, isReusable: await writer.finish() && !watchesPeer)
            }
            group.addTask {
                while true {
                    try? await Task.sleep(for: Self.keepAliveInterval)
                    if Task.isCancelled { return nil }
                    guard await writer.write(HTTPResponseEncoder.chunk(Data(": keep-alive\n\n".utf8))) else {
                        return ended
                    }
                }
            }
            if watchesPeer {
                group.addTask { [connection] in
                    // A read that times out can still take the next bytes, so wait longer than any stream lasts.
                    let data = try? await connection.receive(timeout: .seconds(24 * 60 * 60))
                    // A client that sends more is still there. The connection closes after this stream either way.
                    return data?.isEmpty == false ? nil : ended
                }
            }
            // The group ends the read and waits for it, so none is in progress when the connection closes.
            defer { group.cancelAll() }
            for await case let result? in group { return result }
            return ended
        }
    }
}
