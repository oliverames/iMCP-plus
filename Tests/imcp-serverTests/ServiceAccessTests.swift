import Foundation
import MCP
import XCTest

/// Tests for the services that the owner lets one AI app use.
final class ServiceAccessTests: XCTestCase {
    private let host = "mac-imcp.example.ts.net"
    private var resource: String { "https://\(host)/mcp" }
    private let redirect = "https://claude.ai/api/mcp/auth_callback"
    // The example from RFC 7636, appendix B.
    private let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
    private let challenge = "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"

    private final class Box<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Value
        init(_ value: Value) { stored = value }
        var value: Value {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }

    private static func tool(_ name: String, reads: Bool) -> Tool {
        Tool(
            name: name,
            description: "Test tool.",
            inputSchema: .object(properties: [:], additionalProperties: false),
            annotations: .init(readOnlyHint: reads, openWorldHint: false)
        ) { _ in "ok" }
    }

    private let notesRead = ServiceAccessTests.tool("notes_read", reads: true)
    private let notesEdit = ServiceAccessTests.tool("notes_edit", reads: false)
    private let mailRead = ServiceAccessTests.tool("mail_read", reads: true)
    private let mailSend = ServiceAccessTests.tool("mail_send", reads: false)
    private let status = ServiceAccessTests.tool("mobile_status", reads: true)

    private func makeIndex() -> ServiceToolIndex {
        let tools = [notesRead, notesEdit, mailRead, mailSend, status]
        return ServiceToolIndex {
            [
                ("NotesService", [tools[0], tools[1]]), ("MailService", [tools[2], tools[3]]),
                ("HealthService", [tools[4]]), ("AlarmsService", [tools[4]]),
            ]
        }
    }

    private func makeAuthority(
        storage: InMemoryOAuthGrantStorage = InMemoryOAuthGrantStorage(),
        clock: Box<Date> = Box(Date(timeIntervalSince1970: 1_800_000_000))
    ) -> OAuthAuthority {
        let authority = OAuthAuthority(
            storage: storage,
            fetchMetadata: { _ in throw URLError(.cannotFindHost) },
            now: { clock.value },
            floodLimits: .none
        )
        authority.setServiceTools(makeIndex())
        return authority
    }

    private func begin(_ authority: OAuthAuthority, client: OAuthClient) throws -> OAuthApprovalRequest {
        try XCTUnwrap(
            authority.beginPending(
                client: client,
                redirectURI: redirect,
                state: "s",
                challenge: challenge,
                resource: resource
            )
        )
    }

    /// Approves an app as the owner would, and returns its grant and tokens.
    private func connect(
        _ authority: OAuthAuthority,
        client existing: OAuthClient? = nil,
        readOnly: Bool = false,
        services: Set<String>?
    ) throws -> (client: OAuthClient, grant: OAuthGrant, tokens: OAuthTokens) {
        let client = try existing ?? authority.register(name: "Claude", redirectURIs: [redirect])
        let request = try begin(authority, client: client)
        let secret = authority.takePollSecret(forPending: request.id)
        authority.setDecision(
            .approved(readOnly: readOnly, services: services, code: request.verificationCode),
            for: request.id
        )
        guard case .approved(_, _, let code) = authority.outcome(ofPending: request.id, pollSecret: secret) else {
            throw URLError(.userAuthenticationRequired)
        }
        let tokens = try authority.exchange(
            code: code,
            clientID: client.id,
            redirectURI: redirect,
            verifier: verifier,
            resource: nil,
            host: host
        )
        return (client, try XCTUnwrap(authority.allGrants.last), tokens)
    }

    private func allowed(_ authority: OAuthAuthority, _ id: UUID) -> [String] {
        [notesRead, notesEdit, mailRead, mailSend, status].filter { authority.allows($0, grant: id) }.map(\.name)
    }

    private let everything = ["notes_read", "notes_edit", "mail_read", "mail_send", "mobile_status"]

    /// The snapshot as an iMCP without service choices sends it on: it drops the field that it doesn't know.
    private func relayedByOlderMac(_ snapshot: OAuthPeerSnapshot) -> OAuthPeerSnapshot {
        var snapshot = snapshot
        for index in snapshot.grants.indices { snapshot.grants[index].serviceAccess = nil }
        return snapshot
    }

    // MARK: Grants saved before service choices

    /// A grant as 2.0.0-beta.12 saved it. It must decode, and allow what it allowed.
    func testAGrantFromBeforeServiceChoicesKeepsItsAccess() throws {
        func saved(_ permissions: String) throws -> OAuthGrant {
            let json = """
                [{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","clientID":"c","clientName":"Claude",
                "redirectHost":"claude.ai","resource":"\(resource)","permissions":\(permissions),
                "createdAt":780000000,"refreshHash":"AQ==","retiredRefreshHashes":[],"refreshUsedAt":780000000}]
                """
            return try XCTUnwrap(JSONDecoder().decode([OAuthGrant].self, from: Data(json.utf8)).first)
        }
        let cases = [
            (#"{"allTools":{}}"#, everything),
            (#"{"readOnly":{}}"#, ["notes_read", "mail_read", "mobile_status"]),
            (#"{"custom":{"_0":["mail_send"]}}"#, ["mail_send"]),
        ]
        for (permissions, names) in cases {
            let storage = InMemoryOAuthGrantStorage()
            storage.grants = [try saved(permissions)]
            XCTAssertNil(storage.grants[0].serviceAccess)
            let authority = makeAuthority(storage: storage)
            XCTAssertEqual(allowed(authority, storage.grants[0].id), names, permissions)
            XCTAssertNil(storage.grants[0].serviceAccess, "Loading a grant must not choose for the owner")
        }
    }

    // MARK: What a choice allows

    func testAChoiceAllowsOnlyItsServicesAndFollowsReadOnly() throws {
        let authority = makeAuthority()
        let id = try connect(authority, services: ["NotesService"]).grant.id
        XCTAssertEqual(allowed(authority, id), ["notes_read", "notes_edit"])

        try authority.setReadOnly(true, id: id)
        XCTAssertEqual(allowed(authority, id), ["notes_read"])
        XCTAssertEqual(authority.grant(id: id)?.scope, "mcp:read")
        try authority.setServices(["MailService"], id: id)
        XCTAssertEqual(allowed(authority, id), ["mail_read"], "Choosing services keeps the app read-only")
        try authority.setReadOnly(false, id: id)
        XCTAssertEqual(allowed(authority, id), ["mail_read", "mail_send"], "Allowing changes adds no service")

        try authority.setServices([], id: id)
        XCTAssertEqual(allowed(authority, id), [])
        try authority.setServices(nil, id: id)
        XCTAssertEqual(allowed(authority, id), everything)
        try authority.revoke(id: id)
        XCTAssertEqual(allowed(authority, id), [])
    }

    func testASharedToolComesWithAnyServiceThatOffersIt() throws {
        let authority = makeAuthority()
        let id = try connect(authority, services: ["AlarmsService"]).grant.id
        XCTAssertEqual(allowed(authority, id), ["mobile_status"])
    }

    /// Approval asks about a change with a copy of the tool under another name, which no list of names holds.
    func testAChangeThroughAChosenServiceIsAllowedUnlessReadOnly() throws {
        let authority = makeAuthority()
        let id = try connect(authority, services: ["NotesService"]).grant.id
        XCTAssertTrue(authority.allows(ToolCallApproval.changing(notesRead), grant: id))
        XCTAssertFalse(authority.allows(ToolCallApproval.changing(mailRead), grant: id))
        try authority.setReadOnly(true, id: id)
        XCTAssertFalse(authority.allows(ToolCallApproval.changing(notesRead), grant: id))
    }

    func testANewToolJoinsItsChosenServiceAndANewServiceDoesNot() throws {
        let added = Box<[(service: String, tools: [Tool])]>([("NotesService", [notesRead])])
        let index = ServiceToolIndex { added.value }
        let authority = makeAuthority()
        authority.setServiceTools(index)
        let limited = try connect(authority, services: ["NotesService"]).grant.id
        let all = try connect(authority, services: nil).grant.id
        XCTAssertTrue(authority.allows(notesRead, grant: limited))

        // An update adds a tool to Notes, and the Mail service.
        added.value = [("NotesService", [notesRead, notesEdit]), ("MailService", [mailRead])]
        XCTAssertTrue(authority.allows(notesEdit, grant: limited))
        XCTAssertFalse(authority.allows(mailRead, grant: limited))
        XCTAssertTrue(authority.allows(notesEdit, grant: all))
        XCTAssertTrue(authority.allows(mailRead, grant: all))
    }

    // MARK: Refreshing and connecting again

    func testRefreshingKeepsTheServicesAndNarrowingAddsNone() throws {
        let authority = makeAuthority()
        let (client, grant, tokens) = try connect(authority, services: ["NotesService"])
        let next = try authority.refresh(
            refreshToken: tokens.refreshToken,
            clientID: client.id,
            resource: nil,
            host: host
        )
        XCTAssertEqual(allowed(authority, grant.id), ["notes_read", "notes_edit"])
        _ = try authority.refresh(
            refreshToken: next.refreshToken,
            clientID: client.id,
            resource: nil,
            host: host,
            scope: "mcp:read"
        )
        XCTAssertEqual(allowed(authority, grant.id), ["notes_read"])
    }

    func testAnAppThatConnectsAgainStartsFromItsEarlierServices() throws {
        let authority = makeAuthority()
        let (client, _, _) = try connect(authority, services: ["NotesService"])
        XCTAssertEqual(try begin(authority, client: client).earlierServices, ["NotesService"])
        // Another app with the same name doesn't.
        let other = try authority.register(name: "Claude", redirectURIs: [redirect])
        XCTAssertNil(try begin(authority, client: other).earlierServices)
    }

    /// The names of the tools that an older Mac passed on are a choice too, though it doesn't say which services.
    func testAnAppThatConnectsAgainThroughAnUpdatedMacKeepsItsServices() throws {
        let clock = Box(Date(timeIntervalSince1970: 1_800_000_000))
        let ours = makeAuthority(clock: clock)
        let (client, grant, _) = try connect(ours, readOnly: true, services: ["NotesService"])
        let updated = makeAuthority(clock: clock)
        try updated.mergePeerSnapshot(relayedByOlderMac(ours.peerSnapshot()), publicResources: [resource])
        XCTAssertEqual(try begin(updated, client: client).earlierServices, ["NotesService"])
        XCTAssertEqual(updated.grant(id: grant.id)?.isReadOnly, true)
    }

    // MARK: An iMCP without service choices

    func testAnOlderMacEnforcesTheNamesOfTheChosenTools() throws {
        let storage = InMemoryOAuthGrantStorage()
        let authority = makeAuthority(storage: storage)
        let id = try connect(authority, services: ["NotesService"]).grant.id
        XCTAssertEqual(storage.grants.first?.permissions, .custom(["notes_read", "notes_edit"]))
        try authority.setReadOnly(true, id: id)
        XCTAssertEqual(storage.grants.first?.permissions, .custom(["notes_read"]))
        try authority.setServices(nil, id: id)
        XCTAssertEqual(storage.grants.first?.permissions, .readOnly)
    }

    func testACopyFromAnOlderMacDoesNotDropTheServices() throws {
        let clock = Box(Date(timeIntervalSince1970: 1_800_000_000))
        let ours = makeAuthority(clock: clock)
        let id = try connect(ours, services: ["NotesService"]).grant.id
        try ours.mergePeerSnapshot(relayedByOlderMac(ours.peerSnapshot()), publicResources: [resource])
        XCTAssertEqual(ours.grant(id: id)?.serviceAccess?.services, ["NotesService"])

        // The older Mac was updated: it holds only the names, until the first copy with the choice arrives.
        let updated = makeAuthority(clock: clock)
        try updated.mergePeerSnapshot(relayedByOlderMac(ours.peerSnapshot()), publicResources: [resource])
        XCTAssertEqual(allowed(updated, id), ["notes_read", "notes_edit"])
        XCTAssertNil(updated.grant(id: id)?.serviceAccess)
        try updated.mergePeerSnapshot(ours.peerSnapshot(), publicResources: [resource])
        XCTAssertEqual(updated.grant(id: id)?.serviceAccess?.services, ["NotesService"])
    }

    /// On an older Mac the access menu knows only read-only and every tool, so "Read and write" there drops the
    /// names. The services stay, and the older Mac is given the names again.
    func testAChangeOnAnOlderMacNeverWidensTheServices() throws {
        let clock = Box(Date(timeIntervalSince1970: 1_800_000_000))
        let ours = makeAuthority(clock: clock)
        let id = try connect(ours, readOnly: true, services: ["NotesService"]).grant.id
        var older = relayedByOlderMac(ours.peerSnapshot())
        clock.value.addTimeInterval(60)
        older.grants[0].permissions = .allTools
        older.grants[0].scope = "mcp mcp:write"
        older.grants[0].accessChangedAt = clock.value

        try ours.mergePeerSnapshot(older, publicResources: [resource])
        XCTAssertEqual(allowed(ours, id), ["notes_read", "notes_edit"])
        let sent = try XCTUnwrap(ours.peerSnapshot().grants.first)
        XCTAssertEqual(sent.permissions, .custom(["notes_read", "notes_edit"]))
        XCTAssertGreaterThan(try XCTUnwrap(sent.accessChangedAt), clock.value, "The older Mac must take it")

        // The older Mac takes it, and passes it back. Nothing changes any more.
        XCTAssertFalse(
            try ours.mergePeerSnapshot(relayedByOlderMac(ours.peerSnapshot()), publicResources: [resource])
        )
    }

    /// A newer choice that comes through an older Mac holds names only. An older, wider choice must not replace it.
    func testANewerChoiceWithoutItsServicesIsNotWidenedByAnOlderOne() throws {
        let clock = Box(Date(timeIntervalSince1970: 1_800_000_000))
        let macA = makeAuthority(clock: clock)
        let macB = makeAuthority(clock: clock)
        let id = try connect(macA, services: nil).grant.id
        try macB.mergePeerSnapshot(macA.peerSnapshot(), publicResources: [resource])
        clock.value.addTimeInterval(60)
        try macB.setServices(["MailService"], id: id)

        try macA.mergePeerSnapshot(relayedByOlderMac(macB.peerSnapshot()), publicResources: [resource])
        XCTAssertEqual(allowed(macA, id), ["mail_read", "mail_send"])
        // A change made here before the choice arrives starts from the services that the names show.
        XCTAssertEqual(macA.services(of: try XCTUnwrap(macA.grant(id: id))), ["MailService"])
        try macA.mergePeerSnapshot(macB.peerSnapshot(), publicResources: [resource])
        XCTAssertEqual(macA.grant(id: id)?.serviceAccess?.services, ["MailService"])
    }

    // MARK: Between two Macs

    func testTheLatestChoiceReachesTheOtherMacAndNamesOnlyTheChangedApps() throws {
        let clock = Box(Date(timeIntervalSince1970: 1_800_000_000))
        let macA = makeAuthority(clock: clock)
        let macB = makeAuthority(clock: clock)
        let changed = try connect(macA, services: nil).grant.id
        let other = try connect(macA, services: nil).grant.id
        let reported = Box<[Set<UUID>]>([])
        macB.setAccessChangeHandler { ids in reported.value.append(ids) }
        try macB.mergePeerSnapshot(macA.peerSnapshot(), publicResources: [resource])
        XCTAssertEqual(reported.value, [], "A new app has no sessions here to tell")

        clock.value.addTimeInterval(60)
        try macA.setServices(["NotesService"], id: changed)
        // As the hub carries it.
        let encoded = try XCTUnwrap(HubController.encodedSnapshot(macA.peerSnapshot()))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let snapshot = try decoder.decode(OAuthPeerSnapshot.self, from: Data(encoded.json.utf8))
        try macB.mergePeerSnapshot(snapshot, publicResources: [resource])
        XCTAssertEqual(allowed(macB, changed), ["notes_read", "notes_edit"])
        XCTAssertEqual(allowed(macB, other), everything)
        XCTAssertEqual(reported.value, [[changed]])
        try macB.mergePeerSnapshot(snapshot, publicResources: [resource])
        XCTAssertEqual(reported.value, [[changed]])
    }

    /// A grant that this iMCP can't read must not stop a revocation that comes with it.
    func testAnUnreadableGrantDoesNotStopTheRest() throws {
        let macA = makeAuthority()
        let good = try connect(macA, services: nil).grant
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(macA.peerSnapshot())) as? [String: Any]
        )
        var bad = try XCTUnwrap((object["grants"] as? [[String: Any]])?.first)
        bad["id"] = UUID().uuidString
        bad["permissions"] = ["fromALaterVersion": [String: Any]()]
        object["grants"] = [bad] + (try XCTUnwrap(object["grants"] as? [[String: Any]]))
        let snapshot = try JSONDecoder().decode(
            OAuthPeerSnapshot.self,
            from: JSONSerialization.data(withJSONObject: object)
        )
        XCTAssertEqual(snapshot.grants.map(\.id), [good.id])
    }
}
