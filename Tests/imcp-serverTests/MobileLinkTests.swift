import CryptoKit
import MCP
import JSONSchema
import Network
import XCTest

final class MobileLinkTests: XCTestCase {
    private var directory: URL!
    private var pairings: MobileMemoryPairings!
    private var service: MobileService!
    private var port: UInt16 = 0
    private var enabled: AtomicFlag!
    private var phoneTasks: [Task<Void, Error>] = []
    private var phoneChannels: [MobileChannel] = []

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        pairings = MobileMemoryPairings()
        enabled = AtomicFlag(true)
        suiteName = "MobileLinkTests.\(UUID().uuidString)"
        defaults = TestDefaults.suite(named: suiteName)
        service = makeService()
    }

    private func makeService(codeLifetime: TimeInterval = MobileService.pairingLifetime) -> MobileService {
        let enabled = self.enabled!
        return MobileService(
            cache: try? MobileCache(
                url: directory.appendingPathComponent("cache.sqlite"),
                key: SymmetricKey(size: .bits256)
            ),
            activityStore: try? MobileActivityStore(url: directory.appendingPathComponent("activity.json")),
            pairings: pairings,
            defaults: defaults,
            reconnectGrace: .milliseconds(500),
            advertise: false,
            pollInterval: .seconds(60),
            codeLifetime: codeLifetime,
            isEnabled: { enabled.value }
        )
    }

    override func tearDown() async throws {
        for task in phoneTasks { task.cancel() }
        await service.stop()
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: directory)
    }

    private var suiteName = ""
    private var defaults: UserDefaults!

    private var endpoint: NWEndpoint {
        .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!)
    }

    /// Connects as the phone and serves `tools` until the test ends.
    @discardableResult
    private func connectPhone(
        _ credentials: MobileDialer.Credentials,
        tools: [Tool] = []
    ) async throws -> MobileDialer.Session {
        // The listener keeps its port when it restarts, and the last one stays after it stops.
        if let current = await service.listeningPort { port = current }
        let session = try await MobileDialer.connect(to: endpoint, with: credentials, timeout: .seconds(3))
        phoneChannels.append(session.channel)
        phoneTasks.append(Task { try await MobilePeer.serve(session.channel, tools: tools, version: "test") })
        return session
    }

    private func waitUntilConnected(_ expected: Bool = true) async throws {
        for _ in 0 ..< 100 {
            if await service.isConnected == expected { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("The phone did not \(expected ? "connect" : "disconnect").")
    }

    func testPairingAuthenticatesAndServesLiveCalls() async throws {
        let code = try await service.beginPairing()
        XCTAssertEqual(MobilePairingCode(url: code.url), code)
        let welcome = try await connectPhone(
            MobileDialer.pairing(code, device: "phone-1", name: "Test iPhone"),
            tools: [phoneTool("alarms_list") { _ in ["source": "live", "results": []] }]
        )
        XCTAssertTrue(welcome.welcome.ok)
        XCTAssertEqual(welcome.deviceKey?.bitCount, 256)
        XCTAssertEqual(pairings.devices().map(\.id), ["phone-1"])
        try await waitUntilConnected()

        let value = try await service.call("alarms_list", [:])
        XCTAssertEqual(value.objectValue?["source"], "live")
        let status = try await service.call("mobile_status", [:])
        XCTAssertEqual(status.objectValue?["connected"], true)
        XCTAssertEqual(status.objectValue?["device"], "Test iPhone")
    }

    func testPairingSendsNoKeyMaterial() async throws {
        let code = try await service.beginPairing()
        let credentials = MobileDialer.pairing(code, device: "phone-1", name: "Test iPhone")
        let session = try await connectPhone(credentials)
        let key = try XCTUnwrap(session.deviceKey).withUnsafeBytes { Data($0) }
        let wire =
            try MobileCoding.encoder.encode(credentials.hello) + MobileCoding.encoder.encode(session.welcome)
        XCTAssertNil(wire.range(of: key))
        XCTAssertNil(wire.range(of: Data(key.base64EncodedString().utf8)))
        // Someone who copied the QR code and recorded the handshake knows the pairing key
        // and both public keys, but not the private ones, so can't derive the device key.
        let observed = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: MobileLink.pairingKey(secret: code.secret),
            info: (credentials.hello.exchange ?? Data()) + (session.welcome.exchange ?? Data()),
            outputByteCount: 32
        )
        XCTAssertNotEqual(observed.withUnsafeBytes { Data($0) }, key)
    }

    func testPairingRejectsASwappedExchangeKey() async throws {
        let code = try await service.beginPairing()
        var credentials = MobileDialer.pairing(code, device: "phone-1", name: "Test iPhone")
        credentials.hello.exchange = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        do {
            try await connectPhone(credentials)
            XCTFail("A hello whose exchange key its proof doesn't cover must be refused.")
        } catch {}
        XCTAssertTrue(pairings.devices().isEmpty)
    }

    func testPairingCodeWorksOnce() async throws {
        let code = try await service.beginPairing()
        try await connectPhone(MobileDialer.pairing(code, device: "phone-1", name: "Test iPhone"))
        do {
            try await connectPhone(MobileDialer.pairing(code, device: "phone-2", name: "Other iPhone"))
            XCTFail("A pairing code must not work twice.")
        } catch {}
        XCTAssertEqual(pairings.devices().map(\.id), ["phone-1"])
    }

    func testPairedDeviceReconnectsWithItsKey() async throws {
        let code = try await service.beginPairing()
        let welcome = try await connectPhone(MobileDialer.pairing(code, device: "phone-1", name: "Test iPhone"))
        let key = try XCTUnwrap(welcome.deviceKey)
        try await waitUntilConnected()
        await service.disconnect()
        try await waitUntilConnected(false)
        // With a pairing code on screen, the listener holds two keys
        // and must choose the device's key by its identity.
        _ = try await service.beginPairing()

        let again = try await connectPhone(MobileDialer.paired(device: "phone-1", name: "Test iPhone", key: key))
        XCTAssertTrue(again.welcome.ok)
        XCTAssertNil(again.deviceKey)
        try await waitUntilConnected()
    }

    func testWrongPairingSecretIsRejected() async throws {
        let code = try await service.beginPairing()
        var wrong = code
        wrong.secret = Data(repeating: 7, count: 32)
        do {
            try await connectPhone(MobileDialer.pairing(wrong, device: "phone-1", name: "Intruder"))
            XCTFail("A wrong pairing secret must be rejected.")
        } catch {}
        XCTAssertTrue(pairings.devices().isEmpty)
        let connected = await service.isConnected
        XCTAssertFalse(connected)
    }

    func testUnknownDeviceKeyIsRejected() async throws {
        _ = try await service.beginPairing()
        do {
            try await connectPhone(
                MobileDialer.paired(device: "phone-9", name: "Stranger", key: SymmetricKey(size: .bits256))
            )
            XCTFail("An unpaired device must be rejected.")
        } catch {}
    }

    /// The Mac's container holds the device list and the Keychain holds the keys, so losing the container loses
    /// only the list (#111). A phone that proves its key comes back; one that can't, or was unpaired, doesn't.
    func testAPhoneWhoseKeySurvivedIsRestoredToTheList() async throws {
        let key = SymmetricKey(size: .bits256)
        pairings.forgetListed(MobileDevice(id: "phone-1", name: "Old name", pairedAt: Date()), key: key)
        XCTAssertTrue(pairings.devices().isEmpty)

        let stranger = await refusal(device: "phone-1", key: SymmetricKey(size: .bits256))
        XCTAssertEqual(stranger, MobileWelcome.unpairedRefusal)
        XCTAssertTrue(pairings.devices().isEmpty)

        let known = await refusal(device: "phone-1", key: key)
        XCTAssertNil(known)
        XCTAssertEqual(pairings.devices().map(\.id), ["phone-1"])

        await service.unpair("phone-1")
        pairings.forgetListed(MobileDevice(id: "phone-1", name: "Old name", pairedAt: Date()), key: key)
        let unpaired = await refusal(device: "phone-1", key: key)
        XCTAssertEqual(unpaired, MobileWelcome.unpairedRefusal)
    }

    /// Says hello over a WebSocket wire, as the phone does through the hub, and returns why the Mac refused.
    private func refusal(device: String, key: SymmetricKey, from mac: MobileService? = nil) async -> String? {
        let wire = HelloWire { nonce in
            MobileWebSocketDialer.paired(device: device, name: "Test iPhone", key: key).hello(boundTo: nonce)
        }
        await (mac ?? service).acceptWebSocket(wire, transportMode: .cloudflare)
        return await wire.welcome?.refusal
    }

    func testSharedPairingsFollowTheLatestPairingOrRemoval() async throws {
        let start = Date(timeIntervalSinceNow: -1000)
        func shared(_ offset: TimeInterval, key: UInt8) -> HubPairings {
            HubPairings(devices: [
                .init(
                    id: "phone-1",
                    name: "Phone",
                    pairedAt: start + offset,
                    key: Data(repeating: key, count: 32)
                )
            ])
        }
        func key() -> Data? { pairings.key(for: "phone-1")?.withUnsafeBytes { Data($0) } }

        await service.mergeSharedPairings(shared(0, key: 1))
        XCTAssertEqual(key(), Data(repeating: 1, count: 32))
        // A later pairing replaces the key; an earlier one doesn't.
        await service.mergeSharedPairings(shared(100, key: 2))
        await service.mergeSharedPairings(shared(50, key: 3))
        XCTAssertEqual(key(), Data(repeating: 2, count: 32))
        // Unpaired on the other Mac: gone here, and an older copy doesn't bring it back.
        await service.mergeSharedPairings(HubPairings(removed: ["phone-1": start + 200]))
        XCTAssertTrue(pairings.devices().isEmpty)
        await service.mergeSharedPairings(shared(100, key: 2))
        XCTAssertTrue(pairings.devices().isEmpty)
        // Paired again after that.
        await service.mergeSharedPairings(shared(300, key: 4))
        XCTAssertEqual(key(), Data(repeating: 4, count: 32))
    }

    // MARK: The built-in pairing

    /// A Mac with a built-in pairing, as it launches with `store`. Each launch gets new defaults unless given some.
    private func builtInMac(
        key: UInt8,
        store: MobileMemoryPairings,
        defaults: UserDefaults? = nil
    ) -> MobileService {
        let name = "MobileLinkTests.\(UUID().uuidString)"
        return MobileService(
            cache: try? MobileCache(
                url: directory.appendingPathComponent("\(name).sqlite"),
                key: SymmetricKey(size: .bits256)
            ),
            activityStore: try? MobileActivityStore(url: directory.appendingPathComponent("\(name).json")),
            pairings: store,
            builtIn: BuiltInPairing(
                id: "built-in",
                name: "Phone",
                key: SymmetricKey(data: Data(repeating: key, count: 32))
            ),
            defaults: defaults ?? TestDefaults.suite(named: name)!,
            advertise: false,
            isEnabled: { false }
        )
    }

    private func storedKey(_ store: MobileMemoryPairings) -> UInt8? {
        store.key(for: "built-in")?.withUnsafeBytes { $0.first }
    }

    func testUnpairingTheBuiltInPhoneReachesTheOtherMac() async throws {
        let (storeA, storeB) = (MobileMemoryPairings(), MobileMemoryPairings())
        let macA = builtInMac(key: 1, store: storeA)
        // B made its pairing after A's was unpaired, as a Mac with a new container does.
        await macA.unpair("built-in", at: Date(timeIntervalSinceNow: -1000))
        let macB = builtInMac(key: 1, store: storeB)
        XCTAssertEqual(storedKey(storeB), 1)

        await macB.mergeSharedPairings(await macA.sharedPairings())
        XCTAssertNil(storedKey(storeB))
        XCTAssertTrue(storeB.devices().isEmpty)
        let key = SymmetricKey(data: Data(repeating: 1, count: 32))
        let refusal = await refusal(device: "built-in", key: key, from: macB)
        XCTAssertEqual(refusal, MobileWelcome.unpairedRefusal)

        // The mark is beside the keys, so new defaults don't bring the pairing back. A new built-in key does pair,
        // and the old removal, which A still sends, doesn't undo it.
        _ = builtInMac(key: 1, store: storeB)
        XCTAssertNil(storedKey(storeB))
        let rebuilt = builtInMac(key: 2, store: storeB)
        XCTAssertEqual(storedKey(storeB), 2)
        await rebuilt.mergeSharedPairings(await macA.sharedPairings())
        XCTAssertEqual(storedKey(storeB), 2)
    }

    func testARemovalFromAnEarlierBuildEndsTheBuiltInPairing() async throws {
        let store = MobileMemoryPairings()
        let mac = builtInMac(key: 1, store: store)
        await mac.mergeSharedPairings(HubPairings(removed: ["built-in": Date(timeIntervalSinceNow: -1000)]))
        XCTAssertNil(storedKey(store))
    }

    func testAnUnpairingMarkedByAnEarlierBuildKeepsHoldingOnlyForItsKey() throws {
        let store = MobileMemoryPairings()
        let defaults = try XCTUnwrap(self.defaults)
        DevBootstrap.markMacDeviceUnpaired("built-in", defaults: defaults)
        _ = builtInMac(key: 1, store: store, defaults: defaults)
        XCTAssertNil(storedKey(store))
        _ = builtInMac(key: 2, store: store, defaults: defaults)
        XCTAssertEqual(storedKey(store), 2)
    }

    func testANewBuiltInKeyReplacesOnlyTheOneTheMacSeeded() {
        let store = MobileMemoryPairings()
        _ = builtInMac(key: 1, store: store)
        _ = builtInMac(key: 2, store: store)
        XCTAssertEqual(storedKey(store), 2)

        // The phone scanned a code under the built-in ID. Its key survives a relaunch and a new build, also when
        // the device list is gone.
        let phone = MobileDevice(id: "built-in", name: "Phone", pairedAt: Date())
        let own = SymmetricKey(data: Data(repeating: 9, count: 32))
        store.forgetListed(phone, key: own)
        _ = builtInMac(key: 2, store: store)
        _ = builtInMac(key: 3, store: store)
        XCTAssertEqual(storedKey(store), 9)
    }

    func testAPhonesOwnKeyUnderTheBuiltInIDIsSharedAndSurvivesAnOlderRemoval() async throws {
        let (storeA, storeB) = (MobileMemoryPairings(), MobileMemoryPairings())
        let macA = builtInMac(key: 1, store: storeA)
        let macB = builtInMac(key: 1, store: storeB)
        let builtInOnly = await macA.sharedPairings()
        XCTAssertTrue(builtInOnly.devices.isEmpty)

        // The phone scanned a code on A before B made its built-in pairing.
        let phone = MobileDevice(id: "built-in", name: "Phone", pairedAt: Date(timeIntervalSinceNow: -100))
        try storeA.save(phone, key: SymmetricKey(data: Data(repeating: 9, count: 32)))
        await macB.mergeSharedPairings(await macA.sharedPairings())
        XCTAssertEqual(storedKey(storeB), 9)

        // A removal from before that scan, with the built-in key it was about, leaves the phone's own key alone.
        let old = BuiltInPairing.fingerprint(of: SymmetricKey(data: Data(repeating: 1, count: 32)))
        let before = Date(timeIntervalSinceNow: -500)
        await macB.mergeSharedPairings(HubPairings(removed: ["built-in": before], unpairedKeys: [old]))
        await macB.mergeSharedPairings(HubPairings(removed: ["built-in": before + 10]))
        XCTAssertEqual(storedKey(storeB), 9)
        // A later one doesn't.
        await macB.mergeSharedPairings(HubPairings(removed: ["built-in": Date(timeIntervalSinceNow: -50)]))
        XCTAssertNil(storedKey(storeB))
    }

    func testANewMacTakesThePhonesOwnKeyFromAMacThatOnlyKnowsTheOldKeyIsUnpaired() async throws {
        let (storeA, storeC) = (MobileMemoryPairings(), MobileMemoryPairings())
        let macA = builtInMac(key: 1, store: storeA)
        let phone = MobileDevice(id: "built-in", name: "Phone", pairedAt: Date(timeIntervalSinceNow: -100))
        try storeA.save(phone, key: SymmetricKey(data: Data(repeating: 9, count: 32)))
        // Another Mac unpaired the built-in key before that scan, so A keeps the key's mark and no removal.
        let old = BuiltInPairing.fingerprint(of: SymmetricKey(data: Data(repeating: 1, count: 32)))
        let before = Date(timeIntervalSinceNow: -500)
        await macA.mergeSharedPairings(HubPairings(removed: ["built-in": before], unpairedKeys: [old]))

        let macC = builtInMac(key: 1, store: storeC)
        await macC.mergeSharedPairings(await macA.sharedPairings())
        XCTAssertEqual(storedKey(storeC), 9)
        await macA.mergeSharedPairings(await macC.sharedPairings())
        XCTAssertEqual(storedKey(storeA), 9)
    }

    func testUnpairingAnOldBuiltInKeyLeavesANewerOneOnAnotherMac() async throws {
        let (storeA, storeB) = (MobileMemoryPairings(), MobileMemoryPairings())
        // B already runs the build with the new key when the old one is unpaired on A.
        let macA = builtInMac(key: 1, store: storeA)
        let macB = builtInMac(key: 2, store: storeB)
        await macA.unpair("built-in", at: Date(timeIntervalSinceNow: 5))
        await macB.mergeSharedPairings(await macA.sharedPairings())
        XCTAssertEqual(storedKey(storeB), 2)
    }

    func testMacCanRevokeAPairing() async throws {
        let code = try await service.beginPairing()
        let welcome = try await connectPhone(MobileDialer.pairing(code, device: "phone-1", name: "Test iPhone"))
        let key = try XCTUnwrap(welcome.deviceKey)
        try await waitUntilConnected()
        await service.unpair("phone-1")
        try await waitUntilConnected(false)
        XCTAssertTrue(pairings.devices().isEmpty)
        let listening = await service.listeningPort
        XCTAssertNil(listening, "With no paired device, iMCP stops listening.")
        do {
            try await connectPhone(MobileDialer.paired(device: "phone-1", name: "Test iPhone", key: key))
            XCTFail("A revoked device must be rejected.")
        } catch {}
    }

    func testPhoneCanRevokeItsPairing() async throws {
        let code = try await service.beginPairing()
        let welcome = try await connectPhone(MobileDialer.pairing(code, device: "phone-1", name: "Test iPhone"))
        let key = try XCTUnwrap(welcome.deviceKey)
        let before = await service.cacheID
        let goodbye = try await connectPhone(
            MobileDialer.paired(device: "phone-1", name: "Test iPhone", key: key, revoke: true)
        )
        XCTAssertTrue(goodbye.welcome.ok)
        XCTAssertTrue(pairings.devices().isEmpty)
        let listening = await service.listeningPort
        XCTAssertNil(listening, "With no paired device, iMCP stops listening.")
        let after = await service.cacheID
        XCTAssertNotEqual(after, before, "Removing the last pairing deletes the cache.")
    }

    func testSyncPullAppliesBatchesAndAcknowledgesThem() async throws {
        let acknowledged = Recorder<Int>()
        let cacheIDs = Recorder<String>()
        let sent = Recorder<Bool>()
        let record = MobileRecord(
            kind: .alarm,
            id: "alarm-1",
            key: nil,
            start: nil,
            end: nil,
            payload: Data(#"{"id":"alarm-1","title":"Wake"}"#.utf8)
        )
        let syncedAt = Date()
        let tools = [
            phoneTool(MobileLink.pullTool) { input in
                if let id = input["cache"]?.stringValue { await cacheIDs.append(id) }
                if await sent.values.isEmpty {
                    await sent.append(true)
                    let batch = MobileBatch(
                        sequence: 7,
                        syncedAt: ["alarms": syncedAt],
                        records: [record],
                        replacing: [.alarm]
                    )
                    return try JSONDecoder().decode(Value.self, from: MobileCoding.encoder.encode(batch))
                }
                return try JSONDecoder().decode(
                    Value.self,
                    from: MobileCoding.encoder.encode(MobileBatch(sequence: 0, syncedAt: [:], records: []))
                )
            },
            phoneTool(MobileLink.ackTool) { input in
                await acknowledged.append(input["sequence"]?.intValue ?? -1)
                return ["ok": true]
            },
        ]
        let code = try await service.beginPairing()
        try await connectPhone(MobileDialer.pairing(code, device: "phone-1", name: "Test iPhone"), tools: tools)
        for _ in 0 ..< 100 where await acknowledged.values.isEmpty {
            try await Task.sleep(for: .milliseconds(50))
        }
        let acks = await acknowledged.values
        XCTAssertEqual(acks, [7])
        let ids = await cacheIDs.values
        let cacheID = await service.cacheID
        XCTAssertEqual(ids.first, cacheID)

        await service.disconnect()
        try await waitUntilConnected(false)
        let offline = try await service.call("alarms_list", [:])
        XCTAssertEqual(offline.objectValue?["source"], "cache")
        XCTAssertEqual(offline.objectValue?["results"]?.arrayValue?.first?.objectValue?["title"], "Wake")
    }

    func testPhoneDisconnectDuringALiveCallFallsBackToTheCache() async throws {
        let started = Recorder<Bool>()
        let code = try await service.beginPairing()
        try await connectPhone(
            MobileDialer.pairing(code, device: "phone-1", name: "Test iPhone"),
            tools: [
                phoneTool("workouts_fetch") { _ in
                    await started.append(true)
                    try await Task.sleep(for: .seconds(600))
                    return [:]
                }
            ]
        )
        try await waitUntilConnected()
        let call = Task { try await service.call("workouts_fetch", [:]) }
        for _ in 0 ..< 100 where await started.values.isEmpty {
            try await Task.sleep(for: .milliseconds(50))
        }
        let clock = ContinuousClock()
        let begin = clock.now
        await phoneChannels.last?.disconnect()
        let value = try await call.value
        XCTAssertEqual(value.objectValue?["source"], "cache")
        XCTAssertLessThan(clock.now - begin, .seconds(5))
    }

    func testSyncContinuesAfterThePhoneDropsDuringAPull() async throws {
        let pulls = Recorder<Int>()
        let acknowledged = Recorder<Int>()
        let record = MobileRecord(
            kind: .alarm,
            id: "alarm-1",
            key: nil,
            start: nil,
            end: nil,
            payload: Data(#"{"id":"alarm-1"}"#.utf8)
        )
        let tools = [
            phoneTool(MobileLink.pullTool) { _ in
                await pulls.append(1)
                if await pulls.values.count == 1 {
                    // The first phone stops answering, as an app does when iOS suspends it.
                    try await Task.sleep(for: .seconds(600))
                }
                let batch = MobileBatch(
                    sequence: await acknowledged.values.isEmpty ? 3 : 0,
                    syncedAt: [:],
                    records: [record]
                )
                return try JSONDecoder().decode(Value.self, from: MobileCoding.encoder.encode(batch))
            },
            phoneTool(MobileLink.ackTool) { input in
                await acknowledged.append(input["sequence"]?.intValue ?? -1)
                return ["ok": true]
            },
        ]
        let code = try await service.beginPairing()
        let welcome = try await connectPhone(
            MobileDialer.pairing(code, device: "phone-1", name: "Test iPhone"),
            tools: tools
        )
        for _ in 0 ..< 100 where await pulls.values.isEmpty {
            try await Task.sleep(for: .milliseconds(50))
        }
        await phoneChannels.last?.disconnect()
        try await waitUntilConnected(false)
        let key = try XCTUnwrap(welcome.deviceKey)
        try await connectPhone(
            MobileDialer.paired(device: "phone-1", name: "Test iPhone", key: key),
            tools: tools
        )
        for _ in 0 ..< 100 where await acknowledged.values.isEmpty {
            try await Task.sleep(for: .milliseconds(50))
        }
        let acks = await acknowledged.values
        XCTAssertEqual(acks, [3], "The second connection must drain the queue.")
    }

    func testNothingListensWithoutAPairedDeviceOrACode() async throws {
        try await service.start()
        let listening = await service.listeningPort
        XCTAssertNil(listening)
    }

    func testCancellingTheCodeStopsListening() async throws {
        _ = try await service.beginPairing()
        let during = await service.listeningPort
        XCTAssertNotNil(during)
        await service.cancelPairing()
        let after = await service.listeningPort
        XCTAssertNil(after)
    }

    func testAnExpiredCodeStopsListening() async throws {
        await service.stop()
        service = makeService(codeLifetime: 0.3)
        _ = try await service.beginPairing()
        let during = await service.listeningPort
        XCTAssertNotNil(during)
        for _ in 0 ..< 100 {
            if await service.listeningPort == nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let after = await service.listeningPort
        XCTAssertNil(after, "An expired code must not keep the listener and its key.")
        let pairing = await service.isPairing
        XCTAssertFalse(pairing)
    }

    func testPairingKeepsListeningForTheDevice() async throws {
        let code = try await service.beginPairing()
        let welcome = try await connectPhone(MobileDialer.pairing(code, device: "phone-1", name: "Test iPhone"))
        let key = try XCTUnwrap(welcome.deviceKey)
        let listening = await service.listeningPort
        XCTAssertNotNil(listening)
        let pairing = await service.isPairing
        XCTAssertFalse(pairing)
        await service.disconnect()
        try await waitUntilConnected(false)
        try await connectPhone(MobileDialer.paired(device: "phone-1", name: "Test iPhone", key: key))
        try await waitUntilConnected()
    }

    func testUnpairingOneOfTwoDevicesKeepsListening() async throws {
        for id in ["phone-1", "phone-2"] {
            let code = try await service.beginPairing()
            try await connectPhone(MobileDialer.pairing(code, device: id, name: id))
        }
        await service.unpair("phone-1")
        let listening = await service.listeningPort
        XCTAssertNotNil(listening)
    }

    func testTurningOffTheServicesStopsListening() async throws {
        let code = try await service.beginPairing()
        try await connectPhone(MobileDialer.pairing(code, device: "phone-1", name: "Test iPhone"))
        try await waitUntilConnected()

        enabled.value = false
        await service.servicesChanged()
        let off = await service.listeningPort
        XCTAssertNil(off)
        try await waitUntilConnected(false)
        // A pairing code still works while the services are off.
        _ = try await service.beginPairing()
        let pairing = await service.listeningPort
        XCTAssertNotNil(pairing)
        await service.cancelPairing()

        enabled.value = true
        await service.servicesChanged()
        let on = await service.listeningPort
        XCTAssertNotNil(on)
    }

    func testDeletingTheCacheChangesItsIdentifier() async throws {
        let before = await service.cacheID
        try await service.deleteCache()
        let after = await service.cacheID
        XCTAssertNotEqual(before, after)
    }

    private func phoneTool(
        _ name: String,
        _ body: @escaping @Sendable ([String: Value]) async throws -> Value
    ) -> Tool {
        let schema: JSONSchema =
            MobileTools.all(backend: NoBackend()).first { $0.name == name }?.inputSchema ?? .object()
        return Tool(
            name: name,
            description: name,
            inputSchema: schema,
            annotations: .init(readOnlyHint: true),
            implementation: body
        )
    }
}

final class MobileRetryTests: XCTestCase {
    private var directory: URL!
    private var cache: MobileCache!
    private var pairings: MobileMemoryPairings!
    private var service: MobileService!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        cache = try MobileCache(
            url: directory.appendingPathComponent("cache.sqlite"),
            key: SymmetricKey(size: .bits256)
        )
        pairings = MobileMemoryPairings()
        service = MobileService(
            cache: cache,
            pairings: pairings,
            reconnectGrace: .milliseconds(300),
            advertise: false,
            pollInterval: .seconds(60)
        )
    }

    override func tearDown() async throws {
        await service.stop()
        try? FileManager.default.removeItem(at: directory)
    }

    /// Attaching needs a paired device, as it does for a real connection,
    /// which authenticates before it attaches.
    @discardableResult
    private func attach(_ link: some MobilePeerLink, to target: MobileService? = nil) async -> Bool {
        if pairings.key(for: link.device.id) == nil {
            try? pairings.save(
                MobileDevice(id: link.device.id, name: link.device.name, pairedAt: Date()),
                key: SymmetricKey(size: .bits256)
            )
        }
        return await (target ?? service).attach(link)
    }

    func testCreateReusesItsIdentifierAfterALostConnection() async throws {
        let first = FakeLink { _, _ in throw MobileLinkLost() }
        let second = FakeLink { _, input in #"{"id":"\#(input["id"]?.stringValue ?? "")","title":"Tea"}"# }
        await attach(first)
        let reconnect = Task {
            try await Task.sleep(for: .milliseconds(100))
            await attach(second)
        }
        let value = try await service.call("timers_create", ["title": "Tea", "duration_seconds": 180])
        _ = try await reconnect.value

        let sentFirst = try XCTUnwrap(first.calls.first { $0.tool == "timers_create" })
        let sentSecond = try XCTUnwrap(second.calls.first { $0.tool == "timers_create" })
        let id = try XCTUnwrap(sentFirst.input["id"]?.stringValue)
        XCTAssertNotNil(UUID(uuidString: id))
        XCTAssertEqual(sentSecond.input["id"]?.stringValue, id)
        XCTAssertEqual(value.objectValue?["id"]?.stringValue, id)
    }

    func testLostWriteIsNotRetriedOnAnotherDevice() async throws {
        let first = FakeLink(device: "iphone") { _, _ in throw MobileLinkLost() }
        let other = FakeLink(device: "ipad") { _, input in #"{"id":"\#(input["id"]?.stringValue ?? "")"}"# }
        await attach(first)
        let reconnect = Task {
            try await Task.sleep(for: .milliseconds(100))
            await attach(other)
        }
        do {
            _ = try await service.call("timers_create", ["title": "Tea", "duration_seconds": 180])
            XCTFail("A lost write must not succeed on another device.")
        } catch {
            XCTAssertTrue(String(describing: error).contains("lost"))
        }
        _ = try await reconnect.value
        XCTAssertEqual(other.calls.filter { $0.tool == "timers_create" }.count, 0)
    }

    func testLostWriteWithoutReconnectReportsTheIdentifier() async throws {
        let link = FakeLink { _, _ in throw MobileLinkLost() }
        await attach(link)
        do {
            _ = try await service.call(
                "alarms_create",
                ["title": "Flight", "fire_at": "2030-01-01T06:00:00Z", "id": "8F0C2B8E-6E1A-4D53-9C0B-6A5D1A3E2F10"]
            )
            XCTFail("A lost write must not report success.")
        } catch {
            XCTAssertTrue(String(describing: error).contains("8F0C2B8E-6E1A-4D53-9C0B-6A5D1A3E2F10"))
        }
        XCTAssertEqual(link.calls.filter { $0.tool == "alarms_create" }.count, 1)
    }

    func testLostReadWithoutReconnectFallsBackToTheCache() async throws {
        let link = FakeLink { _, _ in throw MobileLinkLost() }
        await attach(link)
        let value = try await service.call("alarms_list", [:])
        XCTAssertEqual(value.objectValue?["source"], "cache")
        XCTAssertEqual(link.calls.filter { $0.tool == "alarms_list" }.count, 1)
    }

    func testBatchPulledBeforeTheCacheIsDeletedIsDropped() async throws {
        let pulls = Recorder<String>()
        let released = Gate()
        let record = MobileRecord(
            kind: .alarm,
            id: "alarm-1",
            key: nil,
            start: nil,
            end: nil,
            payload: Data(#"{"id":"alarm-1","title":"Wake"}"#.utf8)
        )
        let link = FakeLink(syncs: true) { tool, input in
            switch tool {
            case MobileLink.pullTool:
                await pulls.append(input["cache"]?.stringValue ?? "")
                let batch: MobileBatch
                if await pulls.values.count == 1 {
                    await released.wait()
                    batch = MobileBatch(sequence: 1, syncedAt: ["alarms": Date()], records: [record])
                } else {
                    batch = MobileBatch(sequence: 0, syncedAt: [:], records: [])
                }
                return String(decoding: try MobileCoding.encoder.encode(batch), as: UTF8.self)
            case MobileLink.ackTool:
                return #"{"ok":true}"#
            default:
                return "{}"
            }
        }
        await attach(link)
        for _ in 0 ..< 100 where await pulls.values.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        let before = await service.cacheID
        try await service.deleteCache()
        let after = await service.cacheID
        await released.open()
        for _ in 0 ..< 100 where await pulls.values.count < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }

        let ids = await pulls.values
        XCTAssertEqual(ids, [before, after])
        XCTAssertEqual(link.calls.filter { $0.tool == MobileLink.ackTool }.count, 0)
        await service.detach(link)
        let offline = try await service.call("alarms_list", [:])
        XCTAssertEqual(offline.objectValue?["results"]?.arrayValue?.count ?? 0, 0)
    }

    func testLockedPhoneReadsAnswerFromTheCache() async throws {
        let link = FakeLink { _, _ in throw MobileError(MobileTools.lockedMessage) }
        await attach(link)
        let value = try await service.call("workouts_fetch", [:])
        XCTAssertEqual(value.objectValue?["source"], "cache")
        XCTAssertTrue(value.objectValue?["note"]?.stringValue?.contains("locked") == true)
    }

    func testCachedAnswersGiveThePhonesReasonForAnUnavailableService() async throws {
        let reason = "Health data isn't available on this device."
        let link = FakeLink { tool, _ in
            guard tool == MobileTools.statusTool else { throw MobileLinkLost() }
            return #"{"services":{"health":{"available":false,"note":"\#(reason)"}}}"#
        }
        await attach(link)
        _ = try await service.call(MobileTools.statusTool, [:])
        await service.detach(link)
        let value = try await service.call("workouts_fetch", [:])
        XCTAssertTrue(value.objectValue?["note"]?.stringValue?.contains(reason) == true)
    }

    func testUnpairingTheLastDeviceDeletesTheCache() async throws {
        for id in ["iphone", "ipad"] {
            try pairings.save(
                MobileDevice(id: id, name: id, pairedAt: Date()),
                key: SymmetricKey(size: .bits256)
            )
        }
        let record = MobileRecord(
            kind: .alarm,
            id: "alarm-1",
            key: nil,
            start: nil,
            end: nil,
            payload: Data(#"{"id":"alarm-1"}"#.utf8)
        )
        try await cache.apply(MobileBatch(sequence: 1, syncedAt: ["alarms": Date()], records: [record]))
        try await cache.setPhoneStatus(["services": [:]])
        let before = await service.cacheID

        await service.unpair("ipad")
        let shared = await cache.count(.alarm)
        XCTAssertEqual(shared, 1, "Other paired devices still use the cache.")
        let kept = await service.cacheID
        XCTAssertEqual(kept, before)

        await service.unpair("iphone")
        let remaining = await cache.count(.alarm)
        XCTAssertEqual(remaining, 0)
        let syncedAt = await cache.syncedAt(.alarms)
        XCTAssertNil(syncedAt)
        let status = await cache.phoneStatus()
        XCTAssertNil(status)
        let after = await service.cacheID
        XCTAssertNotEqual(after, before)
    }

    func testSecondConnectionFromTheSameDeviceDoesNotReplaceALiveLink() async throws {
        let first = FakeLink(device: "iphone") { _, _ in "{}" }
        let second = FakeLink(device: "iphone") { _, _ in "{}" }
        let firstAttached = await attach(first)
        let secondAttached = await attach(second)
        XCTAssertTrue(firstAttached)
        XCTAssertFalse(secondAttached)
        XCTAssertEqual(second.closeCount, 1, "The duplicate is closed.")
        XCTAssertEqual(first.closeCount, 0, "The live link keeps serving.")
        _ = try await service.call("alarms_list", [:])
        XCTAssertEqual(first.calls.filter { $0.tool == "alarms_list" }.count, 1)
        XCTAssertEqual(second.calls.count, 0)
    }

    func testStaleLinkIsReplacedByANewConnectionFromTheSameDevice() async throws {
        let stale = FakeLink(device: "iphone") { _, _ in throw MobileLinkLost() }
        let fresh = FakeLink(device: "iphone") { _, _ in "{}" }
        await attach(stale)
        let attached = await attach(fresh)
        XCTAssertTrue(attached)
        let connected = await service.connectedDevice
        XCTAssertEqual(connected?.id, "iphone")
        _ = try await service.call("alarms_list", [:])
        XCTAssertEqual(fresh.calls.filter { $0.tool == "alarms_list" }.count, 1)
    }

    /// A phone that iOS put to sleep is told apart from one that was never here.
    func testAPhoneThatDisconnectsIsRememberedAsSeen() async throws {
        let defaults = try XCTUnwrap(TestDefaults.suite(named: "mobile-seen-\(UUID().uuidString)"))
        let service = MobileService(cache: cache, pairings: pairings, defaults: defaults, advertise: false)
        XCTAssertNil(MobileService.lastSeen(in: defaults))
        let link = FakeLink(device: "iphone") { _, _ in "{}" }
        await attach(link, to: service)
        await service.disconnect()
        XCTAssertNotNil(MobileService.lastSeen("iphone", in: defaults))
        XCTAssertNil(MobileService.lastSeen("ipad", in: defaults))
        await service.stop()
    }

    func testHungLinkIsReplacedAfterTheLivenessTimeout() async throws {
        let service = MobileService(
            cache: cache,
            pairings: pairings,
            reconnectGrace: .milliseconds(300),
            livenessTimeout: .milliseconds(100),
            advertise: false,
            pollInterval: .seconds(60)
        )
        let hung = FakeLink(device: "iphone") { _, _ in
            try await Task.sleep(for: .seconds(30))
            return "{}"
        }
        let fresh = FakeLink(device: "iphone") { _, _ in "{}" }
        await attach(hung, to: service)
        let attached = await attach(fresh, to: service)
        XCTAssertTrue(attached)
        // The old link is closed on its own task, so wait for it instead of reading the count at once.
        for _ in 0 ..< 100 where hung.closeCount == 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(hung.closeCount, 1)
        await service.stop()
    }

    func testAnotherDeviceTakesTheCallsAndBothStayConnected() async throws {
        let first = FakeLink(device: "iphone") { _, _ in "{}" }
        let other = FakeLink(device: "ipad") { _, _ in "{}" }
        await attach(first)
        let attached = await attach(other)
        XCTAssertTrue(attached)
        var connected = await service.connectedDevice
        XCTAssertEqual(connected?.id, "ipad")
        let transports = await service.connectedTransports
        XCTAssertEqual(Set(transports.keys), ["iphone", "ipad"])
        XCTAssertEqual(first.closeCount, 0)

        // Both get new activity.
        await service.recordActivity(
            MobileActivityEvent(
                clientName: "Claude",
                serviceName: "Notes",
                toolName: "notes_get",
                isWrite: false,
                outcome: .succeeded
            )
        )
        for link in [first, other] {
            for _ in 0 ..< 100 where !link.calls.contains(where: { $0.tool == MobileActivityLink.syncTool }) {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(link.calls.contains { $0.tool == MobileActivityLink.syncTool })
        }

        // The calls go back to the first when the other leaves.
        await service.detach(other)
        connected = await service.connectedDevice
        XCTAssertEqual(connected?.id, "iphone")
    }

    func testAnswersTreatsPhoneErrorsAsAlive() async {
        let erroring = FakeLink { _, _ in throw MobileError("HealthKit is locked.") }
        let lost = FakeLink { _, _ in throw MobileLinkLost() }
        let silent = FakeLink {
            _,
            _ in
            try await Task.sleep(for: .seconds(30))
            return "{}"
        }
        let a = await erroring.answers(within: .seconds(1))
        let b = await lost.answers(within: .seconds(1))
        let c = await silent.answers(within: .milliseconds(100))
        XCTAssertTrue(a)
        XCTAssertFalse(b)
        XCTAssertFalse(c)
    }

    /// A silent socket must not hold the liveness check open: the timer wins
    /// and the status call is abandoned, not waited for.
    func testAnswersDoesNotWaitForASilentSocketPastTheTimeout() async {
        let silent = FakeLink { _, _ in
            try await Task.sleep(for: .seconds(30))
            return "{}"
        }
        let clock = ContinuousClock()
        let start = clock.now
        let answer = await silent.answers(within: .milliseconds(100))
        let elapsed = clock.now - start
        XCTAssertFalse(answer)
        XCTAssertLessThan(elapsed, .seconds(2), "the check waited for the socket")
    }

    /// A device unpaired while the live link is being checked must not get a
    /// new link installed for it.
    func testAttachRefusesADeviceUnpairedDuringTheLivenessCheck() async throws {
        let deviceID = "phone-1"
        try pairings.save(
            MobileDevice(id: deviceID, name: "Phone", pairedAt: Date()),
            key: SymmetricKey(size: .bits256)
        )
        let started = Signal()
        let release = Signal()
        let current = FakeLink(device: deviceID) { _, _ in
            started.signal()
            await release.wait()
            return "{}"
        }
        await service.attach(current)

        let replacement = FakeLink(device: deviceID) { _, _ in "{}" }
        let task = Task { await service.attach(replacement) }
        await started.wait()
        await service.unpair(deviceID)
        release.signal()

        let attached = await task.value
        XCTAssertFalse(attached, "an unpaired device must not get a new link")
        XCTAssertEqual(replacement.closeCount, 1)
    }

    /// A device unpaired between authentication and attach, with no live link to
    /// check, must not get a link either.
    func testAttachRefusesADeviceThatIsNotPaired() async {
        let link = FakeLink(device: "ghost") { _, _ in "{}" }
        let attached = await service.attach(link)
        XCTAssertFalse(attached)
        XCTAssertEqual(link.closeCount, 1)
        let connected = await service.connectedDevice
        XCTAssertNil(connected)
    }

    func testPhoneErrorsAreNotRetried() async throws {
        let link = FakeLink { _, _ in throw MobileError("AlarmKit access is off.") }
        await attach(link)
        do {
            _ = try await service.call("alarms_cancel", ["id": "8F0C2B8E-6E1A-4D53-9C0B-6A5D1A3E2F10"])
            XCTFail("The phone's error must reach the caller.")
        } catch {
            XCTAssertTrue(String(describing: error).contains("AlarmKit access is off."))
        }
        XCTAssertEqual(link.calls.filter { $0.tool == "alarms_cancel" }.count, 1)
    }
}

final class MobileMemoryPairings: MobilePairingStore, @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: (MobileDevice, SymmetricKey)] = [:]
    private var unlistedKeys: [String: SymmetricKey] = [:]
    private var record = BuiltInPairingRecord()

    func builtInRecord() throws -> BuiltInPairingRecord { lock.withLock { record } }
    func saveBuiltInRecord(_ record: BuiltInPairingRecord) throws { lock.withLock { self.record = record } }

    func devices() -> [MobileDevice] {
        lock.withLock { entries.values.map(\.0).sorted { $0.id < $1.id } }
    }

    func key(for device: String) -> SymmetricKey? {
        lock.withLock { entries[device]?.1 ?? unlistedKeys[device] }
    }

    func save(_ device: MobileDevice, key: SymmetricKey) throws {
        lock.withLock { entries[device.id] = (device, key) }
    }

    func remove(_ device: String) {
        lock.withLock {
            _ = entries.removeValue(forKey: device)
            _ = unlistedKeys.removeValue(forKey: device)
        }
    }

    /// Keeps a device's key without the device, as a Mac whose container was recreated does.
    func forgetListed(_ device: MobileDevice, key: SymmetricKey) {
        lock.withLock {
            entries[device.id] = nil
            unlistedKeys[device.id] = key
        }
    }
}

/// A phone that says hello and then hangs up, and keeps what the Mac answered.
private actor HelloWire: MobileFrameWire {
    private let hello: @Sendable (Data) -> MobileHello
    private var nonce: Data?
    private(set) var welcome: MobileWelcome?

    init(_ hello: @escaping @Sendable (Data) -> MobileHello) { self.hello = hello }

    func sendFrame(_ data: Data) async throws {
        if nonce == nil {
            nonce = try MobileCoding.decoder.decode(MobileNonce.self, from: data).data
        } else if welcome == nil {
            welcome = try MobileCoding.decoder.decode(MobileWelcome.self, from: data)
        }
    }

    func receiveFrame() async throws -> Data? {
        guard welcome == nil, let nonce else { return nil }
        return try MobileCoding.encoder.encode(hello(nonce))
    }

    func peerAuthenticated() async {}
    func close() async {}
}

/// A one-shot async signal for tests: `wait()` suspends until `signal()`.
private final class Signal: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var signaled = false

    func wait() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if signaled {
                lock.unlock()
                continuation.resume()
            } else {
                self.continuation = continuation
                lock.unlock()
            }
        }
    }

    func signal() {
        lock.lock()
        guard !signaled else {
            lock.unlock()
            return
        }
        signaled = true
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume()
    }

    func signalAndWait() async {
        signal()
        await wait()
    }
}

private final class FakeLink: MobilePeerLink, @unchecked Sendable {
    struct Call {
        let tool: String
        let input: [String: Value]
    }

    let device: MobileDevice
    private let lock = NSLock()
    private var recorded: [Call] = []
    private let syncs: Bool
    private let handler: @Sendable (String, [String: Value]) async throws -> String

    /// A link that answers pulls with an empty batch, unless `syncs` passes them to `handler`.
    init(
        device: String = "fake",
        syncs: Bool = false,
        _ handler: @escaping @Sendable (String, [String: Value]) async throws -> String
    ) {
        self.device = MobileDevice(id: device, name: "Fake iPhone", pairedAt: Date())
        self.syncs = syncs
        self.handler = handler
    }

    var calls: [Call] { lock.withLock { recorded } }

    func call(_ tool: String, _ input: [String: Value]) async throws -> String {
        lock.withLock { recorded.append(Call(tool: tool, input: input)) }
        if tool == MobileLink.pullTool, !syncs {
            return String(
                decoding: try MobileCoding.encoder.encode(MobileBatch(sequence: 0, syncedAt: [:], records: [])),
                as: UTF8.self
            )
        }
        return try await handler(tool, input)
    }

    private var closes = 0
    var closeCount: Int { lock.withLock { closes } }

    func close() async { lock.withLock { closes += 1 } }
}

/// A Boolean that a test changes while the service reads it.
private final class AtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Bool

    init(_ value: Bool) { stored = value }

    var value: Bool {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

private actor Recorder<T: Sendable> {
    var values: [T] = []
    func append(_ value: T) { values.append(value) }
}

private actor Gate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}

private struct NoBackend: MobileBackend {
    func call(_ tool: String, _ input: [String: Value]) async throws -> Value { .null }
}

/// Two ends of a TLS connection on the loopback interface.
final class MobileChannelTests: XCTestCase {
    private var listener: NWListener?

    override func tearDown() {
        listener?.cancel()
    }

    private let keys = [(Data("test".utf8), SymmetricKey(size: .bits256))]

    /// Starts a listener that offers `cipherSuite` and returns its port and connections.
    private func listen(
        cipherSuite: UInt16 = MobileTLS.cipherSuite
    ) async throws -> (NWEndpoint, AsyncStream<NWConnection>) {
        let listener = try NWListener(
            using: MobileTLS.parameters(keys: keys, cipherSuite: cipherSuite),
            on: .any
        )
        self.listener = listener
        let accepted = AsyncStream<NWConnection> { continuation in
            listener.newConnectionHandler = { continuation.yield($0) }
        }
        listener.start(queue: .main)
        var port: NWEndpoint.Port?
        for _ in 0 ..< 100 where port == nil {
            try await Task.sleep(for: .milliseconds(20))
            if case .ready = listener.state { port = listener.port }
        }
        return (.hostPort(host: .ipv4(.loopback), port: try XCTUnwrap(port)), accepted)
    }

    private func pair() async throws -> (MobileChannel, MobileChannel) {
        let (endpoint, accepted) = try await listen()
        let client = MobileChannel(connection: NWConnection(to: endpoint, using: MobileTLS.parameters(keys: keys)))
        async let opened: Void = client.open()
        var iterator = accepted.makeAsyncIterator()
        let connection = await iterator.next()
        let server = MobileChannel(connection: try XCTUnwrap(connection))
        try await server.open()
        try await opened
        return (client, server)
    }

    func testBothSidesNegotiateForwardSecrecy() async throws {
        let (client, server) = try await pair()
        let suites = (await client.cipherSuite, await server.cipherSuite)
        XCTAssertEqual(suites.0, 0xCCAC)
        XCTAssertEqual(suites.1, 0xCCAC)
    }

    func testAPlainPreSharedKeySuiteIsRefused() async throws {
        // A server that prefers a suite without an ephemeral key exchange.
        let (endpoint, accepted) = try await listen(cipherSuite: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))
        let client = MobileChannel(connection: NWConnection(to: endpoint, using: MobileTLS.parameters(keys: keys)))
        let server = Task {
            var iterator = accepted.makeAsyncIterator()
            let connection = await iterator.next()
            connection?.start(queue: .global())
            return connection
        }
        do {
            try await client.open(timeout: .seconds(5))
            XCTFail("A connection without forward secrecy must be refused.")
        } catch {
            XCTAssertTrue(String(describing: error).contains("forward secrecy"), String(describing: error))
        }
        let closed = await client.isClosed
        XCTAssertTrue(closed)
        await server.value?.cancel()
    }

    func testLinesThatArriveBeforeReceiveAreKept() async throws {
        let (client, server) = try await pair()
        try await server.connect()
        try await client.writeLine(Data("one".utf8))
        try await client.writeLine(Data("two".utf8))
        try await Task.sleep(for: .milliseconds(300))
        var lines: [String] = []
        for try await line in await server.receive() {
            lines.append(String(decoding: line, as: UTF8.self))
            if lines.count == 2 { break }
        }
        XCTAssertEqual(lines, ["one", "two"])
    }

    func testAClosedChannelEndsReceivingWithAnError() async throws {
        let (client, server) = try await pair()
        try await server.connect()
        let stream = await server.receive()
        await client.disconnect()
        do {
            for try await _ in stream {}
            XCTFail("A closed connection must end the stream with an error.")
        } catch {}
        do {
            for try await _ in await server.receive() {}
            XCTFail("Receiving again after the close must fail too.")
        } catch {}
    }

    func testReadTimesOutWhenThePeerIsSilent() async throws {
        let (_, server) = try await pair()
        let clock = ContinuousClock()
        let begin = clock.now
        do {
            _ = try await server.read(MobileHello.self, timeout: .milliseconds(300))
            XCTFail("A silent peer must time out.")
        } catch {}
        XCTAssertLessThan(clock.now - begin, .seconds(3))
    }
}

final class MobileKeyExchangeTests: XCTestCase {
    private let code = MobilePairingCode(
        service: "iMCP on Test",
        pairingID: "pairing",
        secret: Data(repeating: 1, count: 32)
    )

    /// Answers a hello the way the Mac does, optionally with the wrong pairing key.
    private func welcome(for hello: MobileHello, secret: Data) throws -> (MobileWelcome, SymmetricKey) {
        let mac = Curve25519.KeyAgreement.PrivateKey()
        let pairingKey = MobileLink.pairingKey(secret: secret)
        let phone = try XCTUnwrap(hello.exchange)
        let key = try MobileKeyExchange.deviceKey(
            privateKey: mac,
            peer: phone,
            pairingKey: pairingKey,
            device: hello.device,
            phone: phone,
            mac: mac.publicKey.rawRepresentation
        )
        let welcome = MobileWelcome(
            ok: true,
            mac: code.service,
            exchange: mac.publicKey.rawRepresentation,
            proof: MobileKeyExchange.welcomeProof(
                pairingKey: pairingKey,
                pairingID: code.pairingID,
                device: hello.device,
                phone: phone,
                mac: mac.publicKey.rawRepresentation
            )
        )
        return (welcome, key)
    }

    func testBothSidesDeriveTheSameKey() throws {
        let credentials = MobileDialer.pairing(code, device: "phone-1", name: "Test iPhone")
        let (welcome, macKey) = try welcome(for: credentials.hello, secret: code.secret)
        let phoneKey = try credentials.deviceKey(from: welcome)
        XCTAssertEqual(phoneKey.map { $0.withUnsafeBytes { Data($0) } }, macKey.withUnsafeBytes { Data($0) })
    }

    func testPhoneRejectsAWelcomeProvedWithAnotherKey() throws {
        let credentials = MobileDialer.pairing(code, device: "phone-1", name: "Test iPhone")
        let (welcome, _) = try welcome(for: credentials.hello, secret: Data(repeating: 2, count: 32))
        XCTAssertThrowsError(try credentials.deviceKey(from: welcome))
    }

    func testPhoneRejectsAWelcomeWithoutAnExchange() throws {
        let credentials = MobileDialer.pairing(code, device: "phone-1", name: "Test iPhone")
        XCTAssertThrowsError(try credentials.deviceKey(from: MobileWelcome(ok: true, mac: code.service)))
    }

    func testEachPairingDerivesADifferentKey() throws {
        let first = MobileDialer.pairing(code, device: "phone-1", name: "Test iPhone")
        let second = MobileDialer.pairing(code, device: "phone-1", name: "Test iPhone")
        let (_, a) = try welcome(for: first.hello, secret: code.secret)
        let (_, b) = try welcome(for: second.hello, secret: code.secret)
        XCTAssertNotEqual(a.withUnsafeBytes { Data($0) }, b.withUnsafeBytes { Data($0) })
    }
}

extension MobileLinkTests {
    func testClientRoleDialOverTheLANIsServedTheMacToolServer() async throws {
        let readTool = Tool(
            name: "mac_read",
            description: "read",
            inputSchema: .object(properties: [:], additionalProperties: false),
            annotations: .init(readOnlyHint: true)
        ) { _ in "ok" }
        // ServerController narrows the tools for Siri (SiriToolPolicy); here the server it makes is a stand-in.
        await service.setMacToolServerProvider { _ in await MobilePeer.server([readTool], version: "test") }

        let code = try await service.beginPairing()
        let credentials = MobileDialer.pairing(code, device: "phone-client", name: "iPhone")
        let session = try await connectPhone(credentials)
        _ = session

        // The phone dials again as an MCP client and gets the Mac's server for it.
        let clientCreds = MobileDialer.paired(
            device: "phone-client",
            name: "iPhone",
            key: session.deviceKey!,
            role: .client
        )
        let clientSession = try await MobileDialer.connect(to: endpoint, with: clientCreds, timeout: .seconds(3))
        let client = MCP.Client(name: "iPhone", version: "test")
        try await client.connect(transport: clientSession.channel)
        let listed = try await client.listTools()
        XCTAssertEqual(Set(listed.tools.map { $0.name }), ["mac_read"])
        await client.disconnect()
    }

    func testHelloProofBindsToTheMacNonce() {
        let key = SymmetricKey(size: .bits256)
        let nonce = MobileNonce.fresh()
        // LAN credentials carry no exchange key: the proof covers the nonce alone.
        let lan = MobileDialer.paired(device: "dev1", name: "Phone", key: key)
        let bound = lan.hello(boundTo: nonce.data)
        XCTAssertTrue(
            MobileLink.verify(bound.proof, key: key, device: "dev1", purpose: "connect", context: nonce.data)
        )
        XCTAssertFalse(
            MobileLink.verify(bound.proof, key: key, device: "dev1", purpose: "connect", context: Data())
        )
        XCTAssertFalse(
            MobileLink.verify(
                bound.proof,
                key: key,
                device: "dev1",
                purpose: "connect",
                context: MobileNonce.fresh().data
            )
        )
        // A captured revoke hello is useless on any later connection.
        let revoke = MobileDialer.paired(device: "dev1", name: "Phone", key: key, revoke: true)
        let boundRevoke = revoke.hello(boundTo: nonce.data)
        XCTAssertTrue(
            MobileLink.verify(boundRevoke.proof, key: key, device: "dev1", purpose: "revoke", context: nonce.data)
        )
        XCTAssertFalse(
            MobileLink.verify(boundRevoke.proof, key: key, device: "dev1", purpose: "revoke", context: Data())
        )
    }
}
