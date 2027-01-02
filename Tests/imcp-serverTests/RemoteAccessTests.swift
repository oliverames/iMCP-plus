import CryptoKit
import Foundation
import JSONSchema
import MCP
import Network
import XCTest

final class HTTPRequestParserTests: XCTestCase {
    private func parse(_ string: String) -> HTTPRequestParser.Result {
        HTTPRequestParser.parse(Data(string.utf8))
    }

    func testParsesRequestWithBody() throws {
        let body = #"{"jsonrpc":"2.0","id":1,"method":"ping"}"#
        let raw =
            "POST /mcp?x=1 HTTP/1.1\r\nHost: mac.example.ts.net:4627\r\ncontent-type: application/json\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)"
        guard case .request(let request, let length) = parse(raw) else {
            return XCTFail("Expected a request")
        }
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.path, "/mcp")
        XCTAssertEqual(request.header("Content-Type"), "application/json")
        XCTAssertEqual(request.header("host"), "mac.example.ts.net:4627")
        XCTAssertEqual(String(decoding: request.body, as: UTF8.self), body)
        XCTAssertTrue(request.keepAlive)
        XCTAssertEqual(length, raw.utf8.count)
    }

    func testWaitsForHeaderAndBody() {
        XCTAssertEqual(parse("POST /mcp HTTP/1.1\r\nHost: a"), .incomplete(expectsContinue: false))
        XCTAssertEqual(
            parse("POST /mcp HTTP/1.1\r\nContent-Length: 10\r\n\r\n{}"),
            .incomplete(expectsContinue: false)
        )
        XCTAssertEqual(
            parse("POST /mcp HTTP/1.1\r\nContent-Length: 10\r\nExpect: 100-continue\r\n\r\n"),
            .incomplete(expectsContinue: true)
        )
    }

    func testLeavesNextRequestInBuffer() {
        let first = "GET /mcp HTTP/1.1\r\nHost: a\r\n\r\n"
        let second = "DELETE /mcp HTTP/1.1\r\nHost: a\r\n\r\n"
        guard case .request(let request, let length) = parse(first + second) else {
            return XCTFail("Expected a request")
        }
        XCTAssertEqual(request.method, "GET")
        XCTAssertEqual(length, first.utf8.count)
    }

    func testJoinsRepeatedHeaders() {
        guard case .request(let request, _) = parse("GET / HTTP/1.1\r\nAccept: a\r\naccept: b\r\n\r\n") else {
            return XCTFail("Expected a request")
        }
        XCTAssertEqual(request.headers.count, 1)
        XCTAssertEqual(request.header("Accept"), "a, b")
    }

    func testConnectionHeaderControlsKeepAlive() {
        guard case .request(let closing, _) = parse("GET / HTTP/1.1\r\nConnection: close\r\n\r\n"),
            case .request(let old, _) = parse("GET / HTTP/1.0\r\n\r\n"),
            case .request(let oldKeepAlive, _) = parse("GET / HTTP/1.0\r\nConnection: keep-alive\r\n\r\n")
        else {
            return XCTFail("Expected requests")
        }
        XCTAssertFalse(closing.keepAlive)
        XCTAssertFalse(old.keepAlive)
        XCTAssertTrue(oldKeepAlive.keepAlive)
    }

    func testRejectsMalformedRequests() {
        XCTAssertEqual(statusOf(parse("POST\r\n\r\n")), 400)
        XCTAssertEqual(statusOf(parse("GET mcp HTTP/1.1\r\n\r\n")), 400)
        XCTAssertEqual(statusOf(parse("GET / HTTP/2\r\n\r\n")), 505)
        XCTAssertEqual(statusOf(parse("GET / HTTP/1.1\r\nNo colon\r\n\r\n")), 400)
        XCTAssertEqual(statusOf(parse("GET / HTTP/1.1\r\nBad Name: x\r\n\r\n")), 400)
        XCTAssertEqual(statusOf(parse("POST / HTTP/1.1\r\nContent-Length: -1\r\n\r\n")), 400)
        XCTAssertEqual(statusOf(parse("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n")), 411)
        XCTAssertEqual(
            statusOf(parse("POST / HTTP/1.1\r\nContent-Length: \(HTTPRequestParser.maximumBodyLength + 1)\r\n\r\n")),
            413
        )
        XCTAssertEqual(statusOf(parse("GET / HTTP/1.1\r\n" + String(repeating: "a", count: 17 * 1024))), 431)
    }

    private func statusOf(_ result: HTTPRequestParser.Result) -> Int? {
        if case .failure(let status, _) = result { status } else { nil }
    }
}

final class HTTPResponseEncoderTests: XCTestCase {
    func testHeadWithContentLength() {
        let head = HTTPResponseEncoder.head(
            status: 202,
            headers: ["MCP-Session-Id": "abc", "Connection": "keep-alive", "Content-Length": "99"],
            contentLength: 0,
            keepAlive: true
        )
        XCTAssertEqual(
            String(decoding: head, as: UTF8.self),
            "HTTP/1.1 202 Accepted\r\nMCP-Session-Id: abc\r\nContent-Length: 0\r\nConnection: keep-alive\r\n\r\n"
        )
    }

    func testChunkedHeadDropsUnsafeHeaders() {
        let head = HTTPResponseEncoder.head(
            status: 200,
            headers: ["Content-Type": "text/event-stream", "X-Bad": "a\r\nInjected: b"],
            contentLength: nil,
            keepAlive: false
        )
        XCTAssertEqual(
            String(decoding: head, as: UTF8.self),
            "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
        )
    }

    func testChunks() {
        XCTAssertEqual(String(decoding: HTTPResponseEncoder.chunk(Data(count: 26)).prefix(4), as: UTF8.self), "1a\r\n")
        XCTAssertEqual(HTTPResponseEncoder.chunk(Data(count: 26)).count, 4 + 26 + 2)
        // An empty chunk would end the body.
        XCTAssertTrue(HTTPResponseEncoder.chunk(Data()).isEmpty)
    }
}

final class AccessTokenTests: XCTestCase {
    private func tool(_ name: String, readOnly: Bool?) -> Tool {
        Tool(
            name: name,
            description: "",
            inputSchema: .object(properties: [:]),
            annotations: .init(readOnlyHint: readOnly)
        ) { _ in "" }
    }

    func testSiriPairingGetsReadToolsButNotCaptureOrPhotos() {
        XCTAssertTrue(SiriToolPolicy.allows(tool("safari_tabs_list", readOnly: true)))
        XCTAssertFalse(SiriToolPolicy.allows(tool("messages_send", readOnly: false)))
        XCTAssertFalse(SiriToolPolicy.allows(tool("notes_fetch", readOnly: nil)))
        for name in ["capture_take_picture", "capture_record_audio", "capture_take_screenshot", "photos_fetch"] {
            XCTAssertFalse(SiriToolPolicy.allows(tool(name, readOnly: true)), name)
        }
    }

    func testAReadingCopyOfAWriteToolReadsForSiriButCaptureStillDoesNot() {
        // A call the arguments make a read (a dry run) is asked about as its reading copy.
        let send = tool("messages_send", readOnly: false)
        let reading = ToolCallApproval.reading(send)
        XCTAssertEqual(reading.name, send.name)
        XCTAssertTrue(reading.annotations.readOnlyHint == true)
        XCTAssertFalse(SiriToolPolicy.allows(send))
        XCTAssertTrue(SiriToolPolicy.allows(reading))
        XCTAssertFalse(
            SiriToolPolicy.allows(ToolCallApproval.reading(tool("capture_take_picture", readOnly: false)))
        )
    }

    func testCaptureAndShortcutRunsAreChangesThatAReadOnlyTokenCannotMake() async throws {
        for name in ["capture_record_audio", "capture_take_picture", "capture_take_screenshot"] {
            let capture = Tool(
                name: name,
                description: "",
                inputSchema: .object(properties: [:]),
                annotations: CaptureConfirmation.annotations(title: name)
            ) { _ in "" }
            XCTAssertTrue(capture.isWrite, name)
            XCTAssertFalse(ToolPermissions.readOnly.allows(capture), name)
            XCTAssertFalse(SiriToolPolicy.allows(capture, writes: true), name)
        }
        let audio = CaptureConfirmation.audio(currentInput: nil, duration: 300, clientName: "Claude")
        XCTAssertTrue(audio.details.contains { $0.label == "Length" && $0.value == "300 seconds" })

        let run = try XCTUnwrap(ShortcutsService.shared.tools.first { $0.name == "shortcuts_run" })
        XCTAssertTrue(run.isWrite)
        XCTAssertFalse(ToolPermissions.readOnly.allows(run))
        // Declined, the shortcut never runs.
        let declined = ShortcutsService(confirmer: Declining())
        let tool = try XCTUnwrap(declined.tools.first { $0.name == "shortcuts_run" })
        do {
            _ = try await tool.callAsFunction(["name": "iMCP test shortcut that does not exist"])
            XCTFail("A declined run must fail.")
        } catch is OutboundConfirmationError {}
    }

    private struct Declining: OutboundConfirming {
        func confirm(_ request: OutboundConfirmationRequest) async -> OutboundConfirmationAnswer { .declined }
    }

    func testPermissions() {
        let read = tool("read", readOnly: true)
        let write = tool("write", readOnly: false)
        let unknown = tool("unknown", readOnly: nil)

        XCTAssertTrue(ToolPermissions.readOnly.allows(read))
        XCTAssertFalse(ToolPermissions.readOnly.allows(write))
        XCTAssertFalse(ToolPermissions.readOnly.allows(unknown))
        XCTAssertTrue(ToolPermissions.allTools.allows(write))
        XCTAssertTrue(ToolPermissions.allTools.allows(unknown))
        XCTAssertEqual(ToolPermissions.custom(["write"]).allowedNames(in: [read, write, unknown]), ["write"])
        XCTAssertEqual(ToolPermissions.readOnly.allowedNames(in: [read, write, unknown]), ["read"])
    }

    func testSecretsAreDistinctAndHashed() {
        let (token, secret) = AccessToken.make(name: "Laptop", permissions: .readOnly)
        XCTAssertTrue(secret.hasPrefix("imcp_"))
        XCTAssertEqual(secret.count, 5 + 43)
        XCTAssertFalse(secret.contains("+") || secret.contains("/") || secret.contains("="))
        XCTAssertEqual(token.secretHash, AccessToken.hash(secret))
        XCTAssertNotEqual(AccessToken.makeSecret(), AccessToken.makeSecret())
    }

    func testStoreFindsTokensBySecretAndPersists() throws {
        let suite = "RemoteAccessTests.\(UUID())"
        let defaults = try XCTUnwrap(TestDefaults.suite(named: suite))
        let storage = InMemoryAccessTokenStorage()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = AccessTokenStore(storage: storage, defaults: defaults)
        let (token, secret) = AccessToken.make(name: "Laptop", permissions: .readOnly)
        try store.add(token)
        XCTAssertEqual(store.token(secret: secret)?.id, token.id)
        XCTAssertNil(store.token(secret: "imcp_wrong"))
        XCTAssertNil(store.token(secret: "wrong"))

        // A new store reads the same tokens.
        XCTAssertEqual(AccessTokenStore(storage: storage, defaults: defaults).all, [token])
        XCTAssertNil(defaults.object(forKey: "remoteAccessTokens"))

        try store.modify(id: token.id) { $0.permissions = .custom(["write"]) }
        XCTAssertEqual(
            AccessTokenStore(storage: storage, defaults: defaults).token(id: token.id)?.permissions,
            .custom(["write"])
        )

        try store.remove(id: token.id)
        XCTAssertNil(store.token(secret: secret))
        XCTAssertTrue(AccessTokenStore(storage: storage, defaults: defaults).all.isEmpty)
    }

    func testStoreMigratesFormerToolNamesInCustomPermissionsAtLoad() throws {
        let suite = "RemoteAccessTests.\(UUID())"
        let defaults = try XCTUnwrap(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let storage = InMemoryAccessTokenStorage()
        let (token, _) = AccessToken.make(
            name: "Laptop",
            permissions: .custom(["remctl_today", "notesctl_search", "mail_draft_create"])
        )
        try storage.save([token])

        let store = AccessTokenStore(storage: storage, defaults: defaults)
        let migrated: ToolPermissions = .custom(["reminders_today_numbered", "notes_search", "mail_draft_create"])
        XCTAssertEqual(store.token(id: token.id)?.permissions, migrated)
        // The move is saved, so a new store finds the token already renamed and saves nothing new.
        XCTAssertEqual(storage.tokens.first?.permissions, migrated)
        XCTAssertEqual(
            AccessTokenStore(storage: storage, defaults: defaults).token(id: token.id)?.permissions,
            migrated
        )
    }

    func testRerollReplacesSecretAndKeepsSettings() throws {
        let suite = "RemoteAccessTests.\(UUID())"
        let defaults = try XCTUnwrap(TestDefaults.suite(named: suite))
        let storage = InMemoryAccessTokenStorage()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = AccessTokenStore(storage: storage, defaults: defaults)
        var (token, oldSecret) = AccessToken.make(name: "Laptop", permissions: .allTools)
        token.lastUsedAt = Date()
        token.lastUsedDevice = "MacBook Pro"
        token.boundDevice = .init(stableID: "node-a", name: "MacBook Pro")
        try store.add(token)

        let newSecret = try XCTUnwrap(store.modify(id: token.id) { $0.reroll() })
        XCTAssertNotEqual(newSecret, oldSecret)
        XCTAssertNil(store.token(secret: oldSecret))
        let rerolled = try XCTUnwrap(store.token(secret: newSecret))
        XCTAssertEqual(rerolled.id, token.id)
        XCTAssertEqual(rerolled.name, "Laptop")
        XCTAssertEqual(rerolled.permissions, .allTools)
        XCTAssertNotNil(rerolled.rolledAt)
        XCTAssertNil(rerolled.lastUsedAt)
        XCTAssertNil(rerolled.lastUsedDevice)
        XCTAssertNil(rerolled.boundDevice)
        try store.bind(rerolled, to: .init(stableID: "node-b", name: "Other Mac"))
        XCTAssertEqual(store.token(id: token.id)?.boundDevice?.stableID, "node-b")
        XCTAssertEqual(AccessTokenStore(storage: storage, defaults: defaults).all, store.all)
    }

    func testDiscardsLegacyTokensWithoutMigration() throws {
        let suite = "RemoteAccessTests.\(UUID())"
        let defaults = try XCTUnwrap(TestDefaults.suite(named: suite))
        let storage = InMemoryAccessTokenStorage()
        defer { defaults.removePersistentDomain(forName: suite) }
        let data = Data(
            #"[{"id":"BFA1562C-E2D4-4914-9BD3-0487301CC00B","name":"Old token","permissions":{"readOnly":{}},"secretHash":"AQID","createdAt":0,"lastUsedAt":1,"lastUsedDevice":"Old Mac"}]"#
                .utf8
        )
        defaults.set(data, forKey: "remoteAccessTokens")
        let (savedToken, _) = AccessToken.make(name: "Keychain token", permissions: .allTools)
        try storage.save([savedToken])
        let store = AccessTokenStore(storage: storage, defaults: defaults)
        XCTAssertEqual(store.all, [savedToken])
        XCTAssertNil(defaults.object(forKey: "remoteAccessTokens"))
    }

    func testConcurrentBindingPersistsOnlyOneNode() async throws {
        let suite = "RemoteAccessTests.\(UUID())"
        let defaults = try XCTUnwrap(TestDefaults.suite(named: suite))
        let storage = InMemoryAccessTokenStorage()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AccessTokenStore(storage: storage, defaults: defaults)
        let (token, _) = AccessToken.make(name: "Race", permissions: .readOnly)
        try store.add(token)

        let winners = await withTaskGroup(of: String?.self) { group in
            for index in 0 ..< 32 {
                group.addTask {
                    let node = "node-\(index)"
                    do {
                        try store.bind(token, to: .init(stableID: node, name: "Mac"))
                        return node
                    } catch {
                        return nil
                    }
                }
            }
            var winners: [String] = []
            for await winner in group {
                if let winner { winners.append(winner) }
            }
            return winners
        }
        XCTAssertEqual(winners.count, 1)
        XCTAssertEqual(store.token(id: token.id)?.boundDevice?.stableID, winners.first)
        XCTAssertEqual(AccessTokenStore(storage: storage, defaults: defaults).all, store.all)
    }

    func testStaleTokenCannotBindAfterRerollOrDeletion() throws {
        let suite = "RemoteAccessTests.\(UUID())"
        let defaults = try XCTUnwrap(TestDefaults.suite(named: suite))
        let storage = InMemoryAccessTokenStorage()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AccessTokenStore(storage: storage, defaults: defaults)
        let (token, _) = AccessToken.make(name: "Laptop", permissions: .readOnly)
        let device = AccessToken.BoundDevice(stableID: "node-a", name: "Mac")
        try store.add(token)
        try store.modify(id: token.id) { $0.reroll() }
        XCTAssertThrowsError(try store.bind(token, to: device))
        XCTAssertNil(store.token(id: token.id)?.boundDevice)
        try store.remove(id: token.id)
        XCTAssertThrowsError(try store.bind(token, to: device))
    }
}

final class AccessTokenStorageFailureTests: XCTestCase {
    private func makeStore(_ storage: FailingAccessTokenStorage) throws -> AccessTokenStore {
        let suite = "RemoteAccessTests.\(UUID())"
        let defaults = try XCTUnwrap(TestDefaults.suite(named: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return AccessTokenStore(storage: storage, defaults: defaults)
    }

    func testUnreadableStorageIsUnavailableUntilARead() throws {
        let (saved, secret) = AccessToken.make(name: "Saved", permissions: .readOnly)
        let storage = FailingAccessTokenStorage(tokens: [saved])
        storage.failsLoad = true
        let store = try makeStore(storage)

        XCTAssertNotNil(store.storageError)
        XCTAssertTrue(store.all.isEmpty)
        XCTAssertNil(store.token(secret: secret))
        let (other, _) = AccessToken.make(name: "Other", permissions: .readOnly)
        XCTAssertThrowsError(try store.add(other)) { error in
            guard case AccessTokenStore.StorageError.unavailable = error else {
                return XCTFail("Expected unavailable storage, got \(error)")
            }
        }
        // A change must not replace the tokens that iMCP couldn't read.
        XCTAssertEqual(storage.tokens, [saved])
        XCTAssertEqual(storage.saveCount, 0)

        storage.failsLoad = false
        XCTAssertNil(store.storageError)
        XCTAssertEqual(store.token(secret: secret)?.id, saved.id)
        try store.add(other)
        XCTAssertEqual(storage.tokens, [saved, other])
    }

    func testFailedBindingLeavesTokenUnbound() throws {
        let storage = FailingAccessTokenStorage()
        let store = try makeStore(storage)
        let (token, secret) = AccessToken.make(name: "Laptop", permissions: .readOnly)
        try store.add(token)

        storage.failsSave = true
        XCTAssertThrowsError(try store.bind(token, to: .init(stableID: "node-a", name: "Mac"))) { error in
            guard case AccessTokenStore.StorageError.saveFailed = error else {
                return XCTFail("Expected a save failure, got \(error)")
            }
        }
        XCTAssertNil(store.token(id: token.id)?.boundDevice)
        XCTAssertNil(storage.tokens.first?.boundDevice)
        // A failed binding doesn't suspend the token.
        XCTAssertEqual(store.token(secret: secret)?.id, token.id)
    }

    func testFailedRevocationsAndEditsSuspendTheToken() throws {
        let storage = FailingAccessTokenStorage()
        let store = try makeStore(storage)
        let (deleted, deletedSecret) = AccessToken.make(name: "Deleted", permissions: .allTools)
        let (rerolled, rerolledSecret) = AccessToken.make(name: "Rerolled", permissions: .allTools)
        let (edited, editedSecret) = AccessToken.make(name: "Edited", permissions: .allTools)
        for token in [deleted, rerolled, edited] { try store.add(token) }

        storage.failsSave = true
        XCTAssertThrowsError(try store.remove(id: deleted.id))
        XCTAssertThrowsError(try store.modify(id: rerolled.id) { $0.reroll() })
        XCTAssertThrowsError(try store.modify(id: edited.id) { $0.permissions = .readOnly })

        // The saved list is unchanged, but none of the tokens work.
        XCTAssertEqual(storage.tokens, [deleted, rerolled, edited])
        XCTAssertEqual(store.all, [deleted, rerolled, edited])
        for (token, secret) in [(deleted, deletedSecret), (rerolled, rerolledSecret), (edited, editedSecret)] {
            XCTAssertNil(store.token(secret: secret), token.name)
            XCTAssertNil(store.token(id: token.id), token.name)
            XCTAssertThrowsError(try store.bind(token, to: .init(stableID: "node-a", name: "Mac")), token.name)
        }

        storage.failsSave = false
        try store.modify(id: edited.id) { $0.permissions = .readOnly }
        XCTAssertEqual(store.token(secret: editedSecret)?.permissions, .readOnly)
        try store.remove(id: deleted.id)
        XCTAssertEqual(storage.tokens.map(\.id), [rerolled.id, edited.id])
        XCTAssertNil(store.token(secret: rerolledSecret))
    }

    func testUnsavedBindingRejectsTheSession() async throws {
        let storage = FailingAccessTokenStorage()
        let store = try makeStore(storage)
        let (token, secret) = AccessToken.make(name: "Laptop", permissions: .readOnly)
        try store.add(token)
        storage.failsSave = true
        let server = RemoteAccessServer.forTesting(tokenStore: store) { _ in MCP.Server(name: "test", version: "1") }
        let body =
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}"#
        let message = HTTPRequestMessage(
            method: "POST",
            path: "/mcp",
            headers: [
                "Authorization": "Bearer \(secret)",
                "Accept": "application/json, text/event-stream",
                "Content-Type": "application/json",
                "MCP-Protocol-Version": "2025-11-25",
            ],
            body: Data(body.utf8),
            keepAlive: true
        )
        let peer = TailnetPeer(stableID: "node-a", deviceName: "Mac", userID: 1, isTagged: false)
        let response = await server.respond(to: message, from: peer)
        XCTAssertEqual(response.statusCode, 503)
        XCTAssertNil(response.headers[HTTPHeaderName.sessionID])
        XCTAssertNil(store.token(id: token.id)?.boundDevice)
    }
}

/// Storage that can fail to read or save.
private final class FailingAccessTokenStorage: AccessTokenStorage, @unchecked Sendable {
    struct Failure: Error {}

    private let lock = NSLock()
    private var _tokens: [AccessToken]
    private var _failsLoad = false
    private var _failsSave = false
    private var _saveCount = 0

    init(tokens: [AccessToken] = []) {
        _tokens = tokens
    }

    var tokens: [AccessToken] { lock.withLock { _tokens } }
    var saveCount: Int { lock.withLock { _saveCount } }
    var failsLoad: Bool {
        get { lock.withLock { _failsLoad } }
        set { lock.withLock { _failsLoad = newValue } }
    }
    var failsSave: Bool {
        get { lock.withLock { _failsSave } }
        set { lock.withLock { _failsSave = newValue } }
    }

    func load() throws -> [AccessToken] {
        try lock.withLock {
            if _failsLoad { throw Failure() }
            return _tokens
        }
    }

    func save(_ tokens: [AccessToken]) throws {
        try lock.withLock {
            if _failsSave { throw Failure() }
            _saveCount += 1
            _tokens = tokens
        }
    }
}

final class RemoteAccessBindingTests: XCTestCase {
    private let first = TailnetPeer(stableID: "node-a", deviceName: "Mac", userID: 1, isTagged: false)
    // The name is deliberately the same: only the stable ID identifies a node.
    private let other = TailnetPeer(stableID: "node-b", deviceName: "Mac", userID: 1, isTagged: false)

    private func makeStore() throws -> AccessTokenStore {
        let suite = "RemoteAccessTests.\(UUID())"
        let defaults = try XCTUnwrap(TestDefaults.suite(named: suite))
        let storage = InMemoryAccessTokenStorage()
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return AccessTokenStore(storage: storage, defaults: defaults)
    }

    private func request(secret: String, method: String = "POST", sessionID: String? = nil) -> HTTPRequestMessage {
        var headers = [
            "Authorization": "Bearer \(secret)",
            "Accept": "application/json, text/event-stream",
            "Content-Type": "application/json",
            "MCP-Protocol-Version": "2025-11-25",
        ]
        if let sessionID { headers[HTTPHeaderName.sessionID] = sessionID }
        let body =
            if sessionID == nil {
                #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}"#
            } else {
                #"{"jsonrpc":"2.0","id":2,"method":"ping"}"#
            }
        return HTTPRequestMessage(
            method: method,
            path: "/mcp",
            headers: headers,
            body: Data(body.utf8),
            keepAlive: true
        )
    }

    func testFirstSessionBindsAndSameNodeCanStartAnotherSession() async throws {
        let store = try makeStore()
        let (token, secret) = AccessToken.make(name: "Laptop", permissions: .readOnly)
        try store.add(token)
        let server = RemoteAccessServer.forTesting(tokenStore: store) { _ in MCP.Server(name: "test", version: "1") }
        let response = await server.respond(to: request(secret: secret), from: first)
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertNotNil(response.headers[HTTPHeaderName.sessionID])
        XCTAssertEqual(store.token(id: token.id)?.boundDevice, .init(stableID: first.stableID, name: first.deviceName))
        XCTAssertNotNil(store.token(id: token.id)?.lastUsedAt)

        var renamed = first
        renamed.deviceName = "Renamed Mac"
        let again = await server.respond(to: request(secret: secret), from: renamed)
        XCTAssertEqual(again.statusCode, 200)
        XCTAssertEqual(store.token(id: token.id)?.boundDevice?.name, renamed.deviceName)
        await server.closeSessions(forToken: token.id)
    }

    /// The first chunk of a streamed answer, as text.
    private func firstChunk(of response: MCP.HTTPResponse) async throws -> String {
        guard case .stream(let stream) = response.body else { return "" }
        var iterator = stream.makeAsyncIterator()
        return String(decoding: try await iterator.next() ?? Data(), as: UTF8.self)
    }

    private func rpc(_ method: String, secret: String, sessionID: String) -> HTTPRequestMessage {
        var message = request(secret: secret, sessionID: sessionID)
        // A reply goes to its ID, and an earlier call may still be open.
        message.body = Data(#"{"jsonrpc":"2.0","id":"\#(UUID())","method":"\#(method)"}"#.utf8)
        return message
    }

    /// A request of MCP 2026-07-28, which has no session.
    private func stateless(
        _ method: String,
        params: [String: Any] = [:],
        name: String? = nil,
        secret: String
    ) throws -> HTTPRequestMessage {
        var headers = [
            "Authorization": "Bearer \(secret)",
            "Accept": "application/json, text/event-stream",
            "Content-Type": "application/json",
            "MCP-Protocol-Version": "2026-07-28",
            "Mcp-Method": method,
        ]
        if let name { headers["Mcp-Name"] = name }
        var params = params
        params["_meta"] = [
            MetaKey.protocolVersion: "2026-07-28",
            MetaKey.clientInfo: ["name": "test", "version": "1"],
            MetaKey.clientCapabilities: [String: Any](),
        ]
        return HTTPRequestMessage(
            method: "POST",
            path: "/mcp",
            headers: headers,
            body: try JSONSerialization.data(
                withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": method, "params": params]
            ),
            keepAlive: true
        )
    }

    private func answer(_ response: MCP.HTTPResponse) async throws -> String {
        if case .stream = response.body { return try await firstChunk(of: response) }
        return String(decoding: response.bodyData ?? Data(), as: UTF8.self)
    }

    /// Cloudflare gives up on a response that hasn't started in about two minutes.
    func testALateAnswerWithoutASessionComesAsAStream() async throws {
        let request = MCP.HTTPRequest(
            method: "POST",
            headers: ["Accept": "application/json, text/event-stream"],
            body: Data("{}".utf8),
            path: "/mcp"
        )
        let body = Data(#"{"jsonrpc":"2.0","id":1,"result":{}}"#.utf8)
        let slow: @Sendable () async -> MCP.HTTPResponse = {
            try? await Task.sleep(for: .milliseconds(300))
            return .data(body, headers: ["Content-Type": "application/json"])
        }

        let late = await RemoteAccessServer.answering(request, before: .milliseconds(20), with: slow)
        guard case .stream(let stream) = late.body else { return XCTFail("The answer should be a stream.") }
        XCTAssertEqual(late.headers["Content-Type"], "text/event-stream")
        var sent = Data()
        for try await event in stream { sent.append(event) }
        XCTAssertEqual(
            String(decoding: sent, as: UTF8.self),
            "event: message\ndata: \(String(decoding: body, as: UTF8.self))\n\n"
        )

        let quick = await RemoteAccessServer.answering(request, before: .seconds(20), with: slow)
        XCTAssertEqual(quick.bodyData, body)
        let plain = MCP.HTTPRequest(
            method: "POST",
            headers: ["Accept": "application/json"],
            body: request.body,
            path: "/mcp"
        )
        let waited = await RemoteAccessServer.answering(plain, before: .milliseconds(20), with: slow)
        XCTAssertEqual(waited.bodyData, body)
    }

    func testALateAnswerIsCancelledWhenTheClientLeaves() async throws {
        let request = MCP.HTTPRequest(
            method: "POST",
            headers: ["Accept": "application/json, text/event-stream"],
            body: Data("{}".utf8),
            path: "/mcp"
        )
        let cancelled = expectation(description: "The call was cancelled.")
        let late = await RemoteAccessServer.answering(request, before: .milliseconds(20)) {
            do { try await Task.sleep(for: .seconds(30)) } catch { cancelled.fulfill() }
            return .accepted()
        }
        guard case .stream(let stream) = late.body else { return XCTFail("The answer should be a stream.") }
        let reader = Task { for try await _ in stream {} }
        try await Task.sleep(for: .milliseconds(50))
        reader.cancel()
        await fulfillment(of: [cancelled], timeout: 5)
    }

    /// Claude Code asks for skills only over the MCP revision without sessions.
    func testRequestsWithoutASessionGetTheSkillsOfTheToolsTheTokenAllowsNow() async throws {
        let store = try makeStore()
        let (token, secret) = AccessToken.make(name: "Laptop", permissions: .readOnly)
        try store.add(token)
        let skills = try ServerSkills.load(from: ServerSkillsTests.directory)
        let tools = LockedList<Set<String>>()
        tools.append(["music_now_playing"])
        let starts = LockedList<UUID>()
        let server = RemoteAccessServer.forTesting(tokenStore: store) { id in
            starts.append(id)
            let gate = ConnectionApprovalGate()
            try? await gate.approve { true }
            let server = MCP.Server(name: "test", version: "1")
            await server.serveSkills(
                from: ServerSkillCatalog(skills: skills, gate: gate) { tools.last ?? [] }
            )
            return server
        }

        let discovered = await server.respond(to: try stateless("server/discover", secret: secret), from: first)
        XCTAssertEqual(discovered.statusCode, 200)
        XCTAssertNil(discovered.headers[HTTPHeaderName.sessionID])
        let discovery = try await answer(discovered)
        XCTAssertTrue(discovery.contains("io.modelcontextprotocol"), discovery)

        let listed = try await answer(
            await server.respond(to: try stateless("skills/list", secret: secret), from: first)
        )
        XCTAssertTrue(listed.contains("music/SKILL.md"), listed)
        XCTAssertFalse(listed.contains("notes/SKILL.md"), listed)

        let uri = "skill://notes/references/editing.md"
        func read() async throws -> String {
            try await answer(
                await server.respond(
                    to: try stateless("resources/read", params: ["uri": uri], name: uri, secret: secret),
                    from: first
                )
            )
        }
        let hidden = try await read()
        XCTAssertTrue(hidden.contains("\"error\""), hidden)
        tools.append(["notes_fetch"])
        let shown = try await read()
        XCTAssertTrue(shown.contains("notes_edit"), shown)

        // The first device has the token now, and deleting the token ends its access.
        let stranger = await server.respond(to: try stateless("skills/list", secret: secret), from: other)
        XCTAssertEqual(stranger.statusCode, 403)
        XCTAssertEqual(starts.all.count, 1)
        try store.remove(id: token.id)
        await server.closeSessions(forToken: token.id)
        let removed = await server.respond(to: try stateless("skills/list", secret: secret), from: first)
        XCTAssertEqual(removed.statusCode, 401)
    }

    /// The skills on offer follow the tools, and a client that listens for them has only this notice to go by.
    func testAListeningClientHearsThatPromptsAndResourcesChangedToo() async throws {
        let store = try makeStore()
        let (token, secret) = AccessToken.make(name: "Laptop", permissions: .readOnly)
        try store.add(token)
        let server = RemoteAccessServer.forTesting(tokenStore: store) { _ in
            MCP.Server(
                name: "test",
                version: "1",
                capabilities: .init(
                    prompts: .init(listChanged: true),
                    resources: .init(listChanged: true),
                    tools: .init(listChanged: true)
                )
            )
        }
        let wanted = ["toolsListChanged": true, "promptsListChanged": true, "resourcesListChanged": true]
        let listening = await server.respond(
            to: try stateless("subscriptions/listen", params: ["notifications": wanted], secret: secret),
            from: first
        )
        guard case .stream(let stream) = listening.body else {
            return XCTFail("The answer should be a stream, not \(listening.statusCode).")
        }
        let started = expectation(description: "The subscription started.")
        started.assertForOverFulfill = false
        let heard = LockedList<String>()
        let reader = Task {
            for try await event in stream {
                heard.append(String(decoding: event, as: UTF8.self))
                started.fulfill()
            }
        }
        await fulfillment(of: [started], timeout: 5)
        await server.notifyToolListChanged()
        let kinds = ["tools", "prompts", "resources"]
        func missing() -> [String] {
            let all = heard.all.joined()
            return kinds.filter { !all.contains("notifications/\($0)/list_changed") }
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while !missing().isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(missing(), [])
        reader.cancel()
        await server.closeSessions(forToken: token.id)
    }

    // MARK: Calls that lose their connection

    /// A server whose `quick` tool answers at once, and whose other tools answer once `isReleased` is true.
    private func serverWithSlowTools(
        _ store: AccessTokenStore,
        started: LockedList<String>,
        isReleased: LockedBox<Bool> = LockedBox(false),
        idleSessionTimeout: TimeInterval = RemoteAccessServer.sessionIdleTimeout
    ) -> RemoteAccessServer {
        RemoteAccessServer(
            tokenStore: store,
            stateDirectory: URL(filePath: "/nonexistent/Tailscale"),
            makeNode: { _ in throw CancellationError() },
            makeSessionServerWithCalls: { _, calls in
                let server = MCP.Server(name: "test", version: "1", capabilities: .init(tools: .init()))
                await server.setHandler(for: CallTool.self) { parameters, _ in
                    try await calls.run {
                        started.append(parameters.name)
                        while parameters.name != "quick", !isReleased.value {
                            try await Task.sleep(for: .milliseconds(10))
                        }
                        return CallTool.Result(content: [.text("done")], isError: false)
                    }
                }
                return server
            },
            sessionRecords: nil,
            idleSessionTimeout: idleSessionTimeout
        )
    }

    private func toolCall(_ tool: String, id: String, secret: String, sessionID: String) -> HTTPRequestMessage {
        var message = request(secret: secret, sessionID: sessionID)
        message.body = Data(
            #"{"jsonrpc":"2.0","id":"\#(id)","method":"tools/call","params":{"name":"\#(tool)","arguments":{}}}"#.utf8
        )
        return message
    }

    /// Every JSON-RPC reply in a response, read to its end.
    private func replies(in response: MCP.HTTPResponse) async throws -> [[String: Any]] {
        var messages: [Data] = []
        if case .stream(let stream) = response.body {
            var sent = Data()
            for try await chunk in stream { sent.append(chunk) }
            messages = String(decoding: sent, as: UTF8.self).split(separator: "\n")
                .filter { $0.hasPrefix("data:") }
                .map { Data($0.dropFirst(5).utf8) }
        } else if let body = response.bodyData {
            messages = [body]
        }
        return messages.compactMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            .filter { $0["result"] != nil || $0["error"] != nil }
    }

    private func text(of reply: [String: Any]?) -> String? {
        let result = reply?["result"] as? [String: Any]
        return (result?["content"] as? [[String: Any]])?.first?["text"] as? String
    }

    private func isError(_ reply: [String: Any]?) -> Bool? {
        (reply?["result"] as? [String: Any])?["isError"] as? Bool
    }

    /// Without this, the reply stream just ends, and the client shows an error with no text.
    func testACallLostWithItsSessionGetsAnErrorWithItsOwnID() async throws {
        let store = try makeStore()
        let (token, secret) = AccessToken.make(name: "Laptop", permissions: .readOnly)
        try store.add(token)
        let started = LockedList<String>()
        let server = serverWithSlowTools(store, started: started)
        let opened = await server.respond(to: request(secret: secret), from: first)
        let session = try XCTUnwrap(opened.headers[HTTPHeaderName.sessionID])

        let send = await server.respond(
            to: toolCall("messages_send", id: "send-1", secret: secret, sessionID: session),
            from: first
        )
        let other = await server.respond(
            to: toolCall("notes_edit", id: "edit-1", secret: secret, sessionID: session),
            from: first
        )
        try await waitUntil { started.all.count == 2 }
        await server.closeSessions(forToken: token.id)

        let sendReplies = try await replies(in: send)
        XCTAssertEqual(sendReplies.count, 1)
        XCTAssertEqual(sendReplies.first?["id"] as? String, "send-1")
        XCTAssertEqual(isError(sendReplies.first), true)
        let sendText = try XCTUnwrap(text(of: sendReplies.first))
        XCTAssertTrue(sendText.contains("may or may not have been sent"), sendText)
        XCTAssertTrue(sendText.contains("messages_fetch"), sendText)

        let otherReplies = try await replies(in: other)
        XCTAssertEqual(otherReplies.count, 1)
        XCTAssertEqual(otherReplies.first?["id"] as? String, "edit-1")
        let otherText = try XCTUnwrap(text(of: otherReplies.first))
        XCTAssertTrue(otherText.contains("Check before calling it again"), otherText)
    }

    func testAnsweredAndCancelledCallsGetNoExtraReply() async throws {
        let store = try makeStore()
        let (token, secret) = AccessToken.make(name: "Laptop", permissions: .readOnly)
        try store.add(token)
        let started = LockedList<String>()
        let server = serverWithSlowTools(store, started: started)
        let opened = await server.respond(to: request(secret: secret), from: first)
        let session = try XCTUnwrap(opened.headers[HTTPHeaderName.sessionID])

        let answered = await server.respond(
            to: toolCall("quick", id: "quick-1", secret: secret, sessionID: session),
            from: first
        )
        let quickReplies = try await replies(in: answered)
        XCTAssertEqual(quickReplies.count, 1)
        XCTAssertEqual(text(of: quickReplies.first), "done")

        let slow = await server.respond(
            to: toolCall("messages_send", id: "send-1", secret: secret, sessionID: session),
            from: first
        )
        try await waitUntil { started.all.contains("messages_send") }
        var cancel = request(secret: secret, sessionID: session)
        cancel.body = Data(
            #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":"send-1"}}"#.utf8
        )
        let accepted = await server.respond(to: cancel, from: first)
        XCTAssertEqual(accepted.statusCode, 202)
        let cancelledReplies = try await replies(in: slow)
        XCTAssertEqual(cancelledReplies.count, 0)
        await server.closeSessions(forToken: token.id)
    }

    func testACallLostWithoutASessionGetsAnErrorWithItsOwnID() async throws {
        let store = try makeStore()
        let (token, secret) = AccessToken.make(name: "Laptop", permissions: .readOnly)
        try store.add(token)
        let started = LockedList<String>()
        let server = serverWithSlowTools(store, started: started)
        let message = try stateless(
            "tools/call",
            params: ["name": "messages_send", "arguments": [String: Any]()],
            name: "messages_send",
            secret: secret
        )
        let peer = first
        let call = Task { await server.respond(to: message, from: peer) }
        try await waitUntil { started.all.count == 1 }
        await server.closeSessions(forToken: token.id)

        let response = await call.value
        XCTAssertEqual(response.statusCode, 200)
        let lost = try await replies(in: response)
        XCTAssertEqual(lost.count, 1)
        XCTAssertEqual(lost.first?["id"] as? Int, 1)
        XCTAssertEqual(isError(lost.first), true)
        XCTAssertEqual((lost.first?["result"] as? [String: Any])?["resultType"] as? String, "complete")
        XCTAssertTrue(text(of: lost.first)?.contains("may or may not have been sent") == true)
    }

    /// Once a call has sent progress, its answer is a stream, which the transport ends with an error when it stops.
    func testOnlyALostCallWithoutASessionHasItsResponseReplaced() async throws {
        let call = Data(#"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"messages_send"}}"#.utf8)
        func stream(_ events: [String], failing: Bool) -> MCP.HTTPResponse {
            let (stream, continuation) = AsyncThrowingStream<Data, any Swift.Error>.makeStream()
            for event in events { continuation.yield(Data("data: \(event)\n\n".utf8)) }
            continuation.finish(throwing: failing ? MCPError.connectionClosed : nil)
            return .stream(stream, headers: [:])
        }
        let progress = #"{"jsonrpc":"2.0","method":"notifications/progress","params":{}}"#
        let answer = #"{"jsonrpc":"2.0","id":7,"result":{"content":[{"type":"text","text":"done"}]}}"#

        let lost = try await replies(
            in: RemoteAccessServer.answeringLostCall(call, in: stream([progress], failing: true))
        )
        XCTAssertEqual(lost.count, 1)
        XCTAssertEqual(lost.first?["id"] as? Int, 7)
        XCTAssertEqual(isError(lost.first), true)

        let answered = try await replies(
            in: RemoteAccessServer.answeringLostCall(call, in: stream([progress, answer], failing: false))
        )
        XCTAssertEqual(answered.count, 1)
        XCTAssertEqual(text(of: answered.first), "done")
        // A cancelled call ends its stream without an error, or gets a 202.
        let cancelled = try await replies(
            in: RemoteAccessServer.answeringLostCall(call, in: stream([progress], failing: false))
        )
        XCTAssertEqual(cancelled.count, 0)
        XCTAssertEqual(RemoteAccessServer.answeringLostCall(call, in: .accepted()).statusCode, 202)

        XCTAssertNil(RemoteAccessServer.lostCallReply(to: Data(#"{"jsonrpc":"2.0","id":7,"method":"ping"}"#.utf8)))
    }

    func testTheIdleSweepLeavesAServerWithARunningCall() async throws {
        let store = try makeStore()
        let (token, secret) = AccessToken.make(name: "Laptop", permissions: .readOnly)
        try store.add(token)
        let started = LockedList<String>()
        let isReleased = LockedBox(false)
        let server = serverWithSlowTools(store, started: started, isReleased: isReleased, idleSessionTimeout: 0.05)
        let message = try stateless(
            "tools/call",
            params: ["name": "messages_send", "arguments": [String: Any]()],
            name: "messages_send",
            secret: secret
        )
        let peer = first
        let call = Task { await server.respond(to: message, from: peer) }
        try await waitUntil { started.all.count == 1 }
        try await Task.sleep(for: .milliseconds(200))
        // Starting a session sweeps the idle servers.
        let opened = await server.respond(to: request(secret: secret), from: first)
        XCTAssertEqual(opened.statusCode, 200)
        isReleased.value = true

        let answered = try await replies(in: await call.value)
        XCTAssertEqual(text(of: answered.first), "done")
        await server.closeSessions(forToken: token.id)
    }

    func testConcurrentFirstRequestsWithoutASessionAcceptOnlyOneNode() async throws {
        let store = try makeStore()
        let (token, secret) = AccessToken.make(name: "Race", permissions: .readOnly)
        try store.add(token)
        let barrier = SessionStartBarrier(count: 1)
        let server = RemoteAccessServer.forTesting(tokenStore: store) { _ in
            await barrier.wait()
            return MCP.Server(name: "test", version: "1")
        }
        let message = try stateless("server/discover", secret: secret)
        let statuses = await withTaskGroup(of: Int.self) { group in
            for peer in [first, other] {
                group.addTask { await server.respond(to: message, from: peer).statusCode }
            }
            var statuses: [Int] = []
            for await status in group { statuses.append(status) }
            return statuses
        }
        XCTAssertEqual(statuses.sorted(), [200, 403])
        await server.closeSessions(forToken: token.id)
    }

    /// claude.ai keeps no stream open for notices and doesn't ask for the tool list again by itself,
    /// so a client whose list is out of date hears of it on the answer to its next request.
    func testAClientWithAnOlderToolListIsToldOnItsNextRequestUntilItFetchesTheList() async throws {
        let store = try makeStore()
        let (token, secret) = AccessToken.make(name: "Laptop", permissions: .readOnly)
        try store.add(token)
        let suite = "RemoteAccessTests.toolList.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(TestDefaults.suite(named: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let digest = LockedList<String>()
        digest.append("build-49")
        let listFails = LockedBox(true)
        let server = RemoteAccessServer.forTesting(
            tokenStore: store,
            toolListDigest: { _ in digest.last },
            toolListDefaults: defaults
        ) { _ in
            let server = MCP.Server(name: "test", version: "1", capabilities: .init(tools: .init(listChanged: true)))
            await server.setHandler(for: ListTools.self) { _, _ in
                if listFails.value { throw MCPError.internalError("The list failed.") }
                return ListTools.Result(tools: [])
            }
            return server
        }
        let notice = "notifications/tools/list_changed"

        func start() async throws -> String {
            let started = await server.respond(to: request(secret: secret), from: first)
            return try XCTUnwrap(started.headers[HTTPHeaderName.sessionID])
        }
        // A client that never fetched the list is told once in a session.
        let session = try await start()
        let told = try await firstChunk(
            of: await server.respond(to: rpc("ping", secret: secret, sessionID: session), from: first)
        )
        XCTAssertTrue(told.contains(notice), told)
        let again = try await firstChunk(
            of: await server.respond(to: rpc("ping", secret: secret, sessionID: session), from: first)
        )
        XCTAssertFalse(again.contains(notice))

        /// Asks for the list, and reads the whole reply or none of it.
        func fetchList(in session: String, reading: Bool) async throws {
            let response = await server.respond(to: rpc("tools/list", secret: secret, sessionID: session), from: first)
            guard reading, case .stream(let stream) = response.body else { return }
            for try await _ in stream {}
        }
        // A list that failed or was cut off doesn't count, so a new session is told again.
        try await fetchList(in: session, reading: true)
        listFails.value = false
        try await fetchList(in: session, reading: false)
        let second = try await start()
        let toldAgain = try await firstChunk(
            of: await server.respond(to: rpc("ping", secret: secret, sessionID: second), from: first)
        )
        XCTAssertTrue(toldAgain.contains(notice), toldAgain)

        // Once the client has the list, neither its session nor a new one is told.
        try await fetchList(in: second, reading: true)
        let quiet = try await firstChunk(
            of: await server.respond(to: rpc("ping", secret: secret, sessionID: second), from: first)
        )
        XCTAssertFalse(quiet.contains(notice))
        let upToDate = await server.outdatedToolLists()
        XCTAssertEqual(upToDate, [])
        let third = try await start()
        let current = try await firstChunk(
            of: await server.respond(to: rpc("ping", secret: secret, sessionID: third), from: first)
        )
        XCTAssertFalse(current.contains(notice))

        // After an update the list differs, and the next session is told.
        digest.append("build-50")
        let outdated = await server.outdatedToolLists()
        XCTAssertEqual(outdated, [token.id])
        let updated = try await start()
        let heard = try await firstChunk(
            of: await server.respond(to: rpc("ping", secret: secret, sessionID: updated), from: first)
        )
        XCTAssertTrue(heard.contains(notice), heard)
        await server.closeSessions(forToken: token.id)
    }

    /// claude.ai's tool reload fails on a session that iMCP+ lost to a restart instead of starting a new one.
    func testASessionIsRestoredAfterARestartOnlyForTheTokenThatStartedIt() async throws {
        let store = try makeStore()
        let (token, secret) = AccessToken.make(name: "Laptop", permissions: .readOnly)
        let (otherToken, otherSecret) = AccessToken.make(name: "Other", permissions: .readOnly)
        try store.add(token)
        try store.add(otherToken)
        let suite = "RemoteAccessTests.sessions.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(TestDefaults.suite(named: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        func launch() -> RemoteAccessServer {
            RemoteAccessServer.forTesting(
                tokenStore: store,
                sessionRecords: RemoteSessionRecords(defaults: defaults)
            ) { _ in MCP.Server(name: "test", version: "1") }
        }
        let started = await launch().respond(to: request(secret: secret), from: first)
        let sessionID = try XCTUnwrap(started.headers[HTTPHeaderName.sessionID])

        let restarted = launch()
        let stolen = await restarted.respond(
            to: rpc("ping", secret: otherSecret, sessionID: sessionID),
            from: first
        )
        XCTAssertEqual(stolen.statusCode, 404)
        async let one = restarted.respond(to: rpc("ping", secret: secret, sessionID: sessionID), from: first)
        async let two = restarted.respond(
            to: request(secret: secret, method: "GET", sessionID: sessionID),
            from: first
        )
        let (ping, stream) = await (one, two)
        XCTAssertEqual(ping.statusCode, 200)
        XCTAssertEqual(ping.headers[HTTPHeaderName.sessionID], sessionID)
        XCTAssertEqual(stream.statusCode, 200)

        // A client that asks for its listening stream from where it was gets a new one,
        // but one that asks for the rest of a call's reply is told that it's gone.
        let again = launch()
        func resume(_ eventID: String) async -> Int {
            var message = request(secret: secret, method: "GET", sessionID: sessionID)
            message.headers["Last-Event-ID"] = eventID
            return await again.respond(to: message, from: first).statusCode
        }
        let reply = await resume("n5_12")
        XCTAssertEqual(reply, 400)
        let listening = await resume("g_57")
        XCTAssertEqual(listening, 200)

        // A deleted or re-rolled token takes its sessions with it.
        await restarted.closeSessions(forToken: token.id)
        let gone = await launch().respond(to: rpc("ping", secret: secret, sessionID: sessionID), from: first)
        XCTAssertEqual(gone.statusCode, 404)
    }

    func testOtherNodeIsRejectedForNewAndExistingSessions() async throws {
        let store = try makeStore()
        let (token, secret) = AccessToken.make(name: "Laptop", permissions: .readOnly)
        try store.add(token)
        let server = RemoteAccessServer.forTesting(tokenStore: store) { _ in MCP.Server(name: "test", version: "1") }
        let initial = await server.respond(to: request(secret: secret), from: first)
        let sessionID = try XCTUnwrap(initial.headers[HTTPHeaderName.sessionID])
        let newSession = await server.respond(to: request(secret: secret), from: other)
        XCTAssertEqual(newSession.statusCode, 403)
        XCTAssertTrue(
            String(decoding: newSession.bodyData ?? Data(), as: UTF8.self).contains("bound to another device")
        )

        for method in ["POST", "GET", "DELETE"] {
            let response = await server.respond(
                to: request(secret: secret, method: method, sessionID: sessionID),
                from: other
            )
            XCTAssertEqual(response.statusCode, 403, method)
        }
        XCTAssertEqual(store.token(id: token.id)?.boundDevice?.stableID, first.stableID)
        for method in ["POST", "GET"] {
            let response = await server.respond(
                to: request(secret: secret, method: method, sessionID: sessionID),
                from: first
            )
            XCTAssertEqual(response.statusCode, 200, method)
        }
        // A rejected DELETE must leave the owner's session available.
        let accepted = await server.respond(
            to: request(secret: secret, method: "DELETE", sessionID: sessionID),
            from: first
        )
        XCTAssertEqual(accepted.statusCode, 200)
        await server.closeSessions(forToken: token.id)
    }

    func testConcurrentFirstSessionsAcceptOnlyOneNode() async throws {
        let store = try makeStore()
        let (token, secret) = AccessToken.make(name: "Race", permissions: .readOnly)
        try store.add(token)
        let barrier = SessionStartBarrier()
        let server = RemoteAccessServer.forTesting(tokenStore: store) { _ in
            await barrier.wait()
            return MCP.Server(name: "test", version: "1")
        }
        let message = request(secret: secret)
        let responses = await withTaskGroup(of: (String, Int).self) { group in
            for peer in [first, other] {
                group.addTask { (peer.stableID, await server.respond(to: message, from: peer).statusCode) }
            }
            var responses: [(String, Int)] = []
            for await response in group { responses.append(response) }
            return responses
        }
        XCTAssertEqual(responses.map(\.1).sorted(), [200, 403])
        XCTAssertEqual(store.token(id: token.id)?.boundDevice?.stableID, responses.first { $0.1 == 200 }?.0)
        await server.closeSessions(forToken: token.id)
    }

    func testConcurrentStartsStayWithinTheSessionLimit() async throws {
        let store = try makeStore()
        let (token, secret) = AccessToken.make(name: "Laptop", permissions: .readOnly)
        try store.add(token)
        let limit = RemoteAccessServer.maximumSessions
        // The barrier opens only when the test says so, so every session is still starting
        // when the last request arrives. Left to the scheduler, that request could arrive after
        // the others were established, and starting a session then evicts the stalest one.
        let barrier = SessionStartBarrier(count: .max)
        let server = RemoteAccessServer.forTesting(tokenStore: store) { _ in
            await barrier.wait()
            return MCP.Server(name: "test", version: "1")
        }
        let message = request(secret: secret)
        let peer = first
        let starting = Task {
            await withTaskGroup(of: Int.self) { group in
                for _ in 0 ..< limit {
                    group.addTask { await server.respond(to: message, from: peer).statusCode }
                }
                var statuses: [Int] = []
                for await status in group { statuses.append(status) }
                return statuses
            }
        }
        let deadline = ContinuousClock.now + .seconds(10)
        while await barrier.arrived < limit {
            guard ContinuousClock.now < deadline else { return XCTFail("The sessions never started") }
            try await Task.sleep(for: .milliseconds(5))
        }

        let refused = await server.respond(to: message, from: peer).statusCode
        await barrier.open()
        let statuses = await starting.value
        XCTAssertEqual(refused, 503)
        XCTAssertEqual(statuses.filter { $0 == 200 }.count, limit)
        await server.closeSessions(forToken: token.id)
    }

    func testStartingASessionClosesSessionsThatWentIdle() async throws {
        let store = try makeStore()
        let (token, secret) = AccessToken.make(name: "Laptop", permissions: .readOnly)
        try store.add(token)
        let server = RemoteAccessServer.forTesting(tokenStore: store, idleSessionTimeout: 0.05) { _ in
            MCP.Server(name: "test", version: "1")
        }
        let started = await server.respond(to: request(secret: secret), from: first)
        let idleID = try XCTUnwrap(started.headers[HTTPHeaderName.sessionID])
        await server.streamEnded(sessionID: idleID)
        try await Task.sleep(for: .milliseconds(200))

        // Starting another session sweeps the idle one, with no node loop running.
        let second = await server.respond(to: request(secret: secret), from: first)
        let secondID = try XCTUnwrap(second.headers[HTTPHeaderName.sessionID])

        let gone = await server.respond(to: request(secret: secret, sessionID: idleID), from: first)
        XCTAssertEqual(gone.statusCode, 404)
        let kept = await server.respond(to: request(secret: secret, sessionID: secondID), from: first)
        XCTAssertEqual(kept.statusCode, 200)
        await server.closeSessions(forToken: token.id)
    }

    func testIdleSweepClosesSessionWhoseStreamNeverEnded() async throws {
        let store = try makeStore()
        let (token, secret) = AccessToken.make(name: "Laptop", permissions: .readOnly)
        try store.add(token)
        let server = RemoteAccessServer.forTesting(tokenStore: store, idleSessionTimeout: 0.05) { _ in
            MCP.Server(name: "test", version: "1")
        }
        let started = await server.respond(to: request(secret: secret), from: first)
        let staleID = try XCTUnwrap(started.headers[HTTPHeaderName.sessionID])
        // The initialize reply is a stream that stays open: the client went away without
        // ending it (a dead relay eats the keep-alive writes). No requests follow.
        try await Task.sleep(for: .milliseconds(200))

        let second = await server.respond(to: request(secret: secret), from: first)
        let secondID = try XCTUnwrap(second.headers[HTTPHeaderName.sessionID])
        XCTAssertEqual(second.statusCode, 200)
        let gone = await server.respond(to: request(secret: secret, sessionID: staleID), from: first)
        XCTAssertEqual(gone.statusCode, 404)
        let kept = await server.respond(to: request(secret: secret, sessionID: secondID), from: first)
        XCTAssertEqual(kept.statusCode, 200)
        await server.closeSessions(forToken: token.id)
    }

    func testCapacityEvictsTheStalestOpenStreamSessionInsteadOfRefusing() async throws {
        let store = try makeStore()
        let (token, secret) = AccessToken.make(name: "Laptop", permissions: .readOnly)
        try store.add(token)
        let server = RemoteAccessServer.forTesting(tokenStore: store) { _ in
            MCP.Server(name: "test", version: "1")
        }
        var sessionIDs: [String] = []
        for _ in 0 ..< RemoteAccessServer.maximumSessions {
            let started = await server.respond(to: request(secret: secret), from: first)
            XCTAssertEqual(started.statusCode, 200)
            sessionIDs.append(try XCTUnwrap(started.headers[HTTPHeaderName.sessionID]))
            // Keep the starts ordered in lastActivity even on a fast machine.
            try await Task.sleep(for: .milliseconds(5))
        }
        // Every established session still reports an open stream, so none is idle-sweepable
        // by stream state; the next start must evict the stalest instead of refusing.
        let overflow = await server.respond(to: request(secret: secret), from: first)
        XCTAssertEqual(overflow.statusCode, 200)
        let evicted = await server.respond(
            to: request(secret: secret, sessionID: sessionIDs[0]),
            from: first
        )
        XCTAssertEqual(evicted.statusCode, 404)
        let second = await server.respond(
            to: request(secret: secret, sessionID: sessionIDs[1]),
            from: first
        )
        XCTAssertEqual(second.statusCode, 200)
        await server.closeSessions(forToken: token.id)
    }

    func testRejectedInitializationDoesNotBind() async throws {
        let store = try makeStore()
        let (token, secret) = AccessToken.make(name: "Laptop", permissions: .readOnly)
        try store.add(token)
        let server = RemoteAccessServer.forTesting(tokenStore: store) { _ in MCP.Server(name: "test", version: "1") }
        var message = request(secret: secret)
        message.headers["Content-Type"] = "text/plain"
        let response = await server.respond(to: message, from: first)
        XCTAssertEqual(response.statusCode, 415)
        XCTAssertNil(store.token(id: token.id)?.boundDevice)
        XCTAssertNil(store.token(id: token.id)?.lastUsedAt)
        await server.closeSessions(forToken: token.id)
    }
}

/// Holds session starts until a number of them arrive, or until the test opens it.
private actor SessionStartBarrier {
    private let count: Int
    private var arrivals = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    /// By default, makes two requests reach session creation before either can claim the token.
    init(count: Int = 2) {
        self.count = count
    }

    var arrived: Int { arrivals }

    func wait() async {
        arrivals += 1
        if arrivals >= count {
            open()
        } else {
            await withCheckedContinuation { waiting.append($0) }
        }
    }

    func open() {
        for continuation in waiting { continuation.resume() }
        waiting.removeAll()
    }
}

final class TailnetStatusTests: XCTestCase {
    func testRunningNode() throws {
        let json = #"""
            {"BackendState":"Running","AuthURL":"","TailscaleIPs":["100.64.0.1","fd7a:115c:a1e0::1"],
             "Self":{"ID":"nSelf","HostName":"mac-imcp","DNSName":"mac-imcp.example.ts.net.",
                     "TailscaleIPs":["100.64.0.1","fd7a:115c:a1e0::1"],"UserID":7},
             "Peer":{"nodekey:a":{"ID":"nPeer","HostName":"iPad","UserID":7},
                     "nodekey:b":{"ID":"","HostName":"Unnamed"}}}
            """#
        let status = try TailnetStatus(json: Data(json.utf8))
        let me = TailnetSelf(
            stableID: "nSelf",
            userID: 7,
            ipv4Address: "100.64.0.1",
            ipv6Address: "fd7a:115c:a1e0::1",
            dnsName: "mac-imcp.example.ts.net",
            isTagged: false
        )
        XCTAssertEqual(status.state, .running(me))
        XCTAssertEqual(status.peerNames, ["nPeer": "iPad"])
        XCTAssertEqual(me.hostNames, ["100.64.0.1", "mac-imcp.example.ts.net", "mac-imcp"])
    }

    func testKeyExpiryIsReadWhenTheNodeHasOne() throws {
        func expiry(_ field: String) throws -> Date? {
            let node = #""ID":"nSelf","TailscaleIPs":["100.64.0.1"],"UserID":7"#
            return try TailnetStatus(json: Data(#"{"BackendState":"Running","Self":{\#(node)\#(field)}}"#.utf8))
                .keyExpiry
        }
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(try expiry(#","KeyExpiry":"2027-01-15T08:00:00Z""#), date)
        XCTAssertEqual(try expiry(#","KeyExpiry":"2027-01-15T08:00:00.000Z""#), date)
        // Tailscale leaves it out when key expiry is turned off.
        XCTAssertNil(try expiry(""))
    }

    func testTaggedNode() throws {
        let json = #"""
            {"BackendState":"Running","Self":{"ID":"nSelf","TailscaleIPs":["100.64.0.1"],"UserID":9,"Tags":["tag:server"]}}
            """#
        guard case .running(let me) = try TailnetStatus(json: Data(json.utf8)).state else {
            return XCTFail("Expected a running node")
        }
        XCTAssertTrue(me.isTagged)
        XCTAssertNil(me.dnsName)
    }

    func testLoginStates() throws {
        func state(_ json: String) throws -> TailnetStatus.State {
            try TailnetStatus(json: Data(json.utf8)).state
        }
        XCTAssertEqual(
            try state(#"{"BackendState":"NeedsLogin","AuthURL":"https://login.tailscale.com/a/abc"}"#),
            .needsLogin(URL(string: "https://login.tailscale.com/a/abc"))
        )
        XCTAssertEqual(try state(#"{"BackendState":"NeedsLogin","AuthURL":""}"#), .needsLogin(nil))
        XCTAssertEqual(try state(#"{"BackendState":"NeedsMachineAuth"}"#), .needsApproval)
        XCTAssertEqual(try state(#"{"BackendState":"Starting"}"#), .starting)
        XCTAssertEqual(try state(#"{"BackendState":"NoState"}"#), .starting)
        XCTAssertEqual(try state(#"{"BackendState":"Stopped"}"#), .stopped)
        // A running node without an identity or an IPv4 address isn't ready yet.
        XCTAssertEqual(try state(#"{"BackendState":"Running","Self":{"ID":"nSelf","UserID":1}}"#), .starting)
        XCTAssertEqual(
            try state(#"{"BackendState":"Running","Self":{"ID":"","TailscaleIPs":["100.64.0.1"],"UserID":1}}"#),
            .starting
        )
        XCTAssertThrowsError(try state(#"{"AuthURL":""}"#))
    }

    func testStateNamesLeaveOutLoginURLs() throws {
        let url = try XCTUnwrap(URL(string: "https://login.tailscale.com/a/secret-login-path"))
        let state = RemoteAccessServer.State.needsLogin(url)
        XCTAssertEqual(state.name, "needsLogin")
        XCTAssertFalse(state.name.contains("secret-login-path"))
        XCTAssertEqual(RemoteAccessServer.State.failed("details").name, "failed")
    }

    func testHostnames() {
        XCTAssertEqual(
            RemoteAccessServer.defaultHostname(computerName: "Mattt's MacBook Pro"),
            "mattts-macbook-pro-imcp"
        )
        XCTAssertEqual(
            RemoteAccessServer.defaultHostname(computerName: "Mattt\u{2019}s Mac mini"),
            "mattts-mac-mini-imcp"
        )
        XCTAssertEqual(RemoteAccessServer.defaultHostname(computerName: nil), "mac-imcp")
        XCTAssertEqual(RemoteAccessServer.defaultHostname(computerName: "日本"), "imcp")
        XCTAssertEqual(RemoteAccessServer.sanitizedHostname("  --Studio__Mac-- "), "studio-mac")
        XCTAssertNil(RemoteAccessServer.sanitizedHostname("---"))
        XCTAssertEqual(RemoteAccessServer.sanitizedHostname(String(repeating: "a", count: 70))?.count, 63)
    }
}

final class RemoteAccessAuthorizationTests: XCTestCase {
    private let me = TailnetSelf(
        stableID: "nSelf",
        userID: 1,
        ipv4Address: "100.64.0.1",
        dnsName: "mac-imcp.example.ts.net",
        isTagged: false
    )
    private let owner = TailnetPeer(stableID: "nOwner", deviceName: "iPad", userID: 1, isTagged: false)
    private let otherUser = TailnetPeer(stableID: "nOther", deviceName: "Laptop", userID: 2, isTagged: false)
    private let tagged = TailnetPeer(stableID: "nTagged", deviceName: "server", userID: 1, isTagged: true)

    func testAuthorizesOnlyUntaggedDevicesOfTheSameUser() {
        XCTAssertTrue(RemoteAccessServer.isAuthorized(owner, for: me))
        XCTAssertFalse(RemoteAccessServer.isAuthorized(otherUser, for: me))
        XCTAssertFalse(RemoteAccessServer.isAuthorized(tagged, for: me))
        var noID = owner
        noID.stableID = ""
        XCTAssertFalse(RemoteAccessServer.isAuthorized(noID, for: me))
        var taggedSelf = me
        taggedSelf.isTagged = true
        XCTAssertFalse(RemoteAccessServer.isAuthorized(owner, for: taggedSelf))
    }

    func testServesHTTPOverTheNodeToTheOwnerOnly() async throws {
        let node = FakeTailnetNode(
            state: .running(me),
            peers: ["100.64.0.2": owner, "100.64.0.3": otherUser, "100.64.0.4": tagged]
        )
        let (store, secret) = try makeStore()
        let server = makeServer(store: store, node: node)
        await server.configure(.init(isEnabled: true, port: 4627, hostname: "mac-imcp"))
        try await waitUntil { node.listenedAddresses == ["100.64.0.1:4627"] }

        let accepted = try await node.connect(from: "100.64.0.2", sending: initializeRequest(secret: secret))
        XCTAssertTrue(accepted.hasPrefix("HTTP/1.1 200 OK\r\n"), accepted)
        XCTAssertTrue(accepted.lowercased().contains("mcp-session-id: "), accepted)
        XCTAssertEqual(store.all.first?.boundDevice, .init(stableID: "nOwner", name: "iPad"))

        for address in ["100.64.0.3", "100.64.0.4"] {
            let rejected = try await node.connect(from: address, sending: initializeRequest(secret: secret))
            XCTAssertTrue(rejected.hasPrefix("HTTP/1.1 403 Forbidden\r\n"), rejected)
        }
        // A device that whois doesn't know is rejected too.
        let unknown = try await node.connect(from: "100.64.0.9", sending: initializeRequest(secret: secret))
        XCTAssertTrue(unknown.hasPrefix("HTTP/1.1 403 Forbidden\r\n"), unknown)

        await server.stop()
        XCTAssertEqual(node.closeCount, 1)
    }

    func testChecksTheDeviceForEachRequestOnAnOpenConnection() async throws {
        let changes: [(String, TailnetPeer)] = [
            ("another user", otherUser),
            ("tags", TailnetPeer(stableID: owner.stableID, deviceName: "iPad", userID: 1, isTagged: true)),
        ]
        for (change, changed) in changes {
            let node = FakeTailnetNode(state: .running(me), peers: ["100.64.0.2": owner])
            let (store, secret) = try makeStore()
            // Every request asks whois again.
            let server = makeServer(store: store, node: node, peerLifetime: 0)
            await server.configure(.init(isEnabled: true, port: 4627, hostname: "mac-imcp"))
            try await waitUntil { !node.listenedAddresses.isEmpty }

            let connection = try node.open(from: "100.64.0.2")
            connection.write(initializeRequest(secret: secret))
            try await waitUntil { connection.output.contains("0\r\n\r\n") }
            XCTAssertTrue(connection.output.hasPrefix("HTTP/1.1 200 OK\r\n"), change)
            let sessionID = try XCTUnwrap(Self.sessionID(in: connection.output), change)

            node.setPeer(changed, at: "100.64.0.2")
            connection.write(pingRequest(secret: secret, sessionID: sessionID))
            try await waitUntil { connection.isClosed }
            XCTAssertTrue(connection.output.contains("HTTP/1.1 403 Forbidden\r\n"), change)

            // The session ended, so the device can't use it after it gets access back.
            node.setPeer(owner, at: "100.64.0.2")
            let again = try await node.connect(
                from: "100.64.0.2",
                sending: pingRequest(secret: secret, sessionID: sessionID)
            )
            XCTAssertTrue(again.hasPrefix("HTTP/1.1 404 Not Found\r\n"), "\(change): \(again)")
            await server.stop()
        }
    }

    func testSessionThatFinishesStartingAfterStopIsRejected() async throws {
        let node = FakeTailnetNode(state: .running(me), peers: ["100.64.0.2": owner])
        let (store, secret) = try makeStore()
        let barrier = SessionStartBarrier(count: .max)
        let server = RemoteAccessServer(
            tokenStore: store,
            stateDirectory: URL(filePath: "/nonexistent/Tailscale"),
            makeNode: { _ in node },
            makeSessionServer: { _ in
                await barrier.wait()
                return MCP.Server(name: "test", version: "1")
            }
        )
        await server.configure(.init(isEnabled: true, port: 4627, hostname: "mac-imcp"))
        try await waitUntil { !node.listenedAddresses.isEmpty }

        let request = initializeRequest(secret: secret)
        let pending = Task { try await node.connect(from: "100.64.0.2", sending: request) }
        try await waitUntil { await barrier.arrived == 1 }
        await server.stop()
        await barrier.open()

        let response = try await pending.value
        XCTAssertTrue(response.hasPrefix("HTTP/1.1 503 "), response)
        XCTAssertFalse(response.lowercased().contains("mcp-session-id"), response)
        XCTAssertNil(store.all.first?.boundDevice)
        XCTAssertNil(store.all.first?.lastUsedAt)
    }

    func testValidatesHostAgainstTheNode() async throws {
        let node = FakeTailnetNode(state: .running(me), peers: ["100.64.0.2": owner])
        let (store, secret) = try makeStore()
        let server = makeServer(store: store, node: node)
        await server.configure(.init(isEnabled: true, port: 4627, hostname: "mac-imcp"))
        try await waitUntil { !node.listenedAddresses.isEmpty }

        for host in ["mac-imcp.example.ts.net:4627", "100.64.0.1:4627", "mac-imcp:4627"] {
            let response = try await node.connect(
                from: "100.64.0.2",
                sending: initializeRequest(secret: secret, host: host)
            )
            XCTAssertTrue(response.hasPrefix("HTTP/1.1 200 OK\r\n"), host)
        }
        for host in ["localhost:4627", "100.64.0.1:80", "evil.example:4627"] {
            let response = try await node.connect(
                from: "100.64.0.2",
                sending: initializeRequest(secret: secret, host: host)
            )
            XCTAssertTrue(response.hasPrefix("HTTP/1.1 421 "), host)
        }
        let origin = try await node.connect(
            from: "100.64.0.2",
            sending: initializeRequest(secret: secret, origin: "http://evil.example")
        )
        XCTAssertTrue(origin.hasPrefix("HTTP/1.1 403 Forbidden\r\n"), origin)
        await server.stop()
    }

    func testLoginStatesAndLogOut() async throws {
        let loginURL = try XCTUnwrap(URL(string: "https://login.tailscale.com/a/abc"))
        let node = FakeTailnetNode(state: .needsLogin(loginURL), peers: [:])
        let (store, _) = try makeStore()
        let configurations = ConfigurationLog()
        let server = RemoteAccessServer(
            tokenStore: store,
            stateDirectory: URL(filePath: "/nonexistent/Tailscale"),
            makeNode: { configuration in
                configurations.append(configuration)
                return node
            },
            makeSessionServer: { _ in MCP.Server(name: "test", version: "1") }
        )
        let states = StateLog()
        await server.setHandlers(state: { states.append($0) }, tokenUsage: {})
        await server.configure(.init(isEnabled: true, port: 4627, hostname: "mac-imcp"))
        try await waitUntil { states.last == .needsLogin(loginURL) }
        XCTAssertTrue(node.listenedAddresses.isEmpty)

        node.state = .running(me)
        try await waitUntil {
            if case .running(let endpoint) = states.last {
                return endpoint.url == "http://mac-imcp.example.ts.net:4627/mcp"
            }
            return false
        }

        await server.logOut()
        XCTAssertEqual(node.logoutCount, 1)
        XCTAssertTrue(states.all.contains(.loggingOut))
        // Logging out starts the node again, so that it gets a new login URL.
        try await waitUntil { configurations.all.count == 2 }
        XCTAssertEqual(configurations.all.map(\.hostname), ["mac-imcp", "mac-imcp"])
        XCTAssertEqual(
            configurations.all.map(\.stateDirectory.path),
            ["/nonexistent/Tailscale", "/nonexistent/Tailscale"]
        )

        await server.logIn(authKey: "tskey-auth-test")
        try await waitUntil { configurations.all.count == 3 }
        XCTAssertEqual(configurations.all.map(\.authKey), [nil, nil, "tskey-auth-test"])

        await server.stop()
        XCTAssertEqual(states.last, .off)
    }

    func testTaggedNodeDoesNotListen() async throws {
        var taggedSelf = me
        taggedSelf.isTagged = true
        let node = FakeTailnetNode(state: .running(taggedSelf), peers: [:])
        let (store, _) = try makeStore()
        let server = makeServer(store: store, node: node)
        let states = StateLog()
        await server.setHandlers(state: { states.append($0) }, tokenUsage: {})
        await server.configure(.init(isEnabled: true, port: 4627, hostname: "mac-imcp"))
        try await waitUntil {
            if case .failed = states.last { true } else { false }
        }
        XCTAssertTrue(node.listenedAddresses.isEmpty)
        await server.stop()
    }

    // MARK: Helpers

    // MARK: Funnel

    /// `local` is the listener of the one route that a test uses, or of Cloudflare when `funnelLocal` is given.
    private func makeFunnelServer(
        store: AccessTokenStore,
        node: FakeTailnetNode,
        local: FakeLocalListener,
        funnelLocal: FakeLocalListener? = nil,
        sessionRecords: RemoteSessionRecords? = RemoteSessionRecords(),
        oauth: OAuthAuthority = OAuthAuthority(storage: InMemoryOAuthGrantStorage())
    ) -> RemoteAccessServer {
        RemoteAccessServer(
            tokenStore: store,
            stateDirectory: URL(filePath: "/nonexistent/Tailscale"),
            makeNode: { _ in node },
            makeSessionServer: { _ in MCP.Server(name: "test", version: "1") },
            sessionRecords: sessionRecords,
            makeLocalListener: { route in route == .funnel ? funnelLocal ?? local : local },
            oauth: oauth
        )
    }

    func testFunnelIsOffUnlessEnabled() async throws {
        let node = FakeTailnetNode(state: .running(me), peers: [:])
        let (store, _) = try makeStore()
        let local = FakeLocalListener()
        let states = StateLog()
        let server = makeFunnelServer(store: store, node: node, local: local)
        await server.setHandlers(state: { states.append($0) }, tokenUsage: {})
        await server.configure(.init(isEnabled: true, port: 4627, hostname: "mac-imcp"))
        try await waitUntil { node.disableFunnelCount == 1 }
        try await waitUntil {
            if case .running = states.last { return true }
            return false
        }

        XCTAssertEqual(node.funnelPorts, [])
        guard case .running(let endpoint) = states.last else { return XCTFail("Expected running") }
        XCTAssertEqual(endpoint.funnel, .off)
        await server.stop()
    }

    func testFunnelRequestsNeedATokenWhateverTheirAddress() async throws {
        let node = FakeTailnetNode(state: .running(me), peers: ["127.0.0.1": owner])
        let (store, secret) = try makeStore(publicAccess: true)
        let local = FakeLocalListener()
        let states = StateLog()
        let server = makeFunnelServer(store: store, node: node, local: local)
        await server.setHandlers(state: { states.append($0) }, tokenUsage: {})
        await server.configure(.init(isEnabled: true, port: 4627, hostname: "mac-imcp", funnelEnabled: true))
        try await waitUntil { node.funnelPorts == [54321] }
        try await waitUntil {
            if case .running(let endpoint) = states.last, case .active = endpoint.funnel { return true }
            return false
        }
        guard case .running(let endpoint) = states.last else { return XCTFail("Expected running") }
        XCTAssertEqual(endpoint.funnel, .active(url: "https://mac-imcp.example.ts.net/mcp"))

        // A good token works, and does not bind the token to a device.
        let accepted = await local.connect(sending: initializeRequest(secret: secret, host: "mac-imcp.example.ts.net"))
        XCTAssertTrue(accepted.hasPrefix("HTTP/1.1 200 OK\r\n"), accepted)
        XCTAssertNil(store.all.first?.boundDevice)

        // No token fails, even though the tailnet would trust a device at this address.
        let noToken = await local.connect(sending: initializeRequest(secret: "", host: "mac-imcp.example.ts.net"))
        XCTAssertTrue(noToken.hasPrefix("HTTP/1.1 401 Unauthorized\r\n"), noToken)
        XCTAssertTrue(noToken.contains("Connection: close"), noToken)
        let wrong = await local.connect(
            sending: initializeRequest(secret: AccessToken.makeSecret(), host: "mac-imcp.example.ts.net")
        )
        XCTAssertTrue(wrong.hasPrefix("HTTP/1.1 401 Unauthorized\r\n"), wrong)

        // Only the public name is accepted, without the tailnet port.
        for host in ["mac-imcp.example.ts.net:443", "mac-imcp.example.ts.net"] {
            let response = await local.connect(sending: initializeRequest(secret: secret, host: host))
            XCTAssertTrue(response.hasPrefix("HTTP/1.1 200 OK\r\n"), host)
        }
        for host in ["mac-imcp.example.ts.net:4627", "127.0.0.1", "100.64.0.1", "evil.example"] {
            let response = await local.connect(sending: initializeRequest(secret: secret, host: host))
            XCTAssertTrue(response.hasPrefix("HTTP/1.1 421 "), "\(host): \(response)")
        }
        let badOrigin = await local.connect(
            sending: initializeRequest(
                secret: secret,
                host: "mac-imcp.example.ts.net",
                origin: "http://mac-imcp.example.ts.net"
            )
        )
        XCTAssertTrue(badOrigin.hasPrefix("HTTP/1.1 403 Forbidden\r\n"), badOrigin)
        let goodOrigin = await local.connect(
            sending: initializeRequest(
                secret: secret,
                host: "mac-imcp.example.ts.net",
                origin: "https://mac-imcp.example.ts.net"
            )
        )
        XCTAssertTrue(goodOrigin.hasPrefix("HTTP/1.1 200 OK\r\n"), goodOrigin)

        await server.stop()
        // The node clears Funnel when it starts, and again when it stops,
        // so that it doesn't come back on the next start.
        XCTAssertEqual(node.disableFunnelCount, 2)
        XCTAssertEqual(local.shutdownCount, 1)
    }

    func testFunnelRejectsTokensBoundToTailnetDevices() async throws {
        let node = FakeTailnetNode(state: .running(me), peers: ["100.64.0.2": owner])
        let (store, secret) = try makeStore()
        let local = FakeLocalListener()
        let server = makeFunnelServer(store: store, node: node, local: local)
        await server.configure(.init(isEnabled: true, port: 4627, hostname: "mac-imcp", funnelEnabled: true))
        try await waitUntil { node.funnelPorts == [54321] }
        try await waitUntil { !node.listenedAddresses.isEmpty }

        // The first tailnet session binds the token to the iPad.
        let bound = try await node.connect(from: "100.64.0.2", sending: initializeRequest(secret: secret))
        XCTAssertTrue(bound.hasPrefix("HTTP/1.1 200 OK\r\n"), bound)
        XCTAssertNotNil(store.all.first?.boundDevice)

        try await waitUntil {
            await server.hasFunnelHost
        }
        let response = await local.connect(sending: initializeRequest(secret: secret, host: "mac-imcp.example.ts.net"))
        XCTAssertTrue(response.hasPrefix("HTTP/1.1 403 Forbidden\r\n"), response)
        await server.stop()
    }

    func testFunnelFailureLeavesTheTailnetServerRunning() async throws {
        let node = FakeTailnetNode(state: .running(me), peers: [:])
        node.funnelError = URLError(.userAuthenticationRequired)
        let (store, _) = try makeStore()
        let local = FakeLocalListener()
        let states = StateLog()
        let server = makeFunnelServer(store: store, node: node, local: local)
        await server.setHandlers(state: { states.append($0) }, tokenUsage: {})
        await server.configure(.init(isEnabled: true, port: 4627, hostname: "mac-imcp", funnelEnabled: true))
        try await waitUntil {
            if case .running(let endpoint) = states.last, case .failed = endpoint.funnel { return true }
            return false
        }
        XCTAssertEqual(node.listenedAddresses, ["100.64.0.1:4627"])
        XCTAssertEqual(local.shutdownCount, 1)
        await server.stop()
    }

    func testFunnelIsOnOnlyWhileTheTailnetPolicyAllowsIt() async throws {
        let node = FakeTailnetNode(state: .running(me), peers: [:])
        // Tailscale accepts the setting all the same, so only the status tells.
        node.funnelCapabilityGranted = false
        let (store, _) = try makeStore()
        let local = FakeLocalListener()
        let states = StateLog()
        let server = makeFunnelServer(store: store, node: node, local: local)
        await server.setHandlers(state: { states.append($0) }, tokenUsage: {})
        @Sendable func funnel() -> RemoteAccessServer.Funnel? {
            guard case .running(let endpoint) = states.last else { return nil }
            return endpoint.funnel
        }
        @Sendable func isRefused() -> Bool {
            if case .failed = funnel() { return true }
            return false
        }
        await server.configure(.init(isEnabled: true, port: 4627, hostname: "mac-imcp", funnelEnabled: true))
        try await waitUntil { isRefused() }
        XCTAssertEqual(node.funnelPorts, [])

        node.funnelCapabilityGranted = true
        await server.refreshStatusNow()
        XCTAssertEqual(funnel(), .active(url: "https://mac-imcp.example.ts.net/mcp"))

        let disabled = node.disableFunnelCount
        node.funnelCapabilityGranted = false
        await server.refreshStatusNow()
        XCTAssertTrue(isRefused())
        XCTAssertEqual(node.disableFunnelCount, disabled + 1)
        let hasFunnelHost = await server.hasFunnelHost
        XCTAssertFalse(hasFunnelHost)
        XCTAssertEqual(local.shutdownCount, 1)
        await server.stop()
    }

    func testLosingFunnelLeavesTheCloudflareTunnelAlone() async throws {
        let node = FakeTailnetNode(state: .running(me), peers: [:])
        let (store, _) = try makeStore()
        let local = FakeLocalListener()
        let funnelLocal = FakeLocalListener(port: 54322)
        let server = makeFunnelServer(store: store, node: node, local: local, funnelLocal: funnelLocal)
        // Each report makes the app start its tunnel again.
        let reports = LockedList<RemoteAccessServer.PublicLoopbackState>()
        await server.setPublicLoopbackHandler { reports.append($0) }
        let states = StateLog()
        await server.setHandlers(state: { states.append($0) }, tokenUsage: {})
        await server.configure(
            .init(
                isEnabled: true,
                port: 4627,
                hostname: "mac-imcp",
                funnelEnabled: true,
                cloudflareHostname: "imcp.amesvt.com"
            )
        )
        try await waitUntil {
            guard case .running(let endpoint) = states.last, case .active = endpoint.funnel else { return false }
            return true
        }
        let before = reports.all.count
        let disabled = node.disableFunnelCount

        node.funnelCapabilityGranted = false
        await server.refreshStatusNow()
        XCTAssertEqual(node.disableFunnelCount, disabled + 1)
        XCTAssertEqual(reports.all.count, before)
        XCTAssertEqual(local.shutdownCount, 0)
        XCTAssertEqual(funnelLocal.shutdownCount, 1)
        await server.stop()
    }

    func testFunnelBlocksRepeatedBadTokensButNotGoodOnes() async throws {
        let node = FakeTailnetNode(state: .running(me), peers: [:])
        let (store, secret) = try makeStore(publicAccess: true)
        let local = FakeLocalListener()
        let server = makeFunnelServer(store: store, node: node, local: local)
        await server.configure(.init(isEnabled: true, port: 4627, hostname: "mac-imcp", funnelEnabled: true))
        try await waitUntil { node.funnelPorts == [54321] }
        try await waitUntil { await server.hasFunnelHost }

        var statuses: [String] = []
        for _ in 0 ..< FailedAuthLimiter().maximumFailures + 2 {
            let response = await local.connect(
                sending: initializeRequest(secret: "imcp_bad", host: "mac-imcp.example.ts.net")
            )
            statuses.append(String(response.prefix(12)))
        }
        XCTAssertEqual(statuses.first, "HTTP/1.1 401")
        XCTAssertEqual(statuses.last, "HTTP/1.1 429")

        let good = await local.connect(sending: initializeRequest(secret: secret, host: "mac-imcp.example.ts.net"))
        XCTAssertTrue(good.hasPrefix("HTTP/1.1 200 OK\r\n"), good)
        await server.stop()
    }

    func testPublicUnauthorizedResponsePointsToTheResourceMetadata() async throws {
        let node = FakeTailnetNode(state: .running(me), peers: [:])
        let (store, _) = try makeStore()
        let local = FakeLocalListener()
        let server = makeFunnelServer(store: store, node: node, local: local)
        await server.configure(.init(isEnabled: true, port: 4627, hostname: "mac-imcp", funnelEnabled: true))
        try await waitUntil { await server.hasFunnelHost }

        let metadata = #"resource_metadata="https://mac-imcp.example.ts.net/.well-known/oauth-protected-resource""#
        let none = await local.connect(sending: rawRequest("POST", "/mcp", host: "mac-imcp.example.ts.net"))
        XCTAssertTrue(none.hasPrefix("HTTP/1.1 401 Unauthorized\r\n"), none)
        XCTAssertTrue(none.contains("WWW-Authenticate: Bearer realm=\"iMCP\", \(metadata)"), none)
        XCTAssertFalse(none.contains("invalid_token"), none)
        // A token that iMCP doesn't accept says so.
        let bad = await local.connect(
            sending: initializeRequest(secret: "imcpat_unknown", host: "mac-imcp.example.ts.net")
        )
        XCTAssertTrue(bad.contains(#"error="invalid_token""#), bad)
        XCTAssertTrue(bad.contains(metadata), bad)
        await server.stop()
    }

    func testOAuthPathsNeedNoTokenButFollowHostAndOriginRules() async throws {
        let node = FakeTailnetNode(state: .running(me), peers: [:])
        let (store, _) = try makeStore()
        let local = FakeLocalListener()
        let server = makeFunnelServer(store: store, node: node, local: local)
        await server.configure(.init(isEnabled: true, port: 4627, hostname: "mac-imcp", funnelEnabled: true))
        try await waitUntil { await server.hasFunnelHost }

        let host = "mac-imcp.example.ts.net"
        let metadata = await local.connect(
            sending: rawRequest("GET", "/.well-known/oauth-protected-resource", host: host)
        )
        XCTAssertTrue(metadata.hasPrefix("HTTP/1.1 200 OK\r\n"), metadata)
        XCTAssertTrue(metadata.contains("\"authorization_servers\":[\"https://\(host)\"]"), metadata)
        let issuer = await local.connect(
            sending: rawRequest("GET", "/.well-known/oauth-authorization-server", host: host)
        )
        XCTAssertTrue(issuer.contains("\"code_challenge_methods_supported\":[\"S256\"]"), issuer)

        for wrongHost in ["evil.example", "127.0.0.1", "mac-imcp.example.ts.net:4627"] {
            let response = await local.connect(
                sending: rawRequest("GET", "/.well-known/oauth-authorization-server", host: wrongHost)
            )
            XCTAssertTrue(response.hasPrefix("HTTP/1.1 421 "), "\(wrongHost): \(response)")
        }
        // The approval page refuses a page on another site. The token path serves browser-based clients, so it
        // answers them, with CORS headers and no credentials allowed.
        let crossSite = await local.connect(
            sending: rawRequest("GET", "/authorize", host: host, origin: "https://evil.example")
        )
        XCTAssertTrue(crossSite.hasPrefix("HTTP/1.1 403 Forbidden\r\n"), crossSite)
        let browserToken = await local.connect(
            sending: rawRequest(
                "POST",
                "/token",
                host: host,
                origin: "https://app.example",
                body: "grant_type=refresh_token&client_id=x&refresh_token=y"
            )
        )
        XCTAssertTrue(browserToken.hasPrefix("HTTP/1.1 400 Bad Request\r\n"), browserToken)
        XCTAssertTrue(browserToken.contains("Access-Control-Allow-Origin: *\r\n"), browserToken)
        XCTAssertFalse(browserToken.contains("Access-Control-Allow-Credentials"), browserToken)
        await server.stop()
    }

    func testOAuthAccessTokenReachesMCPUntilRevoked() async throws {
        let node = FakeTailnetNode(state: .running(me), peers: [:])
        let (store, _) = try makeStore()
        let local = FakeLocalListener()
        let authority = OAuthAuthority(storage: InMemoryOAuthGrantStorage())
        let server = makeFunnelServer(store: store, node: node, local: local, oauth: authority)
        await server.configure(.init(isEnabled: true, port: 4627, hostname: "mac-imcp", funnelEnabled: true))
        try await waitUntil { await server.hasFunnelHost }

        let host = "mac-imcp.example.ts.net"
        let client = try authority.register(name: "Claude", redirectURIs: ["https://claude.ai/cb"])
        let challenge = "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
        let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
        let pending = try XCTUnwrap(
            authority.beginPending(
                client: client,
                redirectURI: "https://claude.ai/cb",
                state: nil,
                challenge: challenge,
                resource: "https://\(host)/mcp"
            )
        )
        authority.setDecision(.approved(readOnly: true, code: pending.verificationCode), for: pending.id)
        let secret = authority.takePollSecret(forPending: pending.id)
        guard case .approved(_, _, let code) = authority.outcome(ofPending: pending.id, pollSecret: secret) else {
            return XCTFail("Expected approval")
        }
        let tokens = try authority.exchange(
            code: code,
            clientID: client.id,
            redirectURI: "https://claude.ai/cb",
            verifier: verifier,
            resource: "https://\(host)/mcp",
            host: host
        )

        let accepted = await local.connect(sending: initializeRequest(secret: tokens.accessToken, host: host))
        XCTAssertTrue(accepted.hasPrefix("HTTP/1.1 200 OK\r\n"), accepted)
        // A token for this endpoint doesn't open the tailnet listener, which only knows iMCP tokens.
        XCTAssertNil(store.token(secret: tokens.accessToken))

        try authority.revoke(id: try XCTUnwrap(authority.allGrants.first).id)
        let revoked = await local.connect(sending: initializeRequest(secret: tokens.accessToken, host: host))
        XCTAssertTrue(revoked.hasPrefix("HTTP/1.1 401 Unauthorized\r\n"), revoked)
        await server.stop()
    }

    func testAToolListFetchedFromOneMacIsKnownOnTheOther() async throws {
        let host = "mac-imcp.example.ts.net"
        let resource = "https://\(host)/mcp"
        let redirect = "https://claude.ai/cb"
        let authorityA = OAuthAuthority(storage: InMemoryOAuthGrantStorage())
        let authorityB = OAuthAuthority(storage: InMemoryOAuthGrantStorage())
        let client = try authorityA.register(name: "Claude", redirectURIs: [redirect])
        let pending = try XCTUnwrap(
            authorityA.beginPending(
                client: client,
                redirectURI: redirect,
                state: nil,
                challenge: "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM",
                resource: resource
            )
        )
        authorityA.setDecision(.approved(readOnly: true, code: pending.verificationCode), for: pending.id)
        let pollSecret = authorityA.takePollSecret(forPending: pending.id)
        guard case .approved(_, _, let code) = authorityA.outcome(ofPending: pending.id, pollSecret: pollSecret) else {
            return XCTFail("Expected approval")
        }
        let secret = try authorityA.exchange(
            code: code,
            clientID: client.id,
            redirectURI: redirect,
            verifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk",
            resource: resource,
            host: host
        ).accessToken
        let grantID = try XCTUnwrap(authorityA.allGrants.first).id

        let (store, _) = try makeStore()
        func start(_ authority: OAuthAuthority, offering digest: LockedBox<String>, known: String?) async throws
            -> RemoteAccessServer
        {
            let node = FakeTailnetNode(state: .running(me), peers: [:])
            let suite = "RemoteAccessTests.sharedToolList.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(TestDefaults.suite(named: suite))
            addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
            if let known {
                defaults.set([grantID.uuidString: known], forKey: RemoteAccessServer.fetchedToolListsKey)
            }
            let server = RemoteAccessServer(
                tokenStore: store,
                stateDirectory: URL(filePath: "/nonexistent/Tailscale"),
                makeNode: { _ in node },
                makeSessionServer: { _ in
                    let server = MCP.Server(
                        name: "test",
                        version: "1",
                        capabilities: .init(tools: .init(listChanged: true))
                    )
                    await server.setHandler(for: ListTools.self) { _, _ in ListTools.Result(tools: []) }
                    return server
                },
                toolListDigest: { _ in digest.value },
                toolListDefaults: defaults,
                sessionRecords: nil,
                makeLocalListener: { _ in FakeLocalListener() },
                oauth: authority
            )
            await server.configure(.init(isEnabled: true, port: 4627, hostname: "mac-imcp", funnelEnabled: true))
            try await waitUntil { await server.hasFunnelHost }
            return server
        }
        /// Starts a session, calls the method in it, and returns the whole reply.
        func call(_ method: String, on server: RemoteAccessServer) async throws -> String {
            var headers = [
                "Host": host,
                "Authorization": "Bearer \(secret)",
                "Accept": "application/json, text/event-stream",
                "Content-Type": "application/json",
                "MCP-Protocol-Version": "2025-11-25",
            ]
            var reply = ""
            for body in [
                #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}"#,
                #"{"jsonrpc":"2.0","id":2,"method":"\#(method)"}"#,
            ] {
                let message = HTTPRequestMessage(
                    method: "POST",
                    path: "/mcp",
                    headers: headers,
                    body: Data(body.utf8),
                    keepAlive: true
                )
                guard case .mcp(let response) = await server.respondPublic(to: message, on: .funnel) else {
                    throw CancellationError()
                }
                XCTAssertEqual(response.statusCode, 200)
                if let sessionID = response.headers[HTTPHeaderName.sessionID] {
                    headers[HTTPHeaderName.sessionID] = sessionID
                }
                reply = String(decoding: response.bodyData ?? Data(), as: UTF8.self)
                if case .stream(let stream) = response.body {
                    for try await chunk in stream { reply += String(decoding: chunk, as: UTF8.self) }
                }
            }
            return reply
        }
        let notice = "notifications/tools/list_changed"

        let macA = try await start(authorityA, offering: LockedBox("build-50"), known: nil)
        _ = try await call("tools/list", on: macA)
        XCTAssertEqual(authorityA.grant(id: grantID)?.toolListDigest, "build-50")

        // The other Mac last gave this app an older list.
        let offered = LockedBox("build-50")
        let macB = try await start(authorityB, offering: offered, known: "build-49")
        try authorityB.mergePeerSnapshot(authorityA.peerSnapshot(), publicResources: [resource])
        let outdated = await macB.outdatedToolLists()
        XCTAssertEqual(outdated, [])
        let quiet = try await call("ping", on: macB)
        XCTAssertFalse(quiet.contains(notice), quiet)

        // A Mac that offers another list still says so.
        offered.value = "build-51"
        let differing = await macB.outdatedToolLists()
        XCTAssertEqual(differing, [grantID])
        let told = try await call("ping", on: macB)
        XCTAssertTrue(told.contains(notice), told)
        await macA.stop()
        await macB.stop()
    }

    /// Gemini's first request after a new sign-in carries the session of the connection its owner removed,
    /// and it shows an error on a 404 instead of starting a new session.
    func testGeminiKeepsItsSessionIDAcrossSignInsAndOtherAppsDoNot() async throws {
        let node = FakeTailnetNode(state: .running(me), peers: [:])
        let (store, _) = try makeStore()
        let authority = OAuthAuthority(storage: InMemoryOAuthGrantStorage())
        let suite = "RemoteAccessTests.gemini.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(TestDefaults.suite(named: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let server = RemoteAccessServer(
            tokenStore: store,
            stateDirectory: URL(filePath: "/nonexistent/Tailscale"),
            makeNode: { _ in node },
            makeSessionServer: { _ in MCP.Server(name: "test", version: "1") },
            sessionRecords: RemoteSessionRecords(defaults: defaults),
            makeLocalListener: { _ in FakeLocalListener() },
            oauth: authority
        )
        await server.configure(.init(isEnabled: true, port: 4627, hostname: "mac-imcp", funnelEnabled: true))
        try await waitUntil { await server.hasFunnelHost }
        let host = "mac-imcp.example.ts.net"

        func signIn(_ client: OAuthClient, redirect: String) throws -> String {
            let pending = try XCTUnwrap(
                authority.beginPending(
                    client: client,
                    redirectURI: redirect,
                    state: nil,
                    challenge: "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM",
                    resource: "https://\(host)/mcp"
                )
            )
            authority.setDecision(.approved(readOnly: true, code: pending.verificationCode), for: pending.id)
            let secret = authority.takePollSecret(forPending: pending.id)
            guard case .approved(_, _, let code) = authority.outcome(ofPending: pending.id, pollSecret: secret) else {
                throw CancellationError()
            }
            return try authority.exchange(
                code: code,
                clientID: client.id,
                redirectURI: redirect,
                verifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk",
                resource: "https://\(host)/mcp",
                host: host
            ).accessToken
        }
        /// Pings in a session, or starts one when there is no ID.
        func send(secret: String, sessionID: String? = nil, initialize: Bool = false) async -> MCP.HTTPResponse? {
            var headers = [
                "Host": host,
                "Authorization": "Bearer \(secret)",
                "Accept": "application/json, text/event-stream",
                "Content-Type": "application/json",
                "MCP-Protocol-Version": "2025-11-25",
            ]
            if let sessionID { headers[HTTPHeaderName.sessionID] = sessionID }
            let body =
                sessionID == nil || initialize
                ? #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}"#
                : #"{"jsonrpc":"2.0","id":2,"method":"ping"}"#
            let message = HTTPRequestMessage(
                method: "POST",
                path: "/mcp",
                headers: headers,
                body: Data(body.utf8),
                keepAlive: true
            )
            guard case .mcp(let response) = await server.respondPublic(to: message, on: .funnel) else { return nil }
            return response
        }

        let geminiURI = "https://oauth-redirect.googleusercontent.com/r/gemini"
        let gemini = try authority.register(name: "Google", redirectURIs: [geminiURI])
        let first = try signIn(gemini, redirect: geminiURI)
        let started = await send(secret: first)
        let sessionID = try XCTUnwrap(started?.headers[HTTPHeaderName.sessionID])

        // Signing in again replaces the grant.
        let second = try signIn(gemini, redirect: geminiURI)
        let replaced = await send(secret: second, sessionID: sessionID)
        XCTAssertEqual(replaced?.statusCode, 200)

        // Removing the connection ends its sessions, and Gemini then registers as a new app.
        let grant = try XCTUnwrap(authority.allGrants.first)
        try authority.revoke(id: grant.id)
        await server.closeSessions(forToken: grant.id)
        let registeredAgain = try authority.register(name: "Google", redirectURIs: [geminiURI])
        let third = try signIn(registeredAgain, redirect: geminiURI)
        let removed = await send(secret: third, sessionID: sessionID)
        XCTAssertEqual(removed?.statusCode, 200)
        XCTAssertEqual(removed?.headers[HTTPHeaderName.sessionID], sessionID)

        // An initialize request starts a new session, even with the ID of one that is gone.
        let oldSession = UUID().uuidString
        let restarted = await send(secret: third, sessionID: oldSession, initialize: true)
        XCTAssertEqual(restarted?.statusCode, 200)
        XCTAssertNotEqual(restarted?.headers[HTTPHeaderName.sessionID], oldSession)

        // Another app is told to start a new session, and nobody can take over a session in use.
        let claude = try authority.register(name: "Claude", redirectURIs: ["https://claude.ai/cb"])
        let other = try signIn(claude, redirect: "https://claude.ai/cb")
        let unknown = await send(secret: other, sessionID: UUID().uuidString)
        XCTAssertEqual(unknown?.statusCode, 404)
        let claudeStarted = await send(secret: other)
        let claudeSession = try XCTUnwrap(claudeStarted?.headers[HTTPHeaderName.sessionID])
        let stolen = await send(secret: third, sessionID: claudeSession)
        XCTAssertEqual(stolen?.statusCode, 404)
        await server.stop()
    }

    private func publicRequest(
        path: String = "/mcp",
        host: String,
        authorization: String? = nil,
        extra: [String] = []
    ) -> Data {
        var head = ["GET \(path) HTTP/1.1", "Host: \(host)", "Content-Length: 0"]
        if let authorization { head.append("Authorization: \(authorization)") }
        head += extra
        return Data((head.joined(separator: "\r\n") + "\r\n\r\n").utf8)
    }

    // MARK: Failover public routes

    private func publicMessage(_ path: String, host: String, method: String = "GET") -> HTTPRequestMessage {
        HTTPRequestMessage(method: method, path: path, headers: ["Host": host], body: Data(), keepAlive: false)
    }

    func testIconPathsNeedAServedHostButNoToken() async throws {
        let node = FakeTailnetNode(state: .running(me), peers: [:])
        let (store, _) = try makeStore()
        let local = FakeLocalListener()
        let server = makeFunnelServer(store: store, node: node, local: local)
        await server.configure(
            .init(
                isEnabled: false,
                port: 4627,
                hostname: "mac-imcp",
                funnelEnabled: false,
                cloudflareHostname: "imcp.amesvt.com",
                cloudflareAliasHostnames: ["old.amesvt.com"]
            )
        )
        try await waitUntil { await server.publicHosts.count == 2 }

        for path in ["/favicon.ico", "/"] {
            let wrong = await server.respondPublic(to: publicMessage(path, host: "evil.example.com"))
            XCTAssertEqual(wrong.statusCode, 421, path)
        }
        // On the alias host the icon path is answered without a token. The icon files belong to the app bundle,
        // so under test it may be missing: 404 or 200, never the 401 challenge.
        let icon = await server.respondPublic(to: publicMessage("/favicon.ico", host: "old.amesvt.com"))
        XCTAssertTrue([200, 404].contains(icon.statusCode), "\(icon.statusCode)")
        let home = await server.respondPublic(to: publicMessage("/", host: "old.amesvt.com"))
        XCTAssertEqual(home.statusCode, 200)
        // A paragraph's web link takes no token either, but only a served host's own page may ask.
        let link = "/p/\(UUID().uuidString)"
        let elsewhere = await server.respondPublic(to: publicMessage(link, host: "evil.example.com", method: "POST"))
        XCTAssertEqual(elsewhere.statusCode, 421)
        let crossSite = await server.respondPublic(
            to: HTTPRequestMessage(
                method: "POST",
                path: link,
                headers: ["Host": "old.amesvt.com", "Origin": "https://evil.example.com"],
                body: Data(),
                keepAlive: false
            )
        )
        XCTAssertEqual(crossSite.statusCode, 403)
        var codes: Set<Int> = []
        for _ in 0 ..< 31 {
            codes.insert(
                await server.respondPublic(to: publicMessage(link, host: "old.amesvt.com", method: "POST")).statusCode
            )
        }
        XCTAssertEqual(codes, [404, 429])
        // The old Mac-to-Mac peer path is gone: it gets the token challenge like any other path.
        let peer = await server.respondPublic(
            to: publicMessage("/.well-known/imcp-peer/status", host: "old.amesvt.com")
        )
        XCTAssertEqual(peer.statusCode, 401)
        await server.stop()
    }

    func testBrowserClientsMayCallOnlyTheOAuthDiscoveryRegistrationAndTokenPaths() async throws {
        let node = FakeTailnetNode(state: .running(me), peers: [:])
        let (store, _) = try makeStore()
        let local = FakeLocalListener()
        let server = makeFunnelServer(store: store, node: node, local: local)
        await server.configure(
            .init(
                isEnabled: false,
                port: 4627,
                hostname: "mac-imcp",
                funnelEnabled: false,
                cloudflareHostname: "imcp.amesvt.com"
            )
        )
        try await waitUntil { await server.publicHosts.count == 1 }
        let host = "imcp.amesvt.com"
        func message(_ method: String, _ path: String, origin: String, extra: [String: String] = [:])
            -> HTTPRequestMessage
        {
            HTTPRequestMessage(
                method: method,
                path: path,
                headers: ["Host": host, "Origin": origin].merging(extra) { $1 },
                body: Data(),
                keepAlive: false
            )
        }
        func allowOrigin(_ response: ServedResponse) -> String? {
            switch response {
            case .raw(_, let headers, _): headers["Access-Control-Allow-Origin"]
            case .mcp(let response): response.headers["Access-Control-Allow-Origin"]
            }
        }
        let page = "https://app.example"

        // A page on another site gets a preflight answer and the discovery document.
        let preflight = await server.respondPublic(
            to: message(
                "OPTIONS",
                "/register",
                origin: page,
                extra: ["Access-Control-Request-Method": "POST", "Access-Control-Request-Headers": "content-type"]
            )
        )
        XCTAssertEqual(preflight.statusCode, 200)
        XCTAssertEqual(allowOrigin(preflight), "*")
        let discovery = await server.respondPublic(
            to: message("GET", "/.well-known/oauth-authorization-server", origin: page)
        )
        XCTAssertEqual(discovery.statusCode, 200)
        XCTAssertEqual(allowOrigin(discovery), "*")

        // The Host is still checked on those paths.
        var wrongHost = message("OPTIONS", "/token", origin: page, extra: ["Access-Control-Request-Method": "POST"])
        wrongHost.headers["Host"] = "evil.example.com"
        let misdirected = await server.respondPublic(to: wrongHost)
        XCTAssertEqual(misdirected.statusCode, 421)
        XCTAssertNil(allowOrigin(misdirected))

        // Everything else keeps the origin check: the approval page and the MCP endpoint refuse a foreign page.
        let authorize = await server.respondPublic(to: message("GET", "/authorize", origin: page))
        XCTAssertEqual(authorize.statusCode, 403)
        XCTAssertNil(allowOrigin(authorize))
        // The MCP endpoint wants a token first, and never answers a preflight or names an origin.
        for method in ["POST", "OPTIONS", "GET"] {
            let response = await server.respondPublic(
                to: message(method, "/mcp", origin: page, extra: ["Access-Control-Request-Method": "POST"])
            )
            XCTAssertTrue([401, 403].contains(response.statusCode), "\(method) /mcp: \(response.statusCode)")
            XCTAssertNil(allowOrigin(response), "\(method) /mcp")
        }
        await server.stop()
    }

    func testAnonymousRequestsKeepTheChallengeAndOnlyBadTokensAreCounted() async throws {
        let node = FakeTailnetNode(state: .running(me), peers: [:])
        let (store, _) = try makeStore()
        let local = FakeLocalListener()
        let server = makeFunnelServer(store: store, node: node, local: local)
        await server.configure(.init(isEnabled: true, port: 4627, hostname: "mac-imcp", funnelEnabled: true))
        try await waitUntil { await server.hasFunnelHost }
        let host = "mac-imcp.example.ts.net"

        // More anonymous requests than the failure limit still get the 401 challenge, never a 429.
        for _ in 0 ..< FailedAuthLimiter().maximumFailures + 5 {
            let response = await local.connect(sending: publicRequest(host: host))
            XCTAssertTrue(response.hasPrefix("HTTP/1.1 401 "), response)
            XCTAssertTrue(response.contains("resource_metadata="), response)
        }
        // Presented but invalid tokens do count.
        var lastWasLimited = false
        for _ in 0 ..< FailedAuthLimiter().maximumFailures + 2 {
            let response = await local.connect(sending: publicRequest(host: host, authorization: "Bearer nope"))
            lastWasLimited = response.hasPrefix("HTTP/1.1 429 ")
        }
        XCTAssertTrue(lastWasLimited)
        // While blocked, an anonymous request still discovers the metadata.
        let anonymous = await local.connect(sending: publicRequest(host: host))
        XCTAssertTrue(anonymous.hasPrefix("HTTP/1.1 401 "), anonymous)
        await server.stop()
    }

    func testPlainHTTPThroughCloudflareIsRefusedEvenWithAGoodToken() async throws {
        let (store, secret) = try makeStore(publicAccess: true)
        let local = FakeLocalListener()
        let node = FakeTailnetNode(state: .running(me), peers: [:])
        let server = makeFunnelServer(store: store, node: node, local: local)
        let host = "imcp.amesvt.com"
        await server.configure(
            .init(isEnabled: false, port: 4627, hostname: "mac-imcp", cloudflareHostname: host)
        )
        try await waitUntil { await server.publicLoopbackPort == 54321 }
        func send(_ method: String, _ path: String, scheme: String, token: String? = nil) async -> ServedResponse {
            let body =
                #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}"#
            var headers = ["Host": host, "X-Forwarded-Proto": scheme, "Accept": "application/json, text/event-stream"]
            headers["Content-Type"] = "application/json"
            headers["Authorization"] = token.map { "Bearer \($0)" }
            return await server.respondPublic(
                to: HTTPRequestMessage(
                    method: method,
                    path: path,
                    query: method == "GET" ? "a=1" : "",
                    headers: headers,
                    body: method == "POST" ? Data(body.utf8) : Data(),
                    keepAlive: false
                )
            )
        }
        func isRefused(_ response: ServedResponse) -> Bool {
            guard case .mcp(let answer) = response else { return false }
            return answer.statusCode == 403 && answer.headers[HTTPHeaderName.sessionID] == nil
        }

        let plain = await send("POST", "/mcp", scheme: "http", token: secret)
        XCTAssertTrue(isRefused(plain))
        let refresh = await send("POST", "/token", scheme: "http")
        XCTAssertTrue(isRefused(refresh))
        let listening = await send("GET", "/mcp", scheme: "http", token: secret)
        XCTAssertTrue(isRefused(listening))
        guard case .raw(308, let headers, _) = await send("GET", "/authorize", scheme: "http") else {
            return XCTFail("A page visit should be sent to HTTPS.")
        }
        XCTAssertEqual(headers["Location"], "https://\(host)/authorize?a=1")
        let encrypted = await send("POST", "/mcp", scheme: "https", token: secret)
        XCTAssertEqual(encrypted.statusCode, 200)
        await server.stop()
    }

    func testBadTokensAreCountedPerCloudflareSender() async throws {
        let node = FakeTailnetNode(state: .running(me), peers: [:])
        let (store, _) = try makeStore()
        let local = FakeLocalListener()
        let server = makeFunnelServer(store: store, node: node, local: local)
        await server.configure(
            .init(
                isEnabled: false,
                port: 4627,
                hostname: "mac-imcp",
                funnelEnabled: false,
                cloudflareHostname: "imcp.amesvt.com"
            )
        )
        try await waitUntil { await server.publicLoopbackPort == 54321 }
        let host = "imcp.amesvt.com"
        func send(_ ip: String) async -> Bool {
            let response = await local.connect(
                sending: publicRequest(host: host, authorization: "Bearer nope", extra: ["CF-Connecting-IP: \(ip)"])
            )
            return response.hasPrefix("HTTP/1.1 429 ")
        }
        var blocked = false
        for _ in 0 ..< FailedAuthLimiter().maximumFailures + 2 { blocked = await send("203.0.113.9") }
        XCTAssertTrue(blocked)
        // Another sender isn't affected.
        let other = await send("198.51.100.7")
        XCTAssertFalse(other)
        // An IPv6 sender counts as its /64.
        let first = await server.senderAddress(
            of: HTTPRequestMessage(
                method: "GET",
                path: "/",
                headers: ["CF-Connecting-IP": "2001:db8:1:2::1"],
                body: Data(),
                keepAlive: true
            ),
            on: .cloudflare
        )
        let second = await server.senderAddress(
            of: HTTPRequestMessage(
                method: "GET",
                path: "/",
                headers: ["CF-Connecting-IP": "2001:db8:1:2:ffff::2"],
                body: Data(),
                keepAlive: true
            ),
            on: .cloudflare
        )
        XCTAssertFalse(first.isEmpty)
        XCTAssertEqual(first, second)
        let junk = await server.senderAddress(
            of: HTTPRequestMessage(
                method: "GET",
                path: "/",
                headers: ["CF-Connecting-IP": "not an address"],
                body: Data(),
                keepAlive: true
            ),
            on: .cloudflare
        )
        XCTAssertEqual(junk, "")
        await server.stop()
    }

    func testAHostThatIsNotServedIsRefusedBeforeTheTokenCheck() async throws {
        let (store, secret) = try makeStore(publicAccess: true)
        let local = FakeLocalListener()
        let server = makeFunnelServer(
            store: store,
            node: FakeTailnetNode(state: .running(me), peers: [:]),
            local: local
        )
        await server.setMobileHandlers(tcp: nil) { wire, _ in await wire.close() }
        let shared = "imcp.amesvt.com"
        await server.configure(.init(isEnabled: false, port: 4627, hostname: "mac-imcp", cloudflareHostname: shared))
        try await waitUntil { await server.publicLoopbackPort == 54321 }

        // The tunnel also leads this Mac's own hub address here, but only the hub uses that name.
        func requests(host: String) -> [(name: String, request: Data, served: String)] {
            [
                ("token", initializeRequest(secret: secret, host: host), "200"),
                ("no token", publicRequest(host: host), "401"),
                ("bad token", publicRequest(host: host, authorization: "Bearer nope"), "401"),
                ("authorize", rawRequest("GET", "/authorize", host: host), "400"),
                ("sign-in renewal", rawRequest("POST", "/token", host: host), "400"),
                ("metadata", rawRequest("GET", "/.well-known/oauth-protected-resource", host: host), "200"),
                ("phone", upgradeRequest(host: host), "101"),
            ]
        }
        for (name, request, served) in requests(host: shared) {
            let response = await local.connect(sending: request)
            XCTAssertTrue(response.hasPrefix("HTTP/1.1 \(served) "), "\(name): \(response)")
        }
        for (name, request, _) in requests(host: "mac-a.imcp.dev") {
            let response = await local.connect(sending: request)
            XCTAssertTrue(response.hasPrefix("HTTP/1.1 421 "), "\(name): \(response)")
            XCTAssertFalse(response.contains("WWW-Authenticate"), "\(name): \(response)")
        }
        await server.stop()
    }

    // MARK: Two public routes

    private static let funnelHost = "mac-imcp.example.ts.net"
    private static let cloudflareHost = "imcp.amesvt.com"

    private func bothRoutes(funnel: Bool = true, cloudflare: Bool = true) -> RemoteAccessServer.Configuration {
        .init(
            isEnabled: true,
            port: 4627,
            hostname: "mac-imcp",
            funnelEnabled: funnel,
            cloudflareHostname: cloudflare ? Self.cloudflareHost : nil
        )
    }

    /// A server with Cloudflare and Funnel on, and the listener of each.
    private func startBothRoutes(
        store: AccessTokenStore
    ) async throws -> (server: RemoteAccessServer, cloudflare: FakeLocalListener, funnel: FakeLocalListener) {
        let node = FakeTailnetNode(state: .running(me), peers: [:])
        let cloudflare = FakeLocalListener()
        let funnel = FakeLocalListener(port: 54322)
        let server = makeFunnelServer(store: store, node: node, local: cloudflare, funnelLocal: funnel)
        await server.setMobileHandlers(tcp: nil) { wire, _ in _ = try? await wire.receiveFrame() }
        await server.configure(bothRoutes())
        try await waitUntil { await server.publicHosts.count == 2 }
        XCTAssertEqual(node.funnelPorts, [54322])
        let cloudflarePort = await server.publicLoopbackPort
        XCTAssertEqual(cloudflarePort, 54321)
        return (server, cloudflare, funnel)
    }

    func testEachPublicRouteServesOnlyItsOwnHost() async throws {
        let (store, secret) = try makeStore(publicAccess: true)
        let (server, cloudflare, funnel) = try await startBothRoutes(store: store)
        for (listener, host, status) in [
            (cloudflare, Self.cloudflareHost, "200"), (cloudflare, Self.funnelHost, "421"),
            (funnel, Self.funnelHost, "200"), (funnel, Self.cloudflareHost, "421"),
        ] {
            let response = await listener.connect(sending: initializeRequest(secret: secret, host: host))
            XCTAssertTrue(response.hasPrefix("HTTP/1.1 \(status) "), "\(host) on \(listener.port): \(response)")
        }
        await server.stop()
        XCTAssertEqual(cloudflare.shutdownCount, 1)
        XCTAssertEqual(funnel.shutdownCount, 1)
    }

    func testBadTokensThroughFunnelAreCountedTogetherAndApartFromCloudflare() async throws {
        let (store, _) = try makeStore()
        let (server, cloudflare, funnel) = try await startBothRoutes(store: store)
        func isLimited(_ listener: FakeLocalListener, host: String, sender: String?) async -> Bool {
            let response = await listener.connect(
                sending: publicRequest(
                    host: host,
                    authorization: "Bearer nope",
                    extra: sender.map { ["CF-Connecting-IP: \($0)"] } ?? []
                )
            )
            return response.hasPrefix("HTTP/1.1 429 ")
        }
        // Funnel doesn't say who sent a request, so an address in a header doesn't start another count.
        var limited = false
        for number in 0 ..< FailedAuthLimiter().maximumFailures + 1 {
            limited = await isLimited(funnel, host: Self.funnelHost, sender: "203.0.113.\(number)")
        }
        XCTAssertTrue(limited)
        let unnamed = await isLimited(cloudflare, host: Self.cloudflareHost, sender: nil)
        XCTAssertFalse(unnamed)

        // Cloudflare's senders keep their own counts while Funnel is on.
        for _ in 0 ..< FailedAuthLimiter().maximumFailures + 1 {
            limited = await isLimited(cloudflare, host: Self.cloudflareHost, sender: "203.0.113.9")
        }
        XCTAssertTrue(limited)
        let other = await isLimited(cloudflare, host: Self.cloudflareHost, sender: "198.51.100.7")
        XCTAssertFalse(other)
        await server.stop()
    }

    func testOpenFunnelConnectionsTakeNoPlaceFromCloudflare() async throws {
        let (store, _) = try makeStore()
        let (server, cloudflare, funnel) = try await startBothRoutes(store: store)
        let all = FunnelPolicy.maximumConnections + FunnelPolicy.maximumRefusedConnections
        for _ in 0 ..< all { funnel.yield(TrickleConnection(trickles: false)) }
        try await waitUntil { await server.openPublicConnectionCount == all }

        let discovery = await cloudflare.connect(
            sending: rawRequest("GET", "/.well-known/oauth-protected-resource", host: Self.cloudflareHost)
        )
        XCTAssertTrue(discovery.hasPrefix("HTTP/1.1 200 OK\r\n"), discovery)
        await server.stop()
    }

    func testPhonesConnectingThroughFunnelDoNotEndOneThroughCloudflare() async throws {
        let (store, _) = try makeStore()
        let (server, cloudflare, funnel) = try await startBothRoutes(store: store)
        let phone = open(upgradeRequest(host: Self.cloudflareHost), on: cloudflare)
        try await waitUntil { phone.output.hasPrefix("HTTP/1.1 101 ") }
        for _ in 0 ... FunnelPolicy.maximumUnfinishedHandshakes {
            let silent = open(upgradeRequest(host: Self.funnelHost), on: funnel)
            try await waitUntil { silent.output.hasPrefix("HTTP/1.1 101 ") }
        }
        // Funnel ended its own oldest one.
        try await waitUntil {
            await server.openPublicConnectionCount == FunnelPolicy.maximumUnfinishedHandshakes + 1
        }
        XCTAssertFalse(phone.isClosed)
        await server.stop()
    }

    func testTurningOffOnePublicRouteLeavesTheOther() async throws {
        let (store, secret) = try makeStore(publicAccess: true)
        for keepsCloudflare in [true, false] {
            let (server, cloudflare, funnel) = try await startBothRoutes(store: store)
            await server.configure(bothRoutes(funnel: !keepsCloudflare, cloudflare: keepsCloudflare))
            let (kept, ended) = keepsCloudflare ? (cloudflare, funnel) : (funnel, cloudflare)
            XCTAssertEqual(ended.shutdownCount, 1)
            XCTAssertEqual(kept.shutdownCount, 0)
            let host = keepsCloudflare ? Self.cloudflareHost : Self.funnelHost
            let response = await kept.connect(sending: initializeRequest(secret: secret, host: host))
            XCTAssertTrue(response.hasPrefix("HTTP/1.1 200 OK\r\n"), response)
            await server.stop()
        }
    }

    func testOnlyTheCloudflareListenerAsksForTheSavedPort() throws {
        let suite = "RemoteAccessTests.port.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(TestDefaults.suite(named: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        defaults.set(55123, forKey: "cloudflareLoopbackPort")
        XCTAssertEqual(PublicRoute.cloudflare.preferredPort(defaults: defaults), 55123)
        XCTAssertNil(PublicRoute.funnel.preferredPort(defaults: defaults))
    }

    func testAListenerThatStartsAfterCloudflareIsOffIsClosed() async throws {
        let (store, _) = try makeStore()
        let local = FakeLocalListener()
        let isStarting = LockedBox(false)
        let mayFinish = LockedBox(false)
        let server = RemoteAccessServer(
            tokenStore: store,
            stateDirectory: URL(filePath: "/nonexistent/Tailscale"),
            makeNode: { _ in throw CancellationError() },
            makeSessionServer: { _ in nil },
            makeLocalListener: { _ in
                isStarting.value = true
                while !mayFinish.value { try await Task.sleep(for: .milliseconds(5)) }
                return local
            },
            oauth: OAuthAuthority(storage: InMemoryOAuthGrantStorage())
        )
        let reports = LockedList<RemoteAccessServer.PublicLoopbackState>()
        await server.setPublicLoopbackHandler { reports.append($0) }
        let starting = Task {
            await server.configure(
                .init(isEnabled: false, port: 4627, hostname: "mac-imcp", cloudflareHostname: "imcp.amesvt.com")
            )
        }
        try await waitUntil { isStarting.value }
        await server.stop()
        mayFinish.value = true
        await starting.value

        XCTAssertEqual(local.shutdownCount, 1)
        let port = await server.publicLoopbackPort
        XCTAssertNil(port)
        XCTAssertEqual(reports.all, [.stopped])
    }

    func testReservedSlotsGoToRequestsThatCarryAToken() async throws {
        XCTAssertFalse(FunnelPolicy.usesReservedSlot(openConnections: 0))
        let firstReserved = FunnelPolicy.maximumConnections - FunnelPolicy.reservedConnections
        XCTAssertFalse(FunnelPolicy.usesReservedSlot(openConnections: firstReserved - 1))
        XCTAssertTrue(FunnelPolicy.usesReservedSlot(openConnections: firstReserved))
        XCTAssertGreaterThan(FunnelPolicy.reservedConnections, 0)
        XCTAssertLessThan(FunnelPolicy.reservedConnections, FunnelPolicy.maximumConnections)

        let node = FakeTailnetNode(state: .running(me), peers: [:])
        let (store, secret) = try makeStore(publicAccess: true)
        let local = FakeLocalListener()
        let server = makeFunnelServer(store: store, node: node, local: local)
        await server.configure(.init(isEnabled: true, port: 4627, hostname: "mac-imcp", funnelEnabled: true))
        try await waitUntil { await server.hasFunnelHost }
        let host = "mac-imcp.example.ts.net"

        // Anonymous connections that send nothing fill every slot that isn't reserved.
        for _ in 0 ..< firstReserved { local.yield(TrickleConnection(trickles: false)) }
        try await waitUntil { await server.openPublicConnectionCount == firstReserved }

        // A request without a token is turned away at once, and says when to come back.
        let anonymous = await local.connect(sending: publicRequest(host: host))
        XCTAssertTrue(anonymous.hasPrefix("HTTP/1.1 503 "), anonymous)
        XCTAssertTrue(anonymous.contains("Retry-After: 5"), anonymous)
        XCTAssertTrue(anonymous.contains("Connection: close"), anonymous)
        let discovery = await local.connect(
            sending: rawRequest("GET", "/.well-known/oauth-protected-resource", host: host)
        )
        XCTAssertTrue(discovery.hasPrefix("HTTP/1.1 503 "), discovery)
        // A token request renews a sign-in without a bearer token, so it still reaches the token endpoint.
        let renewal = await local.connect(
            sending: rawRequest("POST", "/token", host: host)
        )
        XCTAssertFalse(renewal.hasPrefix("HTTP/1.1 503 "), renewal)
        XCTAssertFalse(
            FunnelPolicy.mayUseReservedSlot(method: "GET", path: "/token", authorization: nil)
        )
        // A request with a token is served from the reserved slot.
        let served = await local.connect(sending: initializeRequest(secret: secret, host: host))
        XCTAssertTrue(served.hasPrefix("HTTP/1.1 200 OK\r\n"), served)
        // A wrong token still reaches the check and gets the challenge, in the time of one request.
        let wrong = await local.connect(
            sending: initializeRequest(secret: AccessToken.makeSecret(), host: host)
        )
        XCTAssertTrue(wrong.hasPrefix("HTTP/1.1 401 Unauthorized\r\n"), wrong)

        // With every slot taken, a request still gets an answer: a closed connection looks like a Mac that is off.
        for _ in 0 ..< FunnelPolicy.reservedConnections { local.yield(TrickleConnection(trickles: false)) }
        let full = await local.connect(sending: initializeRequest(secret: secret, host: host))
        XCTAssertTrue(full.hasPrefix("HTTP/1.1 503 "), full)
        XCTAssertTrue(full.contains("Retry-After: 5"), full)
        await server.stop()
    }

    private func upgradeRequest(host: String) -> Data {
        Data(
            [
                "GET \(MobileLink.mobileWebSocketPath) HTTP/1.1", "Host: \(host)", "Connection: Upgrade",
                "Upgrade: websocket", "Sec-WebSocket-Version: 13", "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==",
                "", "",
            ].joined(separator: "\r\n").utf8
        )
    }

    /// Opens a connection to the public listener and sends a request on it.
    private func open(_ request: Data, on local: FakeLocalListener) -> OpenTailnetConnection {
        let connection = OpenTailnetConnection(remoteAddress: "127.0.0.1")
        local.yield(connection)
        connection.write(request)
        return connection
    }

    func testStreamsOfSignedInAppsLeaveRoomForThePhoneAndOtherRequests() async throws {
        let (store, secret) = try makeStore(publicAccess: true)
        let local = FakeLocalListener()
        let server = makeFunnelServer(
            store: store,
            node: FakeTailnetNode(state: .running(me), peers: [:]),
            local: local
        )
        await server.setMobileHandlers(tcp: nil) { wire, _ in _ = try? await wire.receiveFrame() }
        await server.configure(.init(isEnabled: true, port: 4627, hostname: "mac-imcp", funnelEnabled: true))
        try await waitUntil { await server.hasFunnelHost }
        let host = "mac-imcp.example.ts.net"

        var streams: [OpenTailnetConnection] = []
        for _ in 0 ..< FunnelPolicy.maximumConnections {
            let started = await local.connect(sending: initializeRequest(secret: secret, host: host))
            let sessionID = try XCTUnwrap(Self.sessionID(in: started))
            let head = [
                "GET /mcp HTTP/1.1", "Host: \(host)", "Authorization: Bearer \(secret)", "Accept: text/event-stream",
                "MCP-Protocol-Version: 2025-11-25", "Mcp-Session-Id: \(sessionID)", "", "",
            ]
            let stream = open(Data(head.joined(separator: "\r\n").utf8), on: local)
            try await waitUntil { stream.output.hasPrefix("HTTP/1.1 200 OK\r\n") }
            streams.append(stream)
        }
        let served = await local.connect(sending: initializeRequest(secret: secret, host: host))
        XCTAssertTrue(served.hasPrefix("HTTP/1.1 200 OK\r\n"), served)
        let phone = open(upgradeRequest(host: host), on: local)
        try await waitUntil { phone.output.hasPrefix("HTTP/1.1 101 ") }
        XCTAssertTrue(streams.allSatisfy { !$0.isClosed })
        await server.stop()
    }

    func testAGoodTokenOnAConnectionDoesNotVouchForItsNextRequest() async throws {
        let (store, secret) = try makeStore(publicAccess: true)
        let local = FakeLocalListener()
        let server = makeFunnelServer(
            store: store,
            node: FakeTailnetNode(state: .running(me), peers: [:]),
            local: local
        )
        await server.configure(.init(isEnabled: true, port: 4627, hostname: "mac-imcp", funnelEnabled: true))
        try await waitUntil { await server.hasFunnelHost }
        let host = "mac-imcp.example.ts.net"

        // Cloudflare sends the requests of several senders over one connection.
        let shared = open(initializeRequest(secret: secret, host: host), on: local)
        try await waitUntil { shared.output.hasSuffix("0\r\n\r\n") }
        let unreserved = FunnelPolicy.maximumConnections - FunnelPolicy.reservedConnections
        for _ in 0 ..< unreserved { local.yield(TrickleConnection(trickles: false)) }
        try await waitUntil { await server.openPublicConnectionCount == unreserved + 1 }
        shared.write(rawRequest("GET", "/.well-known/oauth-protected-resource", host: host))
        try await waitUntil { shared.isClosed }
        XCTAssertTrue(shared.output.contains("HTTP/1.1 503 "), shared.output)
        await server.stop()
    }

    func testPhonesThatNeverFinishTheirHandshakeDoNotKeepOthersOut() async throws {
        let (store, _) = try makeStore(publicAccess: true)
        let local = FakeLocalListener()
        let server = makeFunnelServer(
            store: store,
            node: FakeTailnetNode(state: .running(me), peers: [:]),
            local: local
        )
        let isPaired = LockedBox(false)
        let authenticated = LockedList<Bool>()
        await server.setMobileHandlers(tcp: nil) { wire, _ in
            if isPaired.value {
                await wire.peerAuthenticated()
                authenticated.append(true)
            }
            _ = try? await wire.receiveFrame()
            await wire.close()
        }
        await server.configure(.init(isEnabled: true, port: 4627, hostname: "mac-imcp", funnelEnabled: true))
        try await waitUntil { await server.hasFunnelHost }
        let host = "mac-imcp.example.ts.net"

        func openSilentPhones() async throws {
            for _ in 0 ..< FunnelPolicy.maximumConnections {
                let silent = open(upgradeRequest(host: host), on: local)
                try await waitUntil { silent.output.hasPrefix("HTTP/1.1 101 ") }
            }
        }
        try await openSilentPhones()
        let discovery = await local.connect(
            sending: rawRequest("GET", "/.well-known/oauth-protected-resource", host: host)
        )
        XCTAssertTrue(discovery.hasPrefix("HTTP/1.1 200 OK\r\n"), discovery)
        try await waitUntil { await server.openPublicConnectionCount == FunnelPolicy.maximumUnfinishedHandshakes }

        // A paired phone connects, and stays connected when more silent ones come.
        isPaired.value = true
        let phone = open(upgradeRequest(host: host), on: local)
        try await waitUntil { !authenticated.all.isEmpty }
        isPaired.value = false
        try await openSilentPhones()
        XCTAssertFalse(phone.isClosed)
        await server.stop()
    }

    func testOnlyAuthenticatedPublicConnectionsKeepAlive() async throws {
        let node = FakeTailnetNode(state: .running(me), peers: [:])
        let (store, secret) = try makeStore(publicAccess: true)
        let local = FakeLocalListener()
        let server = makeFunnelServer(store: store, node: node, local: local)
        await server.configure(.init(isEnabled: true, port: 4627, hostname: "mac-imcp", funnelEnabled: true))
        try await waitUntil { await server.hasFunnelHost }
        let host = "mac-imcp.example.ts.net"

        let metadata = await local.connect(
            sending: rawRequest("GET", "/.well-known/oauth-protected-resource", host: host)
        )
        XCTAssertTrue(metadata.contains("Connection: close"), metadata)
        let anonymous = await local.connect(sending: publicRequest(host: host))
        XCTAssertTrue(anonymous.contains("Connection: close"), anonymous)
        let authenticated = await local.connect(sending: initializeRequest(secret: secret, host: host))
        XCTAssertTrue(authenticated.hasPrefix("HTTP/1.1 200 OK\r\n"), authenticated)
        XCTAssertTrue(authenticated.contains("Connection: keep-alive"), authenticated)
        await server.stop()
    }

    func testNewConnectionThatSendsNothingClosesAfterTheFirstRequestTimeout() async throws {
        let connection = TrickleConnection(trickles: false)
        let http = HTTPServerConnection(
            connection,
            limits: .publicInternet,
            idleTimeout: .seconds(60),
            firstRequestTimeout: .milliseconds(200),
            requestDeadline: .seconds(15)
        )
        let started = ContinuousClock.now
        await http.serve(
            { _ in (.mcp(.error(statusCode: 400, .invalidRequest("x"))), keepAlive: false) },
            streamEnded: { _ in }
        )
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(5))
        XCTAssertTrue(connection.isClosed)
        XCTAssertEqual(FunnelPolicy.firstRequestTimeout, .seconds(10))
    }

    func testAListeningStreamEndsWithItsClientButACallGetsItsReply() async throws {
        // The peer closes its side right after the request.
        func serve(_ method: String, _ stream: AsyncThrowingStream<Data, any Swift.Error>) async -> String {
            let connection = FakeTailnetConnection(
                remoteAddress: nil,
                request: rawRequest(method, "/mcp", host: "mac")
            )
            await HTTPServerConnection(connection, noticesClosedPeer: true).serve(
                { _ in (.mcp(.stream(stream, headers: [:])), keepAlive: false) },
                streamEnded: { _ in }
            )
            return String(decoding: await connection.output(), as: UTF8.self)
        }
        let started = ContinuousClock.now
        let (silent, _) = AsyncThrowingStream<Data, any Swift.Error>.makeStream()
        _ = await serve("GET", silent)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(10))

        let call = AsyncThrowingStream<Data, any Swift.Error> { continuation in
            Task {
                try? await Task.sleep(for: .milliseconds(200))
                continuation.yield(Data("data: reply\n\n".utf8))
                continuation.finish()
            }
        }
        let output = await serve("POST", call)
        XCTAssertTrue(output.hasSuffix("data: reply\n\n\r\n0\r\n\r\n"), output)
    }

    func testOnlyACutReplyIsLoggedWithItsMethodAndNotItsSessionID() {
        func message(_ method: String, _ body: String = "") -> HTTPRequestMessage {
            HTTPRequestMessage(
                method: method,
                path: "/mcp",
                headers: [HTTPHeaderName.sessionID: "session-1"],
                body: Data(body.utf8),
                keepAlive: true
            )
        }
        let call = message("POST", #"{"jsonrpc":"2.0","id":1,"method":"tools/call"}"#)
        XCTAssertNil(HTTPServerConnection.cutReplyNotice(for: message("GET"), delivered: false, after: .seconds(300)))
        let listen = message("POST", #"{"jsonrpc":"2.0","id":1,"method":"subscriptions/listen"}"#)
        XCTAssertNil(HTTPServerConnection.cutReplyNotice(for: listen, delivered: false, after: .seconds(127)))
        XCTAssertNil(HTTPServerConnection.cutReplyNotice(for: call, delivered: true, after: .seconds(1)))
        let notice = HTTPServerConnection.cutReplyNotice(for: call, delivered: false, after: .seconds(1)) ?? ""
        XCTAssertTrue(notice.contains("tools/call"), notice)
        XCTAssertFalse(notice.contains("session-1"), notice)
    }

    /// The log keeps these lines as public text, so nothing that a client makes up may be in one (#138).
    func testALoggedRequestNamesOnlyWhatIsKnown() {
        func logName(_ method: String, _ path: String, _ body: String = "") -> String {
            HTTPRequestMessage(method: method, path: path, headers: [:], body: Data(body.utf8), keepAlive: true)
                .logName
        }
        XCTAssertEqual(logName("POST", "/mcp", #"{"method":"tools/call"}"#), "POST /mcp tools/call, no session")
        XCTAssertEqual(logName("GET", "/authorize"), "GET /authorize, no session")
        XCTAssertEqual(
            logName("SECRET", "/reset/secret", #"{"method":"ping\nsecret"}"#),
            "other other path other method, no session"
        )
    }

    func testFunnelConnectionClosesWhenTheRequestTakesTooLong() async throws {
        // A client that sends a byte at a time never goes idle, so only the deadline ends it.
        let connection = TrickleConnection()
        let handled = LockedList<String>()
        let http = HTTPServerConnection(
            connection,
            limits: .publicInternet,
            idleTimeout: .seconds(60),
            requestDeadline: .milliseconds(300)
        )
        let started = ContinuousClock.now
        await http.serve(
            { request in
                handled.append(request.path)
                return (.mcp(.error(statusCode: 400, .invalidRequest("x"))), keepAlive: false)
            },
            streamEnded: { _ in }
        )
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(3))
        XCTAssertTrue(handled.all.isEmpty)
        XCTAssertTrue(connection.isClosed)
        XCTAssertEqual(FunnelPolicy.requestDeadline, .seconds(15))
    }

    func testStoppingDuringFunnelEnableClearsWhatItSaved() async throws {
        let node = FakeTailnetNode(state: .running(me), peers: [:])
        node.holdFunnelEnable()
        let (store, _) = try makeStore()
        let local = FakeLocalListener()
        let server = makeFunnelServer(store: store, node: node, local: local)
        await server.configure(.init(isEnabled: true, port: 4627, hostname: "mac-imcp", funnelEnabled: true))
        try await waitUntil { node.funnelEvents.contains("enable-started") }

        let stopping = Task { await server.stop() }
        try await Task.sleep(for: .milliseconds(150))
        node.releaseFunnelEnable()
        await stopping.value

        // The saved configuration is cleared after the pending enable finishes, not before.
        XCTAssertEqual(node.funnelEvents, ["disable", "enable-started", "enable-finished", "disable"])
    }

    func testFunnelIsClearedEvenWhenTheNodeReturnsEarly() async throws {
        let tagged = TailnetSelf(
            stableID: "n1",
            userID: 1,
            ipv4Address: "100.64.0.1",
            ipv6Address: nil,
            dnsName: "mac-imcp.example.ts.net",
            isTagged: true
        )
        let node = FakeTailnetNode(state: .running(tagged), peers: [:])
        let (store, _) = try makeStore()
        let server = makeFunnelServer(store: store, node: node, local: FakeLocalListener())
        await server.configure(.init(isEnabled: true, port: 4627, hostname: "mac-imcp", funnelEnabled: true))
        // The node returns early because it's tagged, but the old configuration is already cleared.
        try await waitUntil { node.disableFunnelCount == 1 }
        XCTAssertEqual(node.funnelPorts, [])
        await server.stop()
    }

    func testCloudflareSessionsOutliveTheTailscaleNode() async throws {
        let node = FakeTailnetNode(state: .running(me), peers: ["100.64.0.2": owner])
        let (store, publicSecret) = try makeStore(publicAccess: true)
        let (token, secret) = AccessToken.make(name: "Laptop", permissions: .readOnly)
        try store.add(token)
        let local = FakeLocalListener()
        // Without records, a session that closed isn't started again.
        let server = makeFunnelServer(store: store, node: node, local: local, sessionRecords: nil)
        let host = "imcp.amesvt.com"
        await server.configure(
            .init(isEnabled: true, port: 4627, hostname: "mac-imcp", cloudflareHostname: host)
        )
        try await waitUntil { !node.listenedAddresses.isEmpty }
        let publicReply = await local.connect(sending: initializeRequest(secret: publicSecret, host: host))
        let cloudflare = try XCTUnwrap(Self.sessionID(in: publicReply))
        let reply = try await node.connect(from: "100.64.0.2", sending: initializeRequest(secret: secret))
        let tailnet = try XCTUnwrap(Self.sessionID(in: reply))
        func pingCloudflare() async -> String {
            await local.connect(sending: pingRequest(secret: publicSecret, sessionID: cloudflare, host: host))
        }

        node.state = .needsLogin(nil)
        await server.refreshStatusNow()
        node.state = .running(me)
        await server.refreshStatusNow()
        let kept = await pingCloudflare()
        XCTAssertTrue(kept.hasPrefix("HTTP/1.1 200 OK\r\n"), kept)
        let ended = try await node.connect(
            from: "100.64.0.2",
            sending: pingRequest(secret: secret, sessionID: tailnet)
        )
        XCTAssertTrue(ended.hasPrefix("HTTP/1.1 404 "), ended)

        await server.logOut()
        let afterLogOut = await pingCloudflare()
        XCTAssertTrue(afterLogOut.hasPrefix("HTTP/1.1 200 OK\r\n"), afterLogOut)
        await server.stop()
    }

    func testCloudflareHostStartsItsListenerWithoutTailscale() async throws {
        let node = FakeTailnetNode(state: .running(me), peers: [:])
        let (store, secret) = try makeStore(publicAccess: true)
        let local = FakeLocalListener()
        let loopbackUpdates = LockedList<RemoteAccessServer.PublicLoopbackState>()
        let server = makeFunnelServer(store: store, node: node, local: local)
        await server.setPublicLoopbackHandler { loopbackUpdates.append($0) }

        await server.configure(
            .init(
                isEnabled: false,
                port: 4627,
                hostname: "mac-imcp",
                funnelEnabled: false,
                cloudflareHostname: "imcp.amesvt.com"
            )
        )

        try await waitUntil { await server.publicLoopbackPort == 54321 }
        XCTAssertTrue(node.listenedAddresses.isEmpty)
        XCTAssertEqual(loopbackUpdates.last, .listening(port: 54321))
        let hosts = await server.publicHosts
        XCTAssertEqual(hosts, ["imcp.amesvt.com"])

        let ok = await local.connect(sending: initializeRequest(secret: secret, host: "imcp.amesvt.com"))
        XCTAssertTrue(ok.hasPrefix("HTTP/1.1 200 OK\r\n"), ok)

        let metadata = await local.connect(
            sending: rawRequest("GET", "/.well-known/oauth-protected-resource", host: "imcp.amesvt.com")
        )
        XCTAssertTrue(metadata.contains(#""resource":"https://imcp.amesvt.com/mcp""#), metadata)

        let rejected = await local.connect(sending: initializeRequest(secret: secret, host: "evil.example"))
        XCTAssertTrue(rejected.hasPrefix("HTTP/1.1 421 "), rejected)

        await server.stop()
        XCTAssertEqual(local.shutdownCount, 1)
        XCTAssertEqual(loopbackUpdates.last, .stopped)
    }

    func testCloudflareHostRefusesMetadataClientIDsWithoutFetchingButFunnelFetches() async throws {
        let node = FakeTailnetNode(state: .running(me), peers: [:])
        let (store, _) = try makeStore(publicAccess: true)
        let local = FakeLocalListener()
        let funnelLocal = FakeLocalListener(port: 54322)
        let fetched = LockedBox<[URL]>([])
        let authority = OAuthAuthority(
            storage: InMemoryOAuthGrantStorage(),
            fetchMetadata: { url in
                fetched.value.append(url)
                throw URLError(.cannotFindHost)
            }
        )
        let server = makeFunnelServer(
            store: store,
            node: node,
            local: local,
            funnelLocal: funnelLocal,
            oauth: authority
        )
        await server.configure(
            .init(
                isEnabled: true,
                port: 4627,
                hostname: "mac-imcp",
                funnelEnabled: true,
                cloudflareHostname: "imcp.ames.consulting"
            )
        )
        try await waitUntil {
            await server.publicHosts == ["mac-imcp.example.ts.net", "imcp.ames.consulting"]
        }
        func text(_ response: ServedResponse) -> String {
            guard case .raw(_, _, let body) = response else { return "" }
            return String(decoding: body, as: UTF8.self)
        }
        func authorize(host: String) -> HTTPRequestMessage {
            HTTPRequestMessage(
                method: "GET",
                path: "/authorize",
                query: "response_type=code&client_id=https%3A%2F%2Fattacker.example%2Fclient.json",
                headers: ["Host": host],
                body: Data(),
                keepAlive: false
            )
        }
        // Over Cloudflare the Mac must not connect to a host that the sender picked.
        let cloudflare = await server.respondPublic(to: authorize(host: "imcp.ames.consulting"))
        XCTAssertEqual(cloudflare.statusCode, 400)
        XCTAssertTrue(text(cloudflare).contains("/register"), text(cloudflare))
        XCTAssertTrue(fetched.value.isEmpty, "Fetched \(fetched.value)")
        let cloudflareMetadata = await server.respondPublic(
            to: HTTPRequestMessage(
                method: "GET",
                path: "/.well-known/oauth-authorization-server",
                headers: ["Host": "imcp.ames.consulting"],
                body: Data(),
                keepAlive: false
            )
        )
        XCTAssertTrue(
            text(cloudflareMetadata).contains("\"client_id_metadata_document_supported\":false"),
            text(cloudflareMetadata)
        )
        // Funnel and the tailnet keep metadata client IDs.
        _ = await server.respondPublic(to: authorize(host: "mac-imcp.example.ts.net"), on: .funnel)
        XCTAssertEqual(fetched.value.map(\.host), ["attacker.example"])
        await server.stop()
    }

    func testBothPublicRoutesServeTheirOwnHostWithIsolatedOAuth() async throws {
        let node = FakeTailnetNode(state: .running(me), peers: [:])
        let (store, secret) = try makeStore(publicAccess: true)
        let local = FakeLocalListener()
        let funnelLocal = FakeLocalListener(port: 54322)
        let authority = OAuthAuthority(storage: InMemoryOAuthGrantStorage())
        let server = makeFunnelServer(
            store: store,
            node: node,
            local: local,
            funnelLocal: funnelLocal,
            oauth: authority
        )

        await server.configure(
            .init(
                isEnabled: true,
                port: 4627,
                hostname: "mac-imcp",
                funnelEnabled: true,
                cloudflareHostname: "imcp.ames.consulting"
            )
        )

        try await waitUntil {
            await server.publicHosts == ["mac-imcp.example.ts.net", "imcp.ames.consulting"]
        }

        // Both public hosts work with Bearer access tokens.
        for (host, listener) in [("mac-imcp.example.ts.net", funnelLocal), ("imcp.ames.consulting", local)] {
            let response = await listener.connect(sending: initializeRequest(secret: secret, host: host))
            XCTAssertTrue(response.hasPrefix("HTTP/1.1 200 OK\r\n"), "\(host): \(response)")
        }

        // Each host advertises its own OAuth resource URL.
        let cfMeta = await local.connect(
            sending: rawRequest("GET", "/.well-known/oauth-protected-resource", host: "imcp.ames.consulting")
        )
        XCTAssertTrue(cfMeta.contains(#""resource":"https://imcp.ames.consulting/mcp""#), cfMeta)
        let tsMeta = await funnelLocal.connect(
            sending: rawRequest("GET", "/.well-known/oauth-protected-resource", host: "mac-imcp.example.ts.net")
        )
        XCTAssertTrue(tsMeta.contains(#""resource":"https://mac-imcp.example.ts.net/mcp""#), tsMeta)

        // An OAuth token minted for the Cloudflare host works only on that host, not on the Tailscale host.
        let client = try authority.register(name: "Claude", redirectURIs: ["https://claude.ai/cb"])
        let challenge = "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
        let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
        let cfHost = "imcp.ames.consulting"
        let pending = try XCTUnwrap(
            authority.beginPending(
                client: client,
                redirectURI: "https://claude.ai/cb",
                state: nil,
                challenge: challenge,
                resource: "https://\(cfHost)/mcp"
            )
        )
        authority.setDecision(.approved(readOnly: true, code: pending.verificationCode), for: pending.id)
        let pollSecret = authority.takePollSecret(forPending: pending.id)
        guard case .approved(_, _, let code) = authority.outcome(ofPending: pending.id, pollSecret: pollSecret) else {
            return XCTFail("Expected OAuth approval")
        }
        let tokens = try authority.exchange(
            code: code,
            clientID: client.id,
            redirectURI: "https://claude.ai/cb",
            verifier: verifier,
            resource: "https://\(cfHost)/mcp",
            host: cfHost
        )

        let cfAccepted = await local.connect(sending: initializeRequest(secret: tokens.accessToken, host: cfHost))
        XCTAssertTrue(cfAccepted.hasPrefix("HTTP/1.1 200 OK\r\n"), cfAccepted)

        let tsRejected = await funnelLocal.connect(
            sending: initializeRequest(secret: tokens.accessToken, host: "mac-imcp.example.ts.net")
        )
        XCTAssertTrue(tsRejected.hasPrefix("HTTP/1.1 401 Unauthorized\r\n"), tsRejected)

        await server.stop()
    }

    func testFunnelFailureLeavesTheCloudflareListenerRunning() async throws {
        let node = FakeTailnetNode(state: .running(me), peers: [:])
        node.funnelError = URLError(.userAuthenticationRequired)
        let (store, secret) = try makeStore(publicAccess: true)
        let local = FakeLocalListener()
        let funnelLocal = FakeLocalListener(port: 54322)
        let states = StateLog()
        let server = makeFunnelServer(store: store, node: node, local: local, funnelLocal: funnelLocal)
        await server.setHandlers(state: { states.append($0) }, tokenUsage: {})
        await server.configure(
            .init(
                isEnabled: true,
                port: 4627,
                hostname: "mac-imcp",
                funnelEnabled: true,
                cloudflareHostname: "imcp.amesvt.com"
            )
        )

        try await waitUntil {
            if case .running(let endpoint) = states.last, case .failed = endpoint.funnel { return true }
            return false
        }
        XCTAssertEqual(local.shutdownCount, 0)
        XCTAssertEqual(funnelLocal.shutdownCount, 1)
        let ok = await local.connect(sending: initializeRequest(secret: secret, host: "imcp.amesvt.com"))
        XCTAssertTrue(ok.hasPrefix("HTTP/1.1 200 OK\r\n"), ok)

        await server.stop()
        XCTAssertEqual(local.shutdownCount, 1)
    }

    private func makeStore(publicAccess: Bool = false) throws -> (AccessTokenStore, String) {
        let suite = "RemoteAccessTests.\(UUID())"
        let defaults = try XCTUnwrap(TestDefaults.suite(named: suite))
        let storage = InMemoryAccessTokenStorage()
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let store = AccessTokenStore(storage: storage, defaults: defaults)
        var (token, secret) = AccessToken.make(name: "iPad", permissions: .readOnly)
        token.allowsPublicAccess = publicAccess
        try store.add(token)
        return (store, secret)
    }

    private func makeServer(
        store: AccessTokenStore,
        node: FakeTailnetNode,
        peerLifetime: TimeInterval = 60
    ) -> RemoteAccessServer {
        RemoteAccessServer(
            tokenStore: store,
            stateDirectory: URL(filePath: "/nonexistent/Tailscale"),
            makeNode: { _ in node },
            makeSessionServer: { _ in MCP.Server(name: "test", version: "1") },
            peerLifetime: peerLifetime
        )
    }

    private static func sessionID(in response: String) -> String? {
        for line in response.components(separatedBy: "\r\n") {
            let parts = line.split(separator: ":", maxSplits: 1)
            if parts.count == 2, parts[0].lowercased() == "mcp-session-id" {
                return parts[1].trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    private func pingRequest(
        secret: String,
        sessionID: String,
        host: String = "mac-imcp.example.ts.net:4627"
    ) -> Data {
        let body = #"{"jsonrpc":"2.0","id":2,"method":"ping"}"#
        let head = [
            "POST /mcp HTTP/1.1",
            "Host: \(host)",
            "Authorization: Bearer \(secret)",
            "Accept: application/json, text/event-stream",
            "Content-Type: application/json",
            "MCP-Protocol-Version: 2025-11-25",
            "Mcp-Session-Id: \(sessionID)",
            "Content-Length: \(body.utf8.count)",
        ]
        return Data((head.joined(separator: "\r\n") + "\r\n\r\n" + body).utf8)
    }

    private func rawRequest(
        _ method: String,
        _ path: String,
        host: String,
        origin: String? = nil,
        body: String = ""
    ) -> Data {
        var head = ["\(method) \(path) HTTP/1.1", "Host: \(host)", "Content-Length: \(body.utf8.count)"]
        if method == "POST" { head.append("Content-Type: application/x-www-form-urlencoded") }
        if let origin { head.append("Origin: \(origin)") }
        return Data((head.joined(separator: "\r\n") + "\r\n\r\n" + body).utf8)
    }

    private func initializeRequest(
        secret: String,
        host: String = "mac-imcp.example.ts.net:4627",
        origin: String? = nil
    ) -> Data {
        let body =
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}"#
        var head = [
            "POST /mcp HTTP/1.1",
            "Host: \(host)",
            "Authorization: Bearer \(secret)",
            "Accept: application/json, text/event-stream",
            "Content-Type: application/json",
            "MCP-Protocol-Version: 2025-11-25",
            "Content-Length: \(body.utf8.count)",
        ]
        if let origin { head.append("Origin: \(origin)") }
        return Data((head.joined(separator: "\r\n") + "\r\n\r\n" + body).utf8)
    }
}

final class FunnelPolicyTests: XCTestCase {
    private func makeToken(bound: Bool = false, publicAccess: Bool = false) -> (AccessToken, String) {
        var (token, secret) = AccessToken.make(name: "Phone", permissions: .readOnly)
        if bound { token.boundDevice = .init(stableID: "nOwner", name: "iPad") }
        token.allowsPublicAccess = publicAccess
        return (token, secret)
    }

    private func authorize(
        _ field: String?,
        tokens: [AccessToken],
        limiter: inout FailedAuthLimiter,
        now: Date = Date()
    ) -> FunnelPolicy.Decision {
        FunnelPolicy.authorize(
            authorizationField: field,
            lookup: { secret in tokens.first { $0.secretHash == AccessToken.hash(secret) } },
            limiter: &limiter,
            now: now
        )
    }

    func testAllowListAcceptsOnlyThePublicName() {
        let validator = FunnelPolicy.originValidator(host: "mac.tail1234.ts.net")
        func rejection(host: String, origin: String? = nil) -> Int? {
            var headers = ["Host": host]
            if let origin { headers["Origin"] = origin }
            let request = MCP.HTTPRequest(method: "POST", headers: headers, body: nil, path: "/mcp")
            let context = HTTPValidationContext(
                method: "POST",
                sessionID: nil,
                isInitializeRequest: false,
                supportedProtocolVersions: MCP.Version.supported
            )
            return validator.validate(request, context: context)?.statusCode
        }
        XCTAssertNil(rejection(host: "mac.tail1234.ts.net"))
        XCTAssertNil(rejection(host: "mac.tail1234.ts.net:443"))
        XCTAssertNil(rejection(host: "mac.tail1234.ts.net", origin: "https://mac.tail1234.ts.net"))
        XCTAssertNotNil(rejection(host: "mac.tail1234.ts.net:4627"))
        XCTAssertNotNil(rejection(host: "other.tail1234.ts.net"))
        XCTAssertNotNil(rejection(host: "127.0.0.1"))
        XCTAssertNotNil(rejection(host: "localhost:4627"))
        XCTAssertNotNil(rejection(host: "mac.tail1234.ts.net", origin: "http://mac.tail1234.ts.net"))
        XCTAssertNotNil(rejection(host: "mac.tail1234.ts.net", origin: "https://evil.example"))
    }

    func testNormalizesTheHostAndBuildsTheURL() {
        XCTAssertEqual(FunnelPolicy.normalizedHost("Mac.Tail1234.ts.net."), "mac.tail1234.ts.net")
        XCTAssertEqual(FunnelPolicy.publicURL(host: "mac.tail1234.ts.net"), "https://mac.tail1234.ts.net/mcp")
    }

    func testBearerTokenIsRequiredOnEveryRequest() {
        let (token, secret) = makeToken(publicAccess: true)
        var limiter = FailedAuthLimiter()
        XCTAssertEqual(authorize("Bearer \(secret)", tokens: [token], limiter: &limiter), .allowed(token))
        XCTAssertEqual(authorize("bearer \(secret)", tokens: [token], limiter: &limiter), .allowed(token))
        for field in [nil, "", "Bearer", "Basic \(secret)", "Bearer wrong", secret] {
            XCTAssertEqual(authorize(field, tokens: [token], limiter: &limiter), .unauthorized, field ?? "nil")
        }
    }

    func testTokensWithoutPublicAccessAreRejectedOnPublicRoutes() {
        var limiter = FailedAuthLimiter()
        // A token that isn't marked for public access is refused, whether or not it is bound to a device.
        let (unbound, unboundSecret) = makeToken()
        XCTAssertEqual(
            authorize("Bearer \(unboundSecret)", tokens: [unbound], limiter: &limiter),
            .boundToDevice
        )
        let (bound, boundSecret) = makeToken(bound: true)
        XCTAssertEqual(authorize("Bearer \(boundSecret)", tokens: [bound], limiter: &limiter), .boundToDevice)
    }

    func testFailedAuthBlocksBadTokensForAWhile() {
        let (token, secret) = makeToken(publicAccess: true)
        var limiter = FailedAuthLimiter(maximumFailures: 3, window: 60, blockDuration: 120)
        let start = Date(timeIntervalSince1970: 1_000_000)
        for _ in 0 ..< 3 {
            XCTAssertEqual(authorize("Bearer x", tokens: [token], limiter: &limiter, now: start), .unauthorized)
        }
        XCTAssertEqual(
            authorize("Bearer x", tokens: [token], limiter: &limiter, now: start.addingTimeInterval(1)),
            .rateLimited(retryAfter: 119)
        )
        // The owner's token still works while others are blocked.
        XCTAssertEqual(
            authorize("Bearer \(secret)", tokens: [token], limiter: &limiter, now: start.addingTimeInterval(1)),
            .allowed(token)
        )
        // After the block, bad tokens count again.
        XCTAssertEqual(
            authorize("Bearer x", tokens: [token], limiter: &limiter, now: start.addingTimeInterval(121)),
            .unauthorized
        )
    }

    func testOldFailuresDoNotAddUp() {
        var limiter = FailedAuthLimiter(maximumFailures: 3, window: 60, blockDuration: 60)
        let start = Date(timeIntervalSince1970: 1_000_000)
        limiter.recordFailure(now: start)
        limiter.recordFailure(now: start.addingTimeInterval(10))
        limiter.recordFailure(now: start.addingTimeInterval(100))
        XCTAssertNil(limiter.retryAfter(now: start.addingTimeInterval(100)))
    }

    func testASignedInPublicRequestMaySendALargerBody() {
        let limits = HTTPRequestParser.Limits.publicInternet
        guard let larger = limits.signedInMaximumBodyLength else { return XCTFail("Expected a larger limit") }
        XCTAssertGreaterThan(larger, limits.maximumBodyLength)
        func head(_ length: Int) -> Data {
            Data("POST /mcp HTTP/1.1\r\nAuthorization: Bearer t\r\nContent-Length: \(length)\r\n\r\n".utf8)
        }
        let big = head(limits.maximumBodyLength + 1)
        // Without the check passing, the public limit applies.
        guard case .failure(let refused, _) = HTTPRequestParser.parse(big, limits: limits) else {
            return XCTFail("Expected a failure")
        }
        XCTAssertEqual(refused, 413)
        var checked: String?
        let allowed = HTTPRequestParser.parse(big, limits: limits) { message in
            checked = message.header("Authorization")
            return true
        }
        XCTAssertEqual(allowed, .incomplete(expectsContinue: false))
        XCTAssertEqual(checked, "Bearer t")
        // Never more than the larger limit.
        guard
            case .failure(let tooBig, _) = HTTPRequestParser.parse(
                head(larger + 1),
                limits: limits,
                allowsLargerBody: { _ in true }
            )
        else { return XCTFail("Expected a failure") }
        XCTAssertEqual(tooBig, 413)
    }

    func testOnlyAValidTokenForTheHostEarnsTheLargerBody() {
        let hosts: Set<String> = ["imcp.example"]
        func check(_ field: String?, host: String? = "imcp.example") -> Bool {
            FunnelPolicy.carriesValidToken(
                authorizationField: field,
                host: host,
                allowedHosts: hosts,
                lookup: { $0 == "good" },
                oauthLookup: { token, resource in
                    token == "oauth" && resource == FunnelPolicy.publicURL(host: "imcp.example")
                }
            )
        }
        XCTAssertTrue(check("Bearer good"))
        XCTAssertTrue(check("Bearer oauth"))
        XCTAssertFalse(check("Bearer oauth", host: "other.example"))
        XCTAssertFalse(check("Bearer bad"))
        XCTAssertFalse(check(nil))
        XCTAssertFalse(check("Basic good"))
    }

    func testPublicRequestLimitsAreSmallerThanTheTailnet() {
        let publicLimits = HTTPRequestParser.Limits.publicInternet
        let tailnet = HTTPRequestParser.Limits.tailnet
        XCTAssertLessThan(publicLimits.maximumBodyLength, tailnet.maximumBodyLength)
        XCTAssertLessThan(publicLimits.maximumHeaderLength, tailnet.maximumHeaderLength)

        let tooBig = Data(
            "POST /mcp HTTP/1.1\r\nContent-Length: \(publicLimits.maximumBodyLength + 1)\r\n\r\n".utf8
        )
        guard case .failure(let status, _) = HTTPRequestParser.parse(tooBig, limits: publicLimits) else {
            return XCTFail("Expected a failure")
        }
        XCTAssertEqual(status, 413)
        // The tailnet's limit still takes the same body.
        XCTAssertEqual(HTTPRequestParser.parse(tooBig), .incomplete(expectsContinue: false))

        let manyFields =
            "GET / HTTP/1.1\r\n" + (0 ... publicLimits.maximumHeaderFields).map { "X-\($0): a\r\n" }.joined() + "\r\n"
        guard case .failure(let fieldStatus, _) = HTTPRequestParser.parse(Data(manyFields.utf8), limits: publicLimits)
        else { return XCTFail("Expected a failure") }
        XCTAssertEqual(fieldStatus, 431)
    }

    func testLoopbackListenerTakesItsLastPortOnlyWhileItIsFree() async throws {
        let first = try await LoopbackListener.start()
        let second = try await LoopbackListener.start(preferredPort: first.port)
        defer { second.shutdown() }
        XCTAssertNotEqual(second.port, first.port)

        first.shutdown()
        // The port is free a moment after the listener was told to stop.
        for _ in 0 ..< 50 {
            try await Task.sleep(for: .milliseconds(20))
            let third = try await LoopbackListener.start(preferredPort: first.port)
            defer { third.shutdown() }
            if third.port == first.port { return }
        }
        XCTFail("The last port wasn't taken again")
    }

    func testLoopbackListenerAcceptsAndExchangesBytes() async throws {
        let listener = try await LoopbackListener.start()
        defer { listener.shutdown() }
        XCTAssertNotEqual(listener.port, 0)

        let client = NWConnection(
            host: "127.0.0.1",
            port: try XCTUnwrap(NWEndpoint.Port(rawValue: listener.port)),
            using: .tcp
        )
        client.start(queue: .global())
        defer { client.cancel() }
        client.send(content: Data("ping".utf8), completion: .contentProcessed { _ in })

        let connection = try await listener.accept()
        XCTAssertNil(connection.remoteAddress)
        let received = try await connection.receive(timeout: .seconds(5))
        XCTAssertEqual(String(decoding: received, as: UTF8.self), "ping")
        try await connection.send(Data("pong".utf8), timeout: .seconds(5))
        let reply: Data = await withCheckedContinuation { continuation in
            client.receive(minimumIncompleteLength: 1, maximumLength: 16) { data, _, _, _ in
                continuation.resume(returning: data ?? Data())
            }
        }
        XCTAssertEqual(String(decoding: reply, as: UTF8.self), "pong")

        await connection.close()
    }

    func testMultiHostAllowListAndMatchedHost() {
        let allowed: Set<String> = ["mac.tail1234.ts.net", "imcp.amesvt.com"]
        let validator = FunnelPolicy.originValidator(hosts: allowed)
        func rejection(host: String, origin: String? = nil) -> Int? {
            var headers = ["Host": host]
            if let origin { headers["Origin"] = origin }
            let request = MCP.HTTPRequest(method: "POST", headers: headers, body: nil, path: "/mcp")
            let context = HTTPValidationContext(
                method: "POST",
                sessionID: nil,
                isInitializeRequest: false,
                supportedProtocolVersions: MCP.Version.supported
            )
            return validator.validate(request, context: context)?.statusCode
        }

        XCTAssertNil(rejection(host: "mac.tail1234.ts.net"))
        XCTAssertNil(rejection(host: "imcp.amesvt.com"))
        XCTAssertNil(rejection(host: "imcp.amesvt.com:443", origin: "https://imcp.amesvt.com"))
        XCTAssertNil(rejection(host: "mac.tail1234.ts.net", origin: "https://mac.tail1234.ts.net"))
        XCTAssertNotNil(rejection(host: "imcp.amesvt.com:4627"))
        XCTAssertNotNil(rejection(host: "imcp.amesvt.com", origin: "http://imcp.amesvt.com"))
        XCTAssertNotNil(rejection(host: "evil.example"))

        XCTAssertEqual(FunnelPolicy.matchedHost(in: "IMCP.AMESVT.COM.:443", allowedHosts: allowed), "imcp.amesvt.com")
        XCTAssertEqual(FunnelPolicy.matchedHost(in: "IMCP.AMESVT.COM:443", allowedHosts: allowed), "imcp.amesvt.com")
        XCTAssertEqual(FunnelPolicy.matchedHost(in: "imcp.amesvt.com.", allowedHosts: allowed), "imcp.amesvt.com")
        XCTAssertNil(FunnelPolicy.matchedHost(in: "imcp.amesvt.com:4627", allowedHosts: allowed))
        XCTAssertNil(FunnelPolicy.matchedHost(in: "evil.example", allowedHosts: allowed))

        XCTAssertTrue(FunnelPolicy.isMissingFunnelACLError("node does not have the funnel capability"))
        XCTAssertFalse(FunnelPolicy.isMissingFunnelACLError("timed out"))
        XCTAssertTrue(FunnelPolicy.tailscaleNodeAttrsSnippet(ipv4Address: "100.64.1.2").contains("100.64.1.2"))
    }
}

final class CloudflareTunnelTests: XCTestCase {
    private static func makeCertPEM(accountID: String, zoneID: String?, apiToken: String) throws -> String {
        var object: [String: String] = [
            "accountID": accountID,
            "apiToken": apiToken,
        ]
        if let zoneID {
            object["zoneID"] = zoneID
        }
        let jsonData = try JSONSerialization.data(withJSONObject: object)
        let base64 = jsonData.base64EncodedString()
        return """
            -----BEGIN ARGO TUNNEL TOKEN-----
            \(base64)
            -----END ARGO TUNNEL TOKEN-----
            """
    }

    func testParsesCertPEM() throws {
        let pem = try Self.makeCertPEM(accountID: "acc_123", zoneID: "zone_456", apiToken: "tok_abc")
        let account = try CloudflareAccount.parseCertPEM(pem)
        XCTAssertEqual(account, CloudflareAccount(accountID: "acc_123", zoneID: "zone_456", apiToken: "tok_abc"))

        let noZone = try Self.makeCertPEM(accountID: "acc_123", zoneID: nil, apiToken: "tok_abc")
        let parsedNoZone = try CloudflareAccount.parseCertPEM(noZone)
        XCTAssertEqual(parsedNoZone, CloudflareAccount(accountID: "acc_123", zoneID: nil, apiToken: "tok_abc"))

        XCTAssertThrowsError(try CloudflareAccount.parseCertPEM("not valid base64!!!"))
    }

    func testFindBinaryPrefersBundledCloudflaredAndTrustsNoOtherUnchecked() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "cloudflared-\(UUID().uuidString)",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent("iMCP.app", isDirectory: true)
        let helpers = app.appendingPathComponent("Contents/Helpers", isDirectory: true)
        try FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: true)
        let installed = root.appendingPathComponent("cloudflared")
        let bundled = helpers.appendingPathComponent("cloudflared")
        for url in [installed, bundled] {
            try Data("#!/bin/sh\n".utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }

        let trusting = SystemCloudflareProcessRunner(bundleURL: app, fallbackPaths: [installed.path]) { _ in true }
        XCTAssertEqual(trusting.findBinary()?.standardizedFileURL, bundled.standardizedFileURL)

        // Without a bundled copy, an installed one is used only if its signature is trusted.
        try FileManager.default.removeItem(at: bundled)
        XCTAssertEqual(trusting.findBinary()?.standardizedFileURL, installed.standardizedFileURL)
        let untrusting = SystemCloudflareProcessRunner(bundleURL: app, fallbackPaths: [installed.path]) { _ in false }
        XCTAssertNil(untrusting.findBinary())
        // An unsigned script doesn't pass the real signature check.
        XCTAssertFalse(SystemCloudflareProcessRunner.isSignedByOwnTeam(installed))
    }

    func testDiscoverZonesFallsBackToSingleZoneOnListForbidden() async throws {
        let recorder = MockCloudflareTransport { request in
            let path = request.url?.path ?? ""
            if path == "/client/v4/zones" {
                return (
                    status: 403,
                    json: ["success": false, "errors": [["code": 10000, "message": "Authentication error"]]]
                )
            }
            if path == "/client/v4/zones/zone_only" {
                return (
                    status: 200,
                    json: [
                        "success": true,
                        "result": [
                            "id": "zone_only",
                            "name": "amesvt.com",
                            "status": "active",
                            "account": ["id": "acc_1", "name": "Oliver"],
                        ],
                    ]
                )
            }
            XCTFail("Unexpected path \(path)")
            return (status: 404, json: ["success": false])
        }

        let client = CloudflareAPIClient(apiToken: "tok_zone", transport: recorder.transport)
        let zones = try await client.discoverZones(preferredZoneID: "zone_only")
        XCTAssertEqual(zones.map(\.name), ["amesvt.com"])
        XCTAssertEqual(zones.first?.account?.id, "acc_1")
    }

    func testProvisionTunnelCreatesTunnelIngressDNSAndFetchesToken() async throws {
        let recorder = MockCloudflareTransport { request in
            let method = request.httpMethod ?? ""
            let path = request.url?.path ?? ""
            switch (method, path) {
            case ("GET", "/client/v4/accounts/acc_1/cfd_tunnel"):
                return (status: 200, json: ["success": true, "result": []])
            case ("POST", "/client/v4/accounts/acc_1/cfd_tunnel"):
                return (
                    status: 200,
                    json: [
                        "success": true,
                        "result": [
                            "id": "tun_123",
                            "name": "imcp-olivers-macbook-pro",
                            "status": "inactive",
                            "config_src": "cloudflare",
                        ],
                    ]
                )
            case ("GET", "/client/v4/accounts/acc_1/cfd_tunnel/tun_123/configurations"):
                return (status: 200, json: ["success": true, "result": ["config": ["ingress": []]]])
            case ("PUT", "/client/v4/accounts/acc_1/cfd_tunnel/tun_123/configurations"):
                return (status: 200, json: ["success": true, "result": [:]])
            case ("GET", "/client/v4/zones/zone_1/dns_records"):
                return (status: 200, json: ["success": true, "result": []])
            case ("POST", "/client/v4/zones/zone_1/dns_records"):
                return (
                    status: 200,
                    json: [
                        "success": true,
                        "result": [
                            "id": "dns_1",
                            "type": "CNAME",
                            "name": "imcp.amesvt.com",
                            "content": "tun_123.cfargotunnel.com",
                            "proxied": true,
                        ],
                    ]
                )
            case ("GET", "/client/v4/accounts/acc_1/cfd_tunnel/tun_123/token"):
                return (status: 200, json: ["success": true, "result": "run_token_secret"])
            default:
                XCTFail("Unexpected \(method) \(path)")
                return (status: 404, json: ["success": false])
            }
        }

        let client = CloudflareAPIClient(apiToken: "cf_secret", transport: recorder.transport)
        let result = try await client.provisionTunnel(
            accountID: "acc_1",
            zoneID: "zone_1",
            hostname: "imcp.amesvt.com.",
            tunnelName: "imcp-olivers-macbook-pro",
            localPort: 54321
        )
        XCTAssertEqual(result.tunnelID, "tun_123")
        XCTAssertEqual(result.tunnelName, "imcp-olivers-macbook-pro")
        XCTAssertEqual(result.hostname, "imcp.amesvt.com")
        XCTAssertEqual(result.runToken, "run_token_secret")

        let calls = recorder.calls
        XCTAssertEqual(
            calls.map { "\($0.method) \($0.path)" },
            [
                "GET /client/v4/accounts/acc_1/cfd_tunnel",
                "POST /client/v4/accounts/acc_1/cfd_tunnel",
                "GET /client/v4/accounts/acc_1/cfd_tunnel/tun_123/configurations",
                "PUT /client/v4/accounts/acc_1/cfd_tunnel/tun_123/configurations",
                "GET /client/v4/zones/zone_1/dns_records",
                "POST /client/v4/zones/zone_1/dns_records",
                "GET /client/v4/accounts/acc_1/cfd_tunnel/tun_123/token",
            ]
        )
        XCTAssertEqual(calls[1].jsonBody?["config_src"] as? String, "cloudflare")

        let config = try XCTUnwrap(calls[3].jsonBody?["config"] as? [String: Any])
        let ingress = try XCTUnwrap(config["ingress"] as? [[String: Any]])
        XCTAssertEqual(ingress.first?["hostname"] as? String, "imcp.amesvt.com")
        XCTAssertEqual(ingress.first?["service"] as? String, "http://127.0.0.1:54321")
        XCTAssertEqual(ingress.last?["service"] as? String, "http_status:404")

        XCTAssertEqual(calls[5].jsonBody?["type"] as? String, "CNAME")
        XCTAssertEqual(calls[5].jsonBody?["content"] as? String, "tun_123.cfargotunnel.com")
        XCTAssertEqual(calls[5].jsonBody?["proxied"] as? Bool, true)
    }

    func testProvisionTunnelAdoptsExistingTunnelButNeverOverwritesAForeignCNAME() async throws {
        let recorder = MockCloudflareTransport { request in
            let method = request.httpMethod ?? ""
            let path = request.url?.path ?? ""
            switch (method, path) {
            case ("GET", "/client/v4/accounts/acc_1/cfd_tunnel"):
                return (
                    status: 200,
                    json: [
                        "success": true,
                        "result": [
                            [
                                "id": "tun_existing",
                                "name": "imcp-mac",
                                "status": "healthy",
                                "config_src": "cloudflare",
                            ]
                        ],
                    ]
                )
            case ("GET", "/client/v4/accounts/acc_1/cfd_tunnel/tun_existing/configurations"):
                return (
                    status: 200,
                    json: [
                        "success": true,
                        "result": [
                            "config": [
                                "ingress": [
                                    ["hostname": "old.example.com", "service": "http_status:503"],
                                    ["hostname": NSNull(), "service": "http_status:404"],
                                ]
                            ]
                        ],
                    ]
                )
            case ("PUT", "/client/v4/accounts/acc_1/cfd_tunnel/tun_existing/configurations"):
                return (status: 200, json: ["success": true, "result": [:]])
            case ("GET", "/client/v4/zones/zone_1/dns_records"):
                return (
                    status: 200,
                    json: [
                        "success": true,
                        "result": [
                            [
                                "id": "rec_old",
                                "type": "CNAME",
                                "name": "imcp.ames.consulting",
                                "content": "old.cfargotunnel.com",
                                "proxied": false,
                            ]
                        ],
                    ]
                )
            case ("PUT", "/client/v4/zones/zone_1/dns_records/rec_old"):
                XCTFail("A CNAME that points at another tunnel must not be overwritten")
                return (status: 200, json: ["success": true, "result": [:]])
            case ("GET", "/client/v4/accounts/acc_1/cfd_tunnel/tun_existing/token"):
                return (status: 200, json: ["success": true, "result": "adopted_token"])
            default:
                XCTFail("Unexpected \(method) \(path)")
                return (status: 404, json: ["success": false])
            }
        }

        let client = CloudflareAPIClient(apiToken: "cf_secret", transport: recorder.transport)
        do {
            _ = try await client.provisionTunnel(
                accountID: "acc_1",
                zoneID: "zone_1",
                hostname: "imcp.ames.consulting",
                tunnelName: "imcp-mac",
                localPort: 60000
            )
            XCTFail("Expected conflictingDNSRecord")
        } catch let error as CloudflareError {
            guard case .conflictingDNSRecord(let hostname, let type) = error else {
                return XCTFail("Expected conflictingDNSRecord, got \(error)")
            }
            XCTAssertEqual(hostname, "imcp.ames.consulting")
            XCTAssertEqual(type, "CNAME")
        }
        XCTAssertFalse(recorder.calls.contains { $0.method == "POST" })
        XCTAssertFalse(recorder.calls.contains { $0.method == "PUT" && $0.path.hasSuffix("/dns_records") })

        // The adopted tunnel still gets its ingress merged: its other rules stay, this hostname
        // goes first, and a catch-all comes last.
        let putConfig = try XCTUnwrap(
            recorder.calls.first { $0.method == "PUT" && $0.path.hasSuffix("tun_existing/configurations") }
        )
        let config = try XCTUnwrap(putConfig.jsonBody?["config"] as? [String: Any])
        let ingress = try XCTUnwrap(config["ingress"] as? [[String: Any]])
        XCTAssertEqual(ingress.first?["hostname"] as? String, "imcp.ames.consulting")
        XCTAssertEqual(ingress.first?["service"] as? String, "http://127.0.0.1:60000")
        XCTAssertTrue(ingress.contains { ($0["hostname"] as? String) == "old.example.com" })
        XCTAssertEqual(ingress.last?["service"] as? String, "http_status:404")
    }

    func testProvisionTunnelRepointsAStaleCNAMERecordForTheSameTunnel() async throws {
        let recorder = MockCloudflareTransport { request in
            let method = request.httpMethod ?? ""
            let path = request.url?.path ?? ""
            switch (method, path) {
            case ("GET", "/client/v4/accounts/acc_1/cfd_tunnel"):
                return (
                    status: 200,
                    json: [
                        "success": true,
                        "result": [
                            [
                                "id": "tun_existing",
                                "name": "imcp-mac",
                                "status": "healthy",
                                "config_src": "cloudflare",
                            ]
                        ],
                    ]
                )
            case ("GET", "/client/v4/accounts/acc_1/cfd_tunnel/tun_existing/configurations"):
                return (status: 200, json: ["success": true, "result": ["config": ["ingress": []]]])
            case ("PUT", "/client/v4/accounts/acc_1/cfd_tunnel/tun_existing/configurations"):
                return (status: 200, json: ["success": true, "result": [:]])
            case ("GET", "/client/v4/zones/zone_1/dns_records"):
                return (
                    status: 200,
                    json: [
                        "success": true,
                        "result": [
                            [
                                "id": "rec_old",
                                "type": "CNAME",
                                "name": "imcp.ames.consulting",
                                "content": "tun_existing.cfargotunnel.com",
                                "proxied": false,
                            ]
                        ],
                    ]
                )
            case ("PUT", "/client/v4/zones/zone_1/dns_records/rec_old"):
                return (
                    status: 200,
                    json: [
                        "success": true,
                        "result": [
                            "id": "rec_old",
                            "type": "CNAME",
                            "name": "imcp.ames.consulting",
                            "content": "tun_existing.cfargotunnel.com",
                            "proxied": true,
                        ],
                    ]
                )
            case ("GET", "/client/v4/accounts/acc_1/cfd_tunnel/tun_existing/token"):
                return (status: 200, json: ["success": true, "result": "adopted_token"])
            default:
                XCTFail("Unexpected \(method) \(path)")
                return (status: 404, json: ["success": false])
            }
        }

        let client = CloudflareAPIClient(apiToken: "cf_secret", transport: recorder.transport)
        let result = try await client.provisionTunnel(
            accountID: "acc_1",
            zoneID: "zone_1",
            hostname: "imcp.ames.consulting",
            tunnelName: "imcp-mac",
            localPort: 60000
        )
        XCTAssertEqual(result.tunnelID, "tun_existing")
        XCTAssertEqual(result.runToken, "adopted_token")
        XCTAssertFalse(recorder.calls.contains { $0.method == "POST" })

        // The stale record for this same tunnel is re-proxied in place, not replaced.
        let putRecord = try XCTUnwrap(
            recorder.calls.first { $0.method == "PUT" && $0.path.hasSuffix("/dns_records/rec_old") }
        )
        XCTAssertEqual(putRecord.jsonBody?["content"] as? String, "tun_existing.cfargotunnel.com")
        XCTAssertEqual(putRecord.jsonBody?["proxied"] as? Bool, true)
    }

    // MARK: Failover DNS claims

    private func dnsRecordTransport(existingContent: String) -> MockCloudflareTransport {
        MockCloudflareTransport { request in
            let method = request.httpMethod ?? ""
            let path = request.url?.path ?? ""
            let record: [String: Any] = [
                "id": "rec_shared", "type": "CNAME", "name": "imcp.amesvt.com",
                "content": existingContent, "proxied": true,
            ]
            switch (method, path) {
            case ("GET", "/client/v4/zones/zone_1/dns_records"):
                return (status: 200, json: ["success": true, "result": [record]])
            case ("PUT", "/client/v4/zones/zone_1/dns_records/rec_shared"):
                var updated = record
                updated["content"] = "tun_mine.cfargotunnel.com"
                return (status: 200, json: ["success": true, "result": updated])
            default:
                XCTFail("Unexpected \(method) \(path)")
                return (status: 404, json: ["success": false])
            }
        }
    }

    func testEnsureProxiedCNAMERefusesAnotherTunnelsRecord() async {
        let recorder = dnsRecordTransport(existingContent: "tun_other.cfargotunnel.com")
        let client = CloudflareAPIClient(apiToken: "cf_secret", transport: recorder.transport)
        do {
            _ = try await client.ensureProxiedCNAME(zoneID: "zone_1", hostname: "imcp.amesvt.com", tunnelID: "tun_mine")
            XCTFail("Expected conflictingDNSRecord")
        } catch let error as CloudflareError {
            guard case .conflictingDNSRecord = error else { return XCTFail("Got \(error)") }
        } catch {
            XCTFail("Got \(error)")
        }
        XCTAssertFalse(recorder.calls.contains { $0.method == "PUT" })
    }

    func testProvisionTunnelSkippingTheSharedHostnameLeavesItsDNSAloneButServesBoth() async throws {
        let recorder = MockCloudflareTransport { request in
            let method = request.httpMethod ?? ""
            let path = request.url?.path ?? ""
            switch (method, path) {
            case ("GET", "/client/v4/accounts/acc_1/cfd_tunnel"):
                return (
                    status: 200,
                    json: [
                        "success": true,
                        "result": [
                            [
                                "id": "tun_mine",
                                "name": "imcp-mac",
                                "status": "healthy",
                                "config_src": "cloudflare",
                            ]
                        ],
                    ]
                )
            case ("GET", "/client/v4/accounts/acc_1/cfd_tunnel/tun_mine/configurations"):
                return (status: 200, json: ["success": true, "result": ["config": ["ingress": []]]])
            case ("PUT", "/client/v4/accounts/acc_1/cfd_tunnel/tun_mine/configurations"):
                return (status: 200, json: ["success": true, "result": [:]])
            case ("GET", "/client/v4/zones/zone_1/dns_records"):
                return (status: 200, json: ["success": true, "result": []])
            case ("POST", "/client/v4/zones/zone_1/dns_records"):
                return (
                    status: 200,
                    json: [
                        "success": true,
                        "result": [
                            "id": "dns_node", "type": "CNAME", "name": "mac-a.imcp.dev",
                            "content": "tun_mine.cfargotunnel.com", "proxied": true,
                        ],
                    ]
                )
            case ("GET", "/client/v4/accounts/acc_1/cfd_tunnel/tun_mine/token"):
                return (status: 200, json: ["success": true, "result": "run_token"])
            default:
                XCTFail("Unexpected \(method) \(path)")
                return (status: 404, json: ["success": false])
            }
        }
        let client = CloudflareAPIClient(apiToken: "cf_secret", transport: recorder.transport)
        let result = try await client.provisionTunnel(
            accountID: "acc_1",
            zoneID: "zone_1",
            hostname: "imcp.amesvt.com",
            tunnelName: "imcp-mac",
            localPort: 60000,
            dnsClaim: .skip,
            nodeHostname: (hostname: "mac-a.imcp.dev", zoneID: "zone_1")
        )
        XCTAssertEqual(result.hostname, "imcp.amesvt.com")

        let dnsCalls = recorder.calls.filter { $0.path.hasSuffix("/dns_records") || $0.path.contains("/dns_records/") }
        XCTAssertFalse(dnsCalls.contains { ($0.query ?? "").contains("imcp.amesvt.com") })
        XCTAssertEqual(dnsCalls.filter { $0.method == "POST" }.count, 1)
        XCTAssertEqual(dnsCalls.first { $0.method == "POST" }?.jsonBody?["name"] as? String, "mac-a.imcp.dev")
        XCTAssertFalse(dnsCalls.contains { $0.method == "PUT" })

        let hostnames = recorder.calls
            .filter { $0.method == "PUT" && $0.path.hasSuffix("/configurations") }
            .compactMap { ($0.jsonBody?["config"] as? [String: Any])?["ingress"] as? [[String: Any]] }
            .flatMap { $0.compactMap { $0["hostname"] as? String } }
        XCTAssertTrue(hostnames.contains("imcp.amesvt.com"), "\(hostnames)")
        XCTAssertTrue(hostnames.contains("mac-a.imcp.dev"), "\(hostnames)")
    }

    func testReadsCloudflaredReadiness() {
        let log = "2026-12-22T14:00:00Z INF Starting metrics server on 127.0.0.1:20241/metrics\n"
        XCTAssertEqual(CloudflaredReadiness.port(inLog: log), 20241)
        XCTAssertNil(CloudflaredReadiness.port(inLog: "INF Starting metrics server on 127.0.0.1:20"))

        func answer(_ status: String, _ body: String) -> String {
            "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\n\r\n\(body)"
        }
        XCTAssertEqual(CloudflaredReadiness.parse(answer("200 OK", #"{"status":200,"readyConnections":4}"#)), true)
        XCTAssertEqual(
            CloudflaredReadiness.parse(answer("503 Service Unavailable", #"{"status":503,"readyConnections":0}"#)),
            false
        )
        // Another program may have taken the port.
        XCTAssertNil(CloudflaredReadiness.parse(answer("200 OK", "hello")))
        XCTAssertNil(CloudflaredReadiness.parse(answer("404 Not Found", "404 page not found")))
    }

    @MainActor
    func testControllerLoginProvisionConnectAndDisconnect() async throws {
        let suite = "CloudflareTests.\(UUID())"
        let defaults = try XCTUnwrap(TestDefaults.suite(named: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }

        let recorder = MockCloudflareTransport { request in
            let method = request.httpMethod ?? ""
            let path = request.url?.path ?? ""
            switch (method, path) {
            case ("GET", "/client/v4/zones"):
                return (
                    status: 200,
                    json: [
                        "success": true,
                        "result": [
                            [
                                "id": "zone_1",
                                "name": "amesvt.com",
                                "status": "active",
                                "account": ["id": "acc_1", "name": "Ames"],
                            ],
                            [
                                "id": "zone_2",
                                "name": "ames.consulting",
                                "status": "active",
                                "account": ["id": "acc_1", "name": "Ames"],
                            ],
                        ],
                    ]
                )
            case ("GET", "/client/v4/accounts/acc_1/cfd_tunnel"):
                return (status: 200, json: ["success": true, "result": []])
            case ("POST", "/client/v4/accounts/acc_1/cfd_tunnel"):
                return (
                    status: 200,
                    json: [
                        "success": true,
                        "result": [
                            "id": "tun_mac",
                            "name": "imcp-test-mac",
                            "status": "inactive",
                            "config_src": "cloudflare",
                        ],
                    ]
                )
            case ("GET", "/client/v4/accounts/acc_1/cfd_tunnel/tun_mac/configurations"):
                return (status: 200, json: ["success": true, "result": ["config": ["ingress": []]]])
            case ("PUT", "/client/v4/accounts/acc_1/cfd_tunnel/tun_mac/configurations"):
                return (status: 200, json: ["success": true, "result": [:]])
            case ("GET", "/client/v4/zones/zone_2/dns_records"):
                return (status: 200, json: ["success": true, "result": []])
            case ("POST", "/client/v4/zones/zone_2/dns_records"):
                return (
                    status: 200,
                    json: [
                        "success": true,
                        "result": [
                            "id": "rec_2",
                            "type": "CNAME",
                            "name": "imcp.ames.consulting",
                            "content": "tun_mac.cfargotunnel.com",
                            "proxied": true,
                        ],
                    ]
                )
            case ("GET", "/client/v4/accounts/acc_1/cfd_tunnel/tun_mac/token"):
                return (status: 200, json: ["success": true, "result": "cf_run_token"])
            default:
                XCTFail("Unexpected \(method) \(path)")
                return (status: 404, json: ["success": false])
            }
        }

        let runner = FakeCloudflareProcessRunner()
        let secrets = InMemoryCloudflareSecretStorage()
        let controller = CloudflareTunnelController(
            secretStorage: secrets,
            defaults: defaults,
            httpTransport: recorder.transport,
            processRunner: runner,
            containerCertURL: URL(fileURLWithPath: "/nonexistent/cert.pem"),
            certSearchURLs: [],
            computerName: "Test Mac",
            timing: .init(
                whileDown: .milliseconds(10),
                whileUp: .milliseconds(10),
                untilUnknown: .milliseconds(200),
                untilFailure: .milliseconds(200)
            )
        )
        XCTAssertEqual(controller.defaultTunnelName, "imcp-test-mac")
        XCTAssertEqual(controller.state, .off)

        let requestedHost = LockedBox<String?>(nil)
        controller.onActiveHostnameChanged = { requestedHost.value = $0 }

        await controller.logIn(credentialInput: "api_token_123")
        XCTAssertEqual(controller.zones.map(\.name), ["amesvt.com", "ames.consulting"])
        XCTAssertEqual(controller.hostnameDraft, "imcp.amesvt.com")

        // Switching the zone updates the suggested hostname prefix cleanly.
        controller.selectedZoneID = "zone_2"
        XCTAssertEqual(controller.hostnameDraft, "imcp.ames.consulting")

        XCTAssertNil(controller.isTunnelReady)
        await controller.provisionAndConnect()
        XCTAssertEqual(requestedHost.value, "imcp.ames.consulting")

        // A process that runs without a connection isn't shown as connected.
        runner.ready.value = false
        // Simulate RemoteAccessServer starting LoopbackListener on port 55123.
        controller.handleLoopbackPortChange(55123)
        try await waitUntil {
            if case .failed = await controller.state { return true }
            return false
        }
        XCTAssertEqual(controller.isTunnelReady, false)

        runner.ready.value = true
        try await waitUntil { await controller.isTunnelReady == true }

        XCTAssertEqual(
            controller.state,
            .connected(
                url: "https://imcp.ames.consulting/mcp",
                tunnelName: "imcp-test-mac",
                tunnelID: "tun_mac"
            )
        )
        runner.ready.value = false
        try await waitUntil { await controller.isTunnelReady == false }
        XCTAssertNil(controller.state.activeURL)

        // Without an answer nothing is claimed, and the state stays as it was before readiness was known.
        runner.ready.value = nil
        try await waitUntil { await controller.isTunnelReady == nil }
        XCTAssertNotNil(controller.state.activeURL)
        XCTAssertEqual(runner.startedTokens, ["cf_run_token"])

        controller.disconnect()
        XCTAssertNil(requestedHost.value)
        XCTAssertEqual(controller.state, .ready)
        XCTAssertEqual(runner.terminatedCount, 1)
    }

    @MainActor
    func testLoggingOutLastsUntilTheNextSignIn() async throws {
        let suite = "CloudflareTests.\(UUID())"
        let defaults = try XCTUnwrap(TestDefaults.suite(named: suite))
        let folder = FileManager.default.temporaryDirectory.appending(path: suite)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        let certs = (container: folder.appending(path: "cert.pem"), own: folder.appending(path: "own.pem"))
        for url in [certs.container, certs.own] {
            try Self.makeCertPEM(accountID: "acc", zoneID: "zone", apiToken: "api")
                .write(to: url, atomically: true, encoding: .utf8)
        }
        let secrets = InMemoryCloudflareSecretStorage()
        let api = cloudflareAPI(token: LockedBox("token"))
        func launch() -> CloudflareTunnelController {
            CloudflareTunnelController(
                secretStorage: secrets,
                defaults: defaults,
                httpTransport: api.transport,
                processRunner: FakeCloudflareProcessRunner(),
                containerCertURL: certs.container,
                certSearchURLs: [certs.container, certs.own],
                computerName: "Test Mac"
            )
        }
        let first = launch()
        XCTAssertNotNil(first.account)
        first.logOut()
        XCTAssertFalse(FileManager.default.fileExists(atPath: certs.container.path))

        let second = launch()
        XCTAssertNil(second.account)
        XCTAssertNil(try secrets.load())
        // The person's own certificate is offered, not used.
        XCTAssertEqual(second.detectedCertURL, certs.own)

        await second.useDetectedCert()
        XCTAssertNotNil(second.account)
        try secrets.clear()
        XCTAssertNotNil(launch().account)
    }

    // MARK: Starting without Cloudflare's API

    /// Answers like Cloudflare with one zone and one tunnel, whose run token is `token`. Fails while that is `nil`.
    private func cloudflareAPI(token: LockedBox<String?>) -> MockCloudflareTransport {
        MockCloudflareTransport { request in
            guard let token = token.value else { throw URLError(.timedOut) }
            let path = request.url?.path ?? ""
            let result: Any
            if path.hasSuffix("/zones") {
                result = [
                    ["id": "zone", "name": "example.com", "status": "active", "account": ["id": "acc", "name": "A"]]
                ]
            } else if path.hasSuffix("/cfd_tunnel") {
                result = [["id": "tun", "name": "imcp-test-mac", "status": "healthy", "config_src": "cloudflare"]]
            } else if path.hasSuffix("/token") {
                result = token
            } else if path.hasSuffix("/dns_records") {
                result = [
                    [
                        "id": "rec", "type": "CNAME", "name": "imcp.example.com",
                        "content": "tun.cfargotunnel.com", "proxied": true,
                    ]
                ]
            } else {
                result = ["config": ["ingress": []]]
            }
            return (200, ["success": true, "result": result])
        }
    }

    /// A Mac that restarts with a tunnel that was set up for port 5000.
    @MainActor
    private func restartedController(
        api: MockCloudflareTransport,
        runner: FakeCloudflareProcessRunner,
        secrets: InMemoryCloudflareSecretStorage,
        untilChecked: Duration,
        legacyHostnames: [String] = []
    ) throws -> CloudflareTunnelController {
        let suite = "CloudflareTests.\(UUID())"
        let defaults = try XCTUnwrap(TestDefaults.suite(named: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "cloudflareTunnelEnabled")
        defaults.set("imcp.example.com", forKey: "cloudflareTunnelHostname")
        defaults.set(legacyHostnames, forKey: "cloudflareLegacyHostnames")
        try secrets.save(CloudflareAccount(accountID: "acc", zoneID: "zone", apiToken: "api"))
        try secrets.saveTunnel(
            CloudflareSavedTunnel(
                setup: .init(
                    accountID: "acc",
                    hostname: "imcp.example.com",
                    nodeHostname: nil,
                    legacyHostnames: legacyHostnames,
                    localPort: 5000
                ),
                tunnelID: "tun",
                tunnelName: "imcp-test-mac",
                runToken: "saved"
            )
        )
        return CloudflareTunnelController(
            secretStorage: secrets,
            defaults: defaults,
            httpTransport: api.transport,
            processRunner: runner,
            containerCertURL: URL(fileURLWithPath: "/nonexistent/cert.pem"),
            certSearchURLs: [],
            computerName: "Test Mac",
            timing: .init(whileDown: .milliseconds(10), whileUp: .milliseconds(10), untilChecked: [untilChecked])
        )
    }

    @MainActor
    func testAliasesAreOldAddressesAndNeverThisMacsOwn() throws {
        let controller = try restartedController(
            api: cloudflareAPI(token: LockedBox(nil)),
            runner: FakeCloudflareProcessRunner(),
            secrets: InMemoryCloudflareSecretStorage(),
            untilChecked: .seconds(600),
            legacyHostnames: ["Old.example.com", "mac.example.com", "imcp.example.com"]
        )
        XCTAssertEqual(controller.activeAliasHostnames, ["old.example.com", "mac.example.com"])

        controller.configureHub(nodeHostname: "mac.example.com")
        XCTAssertEqual(controller.activeNodeHostname, "mac.example.com")
        XCTAssertEqual(controller.activeAliasHostnames, ["old.example.com"])

        controller.disconnect()
        XCTAssertEqual(controller.activeAliasHostnames, [])
    }

    @MainActor
    func testAFormErrorStaysBesideATunnelThatKeepsRunning() async throws {
        let runner = FakeCloudflareProcessRunner()
        let token = LockedBox<String?>("saved")
        let controller = try restartedController(
            api: cloudflareAPI(token: token),
            runner: runner,
            secrets: InMemoryCloudflareSecretStorage(),
            untilChecked: .seconds(600)
        )
        let url = "https://imcp.example.com/mcp"
        controller.handleLoopbackPortChange(5000)
        try await waitUntil { await !controller.zones.isEmpty }
        try await waitUntil { await controller.state.activeURL == url }

        controller.hostnameDraft = ""
        await controller.provisionAndConnect()
        XCTAssertEqual(controller.state.activeURL, url)
        // Long enough for several looks at the tunnel.
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(controller.formError, CloudflareError.invalidHostname.localizedDescription)
        XCTAssertEqual(controller.state.activeURL, url)

        // Another address makes the error about the old one go away.
        controller.hostnameDraft = "imcp.example.com"
        XCTAssertNil(controller.formError)

        token.value = nil
        await controller.logIn(credentialInput: "api_token_123")
        XCTAssertEqual(controller.state.activeURL, url)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNotNil(controller.formError)
        XCTAssertEqual(controller.state.activeURL, url)
        XCTAssertEqual(runner.startedTokens, ["saved"])
        XCTAssertEqual(runner.terminatedCount, 0)

        token.value = "saved"
        await controller.logIn(credentialInput: "api_token_123")
        XCTAssertNil(controller.formError)

        // A tunnel that is really gone still shows as failed.
        runner.exit()
        try await waitUntil {
            if case .failed = await controller.state { return true }
            return false
        }
        XCTAssertNil(controller.formError)
        controller.disconnect()
    }

    @MainActor
    func testASignInThatFailsLeavesTheTunnelStateAlone() async throws {
        let suite = "CloudflareTests.\(UUID())"
        let defaults = try XCTUnwrap(TestDefaults.suite(named: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let token = LockedBox<String?>(nil)
        let controller = CloudflareTunnelController(
            secretStorage: InMemoryCloudflareSecretStorage(),
            defaults: defaults,
            httpTransport: cloudflareAPI(token: token).transport,
            processRunner: FakeCloudflareProcessRunner(),
            containerCertURL: URL(fileURLWithPath: "/nonexistent/cert.pem"),
            certSearchURLs: [],
            computerName: "Test Mac"
        )
        let missingToken = CloudflareError.missingToken.localizedDescription
        await controller.logInWithBrowser()
        XCTAssertEqual(controller.formError, CloudflareError.loginFailed("cancelled").localizedDescription)
        XCTAssertEqual(controller.state, .off)
        await controller.useDetectedCert()
        XCTAssertEqual(controller.formError, "No cert.pem file was found.")
        await controller.logIn(credentialInput: " ")
        XCTAssertEqual(controller.formError, missingToken)
        await controller.logIn(credentialInput: "{}")
        XCTAssertNotNil(controller.formError)
        XCTAssertNotEqual(controller.formError, missingToken)
        await controller.provisionAndConnect()
        XCTAssertEqual(controller.formError, missingToken)
        XCTAssertEqual(controller.state, .off)
        controller.disconnect()
        XCTAssertNil(controller.formError)

        // The account is saved, but its domains can't be read.
        let cert = try Self.makeCertPEM(accountID: "acc", zoneID: "zone", apiToken: "api")
        await controller.logIn(credentialInput: cert)
        XCTAssertNotNil(controller.account)
        XCTAssertNotNil(controller.formError)
        XCTAssertEqual(controller.state, .ready)
        token.value = "fresh"
        await controller.refreshZones()
        XCTAssertNil(controller.formError)
        XCTAssertEqual(controller.state, .ready)
    }

    @MainActor
    func testASavedTunnelStartsWhileTheAPIIsDownAndOnlyOnItsOwnPort() async throws {
        let runner = FakeCloudflareProcessRunner()
        let controller = try restartedController(
            api: cloudflareAPI(token: LockedBox(nil)),
            runner: runner,
            secrets: InMemoryCloudflareSecretStorage(),
            untilChecked: .milliseconds(10)
        )
        controller.handleLoopbackPortChange(5000)
        try await waitUntil { await controller.isTunnelReady == true }
        // Neither the failed zone list nor the failed checks take it down.
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(controller.state.activeURL, "https://imcp.example.com/mcp")
        XCTAssertEqual(runner.startedTokens, ["saved"])
        XCTAssertEqual(runner.terminatedCount, 0)

        // The tunnel at Cloudflare still leads to port 5000, which another program could hold now.
        controller.handleLoopbackPortChange(5001)
        try await waitUntil { await controller.state.activeURL == nil }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(runner.startedTokens, ["saved"])
        XCTAssertEqual(runner.terminatedCount, 1)
    }

    @MainActor
    func testASavedTunnelIsReplacedWhenCloudflareHasAnotherToken() async throws {
        let runner = FakeCloudflareProcessRunner()
        let secrets = InMemoryCloudflareSecretStorage()
        let token = LockedBox<String?>(nil)
        let controller = try restartedController(
            api: cloudflareAPI(token: token),
            runner: runner,
            secrets: secrets,
            untilChecked: .milliseconds(10)
        )
        controller.handleLoopbackPortChange(5000)
        try await waitUntil { runner.startedTokens == ["saved"] }
        token.value = "fresh"
        try await waitUntil { runner.startedTokens == ["saved", "fresh"] }
        XCTAssertEqual(try secrets.loadTunnel()?.runToken, "fresh")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(runner.startedTokens, ["saved", "fresh"])

        controller.logOut()
        XCTAssertNil(try secrets.loadTunnel())
    }

    @MainActor
    func testReportingTheSamePortAgainLeavesTheTunnelRunning() async throws {
        let runner = FakeCloudflareProcessRunner()
        let controller = try restartedController(
            api: cloudflareAPI(token: LockedBox("saved")),
            runner: runner,
            secrets: InMemoryCloudflareSecretStorage(),
            untilChecked: .seconds(600)
        )
        controller.handleLoopbackPortChange(5000)
        try await waitUntil { await controller.isTunnelReady == true }
        controller.handleLoopbackPortChange(5000)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(runner.terminatedCount, 0)
        XCTAssertEqual(runner.startedTokens, ["saved"])

        // Back on its port before the move began: the tunnel must not follow the port in between.
        controller.handleLoopbackPortChange(6000)
        controller.handleLoopbackPortChange(5000)
        try await waitUntil { runner.startedTokens == ["saved", "saved"] }
        controller.handleLoopbackPortChange(5000)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(runner.startedTokens, ["saved", "saved"])

        // This Mac's own address in the hub has to reach Cloudflare, so the tunnel is set up again.
        controller.configureHub(nodeHostname: "mac.example.com")
        try await waitUntil { runner.startedTokens == ["saved", "saved", "saved"] }
        XCTAssertEqual(runner.terminatedCount, 2)
        controller.disconnect()
    }

    @MainActor
    func testTurningTheTunnelOnDuringAnOutageFallsBackToTheSavedSetup() async throws {
        let runner = FakeCloudflareProcessRunner()
        let token = LockedBox<String?>("saved")
        let controller = try restartedController(
            api: cloudflareAPI(token: token),
            runner: runner,
            secrets: InMemoryCloudflareSecretStorage(),
            untilChecked: .seconds(600)
        )
        controller.handleLoopbackPortChange(5000)
        try await waitUntil { await !controller.zones.isEmpty && runner.startedTokens == ["saved"] }
        token.value = nil
        await controller.provisionAndConnect()
        XCTAssertNil(controller.state.activeURL)
        try await waitUntil { runner.startedTokens == ["saved", "saved"] }
        controller.disconnect()
    }

    @MainActor
    func testASavedTunnelThatExitsSoonIsSetUpAgain() async throws {
        let runner = FakeCloudflareProcessRunner()
        let controller = try restartedController(
            api: cloudflareAPI(token: LockedBox("fresh")),
            runner: runner,
            secrets: InMemoryCloudflareSecretStorage(),
            untilChecked: .seconds(600)
        )
        controller.handleLoopbackPortChange(5000)
        try await waitUntil { runner.startedTokens == ["saved"] }
        runner.exit()
        try await waitUntil { runner.startedTokens == ["saved", "fresh"] }
        controller.disconnect()
    }
}

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ value: Value) { storage = value }

    var value: Value {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
}

private final class MockCloudflareTransport: @unchecked Sendable {
    struct Call: Sendable {
        let method: String
        let path: String
        let query: String?
        let bodyData: Data?

        var jsonBody: [String: Any]? {
            guard let bodyData else { return nil }
            return try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]
        }
    }

    private let lock = NSLock()
    private var _calls: [Call] = []
    private let handler: @Sendable (URLRequest) throws -> (status: Int, json: Any)

    init(handler: @escaping @Sendable (URLRequest) throws -> (status: Int, json: Any)) {
        self.handler = handler
    }

    var calls: [Call] { lock.withLock { _calls } }

    var transport: CloudflareAPIClient.HTTPTransport {
        { [self] request in
            let call = Call(
                method: request.httpMethod ?? "GET",
                path: request.url?.path ?? "",
                query: request.url?.query,
                bodyData: request.httpBody
            )
            lock.withLock { _calls.append(call) }
            let (status, json) = try handler(request)
            let data = try JSONSerialization.data(withJSONObject: json)
            let response = HTTPURLResponse(
                url: request.url ?? CloudflareAPIClient.baseURL,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (data, response)
        }
    }
}

private final class FakeCloudflareProcessRunner: CloudflareProcessRunner, @unchecked Sendable {
    private final class Handle: CloudflareProcessHandle, @unchecked Sendable {
        let onTerminate: @Sendable () -> Void
        let ready: @Sendable () -> Bool?
        init(onTerminate: @escaping @Sendable () -> Void, ready: @escaping @Sendable () -> Bool?) {
            self.onTerminate = onTerminate
            self.ready = ready
        }
        func terminate() { onTerminate() }
        func isReady() async -> Bool? { ready() }
    }

    private let lock = NSLock()
    private var _startedTokens: [String] = []
    private var _terminatedCount = 0
    private var onExit: (@Sendable (Int32, String) -> Void)?
    var browserAccount: CloudflareAccount?
    /// What each process that it starts says about its connection to Cloudflare.
    let ready = LockedBox<Bool?>(true)

    var startedTokens: [String] { lock.withLock { _startedTokens } }
    var terminatedCount: Int { lock.withLock { _terminatedCount } }

    /// Ends the running process as if it had stopped by itself.
    func exit() { lock.withLock { onExit }?(1, "gone") }

    func findBinary() -> URL? {
        URL(fileURLWithPath: "/opt/homebrew/bin/cloudflared")
    }

    func runBrowserLogin(origincertURL: URL) async throws -> CloudflareAccount {
        if let browserAccount { return browserAccount }
        throw CloudflareError.loginFailed("cancelled")
    }

    func startTunnel(
        runToken: String,
        onExit: @escaping @Sendable (Int32, String) -> Void
    ) throws -> any CloudflareProcessHandle {
        lock.withLock {
            _startedTokens.append(runToken)
            self.onExit = onExit
        }
        return Handle(
            onTerminate: { [self] in lock.withLock { _terminatedCount += 1 } },
            ready: { [ready] in ready.value }
        )
    }
}

/// Waits for a condition that another task makes true.
private func waitUntil(
    timeout: Duration = .seconds(5),
    file: StaticString = #filePath,
    line: UInt = #line,
    _ condition: @Sendable () async -> Bool
) async throws {
    let deadline = ContinuousClock.now + timeout
    while await !condition() {
        guard ContinuousClock.now < deadline else {
            XCTFail("Timed out", file: file, line: line)
            return
        }
        try await Task.sleep(for: .milliseconds(10))
    }
}

extension RemoteAccessServer {
    /// A server whose node can't start, for tests that call `respond(to:from:)` directly.
    static func forTesting(
        tokenStore: AccessTokenStore,
        idleSessionTimeout: TimeInterval = RemoteAccessServer.sessionIdleTimeout,
        toolListDigest: (@Sendable (UUID) async -> String?)? = nil,
        toolListDefaults: UserDefaults = .standard,
        sessionRecords: RemoteSessionRecords? = nil,
        makeSessionServer: @escaping @Sendable (UUID) async -> MCP.Server?
    ) -> RemoteAccessServer {
        RemoteAccessServer(
            tokenStore: tokenStore,
            stateDirectory: URL(filePath: "/nonexistent/Tailscale"),
            makeNode: { _ in throw CancellationError() },
            makeSessionServer: makeSessionServer,
            toolListDigest: toolListDigest,
            toolListDefaults: toolListDefaults,
            sessionRecords: sessionRecords,
            idleSessionTimeout: idleSessionTimeout
        )
    }
}

/// A list that tasks append to and tests read.
private final class LockedList<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var elements: [Element] = []

    var all: [Element] { lock.withLock { elements } }
    var last: Element? { lock.withLock { elements.last } }

    func append(_ element: Element) {
        lock.withLock { elements.append(element) }
    }
}

private typealias StateLog = LockedList<RemoteAccessServer.State>
private typealias ConfigurationLog = LockedList<TailnetNodeConfiguration>

/// A node on a pretend tailnet, with peers at fixed addresses.
private final class FakeTailnetNode: TailnetNode, @unchecked Sendable {
    private let lock = NSLock()
    private var _state: TailnetStatus.State
    private var peers: [String: TailnetPeer]
    private var listeners: [FakeTailnetListener] = []
    private var _listenedAddresses: [String] = []
    private var _logoutCount = 0
    private var _closeCount = 0
    private var _funnelPorts: [UInt16] = []
    private var _disableFunnelCount = 0
    /// The error that `enableFunnel` throws, such as when the tailnet's policy doesn't allow Funnel.
    var funnelError: Error?
    private var _funnelCapabilityGranted: Bool?
    /// Whether the tailnet's policy allows Funnel, as the node's status says.
    var funnelCapabilityGranted: Bool? {
        get { lock.withLock { _funnelCapabilityGranted } }
        set { lock.withLock { _funnelCapabilityGranted = newValue } }
    }

    init(state: TailnetStatus.State, peers: [String: TailnetPeer]) {
        _state = state
        self.peers = peers
    }

    var state: TailnetStatus.State {
        get { lock.withLock { _state } }
        set { lock.withLock { _state = newValue } }
    }
    var listenedAddresses: [String] { lock.withLock { _listenedAddresses } }
    var logoutCount: Int { lock.withLock { _logoutCount } }
    var closeCount: Int { lock.withLock { _closeCount } }
    var funnelPorts: [UInt16] { lock.withLock { _funnelPorts } }
    var disableFunnelCount: Int { lock.withLock { _disableFunnelCount } }

    private var holdEnable = false
    private var enableWaiters: [CheckedContinuation<Void, Never>] = []
    private var _funnelEvents: [String] = []
    var funnelEvents: [String] { lock.withLock { _funnelEvents } }

    /// Makes `enableFunnel` wait until `releaseFunnelEnable()`.
    func holdFunnelEnable() { lock.withLock { holdEnable = true } }

    func releaseFunnelEnable() {
        let waiters = lock.withLock {
            holdEnable = false
            defer { enableWaiters.removeAll() }
            return enableWaiters
        }
        for waiter in waiters { waiter.resume() }
    }

    func enableFunnel(localPort: UInt16) async throws -> String {
        lock.withLock { _funnelEvents.append("enable-started") }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let hold = lock.withLock {
                if holdEnable { enableWaiters.append(continuation) }
                return holdEnable
            }
            if !hold { continuation.resume() }
        }
        if let funnelError { throw funnelError }
        lock.withLock {
            _funnelPorts.append(localPort)
            _funnelEvents.append("enable-finished")
        }
        return "Mac-iMCP.example.ts.net."
    }

    func disableFunnel() async throws {
        lock.withLock {
            _disableFunnelCount += 1
            _funnelEvents.append("disable")
        }
    }

    func status() async throws -> TailnetStatus {
        TailnetStatus(state: state, funnelCapabilityGranted: funnelCapabilityGranted)
    }

    func whois(_ address: String) async throws -> TailnetPeer {
        guard let peer = lock.withLock({ peers[address] }) else { throw URLError(.cannotFindHost) }
        return peer
    }

    /// Changes the device at an address, such as when its owner or tags change.
    func setPeer(_ peer: TailnetPeer?, at address: String) {
        lock.withLock { peers[address] = peer }
    }

    func listen(on address: String, port: UInt16) async throws -> any TailnetListener {
        let listener = FakeTailnetListener()
        lock.withLock {
            listeners.append(listener)
            _listenedAddresses.append("\(address):\(port)")
        }
        return listener
    }

    func logout() async throws {
        lock.withLock {
            _logoutCount += 1
            _state = .needsLogin(nil)
        }
    }

    func close() async {
        let listeners = lock.withLock {
            _closeCount += 1
            return self.listeners
        }
        for listener in listeners { listener.finish() }
    }

    /// Opens a connection from a peer, sends the bytes,
    /// and returns everything that the server sends before it closes the connection.
    func connect(from address: String, sending request: Data) async throws -> String {
        let listener = try XCTUnwrap(lock.withLock { listeners.last })
        let connection = FakeTailnetConnection(remoteAddress: address, request: request)
        listener.yield(connection)
        return String(decoding: await connection.output(), as: UTF8.self)
    }

    /// Opens a connection that stays open for more requests.
    func open(from address: String) throws -> OpenTailnetConnection {
        let listener = try XCTUnwrap(lock.withLock { listeners.last })
        let connection = OpenTailnetConnection(remoteAddress: address)
        listener.yield(connection)
        return connection
    }
}

/// A connection whose peer sends one byte every 50 ms and never finishes a request.
private final class TrickleConnection: TailnetConnection, @unchecked Sendable {
    let remoteAddress: String? = nil
    /// Whether the peer keeps sending a byte at a time. If not, it sends nothing.
    private let trickles: Bool

    init(trickles: Bool = true) { self.trickles = trickles }
    private let lock = NSLock()
    private var _isClosed = false
    var isClosed: Bool { lock.withLock { _isClosed } }

    func receive(timeout: Duration) async throws -> Data {
        let delay = Duration.milliseconds(50)
        if !trickles || timeout < delay {
            try await Task.sleep(for: timeout)
            throw POSIXError(.ETIMEDOUT)
        }
        try await Task.sleep(for: delay)
        return Data("x".utf8)
    }

    func send(_ data: Data, timeout: Duration) async throws {}

    func close() async { lock.withLock { _isClosed = true } }
}

/// A connection whose peer sends requests when the test asks it to.
private final class OpenTailnetConnection: TailnetConnection, @unchecked Sendable {
    let remoteAddress: String?
    private let continuation: AsyncStream<Data>.Continuation
    private let lock = NSLock()
    private var iterator: AsyncStream<Data>.AsyncIterator?
    private var sent = Data()
    private var _isClosed = false

    init(remoteAddress: String) {
        self.remoteAddress = remoteAddress
        let (stream, continuation) = AsyncStream<Data>.makeStream()
        self.continuation = continuation
        iterator = stream.makeAsyncIterator()
    }

    var output: String { lock.withLock { String(decoding: sent, as: UTF8.self) } }
    var isClosed: Bool { lock.withLock { _isClosed } }

    func write(_ request: Data) { continuation.yield(request) }

    func receive(timeout: Duration) async throws -> Data {
        // Only the server's connection task calls this, one call at a time.
        var iterator = lock.withLock { self.iterator }
        let next = await iterator?.next()
        lock.withLock { self.iterator = iterator }
        return next ?? Data()
    }

    func send(_ data: Data, timeout: Duration) async throws {
        try lock.withLock {
            guard !_isClosed else { throw CancellationError() }
            sent.append(data)
        }
    }

    func close() async {
        lock.withLock { _isClosed = true }
        continuation.finish()
    }
}

/// A listener on a pretend 127.0.0.1 port, where Funnel forwards public connections.
private final class FakeLocalListener: LocalForwardListener, @unchecked Sendable {
    let port: UInt16
    private let inner = FakeTailnetListener()
    private let lock = NSLock()
    private var _shutdownCount = 0

    init(port: UInt16 = 54321) { self.port = port }

    var shutdownCount: Int { lock.withLock { _shutdownCount } }

    func accept() async throws -> any TailnetConnection { try await inner.accept() }

    /// Hands the server a forwarded connection that the test controls.
    func yield(_ connection: any TailnetConnection) { inner.yield(connection) }

    func shutdown() {
        lock.withLock { _shutdownCount += 1 }
        inner.finish()
    }

    /// Sends the bytes as a forwarded connection, which has no address,
    /// and returns what the server sends before it closes the connection.
    func connect(sending request: Data) async -> String {
        let connection = FakeTailnetConnection(remoteAddress: nil, request: request)
        inner.yield(connection)
        return String(decoding: await connection.output(), as: UTF8.self)
    }
}

private final class FakeTailnetListener: TailnetListener, @unchecked Sendable {
    private let stream: AsyncStream<any TailnetConnection>
    private let continuation: AsyncStream<any TailnetConnection>.Continuation
    private let lock = NSLock()
    private var iterator: AsyncStream<any TailnetConnection>.AsyncIterator?

    init() {
        (stream, continuation) = AsyncStream.makeStream()
        iterator = stream.makeAsyncIterator()
    }

    func yield(_ connection: any TailnetConnection) { continuation.yield(connection) }
    func finish() { continuation.finish() }

    func accept() async throws -> any TailnetConnection {
        // Only the server's accept loop calls this, one call at a time.
        var iterator = lock.withLock { self.iterator }
        let next = await iterator?.next()
        lock.withLock { self.iterator = iterator }
        guard let next else { throw CancellationError() }
        return next
    }
}

/// A connection whose peer sends one request, then closes its side.
private final class FakeTailnetConnection: TailnetConnection, @unchecked Sendable {
    let remoteAddress: String?
    private let lock = NSLock()
    private var inbound: Data?
    private var sent = Data()
    private var isClosed = false
    private var closeWaiters: [CheckedContinuation<Data, Never>] = []

    init(remoteAddress: String?, request: Data) {
        self.remoteAddress = remoteAddress
        inbound = request
    }

    func receive(timeout: Duration) async throws -> Data {
        lock.withLock {
            defer { inbound = nil }
            return inbound ?? Data()
        }
    }

    func send(_ data: Data, timeout: Duration) async throws {
        try lock.withLock {
            guard !isClosed else { throw CancellationError() }
            sent.append(data)
        }
    }

    func close() async {
        let (waiters, data) = lock.withLock {
            isClosed = true
            defer { closeWaiters.removeAll() }
            return (closeWaiters, sent)
        }
        for waiter in waiters { waiter.resume(returning: data) }
    }

    /// The bytes that the server sent, once it closes the connection.
    func output() async -> Data {
        await withCheckedContinuation { continuation in
            let data: Data? = lock.withLock {
                if isClosed { return sent }
                closeWaiters.append(continuation)
                return nil
            }
            if let data { continuation.resume(returning: data) }
        }
    }
}

final class SiriWritesTests: XCTestCase {
    private let device = "phone-1"
    private let key = SymmetricKey(size: .bits256)
    private let arguments: [String: Value] = ["recipient": .string("+15555550100"), "text": .string("On my way")]

    private func makeDefaults(allowed: Bool) -> UserDefaults {
        let name = "SiriWritesTests.\(UUID().uuidString)"
        let defaults = TestDefaults.suite(named: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        SiriWrites.setAllowed(allowed, for: device, defaults: defaults)
        return defaults
    }

    private func meta(_ confirmation: SiriWriteConfirmation) -> Metadata {
        Metadata(fields: [SiriWriteConfirmation.metaKey: confirmation.metaValue])
    }

    private func verify(
        _ confirmation: SiriWriteConfirmation?,
        tool: String = "messages_send",
        arguments: [String: Value]? = nil,
        defaults: UserDefaults,
        key: SymmetricKey? = nil,
        ledger: SiriConfirmationLedger = SiriConfirmationLedger(),
        now: Date = Date()
    ) async -> Bool {
        let held = key ?? self.key
        return await SiriWrites.verify(
            tool: tool,
            arguments: arguments ?? self.arguments,
            meta: confirmation.map(meta),
            device: device,
            defaults: defaults,
            key: held,
            ledger: ledger,
            now: now
        )
    }

    func testAConfirmedChangeRunsOnce() async {
        let defaults = makeDefaults(allowed: true)
        let ledger = SiriConfirmationLedger()
        let confirmation = SiriWriteConfirmation.make(
            tool: "messages_send",
            arguments: SiriWriteConfirmation.asReceived(arguments),
            device: device,
            key: key
        )
        let first = await verify(confirmation, defaults: defaults, ledger: ledger)
        XCTAssertTrue(first)
        let replay = await verify(confirmation, defaults: defaults, ledger: ledger)
        XCTAssertFalse(replay, "A confirmation ran a second call.")
    }

    func testAConfirmationCoversOnlyItsToolAndArguments() async {
        let defaults = makeDefaults(allowed: true)
        let confirmation = SiriWriteConfirmation.make(
            tool: "messages_send",
            arguments: arguments,
            device: device,
            key: key
        )
        var swapped = arguments
        swapped["recipient"] = .string("+15555550199")
        let otherArguments = await verify(confirmation, arguments: swapped, defaults: defaults)
        XCTAssertFalse(otherArguments)
        let otherTool = await verify(confirmation, tool: "notes_create", defaults: defaults)
        XCTAssertFalse(otherTool)
    }

    func testAnOldOrForgedConfirmationIsRefused() async {
        let defaults = makeDefaults(allowed: true)
        let then = Date().addingTimeInterval(-(SiriWriteConfirmation.lifetime + 5))
        let stale = SiriWriteConfirmation.make(
            tool: "messages_send",
            arguments: arguments,
            device: device,
            key: key,
            now: then
        )
        let isStaleAccepted = await verify(stale, defaults: defaults)
        XCTAssertFalse(isStaleAccepted)

        let forged = SiriWriteConfirmation.make(
            tool: "messages_send",
            arguments: arguments,
            device: device,
            key: SymmetricKey(size: .bits256)
        )
        let isForgedAccepted = await verify(forged, defaults: defaults)
        XCTAssertFalse(isForgedAccepted)
        let isMissingAccepted = await verify(nil, defaults: defaults)
        XCTAssertFalse(isMissingAccepted)
    }

    func testTheDevicesSettingAndPairingAreReadAtCallTime() async {
        let defaults = makeDefaults(allowed: false)
        let confirmation = SiriWriteConfirmation.make(
            tool: "messages_send",
            arguments: arguments,
            device: device,
            key: key
        )
        let isAcceptedWhileOff = await verify(confirmation, defaults: defaults)
        XCTAssertFalse(isAcceptedWhileOff)

        SiriWrites.setAllowed(true, for: device, defaults: defaults)
        let unpaired = await SiriWrites.verify(
            tool: "messages_send",
            arguments: arguments,
            meta: meta(confirmation),
            device: device,
            defaults: defaults,
            key: nil,
            ledger: SiriConfirmationLedger()
        )
        XCTAssertFalse(unpaired)
    }

    func testChangesAreOfferedOnlyWithTheSettingAndNeverForTerminalCapturePhotos() {
        func tool(_ name: String, readOnly: Bool?) -> Tool {
            Tool(
                name: name,
                description: "",
                inputSchema: .object(properties: [:]),
                annotations: .init(readOnlyHint: readOnly)
            ) { _ in "" }
        }
        XCTAssertFalse(SiriToolPolicy.allows(tool("messages_send", readOnly: false)))
        XCTAssertTrue(SiriToolPolicy.allows(tool("messages_send", readOnly: false), writes: true))
        XCTAssertTrue(SiriToolPolicy.allows(tool("notes_create", readOnly: nil), writes: true))
        XCTAssertTrue(SiriToolPolicy.allows(tool("terminal_git", readOnly: true), writes: true))
        XCTAssertFalse(SiriToolPolicy.allows(tool("terminal_git", readOnly: false), writes: true))
        XCTAssertFalse(SiriToolPolicy.allows(tool("capture_take_picture", readOnly: true), writes: true))
        XCTAssertFalse(SiriToolPolicy.allows(tool("photos_fetch", readOnly: true), writes: true))
    }
}
