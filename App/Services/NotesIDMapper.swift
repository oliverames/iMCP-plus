import Foundation
import MCP
import SQLite3

// Notes names a note or folder two ways.
// The database, and so the tools that read it with TopoText, use the row's UUID (`ZIDENTIFIER`).
// The scripting interface, and so the tools that edit, use `x-coredata://<store UUID>/ICNote/p<Z_PK>`.
// Nothing in a script id is the UUID, so the two are joined by reading the database's own rows:
// the store UUID is `Z_METADATA.Z_UUID`, and `Z_PK` is the row's key (TopoText's `NoteStore` article).
// The mapping is exact: a row is found by its UUID or by its key, never by its title or date.

/// What a Notes identifier names.
enum NotesIDKind: Sendable, Equatable {
    case note
    case folder
    case attachment

    /// The Core Data entity, which is also the middle part of a script id.
    var entityName: String {
        switch self {
        case .note: "ICNote"
        case .folder: "ICFolder"
        case .attachment: "ICAttachment"
        }
    }

    /// What the kind is called in a message.
    var label: String {
        switch self {
        case .note: "note"
        case .folder: "folder"
        case .attachment: "attachment"
        }
    }
}

/// A scripting id, `x-coredata://<store UUID>/ICNote/p<Z_PK>`, taken apart.
struct NotesScriptID: Equatable, Sendable {
    static let prefix = "x-coredata://"

    var storeUUID: String
    var kind: NotesIDKind
    var primaryKey: Int64

    init(storeUUID: String, kind: NotesIDKind, primaryKey: Int64) {
        self.storeUUID = storeUUID
        self.kind = kind
        self.primaryKey = primaryKey
    }

    /// Parses the exact form that Notes reports for a note or a folder, or returns `nil`.
    init?(_ text: String) {
        guard text.hasPrefix(Self.prefix) else { return nil }
        let parts = text.dropFirst(Self.prefix.count).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 3, !parts[0].isEmpty, parts[0].allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }),
            let kind = [NotesIDKind.note, .folder, .attachment].first(where: { $0.entityName == parts[1] }),
            parts[2].hasPrefix("p"), parts[2].count > 1, parts[2].dropFirst().allSatisfy(\.isASCII),
            parts[2].dropFirst().allSatisfy(\.isNumber),
            let key = Int64(parts[2].dropFirst())
        else { return nil }
        self.init(storeUUID: String(parts[0]), kind: kind, primaryKey: key)
    }

    var description: String {
        "\(Self.prefix)\(storeUUID)/\(kind.entityName)/p\(primaryKey)"
    }
}

/// Why an identifier could not be translated.
enum NotesIDMapperError: ClientReadableError, Equatable {
    /// The database can't be read, and the Notes app bridge isn't available either.
    case unavailable(String)

    var errorDescription: String? {
        switch self {
        case .unavailable(let reason):
            return "Notes' two kinds of id can't be translated right now: \(reason)"
        }
    }
}

/// Translates between a note's or folder's database UUID and its scripting id.
protocol NotesIDMapping: Sendable {
    /// The scripting ids of the rows with these UUIDs, keyed by uppercased UUID.
    /// A UUID that no row has is left out. Throws when the database can't be read.
    func scriptIDs(forUUIDs uuids: [String], kind: NotesIDKind) async throws -> [String: String]

    /// The UUIDs of the rows with these scripting ids, keyed by the scripting id as given.
    /// A scripting id that no row has, or that is not in the database's own form, is left out.
    func uuids(forScriptIDs ids: [String]) async throws -> [String: String]

    /// The UUIDs as the database stores them, keyed by uppercased UUID. A UUID that no row has is left out.
    ///
    /// Older notes and folders keep a lowercase UUID, and TopoText's lookups compare it exactly, so a UUID
    /// has to be put in the stored spelling before it is given to them.
    func storedUUIDs(forUUIDs uuids: [String], kind: NotesIDKind) async throws -> [String: String]

    /// The identifiers of the rows with these numeric keys (`Z_PK`), keyed by key. A key that no row of
    /// the kind has is left out. Throws when the keys can't be translated.
    func resolvedPrimaryKeys(_ keys: [Int64], kind: NotesIDKind) async throws -> [Int64: NotesResolved]

    /// The scripting ids of every folder whose stored identifier is exactly `identifier`. An account's own
    /// folders have one that is not a UUID (`DefaultFolder-CloudKit`), and each account can have its own,
    /// so there can be more than one. Throws when the database can't be read.
    func folderScriptIDs(forStoredIdentifier identifier: String) async throws -> [String]
}

extension NotesIDMapping {
    func storedUUIDs(forUUIDs uuids: [String], kind: NotesIDKind) async throws -> [String: String] {
        let scripts = try await scriptIDs(forUUIDs: uuids, kind: kind)
        let stored = try await self.uuids(forScriptIDs: Array(Set(scripts.values)))
        return scripts.compactMapValues { stored[$0] }
    }

    /// Numeric keys are the database's own, so only a mapper that reads the database can translate
    /// them. A mapper that can't says so, as `NoNotesIDMapper` does for every translation.
    func resolvedPrimaryKeys(_ keys: [Int64], kind: NotesIDKind) async throws -> [Int64: NotesResolved] {
        throw NotesIDMapperError.unavailable("numeric ids can't be translated here")
    }

    /// Through `scriptIDs`, which finds one folder at most, so a mapper that reads the database answers itself.
    func folderScriptIDs(forStoredIdentifier identifier: String) async throws -> [String] {
        let found = try await scriptIDs(forUUIDs: [identifier], kind: .folder)
        return found[identifier.uppercased()].map { [$0] } ?? []
    }
}

// MARK: - The database

/// Reads the translation from the Notes database, through the person's grant of access to its folder.
struct NotesDatabaseIDMapper: NotesIDMapping {
    /// Runs a read inside the grant of access to the Notes folder.
    typealias FolderAccess =
        @Sendable (_ read: @Sendable (URL) throws -> [String: String]) async throws -> [String: String]

    let access: FolderAccess

    func scriptIDs(forUUIDs uuids: [String], kind: NotesIDKind) async throws -> [String: String] {
        let wanted = Set(uuids.map { $0.uppercased() })
        guard !wanted.isEmpty else { return [:] }
        return try await access { folder in
            try NotesIDTable.scriptIDs(
                databaseAt: folder.appendingPathComponent(NotesIDTable.databaseFileName),
                uuids: wanted,
                kind: kind
            )
        }
    }

    func uuids(forScriptIDs ids: [String]) async throws -> [String: String] {
        let parsed = Dictionary(ids.compactMap { id in NotesScriptID(id).map { (id, $0) } }) { first, _ in first }
        guard !parsed.isEmpty else { return [:] }
        return try await access { folder in
            try NotesIDTable.uuids(
                databaseAt: folder.appendingPathComponent(NotesIDTable.databaseFileName),
                scriptIDs: parsed
            )
        }
    }

    func resolvedPrimaryKeys(_ keys: [Int64], kind: NotesIDKind) async throws -> [Int64: NotesResolved] {
        let wanted = Set(keys)
        guard !wanted.isEmpty else { return [:] }
        // The folder access this mapper is built on carries [String: String] rows, so the
        // numeric keys travel through it as their decimal text; the UUIDs are then read back
        // by scripting id, as `storedUUIDs` reads them.
        let scripts = try await access { folder in
            try NotesIDTable.resolvedPrimaryKeys(
                databaseAt: folder.appendingPathComponent(NotesIDTable.databaseFileName),
                primaryKeys: wanted,
                kind: kind
            ).mapValues(\.scriptID).reduce(into: [:]) { partial, entry in
                partial[String(entry.key)] = entry.value
            }
        }
        guard !scripts.isEmpty else { return [:] }
        let uuids = try await uuids(forScriptIDs: Array(scripts.values))
        var found: [Int64: NotesResolved] = [:]
        for (text, scriptID) in scripts {
            guard let key = Int64(text) else { continue }
            found[key] = NotesResolved(scriptID: scriptID, uuid: uuids[scriptID])
        }
        return found
    }

    func folderScriptIDs(forStoredIdentifier identifier: String) async throws -> [String] {
        guard !identifier.isEmpty else { return [] }
        let found = try await access { folder in
            let ids = try NotesIDTable.folderScriptIDs(
                databaseAt: folder.appendingPathComponent(NotesIDTable.databaseFileName),
                storedIdentifier: identifier
            )
            return Dictionary(uniqueKeysWithValues: ids.enumerated().map { (String($0.offset), $0.element) })
        }
        return found.sorted { (Int($0.key) ?? 0) < (Int($1.key) ?? 0) }.map(\.value)
    }
}

/// The queries of the translation, against one database file, opened read-only.
enum NotesIDTable {
    static let databaseFileName = "NoteStore.sqlite"
    private static let chunkSize = 200

    static func scriptIDs(databaseAt url: URL, uuids: Set<String>, kind: NotesIDKind) throws -> [String: String] {
        try withConnection(url) { connection in
            guard let store = try storeUUID(connection), let entity = try entity(named: kind.entityName, connection)
            else { return [:] }
            var found: [String: String] = [:]
            for chunk in Array(uuids).chunked(into: chunkSize) {
                let marks = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                try run(
                    connection,
                    "SELECT Z_PK, ZIDENTIFIER FROM ZICCLOUDSYNCINGOBJECT WHERE Z_ENT = ? AND UPPER(ZIDENTIFIER) IN (\(marks))",
                    [.integer(entity)] + chunk.map { .text($0) }
                ) { statement in
                    guard let uuid = text(statement, 1) else { return }
                    let key = sqlite3_column_int64(statement, 0)
                    found[uuid.uppercased()] = NotesScriptID(storeUUID: store, kind: kind, primaryKey: key).description
                }
            }
            return found
        }
    }

    /// The scripting ids of the folders, not marked for deletion, whose stored identifier is exactly `storedIdentifier`.
    static func folderScriptIDs(databaseAt url: URL, storedIdentifier: String) throws -> [String] {
        try withConnection(url) { connection in
            guard let store = try storeUUID(connection),
                let entity = try entity(named: NotesIDKind.folder.entityName, connection)
            else { return [] }
            var found: [String] = []
            try run(
                connection,
                """
                SELECT Z_PK FROM ZICCLOUDSYNCINGOBJECT
                WHERE Z_ENT = ? AND ZIDENTIFIER = ? AND IFNULL(ZMARKEDFORDELETION, 0) = 0 ORDER BY Z_PK
                """,
                [.integer(entity), .text(storedIdentifier)]
            ) { statement in
                found.append(
                    NotesScriptID(storeUUID: store, kind: .folder, primaryKey: sqlite3_column_int64(statement, 0))
                        .description
                )
            }
            return found
        }
    }

    /// - Parameter scriptIDs: The parsed ids, keyed by the text the caller gave.
    static func uuids(databaseAt url: URL, scriptIDs: [String: NotesScriptID]) throws -> [String: String] {
        try withConnection(url) { connection in
            guard let store = try storeUUID(connection) else { return [:] }
            var found: [String: String] = [:]
            for kind in [NotesIDKind.note, .folder] {
                // An id from another database, such as a restored backup's, names nothing here.
                let own = scriptIDs.filter {
                    $0.value.kind == kind && $0.value.storeUUID.uppercased() == store.uppercased()
                }
                guard !own.isEmpty, let entity = try entity(named: kind.entityName, connection) else { continue }
                let byKey = Dictionary(grouping: own.keys, by: { own[$0]!.primaryKey })
                for chunk in Array(byKey.keys).chunked(into: chunkSize) {
                    let marks = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                    try run(
                        connection,
                        "SELECT Z_PK, ZIDENTIFIER FROM ZICCLOUDSYNCINGOBJECT WHERE Z_ENT = ? AND Z_PK IN (\(marks))",
                        [.integer(entity)] + chunk.map { .integer($0) }
                    ) { statement in
                        guard let uuid = text(statement, 1) else { return }
                        for given in byKey[sqlite3_column_int64(statement, 0)] ?? [] { found[given] = uuid }
                    }
                }
            }
            return found
        }
    }

    /// The identifiers of the rows with these numeric keys: each key's UUID (`ZIDENTIFIER`, when the
    /// row has one) and its scripting id, built from the store UUID and the key as `scriptIDs` builds
    /// it (`x-coredata://<store>/ICNote/p<key>`). A key that no row of the kind has is left out.
    ///
    /// The Notes engine's export named notes and folders by these keys alone (a string of digits, or
    /// an integer `folderId`), so its callers need this translation to keep working.
    static func resolvedPrimaryKeys(
        databaseAt url: URL,
        primaryKeys: Set<Int64>,
        kind: NotesIDKind
    ) throws -> [Int64: NotesResolved] {
        try withConnection(url) { connection in
            guard let store = try storeUUID(connection), let entity = try entity(named: kind.entityName, connection)
            else { return [:] }
            var found: [Int64: NotesResolved] = [:]
            for chunk in Array(primaryKeys).chunked(into: chunkSize) {
                let marks = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                try run(
                    connection,
                    "SELECT Z_PK, ZIDENTIFIER FROM ZICCLOUDSYNCINGOBJECT WHERE Z_ENT = ? AND Z_PK IN (\(marks))",
                    [.integer(entity)] + chunk.map { .integer($0) }
                ) { statement in
                    let key = sqlite3_column_int64(statement, 0)
                    found[key] = NotesResolved(
                        scriptID: NotesScriptID(storeUUID: store, kind: kind, primaryKey: key).description,
                        uuid: text(statement, 1)
                    )
                }
            }
            return found
        }
    }

    /// The uppercased UUIDs of the shared notes: those that carry a share of their own, and those
    /// in a folder that does, at any depth.
    static func sharedNoteUUIDs(databaseAt url: URL) throws -> Set<String> {
        try withConnection(url) { connection in
            guard let note = try entity(named: NotesIDKind.note.entityName, connection),
                let folder = try entity(named: NotesIDKind.folder.entityName, connection)
            else {
                throw NotesIDMapperError.unavailable("the Notes database has an unexpected layout")
            }
            var found: Set<String> = []
            // UNION, not UNION ALL, so that folders whose parents form a loop end the recursion.
            try run(
                connection,
                """
                WITH RECURSIVE shared(folder) AS (
                    SELECT Z_PK FROM ZICCLOUDSYNCINGOBJECT WHERE Z_ENT = ?1 AND ZSERVERSHAREDATA IS NOT NULL
                    UNION
                    SELECT child.Z_PK FROM ZICCLOUDSYNCINGOBJECT child
                    JOIN shared ON child.ZPARENT = shared.folder WHERE child.Z_ENT = ?1
                )
                SELECT ZIDENTIFIER FROM ZICCLOUDSYNCINGOBJECT
                WHERE Z_ENT = ?2 AND ZIDENTIFIER IS NOT NULL
                    AND (ZSERVERSHAREDATA IS NOT NULL OR ZFOLDER IN (SELECT folder FROM shared))
                """,
                [.integer(folder), .integer(note)]
            ) { statement in
                if let uuid = text(statement, 0) { found.insert(uuid.uppercased()) }
            }
            return found
        }
    }

    /// The uppercased UUIDs of the Quick Notes: the notes whose `ZISSYSTEMPAPER` flag is set.
    /// Throws when the database has no such column (a Notes version without Quick Notes).
    static func quickNoteUUIDs(databaseAt url: URL) throws -> Set<String> {
        try withConnection(url) { connection in
            guard let note = try entity(named: NotesIDKind.note.entityName, connection) else {
                throw NotesIDMapperError.unavailable("the Notes database has an unexpected layout")
            }
            var found: Set<String> = []
            try run(
                connection,
                "SELECT ZIDENTIFIER FROM ZICCLOUDSYNCINGOBJECT WHERE Z_ENT = ? AND ZIDENTIFIER IS NOT NULL AND ZISSYSTEMPAPER = 1",
                [.integer(note)]
            ) { statement in
                if let uuid = text(statement, 0) { found.insert(uuid.uppercased()) }
            }
            return found
        }
    }

    /// A note's stored contents, still compressed. An edit can leave an older row behind, so this takes the newest.
    static func noteData(databaseAt url: URL, uuid: String) throws -> Data? {
        try withConnection(url) { connection in
            guard let note = try entity(named: NotesIDKind.note.entityName, connection) else {
                throw NotesIDMapperError.unavailable("the Notes database has an unexpected layout")
            }
            var found: Data?
            try run(
                connection,
                """
                SELECT d.ZDATA FROM ZICNOTEDATA d JOIN ZICCLOUDSYNCINGOBJECT n ON d.ZNOTE = n.Z_PK
                WHERE n.Z_ENT = ? AND UPPER(n.ZIDENTIFIER) = ? ORDER BY d.Z_PK DESC LIMIT 1
                """,
                [.integer(note), .text(uuid.uppercased())]
            ) { statement in
                guard let bytes = sqlite3_column_blob(statement, 0) else { return }
                found = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
            }
            return found
        }
    }

    /// When the note was last opened in Notes, or nil when it never was. Throws when the database has no such column.
    static func lastViewed(databaseAt url: URL, uuid: String) throws -> Date? {
        try withConnection(url) { connection in
            guard let note = try entity(named: NotesIDKind.note.entityName, connection) else {
                throw NotesIDMapperError.unavailable("the Notes database has an unexpected layout")
            }
            var found: Date?
            try run(
                connection,
                "SELECT ZLASTVIEWEDMODIFICATIONDATE FROM ZICCLOUDSYNCINGOBJECT WHERE Z_ENT = ? AND UPPER(ZIDENTIFIER) = ? AND ZLASTVIEWEDMODIFICATIONDATE IS NOT NULL",
                [.integer(note), .text(uuid.uppercased())]
            ) { statement in
                let seconds = sqlite3_column_double(statement, 0)
                // Notes' model fills in this 1983 date for a note that nobody has opened.
                if seconds != -541_228_980 { found = Date(timeIntervalSinceReferenceDate: seconds) }
            }
            return found
        }
    }

    /// The locked (password-protected) notes that have no folder, newest first: abandoned
    /// drafts no folder-scoped listing reaches, which the Notes engine's `locked` command
    /// lists from these rows directly. A note in Recently Deleted keeps its folder, so it
    /// is not one of these. Throws when the database has no such columns.
    static func lockedFolderlessNotes(databaseAt url: URL) throws -> [NotesLockedFolderlessNote] {
        try withConnection(url) { connection in
            guard let note = try entity(named: NotesIDKind.note.entityName, connection) else {
                throw NotesIDMapperError.unavailable("the Notes database has an unexpected layout")
            }
            var found: [NotesLockedFolderlessNote] = []
            try run(
                connection,
                """
                SELECT ZIDENTIFIER, ZTITLE1, ZFALLBACKTITLE, ZSNIPPET, ZCREATIONDATE3, ZMODIFICATIONDATE1,
                    ZPASSWORDHINT
                FROM ZICCLOUDSYNCINGOBJECT
                WHERE Z_ENT = ? AND ZIDENTIFIER IS NOT NULL AND ZFOLDER IS NULL
                    AND COALESCE(ZISPASSWORDPROTECTED, 0) = 1
                ORDER BY ZMODIFICATIONDATE1 DESC
                """,
                [.integer(note)]
            ) { statement in
                guard let uuid = text(statement, 0) else { return }
                let title = nonEmpty(text(statement, 1)) ?? nonEmpty(text(statement, 2)) ?? ""
                found.append(
                    NotesLockedFolderlessNote(
                        identifier: uuid,
                        title: title,
                        snippet: nonEmpty(text(statement, 3)),
                        created: date(statement, 4),
                        modified: date(statement, 5),
                        passwordHint: nonEmpty(text(statement, 6))
                    )
                )
            }
            return found
        }
    }

    /// The tombstoned notes: notes marked for deletion, pending permanent deletion and
    /// hidden in Notes.app, newest first. No listing reaches them, which is why the Notes
    /// engine's `trash --all` (and `notes --include-deleted`) reads these rows directly.
    /// Throws when the database has no such columns.
    static func tombstonedNotes(databaseAt url: URL) throws -> [NotesTombstonedNote] {
        try withConnection(url) { connection in
            guard let note = try entity(named: NotesIDKind.note.entityName, connection) else {
                throw NotesIDMapperError.unavailable("the Notes database has an unexpected layout")
            }
            var found: [NotesTombstonedNote] = []
            try run(
                connection,
                """
                SELECT n.ZIDENTIFIER, n.ZTITLE1, n.ZFALLBACKTITLE, n.ZSNIPPET, n.ZCREATIONDATE3,
                    n.ZMODIFICATIONDATE1, folder.ZTITLE2, COALESCE(n.ZISPASSWORDPROTECTED, 0)
                FROM ZICCLOUDSYNCINGOBJECT n
                LEFT JOIN ZICCLOUDSYNCINGOBJECT folder ON folder.Z_PK = n.ZFOLDER
                WHERE n.Z_ENT = ? AND n.ZIDENTIFIER IS NOT NULL
                    AND COALESCE(n.ZMARKEDFORDELETION, 0) = 1
                ORDER BY n.ZMODIFICATIONDATE1 DESC
                """,
                [.integer(note)]
            ) { statement in
                guard let uuid = text(statement, 0) else { return }
                let title = nonEmpty(text(statement, 1)) ?? nonEmpty(text(statement, 2)) ?? ""
                found.append(
                    NotesTombstonedNote(
                        identifier: uuid,
                        title: title,
                        snippet: nonEmpty(text(statement, 3)),
                        created: date(statement, 4),
                        modified: date(statement, 5),
                        folderTitle: nonEmpty(text(statement, 6)),
                        isLocked: sqlite3_column_int64(statement, 7) != 0
                    )
                )
            }
            return found
        }
    }

    /// The uppercased UUIDs of the shared folders: those that carry a share of their own, and every
    /// folder inside one, at any depth. A folder that only holds a shared note is not shared.
    static func sharedFolderUUIDs(databaseAt url: URL) throws -> Set<String> {
        try withConnection(url) { connection in
            guard let folder = try entity(named: NotesIDKind.folder.entityName, connection) else {
                throw NotesIDMapperError.unavailable("the Notes database has an unexpected layout")
            }
            var found: Set<String> = []
            // UNION, not UNION ALL, so that folders whose parents form a loop end the recursion.
            try run(
                connection,
                """
                WITH RECURSIVE shared(folder) AS (
                    SELECT Z_PK FROM ZICCLOUDSYNCINGOBJECT WHERE Z_ENT = ?1 AND ZSERVERSHAREDATA IS NOT NULL
                    UNION
                    SELECT child.Z_PK FROM ZICCLOUDSYNCINGOBJECT child
                    JOIN shared ON child.ZPARENT = shared.folder WHERE child.Z_ENT = ?1
                )
                SELECT ZIDENTIFIER FROM ZICCLOUDSYNCINGOBJECT
                WHERE Z_PK IN (SELECT folder FROM shared) AND ZIDENTIFIER IS NOT NULL
                """,
                [.integer(folder)]
            ) { statement in
                if let uuid = text(statement, 0) { found.insert(uuid.uppercased()) }
            }
            return found
        }
    }

    /// The notes and folders that TopoText lists but Notes itself hides: notes still waiting for their
    /// first iCloud download, notes that Math Notes or Calculator keep, and hidden note containers (folder
    /// type 3). Quick Notes and call recordings are not hidden: beside their own views, the Notes sidebar
    /// counts them in their folder, in All iCloud, and in Shared (seen on macOS 27.4). A column this Notes
    /// version lacks hides nothing.
    static func visibility(databaseAt url: URL) throws -> NotesVisibility {
        try withConnection(url) { connection in
            guard let note = try entity(named: NotesIDKind.note.entityName, connection),
                let folder = try entity(named: NotesIDKind.folder.entityName, connection)
            else {
                throw NotesIDMapperError.unavailable("the Notes database has an unexpected layout")
            }
            let has = try columns(connection)
            let hidden = hiddenNoteCondition(has)
            var result = NotesVisibility()
            // The same rows TopoText counts in a folder: an identifier, a title, a folder, not marked.
            try run(
                connection,
                """
                SELECT n.ZIDENTIFIER, f.ZIDENTIFIER
                FROM ZICCLOUDSYNCINGOBJECT n
                JOIN ZICCLOUDSYNCINGOBJECT f ON f.Z_PK = n.ZFOLDER
                WHERE n.Z_ENT = ? AND n.ZIDENTIFIER IS NOT NULL AND COALESCE(n.ZMARKEDFORDELETION, 0) = 0
                    AND n.ZTITLE1 IS NOT NULL AND \(hidden)
                """,
                [.integer(note)]
            ) { statement in
                guard let uuid = text(statement, 0) else { return }
                result.hiddenNotes.insert(uuid.uppercased())
                if let folderUUID = text(statement, 1) {
                    result.uncountedNotesByFolder[folderUUID.uppercased(), default: 0] += 1
                }
            }
            try run(
                connection,
                """
                SELECT ZIDENTIFIER FROM ZICCLOUDSYNCINGOBJECT
                WHERE Z_ENT = ? AND ZIDENTIFIER IS NOT NULL AND COALESCE(ZFOLDERTYPE, 0) = 3
                """,
                [.integer(folder)]
            ) { statement in
                if let uuid = text(statement, 0) { result.hiddenFolders.insert(uuid.uppercased()) }
            }
            return result
        }
    }

    /// The attachment rows of notes that Notes has not marked for deletion, each note's in row order
    /// (creation order), keyed by the note's uppercased UUID. Unlike a note's body, the rows include the
    /// children of a container: the images of a gallery or scan, whose `parentIdentifier` names it.
    /// - Parameter noteUUIDs: The notes to read, or nil for every note.
    static func attachmentRecords(
        databaseAt url: URL,
        noteUUIDs: Set<String>?
    ) throws -> [String: [NotesAttachmentRecord]] {
        try withConnection(url) { connection in
            guard let note = try entity(named: NotesIDKind.note.entityName, connection),
                let attachment = try entity(named: NotesIDKind.attachment.entityName, connection)
            else {
                throw NotesIDMapperError.unavailable("the Notes database has an unexpected layout")
            }
            let hasParent = try columns(connection).contains("ZPARENTATTACHMENT")
            let parentJoin =
                hasParent
                ? "LEFT JOIN ZICCLOUDSYNCINGOBJECT p ON p.Z_PK = a.ZPARENTATTACHMENT AND p.Z_ENT = ?2" : ""
            let sql = """
                SELECT a.Z_PK, a.ZIDENTIFIER, a.ZTYPEUTI, \(hasParent ? "p.ZIDENTIFIER" : "NULL"), n.ZIDENTIFIER
                FROM ZICCLOUDSYNCINGOBJECT a
                JOIN ZICCLOUDSYNCINGOBJECT n ON n.Z_PK = a.ZNOTE AND n.Z_ENT = ?1
                \(parentJoin)
                WHERE a.Z_ENT = ?2 AND a.ZIDENTIFIER IS NOT NULL AND COALESCE(a.ZMARKEDFORDELETION, 0) = 0
                """
            var found: [String: [NotesAttachmentRecord]] = [:]
            func collect(_ statement: OpaquePointer) {
                guard let identifier = text(statement, 1), let noteUUID = text(statement, 4) else { return }
                found[noteUUID.uppercased(), default: []].append(
                    NotesAttachmentRecord(
                        identifier: identifier,
                        primaryKey: sqlite3_column_int64(statement, 0),
                        typeIdentifier: text(statement, 2),
                        parentIdentifier: text(statement, 3)
                    )
                )
            }
            let entities: [Binding] = [.integer(note), .integer(attachment)]
            if let noteUUIDs {
                for chunk in Array(noteUUIDs).chunked(into: chunkSize) {
                    let marks = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                    try run(
                        connection,
                        sql + " AND UPPER(n.ZIDENTIFIER) IN (\(marks)) ORDER BY a.Z_PK",
                        entities + chunk.map { .text($0.uppercased()) },
                        row: collect
                    )
                }
            } else {
                try run(connection, sql + " ORDER BY a.Z_PK", entities, row: collect)
            }
            return found
        }
    }

    /// The password hints of the locked notes that have one, by the note's uppercased UUID.
    static func passwordHints(databaseAt url: URL) throws -> [String: String] {
        try withConnection(url) { connection in
            guard let note = try entity(named: NotesIDKind.note.entityName, connection) else {
                throw NotesIDMapperError.unavailable("the Notes database has an unexpected layout")
            }
            var found: [String: String] = [:]
            try run(
                connection,
                """
                SELECT ZIDENTIFIER, ZPASSWORDHINT FROM ZICCLOUDSYNCINGOBJECT
                WHERE Z_ENT = ? AND ZIDENTIFIER IS NOT NULL AND COALESCE(ZISPASSWORDPROTECTED, 0) = 1
                """,
                [.integer(note)]
            ) { statement in
                if let uuid = text(statement, 0), let hint = nonEmpty(text(statement, 1)) {
                    found[uuid.uppercased()] = hint
                }
            }
            return found
        }
    }

    /// Library totals that no listing gives: attachments as Notes shows them (rows not marked for deletion,
    /// in a note that is not, children of a gallery or recording left out), media files, and notes with a
    /// checklist outside Recently Deleted (nil when this Notes version has no checklist flag).
    static func libraryTotals(databaseAt url: URL) throws -> NotesLibraryTotals {
        try withConnection(url) { connection in
            guard let note = try entity(named: NotesIDKind.note.entityName, connection),
                let attachment = try entity(named: NotesIDKind.attachment.entityName, connection)
            else {
                throw NotesIDMapperError.unavailable("the Notes database has an unexpected layout")
            }
            let has = try columns(connection)
            var totals = NotesLibraryTotals()
            let topLevel = has.contains("ZPARENTATTACHMENT") ? "AND a.ZPARENTATTACHMENT IS NULL" : ""
            try run(
                connection,
                """
                SELECT COUNT(*) FROM ZICCLOUDSYNCINGOBJECT a
                JOIN ZICCLOUDSYNCINGOBJECT n ON n.Z_PK = a.ZNOTE AND n.Z_ENT = ?1
                WHERE a.Z_ENT = ?2 AND COALESCE(a.ZMARKEDFORDELETION, 0) = 0
                    AND COALESCE(n.ZMARKEDFORDELETION, 0) = 0 \(topLevel)
                """,
                [.integer(note), .integer(attachment)]
            ) { totals.attachments = Int(sqlite3_column_int64($0, 0)) }
            if let media = try entity(named: "ICMedia", connection) {
                try run(
                    connection,
                    "SELECT COUNT(*) FROM ZICCLOUDSYNCINGOBJECT WHERE Z_ENT = ? AND COALESCE(ZMARKEDFORDELETION, 0) = 0",
                    [.integer(media)]
                ) { totals.mediaFiles = Int(sqlite3_column_int64($0, 0)) }
            }
            if has.contains("ZHASCHECKLIST") {
                try run(
                    connection,
                    """
                    SELECT COUNT(*) FROM ZICCLOUDSYNCINGOBJECT n
                    JOIN ZICCLOUDSYNCINGOBJECT f ON f.Z_PK = n.ZFOLDER
                    WHERE n.Z_ENT = ? AND n.ZIDENTIFIER IS NOT NULL AND COALESCE(n.ZMARKEDFORDELETION, 0) = 0
                        AND n.ZTITLE1 IS NOT NULL AND COALESCE(n.ZHASCHECKLIST, 0) = 1
                        AND NOT (COALESCE(f.ZFOLDERTYPE, 0) = 1 OR COALESCE(f.ZIDENTIFIER, '') LIKE 'TrashFolder%')
                    """,
                    [.integer(note)]
                ) { totals.checklistNotes = Int(sqlite3_column_int64($0, 0)) }
            }
            return totals
        }
    }

    /// The notes in a folder that have no stored title, newest first: Notes has not computed one,
    /// so TopoText, which lists only titled notes, never reaches them. Hidden notes (see `visibility`)
    /// and rows marked for deletion are left out. Throws when the database has no such columns.
    static func untitledNotes(databaseAt url: URL) throws -> [NotesUntitledNote] {
        try withConnection(url) { connection in
            guard let note = try entity(named: NotesIDKind.note.entityName, connection) else {
                throw NotesIDMapperError.unavailable("the Notes database has an unexpected layout")
            }
            let has = try columns(connection)
            let hidden = hiddenNoteCondition(has)
            var found: [NotesUntitledNote] = []
            try run(
                connection,
                """
                SELECT n.ZIDENTIFIER, n.ZFALLBACKTITLE, n.ZSNIPPET, n.ZCREATIONDATE3, n.ZMODIFICATIONDATE1,
                    f.ZIDENTIFIER, f.ZTITLE2, COALESCE(n.ZISPASSWORDPROTECTED, 0),
                    (COALESCE(f.ZFOLDERTYPE, 0) = 1 OR COALESCE(f.ZIDENTIFIER, '') LIKE 'TrashFolder%')
                FROM ZICCLOUDSYNCINGOBJECT n
                JOIN ZICCLOUDSYNCINGOBJECT f ON f.Z_PK = n.ZFOLDER
                WHERE n.Z_ENT = ? AND n.ZIDENTIFIER IS NOT NULL AND COALESCE(n.ZMARKEDFORDELETION, 0) = 0
                    AND n.ZTITLE1 IS NULL AND NOT \(hidden)
                ORDER BY n.ZMODIFICATIONDATE1 DESC
                """,
                [.integer(note)]
            ) { statement in
                guard let uuid = text(statement, 0) else { return }
                found.append(
                    NotesUntitledNote(
                        identifier: uuid,
                        title: nonEmpty(text(statement, 1)) ?? "",
                        snippet: nonEmpty(text(statement, 2)),
                        created: date(statement, 3),
                        modified: date(statement, 4),
                        folderIdentifier: text(statement, 5),
                        folderTitle: nonEmpty(text(statement, 6)),
                        isLocked: sqlite3_column_int64(statement, 7) != 0,
                        isRecentlyDeleted: sqlite3_column_int64(statement, 8) != 0
                    )
                )
            }
            return found
        }
    }

    private static func nonEmpty(_ text: String?) -> String? {
        guard let text, !text.isEmpty else { return nil }
        return text
    }

    /// The Core Data timestamp in a column (seconds since 2001-01-01), or nil when unset.
    private static func date(_ statement: OpaquePointer?, _ column: Int32) -> Date? {
        guard let statement, sqlite3_column_type(statement, column) != SQLITE_NULL else { return nil }
        return Date(timeIntervalSinceReferenceDate: sqlite3_column_double(statement, column))
    }

    /// The folder with this key and every folder inside it that isn't marked for deletion, the folder first and
    /// then by depth. Empty when no folder has the key.
    static func folderTree(databaseAt url: URL, primaryKey: Int64) throws -> [NotesFolderRecord] {
        try withConnection(url) { connection in
            guard let folder = try entity(named: NotesIDKind.folder.entityName, connection) else {
                throw NotesIDMapperError.unavailable("the Notes database has an unexpected layout")
            }
            var records: [NotesFolderRecord] = []
            // The depth limit ends the recursion for folders whose parents form a loop.
            try run(
                connection,
                """
                WITH RECURSIVE tree(pk, depth) AS (
                    SELECT Z_PK, 0 FROM ZICCLOUDSYNCINGOBJECT WHERE Z_PK = ?1 AND Z_ENT = ?2
                    UNION
                    SELECT child.Z_PK, tree.depth + 1 FROM ZICCLOUDSYNCINGOBJECT child
                    JOIN tree ON child.ZPARENT = tree.pk
                    WHERE child.Z_ENT = ?2 AND IFNULL(child.ZMARKEDFORDELETION, 0) = 0 AND tree.depth < 20
                )
                SELECT f.ZIDENTIFIER, f.ZTITLE2, parent.ZIDENTIFIER, account.ZIDENTIFIER, IFNULL(f.ZFOLDERTYPE, 0),
                    f.ZSMARTFOLDERQUERYJSON IS NOT NULL, f.ZSERVERSHAREDATA IS NOT NULL,
                    IFNULL(f.ZMARKEDFORDELETION, 0), tree.depth
                FROM tree JOIN ZICCLOUDSYNCINGOBJECT f ON f.Z_PK = tree.pk
                LEFT JOIN ZICCLOUDSYNCINGOBJECT parent ON parent.Z_PK = f.ZPARENT AND parent.Z_ENT = ?2
                LEFT JOIN ZICCLOUDSYNCINGOBJECT account ON account.Z_PK = f.ZOWNER
                ORDER BY tree.depth, f.Z_PK
                """,
                [.integer(primaryKey), .integer(folder)]
            ) { statement in
                records.append(
                    NotesFolderRecord(
                        identifier: text(statement, 0) ?? "",
                        title: text(statement, 1) ?? "",
                        parentIdentifier: text(statement, 2),
                        accountIdentifier: text(statement, 3) ?? "",
                        folderType: sqlite3_column_int64(statement, 4),
                        isSmart: sqlite3_column_int64(statement, 5) != 0,
                        isShared: sqlite3_column_int64(statement, 6) != 0,
                        isMarkedForDeletion: sqlite3_column_int64(statement, 7) != 0,
                        depth: Int(sqlite3_column_int64(statement, 8))
                    )
                )
            }
            guard !records.isEmpty else { return [] }
            // A folder inside a shared folder is shared too.
            var sharedAbove = false
            try run(
                connection,
                """
                WITH RECURSIVE up(pk, depth) AS (
                    SELECT ZPARENT, 0 FROM ZICCLOUDSYNCINGOBJECT WHERE Z_PK = ?1
                    UNION
                    SELECT f.ZPARENT, up.depth + 1 FROM ZICCLOUDSYNCINGOBJECT f JOIN up ON f.Z_PK = up.pk
                    WHERE up.depth < 20
                )
                SELECT COUNT(*) FROM ZICCLOUDSYNCINGOBJECT f JOIN up ON f.Z_PK = up.pk
                WHERE f.Z_ENT = ?2 AND f.ZSERVERSHAREDATA IS NOT NULL
                """,
                [.integer(primaryKey), .integer(folder)]
            ) { statement in
                sharedAbove = sqlite3_column_int64(statement, 0) > 0
            }
            if sharedAbove { records[0].isShared = true }
            return records
        }
    }

    /// How many cloud objects (notes, folders, smart folders, attachments, and the rest) have local changes
    /// that wait to upload, read from the cloud state rows: an object waits while its current local version is
    /// ahead of the version last synced to iCloud. A state whose counters can't be compared is counted as
    /// unknown. Preview images are left out, because Notes uploads one inside its attachment's record and their
    /// counters never catch up. The query follows NotesCTL's `sync_status` (MIT). Throws when the database
    /// has no such counters.
    static func cloudStateCounts(databaseAt url: URL) throws -> NotesCloudStateCounts {
        try withConnection(url) { connection in
            var counts = NotesCloudStateCounts()
            try run(
                connection,
                """
                SELECT entity.Z_NAME,
                    SUM(CASE WHEN comparable AND state.ZCURRENTLOCALVERSION > state.ZLATESTVERSIONSYNCEDTOCLOUD
                        THEN 1 ELSE 0 END),
                    SUM(CASE WHEN comparable THEN 0 ELSE 1 END)
                FROM (
                    SELECT state.*, (typeof(state.ZCURRENTLOCALVERSION) IN ('integer', 'real')
                        AND typeof(state.ZLATESTVERSIONSYNCEDTOCLOUD) IN ('integer', 'real')
                        AND state.ZCURRENTLOCALVERSION >= 0 AND state.ZLATESTVERSIONSYNCEDTOCLOUD >= 0) AS comparable
                    FROM ZICCLOUDSTATE state
                ) state
                JOIN ZICCLOUDSYNCINGOBJECT object ON object.ZCLOUDSTATE = state.Z_PK
                LEFT JOIN Z_PRIMARYKEY entity ON entity.Z_ENT = object.Z_ENT
                WHERE entity.Z_NAME IS NULL OR entity.Z_NAME != 'ICAttachmentPreviewImage'
                GROUP BY entity.Z_NAME
                """,
                []
            ) { statement in
                let kind = NotesCloudStateCounts.kind(ofEntity: text(statement, 0))
                counts.pending[kind, default: 0] += Int(sqlite3_column_int64(statement, 1))
                counts.unknown[kind, default: 0] += Int(sqlite3_column_int64(statement, 2))
            }
            return counts
        }
    }

    // MARK: SQLite

    private enum Binding {
        case integer(Int64)
        case text(String)
    }

    private static func storeUUID(_ connection: OpaquePointer) throws -> String? {
        var uuid: String?
        try run(connection, "SELECT Z_UUID FROM Z_METADATA LIMIT 1", []) { uuid = text($0, 0) }
        guard let uuid, !uuid.isEmpty else { return nil }
        return uuid
    }

    private static func entity(named name: String, _ connection: OpaquePointer) throws -> Int64? {
        var number: Int64?
        try run(connection, "SELECT Z_ENT FROM Z_PRIMARYKEY WHERE Z_NAME = ?", [.text(name)]) {
            number = sqlite3_column_int64($0, 0)
        }
        return number
    }

    /// The SQL condition, over a note row `n`, for a note Notes hides: one still waiting for its first
    /// iCloud download, or one that Math Notes or Calculator keeps. A column this Notes version lacks
    /// hides nothing. It is never NULL, so it can be negated.
    private static func hiddenNoteCondition(_ columns: Set<String>) -> String {
        let fetch =
            columns.contains("ZNEEDSINITIALFETCHFROMCLOUD") ? "COALESCE(n.ZNEEDSINITIALFETCHFROMCLOUD, 0) = 1" : "0"
        let apps = "'com.apple.greyparrot', 'com.apple.calculator'"
        let host =
            columns.contains("ZHOSTAPPLICATIONIDENTIFIER")
            ? "COALESCE(n.ZHOSTAPPLICATIONIDENTIFIER, '') IN (\(apps))" : "0"
        return "(\(fetch) OR \(host))"
    }

    /// The columns of the object table, so a query can leave out one this Notes version lacks.
    private static func columns(_ connection: OpaquePointer) throws -> Set<String> {
        var names: Set<String> = []
        try run(connection, "PRAGMA table_info(ZICCLOUDSYNCINGOBJECT)", []) { statement in
            if let name = text(statement, 1) { names.insert(name.uppercased()) }
        }
        return names
    }

    private static func text(_ statement: OpaquePointer, _ column: Int32) -> String? {
        sqlite3_column_text(statement, column).map { String(cString: $0) }
    }

    private static func run(
        _ connection: OpaquePointer,
        _ sql: String,
        _ bindings: [Binding],
        row: (OpaquePointer) -> Void
    ) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(connection, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            sqlite3_finalize(statement)
            throw NotesIDMapperError.unavailable(
                "the Notes database has an unexpected layout (\(String(cString: sqlite3_errmsg(connection))))"
            )
        }
        defer { sqlite3_finalize(statement) }
        let transient = SQLiteHelpers.transient
        for (offset, binding) in bindings.enumerated() {
            switch binding {
            case .integer(let value): sqlite3_bind_int64(statement, Int32(offset + 1), value)
            case .text(let value): sqlite3_bind_text(statement, Int32(offset + 1), value, -1, transient)
            }
        }
        var result = sqlite3_step(statement)
        while result == SQLITE_ROW {
            row(statement)
            result = sqlite3_step(statement)
        }
        guard result == SQLITE_DONE else {
            throw NotesIDMapperError.unavailable(
                "the Notes database could not be read (\(String(cString: sqlite3_errmsg(connection))))"
            )
        }
    }

    /// Opens the database read-only, as TopoText does: in place, with a short busy timeout, and,
    /// when the folder is read-only and has no write-ahead log, reading the main file alone.
    private static func withConnection<T>(_ url: URL, _ body: (OpaquePointer) throws -> T) throws -> T {
        let connection = try open(url, immutable: false) ?? open(url, immutable: true)
        guard let connection else {
            throw NotesIDMapperError.unavailable("the Notes database can't be opened")
        }
        defer { sqlite3_close(connection) }
        sqlite3_busy_timeout(connection, 1000)
        return try body(connection)
    }

    private static func open(_ url: URL, immutable: Bool) throws -> OpaquePointer? {
        var filename = url.path
        var flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX
        if immutable {
            // Without a log, every record is in the main file. With one, it must be read through SQLite.
            guard !FileManager.default.fileExists(atPath: url.path + "-wal") else { return nil }
            var components = URLComponents()
            components.scheme = "file"
            components.path = url.path
            components.queryItems = [URLQueryItem(name: "immutable", value: "1")]
            guard let uri = components.string else { return nil }
            filename = uri
            flags |= SQLITE_OPEN_URI
        }
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw NotesIDMapperError.unavailable("the Notes database wasn't found")
        }
        var connection: OpaquePointer?
        guard sqlite3_open_v2(filename, &connection, flags, nil) == SQLITE_OK else {
            sqlite3_close(connection)
            return nil
        }
        // The first statement reads the file, so its failure means the file is not readable.
        var probe: OpaquePointer?
        let readable =
            sqlite3_prepare_v2(connection, "SELECT 1 FROM sqlite_master LIMIT 1", -1, &probe, nil) == SQLITE_OK
            && [SQLITE_ROW, SQLITE_DONE].contains(sqlite3_step(probe))
        sqlite3_finalize(probe)
        guard readable else {
            sqlite3_close(connection)
            return nil
        }
        return connection
    }
}

extension Array {
    fileprivate func chunked(into size: Int) -> [[Element]] {
        stride(from: 0, to: count, by: size).map { Array(self[$0 ..< Swift.min($0 + size, count)]) }
    }
}

// MARK: - The bridge

/// Translates note ids through the NotesShared bridge, which reports both ids of a note.
/// It reads notes only, and only while "Private Notes features" is on.
struct NotesBridgeIDMapper: NotesIDMapping {
    /// The scripting id and the UUID that Notes reports for a note named by either.
    typealias Lookup = @Sendable (_ id: String) async throws -> (scriptID: String?, uuid: String?)

    let isAvailable: @Sendable () -> Bool
    let lookup: Lookup

    static let live = NotesBridgeIDMapper(
        isAvailable: { NotesPrivate.isEnabled() },
        lookup: { id in
            let structure = try await NotesPrivate.run(tool: "notes_structure", arguments: ["id": id])
            return (structure["id"] as? String, structure["identifier"] as? String)
        }
    )

    func scriptIDs(forUUIDs uuids: [String], kind: NotesIDKind) async throws -> [String: String] {
        guard kind == .note, isAvailable() else {
            throw NotesIDMapperError.unavailable("the bridge can't translate this")
        }
        var found: [String: String] = [:]
        for uuid in Set(uuids.map { $0.uppercased() }) {
            if let script = try? await lookup(uuid).scriptID { found[uuid] = script }
        }
        return found
    }

    func uuids(forScriptIDs ids: [String]) async throws -> [String: String] {
        guard isAvailable() else { throw NotesIDMapperError.unavailable("Private Notes features are off") }
        var found: [String: String] = [:]
        for id in ids {
            guard let parsed = NotesScriptID(id), parsed.kind == .note else { continue }
            if let uuid = try? await lookup(id).uuid { found[id] = uuid }
        }
        return found
    }

    func resolvedPrimaryKeys(_ keys: [Int64], kind: NotesIDKind) async throws -> [Int64: NotesResolved] {
        guard kind == .note, isAvailable() else {
            throw NotesIDMapperError.unavailable("the bridge can't translate numeric ids")
        }
        var found: [Int64: NotesResolved] = [:]
        for key in Set(keys) {
            if let lookedUp = try? await lookup(String(key)), let script = lookedUp.scriptID {
                found[key] = NotesResolved(scriptID: script, uuid: lookedUp.uuid)
            }
        }
        return found
    }
}

/// Tries the database first, and the bridge only when the database can't be read.
struct FallbackNotesIDMapper: NotesIDMapping {
    let primary: any NotesIDMapping
    let fallback: any NotesIDMapping

    func scriptIDs(forUUIDs uuids: [String], kind: NotesIDKind) async throws -> [String: String] {
        do {
            return try await primary.scriptIDs(forUUIDs: uuids, kind: kind)
        } catch let first {
            do { return try await fallback.scriptIDs(forUUIDs: uuids, kind: kind) } catch { throw first }
        }
    }

    func uuids(forScriptIDs ids: [String]) async throws -> [String: String] {
        do {
            return try await primary.uuids(forScriptIDs: ids)
        } catch let first {
            do { return try await fallback.uuids(forScriptIDs: ids) } catch { throw first }
        }
    }

    func resolvedPrimaryKeys(_ keys: [Int64], kind: NotesIDKind) async throws -> [Int64: NotesResolved] {
        do {
            return try await primary.resolvedPrimaryKeys(keys, kind: kind)
        } catch let first {
            do { return try await fallback.resolvedPrimaryKeys(keys, kind: kind) } catch { throw first }
        }
    }

    func folderScriptIDs(forStoredIdentifier identifier: String) async throws -> [String] {
        do {
            return try await primary.folderScriptIDs(forStoredIdentifier: identifier)
        } catch let first {
            do { return try await fallback.folderScriptIDs(forStoredIdentifier: identifier) } catch { throw first }
        }
    }
}

/// Translates nothing, for a service that can't read the database.
struct NoNotesIDMapper: NotesIDMapping {
    func scriptIDs(forUUIDs uuids: [String], kind: NotesIDKind) async throws -> [String: String] {
        throw NotesIDMapperError.unavailable("no database is available")
    }
    func uuids(forScriptIDs ids: [String]) async throws -> [String: String] {
        throw NotesIDMapperError.unavailable("no database is available")
    }
    func resolvedPrimaryKeys(_ keys: [Int64], kind: NotesIDKind) async throws -> [Int64: NotesResolved] {
        throw NotesIDMapperError.unavailable("no database is available")
    }
}

// MARK: - Cloud state

/// The cloud objects that wait to upload, and those whose upload state can't be read, by kind
/// (`notes`, `folders`, `attachments`, `other`), as `NotesIDTable.cloudStateCounts` reads them.
struct NotesCloudStateCounts: Equatable, Sendable {
    var pending: [String: Int] = [:]
    var unknown: [String: Int] = [:]

    var pendingTotal: Int { pending.values.reduce(0, +) }
    var unknownTotal: Int { unknown.values.reduce(0, +) }

    /// The kind an entity name counts under. A smart folder is a folder.
    static func kind(ofEntity name: String?) -> String {
        switch name {
        case "ICNote": "notes"
        case "ICFolder": "folders"
        case "ICAttachment": "attachments"
        default: "other"
        }
    }
}

// MARK: - Folder trees

/// One locked note with no folder, as the Notes database records it.
struct NotesLockedFolderlessNote: Equatable, Sendable {
    /// The note's UUID as the database stores it (`ZIDENTIFIER`).
    var identifier: String
    /// Its stored title, or the fallback title when it has none; empty when neither.
    var title: String
    var snippet: String?
    var created: Date?
    var modified: Date?
    var passwordHint: String?
}

/// One tombstoned note (marked for deletion), as the Notes database records it.
struct NotesTombstonedNote: Equatable, Sendable {
    /// The note's UUID as the database stores it (`ZIDENTIFIER`).
    var identifier: String
    /// Its stored title, or the fallback title when it has none; empty when neither.
    var title: String
    var snippet: String?
    var created: Date?
    var modified: Date?
    /// The title of the folder the note was in, when the database names one.
    var folderTitle: String?
    /// Whether the note is locked with a password.
    var isLocked: Bool
}

/// What Notes hides of what TopoText lists, by uppercased UUID.
struct NotesVisibility: Equatable, Sendable {
    /// Notes waiting for their first iCloud download, and notes that Math Notes or Calculator keep.
    var hiddenNotes: Set<String> = []
    /// Hidden note containers (folder type 3).
    var hiddenFolders: Set<String> = []
    /// For each folder, how many of the notes TopoText counts in it are hidden.
    var uncountedNotesByFolder: [String: Int] = [:]

    /// The number of notes Notes shows in a folder that TopoText counts `noteCount` in.
    func noteCount(_ noteCount: Int, inFolder uuid: String) -> Int {
        max(0, noteCount - (uncountedNotesByFolder[uuid.uppercased()] ?? 0))
    }
}

/// One attachment row of a note, as the Notes database records it. Gallery and scan images,
/// and the parts of a recording, are rows of their own whose `parentIdentifier` names the container.
struct NotesAttachmentRecord: Equatable, Sendable {
    /// The attachment's UUID as the database stores it (`ZIDENTIFIER`).
    var identifier: String
    /// The row's key (`Z_PK`), which orders rows by creation.
    var primaryKey: Int64
    var typeIdentifier: String?
    /// The UUID of the attachment that contains this one, or nil for an attachment in the note's body.
    var parentIdentifier: String?
}

/// Library totals from the database's own rows, for `notes_stats`.
struct NotesLibraryTotals: Equatable, Sendable {
    var attachments = 0
    var mediaFiles = 0
    var checklistNotes: Int?
}

/// One note in a folder with no stored title, as the Notes database records it.
struct NotesUntitledNote: Equatable, Sendable {
    /// The note's UUID as the database stores it (`ZIDENTIFIER`).
    var identifier: String
    /// Its fallback title, or empty when it has none.
    var title: String
    var snippet: String?
    var created: Date?
    var modified: Date?
    var folderIdentifier: String?
    var folderTitle: String?
    var isLocked: Bool
    var isRecentlyDeleted: Bool
}

/// One folder as the Notes database records it, for deleting it.
struct NotesFolderRecord: Equatable, Sendable {
    /// The folder's UUID as the database stores it (`ZIDENTIFIER`).
    var identifier: String
    var title: String
    /// The UUID of the folder that holds it, or nil at the top of the account.
    var parentIdentifier: String?
    /// The UUID of its account.
    var accountIdentifier: String
    /// 0 for an ordinary folder; Notes gives its own folders (Recently Deleted is 1) other values.
    var folderType: Int64
    var isSmart: Bool
    /// Whether it is shared, or sits inside a shared folder.
    var isShared: Bool
    var isMarkedForDeletion: Bool
    /// How far below the folder being deleted it is: 0 for that folder.
    var depth: Int
}

protocol NotesFolderTreeReading: Sendable {
    /// The folder with this scripting id and every folder inside it, the folder first. Empty when the database has
    /// no such folder; throws when the database can't be read.
    func folderTree(ofFolder scriptID: String) async throws -> [NotesFolderRecord]
}

/// Reads folder trees from the Notes database, through the person's grant of access to its folder.
struct NotesDatabaseFolderTreeReader: NotesFolderTreeReading {
    typealias FolderAccess =
        @Sendable (_ read: @Sendable (URL) throws -> [NotesFolderRecord]) async throws -> [NotesFolderRecord]

    let access: FolderAccess

    func folderTree(ofFolder scriptID: String) async throws -> [NotesFolderRecord] {
        guard let parsed = NotesScriptID(scriptID), parsed.kind == .folder else {
            throw NotesIDMapperError.unavailable("\(scriptID) is not a Notes folder id")
        }
        return try await access { folder in
            try NotesIDTable.folderTree(
                databaseAt: folder.appendingPathComponent(NotesIDTable.databaseFileName),
                primaryKey: parsed.primaryKey
            )
        }
    }
}

/// Reads nothing, for code that has no database.
struct NoNotesFolderTree: NotesFolderTreeReading {
    func folderTree(ofFolder scriptID: String) async throws -> [NotesFolderRecord] {
        throw NotesIDMapperError.unavailable("no database is available")
    }
}

// MARK: - Using the mapper in tools

/// A note or folder as a caller names it: by database UUID, by scripting id, or — where a tool
/// takes the Notes engine's identifiers — by numeric database key (`Z_PK`, a string of digits).
enum NotesReference: Equatable, Sendable {
    case uuid(String)
    case script(String)
    case primaryKey(Int64)

    /// The reference as the caller wrote it, with a UUID in capitals.
    var text: String {
        switch self {
        case .uuid(let text), .script(let text): text
        case .primaryKey(let key): String(key)
        }
    }

    /// The numeric key a string of ASCII digits names, as the Notes engine's export took its
    /// identifiers ("12") and its folder id, or nil for any other text. Leading zeros are the
    /// same key, as an integer has no spelling of its own.
    static func primaryKeyID(_ text: String) -> Int64? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return Int64(trimmed)
    }

    /// Accepts a UUID, or a scripting id in the form that Notes reports, and nothing else.
    /// A numeric key is not accepted here: only the tools that took the engine's identifiers
    /// accept one, through `primaryKeyID`.
    static func parse(_ text: String, label: String, kind: NotesIDKind) throws -> NotesReference {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if UUID(uuidString: text) != nil { return .uuid(text.uppercased()) }
        let noControls = !text.unicodeScalars.contains { $0.properties.generalCategory == .control }
        if text.hasPrefix(NotesScriptID.prefix), text.count <= 500, noControls { return .script(text) }
        throw NotesWriteError.invalid(
            "\(label) must be a \(kind.label)'s UUID, or its id as the Notes app reports it, starting with x-coredata://"
        )
    }
}

/// A reference turned into the scripting id that the Notes app takes, with the UUID when it is known.
struct NotesResolved: Equatable, Sendable {
    var scriptID: String
    var uuid: String?
}

extension NotesIDMapping {
    /// The scripting id of each reference, in order. A reference that can't be resolved has its own error.
    func resolve(_ references: [NotesReference], kind: NotesIDKind) async -> [Result<NotesResolved, Error>] {
        let uuids = references.compactMap { reference -> String? in
            if case .uuid(let uuid) = reference { uuid } else { nil }
        }
        let found: Result<[String: String], Error>
        if uuids.isEmpty {
            found = .success([:])
        } else {
            do { found = .success(try await scriptIDs(forUUIDs: uuids, kind: kind)) } catch { found = .failure(error) }
        }
        let keys = references.compactMap { reference -> Int64? in
            if case .primaryKey(let key) = reference { key } else { nil }
        }
        let byKey: Result<[Int64: NotesResolved], Error>
        if keys.isEmpty {
            byKey = .success([:])
        } else {
            do { byKey = .success(try await resolvedPrimaryKeys(keys, kind: kind)) } catch { byKey = .failure(error) }
        }
        return references.map { reference in
            switch reference {
            case .script(let id):
                return .success(NotesResolved(scriptID: id, uuid: nil))
            case .primaryKey(let key):
                switch byKey {
                case .failure(let error):
                    return .failure(
                        NotesWriteError.invalid(
                            "\(error.localizedDescription) Pass a UUID or the id that starts with x-coredata:// instead."
                        )
                    )
                case .success(let resolved):
                    guard let hit = resolved[key] else {
                        return .failure(
                            NotesWriteError.invalid(
                                "no \(kind.label) has the numeric id \(key); use a UUID, x-coredata:// id, or numeric id that Notes reported"
                            )
                        )
                    }
                    return .success(hit)
                }
            case .uuid(let uuid):
                switch found {
                case .failure(let error):
                    return .failure(
                        NotesWriteError.invalid(
                            "\(error.localizedDescription) Pass the id that starts with x-coredata:// instead."
                        )
                    )
                case .success(let ids):
                    guard let id = ids[uuid.uppercased()] else {
                        return .failure(
                            NotesWriteError.invalid(
                                "no \(kind.label) has the UUID \(uuid); use a UUID or x-coredata:// id that Notes reported"
                                    + (kind.label.contains("attachment")
                                        ? ". Notes' scripting interface does not list every attachment the database does (one in a note in Recently Deleted, or whose file is not downloaded on this Mac). notes_attachments still describes it; to read an image or scan use notes_fetch_image, which says when the file is not downloaded and returns the preview Notes keeps"
                                        : "")
                            )
                        )
                    }
                    return .success(NotesResolved(scriptID: id, uuid: uuid))
                }
            }
        }
    }

    func resolve(_ reference: NotesReference, kind: NotesIDKind) async throws -> NotesResolved {
        try await resolve([reference], kind: kind)[0].get()
    }

    /// The UUIDs of the rows with these scripting ids, for naming them in a result.
    ///
    /// This never throws: a result that can't carry the UUID carries the scripting id alone.
    /// With `awaitingNew`, a row that is not there yet is looked for again for about a second,
    /// because the database can lag behind Notes by a moment after a script writes.
    func uuids(forResultIDs ids: [String], awaitingNew: Bool = false) async -> [String: String] {
        let wanted = Array(Set(ids.filter { NotesScriptID($0) != nil }))
        guard !wanted.isEmpty else { return [:] }
        var found: [String: String] = [:]
        for attempt in 0 ..< (awaitingNew ? 5 : 1) {
            if attempt > 0 {
                // Cancelled: stop polling and return what was found (this
                // lookup never throws, so cancellation ends the wait, not
                // the result).
                do { try await Task.sleep(for: .milliseconds(200)) } catch { break }
            }
            guard let current = try? await uuids(forScriptIDs: wanted.filter { found[$0] == nil }) else { break }
            found.merge(current) { $1 }
            if found.count == wanted.count { break }
        }
        return found
    }
}

enum NotesIdentifiers {
    /// The fields that name a note or folder: `identifier` is the UUID when it is known,
    /// and `scriptIdentifier` is the id that the Notes app uses.
    static func fields(_ scriptID: String, uuids: [String: String], uuid known: String? = nil) -> [String: Value] {
        var fields: [String: Value] = ["scriptIdentifier": .string(scriptID)]
        if let uuid = known ?? uuids[scriptID] { fields["identifier"] = .string(uuid) }
        return fields
    }

    /// The same, with a prefix on each field name, for a related note or folder.
    static func fields(
        _ scriptID: String,
        uuids: [String: String],
        prefix: String
    ) -> [String: Value] {
        var fields: [String: Value] = [:]
        for (key, value) in Self.fields(scriptID, uuids: uuids) {
            fields[prefix + key.prefix(1).uppercased() + key.dropFirst()] = value
        }
        return fields
    }
}

// MARK: - Tagging read results

/// Adds the scripting id to the notes and folders in a result of the tools that read the database.
///
/// Those tools name a note or folder by `@id`, which is its UUID. Every object with an `@id` that the
/// database knows as a note or folder also gets `identifier` (the same UUID) and `scriptIdentifier`.
enum NotesScriptIdentifierAnnotator {
    /// The `@id` of every object in the result.
    static func ids(in value: Value) -> [String] {
        var found: Set<String> = []
        func visit(_ value: Value) {
            switch value {
            case .object(let object):
                if case .string(let id)? = object["@id"] { found.insert(id) }
                object.values.forEach(visit)
            case .array(let array):
                array.forEach(visit)
            default:
                break
            }
        }
        visit(value)
        return Array(found)
    }

    /// - Parameter scriptIDs: The scripting id of each known row, keyed by its uppercased UUID.
    static func annotate(_ value: Value, scriptIDs: [String: String]) -> Value {
        switch value {
        case .object(var object):
            object = object.mapValues { annotate($0, scriptIDs: scriptIDs) }
            if case .string(let id)? = object["@id"], let scriptID = scriptIDs[id.uppercased()] {
                object["identifier"] = .string(id)
                object["scriptIdentifier"] = .string(scriptID)
            }
            return .object(object)
        case .array(let array):
            return .array(array.map { annotate($0, scriptIDs: scriptIDs) })
        default:
            return value
        }
    }
}
