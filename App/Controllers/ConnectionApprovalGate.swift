import MCP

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
    private var onInitialize: (@Sendable (MCP.Implementation) async throws -> Void)?

    /// The check for `Server.init(admissionCheck:)`, which runs before the server answers `initialize`.
    ///
    /// ``MCP/Server/start(transport:gate:admit:registerHandlers:)`` sets what it asks.
    /// The other requests that reach the check have no approved handler, so ``requireApproval()`` refuses them.
    nonisolated var admissionCheck: MCP.Server.AdmissionCheck {
        { context in
            guard context.method == Initialize.name, let client = context.clientInfo else { return }
            try await self.initialize(client)
        }
    }

    private func initialize(_ client: MCP.Implementation) async throws {
        try await onInitialize?(client)
    }

    fileprivate func setInitializeHandler(_ handler: @escaping @Sendable (MCP.Implementation) async throws -> Void) {
        onInitialize = handler
    }

    /// Asks for a decision on the first `initialize` of the connection.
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

    /// Asks for a yes-or-no decision on the first `initialize` of the connection.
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

extension MCP.Implementation {
    /// The name that the client gives for itself in `initialize`: its title, or else its name.
    /// Any process can choose it.
    var reportedName: String { title ?? name }
}

extension ClientAdmission {
    /// Returns the client that tool calls show, from what it sent in `initialize`.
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
    /// The handlers get the admission from the approval itself,
    /// so they can't see anything that the client said before it.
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
        await gate.setInitializeHandler { [weak gate] clientInfo in
            guard let gate else { throw MCPError.connectionClosed }
            let admission = try await gate.approve { await admit(clientInfo) }
            await registerHandlers(admission)
        }
        try await start(transport: transport)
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
    func setApprovedHandler<M: Method>(
        for type: M.Type,
        gate: ConnectionApprovalGate,
        handler: @escaping @Sendable (M.Parameters, HandlerContext) async throws -> M.Result
    ) {
        setHandler(for: type) { parameters, context in
            try await gate.requireApproval()
            return try await handler(parameters, context)
        }
    }
}
