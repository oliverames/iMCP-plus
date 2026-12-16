import Darwin
import Foundation

/// Errors thrown by ``StdioProxy`` I/O handlers.
enum StdioProxyError: Swift.Error {
    case connectionClosed
    /// The MCP client closed stdin.
    case clientClosed
}

/// Chooses whether `imcp-server` should exit or retry after a stdio-proxy session.
enum MCPServiceLoop {
    enum Decision: Equatable {
        case terminate
        case reconnect(seconds: Double)
    }

    /// Returns the next action after a proxy session ends.
    ///
    /// A `nil` error means the proxy returned normally, which happens when the
    /// MCP client closed stdin. Reconnecting in that state opens and drops
    /// connections to the app in a tight loop until the process is killed.
    ///
    /// After the proxy reads anything from the client,
    /// the session belongs to the connection that carried it.
    /// The app approves a connection when the client initializes,
    /// and a new connection has no approval,
    /// so the client's later requests would fail on it.
    /// `imcp-server` exits instead, so that the client starts it again
    /// and initializes a new connection, which asks for approval.
    ///
    /// Fork-only: a session that the app had answered can be resumed, because `imcp-server` initializes the new
    /// connection again for the client, and the app approves it as it would the client's own.
    ///
    /// - Parameters:
    ///   - error: The error that ended the session, if any.
    ///   - hasReadClientInput: Whether the proxy read anything from stdin.
    ///   - canResume: Whether the app answered this session, so it can go on over a new connection.
    static func decision(error: (any Error)?, hasReadClientInput: Bool, canResume: Bool = false) -> Decision {
        if canResume, let closed = error as? StdioProxyError, case .connectionClosed = closed {
            return .reconnect(seconds: 1)
        }

        guard let error, !hasReadClientInput else {
            return .terminate
        }

        if error is CancellationError || error is MCPStdinFrames.Failure {
            return .terminate
        }

        if let proxyError = error as? StdioProxyError {
            switch proxyError {
            case .connectionClosed, .clientClosed:
                return .terminate
            }
        }

        return .reconnect(seconds: 5)
    }
}

/// The retry loop of `imcp-server`, with its system calls passed in, so that tests can drive it.
///
/// Each attempt gathers a new hello, with fresh evidence about the client,
/// before it opens the connection,
/// so that the collection doesn't count against the app's deadline for the hello.
struct MCPConnectionLoop<Hello, Connection> {
    /// What the loop reports, for the log.
    enum Event {
        /// No socket to connect to, or the connection failed. Reported once until a connection opens.
        case unavailable(LocalSocket.Error)
        /// The process that listens at the socket isn't a signed copy of iMCP.
        case untrusted(CodeRequirement.UntrustedPeer)
        /// Another error ended the attempt.
        case failed(any Error)
    }

    var isShuttingDown: () -> Bool
    /// Whether a socket exists at a path where the app listens.
    var socketExists: () -> Bool
    var makeHello: () async -> Hello
    var connect: () throws -> Connection
    /// Runs a session on a connection, and returns what to do when it ends.
    var session: (Connection, Hello) async throws -> MCPServiceLoop.Decision
    var report: (Event) async -> Void
    var sleep: (Double) async throws -> Void
    /// Whether to stop waiting for an app that isn't there.
    var shouldGiveUp: () -> Bool = { false }

    func run() async throws {
        var hasReportedUnavailable = false
        while !isShuttingDown() {
            do {
                // While no socket exists, the connection can't succeed, so skip the collection.
                guard socketExists() else {
                    throw LocalSocket.Error.posix(call: "connect", code: ENOENT)
                }
                let hello = await makeHello()
                let connection = try connect()
                hasReportedUnavailable = false
                switch try await session(connection, hello) {
                case .terminate:
                    return
                case .reconnect(let seconds):
                    try await sleep(seconds)
                }
            } catch let error as CodeRequirement.UntrustedPeer {
                await report(.untrusted(error))
                try await sleep(5)
            } catch let error as LocalSocket.Error {
                // Report once while the app isn't running, then keep trying quietly.
                if !hasReportedUnavailable {
                    hasReportedUnavailable = true
                    await report(.unavailable(error))
                }
                if shouldGiveUp() { return }
                try await sleep(2)
            } catch {
                await report(.failed(error))
                try await sleep(5)
            }
        }
    }
}

/// Fork-only: the MCP session of the client on stdin, which goes on when iMCP quits and comes back (#114).
///
/// A connection to iMCP is initialized once, by the client. For a new connection this repeats the client's own
/// `initialize`, keeps the answer from the client, which had one already, and answers the calls that the old
/// connection took with it. Messages that the client sends meanwhile wait in its pipe.
actor ClientSession {
    private var frames = MCPStdinFrames()
    private var initialize: (line: Data, id: String)?
    private var initialized: Data?
    /// The IDs of requests that iMCP hasn't answered, by their JSON text.
    private var open: Set<String> = []
    private var partialLine = Data()
    private var isReplaying = false
    /// Whether iMCP answered on the current connection.
    private(set) var hasAnswered = false
    private(set) var isReady = true

    /// Starts a connection. Returns the `initialize` request to send on it again, for a session that had one.
    func beginConnection() -> Data? {
        partialLine = Data()
        hasAnswered = false
        isReplaying = initialize != nil
        isReady = !isReplaying
        return initialize?.line
    }

    func setReady() { isReady = true }

    func framesFromClient(_ data: Data) throws -> [Data] {
        let lines = try frames.append(data)
        for line in lines {
            guard let message = Self.message(line), let method = message["method"] as? String else { continue }
            if let id = Self.text(message["id"]) {
                open.insert(id)
                if method == "initialize" { initialize = (line, id) }
            } else if method == "notifications/initialized" {
                initialized = line
            } else if method == "notifications/cancelled",
                let id = Self.text((message["params"] as? [String: Any])?["requestId"])
            {
                open.remove(id)
            }
        }
        return lines
    }

    /// Takes what iMCP sent, and returns the complete lines for the client and what to send iMCP in return.
    func linesFromApp(_ data: Data) -> (forClient: Data, forApp: Data?) {
        partialLine.append(data)
        guard let end = partialLine.lastIndex(of: 0x0A) else { return (Data(), nil) }
        let complete = Data(partialLine[...end])
        partialLine = Data(partialLine[(end + 1)...])
        guard isReplaying || !open.isEmpty || !hasAnswered else { return (complete, nil) }

        var forClient = Data()
        var forApp: Data?
        for line in complete.split(separator: 0x0A) {
            if let message = Self.message(Data(line)), message["method"] == nil, let id = Self.text(message["id"]) {
                hasAnswered = true
                if isReplaying, id == initialize?.id {
                    isReplaying = false
                    forApp =
                        initialized ?? Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8 + [0x0A])
                    // It may be a newer iMCP, with other tools.
                    forClient += Data(#"{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}"#.utf8 + [0x0A])
                    continue
                }
                open.remove(id)
            }
            forClient += line
            forClient.append(0x0A)
        }
        return (forClient, forApp)
    }

    /// Whether another connection can carry the session on. A connection that iMCP closed without an answer was
    /// turned away, and asking again would only bring the same question back.
    var canResume: Bool { hasAnswered && initialize.map { !open.contains($0.id) } ?? false }

    /// Error answers for the requests that iMCP took and won't answer now.
    func answersForLostRequests() -> Data {
        var answers = Data()
        for id in open.sorted() {
            answers += Data(
                #"{"jsonrpc":"2.0","id":\#(id),"error":{"code":-32000,"message":"iMCP+ closed before it answered, so this call may or may not have run. Check what changed before trying it again. iMCP+ reconnects by itself when it opens."}}"#
                    .utf8
            )
            answers.append(0x0A)
        }
        open = []
        return answers
    }

    private static func message(_ line: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: line)) as? [String: Any]
    }

    /// A request ID, a string or a number, as JSON text.
    private static func text(_ id: Any?) -> String? {
        guard let id, !(id is NSNull),
            let data = try? JSONSerialization.data(withJSONObject: id, options: .fragmentsAllowed)
        else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
