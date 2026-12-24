import AppKit
import Combine
import CryptoKit
import Foundation
import MCP
import XCTest

private let testNow = Date(timeIntervalSince1970: 1_800_000_000)

private func message(
    method: String = "GET",
    path: String,
    headers: [String: String] = [:]
) -> HTTPRequestMessage {
    HTTPRequestMessage(method: method, path: path, headers: headers, body: Data(), keepAlive: false)
}

private func makeGrant(
    id: UUID = UUID(),
    clientID: String = "client-1",
    created: TimeInterval = 100,
    rotated: TimeInterval? = nil,
    hash: UInt8 = 1,
    retired: [UInt8] = []
) -> OAuthGrant {
    OAuthGrant(
        id: id,
        clientID: clientID,
        clientName: "Claude",
        redirectHost: "claude.ai",
        resource: "https://mac.example.com/mcp",
        permissions: .readOnly,
        createdAt: Date(timeIntervalSince1970: created),
        lastUsedAt: nil,
        refreshHash: Data([hash]),
        retiredRefreshHashes: retired.map { Data([$0]) },
        rotatedAt: rotated.map { Date(timeIntervalSince1970: $0) }
    )
}

final class OAuthPeerMergeTests: XCTestCase {
    private let host = "mac-imcp.example.ts.net"
    private var resource: String { "https://\(host)/mcp" }
    private let redirect = "https://claude.ai/api/mcp/auth_callback"
    private let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
    private let challenge = "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var date = testNow
        var now: Date { lock.withLock { date } }
        func advance(_ seconds: TimeInterval) { lock.withLock { date.addTimeInterval(seconds) } }
    }

    private func makeAuthority(
        storage: InMemoryOAuthGrantStorage = InMemoryOAuthGrantStorage(),
        clock: Clock
    ) -> OAuthAuthority {
        OAuthAuthority(storage: storage, fetchMetadata: { _ in throw URLError(.cannotFindHost) }, now: { clock.now })
    }

    /// Registers an app, approves it, and exchanges the code, as one Mac would.
    private func connect(_ authority: OAuthAuthority, client existing: OAuthClient? = nil) throws -> (
        OAuthClient, OAuthTokens
    ) {
        let client = try existing ?? authority.register(name: "Claude", redirectURIs: [redirect])
        let request = try XCTUnwrap(
            authority.beginPending(
                client: client,
                redirectURI: redirect,
                state: "s",
                challenge: challenge,
                resource: resource
            )
        )
        let secret = authority.takePollSecret(forPending: request.id)
        authority.setDecision(.approved(readOnly: true, code: request.verificationCode), for: request.id)
        guard case .approved(_, _, let code) = authority.outcome(ofPending: request.id, pollSecret: secret) else {
            XCTFail("Expected OAuth pending request to be approved")
            throw NSError(domain: "MacHubTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Not approved"])
        }
        let tokens = try authority.exchange(
            code: code,
            clientID: client.id,
            redirectURI: redirect,
            verifier: verifier,
            resource: nil,
            host: host
        )
        return (client, tokens)
    }

    // MARK: Screening a peer's grants

    private func peerGrant(
        resource: String,
        name: String = "Claude",
        id: UUID = UUID()
    ) -> OAuthGrant {
        var grant = makeGrant(id: id)
        grant.resource = resource
        grant.clientName = name
        return grant
    }

    func testPeerGrantsForAnotherResourceAreDropped() throws {
        let clock = Clock()
        let macB = makeAuthority(clock: clock)
        let ours = peerGrant(resource: resource)
        let snapshot = OAuthPeerSnapshot(
            grants: [ours, peerGrant(resource: "https://evil.example/mcp"), peerGrant(resource: "https://other/mcp")],
            tombstones: [:]
        )
        XCTAssertTrue(try macB.mergePeerSnapshot(snapshot, publicResources: [resource]))
        XCTAssertEqual(macB.peerSnapshot().grants.map(\.id), [ours.id])
        // With no public address of its own, this Mac takes none.
        let macC = makeAuthority(clock: clock)
        XCTAssertFalse(try macC.mergePeerSnapshot(snapshot, publicResources: []))
        XCTAssertTrue(macC.peerSnapshot().grants.isEmpty)
    }

    func testPeerGrantNamesAreCleanedLikeRegisteredOnes() throws {
        let macB = makeAuthority(clock: Clock())
        let spoof = "Approve\u{202E}\n\tiMCP Admin " + String(repeating: "x", count: 200)
        let snapshot = OAuthPeerSnapshot(grants: [peerGrant(resource: resource, name: spoof)], tombstones: [:])
        try macB.mergePeerSnapshot(snapshot, publicResources: [resource])
        let name = try XCTUnwrap(macB.peerSnapshot().grants.first?.clientName)
        XCTAssertEqual(name, ClientName.sanitized(spoof))
        XCTAssertLessThanOrEqual(name.count, ClientName.maximumLength)
        XCTAssertFalse(name.contains("\n"))
        XCTAssertFalse(name.unicodeScalars.contains("\u{202E}"))
    }

    func testPeerGrantCustomToolsUnderFormerNamesAreRenamedWhenTheyArrive() throws {
        let storage = InMemoryOAuthGrantStorage()
        let macB = makeAuthority(storage: storage, clock: Clock())
        var grant = peerGrant(resource: resource)
        grant.permissions = .custom(["remctl_today", "notesctl_search", "mail_draft_create"])
        try macB.mergePeerSnapshot(
            OAuthPeerSnapshot(grants: [grant], tombstones: [:]),
            publicResources: [resource]
        )
        let migrated: ToolPermissions = .custom(["reminders_today_numbered", "notes_search", "mail_draft_create"])
        XCTAssertEqual(macB.peerSnapshot().grants.first?.permissions, migrated)
        XCTAssertEqual(storage.grants.first?.permissions, migrated)
    }

    func testStoredGrantCustomToolsUnderFormerNamesAreRenamedAtLoadOnce() throws {
        let storage = InMemoryOAuthGrantStorage()
        var grant = makeGrant()
        grant.permissions = .custom(["remctl_flagged", "reminders_update"])
        // Set, so the load saves only for the rename, never for idle-expiry stamping.
        grant.refreshUsedAt = Date(timeIntervalSince1970: 100)
        storage.grants = [grant]

        let authority = makeAuthority(storage: storage, clock: Clock())
        let migrated: ToolPermissions = .custom(["reminders_flagged_numbered", "reminders_update"])
        XCTAssertEqual(authority.allGrants.first?.permissions, migrated)
        XCTAssertEqual(storage.grants.first?.permissions, migrated)
        XCTAssertEqual(storage.saveCount, 1)
        // A restart finds the names already renamed and saves nothing for them.
        _ = makeAuthority(storage: storage, clock: Clock())
        XCTAssertEqual(storage.saveCount, 1)
    }

    func testOnlyTheFirstPeerGrantsUpToTheCapAreRead() throws {
        let macB = makeAuthority(clock: Clock())
        let grants = (0 ..< OAuthAuthority.maximumPeerGrants + 25).map { _ in peerGrant(resource: resource) }
        try macB.mergePeerSnapshot(
            OAuthPeerSnapshot(grants: grants, tombstones: [:]),
            publicResources: [resource]
        )
        XCTAssertEqual(macB.peerSnapshot().grants.map(\.id), grants.prefix(OAuthAuthority.maximumPeerGrants).map(\.id))
    }

    // MARK: Pure merge rule

    func testPeerGrantThisMacLacksIsAdded() {
        let theirs = makeGrant()
        let merged = OAuthAuthority.mergeGrants(local: [], peer: [theirs], tombstones: [:])
        XCTAssertEqual(merged.grants, [theirs])
        XCTAssertTrue(merged.forked.isEmpty)
    }

    func testSharedGrantTakesTheCopyFurtherAlongTheChain() {
        let id = UUID()
        let behind = makeGrant(id: id, rotated: 200, hash: 1)
        let ahead = makeGrant(id: id, rotated: 300, hash: 2, retired: [1])
        for (local, peer) in [(behind, ahead), (ahead, behind)] {
            let merged = OAuthAuthority.mergeGrants(local: [local], peer: [peer], tombstones: [:])
            XCTAssertEqual(merged.grants.map(\.refreshHash), [Data([2])])
            XCTAssertEqual(merged.grants.first?.retiredRefreshHashes, [Data([1])])
            XCTAssertTrue(merged.forked.isEmpty)
        }
    }

    func testTheNewerAccessChoiceWinsOnEitherMac() {
        let id = UUID()
        var readOnly = makeGrant(id: id, rotated: 200, hash: 1)
        readOnly.permissions = .readOnly
        var widened = readOnly
        widened.permissions = .allTools
        widened.scope = "mcp mcp:write"
        widened.accessChangedAt = Date(timeIntervalSince1970: 500)
        // The same token on both Macs, and further along the chain on the one that didn't change access.
        var ahead = makeGrant(id: id, rotated: 300, hash: 2, retired: [1])
        ahead.permissions = .readOnly
        for (local, peer) in [(readOnly, widened), (widened, readOnly), (ahead, widened), (widened, ahead)] {
            let merged = OAuthAuthority.mergeGrants(local: [local], peer: [peer], tombstones: [:])
            XCTAssertEqual(merged.grants.first?.permissions, .allTools)
            XCTAssertEqual(merged.grants.first?.accessChangedAt, widened.accessChangedAt)
        }
    }

    func testTheNewerToolListNoteWinsWhicheverCopyWinsOtherwise() {
        let id = UUID()
        func noted(_ grant: OAuthGrant, _ digest: String?, at time: TimeInterval) -> OAuthGrant {
            var grant = grant
            grant.toolListDigest = digest
            grant.toolListFetchedAt = digest.map { _ in Date(timeIntervalSince1970: time) }
            return grant
        }
        let behind = makeGrant(id: id, rotated: 200, hash: 1)
        let ahead = makeGrant(id: id, rotated: 300, hash: 2, retired: [1])
        for (one, two) in [(behind, behind), (behind, ahead), (ahead, behind)] {
            // An older iMCP passes on a copy without a note, which says nothing.
            for earlier in [noted(two, "old", at: 400), noted(two, nil, at: 0)] {
                var newer = noted(one, "new", at: 500)
                newer.permissions = .allTools
                newer.accessChangedAt = Date(timeIntervalSince1970: 100)
                var other = earlier
                other.accessChangedAt = Date(timeIntervalSince1970: 450)
                for (local, peer) in [(newer, other), (other, newer)] {
                    let merged = OAuthAuthority.mergeGrants(local: [local], peer: [peer], tombstones: [:]).grants
                    XCTAssertEqual(merged.first?.toolListDigest, "new")
                    XCTAssertEqual(merged.first?.toolListFetchedAt, newer.toolListFetchedAt)
                    XCTAssertEqual(merged.first?.permissions, .readOnly, "The note must not decide the access")
                    XCTAssertEqual(merged.first?.accessChangedAt, other.accessChangedAt)
                }
            }
        }
    }

    func testGrantThatRotatedOnBothMacsIsForked() {
        // Both Macs rotated from token 1: one of them took a token the other had replaced.
        let id = UUID()
        let ours = makeGrant(id: id, rotated: 200, hash: 2, retired: [1])
        let theirs = makeGrant(id: id, rotated: 300, hash: 3, retired: [1])
        let merged = OAuthAuthority.mergeGrants(local: [ours], peer: [theirs], tombstones: [:])
        XCTAssertTrue(merged.grants.isEmpty)
        XCTAssertEqual(merged.forked, [id])
    }

    func testChainsTooFarApartToCompareAreForked() {
        let id = UUID()
        let behind = makeGrant(id: id, hash: 1)
        let ahead = makeGrant(id: id, hash: 9, retired: [4, 5, 6, 7, 8])
        let merged = OAuthAuthority.mergeGrants(local: [behind], peer: [ahead], tombstones: [:])
        XCTAssertTrue(merged.grants.isEmpty)
        XCTAssertEqual(merged.forked, [id])
    }

    func testAMacThatWasOffForDaysTakesTheNewerCopy() throws {
        let clock = Clock()
        let macA = makeAuthority(clock: clock)
        let macB = makeAuthority(clock: clock)
        let (client, first) = try connect(macA)
        try macB.mergePeerSnapshot(macA.peerSnapshot(), publicResources: [resource])

        // Mac B is off while the app refreshes on Mac A, more often than whole digests are kept.
        var tokens = first
        for _ in 0 ..< OAuthAuthority.maximumRetiredRefreshTokens + 40 {
            clock.advance(3600)
            tokens = try macA.refresh(
                refreshToken: tokens.refreshToken,
                clientID: client.id,
                resource: nil,
                host: host
            )
        }
        let behind = macB.peerSnapshot()
        try macB.mergePeerSnapshot(macA.peerSnapshot(), publicResources: [resource])
        try macA.mergePeerSnapshot(behind, publicResources: [resource])
        XCTAssertEqual(macA.allGrants.count, 1)
        XCTAssertNoThrow(
            try macB.refresh(refreshToken: tokens.refreshToken, clientID: client.id, resource: nil, host: host)
        )

        // The token from before is still a reused one.
        XCTAssertThrowsError(
            try macA.refresh(refreshToken: first.refreshToken, clientID: client.id, resource: nil, host: host)
        )
        XCTAssertTrue(macA.allGrants.isEmpty)
    }

    func testFailedSaveDuringAMergeStillEndsTheGrant() throws {
        let clock = Clock()
        let macA = makeAuthority(clock: clock)
        let storageB = InMemoryOAuthGrantStorage()
        let macB = makeAuthority(storage: storageB, clock: clock)
        let (client, tokens) = try connect(macA)
        try macB.mergePeerSnapshot(macA.peerSnapshot(), publicResources: [resource])

        try macA.revoke(id: try XCTUnwrap(macA.allGrants.first).id)
        storageB.failsToSave = true
        XCTAssertThrowsError(try macB.mergePeerSnapshot(macA.peerSnapshot(), publicResources: [resource]))
        XCTAssertThrowsError(
            try macB.refresh(refreshToken: tokens.refreshToken, clientID: client.id, resource: nil, host: host)
        )
    }

    func testTombstoneOnEitherSideRemovesTheGrant() {
        let local = makeGrant()
        let peer = makeGrant()
        let tombstones = [local.id: testNow, peer.id: testNow]
        XCTAssertTrue(
            OAuthAuthority.mergeGrants(local: [local], peer: [peer], tombstones: tombstones).grants.isEmpty
        )
    }

    func testSameIDForAnotherClientIsNotAdopted() {
        let id = UUID()
        let ours = makeGrant(id: id, clientID: "a", rotated: 200, hash: 1)
        let theirs = makeGrant(id: id, clientID: "b", rotated: 900, hash: 2)
        XCTAssertEqual(OAuthAuthority.mergeGrants(local: [ours], peer: [theirs], tombstones: [:]).grants, [ours])
    }

    // MARK: Tombstones

    func testRevokeRecordsATombstoneInThePeerSnapshot() throws {
        let clock = Clock()
        let storage = InMemoryOAuthGrantStorage()
        let authority = makeAuthority(storage: storage, clock: clock)
        _ = try connect(authority)
        let id = try XCTUnwrap(authority.allGrants.first).id
        XCTAssertTrue(authority.peerSnapshot().tombstones.isEmpty)

        clock.advance(10)
        try authority.revoke(id: id)
        let snapshot = authority.peerSnapshot()
        XCTAssertEqual(snapshot.tombstones[id], clock.now)
        XCTAssertTrue(snapshot.grants.isEmpty)
        XCTAssertEqual(storage.tombstones[id], clock.now)
    }

    func testReconnectingAppTombstonesItsEarlierGrant() throws {
        let clock = Clock()
        let authority = makeAuthority(clock: clock)
        let (client, _) = try connect(authority)
        let first = try XCTUnwrap(authority.allGrants.first).id
        clock.advance(10)
        _ = try connect(authority, client: client)

        let snapshot = authority.peerSnapshot()
        XCTAssertEqual(snapshot.grants.count, 1)
        XCTAssertNotEqual(snapshot.grants.first?.id, first)
        XCTAssertEqual(snapshot.tombstones[first], clock.now)
    }

    func testTombstonesDoNotExpire() throws {
        let clock = Clock()
        let authority = makeAuthority(clock: clock)
        _ = try connect(authority)
        let id = try XCTUnwrap(authority.allGrants.first).id
        try authority.revoke(id: id)
        clock.advance(60 * 60 * 24 * 400)
        XCTAssertNotNil(authority.peerSnapshot().tombstones[id])
    }

    func testRevocationThatFailedToSaveStillReachesThePeer() throws {
        let clock = Clock()
        let storageA = InMemoryOAuthGrantStorage()
        let macA = makeAuthority(storage: storageA, clock: clock)
        let macB = makeAuthority(clock: clock)
        let (client, tokens) = try connect(macA)
        try macB.mergePeerSnapshot(macA.peerSnapshot(), publicResources: [resource])
        let id = try XCTUnwrap(macA.allGrants.first).id

        storageA.failsToSave = true
        XCTAssertThrowsError(try macA.revoke(id: id))
        XCTAssertNotNil(macA.peerSnapshot().tombstones[id])
        try macB.mergePeerSnapshot(macA.peerSnapshot(), publicResources: [resource])
        XCTAssertTrue(macB.allGrants.isEmpty)
        XCTAssertThrowsError(
            try macB.refresh(refreshToken: tokens.refreshToken, clientID: client.id, resource: nil, host: host)
        )
    }

    func testMergeRefusesWhenTombstonesAreUnreadable() throws {
        final class UnreadableTombstones: OAuthGrantStorage {
            func load() throws -> [OAuthGrant] { [] }
            func save(_ grants: [OAuthGrant]) throws {}
            func loadTombstones() throws -> [UUID: Date] { throw URLError(.cannotDecodeContentData) }
            func saveTombstones(_ tombstones: [UUID: Date]) throws {}
        }
        let clock = Clock()
        let macA = makeAuthority(clock: clock)
        _ = try connect(macA)
        let macB = OAuthAuthority(
            storage: UnreadableTombstones(),
            fetchMetadata: { _ in throw URLError(.cannotFindHost) },
            now: { clock.now }
        )
        XCTAssertThrowsError(try macB.mergePeerSnapshot(macA.peerSnapshot(), publicResources: [resource]))
        XCTAssertTrue(macB.allGrants.isEmpty)
    }

    func testReusedTokenOnTheOtherMacEndsTheGrantOnBoth() throws {
        let clock = Clock()
        let macA = makeAuthority(clock: clock)
        let macB = makeAuthority(clock: clock)
        let (client, first) = try connect(macA)
        try macB.mergePeerSnapshot(macA.peerSnapshot(), publicResources: [resource])

        // The client rotates on A; someone holding the old token uses it on B before the Macs sync.
        clock.advance(10)
        _ = try macA.refresh(refreshToken: first.refreshToken, clientID: client.id, resource: nil, host: host)
        _ = try macB.refresh(refreshToken: first.refreshToken, clientID: client.id, resource: nil, host: host)

        clock.advance(10)
        try macB.mergePeerSnapshot(macA.peerSnapshot(), publicResources: [resource])
        XCTAssertTrue(macB.allGrants.isEmpty)
        try macA.mergePeerSnapshot(macB.peerSnapshot(), publicResources: [resource])
        XCTAssertTrue(macA.allGrants.isEmpty)
    }

    // MARK: Between two Macs

    func testGrantApprovedOnOneMacWorksOnTheOther() throws {
        let clock = Clock()
        let macA = makeAuthority(clock: clock)
        let macB = makeAuthority(clock: clock)
        let (client, tokens) = try connect(macA)

        XCTAssertTrue(try macB.mergePeerSnapshot(macA.peerSnapshot(), publicResources: [resource]))
        // Merging the same snapshot again changes nothing.
        XCTAssertFalse(try macB.mergePeerSnapshot(macA.peerSnapshot(), publicResources: [resource]))
        let onB = try macB.refresh(refreshToken: tokens.refreshToken, clientID: client.id, resource: nil, host: host)
        XCTAssertNotNil(macB.authenticate(accessToken: onB.accessToken, resource: resource))
    }

    func testAToolListNoteSettlesOnBothMacsAndTheLastFetchWins() throws {
        let clock = Clock()
        clock.advance(0.123_456_7)
        let storage = InMemoryOAuthGrantStorage()
        let macA = makeAuthority(storage: storage, clock: clock)
        let macB = makeAuthority(clock: clock)
        _ = try connect(macA)
        let id = try XCTUnwrap(macA.allGrants.first).id
        /// The snapshot as the hub carries it, which rounds its dates.
        func sent(_ authority: OAuthAuthority) throws -> OAuthPeerSnapshot {
            let encoded = try XCTUnwrap(HubController.encodedSnapshot(authority.peerSnapshot()))
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .secondsSince1970
            return try decoder.decode(OAuthPeerSnapshot.self, from: Data(encoded.json.utf8))
        }

        XCTAssertTrue(macA.noteToolList(digest: "one", grant: id))
        macA.flushLastUsed()
        XCTAssertEqual(storage.grants.first?.toolListDigest, "one")
        try macB.mergePeerSnapshot(sent(macA), publicResources: [resource])
        XCTAssertEqual(macB.grant(id: id)?.toolListDigest, "one")
        let noted = macA.grant(id: id)
        try macA.mergePeerSnapshot(sent(macB), publicResources: [resource])
        XCTAssertEqual(macA.grant(id: id)?.toolListFetchedAt, noted?.toolListFetchedAt)

        // Another list on the other Mac replaces it here.
        clock.advance(60)
        XCTAssertTrue(macB.noteToolList(digest: "two", grant: id))
        let two = try sent(macB)
        try macA.mergePeerSnapshot(two, publicResources: [resource])
        XCTAssertEqual(macA.grant(id: id)?.toolListDigest, "two")

        // The app fetches the same list here again after it fetched another one there, before that note arrives.
        let macC = makeAuthority(clock: clock)
        var one = two
        one.grants[0].toolListDigest = "one"
        one.grants[0].toolListFetchedAt = two.grants[0].toolListFetchedAt?.addingTimeInterval(-60)
        try macC.mergePeerSnapshot(one, publicResources: [resource])
        clock.advance(60)
        XCTAssertTrue(macC.noteToolList(digest: "one", grant: id))
        try macC.mergePeerSnapshot(two, publicResources: [resource])
        XCTAssertEqual(macC.grant(id: id)?.toolListDigest, "one")

        // With one date for two lists, both Macs keep the same one.
        var tie = two
        tie.grants[0].toolListDigest = "one"
        for (first, second) in [(tie, two), (two, tie)] {
            let mac = makeAuthority(clock: clock)
            try mac.mergePeerSnapshot(first, publicResources: [resource])
            try mac.mergePeerSnapshot(second, publicResources: [resource])
            XCTAssertEqual(mac.grant(id: id)?.toolListDigest, "two")
        }

        XCTAssertFalse(macA.noteToolList(digest: "one", grant: UUID()))
    }

    func testAnOddToolListNoteIsLeftOutAndTheGrantIsTaken() throws {
        let clock = Clock()
        let tooLong = String(repeating: "a", count: OAuthAuthority.maximumToolListDigestLength + 1)
        let ahead = clock.now.addingTimeInterval(OAuthAuthority.maximumToolListClockLead + 1)
        let odd: [(String?, Date?)] = [(tooLong, clock.now), ("one", ahead), ("one", nil), (nil, clock.now)]
        for (digest, time) in odd {
            let macB = makeAuthority(clock: clock)
            var grant = peerGrant(resource: resource)
            grant.toolListDigest = digest
            grant.toolListFetchedAt = time
            try macB.mergePeerSnapshot(
                OAuthPeerSnapshot(grants: [grant], tombstones: [:]),
                publicResources: [resource]
            )
            let taken = try XCTUnwrap(macB.grant(id: grant.id))
            XCTAssertNil(taken.toolListDigest)
            XCTAssertNil(taken.toolListFetchedAt)
        }
    }

    /// A note from a Mac whose clock is a little ahead must not outlast a later one.
    func testALaterToolListNoteWinsOverOneFromAClockThatIsAhead() throws {
        let clock = Clock()
        let macB = makeAuthority(clock: clock)
        var grant = peerGrant(resource: resource)
        grant.toolListDigest = "one"
        grant.toolListFetchedAt = clock.now.addingTimeInterval(30)
        let snapshot = OAuthPeerSnapshot(grants: [grant], tombstones: [:])
        try macB.mergePeerSnapshot(snapshot, publicResources: [resource])
        macB.noteToolList(digest: "two", grant: grant.id)
        try macB.mergePeerSnapshot(snapshot, publicResources: [resource])
        XCTAssertEqual(macB.grant(id: grant.id)?.toolListDigest, "two")
    }

    func testAccessTokenFromOneMacWorksOnTheOtherWithoutARefresh() throws {
        let clock = Clock()
        let macA = makeAuthority(clock: clock)
        let macB = makeAuthority(clock: clock)
        let (_, tokens) = try connect(macA)
        XCTAssertNil(macB.authenticate(accessToken: tokens.accessToken, resource: resource))

        try macB.mergePeerSnapshot(macA.peerSnapshot(), publicResources: [resource])
        XCTAssertNotNil(macB.authenticate(accessToken: tokens.accessToken, resource: resource))
        XCTAssertNil(macB.authenticate(accessToken: tokens.accessToken, resource: "https://other.example/mcp"))
        XCTAssertFalse(macA.peerSnapshot().accessTokens?.isEmpty ?? true)

        // It still ends when it would have on the Mac that issued it, and a revocation ends it on both.
        clock.advance(OAuthAuthority.accessTokenLifetime + 1)
        XCTAssertNil(macB.authenticate(accessToken: tokens.accessToken, resource: resource))
    }

    func testAPeersAccessTokenForAGrantThisMacDoesNotTakeIsIgnored() throws {
        let clock = Clock()
        let macA = makeAuthority(clock: clock)
        let macB = makeAuthority(clock: clock)
        let (_, tokens) = try connect(macA)
        try macB.mergePeerSnapshot(macA.peerSnapshot(), publicResources: ["https://other.example/mcp"])
        XCTAssertNil(macB.authenticate(accessToken: tokens.accessToken, resource: resource))
    }

    func testRefreshOnOneMacLetsTheOtherAcceptTheRotatedToken() throws {
        let clock = Clock()
        let macA = makeAuthority(clock: clock)
        let macB = makeAuthority(clock: clock)
        let (client, first) = try connect(macA)
        try macB.mergePeerSnapshot(macA.peerSnapshot(), publicResources: [resource])

        clock.advance(60)
        let rotated = try macA.refresh(refreshToken: first.refreshToken, clientID: client.id, resource: nil, host: host)
        XCTAssertEqual(macA.allGrants.first?.rotatedAt, clock.now)

        XCTAssertTrue(try macB.mergePeerSnapshot(macA.peerSnapshot(), publicResources: [resource]))
        let onB = try macB.refresh(
            refreshToken: rotated.refreshToken,
            clientID: client.id,
            resource: nil,
            host: host
        )
        XCTAssertNotNil(macB.authenticate(accessToken: onB.accessToken, resource: resource))
    }

    func testRevokeOnOneMacEndsTheGrantOnTheOther() throws {
        let clock = Clock()
        let macA = makeAuthority(clock: clock)
        let macB = makeAuthority(clock: clock)
        let (client, tokens) = try connect(macA)
        try macB.mergePeerSnapshot(macA.peerSnapshot(), publicResources: [resource])
        XCTAssertEqual(macB.allGrants.count, 1)

        clock.advance(5)
        try macA.revoke(id: try XCTUnwrap(macA.allGrants.first).id)
        XCTAssertTrue(try macB.mergePeerSnapshot(macA.peerSnapshot(), publicResources: [resource]))
        XCTAssertTrue(macB.allGrants.isEmpty)
        XCTAssertThrowsError(
            try macB.refresh(refreshToken: tokens.refreshToken, clientID: client.id, resource: nil, host: host)
        )
        // The revoked grant doesn't come back when B's snapshot returns to A, or A's again to B.
        try macA.mergePeerSnapshot(macB.peerSnapshot(), publicResources: [resource])
        XCTAssertTrue(macA.allGrants.isEmpty)
        try macB.mergePeerSnapshot(macA.peerSnapshot(), publicResources: [resource])
        XCTAssertTrue(macB.allGrants.isEmpty)
    }

    func testReconnectOnOneMacReplacesTheGrantOnTheOther() throws {
        let clock = Clock()
        let macA = makeAuthority(clock: clock)
        let macB = makeAuthority(clock: clock)
        let (client, _) = try connect(macA)
        try macB.mergePeerSnapshot(macA.peerSnapshot(), publicResources: [resource])
        let old = try XCTUnwrap(macB.allGrants.first).id

        clock.advance(30)
        _ = try connect(macA, client: client)
        try macB.mergePeerSnapshot(macA.peerSnapshot(), publicResources: [resource])
        XCTAssertEqual(macB.allGrants.count, 1)
        XCTAssertNotEqual(macB.allGrants.first?.id, old)
    }
}

final class PublicSiteTests: XCTestCase {
    /// The test bundle doesn't hold the app icons, which belong to the app bundle.
    private var bundleWithoutIcons: Bundle { Bundle(for: PublicSiteTests.self) }

    private func body(_ served: ServedResponse?) -> (status: Int, headers: [String: String], body: Data)? {
        guard case .raw(let status, let headers, let body)? = served else { return nil }
        return (status, headers, body)
    }

    func testHomePageIsHTMLThatLinksTheFavicon() throws {
        let served = try XCTUnwrap(
            body(PublicSite.response(for: message(path: "/"), bundle: bundleWithoutIcons))
        )
        XCTAssertEqual(served.status, 200)
        XCTAssertTrue(try XCTUnwrap(served.headers["Content-Type"]).hasPrefix("text/html"))
        let html = String(decoding: served.body, as: UTF8.self)
        XCTAssertTrue(html.contains(#"href="/favicon.ico""#))
    }

    func testHeadReturnsHeadersWithoutABody() throws {
        let served = try XCTUnwrap(
            body(PublicSite.response(for: message(method: "HEAD", path: "/"), bundle: bundleWithoutIcons))
        )
        XCTAssertEqual(served.status, 200)
        XCTAssertTrue(served.body.isEmpty)
    }

    func testOtherMethodsGet405() throws {
        for path in ["/", "/favicon.ico"] {
            let served = try XCTUnwrap(
                body(PublicSite.response(for: message(method: "POST", path: path), bundle: bundleWithoutIcons))
            )
            XCTAssertEqual(served.status, 405, path)
            XCTAssertEqual(served.headers["Allow"], "GET, HEAD")
        }
    }

    func testIconPathsAnswer404WhenTheBundleLacksTheFile() throws {
        XCTAssertNil(bundleWithoutIcons.url(forResource: "imcp-favicon", withExtension: "ico"))
        for path in PublicSite.iconFiles.keys {
            let served = try XCTUnwrap(
                body(PublicSite.response(for: message(path: path), bundle: bundleWithoutIcons)),
                path
            )
            XCTAssertEqual(served.status, 404, path)
        }
    }

    /// A bundle that holds the app's real public icon files, as the app bundle does.
    private func bundleWithIcons() throws -> Bundle {
        let source = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "App/PublicIcons", directoryHint: .isDirectory)
        let root = FileManager.default.temporaryDirectory.appending(path: "PublicSiteTests-\(UUID().uuidString).bundle")
        let resources = root.appending(path: "Contents/Resources", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        for name in try FileManager.default.contentsOfDirectory(atPath: source.path) {
            try FileManager.default.copyItem(at: source.appending(path: name), to: resources.appending(path: name))
        }
        return try XCTUnwrap(Bundle(url: root))
    }

    func testIconFilesAreServedWithTheirContentType() throws {
        let bundle = try bundleWithIcons()
        let pngSignature = Data([0x89, 0x50, 0x4E, 0x47])
        let icoSignature = Data([0x00, 0x00, 0x01, 0x00])
        for (path, file) in PublicSite.iconFiles {
            let served = try XCTUnwrap(body(PublicSite.response(for: message(path: path), bundle: bundle)), path)
            XCTAssertEqual(served.status, 200, path)
            XCTAssertEqual(served.headers["Content-Type"], file.contentType, path)
            XCTAssertEqual(served.body.prefix(4), file.ext == "ico" ? icoSignature : pngSignature, path)
        }
    }

    func testTheIconsAreTheSizesThatTheServerInfoNames() throws {
        let bundle = try bundleWithIcons()
        for icon in ServerIdentity.iconPaths {
            let served = try XCTUnwrap(body(PublicSite.response(for: message(path: icon.path), bundle: bundle)))
            // A PNG's width and height are the two big-endian integers after the "IHDR" tag.
            let width = served.body[16 ..< 20].reduce(0) { $0 << 8 | Int($1) }
            let height = served.body[20 ..< 24].reduce(0) { $0 << 8 | Int($1) }
            XCTAssertEqual([width, height], [icon.size, icon.size], icon.path)
        }
    }

    func testOtherPathsAreNotHandled() {
        XCTAssertFalse(PublicSite.handles(path: "/mcp"))
        XCTAssertNil(PublicSite.response(for: message(path: "/mcp"), bundle: bundleWithoutIcons))
    }
}

final class ServerIdentityTests: XCTestCase {
    private func serverInfo(_ data: Data) throws -> [String: Any] {
        let message = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let result = try XCTUnwrap(message["result"] as? [String: Any])
        return try XCTUnwrap(result["serverInfo"] as? [String: Any])
    }

    func testOriginAcceptsOnlyPlainHostNames() {
        XCTAssertEqual(ServerIdentity.origin(forHost: "Mac-A.imcp.dev"), "https://mac-a.imcp.dev")
        for host in [nil, "", "evil.com/x", "a b", "host:443", "user@host", "?x"] as [String?] {
            XCTAssertNil(ServerIdentity.origin(forHost: host), host ?? "nil")
        }
    }

    func testInitializeResultGetsTitleWebsiteAndIconsOnTheRequestedHost() throws {
        let result = Data(
            #"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-06-18","capabilities":{},"serverInfo":{"name":"iMCP","version":"1.0"}}}"#
                .utf8
        )
        let info = try serverInfo(ServerIdentity.decorate(result, origin: "https://mac-a.imcp.dev"))
        XCTAssertEqual(info["name"] as? String, "iMCP")
        XCTAssertEqual(info["title"] as? String, "iMCP+")
        XCTAssertEqual(info["websiteUrl"] as? String, "https://mac-a.imcp.dev")
        let icons = try XCTUnwrap(info["icons"] as? [[String: Any]])
        XCTAssertEqual(
            icons.compactMap { $0["src"] as? String },
            ["https://mac-a.imcp.dev/icon-512.png", "https://mac-a.imcp.dev/icon-192.png"]
        )
        XCTAssertEqual(icons.compactMap { $0["mimeType"] as? String }, ["image/png", "image/png"])
        XCTAssertEqual(icons.compactMap { ($0["sizes"] as? [String])?.first }, ["512x512", "192x192"])
    }

    func testWithoutAHostOnlyTheTitleIsAdded() throws {
        let result = Data(#"{"id":1,"result":{"serverInfo":{"name":"iMCP","version":"1"}}}"#.utf8)
        let info = try serverInfo(ServerIdentity.decorate(result, origin: nil))
        XCTAssertEqual(info["title"] as? String, "iMCP+")
        XCTAssertNil(info["icons"])
        XCTAssertNil(info["websiteUrl"])
    }

    func testFallbackDataURIServesIconWithoutAHost() throws {
        let result = Data(#"{"id":1,"result":{"serverInfo":{"name":"iMCP","version":"1"}}}"#.utf8)
        let dataURI = "data:image/png;base64,iVBORw0KGgo="
        let info = try serverInfo(ServerIdentity.decorate(result, origin: nil, fallbackIconDataURI: dataURI))
        XCTAssertEqual(info["title"] as? String, "iMCP+")
        XCTAssertNil(info["websiteUrl"])
        let icons = try XCTUnwrap(info["icons"] as? [[String: Any]])
        XCTAssertEqual(icons.count, 1)
        XCTAssertEqual(icons[0]["src"] as? String, dataURI)
        XCTAssertEqual(icons[0]["mimeType"] as? String, "image/png")
        XCTAssertEqual(icons[0]["sizes"] as? [String], ["192x192"])
    }

    func testOtherMessagesPassThroughUnchanged() {
        let messages = [
            #"{"jsonrpc":"2.0","id":2,"result":{"tools":[]}}"#,
            #"{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}"#,
            #"{"jsonrpc":"2.0","id":3,"result":{"content":[{"type":"text","text":"serverInfo"}]}}"#,
        ].map { Data($0.utf8) }
        for message in messages {
            XCTAssertEqual(ServerIdentity.decorate(message, origin: "https://imcp.dev"), message)
        }
    }

    func testAClientSeesTheIdentityInTheInitializeResult() async throws {
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        let server = MCP.Server(name: "iMCP", version: "1")
        try await server.start(transport: IdentityTransport(serverTransport, origin: "https://imcp.dev"))
        let client = MCP.Client(name: "test", version: "1")
        let result = try await client.connect(transport: clientTransport)

        XCTAssertEqual(result.serverInfo?.title, "iMCP+")
        XCTAssertEqual(result.serverInfo?.websiteURL, "https://imcp.dev")
        XCTAssertEqual(result.serverInfo?.icons?.first?.src, "https://imcp.dev/icon-512.png")
        XCTAssertEqual(result.serverInfo?.icons?.first?.mimeType, "image/png")
        XCTAssertEqual(result.serverInfo?.icons?.first?.sizes, ["512x512"])
        await client.disconnect()
        await server.stop()
    }
}

// MARK: - Hub

final class SyncedSettingsTests: XCTestCase {
    func testARemoteClientIsToldWhichMacAnsweredAndWhenItStandsIn() {
        var macs = HubMacs(order: ["macbook-pro", "home-server"], nicknames: ["home-server": "Home Server"])
        XCTAssertNil(macs.answerNote(from: "macbook-pro", among: ["home-server"], isWrite: false))
        XCTAssertEqual(
            macs.answerNote(from: "macbook-pro", among: ["home-server"], isWrite: true),
            "Done on macbook-pro."
        )
        XCTAssertTrue(
            macs.answerNote(from: "macbook-pro", among: ["home-server"], isWrite: false, failed: true)?
                .hasPrefix("This came from ") == true
        )
        let standIn = macs.answerNote(from: "home-server", among: ["macbook-pro"], isWrite: false)
        XCTAssertEqual(standIn?.hasPrefix("Answered by Home Server, which is standing in because macbook-pro"), true)
        macs.paused = ["macbook-pro"]
        XCTAssertNil(macs.answerNote(from: "home-server", among: ["macbook-pro"], isWrite: false))
        XCTAssertNil(macs.answerNote(from: "home-server", among: [], isWrite: true))
    }

    func testArrangementOrdersNamesAndPauses() throws {
        let macs = HubMacs(
            order: ["home-server", "gone"],
            paused: ["home-server"],
            nicknames: ["home-server": "Basement"]
        )
        XCTAssertEqual(macs.arranged(["macbook-pro", "home-server"]), ["home-server", "macbook-pro"])
        XCTAssertEqual(macs.name(for: "home-server"), "Basement")
        XCTAssertEqual(macs.name(for: "macbook-pro"), "macbook-pro")
        XCTAssertTrue(macs.isPaused("home-server"))
        XCTAssertEqual(HubMacs.cleanNickname("  Office\u{7} Mac\n"), "Office Mac")
        XCTAssertEqual(HubMacs.cleanNickname(String(repeating: "x", count: 80)).count, 60)

        // The hub's answer decodes with and without an arrangement.
        let json =
            #"{"now":1,"settings":{},"peers":[],"serving":"home-server","order":["home-server"],"#
            + #""macs":{"order":["home-server"],"paused":[],"nicknames":{"home-server":"Basement"}}}"#
        let response = try JSONDecoder().decode(HubSyncResponse.self, from: Data(json.utf8))
        XCTAssertEqual(response.macs?.name(for: "home-server"), "Basement")
        let old = try JSONDecoder().decode(
            HubSyncResponse.self,
            from: Data(#"{"now":1,"settings":{},"peers":[]}"#.utf8)
        )
        XCTAssertNil(old.macs)
    }

    func testSharedAndPerMacKeys() {
        for key in [
            "calendarEnabled", "disabledTools", "writesEnabled.NotesService", "unattendedAutoApprove",
            "sendFromDraftCards", "connectionNotificationMode", "mutedConnectionNotificationApps",
            "calendarSelection", "reminderListSelection", "approveOnIPhone", "iPhoneApprovalsGrantFullAccess",
            "mobileActivityHistoryEnabled",
        ] {
            XCTAssertTrue(SyncedSettings.isSynced(key), key)
        }
        for key in [
            "terminalEnabled", "terminalTools", "failoverRole", "failoverOwnNode", "cloudflareTunnelHostname",
            "me.mattt.iMCP.filesRoots", "writesEnabled.", "writesEnabled.TerminalService", "hubSettingsState",
        ] {
            XCTAssertFalse(SyncedSettings.isSynced(key), key)
        }
    }

    func testValuesRoundTripThroughTheHubEncoding() throws {
        let values: [Any] = [true, false, Data([1, 2, 3]), "firstConnection", ["a", "b"], ["app": "Claude"], 7]
        for value in values {
            let text = try XCTUnwrap(SyncedSettings.encode(value))
            let back = try XCTUnwrap(SyncedSettings.decode(text))
            XCTAssertEqual(back as? NSObject, value as? NSObject, "\(value)")
        }
        XCTAssertNil(SyncedSettings.encode(nil))
        XCTAssertNil(SyncedSettings.decode("not base64"))
    }
}

final class HubSettingsStateTests: XCTestCase {
    private func entry(_ value: String?, _ at: Double, _ node: String = "other") -> HubSettingEntry {
        HubSettingEntry(value: value, updatedAt: at, node: node)
    }

    func testFirstSyncGivesExistingValuesAnOldStampSoTheSharedOnesWin() {
        var state = HubSettingsState()
        let local: [String: String?] = ["a": "local", "unset": String?.none]
        state.recordLocal(local, now: 5_000, firstStamp: 0)
        XCTAssertEqual(state.pendingChanges, [HubSettingChange(key: "a", value: "local", updatedAt: 0)])
        state.markSent(["a"])
        let writes = state.takeRemote(["a": entry("shared", 10)]) { _ in true }
        XCTAssertEqual(writes, ["a": "shared"])
        XCTAssertTrue(state.pendingChanges.isEmpty)
    }

    func testALocalChangeAfterTheFirstSyncIsStampedNowAndBeatsOlderSharedValues() {
        var state = HubSettingsState()
        state.recordLocal(["a": "one"], now: 1_000, firstStamp: 0)
        state.markSent(["a"])
        state.recordLocal(["a": "two"], now: 2_000, firstStamp: 0)
        XCTAssertEqual(state.pendingChanges, [HubSettingChange(key: "a", value: "two", updatedAt: 2_000)])
        XCTAssertEqual(state.takeRemote(["a": entry("older", 1_500)]) { _ in true }, [:])
        XCTAssertEqual(state.pendingChanges.map(\.value), ["two"])
    }

    func testANewerSharedValueReplacesAnUnsentOlderLocalChange() {
        var state = HubSettingsState(hasSynced: true)
        state.recordLocal(["a": "mine"], now: 1_000, firstStamp: 0)
        XCTAssertEqual(state.takeRemote(["a": entry("theirs", 3_000)]) { _ in true }, ["a": "theirs"])
        XCTAssertTrue(state.pendingChanges.isEmpty)
    }

    func testRemovalsTravelBothWays() {
        var state = HubSettingsState(hasSynced: true)
        state.recordLocal(["a": "x"], now: 1_000, firstStamp: 0)
        state.markSent(["a"])
        state.recordLocal([:], now: 2_000, firstStamp: 0)
        XCTAssertEqual(state.pendingChanges, [HubSettingChange(key: "a", value: nil, updatedAt: 2_000)])
        state.markSent(["a"])
        XCTAssertEqual(state.takeRemote(["a": entry("back", 3_000)]) { _ in true }, ["a": "back"])
        let removal: [String: String?] = ["a": String?.none]
        XCTAssertEqual(state.takeRemote(["a": entry(nil, 4_000)]) { _ in true }, removal)
    }

    func testSettlingStopsAValueThatReadsBackDifferentlyFromEchoing() {
        var state = HubSettingsState(hasSynced: true)
        _ = state.takeRemote(["cal": entry("with-a-calendar-this-mac-lacks", 10)]) { _ in true }
        state.settle(["cal": "without-it"], keys: ["cal"])
        state.recordLocal(["cal": "without-it"], now: 20, firstStamp: 0)
        XCTAssertTrue(state.pendingChanges.isEmpty)
    }

    func testUnsyncedKeysFromTheHubAreIgnored() {
        var state = HubSettingsState()
        XCTAssertEqual(state.takeRemote(["failoverRole": entry("primary", 10)]) { SyncedSettings.isSynced($0) }, [:])
    }

    func testAChangeIsSentWithANullValueNotLeftOut() throws {
        let data = try JSONEncoder().encode(HubSettingChange(key: "a", value: nil, updatedAt: 1))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertTrue(object["value"] is NSNull)
    }
}

final class CalendarPortabilityTests: XCTestCase {
    func testAChoiceTravelsByAccountAndTitleBetweenMacsWithOtherIdentifiers() throws {
        let work = CalendarNames.name(account: "iCloud", title: "Work")
        let home = CalendarNames.name(account: "iCloud", title: "Home")
        let only = CalendarNames.name(account: "Google", title: "Only here")
        let macA = CalendarNames([(id: "A-work", name: work), (id: "A-home", name: home), (id: "A-only", name: only)])
        let macB = CalendarNames([(id: "B-work", name: work), (id: "B-home", name: home)])
        let selection = CalendarSelection(
            showsNewCalendars: false,
            selected: ["A-work", "A-only", "A-gone"],
            deselected: ["A-home"]
        )
        let portable = try XCTUnwrap(CalendarPortability.portable(try JSONEncoder().encode(selection), names: macA))
        let local = try XCTUnwrap(CalendarPortability.local(portable, names: macB))
        let onB = try JSONDecoder().decode(CalendarSelection.self, from: local)
        XCTAssertFalse(onB.showsNewCalendars)
        XCTAssertEqual(onB.selected, ["B-work"])
        XCTAssertEqual(onB.deselected, ["B-home"])
    }

    func testThePortableFormIsStableSoAnUnchangedChoiceIsNotResent() throws {
        let names = CalendarNames((0 ..< 20).map { (id: "id\($0)", name: "acct\u{1F}cal\($0)") })
        let selection = CalendarSelection(selected: Set((0 ..< 20).map { "id\($0)" }))
        let first = CalendarPortability.portable(try JSONEncoder().encode(selection), names: names)
        let second = CalendarPortability.portable(try JSONEncoder().encode(selection), names: names)
        XCTAssertEqual(first, second)
    }
}

/// A stand-in for the hub Worker: the latest change wins, grants are kept per Mac, and signing keys and
/// signatures are relayed unchecked.
private final class FakeHub: @unchecked Sendable {
    private let lock = NSLock()
    private var settings: [String: [String: Any]] = [:]
    private var grants: [String: (hash: String, json: String, signature: String?, issuedAt: Int64?)] = [:]
    private var seen: [String: Double] = [:]
    private var signingKeys: [String: String] = [:]
    private var macs: [String: Any]?
    private(set) var tokens: [String] = []
    private var leavingMarks: [Bool] = []
    var now: Double = 1_000_000

    /// Whether each sync so far said that its Mac is leaving.
    var leaving: [Bool] { lock.withLock { leavingMarks } }

    /// The Mac whose change the hub holds for `key`.
    func node(of key: String) -> String? { lock.withLock { settings[key]?["node"] as? String } }

    /// The grant snapshot the hub holds for a Mac, as it could read it.
    func grantsJSON(of node: String) -> String? { lock.withLock { grants[node]?.json } }

    /// What someone holding only the hub key can post: grants and a signing key under any Mac's name.
    func plantGrants(
        node: String,
        json: String,
        hash: String,
        signature: String?,
        issuedAt: Int64?,
        signingKey: String? = nil
    ) {
        lock.withLock {
            grants[node] = (hash, json, signature, issuedAt)
            seen[node] = now
            if let signingKey { signingKeys[node] = signingKey }
        }
    }

    /// The arrangement a Mac posted, kept raw as the hub keeps it.
    func setMacs(_ object: [String: Any]) -> [String: Any] {
        lock.withLock {
            macs = object
            return object
        }
    }

    /// What someone holding only the hub key can post: an arrangement under any Mac's name.
    func plantMacs(_ value: HubMacs) throws {
        let data = try JSONEncoder().encode(value)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        lock.withLock { macs = object }
    }

    /// What someone holding only the hub key can post: a setting under any Mac's name.
    func plantSetting(_ key: String, value: String?, updatedAt: Double, node: String, sig: String?) {
        lock.withLock {
            var entry: [String: Any] = ["value": value ?? NSNull(), "updatedAt": updatedAt, "node": node]
            if let sig { entry["sig"] = sig }
            settings[key] = entry
        }
    }

    var transport: HubClient.Transport {
        { request in
            let ok = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if request.url?.path.hasSuffix("/forget") == true { return (Data("{}".utf8), ok) }
            let body = try XCTUnwrap(request.httpBody)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let answer: [String: Any]
            if request.url?.path.hasSuffix("/macs") == true {
                answer = ["macs": self.setMacs(object)]
            } else {
                answer = self.lock.withLock {
                    self.sync(object, token: request.value(forHTTPHeaderField: "Authorization"))
                }
            }
            let data = try JSONSerialization.data(withJSONObject: answer)
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (data, response)
        }
    }

    private func sync(_ body: [String: Any], token: String?) -> [String: Any] {
        tokens.append(token ?? "")
        leavingMarks.append(body["leaving"] as? Bool ?? false)
        now += 1
        let node = body["node"] as? String ?? ""
        seen[node] = now
        signingKeys[node] = body["signingKey"] as? String
        for change in body["settings"] as? [[String: Any]] ?? [] {
            guard let key = change["key"] as? String, let at = change["updatedAt"] as? Double else { continue }
            let sig = change["sig"] as? String
            if let existing = settings[key], let existingAt = existing["updatedAt"] as? Double {
                let existingSigned = existing["sig"] != nil
                if existingSigned && sig == nil { continue }
                if existingSigned == (sig != nil) && at <= existingAt { continue }
            }
            var entry: [String: Any] = ["value": change["value"] ?? NSNull(), "updatedAt": at, "node": node]
            if let sig { entry["sig"] = sig }
            settings[key] = entry
        }
        if let json = body["grants"] as? String, let hash = body["grantsHash"] as? String {
            grants[node] = (
                hash, json, body["grantsSignature"] as? String, (body["grantsIssuedAt"] as? NSNumber)?.int64Value
            )
        }
        let known = body["knownGrants"] as? [String: String] ?? [:]
        let peers: [[String: Any]] = Set(seen.keys).union(grants.keys).subtracting([node]).sorted().map { peer in
            var entry: [String: Any] = [
                "node": peer, "lastSeen": seen[peer] ?? NSNull(), "signingKey": signingKeys[peer] ?? NSNull(),
            ]
            if let stored = grants[peer] {
                entry["grantsHash"] = stored.hash
                if known[peer] != stored.hash {
                    entry["grants"] = stored.json
                    entry["grantsSignature"] = stored.signature ?? NSNull()
                    entry["grantsIssuedAt"] = stored.issuedAt.map { NSNumber(value: $0) } ?? NSNull()
                }
            }
            return entry
        }
        var answer: [String: Any] = ["now": now, "settings": settings, "peers": peers, "serving": "mac-a"]
        if let macs { answer["macs"] = macs }
        return answer
    }
}

@MainActor
final class HubControllerTests: XCTestCase {
    private var suites: [String] = []

    override func tearDown() {
        for suite in suites { TestDefaults.suite(named: suite)?.removePersistentDomain(forName: suite) }
        super.tearDown()
    }

    private func makeMac(
        _ node: String,
        role: HubRole,
        hub: FakeHub,
        oauth: OAuthAuthority,
        resources: Set<String>? = nil,
        autoTrusted: Set<String> = ["mac-a", "mac-b", "mac-c", "mac-d"],
        restarting saved: UserDefaults? = nil,
        syncTiming: HubController.SyncTiming = .init(),
        workspaceNotifications: NotificationCenter = NotificationCenter()
    ) throws -> (
        HubController, UserDefaults
    ) {
        let suite = "HubControllerTests-\(node)-\(UUID().uuidString)"
        if saved == nil { suites.append(suite) }
        let defaults = try saved ?? XCTUnwrap(TestDefaults.suite(named: suite))
        defaults.set(node, forKey: HubIdentity.DefaultsKey.ownNode)
        defaults.set("imcp.test", forKey: HubIdentity.DefaultsKey.nodeDomain)
        defaults.set(role.rawValue, forKey: HubIdentity.DefaultsKey.role)
        let tunnel = CloudflareTunnelController(
            secretStorage: InMemoryCloudflareSecretStorage(),
            defaults: defaults,
            containerCertURL: URL(fileURLWithPath: "/nonexistent/cert.pem"),
            certSearchURLs: [],
            computerName: node
        )
        let controller = HubController(
            tunnel: tunnel,
            defaults: defaults,
            oauth: oauth,
            transport: hub.transport,
            computerName: node,
            calendarNames: { [:] },
            publicResources: resources.map { set in { set } },
            autoTrustedNodes: autoTrusted,
            syncTiming: syncTiming,
            workspaceNotifications: workspaceNotifications
        )
        controller.useKey(Data(repeating: 4, count: 32))
        return (controller, defaults)
    }

    func testIdentityComesFromThisMacAndTheTunnelServesItsOwnAddress() throws {
        let hub = FakeHub()
        let (mac, _) = try makeMac(
            "home-server",
            role: .fallback,
            hub: hub,
            oauth: OAuthAuthority(storage: InMemoryOAuthGrantStorage())
        )
        XCTAssertEqual(mac.identity, HubIdentity(node: "home-server", domain: "imcp.test", role: .fallback))
        XCTAssertEqual(mac.identity?.nodeHost, "home-server.imcp.test")
    }

    func testASettingChangedOnOneMacReachesTheOther() async throws {
        let hub = FakeHub()
        let (macA, defaultsA) = try makeMac(
            "mac-a",
            role: .primary,
            hub: hub,
            oauth: OAuthAuthority(storage: InMemoryOAuthGrantStorage())
        )
        let (macB, defaultsB) = try makeMac(
            "mac-b",
            role: .fallback,
            hub: hub,
            oauth: OAuthAuthority(storage: InMemoryOAuthGrantStorage())
        )
        defaultsA.set(true, forKey: "calendarEnabled")
        defaultsB.set(false, forKey: "calendarEnabled")
        defaultsB.set(true, forKey: "terminalEnabled")

        // The primary joined first and the fallback's earlier values lose to the shared ones.
        await macA.syncNow()
        await macB.syncNow()
        XCTAssertTrue(defaultsB.bool(forKey: "calendarEnabled"))
        XCTAssertTrue(defaultsB.bool(forKey: "terminalEnabled"), "Terminal stays per Mac")
        XCTAssertNil(macA.lastError)
        XCTAssertEqual(hub.tokens.first, "Bearer \(Data(repeating: 4, count: 32).base64EncodedString())")

        var applied: Set<String> = []
        macA.onSettingsApplied = { applied.formUnion($0) }
        defaultsB.set(true, forKey: "mobileActivityHistoryEnabled")
        ServiceWrites.setEnabled(false, serviceID: "NotesService", defaults: defaultsB)
        await macB.syncNow()
        await macA.syncNow()
        XCTAssertTrue(defaultsA.bool(forKey: "mobileActivityHistoryEnabled"))
        XCTAssertFalse(ServiceWrites.isEnabled(serviceID: "NotesService", defaultValue: true, defaults: defaultsA))
        XCTAssertEqual(applied, ["mobileActivityHistoryEnabled", "writesEnabled.NotesService"])
        XCTAssertNil(defaultsA.object(forKey: "terminalEnabled"))

        // Taking a value doesn't send it back as a change of its own.
        await macA.syncNow()
        XCTAssertEqual(hub.node(of: "mobileActivityHistoryEnabled"), "mac-b")
        XCTAssertEqual(hub.node(of: "calendarEnabled"), "mac-a")
    }

    func testDisabledToolsArrivingUnderFormerNamesAreRenamedOnArrival() async throws {
        let hub = FakeHub()
        let (macA, defaultsA) = try makeMac(
            "mac-a",
            role: .primary,
            hub: hub,
            oauth: OAuthAuthority(storage: InMemoryOAuthGrantStorage())
        )
        let (macB, defaultsB) = try makeMac(
            "mac-b",
            role: .fallback,
            hub: hub,
            oauth: OAuthAuthority(storage: InMemoryOAuthGrantStorage())
        )
        // A Mac that hasn't taken the rename move yet still reports the former names.
        let former: Set<String> = ["remctl_today", "notesctl_search", "reminders_update"]
        defaultsA.set(try JSONEncoder().encode(former), forKey: ToolNameMigration.disabledToolsKey)
        var applied: Set<String> = []
        macB.onSettingsApplied = { applied.formUnion($0) }

        await macA.syncNow()
        await macB.syncNow()
        let arrived = try XCTUnwrap(defaultsB.data(forKey: ToolNameMigration.disabledToolsKey))
        XCTAssertEqual(
            try JSONDecoder().decode(Set<String>.self, from: arrived),
            ["reminders_today_numbered", "notes_search", "reminders_update"]
        )
        XCTAssertTrue(applied.contains(ToolNameMigration.disabledToolsKey))
        // Taking the renamed value doesn't send it back as a change of its own.
        await macB.syncNow()
        XCTAssertEqual(hub.node(of: ToolNameMigration.disabledToolsKey), "mac-a")
    }

    func testGrantsReachTheOtherMacThroughTheHub() async throws {
        let hub = FakeHub()
        let resource = "https://mac.example.com/mcp"
        let oauthA = OAuthAuthority(storage: InMemoryOAuthGrantStorage())
        let oauthB = OAuthAuthority(storage: InMemoryOAuthGrantStorage())
        let oauthC = OAuthAuthority(storage: InMemoryOAuthGrantStorage())
        let (macA, _) = try makeMac("mac-a", role: .primary, hub: hub, oauth: oauthA, resources: [resource])
        let (macB, _) = try makeMac("mac-b", role: .fallback, hub: hub, oauth: oauthB, resources: [resource])
        let (macC, _) = try makeMac("mac-c", role: .fallback, hub: hub, oauth: oauthC, resources: [])
        let grant = makeGrant()
        try oauthA.mergePeerSnapshot(OAuthPeerSnapshot(grants: [grant], tombstones: [:]), publicResources: [resource])
        await macA.syncNow()
        await macB.syncNow()
        await macC.syncNow()
        XCTAssertEqual(oauthB.peerSnapshot().grants.map(\.id), [grant.id])
        XCTAssertEqual(macB.peers.map(\.node), ["mac-a"])
        XCTAssertTrue(oauthC.peerSnapshot().grants.isEmpty, "A grant for another Mac's address is dropped")

        // A Mac whose tunnel isn't up yet still takes grants for the hub's own address.
        let oauthD = OAuthAuthority(storage: InMemoryOAuthGrantStorage())
        let (macD, _) = try makeMac("mac-d", role: .fallback, hub: hub, oauth: oauthD)
        XCTAssertEqual(macD.grantResources(), ["https://imcp.test/mcp"])
        var hubGrant = makeGrant()
        hubGrant.resource = "https://imcp.test/mcp"
        try oauthA.mergePeerSnapshot(
            OAuthPeerSnapshot(grants: [hubGrant], tombstones: [:]),
            publicResources: ["https://imcp.test/mcp"]
        )
        await macA.syncNow()
        await macD.syncNow()
        XCTAssertEqual(oauthD.peerSnapshot().grants.map(\.id), [hubGrant.id])

        // A revocation on B reaches A the same way.
        try oauthB.revoke(id: grant.id)
        await macB.syncNow()
        await macA.syncNow()
        XCTAssertEqual(oauthA.peerSnapshot().grants.map(\.id), [hubGrant.id])
    }

    /// A refresh on one Mac, then the next request on the other before either Mac's regular sync (#103).
    func testATokenRefreshedOnOneMacWorksOnTheOtherAtOnce() async throws {
        let hub = FakeHub()
        let resource = "https://mac.example.com/mcp"
        let oauthA = OAuthAuthority(storage: InMemoryOAuthGrantStorage())
        let oauthB = OAuthAuthority(storage: InMemoryOAuthGrantStorage())
        let (macA, _) = try makeMac("mac-a", role: .primary, hub: hub, oauth: oauthA, resources: [resource])
        let (macB, _) = try makeMac("mac-b", role: .fallback, hub: hub, oauth: oauthB, resources: [resource])
        let refresh = OAuthAuthority.makeSecret(prefix: OAuthAuthority.refreshPrefix)
        var grant = makeGrant()
        grant.resource = resource
        grant.refreshHash = OAuthAuthority.hash(refresh)
        try oauthA.mergePeerSnapshot(OAuthPeerSnapshot(grants: [grant], tombstones: [:]), publicResources: [resource])
        await macA.syncNow()
        await macB.syncNow()

        let endpointsA = OAuthEndpoints(authority: oauthA)
        let endpointsB = OAuthEndpoints(authority: oauthB)
        func post(_ endpoints: OAuthEndpoints, _ token: String) async throws -> (status: Int, refresh: String?) {
            let body = "grant_type=refresh_token&client_id=\(grant.clientID)&refresh_token=\(token)"
            let message = HTTPRequestMessage(
                method: "POST",
                path: "/token",
                headers: ["Host": "mac.example.com", "Content-Type": "application/x-www-form-urlencoded"],
                body: Data(body.utf8),
                keepAlive: false
            )
            guard case .raw(let status, _, let data) = await endpoints.handle(message, host: "mac.example.com") else {
                XCTFail("Expected a raw response")
                return (0, nil)
            }
            let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            return (status, object?["refresh_token"] as? String)
        }

        endpointsB.setPeerSyncHandler { await macB.syncFresh() }
        endpointsA.setPeerSyncHandler { await macA.syncFresh() }
        let first = try await post(endpointsA, refresh)
        XCTAssertEqual(first.status, 200)
        let second = try await post(endpointsB, try XCTUnwrap(first.refresh))
        XCTAssertEqual(second.status, 200, "mac-b takes the new token from the hub instead of refusing it")

        // A token no Mac issued is still refused.
        let bogus = try await post(endpointsB, OAuthAuthority.makeSecret(prefix: OAuthAuthority.refreshPrefix))
        XCTAssertEqual(bogus.status, 400)
    }

    // MARK: Phone pairings

    func testAPhonePairedWithOneMacReachesTheOtherSealed() async throws {
        let hub = FakeHub()
        let resource = "https://mac.example.com/mcp"
        func mac(
            _ node: String,
            _ role: HubRole,
            restarting saved: UserDefaults? = nil
        ) throws -> (HubController, UserDefaults) {
            try makeMac(
                node,
                role: role,
                hub: hub,
                oauth: OAuthAuthority(storage: InMemoryOAuthGrantStorage()),
                resources: [resource],
                restarting: saved
            )
        }
        let (macA, _) = try mac("mac-a", .primary)
        let (macB, defaultsB) = try mac("mac-b", .fallback)
        let signingKeyB = Curve25519.Signing.PrivateKey()
        macB.useSigningKey(signingKeyB)
        let key = Data((0 ..< 32).map { UInt8($0) })
        let paired = HubPairings(
            devices: [
                .init(id: "phone-1", name: "Phone", pairedAt: Date(timeIntervalSince1970: 1_800_000_000), key: key)
            ],
            removed: ["phone-0": Date(timeIntervalSince1970: 1_700_000_000)]
        )
        var received: [HubPairings] = []
        macA.pairingsProvider = { paired }
        macB.pairingsProvider = { HubPairings() }
        macB.onPairings = { received.append($0) }

        await macA.syncNow()
        await macB.syncNow()
        // A learns B's key from B's signed snapshot, and from its next sync on seals its pairings to it.
        await macA.syncNow()
        await macA.syncNow()
        await macB.syncNow()
        XCTAssertEqual(received, [paired])

        let relayed = try XCTUnwrap(hub.grantsJSON(of: "mac-a"))
        XCTAssertFalse(relayed.contains(key.base64EncodedString()))
        XCTAssertFalse(relayed.contains("phone-1"))
        // Nothing changed, so nothing is sent or taken again.
        await macA.syncNow()
        XCTAssertEqual(hub.grantsJSON(of: "mac-a"), relayed)
        await macB.syncNow()
        XCTAssertEqual(received.count, 1)

        // After an update B reads the same snapshot once more, for what the earlier build skipped.
        let (updatedB, _) = try mac("mac-b", .fallback, restarting: defaultsB)
        updatedB.useSigningKey(signingKeyB)
        updatedB.onPairings = { received.append($0) }
        await updatedB.syncNow()
        await updatedB.syncNow()
        XCTAssertEqual(received, [paired, paired])
    }

    func testSealedPairingsOpenOnlyForTheMacTheyWereSealedTo() throws {
        let a = try XCTUnwrap(HubPairingSeal.privateKey(for: Curve25519.Signing.PrivateKey()))
        let b = try XCTUnwrap(HubPairingSeal.privateKey(for: Curve25519.Signing.PrivateKey()))
        let c = try XCTUnwrap(HubPairingSeal.privateKey(for: Curve25519.Signing.PrivateKey()))
        let (publicA, publicB) = (HubPairingSeal.publicKey(of: a), HubPairingSeal.publicKey(of: b))
        let pairings = HubPairings(removed: ["phone": Date(timeIntervalSince1970: 1)])
        let sealed = try XCTUnwrap(HubPairingSeal.seal(pairings, from: "a", to: "b", with: a, publicKey: publicB))
        XCTAssertEqual(HubPairingSeal.open(sealed, from: "a", to: "b", with: b, publicKey: publicA), pairings)
        XCTAssertNil(HubPairingSeal.open(sealed, from: "a", to: "b", with: c, publicKey: publicA))
        // Not A's own words sent back to it as B's.
        XCTAssertNil(HubPairingSeal.open(sealed, from: "b", to: "a", with: a, publicKey: publicB))
    }

    // MARK: Signed sync

    private let signedResource = "https://mac.example.com/mcp"

    /// A grant snapshot as a Mac uploads it.
    private func upload(_ grants: [OAuthGrant]) throws -> (json: String, hash: String) {
        try XCTUnwrap(HubController.encodedSnapshot(OAuthPeerSnapshot(grants: grants, tombstones: [:])))
    }

    private func grantsSignature(
        _ json: String,
        node: String,
        issuedAt: Int64,
        key: Curve25519.Signing.PrivateKey
    ) -> String? {
        HubSigning.sign(HubSigning.grantsMessage(node: node, issuedAt: issuedAt, json: json), with: key)
    }

    /// An issue stamp a little after anything a Mac has issued so far, and within the minute a Mac accepts.
    private var issued: Int64 = 0
    private func nextIssuedAt() -> Int64 {
        issued = max(issued + 1, Int64(Date().timeIntervalSince1970 * 1000) + 1_000)
        return issued
    }

    func testAPeerSnapshotIsMergedOnlyWhenATrustedMacSignedItUnderItsOwnName() async throws {
        let hub = FakeHub()
        let keyA = Curve25519.Signing.PrivateKey()
        let intruder = Curve25519.Signing.PrivateKey()
        let oauthB = OAuthAuthority(storage: InMemoryOAuthGrantStorage())
        let (macA, _) = try makeMac(
            "mac-a",
            role: .primary,
            hub: hub,
            oauth: OAuthAuthority(storage: InMemoryOAuthGrantStorage()),
            resources: [signedResource]
        )
        macA.useSigningKey(keyA)
        let (macB, _) = try makeMac("mac-b", role: .fallback, hub: hub, oauth: oauthB, resources: [signedResource])
        await macA.syncNow()
        await macB.syncNow()
        XCTAssertEqual(macB.peers.first { $0.node == "mac-a" }?.trust, .trusted)

        // Unsigned, under a trusted Mac's name.
        let unsigned = try upload([makeGrant()])
        hub.plantGrants(
            node: "mac-a",
            json: unsigned.json,
            hash: unsigned.hash,
            signature: nil,
            issuedAt: nextIssuedAt()
        )
        await macB.syncNow()
        XCTAssertTrue(oauthB.peerSnapshot().grants.isEmpty)

        // Signed with another key, under a trusted Mac's name.
        let forged = try upload([makeGrant()])
        let forgedAt = nextIssuedAt()
        hub.plantGrants(
            node: "mac-a",
            json: forged.json,
            hash: forged.hash,
            signature: grantsSignature(forged.json, node: "mac-a", issuedAt: forgedAt, key: intruder),
            issuedAt: forgedAt
        )
        await macB.syncNow()
        XCTAssertTrue(oauthB.peerSnapshot().grants.isEmpty)

        // Signed by a Mac that nobody trusted.
        let stranger = try upload([makeGrant()])
        let intruderKey = HubSigning.publicKey(of: intruder)
        let strangerAt = nextIssuedAt()
        hub.plantGrants(
            node: "intruder",
            json: stranger.json,
            hash: stranger.hash,
            signature: grantsSignature(stranger.json, node: "intruder", issuedAt: strangerAt, key: intruder),
            issuedAt: strangerAt,
            signingKey: intruderKey
        )
        await macB.syncNow()
        XCTAssertTrue(oauthB.peerSnapshot().grants.isEmpty)
        XCTAssertEqual(
            macB.peers.first { $0.node == "intruder" }?.trust,
            .notTrusted(fingerprint: HubSigning.fingerprint(intruderKey))
        )
        XCTAssertNil(macB.trustStore.pins["intruder"])

        // A's own signature, replayed under another of the owner's Macs that presents A's key.
        let replayed = try upload([makeGrant()])
        let replayedAt = nextIssuedAt()
        hub.plantGrants(
            node: "mac-d",
            json: replayed.json,
            hash: replayed.hash,
            signature: grantsSignature(replayed.json, node: "mac-a", issuedAt: replayedAt, key: keyA),
            issuedAt: replayedAt,
            signingKey: HubSigning.publicKey(of: keyA)
        )
        await macB.syncNow()
        XCTAssertTrue(oauthB.peerSnapshot().grants.isEmpty)

        // Signed by the trusted Mac under its own name.
        let good = makeGrant()
        let signed = try upload([good])
        let signedAt = nextIssuedAt()
        hub.plantGrants(
            node: "mac-a",
            json: signed.json,
            hash: signed.hash,
            signature: grantsSignature(signed.json, node: "mac-a", issuedAt: signedAt, key: keyA),
            issuedAt: signedAt
        )
        await macB.syncNow()
        XCTAssertEqual(oauthB.peerSnapshot().grants.map(\.id), [good.id])
    }

    func testAMacOutsideTheBootstrapIsTakenOnlyOnceTheOwnerTrustsIt() async throws {
        let hub = FakeHub()
        let oauthOffice = OAuthAuthority(storage: InMemoryOAuthGrantStorage())
        let oauthB = OAuthAuthority(storage: InMemoryOAuthGrantStorage())
        let (office, _) = try makeMac(
            "office",
            role: .fallback,
            hub: hub,
            oauth: oauthOffice,
            resources: [signedResource]
        )
        let (macB, _) = try makeMac("mac-b", role: .fallback, hub: hub, oauth: oauthB, resources: [signedResource])
        let grant = makeGrant()
        try oauthOffice.mergePeerSnapshot(
            OAuthPeerSnapshot(grants: [grant], tombstones: [:]),
            publicResources: [signedResource]
        )
        await office.syncNow()
        await macB.syncNow()
        XCTAssertTrue(oauthB.peerSnapshot().grants.isEmpty)
        let key = try XCTUnwrap(office.signingPublicKey)
        XCTAssertEqual(
            macB.peers.first { $0.node == "office" }?.trust,
            .notTrusted(fingerprint: HubSigning.fingerprint(key))
        )

        await macB.trust("office", expectedKey: key)
        XCTAssertEqual(macB.trustStore.pins["office"], key)
        XCTAssertEqual(macB.peers.first { $0.node == "office" }?.trust, .trusted)
        XCTAssertEqual(oauthB.peerSnapshot().grants.map(\.id), [grant.id])
    }

    func testASharedSettingIsAppliedOnlyWhenATrustedMacSignedIt() async throws {
        let hub = FakeHub()
        let keyA = Curve25519.Signing.PrivateKey()
        let intruder = Curve25519.Signing.PrivateKey()
        let (macA, _) = try makeMac(
            "mac-a",
            role: .primary,
            hub: hub,
            oauth: OAuthAuthority(storage: InMemoryOAuthGrantStorage())
        )
        macA.useSigningKey(keyA)
        let (macB, defaultsB) = try makeMac(
            "mac-b",
            role: .fallback,
            hub: hub,
            oauth: OAuthAuthority(storage: InMemoryOAuthGrantStorage())
        )
        await macA.syncNow()
        await macB.syncNow()

        let key = Unattended.defaultsKey
        let on = try XCTUnwrap(SyncedSettings.encode(true))
        let now = Date().timeIntervalSince1970 * 1000
        func sig(_ signer: Curve25519.Signing.PrivateKey, at stamp: Double) -> String? {
            HubSigning.sign(
                HubSigning.settingMessage(node: "mac-a", key: key, value: on, updatedAt: stamp),
                with: signer
            )
        }

        hub.plantSetting(key, value: on, updatedAt: now + 2, node: "mac-a", sig: nil)
        await macB.syncNow()
        XCTAssertNil(defaultsB.object(forKey: key), "Unsigned")

        hub.plantSetting(key, value: on, updatedAt: now + 2, node: "mac-a", sig: sig(intruder, at: now + 2))
        await macB.syncNow()
        XCTAssertNil(defaultsB.object(forKey: key), "Signed with another key")

        hub.plantSetting(key, value: on, updatedAt: now + 2, node: "mac-a", sig: sig(keyA, at: now + 1))
        await macB.syncNow()
        XCTAssertNil(defaultsB.object(forKey: key), "Signed for another stamp")

        let ahead = now + 5 * 60_000
        hub.plantSetting(key, value: on, updatedAt: ahead, node: "mac-a", sig: sig(keyA, at: ahead))
        await macB.syncNow()
        XCTAssertNil(defaultsB.object(forKey: key), "Stamped too far ahead")

        // The refused entries weren't recorded as newer, so an older signed one is still taken.
        hub.plantSetting(key, value: on, updatedAt: now + 1, node: "mac-a", sig: sig(keyA, at: now + 1))
        await macB.syncNow()
        XCTAssertTrue(defaultsB.bool(forKey: key))
    }

    func testAMacPresentingANewKeyIsRefusedUntilTheOwnerTrustsIt() async throws {
        let hub = FakeHub()
        let oauthA = OAuthAuthority(storage: InMemoryOAuthGrantStorage())
        let oauthB = OAuthAuthority(storage: InMemoryOAuthGrantStorage())
        let (macA, defaultsA) = try makeMac(
            "mac-a",
            role: .primary,
            hub: hub,
            oauth: oauthA,
            resources: [signedResource]
        )
        let (macB, defaultsB) = try makeMac(
            "mac-b",
            role: .fallback,
            hub: hub,
            oauth: oauthB,
            resources: [signedResource]
        )
        await macA.syncNow()
        await macB.syncNow()
        let pinned = try XCTUnwrap(macA.signingPublicKey)
        XCTAssertEqual(macB.trustStore.pins["mac-a"], pinned)

        let replacement = Curve25519.Signing.PrivateKey()
        macA.useSigningKey(replacement)
        let grant = makeGrant()
        try oauthA.mergePeerSnapshot(
            OAuthPeerSnapshot(grants: [grant], tombstones: [:]),
            publicResources: [signedResource]
        )
        defaultsA.set(true, forKey: "mobileActivityHistoryEnabled")
        await macA.syncNow()
        await macB.syncNow()
        XCTAssertTrue(oauthB.peerSnapshot().grants.isEmpty)
        XCTAssertNil(defaultsB.object(forKey: "mobileActivityHistoryEnabled"))
        XCTAssertEqual(macB.trustStore.pins["mac-a"], pinned, "A new key is never pinned on its own")
        XCTAssertEqual(
            macB.peers.first { $0.node == "mac-a" }?.trust,
            .keyChanged(fingerprint: HubSigning.fingerprint(HubSigning.publicKey(of: replacement)))
        )

        let trusted = await macB.trust("mac-a", expectedKey: HubSigning.publicKey(of: replacement))
        XCTAssertTrue(trusted)
        XCTAssertEqual(oauthB.peerSnapshot().grants.map(\.id), [grant.id])
        XCTAssertTrue(defaultsB.bool(forKey: "mobileActivityHistoryEnabled"))
    }

    func testFirstUsePinningHappensAtMostOncePerName() async throws {
        let hub = FakeHub()
        let (macA, _) = try makeMac(
            "mac-a",
            role: .primary,
            hub: hub,
            oauth: OAuthAuthority(storage: InMemoryOAuthGrantStorage())
        )
        let (macB, _) = try makeMac(
            "mac-b",
            role: .fallback,
            hub: hub,
            oauth: OAuthAuthority(storage: InMemoryOAuthGrantStorage())
        )
        await macA.syncNow()
        await macB.syncNow()
        let key = try XCTUnwrap(macA.signingPublicKey)
        XCTAssertEqual(macB.trustStore.pins["mac-a"], key)
        XCTAssertEqual(macB.trustStore.origins["mac-a"], .automatic)

        // After Forget, the name comes back but isn't pinned again on its own.
        await macB.forget("mac-a")
        await macA.syncNow()
        await macB.syncNow()
        XCTAssertNil(macB.trustStore.pins["mac-a"])
        XCTAssertEqual(
            macB.peers.first { $0.node == "mac-a" }?.trust,
            .notTrusted(fingerprint: HubSigning.fingerprint(key))
        )
        let trusted = await macB.trust("mac-a", expectedKey: key)
        XCTAssertTrue(trusted)
        XCTAssertEqual(macB.trustStore.origins["mac-a"], .owner)

        // A store saved before names were recorded counts its pins as already used.
        var old = try JSONDecoder().decode(HubTrustStore.self, from: Data(#"{"pins":{"mac-a":"x"}}"#.utf8))
        XCTAssertEqual(old.everPinned, ["mac-a"])
        old.unpin("mac-a")
        XCTAssertFalse(old.pinOnFirstUse("mac-a", key: key, allowed: ["mac-a"]))
        var fresh = HubTrustStore()
        XCTAssertTrue(fresh.pinOnFirstUse("mac-a", key: key, allowed: ["mac-a"]))
        fresh.unpin("mac-a")
        XCTAssertFalse(fresh.pinOnFirstUse("mac-a", key: key, allowed: ["mac-a"]))
    }

    func testTrustPinsOnlyTheKeyTheOwnerWasShown() async throws {
        let hub = FakeHub()
        let (office, _) = try makeMac(
            "office",
            role: .fallback,
            hub: hub,
            oauth: OAuthAuthority(storage: InMemoryOAuthGrantStorage())
        )
        let (macB, _) = try makeMac(
            "mac-b",
            role: .fallback,
            hub: hub,
            oauth: OAuthAuthority(storage: InMemoryOAuthGrantStorage())
        )
        await office.syncNow()
        await macB.syncNow()
        let shown = try XCTUnwrap(macB.peers.first { $0.node == "office" }?.signingKey)

        let replacement = Curve25519.Signing.PrivateKey()
        office.useSigningKey(replacement)
        await office.syncNow()
        await macB.syncNow()
        let refused = await macB.trust("office", expectedKey: shown)
        XCTAssertFalse(refused)
        XCTAssertNil(macB.trustStore.pins["office"])

        let now = HubSigning.publicKey(of: replacement)
        let accepted = await macB.trust("office", expectedKey: now)
        XCTAssertTrue(accepted)
        XCTAssertEqual(macB.trustStore.pins["office"], now)
    }

    func testAnOlderOrFutureSnapshotIsNotTaken() async throws {
        let hub = FakeHub()
        let keyA = Curve25519.Signing.PrivateKey()
        let oauthB = OAuthAuthority(storage: InMemoryOAuthGrantStorage())
        let (macA, _) = try makeMac(
            "mac-a",
            role: .primary,
            hub: hub,
            oauth: OAuthAuthority(storage: InMemoryOAuthGrantStorage()),
            resources: [signedResource]
        )
        macA.useSigningKey(keyA)
        let (macB, _) = try makeMac("mac-b", role: .fallback, hub: hub, oauth: oauthB, resources: [signedResource])
        await macA.syncNow()
        await macB.syncNow()

        func plant(_ grant: OAuthGrant, at issuedAt: Int64) throws {
            let snapshot = try upload([grant])
            hub.plantGrants(
                node: "mac-a",
                json: snapshot.json,
                hash: snapshot.hash,
                signature: grantsSignature(snapshot.json, node: "mac-a", issuedAt: issuedAt, key: keyA),
                issuedAt: issuedAt
            )
        }

        let current = makeGrant()
        let issuedAt = nextIssuedAt()
        try plant(current, at: issuedAt)
        await macB.syncNow()
        XCTAssertEqual(oauthB.peerSnapshot().grants.map(\.id), [current.id])

        try plant(makeGrant(), at: issuedAt - 500)
        await macB.syncNow()
        XCTAssertEqual(oauthB.peerSnapshot().grants.map(\.id), [current.id], "An older snapshot")

        try plant(makeGrant(), at: issuedAt)
        await macB.syncNow()
        XCTAssertEqual(oauthB.peerSnapshot().grants.map(\.id), [current.id], "Another snapshot at the same stamp")

        try plant(makeGrant(), at: Int64(Date().timeIntervalSince1970 * 1000) + 5 * 60_000)
        await macB.syncNow()
        XCTAssertEqual(oauthB.peerSnapshot().grants.map(\.id), [current.id], "A snapshot from the future")

        try plant(current, at: issuedAt)
        await macB.syncNow()
        XCTAssertEqual(oauthB.peerSnapshot().grants.map(\.id), [current.id], "The same snapshot again")
        XCTAssertNil(macB.lastError)
    }

    // MARK: Signed arrangements

    func testAMacThatJustJoinedKeepsTheOthersSettingsAndArrangement() async throws {
        let hub = FakeHub()
        let (office, defaultsOffice) = try makeMac(
            "office",
            role: .primary,
            hub: hub,
            oauth: OAuthAuthority(storage: InMemoryOAuthGrantStorage())
        )
        let (macB, defaultsB) = try makeMac(
            "mac-b",
            role: .fallback,
            hub: hub,
            oauth: OAuthAuthority(storage: InMemoryOAuthGrantStorage()),
            autoTrusted: []
        )
        defaultsB.set(false, forKey: "calendarEnabled")
        defaultsOffice.set(true, forKey: "calendarEnabled")
        await office.syncNow()
        await office.rename("mac-b", to: "Studio")

        // It doesn't trust the other Mac yet, so it can take nothing, and must replace nothing either.
        for _ in 0 ..< 3 { await macB.syncNow() }
        XCTAssertEqual(hub.node(of: "calendarEnabled"), "office")
        await macB.rename("office", to: "Mine")
        XCTAssertEqual(macB.untrustedArranger?.node, "office")
        XCTAssertTrue(macB.lastError?.contains("Trust office first") == true, macB.lastError ?? "nil")
        await office.syncNow()
        XCTAssertEqual(office.macs.name(for: "mac-b"), "Studio")

        await macB.trust("office", expectedKey: try XCTUnwrap(office.signingPublicKey))
        await macB.syncNow()
        XCTAssertTrue(defaultsB.bool(forKey: "calendarEnabled"))
        XCTAssertEqual(macB.macs.name(for: "mac-b"), "Studio")
        XCTAssertNil(macB.untrustedArranger)

        macB.leaveHub()
        XCTAssertFalse(macB.hasAppliedSignedArrangement)
        XCTAssertNil(defaultsB.data(forKey: HubSettingsState.defaultsKey))
    }

    func testUnsignedArrangementIsTakenUntilASignedOneApplies() async throws {
        let hub = FakeHub()
        let (macB, _) = try makeMac(
            "mac-b",
            role: .fallback,
            hub: hub,
            oauth: OAuthAuthority(storage: InMemoryOAuthGrantStorage())
        )
        try hub.plantMacs(HubMacs(order: ["mac-a"], nicknames: ["mac-a": "Basement"]))
        await macB.syncNow()
        XCTAssertEqual(macB.macs.name(for: "mac-a"), "Basement")
        XCTAssertFalse(macB.hasAppliedSignedArrangement)
    }

    func testSignedArrangementReachesTheOtherMacAndUnsignedAfterwardsDoesNot() async throws {
        let hub = FakeHub()
        let (macA, _) = try makeMac(
            "mac-a",
            role: .primary,
            hub: hub,
            oauth: OAuthAuthority(storage: InMemoryOAuthGrantStorage())
        )
        let (macB, _) = try makeMac(
            "mac-b",
            role: .fallback,
            hub: hub,
            oauth: OAuthAuthority(storage: InMemoryOAuthGrantStorage())
        )
        await macA.syncNow()
        await macB.syncNow()
        XCTAssertEqual(macB.trustStore.pins["mac-a"], macA.signingPublicKey)

        await macA.rename("mac-b", to: "Office")
        await macB.syncNow()
        XCTAssertEqual(macB.macs.name(for: "mac-b"), "Office")
        XCTAssertTrue(macB.hasAppliedSignedArrangement)
        XCTAssertEqual(macB.macs.signer, macA.signingPublicKey)

        // Planted with only the hub key, unsigned: it must not replace the signed arrangement.
        try hub.plantMacs(HubMacs(order: ["evil"], nicknames: ["mac-a": "Evil"]))
        await macB.syncNow()
        XCTAssertEqual(macB.macs.name(for: "mac-b"), "Office")
        XCTAssertEqual(macB.macs.name(for: "mac-a"), "mac-a")
    }

    func testAForgottenMacThatKeepsSyncingStaysPausedUntilResumed() async throws {
        let hub = FakeHub()
        let (macA, _) = try makeMac(
            "mac-a",
            role: .primary,
            hub: hub,
            oauth: OAuthAuthority(storage: InMemoryOAuthGrantStorage())
        )
        let (macB, _) = try makeMac(
            "mac-b",
            role: .fallback,
            hub: hub,
            oauth: OAuthAuthority(storage: InMemoryOAuthGrantStorage())
        )
        await macA.syncNow()
        await macB.syncNow()
        await macA.setSourceOrder(["mac-b", "mac-a", "ios"])

        await macA.forget("mac-b")
        await macB.syncNow()
        await macA.syncNow()
        XCTAssertEqual(macA.macs.order, ["mac-a"])
        XCTAssertEqual(macA.macs.paused, ["mac-b"])
        XCTAssertNil(macA.trustStore.pins["mac-b"])

        await macA.setPaused("mac-b", false)
        XCTAssertEqual(macA.macs.paused, [])
    }

    func testASyncThatBringsNothingNewWritesAndPublishesNothing() async throws {
        let hub = FakeHub()
        let (mac, defaults) = try makeMac(
            "mac-a",
            role: .primary,
            hub: hub,
            oauth: OAuthAuthority(storage: InMemoryOAuthGrantStorage())
        )
        let (other, _) = try makeMac(
            "mac-b",
            role: .fallback,
            hub: hub,
            oauth: OAuthAuthority(storage: InMemoryOAuthGrantStorage())
        )
        await other.syncNow()
        await mac.syncNow()
        await mac.syncNow()

        XCTAssertNotNil(defaults.data(forKey: HubSettingsState.defaultsKey))
        defaults.removeObject(forKey: HubSettingsState.defaultsKey)
        var published = 0
        var forwarded = 0
        let sinks = [
            mac.objectWillChange.sink { published += 1 },
            mac.settingsWillChange.sink { forwarded += 1 },
        ]
        await mac.syncNow()
        XCTAssertNil(defaults.data(forKey: HubSettingsState.defaultsKey))
        XCTAssertEqual(published, 1, "only the time of the last sync changed")
        XCTAssertEqual(forwarded, 0)

        // The other Mac was seen again, which only the hub section shows.
        await other.syncNow()
        await mac.syncNow()
        XCTAssertEqual(forwarded, 0)
        await mac.rename("mac-b", to: "Office")
        XCTAssertGreaterThan(forwarded, 0)
        sinks.forEach { $0.cancel() }
    }

    // MARK: Sleep

    private func waitForSyncs(_ hub: FakeHub, _ condition: ([Bool]) -> Bool) async throws {
        for _ in 0 ..< 500 where !condition(hub.leaving) { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(hub.leaving), "\(hub.leaving)")
    }

    func testASleepingMacSaysSoOnceAndSyncsAgainOnlyWhenItWakes() async throws {
        let hub = FakeHub()
        let center = NotificationCenter()
        let (mac, _) = try makeMac(
            "mac-a",
            role: .primary,
            hub: hub,
            oauth: OAuthAuthority(storage: InMemoryOAuthGrantStorage()),
            syncTiming: .init(interval: .milliseconds(20)),
            workspaceNotifications: center
        )
        mac.start()
        defer { mac.stop() }
        try await waitForSyncs(hub) { $0.count >= 2 && !$0.contains(true) }

        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        try await waitForSyncs(hub) { $0.last == true }
        let asleep = hub.leaving.count
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(hub.leaving.count, asleep)
        XCTAssertEqual(hub.leaving.filter { $0 }.count, 1)

        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        try await waitForSyncs(hub) { $0.count >= asleep + 2 && $0.last == false }
    }

    func testASleepNoticeDuringASyncIsSaidOnce() async throws {
        let hub = FakeHub()
        let center = NotificationCenter()
        let (mac, _) = try makeMac(
            "mac-a",
            role: .primary,
            hub: hub,
            oauth: OAuthAuthority(storage: InMemoryOAuthGrantStorage()),
            workspaceNotifications: center
        )
        // The provider is asked while a sync is running, before its request is made.
        mac.mobileDomainsProvider = {
            if hub.leaving.isEmpty { center.post(name: NSWorkspace.willSleepNotification, object: nil) }
            return []
        }
        mac.start()
        defer { mac.stop() }
        try await waitForSyncs(hub) { $0 == [true] }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(hub.leaving, [true])
    }

    func testAMacThatStaysAwakeSyncsAgainWithoutAWakeNotice() async throws {
        let hub = FakeHub()
        let center = NotificationCenter()
        let (mac, _) = try makeMac(
            "mac-a",
            role: .primary,
            hub: hub,
            oauth: OAuthAuthority(storage: InMemoryOAuthGrantStorage()),
            syncTiming: .init(interval: .milliseconds(20), awakeBeforeResuming: .milliseconds(200)),
            workspaceNotifications: center
        )
        mac.start()
        defer { mac.stop() }
        try await waitForSyncs(hub) { !$0.isEmpty }
        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        try await waitForSyncs(hub) { $0.contains(true) && $0.last == false }
    }

    func testShortWakesDoNotAddUpToBeingAwake() {
        var streak = AwakeStreak()
        for _ in 0 ..< 100 {
            streak.add(elapsed: .seconds(10), awake: .seconds(10))
            streak.add(elapsed: .seconds(120), awake: .seconds(10))
        }
        XCTAssertEqual(streak.length, .zero)
        for _ in 0 ..< 3 { streak.add(elapsed: .seconds(10), awake: .seconds(10)) }
        XCTAssertEqual(streak.length, .seconds(30))
    }

    // MARK: Joining and leaving

    func testJoinWithACodeThenLeave() async throws {
        let hub = FakeHub()
        let suite = "HubControllerTests-join-\(UUID().uuidString)"
        suites.append(suite)
        let defaults = try XCTUnwrap(TestDefaults.suite(named: suite))
        let tunnel = CloudflareTunnelController(
            secretStorage: InMemoryCloudflareSecretStorage(),
            defaults: defaults,
            containerCertURL: URL(fileURLWithPath: "/nonexistent/cert.pem"),
            certSearchURLs: [],
            computerName: "joined-mac"
        )
        // No name and no domain yet, so no identity until it joins (a name is what join writes).
        let controller = HubController(
            tunnel: tunnel,
            defaults: defaults,
            oauth: OAuthAuthority(storage: InMemoryOAuthGrantStorage()),
            transport: hub.transport,
            computerName: nil,
            calendarNames: { [:] },
            autoTrustedNodes: []
        )
        XCTAssertNil(controller.identity)

        let refused = await controller.join(code: "not a join code", name: nil)
        XCTAssertFalse(refused)
        XCTAssertNotNil(controller.lastError)
        XCTAssertNil(controller.identity)

        let token = Data(repeating: 7, count: 32)
        let code = HubIdentity.joinCode(domain: "hub.example.com", token: token)
        let joined = await controller.join(code: code, name: "Office Mac")
        XCTAssertTrue(joined)
        XCTAssertEqual(controller.identity?.node, "office-mac")
        XCTAssertEqual(controller.identity?.domain, "hub.example.com")
        XCTAssertEqual(defaults.string(forKey: HubIdentity.DefaultsKey.nodeDomain), "hub.example.com")
        XCTAssertEqual(defaults.string(forKey: HubIdentity.DefaultsKey.ownNode), "office-mac")
        XCTAssertEqual(controller.joinCode, code)

        controller.leaveHub()
        XCTAssertNil(controller.identity)
        XCTAssertNil(defaults.string(forKey: HubIdentity.DefaultsKey.nodeDomain))
        XCTAssertNil(defaults.string(forKey: HubIdentity.DefaultsKey.ownNode))
        XCTAssertNil(controller.joinCode)
    }
}

final class HubArrangementTests: XCTestCase {
    private func signedArrangement(
        key: Curve25519.Signing.PrivateKey,
        updatedAt: Int64
    ) -> HubMacs {
        let signer = HubSigning.publicKey(of: key)
        var macs = HubMacs(
            order: ["mac-a", "mac-b"],
            paused: ["mac-b"],
            nicknames: ["mac-b": "Office", "mac-a": "Home"],
            signer: signer,
            updatedAt: updatedAt
        )
        macs.sig = HubSigning.sign(
            HubSigning.arrangementMessage(
                signer: signer,
                updatedAt: updatedAt,
                order: macs.order,
                paused: macs.paused,
                nicknames: macs.nicknames
            ),
            with: key
        )
        return macs
    }

    func testArrangementSignsAndVerifiesAndTamperingIsRejected() {
        let key = Curve25519.Signing.PrivateKey()
        let signer = HubSigning.publicKey(of: key)
        let updatedAt: Int64 = 1_800_000_000_000
        let macs = signedArrangement(key: key, updatedAt: updatedAt)
        let now = Double(updatedAt)
        XCTAssertTrue(HubSigning.verifiedArrangement(macs, now: now, keyFor: { $0 == signer ? signer : nil }))

        var tampered = macs
        tampered.order = ["mac-b", "mac-a"]
        XCTAssertFalse(
            HubSigning.verifiedArrangement(tampered, now: now, keyFor: { $0 == signer ? signer : nil }),
            "Order"
        )

        tampered = macs
        tampered.paused = []
        XCTAssertFalse(
            HubSigning.verifiedArrangement(tampered, now: now, keyFor: { $0 == signer ? signer : nil }),
            "Paused"
        )

        tampered = macs
        tampered.nicknames["mac-a"] = "Changed"
        XCTAssertFalse(
            HubSigning.verifiedArrangement(tampered, now: now, keyFor: { $0 == signer ? signer : nil }),
            "Nickname"
        )

        tampered = macs
        tampered.updatedAt = updatedAt + 1
        XCTAssertFalse(
            HubSigning.verifiedArrangement(tampered, now: now, keyFor: { $0 == signer ? signer : nil }),
            "Stamp"
        )

        tampered = macs
        let intruder = Curve25519.Signing.PrivateKey()
        tampered.sig = HubSigning.sign(
            HubSigning.arrangementMessage(
                signer: signer,
                updatedAt: updatedAt,
                order: macs.order,
                paused: macs.paused,
                nicknames: macs.nicknames
            ),
            with: intruder
        )
        XCTAssertFalse(
            HubSigning.verifiedArrangement(tampered, now: now, keyFor: { $0 == signer ? signer : nil }),
            "Another key"
        )

        // Nickname order in the dictionary does not change the signed bytes.
        let first = HubSigning.arrangementMessage(
            signer: signer,
            updatedAt: updatedAt,
            order: [],
            paused: [],
            nicknames: ["b": "2", "a": "1"]
        )
        let second = HubSigning.arrangementMessage(
            signer: signer,
            updatedAt: updatedAt,
            order: [],
            paused: [],
            nicknames: ["a": "1", "b": "2"]
        )
        XCTAssertEqual(first, second)
    }

    func testVerifiedArrangementRejectsFarFutureStampsAndUnknownSigners() {
        let key = Curve25519.Signing.PrivateKey()
        let signer = HubSigning.publicKey(of: key)
        let now: Double = 1_800_000_000_000

        let farFuture = signedArrangement(key: key, updatedAt: Int64(now) + 5 * 60_000)
        XCTAssertFalse(
            HubSigning.verifiedArrangement(farFuture, now: now, keyFor: { $0 == signer ? signer : nil }),
            "Stamped too far ahead"
        )

        let atTheLead = signedArrangement(key: key, updatedAt: Int64(now) + Int64(HubSigning.maximumClockLead))
        XCTAssertTrue(
            HubSigning.verifiedArrangement(atTheLead, now: now, keyFor: { $0 == signer ? signer : nil }),
            "Stamped exactly a minute ahead"
        )

        let macs = signedArrangement(key: key, updatedAt: Int64(now))
        XCTAssertFalse(HubSigning.verifiedArrangement(macs, now: now, keyFor: { _ in nil }), "Unknown signer")
        XCTAssertFalse(
            HubSigning.verifiedArrangement(
                macs,
                now: now,
                keyFor: { $0 == signer ? "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=" : nil }
            ),
            "Wrong key for the signer"
        )

        var unsigned = macs
        unsigned.signer = nil
        XCTAssertFalse(HubSigning.verifiedArrangement(unsigned, now: now, keyFor: { _ in signer }), "No signer")
        unsigned = macs
        unsigned.sig = nil
        XCTAssertFalse(HubSigning.verifiedArrangement(unsigned, now: now, keyFor: { _ in signer }), "No signature")
        unsigned = macs
        unsigned.updatedAt = nil
        XCTAssertFalse(HubSigning.verifiedArrangement(unsigned, now: now, keyFor: { _ in signer }), "No stamp")
    }

    func testLegacyArrangementJSONWithoutSigningFieldsDecodes() throws {
        let legacy = #"{"order":["mac-a"],"paused":["mac-b"],"nicknames":{"mac-a":"Home"}}"#
        let macs = try JSONDecoder().decode(HubMacs.self, from: Data(legacy.utf8))
        XCTAssertEqual(macs.order, ["mac-a"])
        XCTAssertEqual(macs.paused, ["mac-b"])
        XCTAssertEqual(macs.nicknames, ["mac-a": "Home"])
        XCTAssertNil(macs.signer)
        XCTAssertNil(macs.sig)
        XCTAssertNil(macs.updatedAt)

        // A signed arrangement keeps its signing fields through a round trip.
        let signed = signedArrangement(key: Curve25519.Signing.PrivateKey(), updatedAt: 1_800_000_000_000)
        let data = try JSONEncoder().encode(signed)
        XCTAssertEqual(try JSONDecoder().decode(HubMacs.self, from: data), signed)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNotNil(object["signer"])
        XCTAssertNotNil(object["sig"])
        XCTAssertEqual((object["updatedAt"] as? NSNumber)?.int64Value, 1_800_000_000_000)
    }

    func testParseJoinCode() {
        let token = Data(repeating: 4, count: 32)
        let code = HubIdentity.joinCode(domain: "Hub.Example.COM.", token: token)
        let parsed = HubIdentity.parseJoinCode(code)
        XCTAssertEqual(parsed?.domain, "hub.example.com")
        XCTAssertEqual(parsed?.token, token)

        // A token whose base64 contains slashes still round-trips.
        let slashed = Data(repeating: 0xFF, count: 32)
        XCTAssertTrue(slashed.base64EncodedString().contains("/"))
        let parsedSlashed = HubIdentity.parseJoinCode("imcp-hub://imcp.dev/\(slashed.base64EncodedString())")
        XCTAssertEqual(parsedSlashed?.domain, "imcp.dev")
        XCTAssertEqual(parsedSlashed?.token, slashed)

        let validToken = token.base64EncodedString()
        let invalid = [
            "",
            "imcp-hub://",
            "imcp-hub://example.com",
            "imcp-hub://example.com/",
            "https://example.com/\(validToken)",
            "imcp-hub://exam ple.com/\(validToken)",
            "imcp-hub://example.com/not base64!",
            "imcp-hub://example.com/\(validToken) extra",
            "imcp-hub://example.com/AA==",
            "imcp-hub://-example.com/\(validToken)",
            "imcp-hub://example-.com/\(validToken)",
            "imcp-hub://example..com/\(validToken)",
            "imcp-hub://example.com:8080/\(validToken)",
            "imcp-hub:///\(validToken)",
            "imcp-hub://exam_ple.com/\(validToken)",
        ]
        for code in invalid {
            XCTAssertNil(HubIdentity.parseJoinCode(code), code)
        }

        // A key shorter than sixteen bytes is not a hub key.
        let short = HubIdentity.joinCode(domain: "imcp.dev", token: Data(repeating: 1, count: 15))
        XCTAssertNil(HubIdentity.parseJoinCode(short))
    }

    func testJoinDefaultsWriteOnlyAUsableName() throws {
        let suite = "HubArrangementTests-join-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(TestDefaults.suite(named: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }

        HubController.writeJoinDefaults(domain: "Hub.Example.COM.", name: "Office Mac!", defaults: defaults)
        XCTAssertEqual(defaults.string(forKey: HubIdentity.DefaultsKey.nodeDomain), "hub.example.com")
        XCTAssertEqual(defaults.string(forKey: HubIdentity.DefaultsKey.ownNode), "office-mac")

        HubController.writeJoinDefaults(domain: "other.example.com", name: nil, defaults: defaults)
        XCTAssertEqual(defaults.string(forKey: HubIdentity.DefaultsKey.nodeDomain), "other.example.com")
        XCTAssertEqual(defaults.string(forKey: HubIdentity.DefaultsKey.ownNode), "office-mac")

        HubController.writeJoinDefaults(domain: "third.example.com", name: "!!!", defaults: defaults)
        XCTAssertEqual(defaults.string(forKey: HubIdentity.DefaultsKey.ownNode), "office-mac")

        HubController.clearJoinDefaults(defaults: defaults)
        XCTAssertNil(defaults.string(forKey: HubIdentity.DefaultsKey.nodeDomain))
        XCTAssertNil(defaults.string(forKey: HubIdentity.DefaultsKey.ownNode))
    }

    func testReorderedSourcesMovesUpAndDown() {
        let sources = ["macbook-pro", "home-server", "ios"]
        XCTAssertEqual(
            HubController.reorderedSources(sources, moving: "macbook-pro", to: "ios"),
            ["home-server", "ios", "macbook-pro"]
        )
        XCTAssertEqual(
            HubController.reorderedSources(sources, moving: "ios", to: "macbook-pro"),
            ["ios", "macbook-pro", "home-server"]
        )
        XCTAssertEqual(
            HubController.reorderedSources(sources, moving: "macbook-pro", to: "home-server"),
            ["home-server", "macbook-pro", "ios"]
        )
        XCTAssertNil(HubController.reorderedSources(sources, moving: "ios", to: "ios"))
        XCTAssertNil(HubController.reorderedSources(sources, moving: "missing", to: "ios"))
    }
}
