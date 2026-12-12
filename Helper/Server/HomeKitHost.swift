import Darwin
import Foundation
import MCP
import OSLog

/// Which copy of iMCP Helper this process is.
///
/// launchd starts the agent for iMCP's Mach service. macOS treats a process that launchd starts as a
/// system service (RunningBoard identity `osservice`), and FrontBoard declines to create a window scene
/// for it, so the helper never loads HomeKit there: HomeKit refuses a process without a visible scene.
/// Seen on macOS 27.2.1 and 27.3 with an agent loaded by hand, which is the only way to load it when
/// SMAppService refuses an unsandboxed agent from the sandboxed app.
///
/// LaunchServices starts the same app as an app (identity `app`), which gets a window scene and HomeKit.
/// So the agent starts that second copy, the HomeKit host, and hands it the Home calls.
/// Everything else (Terminal, Messages staging, Voice Memos, Shortcuts) stays in the agent.
enum HelperRole: Equatable {
    case agent
    case homeKitHost

    /// The argument that the agent starts the HomeKit host with.
    static let homeKitHostArgument = "--homekit-host"

    static var current: HelperRole {
        CommandLine.arguments.contains(homeKitHostArgument) ? .homeKitHost : .agent
    }
}

extension HomeHelperIdentity {
    /// The agent's second Mach service, where the HomeKit host checks in.
    static func homeKitHostServiceName(appBundleIdentifier: String) -> String {
        appBundleIdentifier + ".home-host"
    }
}

/// What the HomeKit host calls on the agent once it serves Home.
/// On the same connection the host exports `HomeHelperXPC`, which the agent calls with the Home calls.
@objc(HomeKitHostRegistry)
protocol HomeKitHostRegistry {
    func hostIsReady(reply: @escaping @Sendable () -> Void)
}

/// The other copy of iMCP Helper, as each copy requires it.
enum HelperPeer {
    /// This helper's own identifier and team, which the other copy must be signed with.
    static func requirement() -> String? {
        guard let identifier = Bundle.main.bundleIdentifier,
            let team = HomeHelperIdentity.ownTeamIdentifier(),
            let requirement = HomeHelperIdentity.helperRequirement(helperBundleIdentifier: identifier, team: team),
            HelperXPCListener.isParseable(requirement)
        else { return nil }
        return requirement
    }

    static var appBundleIdentifier: String {
        HomeHelperIdentity.appBundleIdentifier(helperBundleIdentifier: Bundle.main.bundleIdentifier)
    }
}

/// Calls an XPC reply at most once, whichever of the answer and the error comes first.
final class ReplyOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var reply: (@Sendable (Data) -> Void)?

    init(_ reply: @escaping @Sendable (Data) -> Void) {
        self.reply = reply
    }

    func callAsFunction(_ data: Data) {
        lock.lock()
        let reply = self.reply
        self.reply = nil
        lock.unlock()
        reply?(data)
    }
}

// MARK: - Agent

/// The agent's side: listens on the host service, starts the HomeKit host when a Home call needs it,
/// and gives each call the host's connection, or nil when the host didn't check in in time.
final class HomeKitHostLink: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    /// How long a call waits for the host to start and check in.
    static let startTimeout: TimeInterval = 25
    /// How soon the agent starts the host again after a start that hasn't checked in.
    static let relaunchInterval: TimeInterval = 15

    private let listener: NSXPCListener
    private let requirement: String?
    private let lock = NSLock()
    private var host: NSXPCConnection?
    private var waiters: [UUID: @Sendable (NSXPCConnection?) -> Void] = [:]
    private var lastLaunch: Date?
    private let log = Logger.service("helper.homekit-host")

    override init() {
        requirement = HelperPeer.requirement()
        listener = HelperXPCListener.makeListener(
            machServiceName: HomeHelperIdentity.homeKitHostServiceName(
                appBundleIdentifier: HelperPeer.appBundleIdentifier
            )
        )
        super.init()
        listener.delegate = self
        if requirement == nil {
            log.error("iMCP Helper isn't signed with a team identifier, so it can't verify its HomeKit host.")
        }
    }

    func resume() { listener.resume() }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard let requirement else { return false }
        // Only another copy of this helper, signed by the same team, may serve Home through the agent.
        HelperXPCListener.setCodeSigningRequirement(requirement, on: connection)
        connection.exportedInterface = NSXPCInterface(with: HomeKitHostRegistry.self)
        connection.exportedObject = HostCheckIn(link: self, connection: connection)
        connection.remoteObjectInterface = NSXPCInterface(with: HomeHelperXPC.self)
        connection.invalidationHandler = { [weak self, weak connection] in self?.ended(connection) }
        connection.interruptionHandler = { [weak self, weak connection] in self?.ended(connection) }
        connection.resume()
        return true
    }

    fileprivate func checkedIn(_ connection: NSXPCConnection) {
        lock.lock()
        host = connection
        lastLaunch = nil
        let ready = waiters
        waiters.removeAll()
        lock.unlock()
        log.notice("The HomeKit host checked in.")
        for waiter in ready.values { waiter(connection) }
    }

    private func ended(_ connection: NSXPCConnection?) {
        lock.lock()
        let wasHost = connection != nil && host === connection
        if wasHost { host = nil }
        lock.unlock()
        if wasHost { log.notice("The HomeKit host ended. The next Home call starts it again.") }
    }

    /// The host's connection, if the host is checked in now.
    var current: NSXPCConnection? {
        lock.lock()
        defer { lock.unlock() }
        return host
    }

    /// Starts the host unless it is checked in or was started a moment ago.
    func prepareHost() {
        lock.lock()
        let shouldLaunch = host == nil && !isLaunchRecent()
        if shouldLaunch { lastLaunch = Date() }
        lock.unlock()
        if shouldLaunch { launchHost() }
    }

    /// Calls `body` with the host's connection, starting the host first if it isn't checked in.
    /// `body` gets nil when the host doesn't check in within `startTimeout`.
    func withHost(_ body: @escaping @Sendable (NSXPCConnection?) -> Void) {
        lock.lock()
        if let host {
            lock.unlock()
            body(host)
            return
        }
        let id = UUID()
        waiters[id] = body
        let shouldLaunch = !isLaunchRecent()
        if shouldLaunch { lastLaunch = Date() }
        lock.unlock()
        if shouldLaunch { launchHost() }
        DispatchQueue.global().asyncAfter(deadline: .now() + HomeKitHostLink.startTimeout) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let waiter = self.waiters.removeValue(forKey: id)
            self.lock.unlock()
            if let waiter {
                self.log.error("The HomeKit host didn't check in within \(Int(HomeKitHostLink.startTimeout)) seconds.")
                waiter(nil)
            }
        }
    }

    /// Whether a start is under way. Called with the lock held.
    private func isLaunchRecent() -> Bool {
        guard let lastLaunch else { return false }
        return Date().timeIntervalSince(lastLaunch) < HomeKitHostLink.relaunchInterval
    }

    /// Starts this helper again through LaunchServices, as an app, hidden and in the background.
    /// `open` returns once LaunchServices has the app; the host then checks in on the host service.
    /// The agent never starts UIKit, so LaunchServices doesn't take it for the running app.
    private func launchHost() {
        let arguments = [
            "/usr/bin/open", "-g", "-j", Bundle.main.bundlePath, "--args", HelperRole.homeKitHostArgument,
        ]
        var argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) } + [nil]
        defer { for pointer in argv { free(pointer) } }
        var pid: pid_t = 0
        let result = posix_spawn(&pid, "/usr/bin/open", nil, nil, &argv, environ)
        guard result == 0 else {
            log.error("Couldn't start the HomeKit host: \(String(cString: strerror(result)), privacy: .public)")
            return
        }
        log.notice("Starting the HomeKit host.")
        // Reap `open`, which exits as soon as LaunchServices has started the app.
        DispatchQueue.global().async {
            var status: Int32 = 0
            waitpid(pid, &status, 0)
        }
    }
}

/// What the agent exports to each connection on its host service, so that it knows which one checked in.
private final class HostCheckIn: NSObject, HomeKitHostRegistry, @unchecked Sendable {
    private weak var link: HomeKitHostLink?
    private weak var connection: NSXPCConnection?

    init(link: HomeKitHostLink, connection: NSXPCConnection) {
        self.link = link
        self.connection = connection
    }

    func hostIsReady(reply: @escaping @Sendable () -> Void) {
        if let connection { link?.checkedIn(connection) }
        reply()
    }
}

/// The agent's XPC service for iMCP. The privileged work runs here, as before,
/// and the Home calls (status, Home access, and the Home tools) go to the HomeKit host.
final class AgentXPCService: NSObject, HomeHelperXPC, @unchecked Sendable {
    private let link: HomeKitHostLink
    /// Runs Terminal, Messages staging, Voice Memos and Shortcuts, which need no window.
    private let local: HelperXPCService

    init(link: HomeKitHostLink) {
        self.link = link
        local = HelperXPCService(
            dispatcher: HomeToolDispatcher(backend: AgentHomeBackend()),
            status: HelperPublishedStatus(),
            requestHomeAccess: {}
        )
    }

    func status(reply: @escaping @Sendable (Data) -> Void) {
        // Before Allow nothing may load HomeKit, so the host isn't started and iMCP offers Allow.
        guard HomeAccessGate.isRequested(in: .standard) else {
            reply(Self.status(.notRequested, detail: nil))
            return
        }
        guard let host = link.current else {
            // iMCP reads the status often and waits only briefly, so answer now and start the host for later reads.
            link.prepareHost()
            reply(Self.status(.checking, detail: "Starting iMCP+ Helper's HomeKit host."))
            return
        }
        let fallback = Self.status(.checking, detail: "iMCP+ Helper's HomeKit host didn't answer.")
        Self.forward(to: host, fallback: fallback, reply: reply) { $0.status(reply: $1) }
    }

    func requestHomeAccess(reply: @escaping @Sendable (Data) -> Void) {
        let fallback = Self.status(.checking, detail: "iMCP+ Helper couldn't start its HomeKit host. Try again.")
        link.withHost { host in
            guard let host else { return reply(fallback) }
            Self.forward(to: host, fallback: fallback, reply: reply) { $0.requestHomeAccess(reply: $1) }
        }
    }

    func callTool(_ request: Data, reply: @escaping @Sendable (Data) -> Void) {
        let notStarted = Self.failure(
            "iMCP+ Helper couldn't start its HomeKit host, so the Home tool didn't run. Try again."
        )
        link.withHost { host in
            guard let host else { return reply(notStarted) }
            // A lost answer doesn't prove that a change didn't happen, so the error says so and iMCP doesn't retry.
            let lost = Self.failure(
                "iMCP+ Helper's HomeKit host stopped answering. The change may have happened. Check the home before trying again."
            )
            Self.forward(to: host, fallback: lost, reply: reply) { $0.callTool(request, reply: $1) }
        }
    }

    func terminal(_ request: Data, reply: @escaping @Sendable (Data) -> Void) {
        local.terminal(request, reply: reply)
    }

    func stageFile(_ request: Data, reply: @escaping @Sendable (Data) -> Void) {
        local.stageFile(request, reply: reply)
    }

    func voiceMemoRename(_ request: Data, reply: @escaping @Sendable (Data) -> Void) {
        local.voiceMemoRename(request, reply: reply)
    }

    func signShortcut(_ request: Data, reply: @escaping @Sendable (Data) -> Void) {
        local.signShortcut(request, reply: reply)
    }

    /// Sends one call to the host and passes its answer on, or `fallback` if the connection fails first.
    private static func forward(
        to host: NSXPCConnection,
        fallback: Data,
        reply: @escaping @Sendable (Data) -> Void,
        _ call: (any HomeHelperXPC, @escaping @Sendable (Data) -> Void) -> Void
    ) {
        let once = ReplyOnce(reply)
        guard let proxy = host.remoteObjectProxyWithErrorHandler({ _ in once(fallback) }) as? any HomeHelperXPC
        else {
            once(fallback)
            return
        }
        call(proxy) { once($0) }
    }

    private static func status(_ access: HomeAccess, detail: String?) -> Data {
        let status = HomeXPCStatus(
            protocolVersion: HomeHelperIdentity.protocolVersion,
            homeKitReady: false,
            detail: detail,
            access: access
        )
        return (try? JSONEncoder().encode(status)) ?? Data()
    }

    private static func failure(_ message: String) -> Data {
        (try? JSONEncoder().encode(HomeXPCResponse.failure(message))) ?? Data()
    }
}

/// The agent never runs a Home tool itself; `AgentXPCService` sends them to the host.
private struct AgentHomeBackend: HomeBackend {
    func call(_ tool: String, _ input: [String: Value]) async throws -> Value {
        throw HomeError("Home runs in iMCP+ Helper's HomeKit host.")
    }
}

// MARK: - HomeKit host

/// The HomeKit host's side: checks in with the agent on the agent's host service
/// and serves the Home calls that come back on that connection.
final class HomeKitHostConnection: @unchecked Sendable {
    private let exported: HelperXPCService
    private let requirement: String
    private let serviceName: String
    private let lock = NSLock()
    private var connection: NSXPCConnection?
    private var failures = 0
    private let log = Logger.service("helper.homekit-host")

    init(exported: HelperXPCService) throws {
        guard let requirement = HelperPeer.requirement() else {
            throw HomeError(
                "iMCP+ Helper isn't signed with a team identifier, so its HomeKit host can't verify the agent."
            )
        }
        self.exported = exported
        self.requirement = requirement
        serviceName = HomeHelperIdentity.homeKitHostServiceName(appBundleIdentifier: HelperPeer.appBundleIdentifier)
    }

    func start() { connect() }

    private func connect() {
        let connection = Self.makeConnection(machServiceName: serviceName)
        // The agent must be this helper, signed by the same team.
        HelperXPCListener.setCodeSigningRequirement(requirement, on: connection)
        connection.exportedInterface = NSXPCInterface(with: HomeHelperXPC.self)
        connection.exportedObject = exported
        connection.remoteObjectInterface = NSXPCInterface(with: HomeKitHostRegistry.self)
        // The agent ended, such as when launchd stopped it: check in with the next one,
        // which launchd starts when the message reaches the service.
        connection.interruptionHandler = { [weak self] in self?.retry { $0.checkIn() } }
        connection.invalidationHandler = { [weak self] in self?.retry { $0.connect() } }
        lock.lock()
        self.connection = connection
        lock.unlock()
        connection.resume()
        checkIn()
    }

    private func checkIn() {
        lock.lock()
        let connection = connection
        lock.unlock()
        guard let connection else { return }
        let registry =
            connection.remoteObjectProxyWithErrorHandler { [weak self] error in
                self?.log.error("Couldn't check in with iMCP+ Helper: \(error.localizedDescription, privacy: .public)")
            } as? any HomeKitHostRegistry
        registry?.hostIsReady { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.failures = 0
            self.lock.unlock()
            self.log.notice("Checked in with iMCP+ Helper.")
        }
    }

    /// Tries again after a pause that grows with each failure, up to 30 seconds.
    private func retry(_ action: @escaping @Sendable (HomeKitHostConnection) -> Void) {
        lock.lock()
        failures += 1
        let delay = min(30, 2 * Double(failures))
        lock.unlock()
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            action(self)
        }
    }

    // The Mac Catalyst SDK marks `NSXPCConnection.init(machServiceName:options:)` unavailable,
    // although Foundation provides it at runtime, so the host calls it through the Objective-C runtime
    // as `HelperXPCListener` does for the listener.
    private static func makeConnection(machServiceName: String) -> NSXPCConnection {
        let allocated = NSXPCConnection.perform(NSSelectorFromString("alloc")).takeUnretainedValue()
        let initializer = NSSelectorFromString("initWithMachServiceName:options:")
        typealias Initializer = @convention(c) (AnyObject, Selector, NSString, UInt) -> AnyObject
        let implementation = unsafeBitCast(allocated.method(for: initializer), to: Initializer.self)
        return implementation(allocated, initializer, machServiceName as NSString, 0) as! NSXPCConnection
    }
}
