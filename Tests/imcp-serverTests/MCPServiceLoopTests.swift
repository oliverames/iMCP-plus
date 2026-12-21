import XCTest

final class MCPServiceLoopTests: XCTestCase {

    /// Stdin EOF used to complete `proxy.start()` without throwing, and the
    /// service loop treated that as a reason to connect to the app again.
    /// With stdin already closed, that reconnects until crash.
    func testSuccessfulProxyReturnTerminates() {
        XCTAssertEqual(MCPServiceLoop.decision(error: nil, hasReadClientInput: false), .terminate)
    }

    func testStdinOrNetworkCloseTerminates() {
        XCTAssertEqual(
            MCPServiceLoop.decision(error: StdioProxyError.connectionClosed, hasReadClientInput: false),
            .terminate
        )
    }

    func testCancellationTerminates() {
        XCTAssertEqual(
            MCPServiceLoop.decision(error: CancellationError(), hasReadClientInput: false),
            .terminate
        )
    }

    func testUnexpectedErrorBeforeClientInputReconnectsAfterBackoff() {
        struct Unexpected: Error {}
        XCTAssertEqual(
            MCPServiceLoop.decision(error: Unexpected(), hasReadClientInput: false),
            .reconnect(seconds: 5)
        )
    }

    /// The app approved the connection that carried the client's initialize request.
    /// A new connection has no approval,
    /// so continuing the session on it would fail the client's later requests.
    func testUnexpectedErrorAfterClientInputTerminates() {
        struct Unexpected: Error {}
        XCTAssertEqual(
            MCPServiceLoop.decision(error: Unexpected(), hasReadClientInput: true),
            .terminate
        )
    }

    // MARK: - Retry loop

    private final class Recorder {
        var hellos = 0
        var connections = 0
        var sessions: [Int] = []
        var sleeps: [Double] = []
        var reports = 0
        var socketChecks = 0
    }

    private func loop(
        _ recorder: Recorder,
        socketExists: @escaping () -> Bool = { true },
        connect: @escaping (Int) throws -> Int
    ) -> MCPConnectionLoop<Int, Int> {
        MCPConnectionLoop(
            isShuttingDown: { false },
            socketExists: {
                recorder.socketChecks += 1
                return socketExists()
            },
            makeHello: {
                recorder.hellos += 1
                return recorder.hellos
            },
            connect: {
                recorder.connections += 1
                return try connect(recorder.connections)
            },
            session: { _, hello in
                recorder.sessions.append(hello)
                return .terminate
            },
            report: { _ in recorder.reports += 1 },
            sleep: { recorder.sleeps.append($0) }
        )
    }

    /// The loop gathers a new hello for each attempt, so a retry doesn't send an old report.
    func testRetryGathersANewHello() async throws {
        let recorder = Recorder()
        try await loop(recorder) { attempt in
            guard attempt > 2 else { throw LocalSocket.Error.posix(call: "connect", code: ECONNREFUSED) }
            return attempt
        }.run()

        XCTAssertEqual(recorder.hellos, 3)
        XCTAssertEqual(recorder.sessions, [3])
        XCTAssertEqual(recorder.sleeps, [2, 2])
        // The app being unavailable is reported once.
        XCTAssertEqual(recorder.reports, 1)
    }

    /// Without a socket, the loop doesn't gather a hello.
    func testNoSocketSkipsTheHello() async throws {
        let recorder = Recorder()
        try await loop(recorder, socketExists: { recorder.socketChecks > 2 }) { $0 }.run()

        XCTAssertEqual(recorder.hellos, 1)
        XCTAssertEqual(recorder.connections, 1)
        XCTAssertEqual(recorder.sessions, [1])
        XCTAssertEqual(recorder.sleeps, [2, 2])
    }

    func testOnlySocketsCount() throws {
        let directory = "/tmp/imcp-loop-\(getpid())-\(UInt32.random(in: 0 ... .max))"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: directory) }

        let file = directory + "/file.sock"
        FileManager.default.createFile(atPath: file, contents: Data())
        XCTAssertFalse(LocalSocket.hasSocket(at: file))
        XCTAssertFalse(LocalSocket.hasSocket(at: directory + "/missing.sock"))

        let socket = directory + "/real.sock"
        let listener = try LocalSocket.listen(at: socket) { _ in false }
        defer { close(listener) }
        XCTAssertTrue(LocalSocket.hasSocket(at: socket))

        let link = directory + "/link.sock"
        XCTAssertEqual(symlink(socket, link), 0)
        XCTAssertTrue(LocalSocket.hasSocket(at: link))
    }

    // MARK: - Resuming after iMCP restarts (#114)

    private func line(_ text: String) -> Data { Data((text + "\n").utf8) }
    private func text(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }

    func testASessionGoesOnOverANewConnection() async throws {
        let session = ClientSession()
        let first = await session.beginConnection()
        XCTAssertNil(first)
        let initialize = line(#"{"jsonrpc":"2.0","id":0,"method":"initialize","params":{}}"#)
        _ = try await session.framesFromClient(initialize)
        let answer = line(#"{"jsonrpc":"2.0","id":0,"result":{}}"#)
        // An answer in two reads reaches the client whole.
        let half = await session.linesFromApp(answer.prefix(10))
        XCTAssertTrue(half.forClient.isEmpty)
        let rest = await session.linesFromApp(Data(answer.dropFirst(10)))
        XCTAssertEqual(text(rest.forClient), text(answer))
        _ = try await session.framesFromClient(line(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#))
        _ = try await session.framesFromClient(
            line(#"{"jsonrpc":"2.0","id":"a","method":"tools/call"}"#)
                + line(#"{"jsonrpc":"2.0","id":7,"method":"tools/call"}"#)
        )
        _ = await session.linesFromApp(line(#"{"jsonrpc":"2.0","id":"a","result":{}}"#))

        // iMCP quits with call 7 open: it is answered, and only it.
        let canResume = await session.canResume
        XCTAssertTrue(canResume)
        XCTAssertEqual(
            MCPServiceLoop.decision(
                error: StdioProxyError.connectionClosed,
                hasReadClientInput: true,
                canResume: canResume
            ),
            .reconnect(seconds: 1)
        )
        let lost = text(await session.answersForLostRequests())
        XCTAssertTrue(lost.contains(#""id":7"#))
        XCTAssertEqual(lost.filter { $0 == "\n" }.count, 1)

        // The new connection gets the client's own initialize, and the client doesn't see its answer again.
        let replay = await session.beginConnection()
        XCTAssertEqual(replay.map(text), text(initialize))
        var ready = await session.isReady
        XCTAssertFalse(ready)
        let resumed = await session.linesFromApp(answer)
        XCTAssertFalse(text(resumed.forClient).contains("result"))
        XCTAssertTrue(text(resumed.forClient).contains("tools/list_changed"))
        XCTAssertTrue(text(try XCTUnwrap(resumed.forApp)).contains("notifications/initialized"))
        await session.setReady()
        ready = await session.isReady
        XCTAssertTrue(ready)
    }

    private func stateless(_ id: Int, _ method: String) -> Data {
        line(
            #"{"jsonrpc":"2.0","id":\#(id),"method":"\#(method)","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientInfo":{"name":"test","version":"1"},"io.modelcontextprotocol/clientCapabilities":{}}}}"#
        )
    }

    /// A client of MCP 2026-07-28 sends no `initialize` to repeat, and iMCP closes a connection
    /// that asks for nothing, so `imcp-server` sends a request of its own.
    func testASessionWithoutInitializeGoesOnOverANewConnection() async throws {
        let session = ClientSession()
        _ = await session.beginConnection()
        _ = try await session.framesFromClient(stateless(0, "server/discover") + stateless(1, "tools/list"))
        _ = await session.linesFromApp(line(#"{"jsonrpc":"2.0","id":0,"result":{}}"#))
        // iMCP answers discovery before it approves the client.
        var canResume = await session.canResume
        XCTAssertFalse(canResume)
        _ = await session.linesFromApp(line(#"{"jsonrpc":"2.0","id":1,"result":{}}"#))
        canResume = await session.canResume
        XCTAssertTrue(canResume)

        // iMCP quits twice, the second time before the client asks for anything.
        for _ in 0 ..< 2 {
            let sent = await session.beginConnection()
            let request = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(sent)) as? [String: Any])
            let meta = (request["params"] as? [String: Any])?["_meta"] as? [String: Any]
            XCTAssertEqual(meta?["io.modelcontextprotocol/protocolVersion"] as? String, "2026-07-28")
            XCTAssertNotNil(meta?["io.modelcontextprotocol/clientInfo"])
            var isReady = await session.isReady
            XCTAssertFalse(isReady)

            // The client doesn't see the answer, or a notice that it can get only on a stream.
            let id = try XCTUnwrap(request["id"] as? String)
            let resumed = await session.linesFromApp(line(#"{"jsonrpc":"2.0","id":"\#(id)","result":{}}"#))
            XCTAssertTrue(resumed.forClient.isEmpty)
            XCTAssertNil(resumed.forApp)
            isReady = await session.isReady
            XCTAssertTrue(isReady)
            canResume = await session.canResume
            XCTAssertTrue(canResume)
        }
    }

    /// The error that a refused request gets isn't an answer to go on from.
    func testADeniedSessionWithoutInitializeIsNotResumed() async throws {
        let session = ClientSession()
        _ = await session.beginConnection()
        _ = try await session.framesFromClient(stateless(1, "tools/list"))
        _ = await session.linesFromApp(line(#"{"jsonrpc":"2.0","id":1,"error":{"code":-32601,"message":"no"}}"#))
        let canResume = await session.canResume
        XCTAssertFalse(canResume)
    }

    /// A client that the person turned away must not ask again by itself.
    func testAConnectionClosedWithoutAnAnswerIsNotResumed() async throws {
        let session = ClientSession()
        _ = await session.beginConnection()
        _ = try await session.framesFromClient(line(#"{"jsonrpc":"2.0","id":0,"method":"initialize"}"#))
        var canResume = await session.canResume
        XCTAssertFalse(canResume)
        _ = await session.linesFromApp(line(#"{"jsonrpc":"2.0","id":0,"result":{}}"#))
        _ = await session.beginConnection()
        canResume = await session.canResume
        XCTAssertFalse(canResume)
    }

    func testAClientThatLeftIsNeverResumed() {
        XCTAssertEqual(
            MCPServiceLoop.decision(error: StdioProxyError.clientClosed, hasReadClientInput: true, canResume: true),
            .terminate
        )
    }
}
