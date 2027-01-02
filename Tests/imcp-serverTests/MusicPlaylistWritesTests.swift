import AppKit
import Foundation
import MCP
import XCTest

/// These tests send no Apple events to Music, and use a private `UserDefaults` suite.
final class MusicPlaylistWritesTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "MusicPlaylistWritesTests.\(UUID().uuidString)"
        defaults = TestDefaults.suite(named: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    // MARK: - The setting

    func testEveryPlaylistWriteToolIsAWrite() {
        let tools = MusicService.shared.tools
        let names = Set(tools.map(\.name))
        XCTAssertTrue(MusicPlaylistWrites.toolNames.isSubset(of: names))
        XCTAssertEqual(
            MusicPlaylistWrites.toolNames,
            MusicService.shared.writeToolNames.subtracting(["music_control", "music_library_add"])
        )
        // Playlist writes follow the Music service's normal write switch.
        defaults.set(false, forKey: ServiceWrites.settingKey(forService: MusicService.shared.serviceID))
        let listed = Set(MusicService.shared.listedTools(defaults: defaults).map(\.name))
        XCTAssertTrue(listed.isDisjoint(with: MusicPlaylistWrites.toolNames))
        // The read tools stay available whatever the settings say.
        for name in ["music_playlists_list", "music_playlist_tracks", "music_folders_list", "music_library_tracks"] {
            XCTAssertEqual(tools.first { $0.name == name }?.isWrite, false, name)
        }
    }

    // MARK: - Arguments

    func testNamesAreTrimmedAndLimited() throws {
        XCTAssertEqual(try MusicPlaylistWrites.validatedName("  Road trip \n"), "Road trip")
        XCTAssertThrowsError(try MusicPlaylistWrites.validatedName("   "))
        XCTAssertThrowsError(try MusicPlaylistWrites.validatedName("a\u{0}b"))
        XCTAssertThrowsError(try MusicPlaylistWrites.validatedName("a\tb"))
        XCTAssertThrowsError(
            try MusicPlaylistWrites.validatedName(
                String(repeating: "n", count: MusicPlaylistWrites.maximumNameLength + 1)
            )
        )
        XCTAssertNoThrow(
            try MusicPlaylistWrites.validatedName(String(repeating: "n", count: MusicPlaylistWrites.maximumNameLength))
        )
        XCTAssertNoThrow(
            try MusicPlaylistWrites.validatedDescription(
                String(repeating: "d", count: MusicPlaylistWrites.maximumDescriptionLength)
            )
        )
        XCTAssertThrowsError(
            try MusicPlaylistWrites.validatedDescription(
                String(repeating: "d", count: MusicPlaylistWrites.maximumDescriptionLength + 1)
            )
        )
    }

    func testTrackIDsAreUppercasedAndDeduplicated() throws {
        let ids = try MusicPlaylistWrites.validatedTrackIDs(
            from: .array(["0123456789abcdef", "0123456789ABCDEF", "FEDCBA9876543210"])
        )
        XCTAssertEqual(ids, ["0123456789ABCDEF", "FEDCBA9876543210"])
    }

    func testBadTrackIDsAreRefused() {
        let tooMany = Value.array(
            (0 ..< MusicPlaylistWrites.maximumTracks + 1).map { .string(String(format: "%016X", $0)) }
        )
        for value: Value? in [
            nil, .null, .string("0123456789ABCDEF"), .array([]), .array([.int(1)]), .array(["short"]),
            .array(["0123456789ABCDEG"]), .array(["0123456789ABCDEF0"]), .array(["\" & (do shell script \"id\") & \""]),
            tooMany,
        ] {
            XCTAssertThrowsError(try MusicPlaylistWrites.validatedTrackIDs(from: value), "\(String(describing: value))")
        }
        XCTAssertNoThrow(
            try MusicPlaylistWrites.validatedTrackIDs(
                from: .array((0 ..< MusicPlaylistWrites.maximumTracks).map { .string(String(format: "%016X", $0)) })
            )
        )
    }

    // MARK: - Scripts

    /// A playlist name that tries to end its string and run a command stays an argument.
    func testCallerTextReachesTheScriptOnlyAsAnArgument() throws {
        let hostile = "x\" & (do shell script \"id\") & \"\n\\"
        let call = MusicPlaylistScripts.createPlaylist(name: hostile)
        XCTAssertEqual(call.parameters, [.string(hostile), .string(""), .string("")])
        XCTAssertFalse(MusicPlaylistScripts.source.contains("do shell script"))

        let event = call.event()
        let arguments = try XCTUnwrap(event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject)))
        XCTAssertEqual(arguments.atIndex(1)?.stringValue, hostile)

        let ids = ["0123456789ABCDEF", "FEDCBA9876543210"]
        let add = MusicPlaylistScripts.addTracks(playlistID: "AAAAAAAAAAAAAAAA", trackIDs: ids)
        XCTAssertEqual(add.name, "addtracks")
        XCTAssertEqual(add.parameters, [.string("AAAAAAAAAAAAAAAA"), .strings(ids), .strings(["", ""])])
        let list = try XCTUnwrap(add.event().paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.atIndex(2))
        XCTAssertEqual(list.numberOfItems, 2)
        XCTAssertEqual(list.atIndex(2)?.stringValue, "FEDCBA9876543210")
    }

    /// Deleting a playlist and removing from the library each have one handler, and their tools refuse to
    /// run without confirm: true before anything reaches Music.
    func testDeletesHaveTheirOwnHandlersAndNeedConfirmation() async {
        let source = MusicPlaylistScripts.source
        XCTAssertEqual(source.components(separatedBy: "delete thePlaylist").count - 1, 1)
        XCTAssertEqual(source.components(separatedBy: "of library playlist 1 whose persistent ID").count - 1, 2)
        let deletesLibrary = source.components(separatedBy: "on removefromlibrary")[1]
            .components(separatedBy: "end removefromlibrary")[0]
        XCTAssertTrue(deletesLibrary.contains("delete (item 1 of matchingTracks)"))
        // Only removefromlibrary deletes a track found in the library playlist.
        XCTAssertEqual(source.components(separatedBy: "delete (item 1 of matchingTracks)").count - 1, 1)

        let tools = MusicService.shared.tools
        for (name, arguments) in [
            ("music_playlist_delete", ["id": Value.string("0123456789ABCDEF")]),
            ("music_playlist_delete", ["id": .string("0123456789ABCDEF"), "confirm": false]),
            ("music_library_remove", ["trackIDs": .array(["0123456789ABCDEF"])]),
            ("music_library_remove", ["trackIDs": .array(["0123456789ABCDEF"]), "confirm": "true"]),
            ("music_playlist_move", ["ids": .array(["0123456789ABCDEF"])]),
            ("music_playlist_move", ["ids": .array(["0123456789ABCDEF"]), "folderID": "", "confirm": false]),
        ] {
            do {
                _ = try await tools.first { $0.name == name }!.callAsFunction(arguments)
                XCTFail("\(name) ran without confirm: true")
            } catch {
                XCTAssertTrue("\(error)".contains("confirm"), "\(error)")
            }
        }
    }

    /// A confirmed removal takes nothing but a dry run's token, never a selection of its own.
    func testLibraryRemovalNeedsADryRunToken() async {
        let tool = MusicService.shared.tools.first { $0.name == "music_library_remove" }!
        let ids = Value.array(["0123456789ABCDEF"])
        for arguments: [String: Value] in [
            ["trackIDs": ids, "confirm": true],
            ["trackIDs": ids, "confirm": true, "expectedCount": 1],
            ["trackIDs": ids, "confirm": true, "dryRunToken": "made up"],
            ["confirm": true, "dryRunToken": "made up"],
        ] {
            do {
                _ = try await tool.callAsFunction(arguments)
                XCTFail("ran with \(arguments)")
            } catch {
                XCTAssertTrue("\(error)".contains("dryRunToken"), "\(error)")
            }
        }
    }

    /// A create whose answer was lost, asked for again, must not make a second playlist (#116).
    func testARepeatedCreateReturnsTheFirstPlaylist() async throws {
        actor Maker {
            private(set) var count = 0
            func make(after delay: Duration) async throws -> Value {
                count += 1
                let id = "ID\(count)"
                try await Task.sleep(for: delay)
                return ["id": .string(id)]
            }
        }
        let maker = Maker()
        let creations = MusicCreations(patience: .milliseconds(100), defaults: defaults) { _, _, _ in .nothing }
        let request = MusicCreations.Request(kind: "playlist", name: "Mix", folderID: nil)

        // Music is slow to show it: the answer is pending, and the work goes on.
        let first = try await creations.create(request) { try await maker.make(after: .milliseconds(400)) }
        XCTAssertEqual(first.objectValue?["status"], "pending")
        try await Task.sleep(for: .milliseconds(600))
        let second = try await creations.create(request) { try await maker.make(after: .zero) }
        XCTAssertEqual(second.objectValue?["id"], "ID1")
        XCTAssertEqual(second.objectValue?["alreadyCreated"], true)
        var count = await maker.count
        XCTAssertEqual(count, 1)

        // Another place, asking for another, or the first one deleted: each makes one.
        let inFolder = MusicCreations.Request(kind: "playlist", name: "Mix", folderID: "F")
        _ = try await creations.create(inFolder) { try await maker.make(after: .zero) }
        _ = try await creations.create(request, again: true) { try await maker.make(after: .zero) }
        try await Task.sleep(for: .milliseconds(50))
        await creations.forget("ID3")
        let fresh = try await creations.create(request) { try await maker.make(after: .zero) }
        XCTAssertEqual(fresh.objectValue?["id"], "ID4")
        count = await maker.count
        XCTAssertEqual(count, 4)
    }

    /// iMCP restarted after a create whose answer was lost, and the client asks again.
    func testARepeatedCreateAfterARestartFindsTheFirstPlaylist() async throws {
        let request = MusicCreations.Request(kind: "playlist", name: "Mix", folderID: "F")
        let before = MusicCreations(patience: .milliseconds(20), defaults: defaults) { _, _, _ in .nothing }
        _ = try await before.create(request) {
            try await Task.sleep(for: .seconds(60))
            return [:]
        }
        let made: @Sendable () async throws -> Value = {
            XCTFail("A second playlist was made.")
            return [:]
        }
        let unseen = MusicCreations(defaults: defaults) { _, _, _ in .nothing }
        let waiting = try await unseen.create(request, make: made)
        XCTAssertEqual(waiting.objectValue?["status"], "pending")
        let seen = MusicCreations(defaults: defaults) { _, _, _ in .verified("ID1") }
        let found = try await seen.create(request, make: made)
        XCTAssertEqual(found.objectValue?["id"], "ID1")
        XCTAssertEqual(found.objectValue?["alreadyCreated"], true)
        // It never showed up, so it can be made after all.
        let later = try await unseen.create(request, now: Date() + 200) { ["id": "ID2"] }
        XCTAssertEqual(later.objectValue?["id"], "ID2")
    }

    /// The person deleted the first one in Music, which iMCP isn't told about.
    func testACreateAfterTheFirstOneIsGoneMakesAnother() async throws {
        let creations = MusicCreations(
            patience: .seconds(5),
            defaults: defaults,
            find: { _, _, _ in .nothing },
            exists: { _, id in id != "ID1" }
        )
        let request = MusicCreations.Request(kind: "playlist", name: "Mix", folderID: nil)
        _ = try await creations.create(request) { ["id": "ID1"] }
        try await Task.sleep(for: .milliseconds(50))
        let second = try await creations.create(request) { ["id": "ID2"] }
        XCTAssertEqual(second.objectValue?["id"], "ID2")
    }

    func testAFailedCreateCanBeTriedAgain() async throws {
        let creations = MusicCreations(patience: .seconds(5), defaults: defaults) { _, _, _ in .nothing }
        let request = MusicCreations.Request(kind: "folder", name: "Mix", folderID: nil)
        do {
            _ = try await creations.create(request) { throw MusicPlaylistWriteError.failed("no") }
            XCTFail("The failure must reach the caller.")
        } catch {}
        try await Task.sleep(for: .milliseconds(50))
        let value = try await creations.create(request) { ["id": "A"] }
        XCTAssertNil(value.objectValue?["alreadyCreated"])
    }

    /// Apple Music made it, and Music didn't show it in time. The same call must not make a second one.
    func testACreateThatMusicNeverShowedIsNotMadeAgain() async throws {
        actor Shown {
            var id: String?
            func set(_ id: String?) { self.id = id }
        }
        let shown = Shown()
        let creations = MusicCreations(patience: .seconds(5), defaults: defaults) { _, _, _ in
            await shown.id.map { .verified($0) } ?? .nothing
        }
        let request = MusicCreations.Request(kind: "playlist", name: "Mix", folderID: nil)
        let first = try await creations.create(request) { throw MusicPlaylistWriteError.notShownYet("cloud ID p.1") }
        XCTAssertEqual(first.objectValue?["status"], "pending")
        try await Task.sleep(for: .milliseconds(50))
        let again: @Sendable () async throws -> Value = {
            XCTFail("A second playlist was made.")
            return [:]
        }
        // Past the two minutes that one whose fate isn't known gets.
        let later = try await creations.create(request, now: Date() + 300, make: again)
        XCTAssertEqual(later.objectValue?["status"], "pending")
        await shown.set("ID1")
        let found = try await creations.create(request, now: Date() + 300, make: again)
        XCTAssertEqual(found.objectValue?["id"], "ID1")
        // Once it was found and is gone again, the person deleted it.
        await shown.set(nil)
        let fresh = try await creations.create(request, now: Date() + 300) { ["id": "ID2"] }
        XCTAssertEqual(fresh.objectValue?["id"], "ID2")
    }

    /// Another device can make a playlist with the same name, so one that isn't verified is never handed out (#137).
    func testACreateNeverReturnsAPlaylistThatIsNotVerified() async throws {
        actor Asked {
            private(set) var cloudIDs: [String?] = []
            func add(_ id: String?) { cloudIDs.append(id) }
        }
        let asked = Asked()
        let request = MusicCreations.Request(kind: "playlist", name: "Mix", folderID: nil)
        let before = MusicCreations(patience: .milliseconds(20), defaults: defaults) { _, _, _ in .nothing }
        _ = try await before.create(request) {
            await before.confirmed(request, cloudID: "p.new")
            try await Task.sleep(for: .seconds(60))
            return [:]
        }
        // iMCP restarted, and the ID that Apple Music gave is still there to check against.
        let after = MusicCreations(defaults: defaults) { _, _, cloudID in
            await asked.add(cloudID)
            return .unverified
        }
        for delay in [0.0, 300] {
            let answer = try await after.create(request, now: Date() + delay) {
                XCTFail("A second playlist was made.")
                return [:]
            }
            XCTAssertEqual(answer.objectValue?["status"], "pending")
            XCTAssertNil(answer.objectValue?["id"])
        }
        let cloudIDs = await asked.cloudIDs
        XCTAssertEqual(cloudIDs, ["p.new", "p.new"])
    }

    /// The answer was lost, so it may have been made: look for it first, and make it only once it had time to show.
    func testACreateWithoutAnAnswerIsLookedForFirst() async throws {
        let creations = MusicCreations(patience: .seconds(5), defaults: defaults) { _, _, _ in .nothing }
        let request = MusicCreations.Request(kind: "playlist", name: "Mix", folderID: nil)
        do {
            _ = try await creations.create(request) { throw MusicPlaylistWriteError.unconfirmed("timed out") }
            XCTFail("The failure must reach the caller.")
        } catch {}
        try await Task.sleep(for: .milliseconds(50))
        let soon = try await creations.create(request) {
            XCTFail("A second playlist was made.")
            return [:]
        }
        XCTAssertEqual(soon.objectValue?["status"], "pending")
        // It can be made again later, so the note doesn't promise otherwise.
        let note = try XCTUnwrap(soon.objectValue?["note"]?.stringValue)
        XCTAssertTrue(note.contains("music_playlists_list"), note)
        XCTAssertFalse(note.contains("won't make a second one"), note)
        let later = try await creations.create(request, now: Date() + 200) { ["id": "ID2"] }
        XCTAssertEqual(later.objectValue?["id"], "ID2")
    }

    func testADryRunTokenWorksOnceAndExpires() async {
        let tokens = MusicLibraryRemoval.Tokens()
        let listed = MusicLibraryRemoval.Listed(trackIDs: ["A", "B"], onlyInPlaylists: true)
        let now = Date()
        let token = await tokens.issue(listed, now: now)
        let taken = await tokens.take(token, now: now)
        XCTAssertEqual(taken, listed)
        let again = await tokens.take(token, now: now)
        XCTAssertNil(again)
        let old = await tokens.issue(listed, now: now)
        let late = await tokens.take(old, now: now + Double(MusicLibraryRemoval.Tokens.lifetimeMinutes * 60))
        XCTAssertNil(late)
    }

    func testTheScriptCompilesWhereMusicIsInstalled() throws {
        guard NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Music") != nil else {
            throw XCTSkip("Music isn't installed")
        }
        var errorInfo: NSDictionary?
        let script = try XCTUnwrap(NSAppleScript(source: MusicPlaylistScripts.source))
        XCTAssertTrue(script.compileAndReturnError(&errorInfo), String(describing: errorInfo))
    }

    // MARK: - Results

    func testAnswersAreShapedIntoValues() throws {
        func list(_ items: [NSAppleEventDescriptor]) -> NSAppleEventDescriptor {
            let list = NSAppleEventDescriptor.list()
            for (index, item) in items.enumerated() { list.insert(item, at: index + 1) }
            return list
        }
        func text(_ string: String) -> NSAppleEventDescriptor { NSAppleEventDescriptor(string: string) }

        let answer = list([
            text("Road trip"), NSAppleEventDescriptor(int32: 3), NSAppleEventDescriptor(int32: 4),
            list([text("0123456789ABCDEF")]), list([text("FEDCBA9876543210")]),
        ])
        XCTAssertEqual(
            try MusicPlaylistResults.changed(from: answer, playlistID: "AAAAAAAAAAAAAAAA", changedKey: "added"),
            [
                "id": "AAAAAAAAAAAAAAAA", "name": "Road trip", "trackCountBefore": 3, "trackCountAfter": 4,
                "trackCount": 4, "added": ["0123456789ABCDEF"], "notFound": ["FEDCBA9876543210"],
            ]
        )
        XCTAssertThrowsError(try MusicPlaylistResults.changed(from: list([]), playlistID: "A", changedKey: "added"))
    }

    func testCatalogIDsAreNumericSongIDsWithoutRepeats() throws {
        XCTAssertEqual(try MusicPlaylistWrites.validatedCatalogIDs(from: nil), [])
        XCTAssertEqual(
            try MusicPlaylistWrites.validatedCatalogIDs(from: ["1440857781", " 1440857781", "310730204"]),
            ["1440857781", "310730204"]
        )
        for bad: Value in [["pl.u-abc"], ["i.B0xyz"], [""], [12], "1440857781", ["12a"]] {
            XCTAssertThrowsError(try MusicPlaylistWrites.validatedCatalogIDs(from: bad), "\(bad)")
        }
    }

    func testAnAdditionNeedsTrackOrCatalogIDsAndCapsThemTogether() throws {
        let track = "0123456789ABCDEF"
        XCTAssertThrowsError(try MusicPlaylistWrites.validatedAddition(trackIDs: nil, catalogIDs: nil))
        XCTAssertThrowsError(try MusicPlaylistWrites.validatedAddition(trackIDs: [], catalogIDs: nil))
        let catalogOnly = try MusicPlaylistWrites.validatedAddition(trackIDs: nil, catalogIDs: ["1440857781"])
        XCTAssertEqual(catalogOnly.tracks, [])
        XCTAssertEqual(catalogOnly.catalog, ["1440857781"])
        let both = try MusicPlaylistWrites.validatedAddition(trackIDs: [.string(track)], catalogIDs: ["1"])
        XCTAssertEqual(both.tracks, [track])
        // A catalog ID in trackIDs is still a catalog song.
        let mixed = try MusicPlaylistWrites.validatedAddition(
            trackIDs: [.string(track), "1451077338"],
            catalogIDs: nil
        )
        XCTAssertEqual(mixed.tracks, [track])
        XCTAssertEqual(mixed.catalog, ["1451077338"])
        let many: Value = .array((1 ... MusicPlaylistWrites.maximumTracks).map { .string(String($0)) })
        XCTAssertThrowsError(try MusicPlaylistWrites.validatedAddition(trackIDs: [.string(track)], catalogIDs: many))
    }

    /// New playlist entries go to the songs sent by exact catalog ID; one that Music shows under another ID
    /// is matched by order only at the end.
    func testNewEntriesAreMatchedByExactCatalogID() {
        XCTAssertEqual(MusicCatalogAdd.newEntries(before: ["A", "B"], after: ["A", "B", "C", "D"]), ["C", "D"])
        XCTAssertEqual(MusicCatalogAdd.newEntries(before: ["A", "B"], after: ["B", "C", "A"]), ["C"])
        let catalogIDs = ["C": "300", "D": "999", "E": "100"]
        var songs = ["100", "200", "300"].map { MusicCatalogAdd.Song(catalogID: $0) }
        // A live version in the playlist with the same title doesn't count: only catalog 100 is song 1.
        MusicCatalogAdd.assign(&songs, entries: ["C", "D", "E"], catalogID: { catalogIDs[$0] }, final: false)
        XCTAssertEqual(songs.map(\.trackID), ["E", nil, "C"])
        XCTAssertTrue(songs[1].isAwaited)
        MusicCatalogAdd.assign(&songs, entries: ["C", "D", "E"], catalogID: { catalogIDs[$0] }, final: true)
        XCTAssertEqual(songs[1].trackID, "D")
        XCTAssertEqual(songs[1].shownCatalogID, "999")

        var changed = MusicCatalogAdd.Song(catalogID: "1", trackID: "T", inLibraryBefore: false, inLibrary: true)
        changed.addedToPlaylist = true
        XCTAssertEqual(changed.value(finished: true).objectValue?["libraryChanged"], true)
        let kept = MusicCatalogAdd.Song(catalogID: "1", trackID: "T", inLibraryBefore: false, inLibrary: false)
        XCTAssertNil(kept.value(finished: true).objectValue?["libraryChanged"])
        XCTAssertEqual(kept.value(finished: true).objectValue?["status"], "added")
    }

    func testOrdersBecomePositions() throws {
        XCTAssertEqual(
            try MusicPlaylistOrder.positions(current: ["A", "B", "A", "C"], wanted: ["C", "A", "B", "A"]),
            [4, 1, 2, 3]
        )
        XCTAssertThrowsError(try MusicPlaylistOrder.positions(current: ["A", "B"], wanted: ["A", "A"]))
        XCTAssertThrowsError(try MusicPlaylistOrder.positions(current: ["A", "B"], wanted: ["A"]))

        func track(_ id: String, _ name: String, catalog: String?, days: Double) -> MusicLibrarySnapshot.Track {
            .init(
                id: id,
                name: name,
                artist: "",
                album: "",
                genre: "",
                dateAdded: Date(timeIntervalSince1970: days * 86400),
                catalogID: catalog,
                contentRating: nil,
                inLibrary: true,
                duration: nil
            )
        }
        let tracks = [
            "A": track("A", "beta", catalog: "1", days: 3), "B": track("B", "Alpha", catalog: "2", days: 1),
            "C": track("C", "gamma", catalog: "1", days: 2),
        ]
        XCTAssertEqual(
            MusicPlaylistOrder.sorted(current: ["A", "B", "C"], by: .name, descending: false, tracks: tracks),
            [2, 1, 3]
        )
        XCTAssertEqual(
            MusicPlaylistOrder.sorted(current: ["A", "B", "C"], by: .dateAdded, descending: true, tracks: tracks),
            [1, 3, 2]
        )
        XCTAssertEqual(
            MusicPlaylistOrder.duplicatePositions(
                current: ["A", "B", "A", "C"],
                sameCatalogSong: false,
                tracks: tracks
            ),
            [3]
        )
        XCTAssertEqual(
            MusicPlaylistOrder.duplicatePositions(
                current: ["A", "B", "A", "C"],
                sameCatalogSong: true,
                tracks: tracks
            ),
            [3, 4]
        )
    }

    func testRebuildAndDeleteCallsCarryPositions() {
        XCTAssertEqual(
            MusicPlaylistScripts.rebuild(playlistID: "A", fromPosition: 2, positions: [5, 3, 4], expected: ["X", "Y"])
                .parameters,
            [.string("A"), .string("2"), .strings(["5", "3", "4"]), .strings(["X", "Y"])]
        )
        // Highest first, so each delete leaves the rest where they were. The order the positions came from goes
        // with them, so the script refuses a playlist that changed in between.
        XCTAssertEqual(
            MusicPlaylistScripts.deletePositions(playlistID: "A", positions: [2, 9, 4], expected: ["X"]).parameters,
            [.string("A"), .strings(["9", "4", "2"]), .strings(["X"])]
        )
    }

    /// A removal by date takes only songs some playlist holds unless asked otherwise, and the dry run and the
    /// removal choose the same songs.
    func testLibraryRemovalSelection() throws {
        func track(
            _ id: String,
            day: Double,
            inLibrary: Bool = true,
            mediaKind: MusicLibrarySnapshot.Track.MediaKind = .song
        ) -> MusicLibrarySnapshot.Track {
            .init(
                id: id,
                name: id,
                artist: "",
                album: "",
                genre: "",
                dateAdded: Date(timeIntervalSince1970: day * 86400),
                catalogID: nil,
                contentRating: nil,
                inLibrary: inLibrary,
                mediaKind: mediaKind,
                duration: nil
            )
        }
        // V is a music video, which a removal by date leaves alone.
        let tracks = [
            "A": track("A", day: 10), "B": track("B", day: 11), "C": track("C", day: 12),
            "D": track("D", day: 12, inLibrary: false), "V": track("V", day: 12, mediaKind: .musicVideo),
        ]
        let snapshot = MusicLibrarySnapshot(
            tracks: tracks,
            playlists: [
                .init(
                    id: "P",
                    name: "Station",
                    kind: "user",
                    parentID: nil,
                    trackIDs: ["B", "D", "V"],
                    dateAdded: nil,
                    globalID: nil
                ),
                .init(
                    id: "S",
                    name: "All Music",
                    kind: "smart",
                    parentID: nil,
                    trackIDs: ["A", "C"],
                    dateAdded: nil,
                    globalID: nil
                ),
            ]
        )
        let since = Date(timeIntervalSince1970: 10.5 * 86400)
        let byDate = MusicLibraryRemoval.plan(
            try .init(trackIDs: nil, addedAfter: since, addedBefore: nil, onlyInPlaylists: nil),
            in: snapshot
        )
        XCTAssertEqual(byDate.remove.map(\.id), ["B"])
        // C is only in a smart playlist, so it counts as the user's own add and stays.
        XCTAssertEqual(byDate.keptOnNoPlaylist.map(\.id), ["C"])
        let everything = MusicLibraryRemoval.plan(
            try .init(trackIDs: nil, addedAfter: since, addedBefore: nil, onlyInPlaylists: false),
            in: snapshot
        )
        XCTAssertEqual(everything.remove.map(\.id), ["C", "B"])
        let byID = MusicLibraryRemoval.plan(
            try .init(trackIDs: ["A", "D", "Z"], addedAfter: nil, addedBefore: nil, onlyInPlaylists: nil),
            in: snapshot
        )
        XCTAssertEqual(byID.remove.map(\.id), ["A"])
        XCTAssertEqual(byID.notInLibrary, ["D", "Z"])
        XCTAssertThrowsError(
            try MusicLibraryRemoval.Selection(trackIDs: nil, addedAfter: nil, addedBefore: nil, onlyInPlaylists: nil)
        )
    }

    /// The songs that a dry run lists are the ones its token removes, whatever else the library gains, and any of
    /// them that changed stops the removal (#100).
    func testARemovalIsRefusedWhenAListedSongChanged() async throws {
        func snapshot(
            library: Set<String>,
            playlistOnly: Set<String> = [],
            playlist: [String]
        ) -> MusicLibrarySnapshot {
            var tracks: [String: MusicLibrarySnapshot.Track] = [:]
            for id in library.union(playlistOnly) {
                tracks[id] = .init(
                    id: id,
                    name: id,
                    artist: "",
                    album: "",
                    genre: "",
                    dateAdded: Date(timeIntervalSince1970: 86400),
                    catalogID: nil,
                    contentRating: nil,
                    inLibrary: library.contains(id)
                )
            }
            return MusicLibrarySnapshot(
                tracks: tracks,
                playlists: [
                    .init(
                        id: "P",
                        name: "Station",
                        kind: "user",
                        parentID: nil,
                        trackIDs: playlist,
                        dateAdded: nil,
                        globalID: nil
                    )
                ]
            )
        }
        func listed(onlyInPlaylists: Bool) async throws -> MusicLibraryRemoval.Listed {
            let selection = try MusicLibraryRemoval.Selection(
                trackIDs: nil,
                addedAfter: Date(timeIntervalSince1970: 0),
                addedBefore: nil,
                onlyInPlaylists: onlyInPlaylists
            )
            let plan = MusicLibraryRemoval.plan(selection, in: snapshot(library: ["A", "B"], playlist: ["A", "B"]))
            let tokens = MusicLibraryRemoval.Tokens()
            let token = await tokens.issue(
                .init(trackIDs: plan.remove.map(\.id), onlyInPlaylists: selection.onlyInPlaylists)
            )
            let taken = await tokens.take(token)
            return try XCTUnwrap(taken)
        }
        let fromPlaylists = try await listed(onlyInPlaylists: true)
        let fromAnywhere = try await listed(onlyInPlaylists: false)
        for listed in [fromPlaylists, fromAnywhere] {
            XCTAssertEqual(Set(listed.trackIDs), ["A", "B"])
            // Nothing changed.
            XCTAssertEqual(
                MusicLibraryRemoval.changed(listed, in: snapshot(library: ["A", "B"], playlist: ["A", "B"])),
                []
            )
            // C matches the same dates, but it was never listed, so it neither goes nor stops the others.
            XCTAssertEqual(
                MusicLibraryRemoval.changed(
                    listed,
                    in: snapshot(library: ["A", "B", "C"], playlist: ["A", "B", "C"])
                ),
                []
            )
            // C took B's place, so the count is the same and the songs aren't.
            XCTAssertEqual(
                MusicLibraryRemoval.changed(listed, in: snapshot(library: ["A", "C"], playlist: ["A", "C"])),
                ["B"]
            )
            // B left the library and is only in its playlist now.
            XCTAssertEqual(
                MusicLibraryRemoval.changed(
                    listed,
                    in: snapshot(library: ["A"], playlistOnly: ["B"], playlist: ["A", "B"])
                ),
                ["B"]
            )
        }
        // B left its last playlist, which matters only when the dry run kept songs that are on none.
        let loose = snapshot(library: ["A", "B"], playlist: ["A"])
        XCTAssertEqual(MusicLibraryRemoval.changed(fromPlaylists, in: loose), ["B"])
        XCTAssertEqual(MusicLibraryRemoval.changed(fromAnywhere, in: loose), [])
    }

    func testACloudPlaylistNeedsItsGlobalIDOrItsNameAndACloseDate() throws {
        let json = """
            {"data":[{"id":"p.1","attributes":{"name":"Mix","canEdit":true,"dateAdded":"2026-12-01T10:00:00Z","playParams":{"globalId":"pl.u-x"}}},
            {"id":"p.2","attributes":{"name":"Mix","canEdit":true,"dateAdded":"2026-12-12T10:00:00Z"}},
            {"id":"p.3","attributes":{"name":"Solo","canEdit":true,"dateAdded":"2026-12-12T10:00:00Z"}},
            {"id":"p.4","attributes":{"name":"Undated","canEdit":true}}],"next":"/v1/me/library/playlists?offset=100"}
            """
        let page = try MusicCloudLibrary.parsePlaylists(Data(json.utf8))
        XCTAssertEqual(page.playlists.map(\.id), ["p.1", "p.2", "p.3", "p.4"])
        XCTAssertEqual(page.next, "/v1/me/library/playlists?offset=100")
        XCTAssertThrowsError(try MusicCloudLibrary.parsePlaylists(Data(#"{"errors":[]}"#.utf8)))
        func local(_ name: String, global: String? = nil, added: String? = nil, id: String = "X")
            -> MusicLibrarySnapshot.Playlist
        {
            .init(
                id: id,
                name: name,
                kind: "user",
                parentID: nil,
                trackIDs: [],
                dateAdded: added.flatMap { ISO8601DateFormatter().date(from: $0) },
                globalID: global
            )
        }
        func match(
            _ playlist: MusicLibrarySnapshot.Playlist,
            in candidates: [MusicCloudLibrary.CloudPlaylist]? = nil,
            beside others: MusicLibrarySnapshot.Playlist...
        ) -> String? {
            MusicCloudLibrary.match(playlist, in: candidates ?? page.playlists, beside: [playlist] + others)?.id
        }
        XCTAssertEqual(match(local("Other", global: "pl.u-x")), "p.1")
        XCTAssertEqual(match(local("Mix", added: "2026-12-12T10:01:00Z")), "p.2")
        XCTAssertEqual(match(local("Solo", added: "2026-12-12T10:01:00Z")), "p.3")
        // A name that only one has isn't enough, with no date, another date, or no date in Apple Music (#137).
        XCTAssertNil(match(local("Solo")))
        XCTAssertNil(match(local("Solo", added: "2026-06-01T00:00:00Z")))
        XCTAssertNil(match(local("Undated", added: "2026-12-12T10:01:00Z")))

        // Two close dates settle nothing, however close one is.
        func cloud(_ id: String, _ date: String?, global: String? = nil) -> MusicCloudLibrary.CloudPlaylist {
            .init(
                id: id,
                name: "Mix",
                dateAdded: date.flatMap { ISO8601DateFormatter().date(from: $0) },
                canEdit: true,
                globalID: global
            )
        }
        let new = local("Mix", global: "pl.u-new", added: "2026-12-12T10:00:00Z")
        let right = cloud("p.right", "2026-12-12T10:00:00Z")
        XCTAssertEqual(match(new, in: [right]), "p.right")
        XCTAssertNil(match(new, in: [right, cloud("p.near", "2026-12-12T10:05:00Z")]))
        XCTAssertNil(match(new, in: [right, cloud("p.undated", nil)]))
        // One with another global ID is another playlist.
        XCTAssertEqual(match(new, in: [right, cloud("p.other", "2026-12-12T10:05:00Z", global: "pl.u-y")]), "p.right")

        // Another playlist here can be the one that Apple Music lists, unless its date rules it out.
        XCTAssertNil(match(new, in: [right], beside: local("Mix", added: "2026-12-12T10:04:00Z", id: "Y")))
        XCTAssertNil(match(new, in: [right], beside: local("Mix", id: "Y")))
        XCTAssertEqual(
            match(new, in: [right], beside: local("Mix", added: "2026-12-01T10:00:00Z", id: "Y")),
            "p.right"
        )

        // A pair that is already known leaves only the other.
        let second = local("Mix", added: "2026-12-12T10:04:00Z", id: "Y")
        let rest = MusicCloudLibrary.unknown(
            for: "X",
            [right, cloud("p.near", "2026-12-12T10:05:00Z")],
            [new, second],
            known: ["Y": "p.near"]
        )
        XCTAssertEqual(MusicCloudLibrary.match(new, in: rest.candidates, beside: rest.locals)?.id, "p.right")
    }

    /// A folder that is skipped can hold the right playlist, so the wrong one would look like the only match (#137).
    func testAFolderThatCannotBeReadStopsTheSearch() async throws {
        struct Unreadable: Error {}
        let folder = #"{"id":"p.folder","type":"library-playlist-folders","attributes":{"name":"F"}}"#
        func playlist(_ id: String) -> String {
            #"{"id":"\#(id)","type":"library-playlists","attributes":{"name":"Mix"}}"#
        }
        func load(failing: Bool) -> MusicCloudLibrary.Load {
            { request in
                let path = request.url?.path ?? ""
                if path.hasSuffix("/p.folder/children") {
                    if failing { throw Unreadable() }
                    return Data("{\"data\":[\(playlist("p.2"))]}".utf8)
                }
                if path.hasSuffix("/p.playlistsroot/children") { return Data("{\"data\":[\(folder)]}".utf8) }
                if path.hasSuffix("/playlists/p.new") { return Data("{\"data\":[\(playlist("p.new"))]}".utf8) }
                return Data("{\"data\":[\(playlist("p.1"))]}".utf8)
            }
        }
        let all = try await MusicCloudLibrary.allPlaylists(
            including: "p.new",
            hasFolders: true,
            load: load(failing: false)
        )
        XCTAssertEqual(all.map(\.id), ["p.1", "p.2", "p.new"])
        do {
            _ = try await MusicCloudLibrary.allPlaylists(hasFolders: true, load: load(failing: true))
            XCTFail("An incomplete list must not be searched.")
        } catch is Unreadable {}
    }

    /// #84: a script edit waits for songs still on their way, and songs sent after an edit wait for iCloud.
    func testScriptEditsAndAppleMusicAddsToOnePlaylistWaitForEachOther() async {
        var ledger = MusicCatalogAdd.InFlight()
        let start = Date()
        let playlist = "0123456789ABCDEF"
        ledger.sent(playlistID: playlist, catalogID: "1", countBefore: 0, jobID: "a", now: start)
        ledger.sent(playlistID: playlist, catalogID: "2", countBefore: 0, jobID: "a", now: start)
        ledger.sent(playlistID: "FEDCBA9876543210", catalogID: "1", countBefore: 0, jobID: "b", now: start)
        XCTAssertEqual(ledger.pendingCount(playlistID: playlist, now: start + 10), 2)
        ledger.arrived(playlistID: playlist, catalogID: "1")
        XCTAssertEqual(ledger.pendingCount(playlistID: playlist, now: start + 10), 1)
        XCTAssertEqual(
            ledger.pendingCount(playlistID: playlist, now: start + MusicCatalogAdd.InFlight.lifetime + 1),
            0
        )

        let edits = MusicCatalogAdd.PlaylistEdits()
        await edits.edited(playlist, at: start)
        let recent = await edits.recentEdit(playlist, now: start + 60)
        XCTAssertEqual(recent, start)
        let settled = await edits.recentEdit(playlist, now: start + MusicCatalogAdd.PlaylistEdits.settle + 1)
        XCTAssertNil(settled)
        await edits.edited(playlist, at: Date())
        await edits.synced(playlist)
        let afterSync = await edits.recentEdit(playlist)
        XCTAssertNil(afterSync)
    }

    func testASongStillOnItsWayIsNotSentAgain() {
        var ledger = MusicCatalogAdd.InFlight()
        let start = Date()
        let (playlist, song) = ("0123456789ABCDEF", "1440636694")
        XCTAssertNil(ledger.pending(playlistID: playlist, catalogID: song, countNow: 0, now: start))

        ledger.sent(playlistID: playlist, catalogID: song, countBefore: 0, jobID: "abcd1234", now: start)
        // A retry before Music shows the song finds the first send.
        XCTAssertEqual(
            ledger.pending(playlistID: playlist, catalogID: song, countNow: 0, now: start + 30)?.jobID,
            "abcd1234"
        )
        // Another playlist, or another song, is sent as usual.
        XCTAssertNil(ledger.pending(playlistID: "FEDCBA9876543210", catalogID: song, countNow: 0, now: start + 30))
        XCTAssertNil(ledger.pending(playlistID: playlist, catalogID: "1", countNow: 0, now: start + 30))
        // Once the playlist has one more copy, the song arrived, and a new add is a real second copy.
        XCTAssertNil(ledger.pending(playlistID: playlist, catalogID: song, countNow: 1, now: start + 60))
        XCTAssertNil(ledger.pending(playlistID: playlist, catalogID: song, countNow: 0, now: start + 61))

        // A send that never shows up is retried after its lifetime.
        ledger.sent(playlistID: playlist, catalogID: song, countBefore: 1, jobID: "ef567890", now: start)
        XCTAssertNotNil(ledger.pending(playlistID: playlist, catalogID: song, countNow: 1, now: start + 599))
        XCTAssertNil(
            ledger.pending(
                playlistID: playlist,
                catalogID: song,
                countNow: 1,
                now: start + MusicCatalogAdd.InFlight.lifetime + 1
            )
        )

        // A song the job matched, possibly under an equivalent catalog ID, is forgotten at once.
        ledger.sent(playlistID: playlist, catalogID: song, countBefore: 0, jobID: "11112222", now: start)
        ledger.arrived(playlistID: playlist, catalogID: song)
        XCTAssertNil(ledger.pending(playlistID: playlist, catalogID: song, countNow: 0, now: start + 1))

        let value = MusicCatalogAdd.InFlight.value(
            catalogID: song,
            entry: .init(jobID: "abcd1234", countBefore: 0, sentAt: start)
        )
        XCTAssertEqual(value.objectValue?["status"], "pending")
        XCTAssertEqual(value.objectValue?["notSentAgain"], true)
        XCTAssertEqual(value.objectValue?["jobID"], "abcd1234")
    }

    /// Two adds of the same songs at the same moment: one sends them, and the other hears which job does.
    func testTwoAddsAtOnceSendASongOnce() async {
        let songs = MusicCatalogAdd.InFlightSongs()
        let ids = ["1", "2", "3"]
        let results = await withTaskGroup(of: (job: String, send: [String], waiting: [String: String]).self) { group in
            for job in ["a", "b"] {
                group.addTask {
                    let split = await songs.reserve(ids, playlistID: "P", counts: [:], jobID: job)
                    let waiting = split.waiting.map { ($0.0, $0.1.jobID) }
                    return (job, split.send, Dictionary(uniqueKeysWithValues: waiting))
                }
            }
            return await group.reduce(into: []) { $0.append($1) }
        }
        let sender = results.first { !$0.send.isEmpty }
        let other = results.first { $0.send.isEmpty }
        XCTAssertEqual(sender?.send, ids)
        XCTAssertEqual(sender?.waiting, [:])
        XCTAssertEqual(other?.waiting, ["1": sender?.job, "2": sender?.job, "3": sender?.job].compactMapValues { $0 })
    }

    /// A job's answer lists no song on its way, which used to end the replacement with an error (#102).
    func testAReplacementWaitsForASongThatARunningJobAdds() throws {
        let job = MusicCatalogAdd.Job(
            id: "abcd1234",
            playlistID: "P",
            songs: [.init(catalogID: "111")],
            startedAt: Date()
        )
        let waiting = try MusicCatalogAdd.replacement("111", in: job.value())
        XCTAssertNil(waiting.song["trackID"])
        XCTAssertEqual(waiting.song["status"], "pending")
        XCTAssertEqual(waiting.jobID, "abcd1234")

        let added = try MusicCatalogAdd.replacement("111", in: ["catalog": [["catalogID": "111", "trackID": "T"]]])
        XCTAssertEqual(added.song["trackID"], "T")
        XCTAssertNil(added.jobID)

        XCTAssertThrowsError(
            try MusicCatalogAdd.replacement("111", in: ["catalog": [["catalogID": "111", "error": "No such song"]]])
        )
        XCTAssertThrowsError(try MusicCatalogAdd.replacement("111", in: ["added": []]))
    }

    /// The user's own playlist can be listed beside a shared copy with the same global ID or name (#109).
    func testAnEditableCloudCopyIsPreferred() {
        func cloud(_ id: String, _ name: String, _ canEdit: Bool, _ global: String? = nil)
            -> MusicCloudLibrary.CloudPlaylist
        {
            .init(id: id, name: name, dateAdded: nil, canEdit: canEdit, globalID: global)
        }
        func local(_ global: String?) -> MusicLibrarySnapshot.Playlist {
            .init(id: "X", name: "Beats", kind: "user", parentID: nil, trackIDs: [], dateAdded: nil, globalID: global)
        }
        let shared = cloud("p.shared", "Beats", false, "pl.u-x")
        let own = cloud("p.own", "Beats", true, "pl.u-x")
        func match(_ global: String?, in candidates: [MusicCloudLibrary.CloudPlaylist]) -> String? {
            MusicCloudLibrary.match(local(global), in: candidates, beside: [local(global)])?.id
        }
        XCTAssertEqual(match("pl.u-x", in: [shared, own]), "p.own")
        XCTAssertEqual(match("pl.u-x", in: [shared]), "p.shared")
        XCTAssertNil(match("pl.u-x", in: [own, cloud("p.own2", "Beats", true, "pl.u-x")]))
        // An editable one doesn't win over the right one by its name alone.
        XCTAssertNil(match(nil, in: [shared, own]))
    }

    func testFoldersAreCreatedAndMatchedInTheCloud() throws {
        let body = try JSONSerialization.jsonObject(
            with: MusicCloudLibrary.creationBody(name: "Mix", description: "D", parent: "p.folder")
        )
        let expected: [String: Any] = [
            "attributes": ["name": "Mix", "description": "D"],
            "relationships": ["parent": ["data": [["id": "p.folder", "type": "library-playlist-folders"]]]],
        ]
        XCTAssertEqual(body as? NSDictionary, expected as NSDictionary)
        let top = try JSONSerialization.jsonObject(with: MusicCloudLibrary.creationBody(name: "Mix", parent: nil))
        XCTAssertEqual(top as? NSDictionary, ["attributes": ["name": "Mix"]] as NSDictionary)

        let page = Data(
            """
            {"data":[{"id":"p.1","type":"library-playlist-folders","attributes":{"name":"For Kaya","dateAdded":"2026-12-16T15:23:36Z"}},
            {"id":"p.2","type":"library-playlist-folders","attributes":{"name":"For Kaya","dateAdded":"2025-01-01T00:00:00Z"}},
            {"id":"p.3","type":"library-playlists","attributes":{"name":"For Kaya"}}]}
            """.utf8
        )
        let folders = MusicCloudLibrary.parseFolders(page)
        XCTAssertEqual(folders.map(\.id), ["p.1", "p.2"])
        let local = MusicLibrarySnapshot.Playlist(
            id: "X",
            name: "For Kaya",
            kind: "folder",
            parentID: nil,
            trackIDs: [],
            dateAdded: ISO8601DateFormatter().date(from: "2026-12-16T15:24:00Z"),
            globalID: nil
        )
        XCTAssertEqual(MusicCloudLibrary.match(local, in: folders, beside: [local])?.id, "p.1")
        // A folder that Apple Music doesn't have must not pass for another of the same name.
        XCTAssertNil(MusicCloudLibrary.match(local, in: [folders[1]], beside: [local]))
    }

    func testAnEditAfterAPauseWakesICloudFirst() async {
        let edits = MusicCloudEdits()
        let start = ContinuousClock.now
        let first = await edits.mayHaveLostConnection(now: start)
        XCTAssertTrue(first)
        await edits.edited(at: start)
        let soon = await edits.mayHaveLostConnection(now: start + .seconds(30))
        XCTAssertFalse(soon)
        let later = await edits.mayHaveLostConnection(now: start + .seconds(120))
        XCTAssertTrue(later)

        XCTAssertEqual(MusicPlaylistScripts.wakeTarget(of: MusicPlaylistScripts.deletePlaylist(playlistID: "A")), "A")
        XCTAssertEqual(
            MusicPlaylistScripts.wakeTarget(of: MusicPlaylistScripts.moveIntoFolder(playlistID: "A", folderID: "B")),
            "A"
        )
        XCTAssertNil(MusicPlaylistScripts.wakeTarget(of: MusicPlaylistScripts.trackIDs(playlistID: "A")))
        // Waking iCloud edits the playlist's description, which an add of only catalog songs has no need for.
        XCTAssertEqual(
            MusicPlaylistScripts.wakeTarget(of: MusicPlaylistScripts.addTracks(playlistID: "A", trackIDs: ["T"])),
            "A"
        )
        XCTAssertNil(
            MusicPlaylistScripts.wakeTarget(of: MusicPlaylistScripts.addTracks(playlistID: "A", trackIDs: []))
        )
        XCTAssertNil(
            MusicPlaylistScripts.wakeTarget(of: MusicPlaylistScripts.createPlaylist(name: "A", description: ""))
        )
    }

    /// A song the playlist has, which Music didn't add again, is reported instead of staying pending (#108).
    func testASongAlreadyInThePlaylistIsNotPending() throws {
        var song = MusicCatalogAdd.Song(catalogID: "111")
        song.alreadyInPlaylist = true
        XCTAssertFalse(song.isAwaited)
        XCTAssertEqual(song.value(finished: true).objectValue?["status"], "alreadyInPlaylist")
        let job = MusicCatalogAdd.Job(id: "abcd1234", playlistID: "P", songs: [song], startedAt: Date()).value()
        XCTAssertEqual(job.objectValue?["pending"], 0)
        XCTAssertEqual(job.objectValue?["alreadyInPlaylist"], 1)
        XCTAssertThrowsError(try MusicCatalogAdd.replacement("111", in: job))
    }

    func testAReplacementMovesOnlyWhenItsSongIsTheOneNewEntry() {
        let before = ["A", "B", "C"]
        XCTAssertTrue(MusicService.newEntryArrived(before: before, after: ["A", "B", "C", "N"]))
        XCTAssertFalse(MusicService.newEntryArrived(before: before, after: before))
        XCTAssertFalse(MusicService.newEntryArrived(before: before, after: ["A", "B", "C", "N", "M"]))
        XCTAssertFalse(MusicService.newEntryArrived(before: before, after: ["A", "C", "B", "N"]))
    }

    func testAJobReportsItsCountsAndOnlyTheSongsStillOutstanding() async throws {
        let jobs = MusicCatalogAdd.Jobs()
        let job = await jobs.start(
            playlistID: "0123456789ABCDEF",
            songs: ["1", "2", "3"].map { MusicCatalogAdd.Song(catalogID: $0) }
        )
        await jobs.update(job.id) { job in
            job.songs[0].trackID = "T1"
            job.songs[0].addedToPlaylist = true
            job.songs[1].error = "No song in the Apple Music catalog has this ID."
        }
        let found = await jobs.job(job.id.uppercased())
        let running = try XCTUnwrap(found?.value().objectValue)
        XCTAssertEqual(running["status"], "running")
        XCTAssertEqual(running["total"], 3)
        XCTAssertEqual(running["addedToPlaylist"], 1)
        XCTAssertEqual(running["failed"], 1)
        XCTAssertEqual(running["pending"], 1)
        // While it runs only the failed song is listed; at the end the one Music never showed is too.
        XCTAssertEqual(running["catalog"]?.arrayValue?.count, 1)
        await jobs.update(job.id) { $0.isFinished = true }
        let done = await jobs.job(job.id)
        XCTAssertEqual(done?.value().objectValue?["status"], "finished")
        XCTAssertEqual(done?.value().objectValue?["catalog"]?.arrayValue?.count, 2)
        let missing = await jobs.job("nope")
        XCTAssertNil(missing)
    }

    // MARK: - Review fixes in mattt/iMCP#440

    /// Music can show another new track while the song is on its way; it must not take the old track's place.
    func testAReplacementRefusesATrackMatchedOnlyByItsPlace() throws {
        for shown in ["999", nil] {
            var songs = [MusicCatalogAdd.Song(catalogID: "111")]
            MusicCatalogAdd.assign(&songs, entries: ["T"], catalogID: { _ in shown }, final: true)
            XCTAssertEqual(songs[0].trackID, "T")
            let answer: Value = ["catalog": [songs[0].value(finished: true)]]
            XCTAssertThrowsError(try MusicCatalogAdd.replacement("111", in: answer))
        }
        var songs = [MusicCatalogAdd.Song(catalogID: "111")]
        MusicCatalogAdd.assign(&songs, entries: ["T"], catalogID: { _ in "111" }, final: true)
        let exact = try MusicCatalogAdd.replacement("111", in: ["catalog": [songs[0].value(finished: true)]])
        XCTAssertEqual(exact.song["trackID"], "T")
    }

    /// A GET goes out before each request, and the switch can be turned off while it is under way.
    func testTurningWritesOffStopsTheRequestsNotYetSent() async {
        let ids = (0 ..< 60).map(String.init)
        var areWritesOn = true
        var methods: [String] = []
        var requests = MusicCatalogAdd.Requests()
        do {
            try await MusicCloudLibrary.appendToPlaylist(ids, cloudPlaylistID: "p.1") { songs in
                try requests.willSend(songs) {
                    if !areWritesOn { throw MusicPlaylistWriteError.writesTurnedOff }
                }
            } load: { request in
                methods.append(request.httpMethod ?? "")
                if methods.count == 3 { areWritesOn = false }
                return Data()
            }
            XCTFail("The stop must reach the caller.")
        } catch {
            XCTAssertEqual(error as? MusicPlaylistWriteError, .writesTurnedOff)
        }
        XCTAssertEqual(methods, ["GET", "POST", "GET"])
        XCTAssertEqual(requests.taken, Set(ids.prefix(25)))
        XCTAssertEqual(requests.unanswered, [])
    }

    /// When a later request fails, its songs and the ones after it aren't reported as taken by Apple Music.
    func testSongsThatWereNeverSentAreReportedAsFailed() async {
        func add(_ count: Int, failingWith failure: URLError.Code) async -> [MusicCatalogAdd.Song] {
            var songs = (0 ..< count).map { MusicCatalogAdd.Song(catalogID: String($0)) }
            var requests = MusicCatalogAdd.Requests()
            var posts = 0
            do {
                try await MusicCloudLibrary.appendToPlaylist(songs.map(\.catalogID), cloudPlaylistID: "p.1") {
                    requests.willSend($0) {}
                } load: { request in
                    if request.httpMethod == "POST" { posts += 1 }
                    if posts == 2 { throw URLError(failure) }
                    return Data()
                }
                XCTFail("The failure must reach the caller.")
            } catch {
                requests.stop(&songs, error: "no", refused: MusicCloudLibrary.isRefusal(error))
            }
            return songs
        }
        let unsent = await add(30, failingWith: .notConnectedToInternet)
        XCTAssertEqual(unsent.map { $0.error == nil }, (0 ..< 30).map { $0 < 25 })
        XCTAssertTrue(unsent.prefix(25).allSatisfy(\.isAwaited))

        // Without an answer, the second request's songs can still arrive. The third request never went out.
        let lost = await add(60, failingWith: .networkConnectionLost)
        XCTAssertEqual(lost.map(\.isUnconfirmed), (0 ..< 60).map { (25 ..< 50).contains($0) })
        XCTAssertEqual(lost.map(\.isAwaited), (0 ..< 60).map { $0 < 50 })
        let note = lost[25].value(finished: true).objectValue?["note"]?.stringValue
        XCTAssertEqual(note?.contains("didn't confirm"), true)
    }

    func testOnlyReadingScriptsRunWithoutTheWriteSwitch() {
        XCTAssertFalse(MusicPlaylistScripts.changesMusic(MusicPlaylistScripts.trackIDs(playlistID: "A")))
        XCTAssertFalse(MusicPlaylistScripts.changesMusic(MusicPlaylistScripts.trackTitles(playlistID: "A")))
        XCTAssertTrue(MusicPlaylistScripts.changesMusic(MusicPlaylistScripts.createPlaylist(name: "A")))
        XCTAssertTrue(
            MusicPlaylistScripts.changesMusic(MusicPlaylistScripts.removeTracks(playlistID: "A", trackIDs: []))
        )
    }

    /// A rebuild that has to be taken back deletes its own copies and leaves a song another device added.
    func testARebuildTakesBackOnlyItsOwnCopies() throws {
        let original = ["A", "B", "C"]
        func positions(_ current: [String], copied: [String]) throws -> [String] {
            MusicPlaylistResults.strings(
                ofList: try runHandler("copiedpositions", [.strings(current), .strings(original), .strings(copied)])
            )
        }
        XCTAssertEqual(try positions(["A", "B", "C", "C", "NEW", "B"], copied: ["C", "B"]), ["6", "4"])
        // One copy wasn't made: the song that arrived makes the count right, but stays.
        XCTAssertEqual(try positions(["A", "B", "C", "C", "NEW"], copied: ["C", "B"]), ["4"])
        // The original tracks are never among them.
        XCTAssertEqual(try positions(["A", "B", "C"], copied: ["C", "B"]), [])
        // A song that synced in at the front moved the original C to where a copy of it would be.
        XCTAssertEqual(try positions(["NEW", "A", "B", "C", "B", "A"], copied: ["C", "B", "A"]), [])
    }

    /// Giving up on a step that follows a change would leave the playlist half changed.
    func testStepsAfterAChangeWaitForTheirTurn() async throws {
        let release = DispatchSemaphore(value: 0)
        NSAppleScript.executionQueue.async { release.wait() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { release.signal() }
        let answer = try await NSAppleScript.$queueWaitLimit.withValue(0.05) {
            try await MusicService.shared.afterChange("The playlist was changed") {
                try await NSAppleScript.execute("return 2").int32Value
            }
        }
        XCTAssertEqual(answer, 2)
        do {
            try await MusicService.shared.afterChange("The playlist was changed") {
                throw NSAppleScript.QueueBusyError()
            }
            XCTFail("the error was lost")
        } catch {
            XCTAssertTrue(error.localizedDescription.hasPrefix("The playlist was changed"), "\(error)")
        }
    }

    /// Without an answer Music may be playing, so it must not be quit.
    func testMusicStaysOpenWhenAnotherScriptHoldsTheQueue() async {
        let release = DispatchSemaphore(value: 0)
        NSAppleScript.executionQueue.async { release.wait() }
        let isPlaying = await NSAppleScript.$queueWaitLimit.withValue(0.05) { await MusicService.isPlaying() }
        release.signal()
        XCTAssertTrue(isPlaying)
    }

    /// A copy that holds a song the person added isn't deleted.
    func testOnlyACopyWithNothingAddedCanBeDeleted() {
        XCTAssertTrue(MusicService.isPart([], of: ["A", "B"]))
        XCTAssertTrue(MusicService.isPart(["A", "C"], of: ["A", "B", "C"]))
        XCTAssertFalse(MusicService.isPart(["A", "B", "NEW"], of: ["A", "B"]))
        XCTAssertFalse(MusicService.isPart(["A", "B", "A"], of: ["A", "B"]))
    }

    /// Waking iCloud puts the old text back only if nobody changed it meanwhile, in capitals too.
    func testAnEditMadeWhileICloudWakesIsKept() throws {
        func isSame(_ text: String, _ other: String) throws -> Bool {
            try runHandler("sametext", [.string(text), .string(other)]).booleanValue
        }
        XCTAssertTrue(try isSame("Road trip ", "Road trip "))
        XCTAssertFalse(try isSame("Road trip", "Road trip "))
        XCTAssertFalse(try isSame("Road Trip ", "Road trip "))
    }

    /// Runs one of the script's handlers that ask Music nothing.
    private func runHandler(_ name: String, _ parameters: [NSAppleScript.Subroutine.Parameter]) throws
        -> NSAppleEventDescriptor
    {
        guard NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Music") != nil else {
            throw XCTSkip("Music isn't installed")
        }
        let script = try XCTUnwrap(NSAppleScript(source: MusicPlaylistScripts.source))
        var errorInfo: NSDictionary?
        let answer = script.executeAppleEvent(NSAppleScript.Subroutine(name, parameters).event(), error: &errorInfo)
        XCTAssertNil(errorInfo)
        return answer
    }

    func testOnlyNewPlaylistsInTheRightPlaceCanBeTheNewOne() {
        func playlist(_ id: String, in folder: String?, _ name: String = "Mix") -> MusicLibrarySnapshot.Playlist {
            .init(id: id, name: name, kind: "user", parentID: folder, trackIDs: [])
        }
        func candidates(_ folderID: String?, _ playlists: MusicLibrarySnapshot.Playlist...) -> [String] {
            MusicNewItems.candidates(kind: "user", name: "Mix", folderID: folderID, before: ["OLD"], in: playlists)
                .map(\.id)
        }
        XCTAssertEqual(
            candidates("F", playlist("OLD", in: "F"), playlist("G1", in: "G"), playlist("F1", in: "F")),
            ["F1"]
        )
        XCTAssertEqual(candidates("F", playlist("X", in: "F", "Other")), [])
        XCTAssertEqual(candidates(nil, playlist("G1", in: "G")), [])
        // Music can show it at the top level first.
        XCTAssertEqual(candidates("F", playlist("T", in: nil), playlist("F1", in: "F")), ["T", "F1"])
    }

    func testCreationsWithOneNameRunOneAtATime() async throws {
        actor Log {
            private(set) var active = 0
            private(set) var most = 0
            func enter() {
                active += 1
                most = max(most, active)
            }
            func leave() { active -= 1 }
        }
        let (items, log) = (MusicNewItems(), Log())
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0 ..< 4 {
                group.addTask {
                    _ = try? await items.oneAtATime(kind: "user", name: "Mix") {
                        await log.enter()
                        try await Task.sleep(for: .milliseconds(20))
                        await log.leave()
                        // A creation that fails lets the next one run.
                        if index == 0 { throw MusicPlaylistWriteError.failed("no") }
                        return .null
                    }
                }
            }
            try await group.waitForAll()
        }
        let most = await log.most
        XCTAssertEqual(most, 1)
    }
}
