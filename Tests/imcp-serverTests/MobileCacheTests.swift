import CryptoKit
import ServiceManagement
import XCTest
import os

final class MobileCacheTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeCache(key: SymmetricKey = SymmetricKey(size: .bits256)) throws -> MobileCache {
        try MobileCache(url: directory.appendingPathComponent("cache.sqlite"), key: key)
    }

    private func sleep(_ id: String, day: Int, value: String = "asleepCore") -> MobileRecord {
        let start = Date(timeIntervalSince1970: 1_767_225_600 + Double(day) * 86_400)
        return MobileRecord(
            kind: .healthSample,
            id: id,
            key: "sleepAnalysis",
            start: start,
            end: start.addingTimeInterval(3_600),
            payload: try! JSONSerialization.data(withJSONObject: [
                "id": id, "value": value, "marker": "PLAINTEXT-\(id)",
            ])
        )
    }

    func testRoundTripStoresPayloadsEncrypted() async throws {
        let cache = try makeCache()
        let collected = Date(timeIntervalSince1970: 1_767_400_000)
        try await cache.apply(
            MobileBatch(
                sequence: 1,
                syncedAt: ["health": collected],
                records: [sleep("a", day: 0), sleep("b", day: 1)]
            )
        )
        let rows = try await cache.records(.healthSample, key: "sleepAnalysis", limit: 10)
        XCTAssertEqual(rows.map(\.id), ["b", "a"])
        XCTAssertEqual(rows.first?.payload.objectValue?["marker"], "PLAINTEXT-b")
        let syncedAt = await cache.syncedAt(.health)
        XCTAssertEqual(syncedAt, collected)
        await cache.close()

        let bytes = try Data(contentsOf: directory.appendingPathComponent("cache.sqlite"))
        XCTAssertNil(bytes.range(of: Data("PLAINTEXT".utf8)), "Payloads must not be stored in plaintext.")
    }

    func testAnotherKeyCannotReadPayloads() async throws {
        let cache = try makeCache()
        try await cache.apply(MobileBatch(sequence: 1, syncedAt: [:], records: [sleep("a", day: 0)]))
        await cache.close()
        let other = try makeCache()
        do {
            _ = try await other.records(.healthSample, key: "sleepAnalysis", limit: 10)
            XCTFail("A different key must not decrypt the cache.")
        } catch {}
    }

    func testAnchoredMergeAppliesUpdatesAndDeletions() async throws {
        let cache = try makeCache()
        try await cache.apply(
            MobileBatch(
                sequence: 1,
                syncedAt: [:],
                records: [sleep("a", day: 0), sleep("b", day: 1), sleep("c", day: 2)]
            )
        )
        try await cache.apply(
            MobileBatch(
                sequence: 2,
                syncedAt: [:],
                records: [.deletion(kind: .healthSample, id: "b"), sleep("c", day: 2, value: "awake")]
            )
        )
        // A replayed batch must not change the result.
        try await cache.apply(
            MobileBatch(sequence: 2, syncedAt: [:], records: [.deletion(kind: .healthSample, id: "b")])
        )
        let rows = try await cache.records(.healthSample, key: "sleepAnalysis", limit: 10)
        XCTAssertEqual(rows.map(\.id), ["c", "a"])
        XCTAssertEqual(rows.first?.payload.objectValue?["value"], "awake")
    }

    func testReplacingAKindDropsRecordsTheSnapshotOmits() async throws {
        let cache = try makeCache()
        func alarm(_ id: String) -> MobileRecord {
            MobileRecord(kind: .alarm, id: id, key: nil, start: nil, end: nil, payload: Data("{}".utf8))
        }
        try await cache.apply(MobileBatch(sequence: 1, syncedAt: [:], records: [alarm("x"), alarm("y")]))
        try await cache.apply(
            MobileBatch(sequence: 2, syncedAt: [:], records: [alarm("y")], replacing: [.alarm])
        )
        let rows = try await cache.records(.alarm, limit: 10)
        XCTAssertEqual(rows.map(\.id), ["y"])
    }

    func testDateWindowAndLimit() async throws {
        let cache = try makeCache()
        try await cache.apply(
            MobileBatch(sequence: 1, syncedAt: [:], records: (0 ..< 5).map { sleep("d\($0)", day: $0) })
        )
        let start = Date(timeIntervalSince1970: 1_767_225_600 + 86_400)
        let end = Date(timeIntervalSince1970: 1_767_225_600 + 3 * 86_400)
        let window = try await cache.records(.healthSample, key: "sleepAnalysis", start: start, end: end, limit: 10)
        XCTAssertEqual(window.map(\.id), ["d2", "d1"])
        let oldest = try await cache.records(.healthSample, limit: 2, ascending: true)
        XCTAssertEqual(oldest.map(\.id), ["d0", "d1"])
    }

    func testIntervalsEndingAtTheStartAreExcluded() async throws {
        let cache = try makeCache()
        let midnight = Date(timeIntervalSince1970: 1_767_225_600)
        func day(_ offset: Int) -> MobileRecord {
            let start = midnight.addingTimeInterval(Double(offset) * 86_400)
            return MobileRecord(
                kind: .healthStatistic,
                id: "steps-\(offset)",
                key: "stepCount",
                start: start,
                end: start.addingTimeInterval(86_400),
                payload: Data(#"{"sum":1000}"#.utf8)
            )
        }
        let reading = MobileRecord(
            kind: .healthStatistic,
            id: "point",
            key: "stepCount",
            start: midnight.addingTimeInterval(86_400),
            end: nil,
            payload: Data(#"{"sum":1}"#.utf8)
        )
        try await cache.apply(MobileBatch(sequence: 1, syncedAt: [:], records: [day(0), day(1), day(2), reading]))
        let rows = try await cache.records(
            .healthStatistic,
            key: "stepCount",
            start: midnight.addingTimeInterval(86_400),
            end: midnight.addingTimeInterval(2 * 86_400),
            ascending: true
        )
        XCTAssertEqual(rows.map(\.id), ["point", "steps-1"])
    }

    func testBatchForAnOldCacheIDIsRejected() async throws {
        let cache = try makeCache()
        let old = try await cache.cacheID()
        try await cache.deleteAll()
        let applied = try await cache.apply(
            MobileBatch(sequence: 1, syncedAt: ["health": Date()], records: [sleep("a", day: 0)]),
            cacheID: old
        )
        XCTAssertFalse(applied)
        let count = await cache.count(.healthSample)
        let syncedAt = await cache.syncedAt(.health)
        XCTAssertEqual(count, 0)
        XCTAssertNil(syncedAt)
    }

    func testDeleteAllRemovesRecordsAndSyncState() async throws {
        let cache = try makeCache()
        try await cache.apply(MobileBatch(sequence: 1, syncedAt: ["health": Date()], records: [sleep("a", day: 0)]))
        try await cache.deleteAll()
        let rows = try await cache.records(.healthSample, limit: 10)
        let syncedAt = await cache.syncedAt(.health)
        XCTAssertEqual(rows.count, 0)
        XCTAssertNil(syncedAt)
    }

    func testStaleThresholdPerDomain() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func stale(_ domain: MobileDomain, _ age: TimeInterval?) -> Bool {
            let value = MobileEnvelope.make(
                domain: domain,
                source: .cache,
                syncedAt: age.map { now.addingTimeInterval(-$0) },
                now: now,
                results: []
            )
            return value.objectValue?["stale"] == .bool(true)
        }
        XCTAssertTrue(stale(.health, nil))
        XCTAssertFalse(stale(.health, 60))
        XCTAssertTrue(stale(.health, MobileEnvelope.staleAfter[.health]! + 1))
        XCTAssertTrue(stale(.alarms, MobileEnvelope.staleAfter[.alarms]! + 1))
        for domain in MobileDomain.allCases {
            XCTAssertNotNil(MobileEnvelope.staleAfter[domain], domain.rawValue)
            guard let threshold = MobileEnvelope.staleAfter[domain] else { continue }
            XCTAssertFalse(stale(domain, 60), domain.rawValue)
            XCTAssertFalse(stale(domain, threshold), domain.rawValue)
            XCTAssertTrue(stale(domain, threshold + 1), domain.rawValue)
        }
    }

    func testLocationFixRoundTrip() async throws {
        let cache = try makeCache()
        let fixAt = Date(timeIntervalSince1970: 1_767_225_600)
        try await cache.apply(
            MobileBatch(
                sequence: 1,
                syncedAt: ["location": fixAt],
                records: [
                    MobileRecord(
                        kind: .locationFix,
                        id: "fix-1",
                        key: nil,
                        start: fixAt,
                        end: nil,
                        payload: Data(#"{"latitude":44.47,"longitude":-73.21,"label":"Burlington"}"#.utf8)
                    )
                ]
            )
        )
        let rows = try await cache.records(.locationFix, limit: 1)
        XCTAssertEqual(rows.map(\.id), ["fix-1"])
        XCTAssertEqual(rows.first?.payload.objectValue?["label"], "Burlington")
        XCTAssertEqual(rows.first?.payload.objectValue?["latitude"], .double(44.47))
        let locationSyncedAt = await cache.syncedAt(.location)
        XCTAssertEqual(locationSyncedAt, fixAt)
    }

    func testLiveEnvelopeIsNeverStale() {
        let now = Date()
        let value = MobileEnvelope.make(domain: .health, source: .live, syncedAt: now, now: now, results: [])
        XCTAssertEqual(value.objectValue?["source"], "live")
        XCTAssertEqual(value.objectValue?["stale"], false)
        XCTAssertNotNil(value.objectValue?["synced_at"]?.stringValue)
    }
}

final class MobileServiceOfflineTests: XCTestCase {
    private func makeService() throws -> (MobileService, MobileCache, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let cache = try MobileCache(
            url: directory.appendingPathComponent("cache.sqlite"),
            key: SymmetricKey(size: .bits256)
        )
        return (MobileService(cache: cache, reconnectGrace: .milliseconds(50)), cache, directory)
    }

    func testOfflineReadsAnswerFromTheCacheWithSyncTime() async throws {
        let (service, cache, directory) = try makeService()
        defer { try? FileManager.default.removeItem(at: directory) }
        let syncedAt = Date().addingTimeInterval(-60)
        try await cache.apply(
            MobileBatch(
                sequence: 1,
                syncedAt: ["health": syncedAt],
                records: [
                    MobileRecord(
                        kind: .workout,
                        id: "w1",
                        key: "running",
                        start: syncedAt.addingTimeInterval(-3_600),
                        end: syncedAt.addingTimeInterval(-1_800),
                        payload: Data(#"{"id":"w1","activity_type":"running"}"#.utf8)
                    )
                ]
            )
        )
        let value = try await service.call("workouts_fetch", [:])
        let object = try XCTUnwrap(value.objectValue)
        XCTAssertEqual(object["source"], "cache")
        XCTAssertEqual(object["stale"], false)
        XCTAssertNotNil(object["synced_at"]?.stringValue)
        XCTAssertEqual(object["results"]?.arrayValue?.count, 1)
    }

    func testEmptyHealthResultsMentionDeniedAccess() async throws {
        let (service, _, directory) = try makeService()
        defer { try? FileManager.default.removeItem(at: directory) }
        let value = try await service.call("health_fetch", ["type": "sleepAnalysis"])
        let object = try XCTUnwrap(value.objectValue)
        XCTAssertEqual(object["stale"], true)
        XCTAssertEqual(object["synced_at"], .null)
        XCTAssertTrue(object["note"]?.stringValue?.contains("denied") == true)
    }

    func testWritesNeedTheiOSApp() async throws {
        let (service, _, directory) = try makeService()
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            _ = try await service.call("timers_create", ["title": "Tea", "duration_seconds": 180])
            XCTFail("Creating a timer must need a live connection.")
        } catch {
            XCTAssertTrue(String(describing: error).contains("iPhone or iPad"))
        }
    }

    func testOfflineCallsValidateArguments() async throws {
        let (service, _, directory) = try makeService()
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            _ = try await service.call("workouts_fetch", ["limit": "ten"])
            XCTFail("Mistyped arguments must be rejected.")
        } catch {}
    }

    func testStatusReportsPairingAndSyncState() async throws {
        let (service, _, directory) = try makeService()
        defer { try? FileManager.default.removeItem(at: directory) }
        let value = try await service.call("mobile_status", [:])
        let object = try XCTUnwrap(value.objectValue)
        XCTAssertEqual(object["connected"], false)
        XCTAssertNotNil(object["services"]?.objectValue?["health"])
        XCTAssertEqual(object["services"]?.objectValue?["health"]?.objectValue?["stale"], true)
    }

    /// The phone's services as `setPhoneStatus` keeps them: `services.<domain>.enabled`.
    private func phoneStatus(domains: [String]) -> Value {
        .object([
            "services": .object(
                Dictionary(uniqueKeysWithValues: domains.map { ($0, Value.object(["enabled": .bool(true)])) })
            )
        ])
    }

    func testRoutedToolWithoutALinkFallsBackToTheMacTool() async throws {
        let (service, cache, directory) = try makeService()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await cache.setPhoneStatus(phoneStatus(domains: ["contacts"]))
        let tool = try XCTUnwrap(
            MobileTools.tools(for: .contacts, backend: service).first { $0.name == "contacts_search" }
        )
        let routed = await service.routedTool(tool)
        XCTAssertNil(routed, "Without a link the Mac's own contacts tool runs.")
    }

    func testRoutedLocationCurrentAnswersFromTheCachedFixWithoutALink() async throws {
        let (service, cache, directory) = try makeService()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await cache.setPhoneStatus(phoneStatus(domains: ["location"]))
        let fixAt = Date(timeIntervalSince1970: 1_767_225_600)
        try await cache.apply(
            MobileBatch(
                sequence: 1,
                syncedAt: ["location": fixAt],
                records: [
                    MobileRecord(
                        kind: .locationFix,
                        id: "fix-1",
                        key: nil,
                        start: fixAt,
                        end: nil,
                        payload: Data(#"{"latitude":44.47,"longitude":-73.21,"label":"Burlington"}"#.utf8)
                    )
                ]
            )
        )
        let tool = try XCTUnwrap(
            MobileTools.tools(for: .location, backend: service).first { $0.name == "location_current" }
        )
        let maybeRouted = await service.routedTool(tool)
        let routed = try XCTUnwrap(maybeRouted)
        let value = try await routed.callAsFunction([:])
        XCTAssertEqual(value.objectValue?["label"], "Burlington")
        XCTAssertEqual(value.objectValue?["latitude"], .double(44.47))
    }

    func testRoutedToolForwardsToTheConnectedPhone() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = try MobileCache(
            url: directory.appendingPathComponent("cache.sqlite"),
            key: SymmetricKey(size: .bits256)
        )
        let pairings = MobileMemoryPairings()
        let device = MobileDevice(id: "phone-1", name: "Phone", pairedAt: Date())
        try pairings.save(device, key: SymmetricKey(size: .bits256))
        let service = MobileService(
            cache: cache,
            pairings: pairings,
            reconnectGrace: .milliseconds(50),
            advertise: false,
            pollInterval: .seconds(60),
            canAnswer: { _ in false }
        )
        let link = RoutedFakeLink(device: device)
        let attached = await service.attach(link)
        XCTAssertTrue(attached)
        let tool = try XCTUnwrap(
            MobileTools.tools(for: .contacts, backend: service).first { $0.name == "contacts_search" }
        )
        let maybeRouted = await service.routedTool(tool)
        let routed = try XCTUnwrap(maybeRouted)
        let value = try await routed.callAsFunction(["name": "Ada"])
        XCTAssertEqual(value.objectValue?["results"]?.arrayValue?.first?.objectValue?["given_name"], "Ada")
        XCTAssertEqual(link.calls.filter { $0.tool == "contacts_search" }.count, 1)
        await service.stop()
    }

    private func makeRoutedService(
        defaults: UserDefaults,
        statusJSON: String = #"{"services":{"contacts":{"enabled":true},"location":{"enabled":true}}}"#,
        homeReadLimit: Double = HomeService.readLimit,
        canAnswer: @escaping @Sendable (MobileDomain) async -> Bool = { _ in true }
    ) throws -> (MobileService, URL, RoutedFakeLink) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let cache = try MobileCache(
            url: directory.appendingPathComponent("cache.sqlite"),
            key: SymmetricKey(size: .bits256)
        )
        let pairings = MobileMemoryPairings()
        let device = MobileDevice(id: "phone-1", name: "Phone", pairedAt: Date())
        try pairings.save(device, key: SymmetricKey(size: .bits256))
        let service = MobileService(
            cache: cache,
            pairings: pairings,
            defaults: defaults,
            reconnectGrace: .milliseconds(50),
            livenessTimeout: .milliseconds(200),
            homeReadLimit: homeReadLimit,
            advertise: false,
            pollInterval: .seconds(60),
            canAnswer: canAnswer
        )
        return (service, directory, RoutedFakeLink(device: device, statusJSON: statusJSON))
    }

    /// A first sighting of the phone's domains writes no preference, so a
    /// domain nobody has turned on yet never enters the synced settings as
    /// "off" — that false is what turned domains back off on the phone after
    /// the person turned them on there. A stamped toggle syncs both ways, and
    /// a stamp older than the synced one never overwrites it: the newest
    /// change is the one kept.
    func testPhoneDomainPreferencesSyncOnlyObservedChanges() async throws {
        let suiteName = "tests-\(UUID().uuidString)"
        let defaults = TestDefaults.suite(named: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let allOff =
            #"{"services":{"device":{"enabled":false},"contacts":{"enabled":false},"location":{"enabled":false}}}"#
        let (service, directory, link) = try makeRoutedService(defaults: defaults, statusJSON: allOff)
        defer { try? FileManager.default.removeItem(at: directory) }
        let attached = await service.attach(link)
        XCTAssertTrue(attached)
        _ = try await service.call("mobile_status", [:])
        for domain in [MobileDomain.device, .contacts, .location] {
            XCTAssertNil(
                defaults.object(forKey: domain.preferenceKey),
                "A first sighting of \(domain.rawValue) must not write a preference."
            )
            XCTAssertNil(defaults.object(forKey: domain.preferenceTimeKey))
        }
        let turnedOnAt = "2026-12-10T12:00:00.000Z"
        link.setStatusJSON(
            #"{"services":{"device":{"enabled":true,"enabled_at":"\#(turnedOnAt)"},"contacts":{"enabled":true,"enabled_at":"\#(turnedOnAt)"},"location":{"enabled":true,"enabled_at":"\#(turnedOnAt)"}}}"#
        )
        _ = try await service.call("mobile_status", [:])
        for domain in [MobileDomain.device, .contacts, .location] {
            XCTAssertEqual(defaults.bool(forKey: domain.preferenceKey), true)
            XCTAssertEqual(
                defaults.object(forKey: domain.preferenceTimeKey) as? Date,
                MobileArguments.parse(turnedOnAt)
            )
        }
        // An older stamp arriving later is stale: the newer toggle stays kept.
        link.setStatusJSON(
            #"{"services":{"device":{"enabled":false,"enabled_at":"2026-12-10T11:00:00.000Z"}}}"#
        )
        _ = try await service.call("mobile_status", [:])
        XCTAssertEqual(defaults.bool(forKey: MobileDomain.device.preferenceKey), true)
        XCTAssertEqual(
            defaults.object(forKey: MobileDomain.device.preferenceTimeKey) as? Date,
            MobileArguments.parse(turnedOnAt)
        )
        // A newer stamp wins, in either direction.
        link.setStatusJSON(
            #"{"services":{"device":{"enabled":false,"enabled_at":"2026-12-10T13:00:00.000Z"}}}"#
        )
        _ = try await service.call("mobile_status", [:])
        XCTAssertEqual(defaults.bool(forKey: MobileDomain.device.preferenceKey), false)
        XCTAssertEqual(
            defaults.object(forKey: MobileDomain.device.preferenceTimeKey) as? Date,
            MobileArguments.parse("2026-12-10T13:00:00.000Z")
        )
        await service.stop()
    }

    func testServerOrderDecidesBetweenThisMacAndThePhone() async throws {
        let suiteName = "tests-\(UUID().uuidString)"
        let defaults = TestDefaults.suite(named: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set("test-mac", forKey: HubIdentity.DefaultsKey.ownNode)
        defaults.set("example.com", forKey: HubIdentity.DefaultsKey.nodeDomain)
        let (service, directory, link) = try makeRoutedService(defaults: defaults)
        defer { try? FileManager.default.removeItem(at: directory) }
        let attached = await service.attach(link)
        XCTAssertTrue(attached)
        let tool = try XCTUnwrap(
            MobileTools.tools(for: .contacts, backend: service).first { $0.name == "contacts_search" }
        )
        // This Mac ahead of iOS: the Mac's own tool runs.
        defaults.set(["test-mac", "ios"], forKey: SyncedSettings.serverOrderKey)
        let macFirst = await service.routedTool(tool)
        XCTAssertNil(macFirst)
        // iOS ahead of this Mac: the call goes to the phone.
        defaults.set(["ios", "test-mac"], forKey: SyncedSettings.serverOrderKey)
        let phoneFirst = await service.routedTool(tool)
        XCTAssertNotNil(phoneFirst)
        await service.stop()
    }

    /// A suspended phone keeps its connection and answers nothing. A Home read then ends at its limit,
    /// and the phone is let go, so that the next call runs on this Mac.
    func testAHomeReadLeavesAPhoneThatStopsAnswering() async throws {
        let suiteName = "tests-\(UUID().uuidString)"
        let defaults = TestDefaults.suite(named: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let (service, directory, link) = try makeRoutedService(
            defaults: defaults,
            statusJSON: #"{"services":{"home":{"enabled":true}}}"#,
            homeReadLimit: 0.1,
            canAnswer: { _ in false }
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        let attached = await service.attach(link)
        XCTAssertTrue(attached)
        _ = try await service.call("mobile_status", [:])
        let tool = try XCTUnwrap(HomeTools.tools(backend: HomeService.shared).first { $0.name == "accessories_list" })
        let maybeRouted = await service.routedTool(tool)
        let routed = try XCTUnwrap(maybeRouted)
        link.stopAnswering()
        do {
            _ = try await routed.callAsFunction([:])
            XCTFail("The phone can't have answered.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("had no answer"), "\(error)")
        }
        let next = await service.routedTool(tool)
        XCTAssertNil(next, "A silent phone must not get the next call.")
        await service.stop()
    }

    /// With no order chosen, the phone stands in only for a domain that this Mac has no access to,
    /// in a hub and outside one.
    func testWithoutAnOrderThisMacComesFirstAndThePhoneStandsIn() async throws {
        for isInHub in [true, false] {
            let suiteName = "tests-\(UUID().uuidString)"
            let defaults = TestDefaults.suite(named: suiteName)!
            defer { defaults.removePersistentDomain(forName: suiteName) }
            if isInHub {
                defaults.set("test-mac", forKey: HubIdentity.DefaultsKey.ownNode)
                defaults.set("example.com", forKey: HubIdentity.DefaultsKey.nodeDomain)
            }
            let answering = OSAllocatedUnfairLock<Set<MobileDomain>>(initialState: [.contacts, .location])
            let asked = OSAllocatedUnfairLock<[MobileDomain]>(initialState: [])
            let (service, directory, link) = try makeRoutedService(
                defaults: defaults,
                canAnswer: { domain in
                    asked.withLock { $0.append(domain) }
                    return answering.withLock { $0.contains(domain) }
                }
            )
            defer { try? FileManager.default.removeItem(at: directory) }
            let attached = await service.attach(link)
            XCTAssertTrue(attached)
            let contacts = try XCTUnwrap(
                MobileTools.tools(for: .contacts, backend: service).first { $0.name == "contacts_search" }
            )
            let location = try XCTUnwrap(
                MobileTools.tools(for: .location, backend: service).first { $0.name == "location_current" }
            )
            var routed = await service.routedTool(contacts)
            XCTAssertNil(routed, "This Mac has access, so its own tool runs.")
            routed = await service.routedTool(location)
            XCTAssertNotNil(routed, "The person is where the phone is.")

            answering.withLock { $0 = [.location] }
            routed = await service.routedTool(contacts)
            XCTAssertNotNil(routed, "Without access here, only the phone can answer.")

            defaults.set(["ios"], forKey: MobileService.sourcePausedKey)
            asked.withLock { $0 = [] }
            routed = await service.routedTool(contacts)
            XCTAssertNil(routed, "A paused phone is never called.")
            XCTAssertEqual(asked.withLock { $0 }, [], "Nothing can stand in, so this Mac's access doesn't matter.")
            await service.stop()
        }
    }

    /// Choosing a device must not open System Settings or turn the helper on.
    func testAskingWhetherHomeCanAnswerTurnsNothingOn() async throws {
        let identifier = "com.example.imcp"
        let bundle = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).app")
        defer { try? FileManager.default.removeItem(at: bundle) }
        let contents = HomeHelperLocator.embeddedHelperURL(in: bundle).appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let info: [String: Any] = [
            "CFBundleIdentifier": "\(identifier).helper", HomeHelperIdentity.markerKey: true,
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        let plist = HomeHelperLocator.agentPlistURL(in: bundle, appBundleIdentifier: identifier)
        try FileManager.default.createDirectory(
            at: plist.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("<plist version=\"1.0\"><dict/></plist>".utf8).write(to: plist)

        let cases: [(SMAppService.Status, HomeHelperLocator.State)] = [
            (.requiresApproval, .needsApproval), (.notRegistered, .notRegistered),
        ]
        // A helper that takes long to say anything counts as no, and the next call doesn't wait for it.
        let slow = HomeService(
            bundleURL: bundle,
            appBundleIdentifier: identifier,
            agent: UntouchedHomeAgent(status: .notRegistered),
            loadedAgentAnswers: {
                try? await Task.sleep(for: .seconds(20))
                return false
            }
        )
        for limit in [Duration.seconds(10), .seconds(1)] {
            let started = ContinuousClock.now
            let answers = await slow.canAnswer()
            XCTAssertFalse(answers)
            XCTAssertLessThan(started.duration(to: .now), limit)
        }
        for (status, state) in cases {
            let agent = UntouchedHomeAgent(status: status)
            let service = HomeService(
                bundleURL: bundle,
                appBundleIdentifier: identifier,
                agent: agent,
                loadedAgentAnswers: { false }
            )
            XCTAssertEqual(service.state(), state)
            let answers = await service.canAnswer()
            XCTAssertFalse(answers)
            XCTAssertEqual(agent.changes.withLock { $0 }, 0)
        }
    }

    /// The phone would save the alarm without its address and report success.
    func testAnEmailAlarmStaysOnThisMac() async throws {
        let suiteName = "tests-\(UUID().uuidString)"
        let defaults = TestDefaults.suite(named: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set("test-mac", forKey: HubIdentity.DefaultsKey.ownNode)
        defaults.set("example.com", forKey: HubIdentity.DefaultsKey.nodeDomain)
        defaults.set(["ios", "test-mac"], forKey: SyncedSettings.serverOrderKey)
        let (service, directory, link) = try makeRoutedService(
            defaults: defaults,
            statusJSON: #"{"services":{"calendar":{"enabled":true}}}"#
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        let attached = await service.attach(link)
        XCTAssertTrue(attached)
        let tool = Tool(
            name: "events_create",
            description: "",
            inputSchema: .object(properties: [:]),
            annotations: .init()
        ) { _ in Value.string("Mac") }
        let maybeRouted = await service.routedTool(tool)
        let routed = try XCTUnwrap(maybeRouted)
        let alarm: Value = ["minutes": 5, "emailAddress": "a@example.com"]
        let result = try await routed(["alarms": [alarm]])
        XCTAssertEqual(result, "Mac")
        XCTAssertFalse(link.calls.contains { $0.tool == "events_create" })
        await service.stop()
    }

    /// The phone doesn't know this Mac's hidden calendars or its private Reminders fields,
    /// so an iOS-first order doesn't send it those calls.
    func testCallsThePhoneCantLimitStayOnThisMac() async throws {
        let suiteName = "tests-\(UUID().uuidString)"
        let defaults = TestDefaults.suite(named: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set("test-mac", forKey: HubIdentity.DefaultsKey.ownNode)
        defaults.set("example.com", forKey: HubIdentity.DefaultsKey.nodeDomain)
        defaults.set(["ios", "test-mac"], forKey: SyncedSettings.serverOrderKey)
        let canReadReminders = OSAllocatedUnfairLock(initialState: false)
        let (service, directory, link) = try makeRoutedService(
            defaults: defaults,
            statusJSON: #"{"services":{"calendar":{"enabled":true},"reminders":{"enabled":true}}}"#,
            canAnswer: { $0 != .reminders || canReadReminders.withLock { $0 } }
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        let attached = await service.attach(link)
        XCTAssertTrue(attached)
        func routes(_ name: String) async -> Bool {
            let tool = Tool(name: name, description: "", inputSchema: .object(properties: [:]), annotations: .init()) {
                _ in Value.null
            }
            return await service.routedTool(tool) != nil
        }

        let calendars = CalendarSelectionStore(defaults: defaults)
        var routed = await routes("events_fetch")
        XCTAssertTrue(routed)
        calendars.selection = CalendarSelection(deselected: ["hidden"])
        routed = await routes("events_fetch")
        XCTAssertFalse(routed, "A hidden calendar must not be readable through the phone.")
        var limited = CalendarSelection()
        limited.writeAccess = ["work": .readOnly]
        calendars.selection = limited
        routed = await routes("events_create")
        XCTAssertFalse(routed, "A read-only calendar must not be changed through the phone.")

        routed = await routes("reminders_create")
        XCTAssertTrue(routed, "Without access to Reminders here, only the phone can answer.")
        var domains = await service.liveDomains()
        XCTAssertEqual(domains, ["reminders"])
        canReadReminders.withLock { $0 = true }
        domains = await service.liveDomains()
        XCTAssertEqual(domains, [], "The hub must not prefer this Mac for a phone it won't ask.")
        routed = await routes("reminders_create")
        XCTAssertFalse(routed, "The phone refuses tags and links, which this Mac's tool offers.")
        defaults.set(false, forKey: RemindersPrivate.settingKey)
        routed = await routes("reminders_create")
        XCTAssertTrue(routed)
        var lists = CalendarSelectionStore.reminderLists
        lists.defaults = defaults
        lists.selection = CalendarSelection(deselected: ["hidden"])
        routed = await routes("reminders_create")
        XCTAssertFalse(routed, "A hidden list must not be reachable through the phone.")
        await service.stop()
    }
}

/// A launch agent that counts what is asked of it and changes nothing.
private final class UntouchedHomeAgent: HomeAgentControlling {
    let status: SMAppService.Status
    let changes = OSAllocatedUnfairLock(initialState: 0)

    init(status: SMAppService.Status) { self.status = status }

    func register() throws { changes.withLock { $0 += 1 } }
    func unregister() async throws { changes.withLock { $0 += 1 } }
    func openLoginItemsSettings() { changes.withLock { $0 += 1 } }
}

/// A phone connection for routed-tool tests: answers the status, sync and contacts calls the
/// service makes around a routed call, and records what it was sent.
private final class RoutedFakeLink: MobilePeerLink, @unchecked Sendable {
    struct Call {
        let tool: String
        let input: [String: Value]
    }

    let device: MobileDevice
    private let lock = NSLock()
    private var recorded: [Call] = []
    private var status: String
    private var isSilent = false

    init(
        device: MobileDevice,
        statusJSON: String = #"{"services":{"contacts":{"enabled":true},"location":{"enabled":true}}}"#
    ) {
        self.device = device
        status = statusJSON
    }

    func setStatusJSON(_ json: String) {
        lock.withLock { status = json }
    }

    /// From now on every call waits until it is cancelled.
    func stopAnswering() { lock.withLock { isSilent = true } }

    var calls: [Call] { lock.withLock { recorded } }

    func call(_ tool: String, _ input: [String: Value]) async throws -> String {
        lock.withLock { recorded.append(Call(tool: tool, input: input)) }
        if lock.withLock({ isSilent }) { try await Task.sleep(for: .seconds(60)) }
        switch tool {
        case MobileTools.statusTool:
            return lock.withLock { status }
        case MobileLink.pullTool:
            return String(
                decoding: try MobileCoding.encoder.encode(MobileBatch(sequence: 0, syncedAt: [:], records: [])),
                as: UTF8.self
            )
        case MobileConfigLink.applyTool:
            return #"{"revision":1,"applied":true}"#
        case "contacts_search":
            return #"{"results":[{"given_name":"\#(input["name"]?.stringValue ?? "")"}]}"#
        default:
            return "{}"
        }
    }

    func close() async {}
}
