import Foundation
import MCP
import SQLite3
import XCTest
import os

/// A mapper that knows the pairs it is given, for tests of the tools. It reads no database.
struct FakeNotesIDMapper: NotesIDMapping {
    /// UUID by scripting id.
    var uuidByScriptID: [String: String] = [:]
    var failure: NotesIDMapperError?

    func scriptIDs(forUUIDs uuids: [String], kind: NotesIDKind) async throws -> [String: String] {
        if let failure { throw failure }
        let wanted = Set(uuids.map { $0.uppercased() })
        var found: [String: String] = [:]
        for (script, uuid) in uuidByScriptID where NotesScriptID(script)?.kind == kind {
            if wanted.contains(uuid.uppercased()) { found[uuid.uppercased()] = script }
        }
        return found
    }

    func uuids(forScriptIDs ids: [String]) async throws -> [String: String] {
        if let failure { throw failure }
        return uuidByScriptID.filter { ids.contains($0.key) }
    }

    func resolvedPrimaryKeys(_ keys: [Int64], kind: NotesIDKind) async throws -> [Int64: NotesResolved] {
        if let failure { throw failure }
        var found: [Int64: NotesResolved] = [:]
        for (script, uuid) in uuidByScriptID {
            guard let parsed = NotesScriptID(script), parsed.kind == kind, keys.contains(parsed.primaryKey) else {
                continue
            }
            found[parsed.primaryKey] = NotesResolved(scriptID: script, uuid: uuid)
        }
        return found
    }
}

/// Answers nothing until it has been asked `afterAsks` times, as a database that lags behind Notes does.
final class LaggingNotesIDMapper: NotesIDMapping, @unchecked Sendable {
    private let asked = OSAllocatedUnfairLock(initialState: 0)
    let afterAsks: Int
    let pairs: [String: String]

    init(afterAsks: Int, pairs: [String: String]) {
        self.afterAsks = afterAsks
        self.pairs = pairs
    }

    var askCount: Int { asked.withLock { $0 } }

    func scriptIDs(forUUIDs uuids: [String], kind: NotesIDKind) async throws -> [String: String] { [:] }

    func uuids(forScriptIDs ids: [String]) async throws -> [String: String] {
        let count = asked.withLock { value -> Int in
            value += 1
            return value
        }
        return count > afterAsks ? pairs.filter { ids.contains($0.key) } : [:]
    }
}

/// These tests read no real Notes data: the database is a small file made here.
final class NotesIDMapperTests: XCTestCase {
    private let store = "7B1F0C52-9E3A-4D6B-8A21-5C4E0F9D3B18"
    private let noteUUID = "0F3A7C54-5B1E-4D0B-9C57-2E8D1A6B4F10"
    private let otherNoteUUID = "6C2E9D18-3F7A-4B50-A1D4-8E0B5F2C7A93"
    private let sameKeyNoteUUID = "C4D81A6F-2B09-4E73-9F15-0A7E3B6D8C21"
    private let folderUUID = "9B2E6D31-7A44-4C8F-8E0D-3C5A1F7B2D90"
    private let attachmentUUID = "E1A5F3B7-0C28-4D96-B4E2-6A9D1C7F3085"

    // MARK: - Script ids

    func testScriptIDsAreParsedAndFormatted() throws {
        let note = try XCTUnwrap(NotesScriptID("x-coredata://\(store)/ICNote/p7"))
        XCTAssertEqual(note, NotesScriptID(storeUUID: store, kind: .note, primaryKey: 7))
        XCTAssertEqual(note.description, "x-coredata://\(store)/ICNote/p7")
        let folder = try XCTUnwrap(NotesScriptID("x-coredata://\(store)/ICFolder/p31"))
        XCTAssertEqual(folder.kind, .folder)
        XCTAssertEqual(folder.primaryKey, 31)
        XCTAssertEqual(NotesScriptID(storeUUID: store, kind: .folder, primaryKey: 31).description, folder.description)
    }

    func testOtherTextIsNotAScriptID() {
        for text in [
            "", "12", noteUUID, "x-coredata://", "x-coredata://\(store)", "x-coredata://\(store)/ICNote",
            "x-coredata://\(store)/ICNote/7", "x-coredata://\(store)/ICNote/p", "x-coredata://\(store)/ICNote/p1x",
            "x-coredata://\(store)/ICNote/p-1", "x-coredata://\(store)/ICAccount/p1",
            "x-coredata://\(store)/ICNote/p7/extra", "x-coredata:///ICNote/p7", "x-coredata://a\nb/ICNote/p7",
            "x-coredata://\(store)/ICNote/p99999999999999999999",
        ] {
            XCTAssertNil(NotesScriptID(text), text)
        }
    }

    func testReferencesAreUUIDsOrScriptIDsAndNothingElse() throws {
        let script = "x-coredata://\(store)/ICNote/p7"
        XCTAssertEqual(try NotesReference.parse(" \(script) ", label: "id", kind: .note), .script(script))
        XCTAssertEqual(
            try NotesReference.parse(noteUUID.lowercased(), label: "id", kind: .note),
            .uuid(noteUUID)
        )
        for text in ["12", "", "x-coredata://a\nb", "not-a-uuid", String(repeating: "x-coredata://", count: 50)] {
            XCTAssertThrowsError(try NotesReference.parse(text, label: "id", kind: .note), text)
        }
    }

    // MARK: - The database

    /// A database with the tables and columns that the Notes database has, and a few rows.
    private func makeDatabase(
        storeUUID: String? = nil,
        withNoteTable: Bool = true,
        in folder: URL
    ) throws -> URL {
        let url = folder.appendingPathComponent(NotesIDTable.databaseFileName)
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &connection), SQLITE_OK)
        defer { sqlite3_close(connection) }
        var statements = [
            "CREATE TABLE Z_METADATA (Z_VERSION INTEGER PRIMARY KEY, Z_UUID VARCHAR(255), Z_PLIST BLOB)",
            "INSERT INTO Z_METADATA (Z_VERSION, Z_UUID) VALUES (1, '\(storeUUID ?? store)')",
            "CREATE TABLE Z_PRIMARYKEY (Z_ENT INTEGER PRIMARY KEY, Z_NAME VARCHAR, Z_SUPER INTEGER, Z_MAX INTEGER)",
            "INSERT INTO Z_PRIMARYKEY (Z_ENT, Z_NAME) VALUES (4, 'ICAttachment'), (11, 'ICFolder'), (12, 'ICNote')",
        ]
        if withNoteTable {
            statements += [
                "CREATE TABLE ZICCLOUDSYNCINGOBJECT (Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, ZIDENTIFIER VARCHAR, ZTITLE1 VARCHAR)",
                // Z_PK is the table's key, so no two rows share one; the entity says what a row is.
                "INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZIDENTIFIER) VALUES (7, 12, '\(noteUUID)')",
                "INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZIDENTIFIER) VALUES (8, 12, '\(otherNoteUUID)')",
                "INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZIDENTIFIER) VALUES (3, 12, '\(sameKeyNoteUUID)')",
                "INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZIDENTIFIER) VALUES (4, 11, '\(folderUUID)')",
                "INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZIDENTIFIER) VALUES (9, 4, '\(attachmentUUID)')",
                "INSERT INTO ZICCLOUDSYNCINGOBJECT (Z_PK, Z_ENT, ZIDENTIFIER) VALUES (10, 11, 'TrashFolder-LocalAccount')",
            ]
        }
        for statement in statements {
            XCTAssertEqual(sqlite3_exec(connection, statement, nil, nil, nil), SQLITE_OK, statement)
        }
        return url
    }

    func testCloudStateCountsIncludeFoldersAndLeaveOutPreviewImages() throws {
        let folder = try makeFolder()
        let url = folder.appendingPathComponent(NotesIDTable.databaseFileName)
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &connection), SQLITE_OK)
        defer { sqlite3_close(connection) }
        let statements = [
            "CREATE TABLE Z_PRIMARYKEY (Z_ENT INTEGER PRIMARY KEY, Z_NAME VARCHAR, Z_SUPER INTEGER, Z_MAX INTEGER)",
            "INSERT INTO Z_PRIMARYKEY (Z_ENT, Z_NAME) VALUES (11, 'ICFolder'), (12, 'ICNote'), (6, 'ICAttachmentPreviewImage')",
            "CREATE TABLE ZICCLOUDSTATE (Z_PK INTEGER PRIMARY KEY, ZCURRENTLOCALVERSION INTEGER, ZLATESTVERSIONSYNCEDTOCLOUD INTEGER)",
            "INSERT INTO ZICCLOUDSTATE VALUES (1, 3, 2), (2, 2, 2), (3, 5, 1), (4, NULL, 1), (5, 9, 0)",
            "CREATE TABLE ZICCLOUDSYNCINGOBJECT (Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, ZCLOUDSTATE INTEGER)",
            // A pending folder (a smart folder is a folder too), a synced note, a pending note, a note whose
            // counters can't be compared, and a pending preview image that never uploads on its own.
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (1, 11, 1), (2, 12, 2), (3, 12, 3), (4, 12, 4), (5, 6, 5)",
        ]
        for statement in statements {
            XCTAssertEqual(sqlite3_exec(connection, statement, nil, nil, nil), SQLITE_OK, statement)
        }
        let counts = try NotesIDTable.cloudStateCounts(databaseAt: url)
        XCTAssertEqual(counts.pending, ["folders": 1, "notes": 1])
        XCTAssertEqual(counts.unknown, ["folders": 0, "notes": 1])
        XCTAssertEqual(counts.pendingTotal, 2)

        let fields = NotesService.alignedSyncFields(total: nil, objects: counts, secondsSinceLocalChange: 60)
        XCTAssertEqual(fields["state"]?.stringValue, "pending")
        XCTAssertEqual(fields["foldersPending"]?.intValue, 1)
        XCTAssertEqual(fields["source"]?.stringValue, "database")
    }

    func testSharedNotesAreThoseSharedThemselvesOrInASharedFolderAtAnyDepth() throws {
        let folder = try makeFolder()
        let url = folder.appendingPathComponent(NotesIDTable.databaseFileName)
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &connection), SQLITE_OK)
        defer { sqlite3_close(connection) }
        let statements = [
            "CREATE TABLE Z_PRIMARYKEY (Z_ENT INTEGER PRIMARY KEY, Z_NAME VARCHAR, Z_SUPER INTEGER, Z_MAX INTEGER)",
            "INSERT INTO Z_PRIMARYKEY (Z_ENT, Z_NAME) VALUES (11, 'ICFolder'), (12, 'ICNote')",
            "CREATE TABLE ZICCLOUDSYNCINGOBJECT (Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, ZIDENTIFIER VARCHAR, ZFOLDER INTEGER, ZPARENT INTEGER, ZSERVERSHAREDATA BLOB)",
            // A shared folder, a folder inside it, a folder beside it, and two folders that hold each other.
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (1, 11, 'shared-folder', NULL, NULL, x'01')",
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (2, 11, 'inner', NULL, 1, NULL)",
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (3, 11, 'private', NULL, NULL, NULL)",
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (4, 11, 'loop-a', NULL, 5, x'01')",
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (5, 11, 'loop-b', NULL, 4, NULL)",
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (10, 12, 'direct', 3, NULL, x'01')",
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (11, 12, 'in-shared', 1, NULL, NULL)",
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (12, 12, 'deeper', 2, NULL, NULL)",
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (13, 12, 'looped', 5, NULL, NULL)",
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (14, 12, 'own', 3, NULL, NULL)",
        ]
        for statement in statements {
            XCTAssertEqual(sqlite3_exec(connection, statement, nil, nil, nil), SQLITE_OK, statement)
        }
        XCTAssertEqual(
            try NotesIDTable.sharedNoteUUIDs(databaseAt: url),
            ["DIRECT", "IN-SHARED", "DEEPER", "LOOPED"]
        )
    }

    func testQuickNotesAreTheNotesWithTheSystemPaperFlag() throws {
        let folder = try makeFolder()
        let url = folder.appendingPathComponent(NotesIDTable.databaseFileName)
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &connection), SQLITE_OK)
        defer { sqlite3_close(connection) }
        let statements = [
            "CREATE TABLE Z_PRIMARYKEY (Z_ENT INTEGER PRIMARY KEY, Z_NAME VARCHAR, Z_SUPER INTEGER, Z_MAX INTEGER)",
            "INSERT INTO Z_PRIMARYKEY (Z_ENT, Z_NAME) VALUES (11, 'ICFolder'), (12, 'ICNote')",
            "CREATE TABLE ZICCLOUDSYNCINGOBJECT (Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, ZIDENTIFIER VARCHAR, ZISSYSTEMPAPER INTEGER)",
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (1, 12, 'quick', 1)",
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (2, 12, 'plain', 0)",
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (3, 12, 'unset', NULL)",
            // A folder with the flag set is not a note.
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (4, 11, 'folder', 1)",
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (5, 12, NULL, 1)",
        ]
        for statement in statements {
            XCTAssertEqual(sqlite3_exec(connection, statement, nil, nil, nil), SQLITE_OK, statement)
        }
        XCTAssertEqual(try NotesIDTable.quickNoteUUIDs(databaseAt: url), ["QUICK"])
    }

    func testLastViewedLeavesOutTheNeverOpenedDefault() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("viewed-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &connection), SQLITE_OK)
        defer { sqlite3_close(connection) }
        for statement in [
            "CREATE TABLE Z_PRIMARYKEY (Z_ENT INTEGER PRIMARY KEY, Z_NAME VARCHAR, Z_SUPER INTEGER, Z_MAX INTEGER)",
            "INSERT INTO Z_PRIMARYKEY (Z_ENT, Z_NAME) VALUES (11, 'ICFolder'), (12, 'ICNote')",
            "CREATE TABLE ZICCLOUDSYNCINGOBJECT (Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, ZIDENTIFIER VARCHAR, ZLASTVIEWEDMODIFICATIONDATE TIMESTAMP)",
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (1, 12, 'seen', 800000000)",
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (2, 12, 'NEVER', -541228980)",
        ] {
            XCTAssertEqual(sqlite3_exec(connection, statement, nil, nil, nil), SQLITE_OK, statement)
        }
        XCTAssertEqual(
            try NotesIDTable.lastViewed(databaseAt: url, uuid: "SEEN"),
            Date(timeIntervalSinceReferenceDate: 800_000_000)
        )
        XCTAssertNil(try NotesIDTable.lastViewed(databaseAt: url, uuid: "never"))
    }

    func testLockedFolderlessNotesAreTheLockedRowsWithNoFolder() throws {
        let folder = try makeFolder()
        let url = folder.appendingPathComponent(NotesIDTable.databaseFileName)
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &connection), SQLITE_OK)
        defer { sqlite3_close(connection) }
        let statements = [
            "CREATE TABLE Z_PRIMARYKEY (Z_ENT INTEGER PRIMARY KEY, Z_NAME VARCHAR, Z_SUPER INTEGER, Z_MAX INTEGER)",
            "INSERT INTO Z_PRIMARYKEY (Z_ENT, Z_NAME) VALUES (11, 'ICFolder'), (12, 'ICNote')",
            """
            CREATE TABLE ZICCLOUDSYNCINGOBJECT (Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, ZIDENTIFIER VARCHAR,
                ZTITLE1 VARCHAR, ZFALLBACKTITLE VARCHAR, ZSNIPPET VARCHAR, ZCREATIONDATE3 REAL,
                ZMODIFICATIONDATE1 REAL, ZPASSWORDHINT VARCHAR, ZFOLDER INTEGER, ZISPASSWORDPROTECTED INTEGER)
            """,
            // A folderless locked draft, and one known only by its fallback title.
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (1, 12, 'ORPHAN', 'Secret', 'fb', 'snip', 0, 100, 'hint', NULL, 1)",
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (2, 12, 'FALLBACK', NULL, 'Fallback', NULL, NULL, NULL, NULL, NULL, 1)",
            // A locked note in a folder, an unlocked folderless note, and a folder row are not listed.
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (3, 12, 'INFOLDER', 'Kept', NULL, NULL, NULL, NULL, NULL, 9, 1)",
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (4, 12, 'OPEN', 'Open', NULL, NULL, NULL, NULL, NULL, NULL, 0)",
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (5, 11, 'FOLDER', NULL, NULL, NULL, NULL, NULL, NULL, NULL, 1)",
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (6, 12, NULL, 'NoID', NULL, NULL, NULL, NULL, NULL, NULL, 1)",
        ]
        for statement in statements {
            XCTAssertEqual(sqlite3_exec(connection, statement, nil, nil, nil), SQLITE_OK, statement)
        }
        let notes = try NotesIDTable.lockedFolderlessNotes(databaseAt: url)
        XCTAssertEqual(notes.map(\.identifier), ["ORPHAN", "FALLBACK"])
        XCTAssertEqual(notes.first?.title, "Secret")
        XCTAssertEqual(notes.first?.snippet, "snip")
        XCTAssertEqual(notes.first?.created, Date(timeIntervalSinceReferenceDate: 0))
        XCTAssertEqual(notes.first?.modified, Date(timeIntervalSinceReferenceDate: 100))
        XCTAssertEqual(notes.first?.passwordHint, "hint")
        XCTAssertEqual(notes.last?.title, "Fallback")
        XCTAssertNil(notes.last?.modified)
    }

    func testTombstonedNotesAreTheRowsMarkedForDeletion() throws {
        let folder = try makeFolder()
        let url = folder.appendingPathComponent(NotesIDTable.databaseFileName)
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &connection), SQLITE_OK)
        defer { sqlite3_close(connection) }
        let statements = [
            "CREATE TABLE Z_PRIMARYKEY (Z_ENT INTEGER PRIMARY KEY, Z_NAME VARCHAR, Z_SUPER INTEGER, Z_MAX INTEGER)",
            "INSERT INTO Z_PRIMARYKEY (Z_ENT, Z_NAME) VALUES (11, 'ICFolder'), (12, 'ICNote')",
            """
            CREATE TABLE ZICCLOUDSYNCINGOBJECT (Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, ZIDENTIFIER VARCHAR,
                ZTITLE1 VARCHAR, ZFALLBACKTITLE VARCHAR, ZSNIPPET VARCHAR, ZCREATIONDATE3 REAL,
                ZMODIFICATIONDATE1 REAL, ZPASSWORDHINT VARCHAR, ZFOLDER INTEGER, ZISPASSWORDPROTECTED INTEGER,
                ZMARKEDFORDELETION INTEGER, ZTITLE2 VARCHAR)
            """,
            // A tombstoned locked note in a folder, and a tombstoned folderless one known only by its fallback title.
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (1, 12, 'GONE', 'Deleted secret', 'fb', 'snip', 0, 100, 'hint', 9, 1, 1, NULL)",
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (2, 12, 'GONEOPEN', NULL, 'Fallback', NULL, NULL, 200, NULL, NULL, 0, 1, NULL)",
            // A note still in Recently Deleted, a tombstoned folder row, and an id-less tombstone are not listed.
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (3, 12, 'KEPT', 'Kept', NULL, NULL, NULL, NULL, NULL, 9, 0, 0, NULL)",
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (9, 11, 'FOLDERID', NULL, NULL, NULL, NULL, NULL, NULL, NULL, 0, 1, 'Work')",
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (4, 12, NULL, 'NoID', NULL, NULL, NULL, NULL, NULL, NULL, 0, 1, NULL)",
        ]
        for statement in statements {
            XCTAssertEqual(sqlite3_exec(connection, statement, nil, nil, nil), SQLITE_OK, statement)
        }
        let notes = try NotesIDTable.tombstonedNotes(databaseAt: url)
        XCTAssertEqual(notes.map(\.identifier), ["GONEOPEN", "GONE"])
        XCTAssertEqual(notes.first?.title, "Fallback")
        XCTAssertEqual(notes.first?.isLocked, false)
        XCTAssertNil(notes.first?.folderTitle)
        XCTAssertEqual(notes.last?.title, "Deleted secret")
        XCTAssertEqual(notes.last?.snippet, "snip")
        XCTAssertEqual(notes.last?.created, Date(timeIntervalSinceReferenceDate: 0))
        XCTAssertEqual(notes.last?.modified, Date(timeIntervalSinceReferenceDate: 100))
        XCTAssertEqual(notes.last?.folderTitle, "Work")
        XCTAssertEqual(notes.last?.isLocked, true)
    }

    func testADatabaseWithoutTheQuickNoteColumnFailsTheFilter() throws {
        let folder = try makeFolder()
        let url = try makeDatabase(in: folder)
        XCTAssertThrowsError(try NotesIDTable.quickNoteUUIDs(databaseAt: url))
    }

    func testADatabaseThatCantSayWhatIsSharedFailsTheFilter() throws {
        let folder = try makeFolder()
        let url = try makeDatabase(in: folder)
        XCTAssertThrowsError(try NotesIDTable.sharedNoteUUIDs(databaseAt: url))
    }

    /// A database at a fresh folder built from the statements.
    private func makeDatabase(statements: [String]) throws -> URL {
        let url = try makeFolder().appendingPathComponent(NotesIDTable.databaseFileName)
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &connection), SQLITE_OK)
        defer { sqlite3_close(connection) }
        for statement in statements {
            XCTAssertEqual(sqlite3_exec(connection, statement, nil, nil, nil), SQLITE_OK, statement)
        }
        return url
    }

    func testVisibilityHidesWhatNotesHidesAndCountsQuickNotesOnlyInRecentlyDeleted() throws {
        let url = try makeDatabase(statements: [
            "CREATE TABLE Z_PRIMARYKEY (Z_ENT INTEGER PRIMARY KEY, Z_NAME VARCHAR, Z_SUPER INTEGER, Z_MAX INTEGER)",
            "INSERT INTO Z_PRIMARYKEY (Z_ENT, Z_NAME) VALUES (11, 'ICFolder'), (12, 'ICNote')",
            """
            CREATE TABLE ZICCLOUDSYNCINGOBJECT (Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, ZIDENTIFIER VARCHAR,
                ZTITLE1 VARCHAR, ZFOLDER INTEGER, ZMARKEDFORDELETION INTEGER, ZISSYSTEMPAPER INTEGER,
                ZNEEDSINITIALFETCHFROMCLOUD INTEGER, ZHOSTAPPLICATIONIDENTIFIER VARCHAR, ZFOLDERTYPE INTEGER)
            """,
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (1, 11, 'notes', NULL, NULL, 0, NULL, 0, NULL, 0)",
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (2, 11, 'TrashFolder-1', NULL, NULL, 0, NULL, 0, NULL, 1)",
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (3, 11, 'hidden-folder', NULL, NULL, 0, NULL, 0, NULL, 3)",
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (10, 12, 'plain', 'Plain', 1, 0, 0, 0, NULL, NULL)",
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (11, 12, 'quick', 'Quick', 1, 0, 1, 0, NULL, NULL)",
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (12, 12, 'math', 'Math', 1, 0, 0, 0, 'com.apple.greyparrot', NULL)",
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (13, 12, 'call', 'Call', 1, 0, 0, 0, 'com.apple.mobilephone', NULL)",
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (14, 12, 'pending', 'Pending', 1, 0, 0, 1, NULL, NULL)",
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (15, 12, 'trashed-quick', 'TQ', 2, 0, 1, 0, NULL, NULL)",
            // A row TopoText doesn't count (no title) changes no count.
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (16, 12, 'untitled-quick', NULL, 1, 0, 1, 0, NULL, NULL)",
        ])
        let visibility = try NotesIDTable.visibility(databaseAt: url)
        XCTAssertEqual(visibility.hiddenNotes, ["MATH", "CALL", "PENDING"])
        XCTAssertEqual(visibility.hiddenFolders, ["HIDDEN-FOLDER"])
        // The plain note is all Notes shows in the folder; the trashed Quick Note still counts in the trash.
        XCTAssertEqual(visibility.noteCount(5, inFolder: "notes"), 1)
        XCTAssertEqual(visibility.noteCount(1, inFolder: "TrashFolder-1"), 1)
    }

    func testVisibilityOfAnOlderDatabaseWithoutTheColumnsHidesNothing() throws {
        let url = try makeDatabase(statements: [
            "CREATE TABLE Z_PRIMARYKEY (Z_ENT INTEGER PRIMARY KEY, Z_NAME VARCHAR, Z_SUPER INTEGER, Z_MAX INTEGER)",
            "INSERT INTO Z_PRIMARYKEY (Z_ENT, Z_NAME) VALUES (11, 'ICFolder'), (12, 'ICNote')",
            """
            CREATE TABLE ZICCLOUDSYNCINGOBJECT (Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, ZIDENTIFIER VARCHAR,
                ZTITLE1 VARCHAR, ZFOLDER INTEGER, ZMARKEDFORDELETION INTEGER, ZFOLDERTYPE INTEGER)
            """,
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (1, 11, 'notes', NULL, NULL, 0, 0)",
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (10, 12, 'plain', 'Plain', 1, 0, NULL)",
        ])
        XCTAssertEqual(try NotesIDTable.visibility(databaseAt: url), NotesVisibility())
    }

    func testSharedFoldersAreThoseSharedThemselvesAndEveryFolderInside() throws {
        let url = try makeDatabase(statements: [
            "CREATE TABLE Z_PRIMARYKEY (Z_ENT INTEGER PRIMARY KEY, Z_NAME VARCHAR, Z_SUPER INTEGER, Z_MAX INTEGER)",
            "INSERT INTO Z_PRIMARYKEY (Z_ENT, Z_NAME) VALUES (11, 'ICFolder'), (12, 'ICNote')",
            "CREATE TABLE ZICCLOUDSYNCINGOBJECT (Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, ZIDENTIFIER VARCHAR, ZFOLDER INTEGER, ZPARENT INTEGER, ZSERVERSHAREDATA BLOB)",
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (1, 11, 'shared', NULL, NULL, x'01')",
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (2, 11, 'inner', NULL, 1, NULL)",
            // A folder that only holds a shared note is not a shared folder, nor is its parent.
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (3, 11, 'parent', NULL, NULL, NULL)",
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (4, 11, 'holder', NULL, 3, NULL)",
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (10, 12, 'note', 4, NULL, x'01')",
        ])
        XCTAssertEqual(try NotesIDTable.sharedFolderUUIDs(databaseAt: url), ["SHARED", "INNER"])
    }

    func testAttachmentRecordsIncludeGalleryChildrenAndLeaveOutMarkedRows() throws {
        let url = try makeDatabase(statements: [
            "CREATE TABLE Z_PRIMARYKEY (Z_ENT INTEGER PRIMARY KEY, Z_NAME VARCHAR, Z_SUPER INTEGER, Z_MAX INTEGER)",
            "INSERT INTO Z_PRIMARYKEY (Z_ENT, Z_NAME) VALUES (5, 'ICAttachment'), (11, 'ICFolder'), (12, 'ICNote')",
            """
            CREATE TABLE ZICCLOUDSYNCINGOBJECT (Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, ZIDENTIFIER VARCHAR,
                ZTYPEUTI VARCHAR, ZNOTE INTEGER, ZPARENTATTACHMENT INTEGER, ZMARKEDFORDELETION INTEGER)
            """,
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (10, 12, 'note-a', NULL, NULL, NULL, 0)",
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (11, 12, 'note-b', NULL, NULL, NULL, 0)",
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (20, 5, 'GALLERY', 'com.apple.notes.gallery', 10, NULL, 0)",
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (22, 5, 'PAGE-2', 'public.jpeg', 10, 20, 0)",
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (21, 5, 'PAGE-1', 'public.jpeg', 10, 20, 0)",
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (23, 5, 'GONE', 'public.jpeg', 10, 20, 1)",
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (30, 5, 'OTHER', 'public.png', 11, NULL, 0)",
        ])
        let records = try NotesIDTable.attachmentRecords(databaseAt: url, noteUUIDs: ["NOTE-A"])
        XCTAssertEqual(Array(records.keys), ["NOTE-A"])
        XCTAssertEqual(records["NOTE-A"]?.map(\.identifier), ["GALLERY", "PAGE-1", "PAGE-2"])
        XCTAssertEqual(records["NOTE-A"]?.map(\.parentIdentifier), [nil, "GALLERY", "GALLERY"])
        XCTAssertEqual(try NotesIDTable.attachmentRecords(databaseAt: url, noteUUIDs: nil).count, 2)

        // The gallery's pages follow it in a listing, and the first image is a page.
        let listed = attachmentValuesWithChildren(
            [.object(["@id": "GALLERY", "kind": "scannedDocument"])],
            records: records["NOTE-A"] ?? []
        )
        let kinds = listed.map { $0.objectValue?["kind"]?.stringValue ?? "" }
        XCTAssertEqual(kinds, ["scannedDocument", "image", "image"])
        XCTAssertEqual(listed[1].objectValue?["parentAttachmentId"], "GALLERY")
        XCTAssertEqual(firstImageIndex(kinds: kinds), 1)
    }

    func testUntitledNotesAreTheFolderRowsWithNoStoredTitle() throws {
        let url = try makeDatabase(statements: [
            "CREATE TABLE Z_PRIMARYKEY (Z_ENT INTEGER PRIMARY KEY, Z_NAME VARCHAR, Z_SUPER INTEGER, Z_MAX INTEGER)",
            "INSERT INTO Z_PRIMARYKEY (Z_ENT, Z_NAME) VALUES (11, 'ICFolder'), (12, 'ICNote')",
            """
            CREATE TABLE ZICCLOUDSYNCINGOBJECT (Z_PK INTEGER PRIMARY KEY, Z_ENT INTEGER, ZIDENTIFIER VARCHAR,
                ZTITLE1 VARCHAR, ZFALLBACKTITLE VARCHAR, ZSNIPPET VARCHAR, ZCREATIONDATE3 REAL,
                ZMODIFICATIONDATE1 REAL, ZFOLDER INTEGER, ZISPASSWORDPROTECTED INTEGER, ZMARKEDFORDELETION INTEGER,
                ZTITLE2 VARCHAR, ZFOLDERTYPE INTEGER, ZNEEDSINITIALFETCHFROMCLOUD INTEGER,
                ZHOSTAPPLICATIONIDENTIFIER VARCHAR)
            """,
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (1, 11, 'notes', NULL, NULL, NULL, NULL, NULL, NULL, 0, 0, 'Notes', 0, 0, NULL)",
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (10, 12, 'UNTITLED', NULL, 'Draft', 'body', 0, 100, 1, 0, 0, NULL, NULL, 0, NULL)",
            // Titled, folderless, marked, still-downloading, and Calculator's rows are not listed.
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (11, 12, 'TITLED', 'Titled', NULL, NULL, 0, 50, 1, 0, 0, NULL, NULL, 0, NULL)",
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (12, 12, 'LOOSE', NULL, NULL, NULL, 0, 50, NULL, 0, 0, NULL, NULL, 0, NULL)",
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (13, 12, 'MARKED', NULL, NULL, NULL, 0, 50, 1, 0, 1, NULL, NULL, 0, NULL)",
            "INSERT INTO ZICCLOUDSYNCINGOBJECT VALUES (14, 12, 'PENDING', NULL, NULL, NULL, 0, 50, 1, 0, 0, NULL, NULL, 1, NULL)",
            """
            INSERT INTO ZICCLOUDSYNCINGOBJECT
                VALUES (15, 12, 'MATH', NULL, NULL, NULL, 0, 50, 1, 0, 0, NULL, NULL, 0, 'com.apple.calculator')
            """,
        ])
        let notes = try NotesIDTable.untitledNotes(databaseAt: url)
        XCTAssertEqual(notes.map(\.identifier), ["UNTITLED"])
        XCTAssertEqual(notes.first?.title, "Draft")
        XCTAssertEqual(notes.first?.folderTitle, "Notes")
        XCTAssertEqual(notes.first?.isRecentlyDeleted, false)
        XCTAssertEqual(NotesService.untitledProperties(notes[0])["untitled"], .bool(true))
    }

    private func makeFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("imcp-ids-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    func testScriptIDsComeFromTheRowKeyAndTheStoreUUID() throws {
        let url = try makeDatabase(in: try makeFolder())
        let notes = try NotesIDTable.scriptIDs(
            databaseAt: url,
            uuids: [noteUUID, otherNoteUUID, sameKeyNoteUUID, "00000000-0000-0000-0000-000000000000"],
            kind: .note
        )
        XCTAssertEqual(
            notes,
            [
                noteUUID: "x-coredata://\(store)/ICNote/p7",
                otherNoteUUID: "x-coredata://\(store)/ICNote/p8",
                sameKeyNoteUUID: "x-coredata://\(store)/ICNote/p3",
            ]
        )
        let folders = try NotesIDTable.scriptIDs(
            databaseAt: url,
            uuids: [folderUUID, "TRASHFOLDER-LOCALACCOUNT"],
            kind: .folder
        )
        XCTAssertEqual(
            folders,
            [
                folderUUID: "x-coredata://\(store)/ICFolder/p4",
                "TRASHFOLDER-LOCALACCOUNT": "x-coredata://\(store)/ICFolder/p10",
            ]
        )
    }

    func testAUUIDOfOneKindIsNotFoundAsAnother() throws {
        let url = try makeDatabase(in: try makeFolder())
        XCTAssertEqual(try NotesIDTable.scriptIDs(databaseAt: url, uuids: [noteUUID], kind: .folder), [:])
        XCTAssertEqual(try NotesIDTable.scriptIDs(databaseAt: url, uuids: [folderUUID], kind: .note), [:])
        // An attachment has a row in the same table, and no scripting id of this form.
        XCTAssertEqual(try NotesIDTable.scriptIDs(databaseAt: url, uuids: [attachmentUUID], kind: .note), [:])
    }

    func testAnAttachmentUUIDMapsToItsScriptingID() throws {
        let url = try makeDatabase(in: try makeFolder())
        XCTAssertEqual(
            try NotesIDTable.scriptIDs(databaseAt: url, uuids: [attachmentUUID], kind: .attachment),
            [attachmentUUID: "x-coredata://\(store)/ICAttachment/p9"]
        )
        XCTAssertEqual(try NotesIDTable.scriptIDs(databaseAt: url, uuids: [noteUUID], kind: .attachment), [:])
        XCTAssertEqual(NotesScriptID("x-coredata://\(store)/ICAttachment/p9")?.kind, .attachment)
    }

    func testUUIDsComeFromTheEntityAndTheRowKey() throws {
        let url = try makeDatabase(in: try makeFolder())
        let note = "x-coredata://\(store)/ICNote/p3"
        let folder = "x-coredata://\(store)/ICFolder/p4"
        let ids = [
            "x-coredata://\(store)/ICNote/p7", note, folder, "x-coredata://\(store)/ICNote/p404",
            "x-coredata://\(store)/ICFolder/p10",
            // A key that belongs to a row of the other entity names nothing.
            "x-coredata://\(store)/ICFolder/p7", "x-coredata://\(store)/ICNote/p4",
        ]
        let parsed = Dictionary(uniqueKeysWithValues: ids.map { ($0, NotesScriptID($0)!) })
        XCTAssertEqual(
            try NotesIDTable.uuids(databaseAt: url, scriptIDs: parsed),
            [
                "x-coredata://\(store)/ICNote/p7": noteUUID,
                note: sameKeyNoteUUID,
                folder: folderUUID,
                "x-coredata://\(store)/ICFolder/p10": "TrashFolder-LocalAccount",
            ]
        )
    }

    func testAScriptIDFromAnotherDatabaseNamesNothing() throws {
        let url = try makeDatabase(in: try makeFolder())
        let foreign = "x-coredata://11111111-1111-1111-1111-111111111111/ICNote/p7"
        let ours = "x-coredata://\(store.lowercased())/ICNote/p7"
        XCTAssertEqual(
            try NotesIDTable.uuids(
                databaseAt: url,
                scriptIDs: [foreign: NotesScriptID(foreign)!, ours: NotesScriptID(ours)!]
            ),
            [ours: noteUUID]
        )
    }

    func testAnUnreadableDatabaseIsReportedNotGuessed() throws {
        let folder = try makeFolder()
        let missing = folder.appendingPathComponent("none.sqlite")
        XCTAssertThrowsError(try NotesIDTable.scriptIDs(databaseAt: missing, uuids: [noteUUID], kind: .note)) {
            XCTAssertTrue($0 is NotesIDMapperError, "\($0)")
        }
        let bare = try makeDatabase(withNoteTable: false, in: try makeFolder())
        XCTAssertThrowsError(try NotesIDTable.scriptIDs(databaseAt: bare, uuids: [noteUUID], kind: .note)) {
            XCTAssertTrue($0 is NotesIDMapperError, "\($0)")
        }
        let notADatabase = folder.appendingPathComponent("junk.sqlite")
        try Data("this is not sqlite".utf8).write(to: notADatabase)
        XCTAssertThrowsError(try NotesIDTable.scriptIDs(databaseAt: notADatabase, uuids: [noteUUID], kind: .note))
    }

    func testTheDatabaseMapperReadsThroughTheGrantedFolder() async throws {
        let folder = try makeFolder()
        _ = try makeDatabase(in: folder)
        let mapper = NotesDatabaseIDMapper { read in try read(folder) }
        let script = try await mapper.scriptIDs(forUUIDs: [noteUUID.lowercased(), folderUUID], kind: .note)
        XCTAssertEqual(script, [noteUUID: "x-coredata://\(store)/ICNote/p7"])
        let uuids = try await mapper.uuids(forScriptIDs: [
            "x-coredata://\(store)/ICNote/p8", "not an id", "x-coredata://\(store)/ICFolder/p4",
        ])
        XCTAssertEqual(
            uuids,
            ["x-coredata://\(store)/ICNote/p8": otherNoteUUID, "x-coredata://\(store)/ICFolder/p4": folderUUID]
        )
        // Nothing to translate means nothing to open.
        let none = NotesDatabaseIDMapper { _ in
            XCTFail("opened the database")
            return [:]
        }
        let empty = try await none.scriptIDs(forUUIDs: [], kind: .note)
        XCTAssertEqual(empty, [:])
        let notIDs = try await none.uuids(forScriptIDs: ["12"])
        XCTAssertEqual(notIDs, [:])
    }

    func testOnlyDigitStringsNameANumericKey() {
        XCTAssertEqual(NotesReference.primaryKeyID("12"), 12)
        XCTAssertEqual(NotesReference.primaryKeyID(" 007 "), 7)
        for text in ["", " ", "-1", "+1", "1.0", "12x", "x12", "١٢", "99999999999999999999"] {
            XCTAssertNil(NotesReference.primaryKeyID(text), text)
        }
        // The generic reference still refuses a numeric id; only the export takes one.
        XCTAssertThrowsError(try NotesReference.parse("12", label: "id", kind: .note))
    }

    func testPrimaryKeysResolveToTheRowUUIDAndItsScriptID() throws {
        let url = try makeDatabase(in: try makeFolder())
        let notes = try NotesIDTable.resolvedPrimaryKeys(databaseAt: url, primaryKeys: [7, 4, 404], kind: .note)
        XCTAssertEqual(
            notes,
            [7: NotesResolved(scriptID: "x-coredata://\(store)/ICNote/p7", uuid: noteUUID)]
        )
        let folders = try NotesIDTable.resolvedPrimaryKeys(databaseAt: url, primaryKeys: [4, 7], kind: .folder)
        XCTAssertEqual(
            folders,
            [4: NotesResolved(scriptID: "x-coredata://\(store)/ICFolder/p4", uuid: folderUUID)]
        )
        XCTAssertEqual(try NotesIDTable.resolvedPrimaryKeys(databaseAt: url, primaryKeys: [], kind: .note), [:])
    }

    func testTheDatabaseMapperResolvesPrimaryKeysThroughTheGrantedFolder() async throws {
        let folder = try makeFolder()
        _ = try makeDatabase(in: folder)
        let mapper = NotesDatabaseIDMapper { read in try read(folder) }
        let notes = try await mapper.resolvedPrimaryKeys([7, 404], kind: .note)
        XCTAssertEqual(notes, [7: NotesResolved(scriptID: "x-coredata://\(store)/ICNote/p7", uuid: noteUUID)])
        let folders = try await mapper.resolvedPrimaryKeys([4], kind: .folder)
        XCTAssertEqual(folders, [4: NotesResolved(scriptID: "x-coredata://\(store)/ICFolder/p4", uuid: folderUUID)])
        // Nothing to translate means nothing to open.
        let none = NotesDatabaseIDMapper { _ in
            XCTFail("opened the database")
            return [:]
        }
        let empty = try await none.resolvedPrimaryKeys([], kind: .note)
        XCTAssertEqual(empty, [:])
    }

    func testReferencesResolvePrimaryKeysAlongsideUUIDsAndScriptIDs() async throws {
        let script = "x-coredata://\(store)/ICNote/p7"
        let mapper = FakeNotesIDMapper(uuidByScriptID: [script: noteUUID])
        let results = await mapper.resolve(
            [.primaryKey(7), .uuid(noteUUID), .script(script), .primaryKey(404)],
            kind: .note
        )
        XCTAssertEqual(try results[0].get(), NotesResolved(scriptID: script, uuid: noteUUID))
        XCTAssertEqual(try results[1].get(), NotesResolved(scriptID: script, uuid: noteUUID))
        XCTAssertEqual(try results[2].get(), NotesResolved(scriptID: script, uuid: nil))
        XCTAssertThrowsError(try results[3].get()) {
            XCTAssertTrue("\($0)".contains("no note has the numeric id 404"), "\($0)")
        }
    }

    func testAnOlderNoteOrFolderKeepsItsLowercaseUUIDAndEveryCaseFindsIt() async throws {
        let folder = try makeFolder()
        let url = try makeDatabase(in: folder)
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &connection), SQLITE_OK)
        for statement in [
            "UPDATE ZICCLOUDSYNCINGOBJECT SET ZIDENTIFIER = LOWER(ZIDENTIFIER) WHERE Z_PK IN (7, 4)"
        ] {
            XCTAssertEqual(sqlite3_exec(connection, statement, nil, nil, nil), SQLITE_OK, statement)
        }
        sqlite3_close(connection)
        let mapper = NotesDatabaseIDMapper { read in try read(folder) }
        // Capitals, as a tool uppercases an id, name the same row that the database spells in lowercase.
        let scripts = try await mapper.scriptIDs(forUUIDs: [noteUUID, noteUUID.lowercased()], kind: .note)
        XCTAssertEqual(scripts, [noteUUID: "x-coredata://\(store)/ICNote/p7"])
        let notes = try await mapper.storedUUIDs(forUUIDs: [noteUUID, otherNoteUUID], kind: .note)
        XCTAssertEqual(notes, [noteUUID: noteUUID.lowercased(), otherNoteUUID: otherNoteUUID])
        let folders = try await mapper.storedUUIDs(forUUIDs: [folderUUID.lowercased()], kind: .folder)
        XCTAssertEqual(folders, [folderUUID: folderUUID.lowercased()])
        let missing = try await mapper.storedUUIDs(forUUIDs: ["00000000-0000-0000-0000-000000000000"], kind: .note)
        XCTAssertEqual(missing, [:])
    }

    func testTheDatabaseIsOpenedReadOnly() throws {
        let folder = try makeFolder()
        let url = try makeDatabase(in: folder)
        let before = try Data(contentsOf: url)
        _ = try NotesIDTable.scriptIDs(databaseAt: url, uuids: [noteUUID], kind: .note)
        XCTAssertEqual(try Data(contentsOf: url), before)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path + "-journal"))
    }

    // MARK: - Fallback and bridge

    func testTheBridgeIsAskedOnlyWhenTheDatabaseCantBeRead() async throws {
        let script = "x-coredata://\(store)/ICNote/p7"
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let bridge = NotesBridgeIDMapper(
            isAvailable: { true },
            lookup: { _ in
                calls.withLock { $0 += 1 }
                return (script, self.noteUUID)
            }
        )
        let working = FallbackNotesIDMapper(
            primary: FakeNotesIDMapper(uuidByScriptID: [script: noteUUID]),
            fallback: bridge
        )
        let primary = try await working.uuids(forScriptIDs: [script])
        XCTAssertEqual(primary, [script: noteUUID])
        XCTAssertEqual(calls.withLock { $0 }, 0)

        let broken = FallbackNotesIDMapper(
            primary: FakeNotesIDMapper(failure: .unavailable("database")),
            fallback: bridge
        )
        let fallbackUUIDs = try await broken.uuids(forScriptIDs: [script])
        XCTAssertEqual(fallbackUUIDs, [script: noteUUID])
        let fallbackScripts = try await broken.scriptIDs(forUUIDs: [noteUUID], kind: .note)
        XCTAssertEqual(fallbackScripts, [noteUUID: script])
        XCTAssertEqual(calls.withLock { $0 }, 2)
    }

    func testTheBridgeCantMapFoldersOrRunWhilePrivateFeaturesAreOff() async throws {
        let off = NotesBridgeIDMapper(isAvailable: { false }, lookup: { _ in (nil, nil) })
        let primaryError = NotesIDMapperError.unavailable("database")
        let both = FallbackNotesIDMapper(primary: FakeNotesIDMapper(failure: primaryError), fallback: off)
        do {
            _ = try await both.uuids(forScriptIDs: ["x-coredata://\(store)/ICNote/p7"])
            XCTFail("translated without a source")
        } catch {
            // The database's reason is the one reported.
            XCTAssertEqual(error as? NotesIDMapperError, primaryError)
        }
        let on = NotesBridgeIDMapper(isAvailable: { true }, lookup: { _ in ("x", "y") })
        do {
            _ = try await on.scriptIDs(forUUIDs: [folderUUID], kind: .folder)
            XCTFail("the bridge mapped a folder")
        } catch {
            XCTAssertTrue(error is NotesIDMapperError)
        }
        let folderIDs = try await on.uuids(forScriptIDs: ["x-coredata://\(store)/ICFolder/p4"])
        XCTAssertEqual(folderIDs, [:])
    }

    // MARK: - Resolving and naming

    func testReferencesResolveToScriptIDsWithEachFailureOwn() async throws {
        let script = "x-coredata://\(store)/ICNote/p7"
        let mapper = FakeNotesIDMapper(uuidByScriptID: [script: noteUUID])
        let results = await mapper.resolve(
            [.script(script), .uuid(noteUUID), .uuid(otherNoteUUID)],
            kind: .note
        )
        XCTAssertEqual(try results[0].get(), NotesResolved(scriptID: script, uuid: nil))
        XCTAssertEqual(try results[1].get(), NotesResolved(scriptID: script, uuid: noteUUID))
        XCTAssertThrowsError(try results[2].get()) {
            XCTAssertTrue("\($0)".contains("no note has the UUID"), "\($0)")
        }

        let broken = FakeNotesIDMapper(failure: .unavailable("the database is locked"))
        let unreadable = await broken.resolve([.uuid(noteUUID), .script(script)], kind: .note)
        XCTAssertThrowsError(try unreadable[0].get()) {
            XCTAssertTrue("\($0)".contains("x-coredata://"), "\($0)")
            XCTAssertTrue("\($0)".contains("the database is locked"), "\($0)")
        }
        // A scripting id needs no translation, so it still works.
        XCTAssertEqual(try unreadable[1].get().scriptID, script)
    }

    func testResultsWaitForADatabaseThatLagsAndGiveUpWhenItIsUnreadable() async throws {
        let script = "x-coredata://\(store)/ICNote/p7"
        let lagging = LaggingNotesIDMapper(afterAsks: 2, pairs: [script: noteUUID])
        let found = await lagging.uuids(forResultIDs: [script], awaitingNew: true)
        XCTAssertEqual(found, [script: noteUUID])
        XCTAssertEqual(lagging.askCount, 3)

        let once = LaggingNotesIDMapper(afterAsks: 2, pairs: [script: noteUUID])
        let notYet = await once.uuids(forResultIDs: [script])
        XCTAssertEqual(notYet, [:])
        XCTAssertEqual(once.askCount, 1)

        let unreadable = FakeNotesIDMapper(failure: .unavailable("x"))
        let none = await unreadable.uuids(forResultIDs: [script], awaitingNew: true)
        XCTAssertEqual(none, [:])
        // Text that isn't a scripting id is never sent to the database.
        let silent = LaggingNotesIDMapper(afterAsks: 0, pairs: [:])
        _ = await silent.uuids(forResultIDs: ["12", "x-coredata://a\nb"], awaitingNew: true)
        XCTAssertEqual(silent.askCount, 0)
    }

    func testResultFieldsCarryTheUUIDOnlyWhenItIsKnown() {
        let script = "x-coredata://\(store)/ICNote/p7"
        XCTAssertEqual(
            NotesIdentifiers.fields(script, uuids: [script: noteUUID]),
            ["scriptIdentifier": .string(script), "identifier": .string(noteUUID)]
        )
        XCTAssertEqual(NotesIdentifiers.fields(script, uuids: [:]), ["scriptIdentifier": .string(script)])
        XCTAssertEqual(
            NotesIdentifiers.fields(script, uuids: [script: noteUUID], prefix: "folder"),
            ["folderScriptIdentifier": .string(script), "folderIdentifier": .string(noteUUID)]
        )
    }

    // MARK: - Read results

    func testReadResultsGainTheScriptIDOfEveryNoteAndFolderTheDatabaseKnows() {
        let script = "x-coredata://\(store)/ICNote/p7"
        let result: Value = [
            "itemListElement": [
                [
                    "@id": .string(noteUUID),
                    "isPartOf": ["@id": .string(folderUUID), "name": "Work"],
                    "linkedNotes": [["@id": .string(otherNoteUUID)]],
                ],
                ["@id": .string(attachmentUUID)],
            ]
        ]
        XCTAssertEqual(
            Set(NotesScriptIdentifierAnnotator.ids(in: result)),
            [noteUUID, folderUUID, otherNoteUUID, attachmentUUID]
        )
        let annotated = NotesScriptIdentifierAnnotator.annotate(
            result,
            scriptIDs: [noteUUID.uppercased(): script, folderUUID: "x-coredata://\(store)/ICFolder/p4"]
        )
        let items = annotated.objectValue?["itemListElement"]?.arrayValue ?? []
        let note = items[0].objectValue
        XCTAssertEqual(note?["identifier"]?.stringValue, noteUUID)
        XCTAssertEqual(note?["scriptIdentifier"]?.stringValue, script)
        XCTAssertEqual(
            note?["isPartOf"]?.objectValue?["scriptIdentifier"]?.stringValue,
            "x-coredata://\(store)/ICFolder/p4"
        )
        // A note the database gave no scripting id for, and an object it doesn't know, are left alone.
        let linked = note?["linkedNotes"]?.arrayValue?.first?.objectValue
        XCTAssertNil(linked?["scriptIdentifier"])
        XCTAssertNil(linked?["identifier"])
        XCTAssertNil(items[1].objectValue?["identifier"])
    }
}
