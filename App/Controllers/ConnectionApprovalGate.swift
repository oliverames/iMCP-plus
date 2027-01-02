import Foundation
import MCP

import struct Foundation.UUID
import struct os.OSAllocatedUnfairLock

/// The approval state of one MCP connection.
///
/// The SDK runs each request in its own task
/// and returns from `Server.start(transport:)`
/// before the client sends `initialize`.
/// A client can send other requests before `initialize`,
/// or while its `initialize` waits for the user to decide.
/// The gate records the decision so that handlers can refuse those requests.
actor ConnectionApprovalGate {
    private enum State {
        case pending
        case deciding
        case approved
        case denied
    }

    private var state = State.pending
    private var onFirstRequest: (@Sendable (MCP.Implementation) async throws -> Void)?
    /// Whether a request without a session asked for the decision.
    private var isStateless = false

    /// The check for `Server.init(admissionCheck:)`, which runs before the server answers `initialize`.
    ///
    /// ``MCP/Server/start(transport:gate:admit:registerHandlers:)`` sets what it asks.
    /// The other requests that reach the check have no approved handler, so ``requireApproval()`` refuses them.
    /// A client of MCP 2026-07-28 sends no `initialize`, so ``ApprovalTransport`` asks for it.
    nonisolated var admissionCheck: MCP.Server.AdmissionCheck {
        { context in
            guard context.method == Initialize.name, let client = context.clientInfo else { return }
            try await self.initialize(client)
        }
    }

    private func initialize(_ client: MCP.Implementation) async throws {
        // A client can try MCP 2026-07-28 first and then go back to the handshake.
        // The decision about the connection stands, and `ApprovalTransport` held this until it was made.
        if isStateless { return try requireApproval() }
        try await onFirstRequest?(client)
    }

    /// Asks for the decision for a client that sends requests without a session.
    fileprivate func admitStateless(_ client: MCP.Implementation) async throws {
        guard state == .pending else { return }
        isStateless = true
        try await onFirstRequest?(client)
    }

    fileprivate func setFirstRequestHandler(
        _ handler: @escaping @Sendable (MCP.Implementation) async throws -> Void
    ) {
        onFirstRequest = handler
    }

    /// Asks for a decision on the connection.
    ///
    /// Only the first call runs `decide`.
    /// Later calls throw without asking,
    /// whether the first decision is pending, approved, or denied.
    ///
    /// - Returns: What `decide` returned for an approved connection.
    /// - Throws: `MCPError.connectionClosed` if `decide` denies the connection by returning `nil`,
    ///   or `MCPError.invalidRequest` if a decision was already requested.
    @discardableResult
    func approve<Admission: Sendable>(using decide: @Sendable () async -> Admission?) async throws -> Admission {
        guard state == .pending else {
            throw MCPError.invalidRequest("Connection approval was already requested")
        }

        state = .deciding
        let admission = await decide()
        state = admission != nil ? .approved : .denied

        guard let admission else {
            throw MCPError.connectionClosed
        }
        return admission
    }

    /// Asks for a yes-or-no decision on the connection.
    /// See ``approve(using:)-(()->Admission?)``.
    func approve(using decide: @Sendable () async -> Bool) async throws {
        try await approve { await decide() ? () : nil }
    }

    /// Whether the user approved the connection.
    var isApproved: Bool {
        state == .approved
    }

    /// Throws unless the user approved the connection.
    func requireApproval() throws {
        guard isApproved else {
            throw MCPError.invalidRequest("Connection is not approved")
        }
    }
}

/// Asks for approval on the first request of a client that has no session, and holds the client's messages
/// until the decision.
///
/// The SDK looks up the handler of a request before its admission check,
/// and iMCP registers the handlers only after approval,
/// so a request that arrived before the decision would fail instead of waiting for it.
/// `server/discover` doesn't wait, because a client allows only a few seconds for it.
/// It tells the name, version and abilities of iMCP, and nothing of the person's.
///
/// The messages of a client that starts with `initialize` pass unchanged.
actor ApprovalTransport: TransportWrapper {
    /// More messages than a client sends while it waits.
    static let maximumHeldMessages = 256

    private struct Opening: Decodable {
        struct Parameters: Decodable {
            struct Meta: Decodable {
                enum CodingKeys: String, CodingKey {
                    case protocolVersion = "io.modelcontextprotocol/protocolVersion"
                    case clientInfo = "io.modelcontextprotocol/clientInfo"
                }
                var protocolVersion: String?
                var clientInfo: MCP.Implementation?
            }
            var _meta: Meta?
        }
        var method: String?
        var params: Parameters?

        var isStateless: Bool {
            params?._meta?.protocolVersion.map(MCP.Version.stateless.contains) ?? false
        }
    }

    private enum State {
        /// Nothing says yet which kind of client it is.
        case waiting
        case holding([Data])
        case passing
    }

    nonisolated let wrapped: any Transport
    private let gate: ConnectionApprovalGate
    private var state = State.waiting

    init(_ wrapped: any Transport, gate: ConnectionApprovalGate) {
        self.wrapped = wrapped
        self.gate = gate
    }

    func receive() async -> AsyncThrowingStream<Data, any Swift.Error> {
        let messages = await wrapped.receive()
        let (stream, continuation) = AsyncThrowingStream<Data, any Swift.Error>.makeStream()
        // This goes on reading while a decision is pending, so that a client that leaves ends the stream,
        // which closes the approval window.
        let reader = Task {
            do {
                for try await message in messages {
                    try self.pass(message, to: continuation)
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in reader.cancel() }
        return stream
    }

    private func pass(
        _ message: Data,
        to continuation: AsyncThrowingStream<Data, any Swift.Error>.Continuation
    ) throws {
        if case .passing = state {
            continuation.yield(message)
            return
        }
        let opening = try? JSONDecoder().decode(Opening.self, from: message)
        let isDiscovery = opening?.isStateless == true && opening?.method == DiscoverServer.name

        if case .holding(var held) = state {
            if isDiscovery {
                continuation.yield(message)
            } else {
                guard held.count < Self.maximumHeldMessages else {
                    throw MCPError.invalidRequest("Too many messages before approval")
                }
                held.append(message)
                state = .holding(held)
            }
            return
        }

        guard let opening, opening.isStateless else {
            if opening?.method == Initialize.name { state = .passing }
            continuation.yield(message)
            return
        }
        state = .holding(isDiscovery ? [] : [message])
        if isDiscovery { continuation.yield(message) }
        let client = opening.params?._meta?.clientInfo ?? .init(name: "Unknown client", version: "")
        Task {
            // After a denial the messages go on too: without handlers, each gets an error.
            try? await gate.admitStateless(client)
            self.release(to: continuation)
        }
    }

    private func release(to continuation: AsyncThrowingStream<Data, any Swift.Error>.Continuation) {
        guard case .holding(let held) = state else { return }
        state = .passing
        for message in held { continuation.yield(message) }
    }
}

/// The tool calls that one MCP connection runs, so that its end cancels them.
///
/// `MCP.Server.stop()` ends the message loop, but not the handlers that already run.
/// Without this, a confirmation window stays open for a client that is gone, and its button still acts.
final class ConnectionToolCalls: Sendable {
    private struct State {
        var isClosed = false
        var tasks: [UUID: Task<CallTool.Result, any Error>] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Whether a call is running, whose client still waits for the answer.
    var isRunningCall: Bool { state.withLock { !$0.tasks.isEmpty } }

    /// Runs a call in a task that ``close()`` cancels.
    ///
    /// - Throws: `CancellationError` without running `operation` if the connection is closed already.
    func run(_ operation: @escaping @Sendable () async throws -> CallTool.Result) async throws -> CallTool.Result {
        let id = UUID()
        let task = state.withLock { state -> Task<CallTool.Result, any Error>? in
            guard !state.isClosed else { return nil }
            let task = Task { try await operation() }
            state.tasks[id] = task
            return task
        }
        guard let task else { throw CancellationError() }
        defer { state.withLock { _ = $0.tasks.removeValue(forKey: id) } }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Cancels the calls that run, and refuses later ones. It is safe to call more than once.
    func close() {
        let tasks = state.withLock { state in
            state.isClosed = true
            return Array(state.tasks.values)
        }
        for task in tasks {
            task.cancel()
        }
    }
}

extension MCP.Implementation {
    /// The name that the client gives for itself: its title, or else its name.
    /// Any process can choose it.
    var reportedName: String { title ?? name }
}

extension ClientAdmission {
    /// Returns the client that tool calls show, from what it said when it asked for approval.
    func toolCallClient(for clientInfo: MCP.Implementation) -> ToolCallClient {
        toolCallClient(reportedName: clientInfo.reportedName, claimedName: clientInfo.name)
    }
}

extension MCP.Server {
    /// Starts the server and registers handlers
    /// only after the user approves the connection.
    /// The server must have been made with the gate's ``ConnectionApprovalGate/admissionCheck``.
    ///
    /// - Parameters:
    ///   - transport: The transport for the connection.
    ///   - gate: The approval state of the connection.
    ///   - approve: Asks the user to approve the client. Runs at most once.
    ///   - registerHandlers: Registers the handlers. Runs only after approval.
    func start(
        transport: any Transport,
        gate: ConnectionApprovalGate,
        approve: @escaping @Sendable (MCP.Implementation) async -> Bool,
        registerHandlers: @escaping @Sendable () async -> Void
    ) async throws {
        try await start(
            transport: transport,
            gate: gate,
            admit: { await approve($0) ? () : nil },
            registerHandlers: { _ in await registerHandlers() }
        )
    }

    /// Starts the server and registers handlers
    /// only after the user approves the connection,
    /// and gives the handlers what the approval returned.
    ///
    /// The admission can hold what the client says about itself in `initialize`, such as its name,
    /// but nothing from the client's other requests.
    ///
    /// - Parameters:
    ///   - transport: The transport for the connection.
    ///   - gate: The approval state of the connection.
    ///   - admit: Asks the user to approve the client,
    ///     and returns how iMCP admitted it, or `nil` to deny it. Runs at most once.
    ///   - registerHandlers: Registers the handlers for the admission. Runs only after approval.
    func start<Admission: Sendable>(
        transport: any Transport,
        gate: ConnectionApprovalGate,
        admit: @escaping @Sendable (MCP.Implementation) async -> Admission?,
        registerHandlers: @escaping @Sendable (Admission) async -> Void
    ) async throws {
        await gate.setFirstRequestHandler { [weak gate] clientInfo in
            guard let gate else { throw MCPError.connectionClosed }
            let admission = try await gate.approve { await admit(clientInfo) }
            await registerHandlers(admission)
        }
        try await start(transport: ApprovalTransport(transport, gate: gate))
    }

    /// Sends `notification` only if the user approved the connection.
    ///
    /// A connection that waits for approval has no handlers,
    /// so it must not learn that iMCP's tools changed.
    ///
    /// - Returns: Whether the server sent the notification.
    @discardableResult
    func notify<N: MCP.Notification>(
        _ notification: Message<N>,
        ifApprovedBy gate: ConnectionApprovalGate
    ) async throws -> Bool {
        guard await gate.isApproved else { return false }
        try await notify(notification)
        return true
    }

    /// Registers a handler that refuses requests
    /// until the user approves the connection.
    func setApprovedHandler<M: MCP.Method>(
        for type: M.Type,
        gate: ConnectionApprovalGate,
        handler: @escaping @Sendable (M.Parameters, HandlerContext) async throws -> M.Result
    ) {
        setHandler(for: type) { parameters, context in
            try await gate.requireApproval()
            return try await handler(parameters, context)
        }
    }

    /// Registers the handler for tool calls,
    /// which refuses them until the user approves the connection,
    /// and runs `handler` with the connection and `client` in ``ToolCallContext``.
    /// Closing `calls` cancels the calls that run.
    func withToolCallHandler(
        gate: ConnectionApprovalGate,
        connectionID: UUID,
        client: ToolCallClient,
        calls: ConnectionToolCalls,
        handler: @escaping @Sendable (CallTool.Parameters) async throws -> CallTool.Result
    ) {
        setApprovedHandler(for: CallTool.self, gate: gate) { parameters, _ in
            try await ToolCallContext.withCall(connectionID: connectionID, client: client) {
                try await calls.run { try await handler(parameters) }
            }
        }
    }
}
