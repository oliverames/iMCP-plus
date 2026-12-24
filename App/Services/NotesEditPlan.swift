import CryptoKit
import Foundation
import TopoText
import UniformTypeIdentifiers

/// The sync identity (replica UUID) that iMCP's edits are attributed to, one per install.
///
/// Notes picks a replica for a local edit in `-[ICCloudSyncingObject currentReplicaID]`. It looks the
/// replica up by the running app's bundle identifier in the account's stored table, which holds only
/// the Notes app's own identifiers. iMCP is not in that table, so Notes falls back to a new random
/// UUID for every note object, and each one adds a replica to that note's vector timestamp for good.
/// iMCP keeps one UUID of its own instead and hands it to the bridge on every edit.
enum NotesReplicaIdentity {
    static let defaultsKey = "notesEditReplicaID"

    /// The stored identity, created on first use. Never Notes.app's replica: two writers on one replica
    /// can give one clock value to two characters.
    static func current(in defaults: UserDefaults) -> UUID {
        if let stored = defaults.string(forKey: defaultsKey), let id = UUID(uuidString: stored) { return id }
        let id = UUID()
        defaults.set(id.uuidString, forKey: defaultsKey)
        return id
    }
}

/// The pure half of `notes_edit`, which changes a note's text in place while keeping its links,
/// checklists, tables, tags, and attachments.
///
/// TopoText plans and validates the edit: it applies the model's edits to the note's stored document
/// and refuses what it can't do safely. iMCP never stores TopoText's bytes. It decodes them with
/// Notes' own mergeable string (in the bridge), turns the difference from the note's current text into
/// range edits (`NotesEdit.plan`), and Notes' own `replaceCharactersInRange:withAttributedString:`
/// applies those, so Notes writes its own merge state, title, snippet and sync marks.
///
/// This file reaches NotesShared only through the bridge actions `edit_snapshot`, `edit_decode` and
/// `edit_apply`, so everything here is unit tested without Apple's private framework.
enum NotesEdit {
    static let toolName = "notes_edit"
    static let maxEdits = 200
    static let maxParagraphs = 100
    static let maxFindLength = 2_000
    static let previewTextLimit = 4_000
    static let previewParagraphLimit = 500
    static let previewParagraphTextLimit = 200

    // MARK: - Reading the arguments

    /// A call to `notes_edit`, once checked.
    struct Parsed {
        var id: String
        /// The content hash to hold the note to, or nil on a dry run that takes none: the preview
        /// derives it (and mints the revision token from it) instead of being given it.
        var expectedHash: String?
        var dryRun: Bool
        /// The folder the note must still be in (UUID or x-coredata:// id), from `folderIdentifier`
        /// or the engine's `folder_identifier`. The bridge refuses a note that left it.
        var folderIdentifier: String? = nil
        /// The token a dry run returned, when this call applies it. Its hash becomes `expectedHash`.
        var revision: EditRevision? = nil
        /// The text edits, in order.
        var edits: [NoteEdit]
        /// For an `insert_paragraphs` edit (by its index in `edits`), the style of each of its paragraphs that
        /// TopoText has no name for (heading, subheading, monospaced, dashed). Such an edit is planned natively.
        var paragraphStyles: [Int: [ParagraphSpec]] = [:]
        /// Whether an edit carries U+FFFC, which stands for an attachment that stays where it is. TopoText refuses that
        /// text, so such a call is planned natively.
        var carriesAttachmentMarks = false
        /// The `delete_range` edits (by index in `edits`) that keep the paragraphs holding an attachment and delete the rest.
        var keepingAttachments: Set<Int> = []
        /// The style and run changes (`set_style`, `format_text`), applied after the text edits, to the note they leave.
        var formats: [Format] = []
        /// Whether web and mail addresses in the text that the edit adds become links. On unless the call turns it off.
        var linkify = true
        /// A change to a table cell or an attachment, which goes alone in its call (`ObjectEdit`).
        var objectEdit: ObjectEdit?
        /// The caller's Quick Note guard (NotesCTL's `--require-non-system-paper`): the bridge refuses a system
        /// Paper note (a Quick Note) in the read the edit is planned from and again in the call that writes.
        var requireNonSystemPaper = false
        /// The engine's `operations`, which `run` matches to the note's paragraphs and turns into the edits above.
        var operations: [EngineOperation] = []
        /// For a deleted attachment, the type it must have (the engine's `expectedUti`).
        var expectedUTI: String?
        /// The notes and folders that must be where the caller says for the edit to go ahead (the engine's `scopeGuard`).
        var scopeGuard: ScopeGuard?
        /// What the operations add as objects in the text, in the order of the edited note.
        var objects: [EngineObject] = []
        /// The attachments the operations take out of the text, and the edits (by index in `edits`) that do it.
        var removed: [RemovedAttachment] = []
        var removingEdits: Set<Int> = []

        /// The guards as the bridge takes them, for the read that plans the edit and again for the call that writes.
        var guardArguments: [String: Any] {
            var out: [String: Any] = [:]
            if let folder = NotesEdit.guardedFolder(self) { out["folderIdentifier"] = folder }
            if requireNonSystemPaper { out["requireNonSystemPaper"] = true }
            if let scopeGuard { out["scopeGuard"] = scopeGuard.bridgeObject }
            return out
        }
    }

    /// The engine's `scopeGuard`: each named note must be in its folder, and neither the notes nor the named folders
    /// may be inside a forbidden folder, at any depth. It must name the note being edited (the bridge checks).
    struct ScopeGuard: Equatable {
        struct Note: Equatable {
            var identifier: String
            var folder: String
        }
        var notes: [Note]
        var folders: [String]
        var forbidden: [String]

        var bridgeObject: [String: Any] {
            [
                "notes": notes.map { ["identifier": $0.identifier, "expectedFolderIdentifier": $0.folder] },
                "folders": folders,
                "forbiddenFolderIdentifiers": forbidden,
            ]
        }
    }

    static let maxGuardedObjects = 500

    /// - Parameter requireTarget: whether the guard must name a note or a folder. A scripted move, delete, or
    ///   create can take a guard of forbidden folders alone, which its own notes and destination are held to.
    static func scopeGuard(_ raw: Any?, requireTarget: Bool = true) throws -> ScopeGuard? {
        guard let raw, !(raw is NSNull) else { return nil }
        let bad = { (message: String) in fail("invalid_scopeGuard", message) }
        guard let object = raw as? [String: Any] else { throw bad("scopeGuard must be an object.") }
        try NotesPrivate.reject(object, allowed: ["notes", "folders", "forbiddenFolderIdentifiers"])
        func list(_ key: String) throws -> [Any] {
            guard let value = object[key], !(value is NSNull) else { return [] }
            guard let list = value as? [Any], list.count <= maxGuardedObjects else {
                throw bad("scopeGuard.\(key) must be an array of at most \(maxGuardedObjects).")
            }
            return list
        }
        func folder(_ value: Any?, _ label: String) throws -> String {
            guard let text = value as? String, !text.isEmpty, text.count <= 1024,
                text == text.trimmingCharacters(in: .whitespacesAndNewlines),
                !text.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
            else { throw bad("\(label) must be a folder identifier.") }
            return text
        }
        func unique(_ ids: [String], _ label: String) throws {
            guard Set(ids.map { $0.uppercased() }).count == ids.count else { throw bad("\(label) must be unique.") }
        }
        let notes = try list("notes").map { item -> ScopeGuard.Note in
            guard let spec = item as? [String: Any] else { throw bad("scopeGuard.notes entries must be objects.") }
            try NotesPrivate.reject(spec, allowed: ["identifier", "expectedFolderIdentifier"])
            guard let given = spec["identifier"] as? String else {
                throw bad("Each scopeGuard note needs its identifier.")
            }
            return ScopeGuard.Note(
                identifier: try NotesPrivate.noteIdentifier(given),
                folder: try folder(spec["expectedFolderIdentifier"], "expectedFolderIdentifier")
            )
        }
        let folders = try list("folders").map { try folder($0, "Each entry of scopeGuard.folders") }
        let forbidden = try list("forbiddenFolderIdentifiers").map {
            try folder($0, "Each entry of forbiddenFolderIdentifiers")
        }
        guard !notes.isEmpty || !folders.isEmpty || (!requireTarget && !forbidden.isEmpty) else {
            throw bad("scopeGuard needs at least one note or folder.")
        }
        try unique(notes.map(\.identifier), "scopeGuard note identifiers")
        try unique(folders, "scopeGuard folders")
        return ScopeGuard(notes: notes, folders: folders, forbidden: forbidden)
    }

    struct ParagraphSpec: Equatable {
        var style: String
        var checked: Bool
    }

    /// The styles that `set_style` and new paragraphs take, with the names Notes' own styles are read back by.
    static let paragraphStyleNames: [String] = [
        "title", "heading", "subheading", "body", "monospaced", "bulleted", "dashed", "numbered", "checklist",
    ]

    /// The styles a new paragraph can have. Title only where the paragraph lands first in the note (the planner checks).
    /// A quote is body text with Notes' block quote level, so it is a style for a new paragraph only.
    static let newParagraphStyleNames: [String] = paragraphStyleNames + ["quote"]

    /// A change to a paragraph's style or to the formatting of its text, keeping the text itself.
    ///
    /// `set_style` sets `style` (and with `clearBold` removes bold from the paragraph). `format_text` sets or clears
    /// bold, italic, underline, strikethrough and a link on the paragraph's text or on one match in it. `checked` is
    /// the native planner's `set_checked`.
    struct Format: Equatable {
        /// The paragraph to change, or nil for the whole note (`format_text` with `whole_note`).
        var paragraph: NoteEdit.ParagraphAnchor?
        var style: String?
        var clearBold = false
        /// For `format_text`: the text in the paragraph to change, or the whole paragraph's text when nil.
        var find: String?
        var occurrence: Int?
        /// The exact range of the paragraph's text to change (UTF-16), in place of `find`. Only `operations` set it.
        var range: Range<Int>?
        var bold: Bool?
        var italic: Bool?
        var underline: Bool?
        var strikethrough: Bool?
        /// For `format_text`: a web or mail address to link the text to, or the removal of its links.
        var link: LinkChange?
        /// For `format_text`: a highlight color (Notes' TTEmphasis codes 1 to 5), or its removal.
        var highlight: Highlight?
        /// The text's color, or its removal. Only `operations` set it (a run's `color`).
        var color: ColorChange?
        var checked: Bool?
    }

    /// What `format_text`'s `highlight` does: set one of Notes' highlight colors, or take highlighting off.
    enum Highlight: Equatable {
        case set(Int)
        case clear

        /// The value the bridge takes: the TTEmphasis code, or null to remove highlighting.
        var bridgeValue: Any {
            switch self {
            case .set(let code): return code
            case .clear: return NSNull()
            }
        }
    }

    /// What a run's `color` does: gives the text a color (`#RRGGBB`), or puts it back to Notes' own.
    enum ColorChange: Equatable {
        case set(String)
        case clear

        var bridgeValue: Any {
            switch self {
            case .set(let hex): return hex
            case .clear: return NSNull()
            }
        }
    }

    /// The highlight colors `format_text` takes, with the TTEmphasis code Notes stores for each.
    static let highlightColors: [String: Int] = ["Purple": 1, "Pink": 2, "Orange": 3, "Mint": 4, "Blue": 5]

    /// What `format_text`'s `link` does: puts a link on the text (Notes' link attribute, as linkify sets it), or takes
    /// every link off it.
    enum LinkChange: Equatable {
        case set(String)
        case remove

        /// The value the bridge takes: the address, or null to remove.
        var bridgeValue: Any {
            switch self {
            case .set(let url): return url
            case .remove: return NSNull()
            }
        }
    }

    /// The schemes a link on text never takes, because they run code or read this Mac's own data. Any other address
    /// with a scheme is kept, as Notes keeps it; the bridge holds every text link to the same rule. A link to another
    /// note is an inline object in Notes, not a link on text, so notes:// and applenotes: are refused with a pointer to
    /// notes_link.
    static let refusedLinkSchemes: Set<String> = ["about", "blob", "data", "file", "filesystem", "javascript"]
    static let maxLinkLength = 2_000

    /// `raw` as the address Notes stores for a link (`NSURL`'s absolute string), or a refusal that says why not.
    static func linkTarget(_ raw: String) throws -> String {
        let given = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !given.isEmpty, given.utf16.count <= maxLinkLength else {
            throw fail(
                "invalid_link",
                "link must be an address of 1 to \(maxLinkLength) characters, or null to remove links."
            )
        }
        let clean = given.unicodeScalars.allSatisfy {
            !CharacterSet.whitespacesAndNewlines.contains($0) && $0.value >= 0x20 && $0.value != 0x7F
        }
        guard clean else {
            throw fail("invalid_link", "link must not contain spaces or control characters. Percent-encode them.")
        }
        guard let url = URL(string: given), let scheme = url.scheme?.lowercased(), !scheme.isEmpty else {
            throw fail("invalid_link", "link must be a full address with its scheme, such as https://example.com.")
        }
        if scheme == "notes" || scheme == "applenotes" {
            throw fail(
                "invalid_link",
                "A link to another note is an inline object in Notes, not a link on text. Use notes_link to add one."
            )
        }
        guard !refusedLinkSchemes.contains(scheme) else {
            throw fail(
                "invalid_link",
                "A \(scheme): link is refused, because it can run code or read files. Use a web, mail or app address."
            )
        }
        if scheme == "mailto" {
            let address = given.dropFirst("mailto:".count)
            guard address.contains("@"), !address.hasPrefix("@") else {
                throw fail("invalid_link", "A mailto: link needs an address, such as mailto:name@example.com.")
            }
        } else if scheme == "http" || scheme == "https", (url.host ?? "").isEmpty {
            throw fail("invalid_link", "An http or https link needs a host, such as https://example.com.")
        }
        return url.absoluteString
    }

    private static func fail(_ code: String, _ message: String) -> NotesPrivate.Failure {
        NotesPrivate.Failure(code: code, message: message)
    }

    static let allowedProperties: Set<String> = [
        "id", "note_uuid", "note_id", "expectedContentHash", "dryRun", "dry_run", "edits", "operations", "linkify",
        "folderIdentifier", "folder_identifier", "revisionBefore", "revision_before",
        "requireNonSystemPaper", "require_non_system_paper", "scopeGuard",
    ]
    static let formatOps: Set<String> = ["set_style", "format_text"]
    /// The edits to tables and attachments. Each goes alone in its call and is made by the bridge's `edit_object`.
    static let objectOps: Set<String> = [
        "set_cell", "insert_rows", "delete_row", "delete_attachment", "move_attachment", "insert_attachment",
        "insert_drawing", "prune_table",
    ]

    /// The properties that each `op` takes, besides `op`.
    static let opProperties: [String: Set<String>] = [
        "replace_text": ["find", "in_paragraph", "occurrence", "range", "with"],
        "delete_text": ["find", "in_paragraph", "occurrence", "range"],
        "insert_text": ["text", "before", "after", "start_of_paragraph", "end_of_paragraph", "offset"],
        "replace_paragraph": ["paragraph", "with"],
        "delete_paragraph": ["paragraph", "through"],
        "delete_range": ["from", "to", "keep_attachments"],
        "insert_paragraphs": ["paragraphs", "position"],
        "set_checked": ["paragraph", "checked"],
        "set_style": ["paragraph", "style", "clear_bold"],
        "format_text": [
            "paragraph", "whole_note", "find", "occurrence", "bold", "italic", "underline", "strikethrough", "link",
            "highlight",
        ],
        "set_cell": ["table", "attachment", "row", "column", "text"],
        "insert_rows": ["table", "attachment", "rows", "at"],
        "delete_row": ["table", "attachment", "row", "key", "value"],
        "delete_attachment": ["attachment"],
        "move_attachment": ["attachment", "paragraph", "place"],
        "insert_attachment": ["path", "base64", "filename", "uti", "paragraph", "place"],
        "insert_drawing": ["svg", "drawing", "allow_svg_loss", "svg_analysis_digest"],
        "prune_table": ["orphan_attachment", "visible_table", "orphanAttachment", "visibleTable"],
    ]

    static func parse(_ args: [String: Any]) throws -> Parsed {
        try NotesPrivate.reject(args, allowed: allowedProperties)
        // The note under any of its spellings: `id` here, `note_uuid` and `note_id` as the Notes
        // engine's edit tools take them. Two spellings naming different notes refuses, as the
        // folder guard below does: picking the first would edit the wrong note.
        let idSpellings = try ["id", "note_uuid", "note_id"].map { try NotesPrivate.string(args, $0, limit: 600) }
        if let first = idSpellings.compactMap({ $0 }).first,
            idSpellings.compactMap({ $0 }).contains(where: { $0 != first })
        {
            throw fail("invalid_arguments", "Pass id, note_uuid, or note_id, not two different notes.")
        }
        let idText = idSpellings.compactMap { $0 }.first
        guard let idText else { throw fail("missing_id", "id is required.") }
        let id = try NotesPrivate.noteIdentifier(idText)
        // The folder guard, under either spelling (the engine's `folder_identifier` included).
        let folderCamel = try NotesPrivate.string(args, "folderIdentifier", limit: 500)
        let folderSnake = try NotesPrivate.string(args, "folder_identifier", limit: 500)
        if let folderCamel, let folderSnake, folderCamel.caseInsensitiveCompare(folderSnake) != .orderedSame {
            throw fail("invalid_arguments", "Pass folderIdentifier or folder_identifier, not both.")
        }
        let folderIdentifier = folderCamel ?? folderSnake
        let scope = try scopeGuard(args["scopeGuard"])
        guard scope == nil || folderIdentifier == nil else {
            throw fail(
                "invalid_arguments",
                "Pass scopeGuard or folderIdentifier, not both: scopeGuard names the note's folder itself."
            )
        }
        // Both spellings given and disagreeing refuses: picking one silently
        // could turn a preview (`dry_run: true`) into a real write.
        let dryRunCamel = try NotesPrivate.bool(args, "dryRun")
        let dryRunSnake = try NotesPrivate.bool(args, "dry_run")
        if let dryRunCamel, let dryRunSnake, dryRunCamel != dryRunSnake {
            throw fail("invalid_arguments", "Pass dryRun or dry_run, not both.")
        }
        let dryRun = dryRunCamel ?? dryRunSnake ?? false
        // The dry-run token: it carries the hash a real call is held to, so the caller need not
        // pass expectedContentHash beside it.
        let revisionCamel = try NotesPrivate.string(args, "revisionBefore", limit: 1024)
        let revisionSnake = try NotesPrivate.string(args, "revision_before", limit: 1024)
        if let revisionCamel, let revisionSnake, revisionCamel != revisionSnake {
            throw fail("invalid_arguments", "Pass revisionBefore or revision_before, not both.")
        }
        let revisionText = revisionCamel ?? revisionSnake
        var revision: EditRevision?
        if let revisionText {
            guard !dryRun else { throw fail("invalid_arguments", "dryRun takes no revisionBefore.") }
            do { revision = try decodeEditRevision(revisionText) } catch let error as EditRevisionError {
                throw fail("invalid_revisionBefore", error.message)
            }
        }
        var hash = try NotesPrivate.string(args, "expectedContentHash", limit: 128)
        if let revision {
            if let hash, hash != revision.hash {
                throw fail(
                    "invalid_arguments",
                    "Pass revisionBefore or expectedContentHash, not both unless they agree."
                )
            }
            hash = revision.hash
        }
        // A dry run may take no hash: it derives (and returns) one. A write always needs one, from
        // the caller or from the token.
        guard hash != nil || dryRun else {
            throw fail(
                "missing_expectedContentHash",
                "expectedContentHash is required: read the note with notes_get and pass its contentHash, or pass the revisionBefore a dry run returned."
            )
        }
        let linkify = try NotesPrivate.bool(args, "linkify") ?? true
        // The Quick Note guard, under either spelling (NotesCTL's --require-non-system-paper).
        let nonSystemCamel = try NotesPrivate.bool(args, "requireNonSystemPaper")
        let nonSystemSnake = try NotesPrivate.bool(args, "require_non_system_paper")
        if let nonSystemCamel, let nonSystemSnake, nonSystemCamel != nonSystemSnake {
            throw fail("invalid_arguments", "Pass requireNonSystemPaper or require_non_system_paper, not both.")
        }
        let editsGiven = args["edits"] != nil && !(args["edits"] is NSNull)
        let operationsGiven = args["operations"] != nil && !(args["operations"] is NSNull)
        guard !(editsGiven && operationsGiven) else {
            throw fail("invalid_edits", "Pass edits or operations, not both.")
        }
        let raw: [Any]
        var operations: [EngineOperation] = []
        var expectedUTI: String?
        if operationsGiven {
            let given = try engineOperations(args["operations"])
            operations = given.operations
            expectedUTI = given.deletion?.expectedUTI
            raw = given.deletion.map { [["op": "delete_attachment", "attachment": $0.attachment]] } ?? []
            let trims = operations.contains {
                if case .trimLineBreaks = $0.change { return true } else { return false }
            }
            guard !trims || dryRun || revision != nil else {
                throw fail(
                    "missing_revisionBefore",
                    "trim_line_breaks_before needs the revisionBefore of a dry run of the same operations."
                )
            }
        } else if let given = args["edits"] as? [Any] {
            raw = given
        } else {
            raw = []
        }
        guard !raw.isEmpty || !operations.isEmpty else {
            throw fail("invalid_edits", "edits (or operations) must be a non-empty array of edit objects.")
        }
        guard raw.count <= maxEdits else { throw fail("invalid_edits", "At most \(maxEdits) edits per call.") }
        var budget = Budget(remaining: NotesPrivate.maxContentLength)
        var parsed = Parsed(
            id: id,
            expectedHash: hash,
            dryRun: dryRun,
            folderIdentifier: folderIdentifier,
            revision: revision,
            edits: [],
            linkify: linkify
        )
        parsed.requireNonSystemPaper = nonSystemCamel ?? nonSystemSnake ?? false
        parsed.operations = operations
        parsed.expectedUTI = expectedUTI
        parsed.scopeGuard = scope
        for (index, item) in raw.enumerated() {
            guard let object = item as? [String: Any] else {
                throw fail("invalid_edits", "Edit \(index) must be an object with an op.")
            }
            do {
                if let op = object["op"] as? String, objectOps.contains(op) {
                    guard raw.count == 1 else {
                        throw fail(
                            "invalid_edits",
                            "set_cell, insert_rows, delete_row, delete_attachment, move_attachment, insert_attachment, insert_drawing and prune_table go alone, one edit per call."
                        )
                    }
                    parsed.objectEdit = try objectEdit(object, op: op, budget: &budget, dryRun: dryRun)
                    continue
                }
                if let op = object["op"] as? String, formatOps.contains(op) {
                    parsed.formats.append(try format(object, op: op, budget: &budget))
                    continue
                }
                parsed.edits.append(try edit(object, budget: &budget))
                if object["op"] as? String == "delete_range", try NotesPrivate.bool(object, "keep_attachments") == true
                {
                    parsed.keepingAttachments.insert(parsed.edits.count - 1)
                }
                if let specs = try newParagraphSpecs(object),
                    specs.contains(where: { !topoTextStyles.contains($0.style) })
                {
                    parsed.paragraphStyles[parsed.edits.count - 1] = specs
                }
                if ["with", "text"].contains(where: { (object[$0] as? String)?.contains("\u{FFFC}") == true }) {
                    parsed.carriesAttachmentMarks = true
                }
            } catch let error as NotesPrivate.Failure { throw fail(error.code, "Edit \(index): \(error.message)") }
        }
        return parsed
    }

    // MARK: - Revision tokens

    /// What a dry run remembers: the note (by scripting id, as the bridge's snapshot names it), the
    /// folder it was in, and a hash of its text, so the real edit can refuse a note that moved or
    /// changed since. `table` is set only by a table object edit's dry run: a digest of the table's
    /// rows, which a text hash cannot see change.
    struct EditRevision: Equatable, Sendable {
        var note: String
        var folder: String
        var hash: String
        var table: String? = nil
        /// The five digests a prune_table dry run binds, in the Notes engine's
        /// `notes_preview_prune_table` order: its revision, the body digest, the
        /// attachment snapshot digest, and each table's fingerprint digest. Our
        /// bridge computes the same five inputs (see `pruneTablePlan` in the
        /// bridge); the token is the native equivalent of the engine's combined
        /// `table-prune-v1:` revisionBefore, which folded them into one string.
        var prune: PruneDigests? = nil
        /// A digest of the normalized drawing an insert_drawing dry run checked,
        /// so the apply refuses a different drawing under the same token.
        var drawing: String? = nil
        /// The bridge's revision of the note that the dry run read (its text, modification date, paragraph styles and
        /// checklist state, and whether it is shared, locked or a Quick Note). The write is held to it in the call that
        /// changes the note. Tokens minted before it existed have none, and are held to the text hash alone.
        var revision: String? = nil
    }

    /// The digests a prune_table dry run remembers, keyed as the engine's
    /// preview returns them (`revisionBefore`, `bodyDigest`,
    /// `attachmentSnapshotDigest`, `visibleTableDigest`, `orphanTableDigest`).
    struct PruneDigests: Equatable, Sendable {
        var revision: String
        var body: String
        var snapshot: String
        var visible: String
        var orphan: String
    }

    /// An edit revision token that is not one a dry-run edit issued.
    struct EditRevisionError: ClientReadableError {
        let message: String
        var errorDescription: String? { message }
    }

    static func encodeEditRevision(_ revision: EditRevision) -> String {
        var object: [String: Any] = [
            "v": "1",
            "note": revision.note,
            "folder": revision.folder,
            "hash": revision.hash,
        ]
        if let table = revision.table { object["table"] = table }
        if let drawing = revision.drawing { object["drawing"] = drawing }
        if let bridgeRevision = revision.revision { object["revision"] = bridgeRevision }
        if let prune = revision.prune {
            object["prune"] = [
                "revision": prune.revision, "body": prune.body, "snapshot": prune.snapshot,
                "visible": prune.visible, "orphan": prune.orphan,
            ]
        }
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
        return data.base64EncodedString()
    }

    static func decodeEditRevision(_ token: String) throws -> EditRevision {
        let refusal = EditRevisionError(
            message: "revisionBefore is not a token from a dry-run edit; run the edit with dryRun first"
        )
        guard let data = Data(base64Encoded: token),
            let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
            object["v"] as? String == "1",
            let note = object["note"] as? String, !note.isEmpty,
            let folder = object["folder"] as? String,
            let hash = object["hash"] as? String, !hash.isEmpty
        else { throw refusal }
        var revision = EditRevision(note: note, folder: folder, hash: hash)
        if let table = object["table"] as? String, !table.isEmpty { revision.table = table }
        if let drawing = object["drawing"] as? String, !drawing.isEmpty { revision.drawing = drawing }
        if let bridgeRevision = object["revision"] as? String, !bridgeRevision.isEmpty {
            revision.revision = bridgeRevision
        }
        if let prune = object["prune"] as? [String: Any] {
            guard let pruneRevision = prune["revision"] as? String, !pruneRevision.isEmpty,
                let body = prune["body"] as? String, !body.isEmpty,
                let snapshot = prune["snapshot"] as? String, !snapshot.isEmpty,
                let visible = prune["visible"] as? String, !visible.isEmpty,
                let orphan = prune["orphan"] as? String, !orphan.isEmpty
            else { throw refusal }
            revision.prune = PruneDigests(
                revision: pruneRevision,
                body: body,
                snapshot: snapshot,
                visible: visible,
                orphan: orphan
            )
        }
        return revision
    }

    /// A digest of a table's rows as the bridge's plan gives them, for a revision token.
    static func tableDigest(_ rows: Any?) -> String? {
        guard let rows, let data = try? JSONSerialization.data(withJSONObject: rows, options: [.sortedKeys])
        else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// The folder a call is held to: the one it names, or the one its token bound, when it names none.
    static func guardedFolder(_ parsed: Parsed) -> String? {
        let folder = parsed.folderIdentifier ?? parsed.revision?.folder
        return folder?.isEmpty == false ? folder : nil
    }

    /// Mints the token a dry run returns, reading the note through scripting for whichever of the
    /// hash and the folder the caller did not give (the engine's preview gives only the folder).
    private static func mintRevision(
        scriptID: String,
        parsed: Parsed,
        runner: any NotesScriptRunning,
        bridgeRevision: String?,
        table: String? = nil,
        prune: PruneDigests? = nil,
        drawing: String? = nil
    ) async throws -> (token: String, hash: String) {
        var hash = parsed.expectedHash
        var folder = parsed.folderIdentifier
        let current = try await NotesOrganizeTools.fetchNote(scriptID, runner: runner)
        // The note's own hash, not the caller's: a dry run previews the note as it is, so its token is for that text.
        hash = current.contentHash
        folder = folder ?? current.folderID
        let revision = EditRevision(
            note: scriptID,
            folder: folder ?? "",
            hash: hash ?? "",
            table: table,
            prune: prune,
            drawing: drawing,
            revision: bridgeRevision
        )
        return (encodeEditRevision(revision), revision.hash)
    }

    /// Says in a dry run's result that the hash the caller gave is not the note's, which a write refuses.
    private static func noteHashMismatch(_ parsed: Parsed, current: String, in result: inout [String: Any]) {
        guard let given = parsed.expectedHash?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
            return
        }
        result["expectedContentHashMatches"] = given == current
        guard given != current else { return }
        result["warning"] =
            "The note's text is not the one expectedContentHash was for, so this previews the note as it is now, and a write with that hash would be refused. Check the preview, then apply it with revisionBefore."
    }

    /// The read an edit is planned from. A write is held to the caller's hash and, when its token carries one, to the
    /// bridge revision the dry run read, which the bridge compares in this read and again in the call that writes.
    private static func snapshotRequest(_ parsed: Parsed) -> NotesPrivate.Request {
        var request = NotesPrivate.Request(
            action: "edit_snapshot",
            args: parsed.guardArguments.merging(["id": parsed.id]) { $1 },
            expectedHashes: parsed.dryRun ? [:] : parsed.expectedHash.map { [parsed.id: $0] } ?? [:]
        )
        if !parsed.dryRun, let bound = parsed.revision?.revision { request.boundRevisions = [parsed.id: bound] }
        return request
    }

    /// Refuses a token issued for another note, or for this note in another folder. The hash half
    /// of the token is checked by `holdingRevisions`, which reads the note again through scripting.
    private static func verifyRevision(
        _ revision: EditRevision,
        scriptID: String,
        runner: any NotesScriptRunning
    ) async throws {
        guard revision.note == scriptID else {
            throw fail("invalid_revisionBefore", "revisionBefore was issued for a different note.")
        }
        let current = try await NotesOrganizeTools.fetchNote(scriptID, runner: runner)
        guard revision.folder == current.folderID else {
            throw fail(
                "stale",
                "the note is no longer in the folder it was in for the dry run; run the edit with dryRun again"
            )
        }
    }

    // MARK: - The engine's operations shape

    /// One of the Notes engine's `operations` (`notes_preview_edit` / `notes_apply_edit`), checked but not yet
    /// matched to the note. `resolve(_:in:)` matches it, because a count, an exact paragraph, a style or a run of
    /// blank lines can only be checked against the note's own paragraphs.
    struct EngineOperation: Equatable {
        enum Selector: Equatable {
            case text(String, scope: String, equals: Bool)
            /// Paragraphs of a style that hold no text and no attachment.
            case blank(String)
            /// Paragraphs of a style, whatever they hold. Only an insert may be anchored to one.
            case styled(String)
            /// The attachment with this identifier, alone in its paragraph. Only blocks may take its place.
            case attachment(String, expectedUTI: String?)
        }
        enum Change: Equatable {
            /// Plain text, which takes the formatting of what it replaces.
            case text(String)
            /// Runs that say their own formatting.
            case runs([EngineRun])
            /// The one title block that may replace a whole title paragraph.
            case title([EngineRun])
            /// Paragraphs in place of the matched one; none deletes it.
            case blocks([EngineParagraph])
            case insertAfter([EngineParagraph])
            case trimLineBreaks(style: String, expected: Int, desired: Int)
        }
        var selector: Selector
        var change: Change
        var expectedCount = 1
        var occurrence: Int?
    }

    struct EngineRun: Equatable {
        var text: String
        var bold = false
        var italic = false
        var underline = false
        var strikethrough = false
        var highlight: Int?
        var link: String?
        /// `#RRGGBB`.
        var color: String?
        /// A compose run's note link: the target note's UUID, uppercased, which is also the run's text. The bridge
        /// links that text to the note and then makes it a link chip that shows the note's title.
        var noteLink: String?

        var isPlain: Bool { self == EngineRun(text: text) }
    }

    struct EngineParagraph: Equatable {
        var runs: [EngineRun]
        var style: String
        var checked = false
        /// The object that stands in the paragraph in place of text.
        var object: EngineObject?
        var text: String { object == nil ? runs.map(\.text).joined() : "\u{FFFC}" }

        init(runs: [EngineRun], style: String, checked: Bool = false) {
            self.runs = runs
            self.style = style
            self.checked = checked
        }

        init(object: EngineObject) {
            self.init(runs: [], style: "body")
            self.object = object
        }
    }

    /// A block that is an object in the note's text, which the bridge makes with Notes' own code.
    enum EngineObject: Equatable {
        case divider
        case table([[String]])
        /// `filename` renames a file given by path; `uti` is the type it must have.
        case file(AttachmentSource, filename: String?, uti: String?)
        case linkCard(String, title: String?)

        var kind: String {
            switch self {
            case .divider: return "divider"
            case .table: return "table"
            case .file: return "attachment"
            case .linkCard: return "link"
            }
        }
    }

    struct RemovedAttachment: Equatable {
        var identifier: String
        var type: String
        /// Its paragraph in the note as it stood.
        var paragraph: Int
    }

    /// The most objects one call may add. Each is a separate record in Notes, and a card is a page to fetch.
    static let maxEngineObjects = 50

    /// The most places one call's operations may change.
    static let maxOperationTargets = 1_000
    private static let engineSelectorStyles = ["heading", "subheading", "checklist", "bulleted", "dashed", "numbered"]

    /// Reads `operations`. A form that can't be written is refused by name, never dropped. An operation that only
    /// deletes one attachment, alone in its call, is the `delete_attachment` object edit, so it comes back apart.
    static func engineOperations(_ raw: Any?) throws -> (
        operations: [EngineOperation], deletion: (attachment: String, expectedUTI: String?)?
    ) {
        guard let list = raw as? [Any], !list.isEmpty else {
            throw fail("invalid_operations", "operations must be a non-empty array of operation objects.")
        }
        guard list.count <= 256 else {
            throw fail("invalid_operations", "At most 256 operations per call.")
        }
        var out: [EngineOperation] = []
        var ids = Set<String>()
        for (index, item) in list.enumerated() {
            do {
                guard let object = item as? [String: Any] else {
                    throw fail("invalid_operation", "Each operation must be an object.")
                }
                if let given = object["id"] {
                    guard let id = given as? String, !id.isEmpty, id.count <= 128, ids.insert(id).inserted else {
                        throw fail("invalid_operation", "An operation id must be unique text of 1 to 128 characters.")
                    }
                }
                if let replaced = try engineAttachmentReplacement(object) {
                    if list.count == 1, replaced.change == .blocks([]),
                        case .attachment(let id, let uti) = replaced.selector
                    {
                        return ([], (id, uti))
                    }
                    out.append(replaced)
                    continue
                }
                out.append(try engineOperation(object))
            } catch let error as NotesPrivate.Failure {
                throw fail(error.code, "Operation \(index): \(error.message)")
            }
        }
        return (out, nil)
    }

    private static func engineCount(_ value: Any?, _ label: String) throws -> Int {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
            let count = Int(exactly: number), (1 ... 10_000).contains(count)
        else {
            throw fail("invalid_\(label)", "\(label) must be a whole number from 1 to 10000.")
        }
        return count
    }

    private static func engineText(_ value: String, _ label: String) throws -> String {
        guard !value.unicodeScalars.contains(where: { ["\r", "\n", "\u{FFFC}"].contains($0) }) else {
            throw fail(
                "invalid_\(label)",
                "\(label) must stay within one paragraph and cannot contain CR, LF, or the U+FFFC attachment glyph."
            )
        }
        return value
    }

    /// `composing` is for notes_create_markdown and notes_append_rich, whose runs may also be note links.
    private static func engineRuns(_ raw: Any?, requireText: Bool, composing: Bool = false) throws -> [EngineRun] {
        guard let runs = raw as? [Any], !runs.isEmpty else {
            throw fail("invalid_runs", "runs must be a non-empty array.")
        }
        let out = try runs.map { run -> EngineRun in
            if let text = run as? String { return EngineRun(text: try engineText(text, "runs")) }
            guard let object = run as? [String: Any] else {
                throw fail("invalid_runs", "Each run must be a string or an object with text.")
            }
            try NotesPrivate.reject(
                object,
                allowed: [
                    "text", "bold", "italic", "underline", "strikethrough", "highlight", "color", "link", "noteLink",
                ]
            )
            if let noteLink = object["noteLink"], !(noteLink is NSNull) {
                guard composing else {
                    throw fail(
                        "unsupported_runs",
                        "A link to another note is an inline object, not text. Use notes_link to add one."
                    )
                }
                guard object.count == 1, let target = noteLink as? String, UUID(uuidString: target) != nil else {
                    throw fail("invalid_runs", "A noteLink run takes only noteLink, the UUID of the note to link to.")
                }
                return EngineRun(text: target.uppercased(), noteLink: target.uppercased())
            }
            guard let text = object["text"] as? String else { throw fail("invalid_runs", "Each run must have text.") }
            var made = EngineRun(text: try engineText(text, "runs"))
            made.bold = try NotesPrivate.bool(object, "bold") ?? false
            made.italic = try NotesPrivate.bool(object, "italic") ?? false
            made.underline = try NotesPrivate.bool(object, "underline") ?? false
            made.strikethrough = try NotesPrivate.bool(object, "strikethrough") ?? false
            if let highlight = object["highlight"], !(highlight is NSNull) {
                guard let name = highlight as? String, let code = highlightColors[name] else {
                    throw fail(
                        "invalid_highlight",
                        "highlight must be one of: \(highlightColors.keys.sorted().joined(separator: ", "))."
                    )
                }
                made.highlight = code
            }
            if let link = object["link"], !(link is NSNull) {
                guard let address = link as? String else { throw fail("invalid_link", "link must be an address.") }
                made.link = try linkTarget(address)
            }
            if let color = object["color"], !(color is NSNull) {
                guard let hex = color as? String, hex.wholeMatch(of: /#[0-9A-Fa-f]{6}/) != nil else {
                    throw fail("invalid_color", "color must be a color written as #RRGGBB.")
                }
                made.color = hex.uppercased()
            }
            return made
        }
        if requireText, out.allSatisfy(\.text.isEmpty) { throw fail("invalid_runs", "runs must contain text.") }
        return out
    }

    /// The runs of a block or a list item: its `text`, or its `runs`. An item may give both when they agree.
    private static func engineContent(
        _ value: Any,
        _ label: String,
        item: Bool = false,
        composing: Bool = false
    ) throws -> [EngineRun] {
        if item, let text = value as? String { return [EngineRun(text: try engineText(text, "blocks"))] }
        guard let object = value as? [String: Any] else {
            throw fail("invalid_blocks", "\(label) must be an object with text or runs.")
        }
        let text = object["text"] as? String
        if object["runs"] != nil {
            let runs = try engineRuns(object["runs"], requireText: false, composing: composing)
            guard object["text"] == nil || (item && text == runs.map(\.text).joined()) else {
                throw fail("invalid_blocks", "\(label) takes text or runs, not both.")
            }
            return runs
        }
        guard let text else { throw fail("invalid_blocks", "\(label) needs text or runs.") }
        return [EngineRun(text: try engineText(text, "blocks"))]
    }

    /// Compose blocks as paragraphs. Divider, table, attachment and rich link blocks are objects, each a paragraph of
    /// its own; a title block is one only where it replaces the title (handled by the caller). `composing` is for
    /// `composeParagraphs`: runs may be note links, an attachment block is refused, and the paragraph count is not
    /// held to one operation's limit.
    static func engineParagraphs(_ blocks: [Any], composing: Bool = false) throws -> [EngineParagraph] {
        var out: [EngineParagraph] = []
        for (index, block) in blocks.enumerated() {
            let label = "blocks[\(index)]"
            if let text = block as? String {
                out.append(EngineParagraph(runs: [EngineRun(text: try engineText(text, "blocks"))], style: "body"))
                continue
            }
            guard let object = block as? [String: Any], let rawType = object["type"] as? String, !rawType.isEmpty
            else { throw fail("invalid_blocks", "\(label) must be an object with a type.") }
            let type = ["paragraph": "body", "monospaced": "code"][rawType] ?? rawType
            switch type {
            case "title":
                if composing {
                    throw fail("invalid_blocks", "\(label): a title block can only be the first block of a new note.")
                }
                throw fail(
                    "title_invariant",
                    "\(label): a title block goes alone, replacing the whole title paragraph (scope title, match equals)."
                )
            case "divider":
                try NotesPrivate.reject(object, allowed: ["type"])
                out.append(EngineParagraph(object: .divider))
            case "table":
                try NotesPrivate.reject(object, allowed: ["type", "rows"])
                out.append(EngineParagraph(object: .table(try engineTableRows(object["rows"]))))
            case "attachment":
                if composing {
                    throw fail(
                        "unsupported_block",
                        "\(label): files can't be added from blocks here. Use notes_add_attachment, or notes_edit's insert_attachment."
                    )
                }
                out.append(EngineParagraph(object: try engineFile(object, label)))
            case "link":
                let modes = [object["linkMode"], object["mode"]].compactMap { $0 is NSNull ? nil : $0 }
                guard let names = modes as? [String], Set(names).count <= 1 else {
                    throw fail("invalid_blocks", "\(label): linkMode and mode must be the same name.")
                }
                let mode = names.first ?? "rich"
                guard let given = object["url"] as? String else {
                    throw fail("invalid_blocks", "\(label): a link block needs its url.")
                }
                let address = try linkTarget(given)
                switch mode {
                case "raw":
                    out.append(EngineParagraph(runs: [EngineRun(text: given)], style: "body"))
                case "hyperlink":
                    guard let text = object["text"] as? String, !text.isEmpty else {
                        throw fail("invalid_blocks", "\(label): a hyperlink needs its text.")
                    }
                    out.append(
                        EngineParagraph(
                            runs: [EngineRun(text: try engineText(text, "blocks"), link: address)],
                            style: "body"
                        )
                    )
                case "rich":
                    guard address.utf16.count <= NotesLinkCards.maxURLLength,
                        NotesLinkCards.validatedURL(address) != nil
                    else {
                        throw fail("invalid_link", "\(label): a link card needs an http or https address.")
                    }
                    let title = try NotesPrivate.string(object, "text", limit: 500)
                    out.append(EngineParagraph(object: .linkCard(address, title: title)))
                default: throw fail("invalid_blocks", "\(label): linkMode must be rich, raw, or hyperlink.")
                }
            case "heading", "subheading", "body", "quote", "code":
                out.append(
                    EngineParagraph(
                        runs: try engineContent(object, label, composing: composing),
                        style: type == "code" ? "monospaced" : type
                    )
                )
            case "bulleted", "dashed", "numbered", "checklist":
                guard object["runs"] == nil, (object["items"] == nil) != (object["text"] == nil) else {
                    throw fail("invalid_blocks", "\(label) needs items or text, with runs inside an item.")
                }
                guard let items = object["items"] as? [Any] ?? object["text"].map({ [$0] }), !items.isEmpty else {
                    throw fail("invalid_blocks", "\(label) items must be a non-empty array.")
                }
                var flags: [Bool]?
                if let given = object["checked"], type == "checklist" {
                    guard let values = given as? [Any], values.isEmpty || values.count == items.count else {
                        throw fail("invalid_blocks", "\(label) checked must be empty or match the items.")
                    }
                    let read = try values.compactMap { try NotesPrivate.bool(["checked": $0], "checked") }
                    guard read.count == values.count else {
                        throw fail("invalid_blocks", "\(label) checked must hold only true and false.")
                    }
                    flags = read.isEmpty ? nil : read
                }
                for (number, item) in items.enumerated() {
                    let own = try (item as? [String: Any]).flatMap { try NotesPrivate.bool($0, "checked") }
                    guard own == nil || flags == nil else {
                        throw fail(
                            "invalid_blocks",
                            "\(label): use the block's checked list or each item's checked, not both."
                        )
                    }
                    out.append(
                        EngineParagraph(
                            runs: try engineContent(item, "\(label) item \(number)", item: true, composing: composing),
                            style: type,
                            checked: type == "checklist" && (own ?? flags?[number] ?? false)
                        )
                    )
                }
            default:
                throw fail("invalid_blocks", "\(label): unknown block type '\(rawType)'.")
            }
        }
        guard composing || out.count <= maxParagraphs else {
            throw fail(
                "unsupported_blocks",
                "One operation can insert at most \(maxParagraphs) paragraphs. Split the change into several operations."
            )
        }
        return out
    }

    /// The compose blocks of notes_create_markdown and notes_append_rich as the paragraphs they make, through the
    /// builder that `operations` blocks go through, so every paragraph keeps the style, formatting, links and objects
    /// it was given, and its text stays literal. Only a new note takes a title block (`allowsTitle`), as its first.
    static func composeParagraphs(
        _ raw: Any?,
        allowsTitle: Bool
    ) throws -> (title: [EngineRun]?, paragraphs: [EngineParagraph]) {
        guard var blocks = raw as? [Any], !blocks.isEmpty else {
            throw fail("invalid_blocks", "blocks must be a non-empty array of blocks.")
        }
        var title: [EngineRun]?
        if let first = blocks.first as? [String: Any], first["type"] as? String == "title" {
            guard allowsTitle else {
                throw fail("invalid_blocks", "A title block can't be added to a note that has one. Use a heading.")
            }
            try NotesPrivate.reject(first, allowed: ["type", "text", "runs"])
            let runs = try engineContent(first, "The title block", composing: true)
            guard !runs.map(\.text).joined().trimmingCharacters(in: .whitespaces).isEmpty else {
                throw fail("invalid_blocks", "The title block needs text.")
            }
            title = runs
            blocks.removeFirst()
        }
        let paragraphs = try engineParagraphs(blocks, composing: true)
        let length =
            (title ?? []).reduce(0) { $0 + $1.text.utf16.count }
            + paragraphs.reduce(0) {
                $0 + $1.text.utf16.count + 1
            }
        guard length <= NotesPrivate.maxContentLength else {
            throw fail("invalid_blocks", "The blocks hold more than \(NotesPrivate.maxContentLength) characters.")
        }
        guard paragraphs.compactMap(\.object).count <= maxEngineObjects else {
            throw fail(
                "too_many_objects",
                "One call can add at most \(maxEngineObjects) dividers, tables and link cards."
            )
        }
        return (title, paragraphs)
    }

    /// The notes that a compose call's noteLink runs name, each once, in order.
    static func noteLinkTargets(_ runs: [EngineRun]) -> [String] {
        var seen: Set<String> = []
        return runs.compactMap(\.noteLink).filter { seen.insert($0).inserted }
    }

    /// Compose paragraphs as the bridge's `create_markdown` and `append` take them: each paragraph's style and its runs
    /// with the formatting they set, or the object it holds, with each link card's preview. A note link is its
    /// target's UUID linked to the note, which the bridge then makes a link chip.
    static func composeArguments(
        _ paragraphs: [EngineParagraph],
        cards: any NotesLinkCardFetching,
        bareCards: inout [String]
    ) async throws -> [[String: Any]] {
        var staged: [URL] = []
        defer { staged.forEach { try? FileManager.default.removeItem(at: $0) } }
        let objects = paragraphs.compactMap(\.object)
        var made = try await objectArguments(
            objects,
            files: objects.map { _ in nil },
            cards: cards,
            staged: &staged,
            bareCards: &bareCards
        )[...]
        return paragraphs.map { paragraph in
            var out: [String: Any] = ["style": paragraph.style]
            if paragraph.checked { out["checked"] = true }
            if paragraph.object != nil {
                out["object"] = made.popFirst() ?? [:]
                return out
            }
            out["runs"] = paragraph.runs.filter { !$0.text.isEmpty }.map { run -> [String: Any] in
                var item: [String: Any] = ["text": run.text]
                if run.bold { item["bold"] = true }
                if run.italic { item["italic"] = true }
                if run.underline { item["underline"] = true }
                if run.strikethrough { item["strikethrough"] = true }
                if let highlight = run.highlight { item["highlight"] = highlight }
                if let color = run.color { item["color"] = color }
                if let link = run.link { item["link"] = link }
                if let target = run.noteLink { item["link"] = "applenotes://showNote?identifier=\(target)" }
                return item
            }
            return out
        }
    }

    /// A table block's rows, held to the rules of `notes_table`; without any, the empty table. A cell may be any scalar; null is an empty cell.
    private static func engineTableRows(_ raw: Any?) throws -> [[String]] {
        let rows = (raw as? [Any])?.map { row -> Any in
            guard let cells = row as? [Any] else { return row }
            return cells.map { cell -> Any in
                if cell is NSNull { return "" }
                guard let number = cell as? NSNumber else { return cell }
                if CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue ? "true" : "false" }
                return number.stringValue
            }
        }
        if raw == nil || raw is NSNull || rows?.isEmpty == true { return NotesPrivate.emptyTableRows }
        return try NotesPrivate.tableRows(["rows": rows ?? raw ?? NSNull()])
    }

    /// An attachment block: `file` (a path in the attachments folder), or `base64`, as `insert_attachment` takes them.
    private static func engineFile(_ object: [String: Any], _ label: String) throws -> EngineObject {
        for key in ["pasteboard", "fromPasteboard"] where object[key] != nil {
            throw fail(
                "unsupported_block",
                "\(label): an edit doesn't read the clipboard. Use notes_attach_clipboard, or give a file."
            )
        }
        try NotesPrivate.reject(object, allowed: ["type", "file", "base64", "filename", "uti"])
        let filename = try NotesPrivate.string(object, "filename", limit: 200)
        if let filename {
            do { _ = try NotesAttachmentStaging.safeFilename(filename) } catch {
                throw fail("invalid_filename", "\(label): \(error.localizedDescription)")
            }
        }
        let uti = try NotesPrivate.string(object, "uti", limit: 200)
        switch (object["file"], object["base64"]) {
        case (let path as String, nil):
            guard path.hasPrefix("/"), path.count <= 4_096 else {
                throw fail("invalid_path", "\(label): file must be a full path.")
            }
            return .file(.path(path), filename: filename, uti: uti)
        case (nil, let encoded as String):
            guard let filename else {
                throw fail("missing_filename", "\(label): base64 needs a filename.")
            }
            guard encoded.utf8.count <= maxBase64Length else {
                throw fail("invalid_base64", "\(label): the file is over the attach limit.")
            }
            return .file(.base64(encoded, filename: filename), filename: nil, uti: uti)
        default:
            throw fail("invalid_blocks", "\(label): an attachment needs file, or base64 with a filename.")
        }
    }

    /// An operation whose selector is an attachment: blocks take its place, and none deletes it. Nil for other ones.
    private static func engineAttachmentReplacement(_ object: [String: Any]) throws -> EngineOperation? {
        guard let selector = object["selector"] as? [String: Any], selector["kind"] as? String == "attachment" else {
            return nil
        }
        try NotesPrivate.reject(object, allowed: ["id", "op", "selector", "replacement", "expectedCount"])
        try NotesPrivate.reject(selector, allowed: ["kind", "identifier", "expectedUti"])
        guard object["op"] as? String ?? "replace" == "replace" else {
            throw fail("invalid_selector", "An attachment selector cannot anchor this op; anchor a paragraph instead.")
        }
        guard try engineCount(object["expectedCount"] ?? 1, "expectedCount") == 1 else {
            throw fail("invalid_expectedCount", "expectedCount must be 1 for an attachment selector.")
        }
        guard let replacement = object["replacement"] as? [String: Any], replacement.count == 1,
            let blocks = replacement["blocks"] as? [Any]
        else { throw fail("invalid_replacement", "An attachment selector must use blocks for its replacement.") }
        var uti: String?
        if let given = selector["expectedUti"] {
            guard let text = given as? String, !text.isEmpty else {
                throw fail("invalid_selector", "expectedUti must be a type identifier.")
            }
            uti = text
        }
        guard let identifier = selector["identifier"] as? String else {
            throw fail("invalid_selector", "An attachment selector needs its identifier.")
        }
        return EngineOperation(
            selector: .attachment(try attachmentID(["attachment": identifier]), expectedUTI: uti),
            change: .blocks(try engineParagraphs(blocks))
        )
    }

    private static func engineOperation(_ object: [String: Any]) throws -> EngineOperation {
        let op = object["op"] as? String ?? "replace"
        guard ["replace", "insert_after", "trim_line_breaks_before"].contains(op) else {
            throw fail("invalid_operation", "op must be one of replace, insert_after, trim_line_breaks_before.")
        }
        let trims = op == "trim_line_breaks_before"
        try NotesPrivate.reject(
            object,
            allowed: trims
                ? ["id", "op", "selector", "expectedCount", "expectedLineBreaksBefore", "lineBreaksBefore"]
                : ["id", "op", "selector", "replacement", "expectedCount"]
        )
        let expectedCount = try engineCount(object["expectedCount"] ?? 1, "expectedCount")
        guard let given = object["selector"] as? [String: Any] else {
            throw fail("missing_selector", "selector is required and must be an object.")
        }
        let occurrence = try given["occurrence"].map { try engineCount($0, "occurrence") }
        if let occurrence, occurrence > expectedCount {
            throw fail("invalid_selector", "occurrence must not exceed expectedCount.")
        }
        func style(_ key: String) throws -> String {
            guard let name = given[key] as? String, engineSelectorStyles.contains(name) else {
                throw fail(
                    "invalid_selector",
                    "selector \(key) must be one of \(engineSelectorStyles.joined(separator: ", "))."
                )
            }
            return name
        }
        let selector: EngineOperation.Selector
        switch given["kind"] as? String {
        case "text":
            try NotesPrivate.reject(
                given,
                allowed: Set(["kind", "text", "scope", "match", "occurrence"] + (trims ? ["expectedStyle"] : []))
            )
            guard let find = given["text"] as? String, !find.isEmpty, find.utf16.count <= maxFindLength else {
                throw fail("invalid_selector", "A text selector needs its text, at most \(maxFindLength) characters.")
            }
            guard let scope = (given["scope"] ?? "body") as? String,
                ["body", "title", "all"].contains(scope)
            else { throw fail("invalid_selector", "selector scope must be one of body, title, all.") }
            guard let match = (given["match"] ?? "substring") as? String,
                ["substring", "equals"].contains(match)
            else { throw fail("invalid_selector", "selector match must be one of substring, equals.") }
            selector = .text(try engineText(find, "selector"), scope: scope, equals: match == "equals")
        case "blank":
            try NotesPrivate.reject(given, allowed: ["kind", "style", "occurrence"])
            selector = .blank(try style("style"))
        case "styled":
            try NotesPrivate.reject(given, allowed: ["kind", "style", "occurrence"])
            guard op == "insert_after" else {
                throw fail(
                    "invalid_selector",
                    "A styled selector names a paragraph without quoting it, so it can only anchor an insert_after."
                )
            }
            selector = .styled(try style("style"))
        default:
            throw fail("invalid_selector", "selector.kind must be 'text', 'blank', 'styled', or 'attachment'.")
        }

        if trims {
            guard case .text(_, scope: "body", equals: true) = selector else {
                throw fail(
                    "invalid_selector",
                    "trim_line_breaks_before needs a text selector with scope body and match equals."
                )
            }
            let expected = try engineCount(object["expectedLineBreaksBefore"], "expectedLineBreaksBefore")
            let desired = try engineCount(object["lineBreaksBefore"], "lineBreaksBefore")
            guard desired <= expected else {
                throw fail("invalid_lineBreaksBefore", "lineBreaksBefore must not exceed expectedLineBreaksBefore.")
            }
            return EngineOperation(
                selector: selector,
                change: .trimLineBreaks(style: try style("expectedStyle"), expected: expected, desired: desired),
                expectedCount: expectedCount,
                occurrence: occurrence
            )
        }

        guard let replacement = object["replacement"] as? [String: Any] else {
            throw fail("missing_replacement", "replacement is required and must be an object.")
        }
        try NotesPrivate.reject(replacement, allowed: ["text", "runs", "blocks"])
        guard replacement.count == 1 else {
            throw fail("invalid_replacement", "replacement requires exactly one of text, runs, or blocks.")
        }
        let blocks = replacement["blocks"] as? [Any]
        let change: EngineOperation.Change
        if op == "insert_after" {
            guard let blocks, !blocks.isEmpty else {
                throw fail("invalid_replacement", "insert_after requires a non-empty blocks array.")
            }
            change = .insertAfter(try engineParagraphs(blocks))
        } else if case .blank = selector {
            guard let blocks, blocks.isEmpty else {
                throw fail(
                    "invalid_replacement",
                    "A blank selector only deletes: its replacement must be an empty blocks array."
                )
            }
            change = .blocks([])
        } else if let blocks {
            if blocks.count == 1, let only = blocks[0] as? [String: Any], only["type"] as? String == "title" {
                change = .title(try engineContent(only, "The title block"))
            } else {
                change = .blocks(try engineParagraphs(blocks))
            }
        } else if replacement["runs"] != nil {
            change = .runs(try engineRuns(replacement["runs"], requireText: true))
        } else if let text = replacement["text"] as? String {
            change = .text(try engineText(text, "replacement"))
        } else {
            throw fail("invalid_replacement", "replacement text must be a string and blocks an array.")
        }
        return EngineOperation(
            selector: selector,
            change: change,
            expectedCount: expectedCount,
            occurrence: occurrence
        )
    }

    /// Where a selector matches: a paragraph and a range of its text, in UTF-16 units.
    private struct EngineMatch {
        var paragraph: Int
        var range: Range<Int>
    }

    /// Every match of an operation's selector, held to its `expectedCount`, or the one that `occurrence` picks.
    private static func matches(of operation: EngineOperation, in shown: [Paragraph]) throws -> [EngineMatch] {
        var found: [EngineMatch] = []
        for (index, paragraph) in shown.enumerated() {
            let text = paragraph.text as NSString
            let whole = EngineMatch(paragraph: index, range: 0 ..< text.length)
            switch operation.selector {
            case .text(let find, let scope, let equals):
                let isTitle = paragraph.selectorStyle == "title"
                guard text.length > 0, scope == "all" || (scope == "title") == isTitle else { continue }
                if equals {
                    if text.isEqual(to: find) { found.append(whole) }
                    continue
                }
                var begin = 0
                while begin < text.length {
                    let hit = text.range(
                        of: find,
                        options: [],
                        range: NSRange(location: begin, length: text.length - begin)
                    )
                    guard hit.location != NSNotFound, hit.length > 0 else { break }
                    found.append(EngineMatch(paragraph: index, range: hit.location ..< NSMaxRange(hit)))
                    begin = NSMaxRange(hit)
                }
            case .blank(let style):
                let isBlank =
                    !paragraph.text.contains("\u{FFFC}")
                    && paragraph.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                if isBlank, paragraph.selectorStyle == style { found.append(whole) }
            case .styled(let style):
                if paragraph.selectorStyle == style { found.append(whole) }
            case .attachment(let identifier, let expected):
                guard
                    let at = paragraph.attachmentIDs.firstIndex(where: {
                        $0.caseInsensitiveCompare(identifier) == .orderedSame
                    })
                else { continue }
                let type = paragraph.attachmentTypes.indices.contains(at) ? paragraph.attachmentTypes[at] : ""
                guard !type.hasPrefix(inlineTypePrefix) else {
                    throw fail(
                        "inline_attachment",
                        "That is a tag, mention, note link or divider in the text, which an attachment selector doesn't replace."
                    )
                }
                guard expected == nil || expected == type else {
                    throw fail(
                        "selector_conflict",
                        "That attachment's type is \(type.isEmpty ? "unknown" : type), not \(expected ?? ""). Nothing was changed."
                    )
                }
                guard paragraph.text.unicodeScalars.allSatisfy({ $0 == "\u{FFFC}" }),
                    paragraph.attachmentIDs.allSatisfy({ $0 == paragraph.attachmentIDs[at] })
                else {
                    throw fail(
                        "incompatible_selection",
                        "That attachment shares its paragraph with text or another attachment, so blocks can't take its place. Delete it with an operation alone in its call, and insert the blocks in another."
                    )
                }
                found.append(whole)
            }
        }
        if case .attachment(let identifier, _) = operation.selector, found.isEmpty {
            throw fail(
                "attachment_not_found",
                UUID(uuidString: identifier) == nil
                    ? "Name the attachment by its identifier (a UUID, listed by notes_structure) to replace it with blocks or alongside other operations."
                    : "The note's text has no attachment with that identifier. notes_structure lists each one's (objects)."
            )
        }
        guard found.count == operation.expectedCount else {
            throw fail(
                "selector_conflict",
                "The selector matches \(found.count) times and expectedCount is \(operation.expectedCount), so nothing was changed. Read the note again, or set expectedCount to the matches you mean."
            )
        }
        return operation.occurrence.map { [found[$0 - 1]] } ?? found
    }

    struct ResolvedOperations: Equatable {
        var edits: [NoteEdit] = []
        var paragraphStyles: [Int: [ParagraphSpec]] = [:]
        var formats: [Format] = []
        /// The objects in the paragraphs that the edits add, in the order of the edited note.
        var objects: [EngineObject] = []
        var removed: [RemovedAttachment] = []
        /// The edits (by index) that delete the paragraph of a removed attachment.
        var removingEdits: Set<Int> = []
    }

    static let inlineTypePrefix = "com.apple.notes.inlinetextattachment"

    /// Turns operations into edits of the note they were matched to.
    ///
    /// As in the engine, every selector is matched against the note as it stands, never as an earlier operation left
    /// it, and operations that touch the same text are refused. The edits come out from the end of the note to its
    /// start, so the paragraph indexes and offsets of the later ones still hold. The formats count the edited note.
    ///
    /// `runEdges` are, for each paragraph, the offsets where its formatting changes. Plain replacement text takes the
    /// formatting of what it replaces, so a match that spans two kinds is refused rather than flattened to one.
    static func resolve(
        _ operations: [EngineOperation],
        in paragraphs: [Paragraph],
        runEdges: [[Int]] = []
    ) throws -> ResolvedOperations {
        /// What happens to one of the note's paragraphs.
        struct Slot {
            var replacements: [(range: Range<Int>, runs: [EngineRun], formatted: Bool)] = []
            var insert: [EngineParagraph]?
            /// The paragraphs that take this one's place; none deletes it.
            var blocks: [EngineParagraph]?
        }
        let shown = counted(paragraphs)
        var slots: [Int: Slot] = [:]
        var removed: [Int: RemovedAttachment] = [:]
        var targets = 0
        let overlap = fail(
            "overlapping_operations",
            "Two operations, or two matches of one, change the same place in the note. Nothing was changed."
        )
        func remove(_ index: Int, putting blocks: [EngineParagraph] = []) throws {
            guard slots[index] == nil else { throw overlap }
            slots[index] = Slot(blocks: blocks)
        }

        for (number, operation) in operations.enumerated() {
            do {
                for match in try matches(of: operation, in: shown) {
                    targets += 1
                    guard targets <= maxOperationTargets else {
                        throw fail("too_many_matches", "One call can change at most \(maxOperationTargets) places.")
                    }
                    let index = match.paragraph
                    let isTitle = shown[index].selectorStyle == "title"
                    let isWhole = match.range == 0 ..< shown[index].text.utf16.count
                    func replace(with runs: [EngineRun], formatted: Bool) throws {
                        var slot = slots[index] ?? Slot()
                        guard slot.blocks == nil, !slot.replacements.contains(where: { $0.range.overlaps(match.range) })
                        else { throw overlap }
                        slot.replacements.append((match.range, runs, formatted))
                        slots[index] = slot
                    }
                    switch operation.change {
                    case .text(let text):
                        // Deleting text keeps no formatting, so it may span more than one kind.
                        let edges = !text.isEmpty && runEdges.indices.contains(index) ? runEdges[index] : []
                        guard !edges.contains(where: { match.range.lowerBound < $0 && $0 < match.range.upperBound })
                        else {
                            throw fail(
                                "mixed_formatting",
                                "The text it replaces has more than one kind of formatting, so plain replacement text can't keep it. Give the replacement as runs, which say their own formatting."
                            )
                        }
                        try replace(with: [EngineRun(text: text)], formatted: false)
                    case .runs(let runs): try replace(with: runs, formatted: true)
                    case .title(let runs):
                        guard isTitle, isWhole else {
                            throw fail(
                                "title_invariant",
                                "A title block replaces only the whole title paragraph (scope title, match equals)."
                            )
                        }
                        try replace(with: runs, formatted: true)
                    case .blocks(let blocks):
                        guard isWhole else {
                            throw fail(
                                "unsupported_replacement",
                                "Blocks replace a whole paragraph, and the selector matches part of one. Use match equals, or replace the text with text or runs."
                            )
                        }
                        guard !isTitle else {
                            throw fail(
                                "title_invariant",
                                "The title can't be deleted or replaced with other blocks. Use one title block."
                            )
                        }
                        try remove(index, putting: blocks)
                        if case .attachment = operation.selector {
                            removed[index] = RemovedAttachment(
                                identifier: shown[index].attachmentIDs.first ?? "",
                                type: shown[index].attachmentTypes.first ?? "",
                                paragraph: index
                            )
                        }
                    case .insertAfter(let blocks):
                        var slot = slots[index] ?? Slot()
                        guard slot.blocks == nil, slot.insert == nil else { throw overlap }
                        slot.insert = blocks
                        slots[index] = slot
                    case .trimLineBreaks(let style, let expected, let desired):
                        guard shown[index].selectorStyle == style else {
                            throw fail(
                                "selector_conflict",
                                "The paragraph's style is \(shown[index].selectorStyle), not \(style)."
                            )
                        }
                        // Each empty paragraph right before it is one line break, and so is the end of the text above.
                        var first = index
                        while first > 0, shown[first - 1].text.isEmpty { first -= 1 }
                        let observed = index - first + (first > 0 ? 1 : 0)
                        guard observed == expected else {
                            throw fail(
                                "selector_conflict",
                                "The paragraph has \(observed) line breaks before it, not \(expected)."
                            )
                        }
                        for blank in index - (observed - desired) ..< index { try remove(blank) }
                    }
                }
            } catch let error as NotesPrivate.Failure {
                throw fail(error.code, "Operation \(number): \(error.message)")
            }
        }

        var out = ResolvedOperations()
        // The formats, from the start of the note, counting the paragraphs as the edits leave them.
        var final = 0
        func addFormats(_ runs: [EngineRun], from start: Int, explicit: Bool) {
            var at = start
            for run in runs where !run.text.isEmpty {
                let end = at + run.text.utf16.count
                defer { at = end }
                guard explicit || !run.isPlain else { continue }
                var format = Format(paragraph: .index(final))
                format.range = at ..< end
                // In existing text a run says all its formatting, or it would take that of the text it replaces.
                format.bold = run.bold || explicit ? run.bold : nil
                format.italic = run.italic || explicit ? run.italic : nil
                format.underline = run.underline || explicit ? run.underline : nil
                format.strikethrough = run.strikethrough || explicit ? run.strikethrough : nil
                format.highlight = run.highlight.map { .set($0) } ?? (explicit ? .clear : nil)
                format.color = run.color.map { .set($0) } ?? (explicit ? .clear : nil)
                format.link = run.link.map { .set($0) }
                out.formats.append(format)
            }
        }
        func addParagraphs(_ added: [EngineParagraph]) {
            for paragraph in added {
                addFormats(paragraph.runs, from: 0, explicit: false)
                if let object = paragraph.object { out.objects.append(object) }
                final += 1
            }
        }
        var added = 0
        for index in shown.indices {
            guard var slot = slots[index] else {
                final += 1
                continue
            }
            if let blocks = slot.blocks {
                added += blocks.reduce(0) { $0 + $1.text.utf16.count }
                addParagraphs(blocks)
                continue
            }
            slot.replacements.sort { $0.range.lowerBound < $1.range.lowerBound }
            slots[index] = slot
            var shift = 0
            let left = NSMutableString(string: shown[index].text)
            for item in slot.replacements {
                let text = item.runs.map(\.text).joined()
                let start = item.range.lowerBound + shift
                left.replaceCharacters(in: NSRange(location: start, length: item.range.count), with: text)
                if item.formatted { addFormats(item.runs, from: start, explicit: true) }
                shift += text.utf16.count - item.range.count
                added += text.utf16.count
            }
            if shown[index].selectorStyle == "title", !slot.replacements.isEmpty,
                (left as String).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                throw fail("title_invariant", "The operations would leave the note's title empty.")
            }
            final += 1
            if let insert = slot.insert {
                added += insert.reduce(0) { $0 + $1.text.utf16.count }
                addParagraphs(insert)
            }
        }
        guard out.objects.count <= maxEngineObjects else {
            throw fail(
                "too_many_objects",
                "One call can add at most \(maxEngineObjects) dividers, tables, files and link cards."
            )
        }
        guard added <= NotesPrivate.maxContentLength else {
            throw fail(
                "invalid_edits",
                "The operations add more than \(NotesPrivate.maxContentLength) characters in all."
            )
        }

        var starts: [Int] = []
        var offset = 0
        for paragraph in shown {
            starts.append(offset)
            offset += paragraph.text.utf16.count + 1
        }
        func insert(_ blocks: [EngineParagraph], after index: Int) {
            let specs = blocks.map { ParagraphSpec(style: $0.style, checked: $0.checked) }
            if specs.contains(where: { !topoTextStyles.contains($0.style) }) {
                out.paragraphStyles[out.edits.count] = specs
            }
            out.edits.append(
                .insertParagraphs(
                    blocks.map {
                        NoteEdit.NewParagraph($0.text, style: styles[$0.style] ?? .body, isChecked: $0.checked)
                    },
                    at: .after(.index(index))
                )
            )
        }
        for index in slots.keys.sorted(by: >) {
            guard let slot = slots[index] else { continue }
            if let blocks = slot.blocks {
                if !blocks.isEmpty { insert(blocks, after: index) }
                if removed[index] != nil { out.removingEdits.insert(out.edits.count) }
                out.edits.append(.deleteParagraphs(.index(index), through: nil))
                continue
            }
            if let blocks = slot.insert { insert(blocks, after: index) }
            for item in slot.replacements.reversed() {
                let start = starts[index]
                out.edits.append(
                    .replaceText(
                        .range(start + item.range.lowerBound ..< start + item.range.upperBound),
                        with: item.runs.map(\.text).joined()
                    )
                )
            }
        }
        out.removed = removed.values.sorted { $0.paragraph < $1.paragraph }
        return out
    }

    private static let topoTextStyles: Set<String> = ["body", "bulleted", "numbered", "checklist"]

    /// The styles that an `insert_paragraphs` edit gives its paragraphs, one for each, or nil for other ops.
    private static func newParagraphSpecs(_ object: [String: Any]) throws -> [ParagraphSpec]? {
        guard object["op"] as? String == "insert_paragraphs", let raw = object["paragraphs"] as? [Any] else {
            return nil
        }
        return raw.map { item in
            let value = item as? [String: Any] ?? [:]
            return ParagraphSpec(
                style: value["style"] as? String ?? "body",
                checked: value["checked"] as? Bool ?? false
            )
        }
    }

    /// The characters that a call may carry in all, so a call stays within what a note can hold.
    private struct Budget {
        var remaining: Int
        mutating func spend(_ text: String) throws {
            remaining -= text.utf16.count
            if remaining < 0 {
                throw fail(
                    "invalid_edits",
                    "The edits carry more than \(NotesPrivate.maxContentLength) characters in all."
                )
            }
        }
    }

    private static func format(_ object: [String: Any], op: String, budget: inout Budget) throws -> Format {
        try NotesPrivate.reject(object, allowed: (opProperties[op] ?? []).union(["op"]))
        let wholeNote = op == "format_text" ? try NotesPrivate.bool(object, "whole_note") ?? false : false
        if wholeNote, object["paragraph"] != nil {
            throw fail("invalid_arguments", "Pass paragraph or whole_note, not both.")
        }
        let paragraph = wholeNote ? nil : try anchor(object, "paragraph", &budget)
        if op == "set_style" {
            guard let name = object["style"] as? String, paragraphStyleNames.contains(name) else {
                throw fail("invalid_style", "style must be one of: \(paragraphStyleNames.joined(separator: ", ")).")
            }
            return Format(
                paragraph: paragraph,
                style: name,
                clearBold: try NotesPrivate.bool(object, "clear_bold") ?? false
            )
        }
        var out = Format(paragraph: paragraph)
        if object["find"] != nil {
            out.find = try text(object, "find", &budget, limit: maxFindLength)
        } else if object["occurrence"] != nil {
            throw fail("invalid_arguments", "occurrence goes with find.")
        }
        out.occurrence = object["occurrence"] == nil ? nil : try integer(object, "occurrence", minimum: 1)
        out.bold = try NotesPrivate.bool(object, "bold")
        out.italic = try NotesPrivate.bool(object, "italic")
        out.underline = try NotesPrivate.bool(object, "underline")
        out.strikethrough = try NotesPrivate.bool(object, "strikethrough")
        if let raw = object["link"] {
            if raw is NSNull {
                out.link = .remove
            } else if let given = raw as? String {
                let url = try linkTarget(given)
                try budget.spend(url)
                out.link = .set(url)
            } else {
                throw fail("invalid_link", "link must be an address (a string), or null to remove links.")
            }
        }
        if let raw = object["highlight"] {
            if raw is NSNull {
                out.highlight = .clear
            } else if let given = raw as? String, let code = highlightColors[given] {
                out.highlight = .set(code)
            } else {
                throw fail(
                    "invalid_highlight",
                    "highlight must be one of: \(highlightColors.keys.sorted().joined(separator: ", ")), or null to remove highlighting."
                )
            }
        }
        let runChange =
            [out.bold, out.italic, out.underline, out.strikethrough].contains { $0 != nil }
            || out.highlight != nil
        guard runChange || out.link != nil else {
            throw fail(
                "invalid_arguments",
                "format_text needs at least one of bold, italic, underline, strikethrough (true to set it, false to clear it), link (an address, or null to remove links), or highlight (a color name, or null to remove highlighting)."
            )
        }
        return out
    }

    private static func edit(_ object: [String: Any], budget: inout Budget) throws -> NoteEdit {
        guard let op = object["op"] as? String, let allowed = opProperties[op] else {
            throw fail("invalid_op", "op must be one of: \(opProperties.keys.sorted().joined(separator: ", ")).")
        }
        try NotesPrivate.reject(object, allowed: allowed.union(["op"]))
        switch op {
        case "replace_text":
            return .replaceText(
                try selection(object, budget: &budget),
                with: try text(object, "with", &budget, empty: true)
            )
        case "delete_text":
            return .deleteText(try selection(object, budget: &budget))
        case "insert_text":
            let new = try text(object, "text", &budget)
            let places = ["before", "after", "start_of_paragraph", "end_of_paragraph", "offset"].filter {
                object[$0] != nil && !(object[$0] is NSNull)
            }
            guard places.count == 1 else {
                throw fail(
                    "invalid_arguments",
                    "insert_text takes exactly one of before, after, start_of_paragraph, end_of_paragraph, offset."
                )
            }
            switch places[0] {
            case "before": return .insertText(new, at: .before(try match(try nested(object, "before"), &budget)))
            case "after": return .insertText(new, at: .after(try match(try nested(object, "after"), &budget)))
            case "start_of_paragraph":
                return .insertText(new, at: .startOfParagraph(try anchor(object, "start_of_paragraph", &budget)))
            case "end_of_paragraph":
                return .insertText(new, at: .endOfParagraph(try anchor(object, "end_of_paragraph", &budget)))
            default: return .insertText(new, at: .offset(try integer(object, "offset", minimum: 0)))
            }
        case "replace_paragraph":
            return .replaceText(
                .paragraphText(try anchor(object, "paragraph", &budget)),
                with: try text(object, "with", &budget, empty: true)
            )
        case "delete_paragraph":
            let through = object["through"] == nil ? nil : try anchor(object, "through", &budget)
            return .deleteParagraphs(try anchor(object, "paragraph", &budget), through: through)
        case "delete_range":
            return .deleteParagraphs(try anchor(object, "from", &budget), through: try anchor(object, "to", &budget))
        case "insert_paragraphs":
            return .insertParagraphs(try newParagraphs(object, &budget), at: try position(object, &budget))
        default:
            guard let checked = try NotesPrivate.bool(object, "checked") else {
                throw fail("missing_checked", "set_checked needs checked (true or false).")
            }
            return .setChecked(checked, at: try anchor(object, "paragraph", &budget))
        }
    }

    private static func text(
        _ object: [String: Any],
        _ key: String,
        _ budget: inout Budget,
        empty: Bool = false,
        limit: Int = NotesPrivate.maxContentLength
    ) throws -> String {
        guard let raw = object[key], !(raw is NSNull) else { throw fail("missing_\(key)", "\(key) is required.") }
        guard let value = raw as? String else { throw fail("invalid_\(key)", "\(key) must be a string.") }
        if value.isEmpty, !empty { throw fail("invalid_\(key)", "\(key) must not be empty.") }
        guard value.utf16.count <= limit else {
            throw fail("invalid_\(key)", "\(key) can be at most \(limit) characters.")
        }
        try budget.spend(value)
        return value
    }

    private static func integer(_ object: [String: Any], _ key: String, minimum: Int) throws -> Int {
        guard let number = object[key] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
            let value = Int(exactly: number), value >= minimum, value < 10_000_000
        else {
            throw fail("invalid_\(key)", "\(key) must be a whole number, \(minimum) or more.")
        }
        return value
    }

    private static func nested(_ object: [String: Any], _ key: String) throws -> [String: Any] {
        guard let value = object[key] as? [String: Any] else {
            throw fail("invalid_\(key)", "\(key) must be an object.")
        }
        return value
    }

    /// A paragraph named by `{"index": n}` or `{"containing": "text"}`.
    private static func anchor(_ object: [String: Any], _ key: String, _ budget: inout Budget) throws
        -> NoteEdit.ParagraphAnchor
    {
        guard object[key] != nil else { throw fail("missing_\(key)", "\(key) is required.") }
        return try anchorValue(try nested(object, key), key, &budget)
    }

    private static func anchorValue(_ value: [String: Any], _ key: String, _ budget: inout Budget) throws
        -> NoteEdit.ParagraphAnchor
    {
        try NotesPrivate.reject(value, allowed: ["index", "containing"])
        switch (value["index"], value["containing"]) {
        case (.some, nil): return .index(try integer(value, "index", minimum: 0))
        case (nil, .some): return .containing(try text(value, "containing", &budget, limit: maxFindLength))
        default:
            throw fail("invalid_\(key)", "\(key) must have either index or containing, not both.")
        }
    }

    /// Text to find: `{"find", "in_paragraph"?, "occurrence"?}`.
    private static func match(_ value: [String: Any], _ budget: inout Budget) throws -> NoteEdit.TextMatch {
        try NotesPrivate.reject(value, allowed: ["find", "in_paragraph", "occurrence"])
        let find = try text(value, "find", &budget, limit: maxFindLength)
        let paragraph = value["in_paragraph"] == nil ? nil : try anchor(value, "in_paragraph", &budget)
        let occurrence = value["occurrence"] == nil ? nil : try integer(value, "occurrence", minimum: 1)
        return try NoteEdit.TextMatch(find, in: paragraph, occurrence: occurrence)
    }

    private static func selection(_ object: [String: Any], budget: inout Budget) throws -> NoteEdit.TextSelection {
        if let raw = object["range"], !(raw is NSNull) {
            guard object["find"] == nil, object["in_paragraph"] == nil, object["occurrence"] == nil else {
                throw fail(
                    "invalid_arguments",
                    "Pass range, or find with optional in_paragraph and occurrence, not both."
                )
            }
            guard let pair = raw as? [Any], pair.count == 2, let start = pair[0] as? NSNumber,
                let end = pair[1] as? NSNumber,
                CFGetTypeID(start) != CFBooleanGetTypeID(), CFGetTypeID(end) != CFBooleanGetTypeID(),
                let lower = Int(exactly: start), let upper = Int(exactly: end), lower >= 0, lower <= upper,
                upper < 10_000_000
            else {
                throw fail("invalid_range", "range must be [start, end], whole numbers from 0, with start at most end.")
            }
            return .range(lower ..< upper)
        }
        // The match's own properties; the edit's other properties were checked against its op.
        let own = object.filter { ["find", "in_paragraph", "occurrence"].contains($0.key) }
        return .match(try match(own, &budget))
    }

    private static let styles: [String: NoteEdit.NewParagraph.Style] = [
        "body": .body, "bulleted": .bulleted, "numbered": .numbered, "checklist": .checklist,
    ]

    private static func newParagraphs(_ object: [String: Any], _ budget: inout Budget) throws -> [NoteEdit.NewParagraph]
    {
        guard let raw = object["paragraphs"] as? [Any], !raw.isEmpty, raw.count <= maxParagraphs else {
            throw fail("invalid_paragraphs", "paragraphs must be an array of 1 to \(maxParagraphs) objects.")
        }
        return try raw.map { item in
            guard let value = item as? [String: Any] else {
                throw fail("invalid_paragraphs", "Each paragraph must be an object with text.")
            }
            try NotesPrivate.reject(value, allowed: ["text", "style", "checked"])
            let words = try text(value, "text", &budget, empty: true)
            var style = NoteEdit.NewParagraph.Style.body
            var name = "body"
            if let given = value["style"] {
                guard let given = given as? String, newParagraphStyleNames.contains(given) else {
                    throw fail(
                        "invalid_style",
                        "style must be one of: \(newParagraphStyleNames.joined(separator: ", "))."
                    )
                }
                name = given
                // The styles TopoText has no name for are written by the native planner, which reads the style from the call.
                style = styles[given] ?? .body
            }
            let checked = try NotesPrivate.bool(value, "checked") ?? false
            if checked, name != "checklist" {
                throw fail("invalid_arguments", "checked applies to checklist paragraphs only.")
            }
            return NoteEdit.NewParagraph(words, style: style, isChecked: checked)
        }
    }

    /// Where new paragraphs go: `{"end": true}`, `{"before": anchor}`, or `{"after": anchor}`.
    private static func position(_ object: [String: Any], _ budget: inout Budget) throws -> NoteEdit.ParagraphPosition {
        let value = try nested(object, "position")
        try NotesPrivate.reject(value, allowed: ["end", "before", "after"])
        guard value.count == 1 else {
            throw fail("invalid_position", "position must have exactly one of end, before, after.")
        }
        if value["end"] != nil {
            guard try NotesPrivate.bool(value, "end") == true else {
                throw fail("invalid_position", "end must be true.")
            }
            return .end
        }
        if value["before"] != nil { return .before(try anchor(value, "before", &budget)) }
        return .after(try anchor(value, "after", &budget))
    }

    // MARK: - TopoText's refusals

    /// A TopoText refusal as the tool's error. TopoText's own sentence holds none of the note's text.
    static func failure(_ error: NoteEditError) -> NotesPrivate.Failure {
        let said = error.errorDescription ?? "The edit could not be made."
        switch error {
        case .noteLocked:
            return fail("note_locked", "That note is password protected, so it cannot be edited.")
        case .unreadableContent:
            return fail(
                "note_not_editable_safely",
                "\(said) Nothing was written. Use notes_append_rich to add to it, or edit it in Notes."
            )
        case .unsupportedDocument:
            return fail("note_not_editable_safely", "\(said) Nothing was written.")
        case .paragraphNotFound:
            return fail(
                "paragraph_not_found",
                "\(said) Run the edits with dryRun for the paragraphs as the edits leave them. Indexes count as each edit applies."
            )
        case .ambiguousParagraph:
            return fail("ambiguous_paragraph", said)
        case .emptyMatchText, .invalidOccurrence, .attachmentCharacterInText:
            return fail("invalid_arguments", said)
        case .textNotFound:
            return fail("text_not_found", said)
        case .ambiguousText:
            return fail("ambiguous_text", said)
        case .occurrenceNotFound:
            return fail("occurrence_not_found", said)
        case .outOfBounds, .splitsCharacter:
            return fail("invalid_position", said)
        case .attachmentInRange:
            return fail("edit_would_delete_attachment", said)
        case .tableInRange, .tableInParagraph, .untypedAttachmentInParagraph, .insideAttachment:
            return fail("edit_touches_table_or_attachment", said)
        case .joinsParagraphs:
            return fail("edit_joins_paragraphs", said)
        case .lineFeedInText:
            return fail("use_insert_paragraphs", said)
        case .notChecklistItem:
            return fail("not_checklist_item", said)
        }
    }

    /// Any error that `edit` or the bridge can throw, as the tool's error.
    static func failure(_ error: any Error) -> any Error {
        if let error = error as? NoteEditError { return failure(error) }
        if error is NotesPrivate.Failure || error is NotesWriteError { return error }
        return fail(
            "edit_failed",
            "The edit could not be planned (\(error.localizedDescription)). Nothing was written."
        )
    }

    // MARK: - Paragraphs and the plan

    /// One paragraph of a note as the bridge reads it, from either side of an edit.
    struct Paragraph: Equatable, Sendable {
        /// The text without its line feed. An attachment is U+FFFC.
        var text: String
        /// What else makes two paragraphs the same: the bridge digests the paragraph's style, indent, checklist
        /// state, the addresses of its links, and the identifiers of its attachments, in order. It holds no offsets,
        /// so text that changes ahead of a link or an attachment doesn't make the paragraph a different one.
        /// Equal text and equal key mean that Notes needs no change there.
        var key: String
        /// The key with the offsets of links and attachments in it, which the read-back compares. Empty when it
        /// can't be known (the text of a paragraph that a native edit changed), and then it isn't compared.
        var fine: String
        var style: String
        var checked: Bool?
        var links: Int
        /// The type identifier of each attachment in the paragraph, in order.
        var attachmentTypes: [String]
        /// The identifier of each, in the same order.
        var attachmentIDs: [String]
        /// The style of the paragraph's line feed, when it has one. A paragraph that starts with a tag, a chip or an
        /// attachment can have no style on that character, so an operation's selector goes by this one.
        var lineStyle: String?
        var selectorStyle: String { lineStyle ?? style }

        init(
            text: String,
            key: String,
            style: String = "body",
            checked: Bool? = nil,
            links: Int = 0,
            fine: String? = nil,
            attachmentTypes: [String] = [],
            attachmentIDs: [String] = []
        ) {
            self.text = text
            self.key = key
            self.fine = fine ?? key
            self.style = style
            self.checked = checked
            self.links = links
            self.attachmentTypes = attachmentTypes
            self.attachmentIDs = attachmentIDs
        }

        init?(_ value: Any) {
            guard let object = value as? [String: Any], let text = object["text"] as? String,
                let key = object["key"] as? String
            else { return nil }
            self.init(
                text: text,
                key: key,
                style: object["style"] as? String ?? "body",
                checked: object["checked"] as? Bool,
                links: (object["links"] as? NSNumber)?.intValue ?? 0,
                fine: object["fine"] as? String,
                attachmentTypes: object["uti"] as? [String] ?? [],
                attachmentIDs: object["ids"] as? [String] ?? []
            )
            lineStyle = object["lineStyle"] as? String
        }
    }

    static func paragraphs(from value: Any?) throws -> [Paragraph] {
        guard let list = value as? [Any], !list.isEmpty else {
            throw fail("bridge_failed", "The NotesShared bridge gave no paragraphs.")
        }
        return try list.map {
            guard let paragraph = Paragraph($0) else {
                throw fail("bridge_failed", "The bridge gave a paragraph without its text.")
            }
            return paragraph
        }
    }

    /// A range of the note's text that Notes replaces with a range of the edited text, in UTF-16 units.
    struct Hunk: Equatable, Sendable {
        var location: Int
        var length: Int
        var afterLocation: Int
        var afterLength: Int
    }

    struct DiffEntry: Equatable, Sendable {
        enum Op: String, Sendable { case replace, insert, delete, restyle }
        var op: Op
        /// Counted over the edited note, from 0. For a delete, the paragraph that now stands there.
        var paragraph: Int
        var before: String?
        var after: String?
        var style: String?
        var checked: Bool?
    }

    struct Plan: Equatable, Sendable {
        /// Applied in this order, which is from the end of the note to its start, so that earlier ranges stay valid.
        var hunks: [Hunk]
        var diff: [DiffEntry]
    }

    private struct Layout {
        var starts: [Int] = []
        var lengths: [Int] = []
        var units: [UInt16] = []
        init(_ paragraphs: [Paragraph]) {
            for (index, paragraph) in paragraphs.enumerated() {
                if index > 0 { units.append(0x0A) }
                starts.append(units.count)
                let own = Array(paragraph.text.utf16)
                lengths.append(own.count)
                units.append(contentsOf: own)
            }
        }
        func contentEnd(_ index: Int) -> Int { starts[index] + lengths[index] }
    }

    private static func identical(_ left: Paragraph, _ right: Paragraph) -> Bool {
        left.key == right.key && left.text == right.text
    }

    private static func isLead(_ unit: UInt16) -> Bool { UTF16.isLeadSurrogate(unit) }
    private static func isTrail(_ unit: UInt16) -> Bool { UTF16.isTrailSurrogate(unit) }

    /// Turns the difference between the note's paragraphs and the edited paragraphs into range edits.
    ///
    /// Paragraphs that are equal never enter a hunk. Within a changed pair the common start and end of the text
    /// are kept, at the boundaries of whole Unicode scalars. A hunk never covers an attachment (U+FFFC); the plan
    /// is refused instead. The exceptions are the paragraphs that operations name: `adding` (indexes in the edited note)
    /// hold a new object each, and `removing` (indexes in the note) an attachment to take out, and every one must be in a hunk. The plan is checked by applying it to the text, so a plan that can't give the edited text is
    /// refused with `edit_mismatch` rather than written.
    static func plan(
        before given: [Paragraph],
        after edited: [Paragraph],
        wholeParagraph: Bool = false,
        lineage: [Int?]? = nil,
        adding: Set<Int> = [],
        removing: Set<Int> = []
    ) throws -> Plan {
        // Paired by where each paragraph came from when that is known, so the diff shows each edit as it was asked for.
        // A pairing that can't be written as range edits falls back to pairing by position.
        if let lineage, lineage.count == edited.count,
            let made = try? paired(
                before: given,
                after: edited,
                wholeParagraph: wholeParagraph,
                lineage: lineage,
                adding: adding,
                removing: removing
            )
        {
            return made
        }
        return try paired(
            before: given,
            after: edited,
            wholeParagraph: wholeParagraph,
            lineage: nil,
            adding: adding,
            removing: removing
        )
    }

    private static func paired(
        before given: [Paragraph],
        after edited: [Paragraph],
        wholeParagraph: Bool,
        lineage: [Int?]?,
        adding: Set<Int>,
        removing: Set<Int>
    ) throws -> Plan {
        guard !given.isEmpty, !edited.isEmpty else { throw fail("edit_mismatch", "The note has no paragraphs.") }
        let before = markedTail(given), after = markedTail(edited)
        let old = Layout(before), new = Layout(after)
        let difference = after.difference(from: before, by: identical)
        var removed = Set<Int>(), inserted = Set<Int>()
        for change in difference {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): inserted.insert(offset)
            }
        }

        var hunks: [Hunk] = []
        var diff: [DiffEntry] = []
        var i = 0, j = 0
        while i < before.count || j < after.count {
            guard removed.contains(i) || inserted.contains(j) else {
                i += 1
                j += 1
                continue
            }
            let firstOld = i, firstNew = j
            while i < before.count, removed.contains(i) { i += 1 }
            while j < after.count, inserted.contains(j) { j += 1 }
            // When the two sides have different numbers of paragraphs, pairing them by position can pair a paragraph that
            // holds an attachment with an unrelated one (a paragraph inserted ahead of it), and then plan to replace it.
            // A paragraph with attachments is instead paired with the paragraph of the same key and attachment count.
            var anchors: [(Int, Int)] = []
            if let lineage {
                var next = firstOld
                for a in firstNew ..< j {
                    guard let b = lineage[a], (next ..< i).contains(b) else { continue }
                    anchors.append((b, a))
                    next = b + 1
                }
            } else if i - firstOld != j - firstNew {
                var next = firstNew
                for b in firstOld ..< i where before[b].text.contains("\u{FFFC}") {
                    let marks = before[b].text.filter { $0 == "\u{FFFC}" }.count
                    if let a = (next ..< j).first(where: {
                        after[$0].key == before[b].key && after[$0].text.filter { $0 == "\u{FFFC}" }.count == marks
                    }) {
                        anchors.append((b, a))
                        next = a + 1
                    }
                }
            }
            func pairUp(_ b: Int, _ a: Int) throws {
                guard !identical(before[b], after[a]) else { return }
                hunks.append(
                    contentsOf: try pairHunks(
                        b,
                        a,
                        before: before,
                        after: after,
                        old: old,
                        new: new,
                        wholeParagraph: wholeParagraph
                    )
                )
                let textChanged = before[b].text != after[a].text
                diff.append(
                    DiffEntry(
                        op: textChanged ? .replace : .restyle,
                        paragraph: a,
                        before: before[b].text,
                        after: after[a].text,
                        style: after[a].style,
                        checked: after[a].checked
                    )
                )
            }
            func group(_ firstOld: Int, _ i: Int, _ firstNew: Int, _ j: Int) throws {
                // The note's empty last paragraph, which the edited document fills with paragraphs added at the end of the
                // note: the edited document has no empty paragraph after them. The tail has no line feed to replace and
                // nothing after it, so those paragraphs, whatever their number or style, go in where it was.
                let tailTaken =
                    i == before.count && before.count > 1 && before[i - 1].text.isEmpty
                    && removed.contains(i - 1) && j == after.count && j - firstNew >= i - firstOld
                let paired = tailTaken ? i - firstOld - 1 : min(i - firstOld, j - firstNew)
                for k in 0 ..< paired {
                    try pairUp(firstOld + k, firstNew + k)
                }
                if tailTaken {
                    let a0 = firstNew + paired
                    hunks.append(
                        Hunk(
                            location: old.units.count,
                            length: 0,
                            afterLocation: new.starts[a0],
                            afterLength: new.units.count - new.starts[a0]
                        )
                    )
                    for a in a0 ..< j {
                        diff.append(
                            DiffEntry(
                                op: .insert,
                                paragraph: a,
                                before: nil,
                                after: after[a].text,
                                style: after[a].style,
                                checked: after[a].checked
                            )
                        )
                    }
                } else if j - firstNew > paired {
                    let (a0, a1) = (firstNew + paired, j)
                    hunks.append(try insertionHunk(at: firstOld + paired, after: a0 ..< a1, old: old, new: new))
                    for a in a0 ..< a1 {
                        diff.append(
                            DiffEntry(
                                op: .insert,
                                paragraph: a,
                                before: nil,
                                after: after[a].text,
                                style: after[a].style,
                                checked: after[a].checked
                            )
                        )
                    }
                } else if i - firstOld > paired {
                    let (b0, b1) = (firstOld + paired, i)
                    hunks.append(deletionHunk(b0 ..< b1, old: old))
                    for b in b0 ..< b1 {
                        diff.append(
                            DiffEntry(
                                op: .delete,
                                paragraph: min(firstNew + paired, after.count - 1),
                                before: before[b].text,
                                after: nil,
                                style: before[b].style,
                                checked: before[b].checked
                            )
                        )
                    }
                }
            }
            var (o, n) = (firstOld, firstNew)
            for (b, a) in anchors + [(i, j)] {
                if o < b, n < a, lineage != nil, !(b == before.count && before[b - 1].key == "tail") {
                    // Paragraphs deleted and others added in the same place, not one turned into the other.
                    try group(o, b, n, n)
                    try group(b, b, n, a)
                } else if o < b || n < a {
                    try group(o, b, n, a)
                }
                if b < i { try pairUp(b, a) }
                (o, n) = (b + 1, a + 1)
            }
        }

        let ordered = hunks.sorted { ($0.location + $0.length, $0.location) > ($1.location + $1.length, $1.location) }
        try check(ordered, old: old, new: new, adding: adding, removing: removing)
        return Plan(hunks: ordered, diff: diff.sorted { $0.paragraph < $1.paragraph })
    }

    /// The paragraphs with an empty last paragraph, the one after a final line feed, marked as the tail.
    ///
    /// That paragraph has no character to carry a style, so its key says nothing an edit can change. Left as it
    /// was, its key can equal the key of an empty paragraph in the middle of the note, and the diff may then pair
    /// the tail with that one instead of with the other note's tail. The pair differs in key, the tail has no line
    /// feed to restyle, and the edit was refused as "the style of an empty last paragraph". Marked, a tail only
    /// ever matches a tail.
    private static func markedTail(_ paragraphs: [Paragraph]) -> [Paragraph] {
        guard paragraphs.count > 1, paragraphs[paragraphs.count - 1].text.isEmpty else { return paragraphs }
        var marked = paragraphs
        marked[marked.count - 1].key = "tail"
        return marked
    }

    /// The edited paragraphs with an empty last paragraph given the note's own key when the note also ends in one,
    /// which is the key that the saved note still has there after the edit, and so the one the read-back expects.
    static func settledTail(before: [Paragraph], after: [Paragraph]) -> [Paragraph] {
        guard let last = before.last, let edited = after.last, before.count > 1, after.count > 1,
            last.text.isEmpty, edited.text.isEmpty, last.key != edited.key
        else { return after }
        var settled = after
        settled[settled.count - 1].key = last.key
        settled[settled.count - 1].fine = last.fine
        return settled
    }

    /// The ranges that turn paragraph `b` of the note into paragraph `a` of the edited note.
    private static func pairHunks(
        _ b: Int,
        _ a: Int,
        before: [Paragraph],
        after: [Paragraph],
        old: Layout,
        new: Layout,
        wholeParagraph: Bool
    ) throws -> [Hunk] {
        let location = old.starts[b], length = old.lengths[b]
        let afterLocation = new.starts[a], afterLength = new.lengths[a]
        guard before[b].key == after[a].key else {
            var length = length, afterLength = afterLength
            if length == 0 || afterLength == 0 {
                // A style change has to replace characters. An empty paragraph's only one is its line feed.
                guard b + 1 < before.count, a + 1 < after.count else {
                    throw fail(
                        "edit_mismatch",
                        "The edit would change the style of the note's empty last paragraph (the one after a final line feed), which has no character to carry a style. Add text to it first, or insert paragraphs at the end."
                    )
                }
                length += 1
                afterLength += 1
            }
            return [Hunk(location: location, length: length, afterLocation: afterLocation, afterLength: afterLength)]
        }
        // A paragraph with no link or attachment is replaced whole when TopoText's document gives the new text, so
        // that every character takes the attributes that document gave it. Trimming the shared start and end would
        // leave a changed paragraph's last characters in the old trailing run (a bold ")" that the edit replaced).
        if wholeParagraph, before[b].links == 0, after[a].links == 0,
            !Array(old.units[location ..< location + length]).contains(0xFFFC),
            !Array(new.units[afterLocation ..< afterLocation + afterLength]).contains(0xFFFC)
        {
            return [Hunk(location: location, length: length, afterLocation: afterLocation, afterLength: afterLength)]
        }
        // The same style: only the text between the shared start and end of each stretch changes.
        // An attachment (U+FFFC) splits a paragraph into stretches, so text on both sides of one can change
        // without a range ever covering it. Unequal numbers of attachments leave one stretch, which is refused.
        let own = Array(old.units[location ..< location + length]),
            other = Array(new.units[afterLocation ..< afterLocation + afterLength])
        let stretches = [own, other].map { units -> [Range<Int>] in
            var out: [Range<Int>] = []
            var start = 0
            for (index, unit) in units.enumerated() where unit == 0xFFFC {
                out.append(start ..< index)
                start = index + 1
            }
            out.append(start ..< units.count)
            return out
        }
        guard stretches[0].count == stretches[1].count else {
            return [Hunk(location: location, length: length, afterLocation: afterLocation, afterLength: afterLength)]
        }
        var hunks: [Hunk] = []
        for (mine, theirs) in zip(stretches[0], stretches[1]) {
            let (x, y) = (Array(own[mine]), Array(other[theirs]))
            if x == y { continue }
            var prefix = 0
            while prefix < min(x.count, y.count), x[prefix] == y[prefix] { prefix += 1 }
            // Not in the middle of a surrogate pair, which is one character.
            while prefix > 0, isLead(x[prefix - 1]) { prefix -= 1 }
            var suffix = 0
            while suffix < min(x.count, y.count) - prefix, x[x.count - 1 - suffix] == y[y.count - 1 - suffix] {
                suffix += 1
            }
            while suffix > 0, isTrail(x[x.count - suffix]) { suffix -= 1 }
            hunks.append(
                Hunk(
                    location: location + mine.lowerBound + prefix,
                    length: x.count - prefix - suffix,
                    afterLocation: afterLocation + theirs.lowerBound + prefix,
                    afterLength: y.count - prefix - suffix
                )
            )
        }
        return hunks
    }

    /// New paragraphs `new` before the paragraph `index` of the note, or at its end when `index` is past the last.
    private static func insertionHunk(at index: Int, after range: Range<Int>, old: Layout, new: Layout) throws -> Hunk {
        let end = range.upperBound < new.starts.count ? new.starts[range.upperBound] : new.units.count
        if index < old.starts.count {
            return Hunk(
                location: old.starts[index],
                length: 0,
                afterLocation: new.starts[range.lowerBound],
                afterLength: end - new.starts[range.lowerBound]
            )
        }
        // At the end of the note, whose last paragraph has no line feed, the line feed that precedes the new ones goes with them.
        guard range.lowerBound > 0 else { throw fail("edit_mismatch", "New paragraphs have nothing before them.") }
        let start = new.starts[range.lowerBound] - 1
        return Hunk(location: old.units.count, length: 0, afterLocation: start, afterLength: new.units.count - start)
    }

    /// The paragraphs `range` of the note, with a line feed each. At the end of the note, the line feed before them goes instead.
    private static func deletionHunk(_ range: Range<Int>, old: Layout) -> Hunk {
        if range.upperBound < old.starts.count {
            return Hunk(
                location: old.starts[range.lowerBound],
                length: old.starts[range.upperBound] - old.starts[range.lowerBound],
                afterLocation: 0,
                afterLength: 0
            )
        }
        let start = range.lowerBound > 0 ? old.starts[range.lowerBound] - 1 : 0
        return Hunk(location: start, length: old.units.count - start, afterLocation: 0, afterLength: 0)
    }

    private static func check(
        _ ordered: [Hunk],
        old: Layout,
        new: Layout,
        adding: Set<Int>,
        removing: Set<Int>
    ) throws {
        func marks(_ range: Range<Int>, in layout: Layout) -> [Int] { range.filter { layout.units[$0] == 0xFFFC } }
        func marks(of paragraphs: Set<Int>, in layout: Layout) -> Set<Int> {
            Set(paragraphs.flatMap { marks(layout.starts[$0] ..< layout.contentEnd($0), in: layout) })
        }
        let gone = ordered.flatMap { marks($0.location ..< $0.location + $0.length, in: old) }
        let added = ordered.flatMap { marks($0.afterLocation ..< $0.afterLocation + $0.afterLength, in: new) }
        guard Set(gone) == marks(of: removing, in: old), Set(added) == marks(of: adding, in: new) else {
            throw fail(
                "edit_would_touch_attachment",
                "The edit would delete, add or move an attachment, a tag, or a link card (U+FFFC) that it doesn't name. Nothing was written. Change only the text beside it, keeping the U+FFFC marks where they are."
            )
        }
        var text = old.units
        var edge = Int.max
        for hunk in ordered {
            guard hunk.location + hunk.length <= edge else {
                throw fail("edit_mismatch", "The planned changes overlap, so nothing was written.")
            }
            edge = hunk.location
            text.replaceSubrange(
                hunk.location ..< hunk.location + hunk.length,
                with: new.units[hunk.afterLocation ..< hunk.afterLocation + hunk.afterLength]
            )
        }
        guard text == new.units else {
            throw fail("edit_mismatch", "The planned changes do not give the edited text, so nothing was written.")
        }
    }

    // MARK: - The preview

    static func textHash(_ paragraphs: [Paragraph]) -> String {
        hash(Layout(paragraphs).units)
    }

    /// A digest of the UTF-16 code units, which the bridge computes the same way (its text digest).
    static func hash(_ units: [UInt16]) -> String {
        let bytes = units.withUnsafeBytes { Data($0) }
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    /// The paragraphs as the edit API counts them, which leaves out an empty last paragraph after a line feed.
    private static func counted(_ paragraphs: [Paragraph]) -> [Paragraph] {
        guard paragraphs.count > 1, paragraphs.last?.text.isEmpty == true else { return paragraphs }
        return Array(paragraphs.dropLast())
    }

    private static func clip(_ text: String, _ limit: Int) -> String {
        text.count <= limit ? text : String(text.prefix(limit)) + "…"
    }

    /// What a dry run returns, and what a write returns about its plan.
    static func preview(
        id: String,
        before: [Paragraph],
        after: [Paragraph],
        plan: Plan,
        baseContentHash: String,
        dryRun: Bool
    ) -> [String: Any] {
        let shown = counted(after)
        let entry: (DiffEntry) -> [String: Any] = { change in
            var out: [String: Any] = ["op": change.op.rawValue, "paragraph": change.paragraph]
            if let text = change.before { out["before"] = clip(text, previewParagraphTextLimit) }
            if let text = change.after { out["after"] = clip(text, previewParagraphTextLimit) }
            if let style = change.style { out["style"] = style }
            if let checked = change.checked { out["checked"] = checked }
            return out
        }
        var out: [String: Any] = [
            "id": id,
            "changed": !plan.hunks.isEmpty,
            "dryRun": dryRun,
            "baseContentHash": baseContentHash,
            "paragraphsBefore": counted(before).count,
            "paragraphsAfter": shown.count,
            "diff": plan.diff.map(entry),
            "paragraphs": shown.prefix(previewParagraphLimit).enumerated().map { index, paragraph -> [String: Any] in
                var out: [String: Any] = [
                    "index": index, "style": paragraph.style, "text": clip(paragraph.text, previewParagraphTextLimit),
                ]
                if let checked = paragraph.checked { out["checked"] = checked }
                return out
            },
            "attachmentsKept": after.reduce(0) { $0 + $1.text.utf16.filter { $0 == 0xFFFC }.count },
            "linksKept": after.reduce(0) { $0 + $1.links },
        ]
        if shown.count > previewParagraphLimit { out["paragraphsTruncated"] = true }
        let result = after.map(\.text).joined(separator: "\n")
        if result.count < previewTextLimit { out["resultText"] = result }
        return out
    }

    // MARK: - Running a call

    /// What TopoText refuses that the native planner can write, because it knows the paragraph's attachments.
    private static func nativeCanPlan(_ error: any Error) -> Bool {
        guard let error = error as? NoteEditError else { return false }
        switch error {
        case .untypedAttachmentInParagraph, .attachmentInRange, .attachmentCharacterInText, .insideAttachment:
            return true
        default:
            return false
        }
    }

    /// A format once its paragraph and text range are known.
    struct ResolvedFormat: Equatable {
        var paragraph: Int
        var format: Format
        /// The range of the paragraph's text that a run change touches, in UTF-16 units from the paragraph's start.
        var start: Int
        var length: Int
    }

    /// The paragraph and range that each format names, in the note as the text edits leave it.
    static func resolve(_ formats: [Format], in paragraphs: [Paragraph]) throws -> [ResolvedFormat] {
        let shown = counted(paragraphs)
        return try formats.flatMap { format -> [ResolvedFormat] in
            guard let anchor = format.paragraph else { return try resolveInWholeNote(format, in: shown) }
            let index: Int
            switch anchor {
            case .index(let given):
                guard shown.indices.contains(given) else {
                    throw fail(
                        "paragraph_not_found",
                        "The note has \(shown.count) paragraphs after the text edits; paragraph indexes start at 0 and count the note as the text edits leave it."
                    )
                }
                index = given
            case .containing(let text):
                let hits = shown.indices.filter { shown[$0].text.contains(text) }
                guard let first = hits.first else {
                    throw fail("paragraph_not_found", "No paragraph contains that text.")
                }
                guard hits.count == 1 else {
                    throw fail("ambiguous_paragraph", "More than one paragraph contains that text. Use its index.")
                }
                index = first
            }
            if shown[index].attachmentTypes.contains(NativeNotesEdit.tableType) {
                throw fail(
                    "edit_touches_table_or_attachment",
                    "That paragraph is a table, which takes neither text nor a style. Change the paragraphs around it."
                )
            }
            let units = Array(shown[index].text.utf16)
            if let range = format.range {
                guard range.lowerBound >= 0, range.upperBound <= units.count else {
                    throw fail("edit_mismatch", "A format is outside its paragraph's text, so nothing was changed.")
                }
                return [
                    ResolvedFormat(
                        paragraph: index,
                        format: format,
                        start: range.lowerBound,
                        length: range.count
                    )
                ]
            }
            guard let find = format.find else {
                return [ResolvedFormat(paragraph: index, format: format, start: 0, length: units.count)]
            }
            let text = shown[index].text as NSString
            var found: [NSRange] = []
            var begin = 0
            while begin < text.length {
                let match = text.range(
                    of: find,
                    options: [],
                    range: NSRange(location: begin, length: text.length - begin)
                )
                guard match.location != NSNotFound, match.length > 0 else { break }
                found.append(match)
                begin = match.location + 1
            }
            guard !found.isEmpty else { throw fail("text_not_found", "That text is not in the paragraph.") }
            let chosen: NSRange
            if let occurrence = format.occurrence {
                guard occurrence <= found.count else {
                    throw fail(
                        "occurrence_not_found",
                        "The text matches \(found.count) times in that paragraph, so there is no occurrence \(occurrence)."
                    )
                }
                chosen = found[occurrence - 1]
            } else {
                guard found.count == 1 else {
                    throw fail(
                        "ambiguous_text",
                        "The text matches \(found.count) times in that paragraph. Say which with occurrence."
                    )
                }
                chosen = found[0]
            }
            return [ResolvedFormat(paragraph: index, format: format, start: chosen.location, length: chosen.length)]
        }
    }

    /// A `whole_note` format as one range in each paragraph it touches: all of the note's text with its title, or one
    /// match of `find`, which ignores case here and can run over several paragraphs. A table's paragraph is passed over.
    private static func resolveInWholeNote(_ format: Format, in shown: [Paragraph]) throws -> [ResolvedFormat] {
        let whole = shown.map(\.text).joined(separator: "\n") as NSString
        var target = NSRange(location: 0, length: whole.length)
        if let find = format.find {
            var found: [NSRange] = []
            var begin = 0
            while begin < whole.length {
                let match = whole.range(
                    of: find,
                    options: .caseInsensitive,
                    range: NSRange(location: begin, length: whole.length - begin)
                )
                guard match.location != NSNotFound, match.length > 0 else { break }
                found.append(match)
                begin = match.location + 1
            }
            guard !found.isEmpty else { throw fail("text_not_found", "That text is not in the note.") }
            if let occurrence = format.occurrence {
                guard occurrence <= found.count else {
                    throw fail(
                        "occurrence_not_found",
                        "The text matches \(found.count) times in the note, so there is no occurrence \(occurrence)."
                    )
                }
                target = found[occurrence - 1]
            } else {
                guard found.count == 1 else {
                    throw fail(
                        "ambiguous_text",
                        "The text matches \(found.count) times in the note. Say which with occurrence."
                    )
                }
                target = found[0]
            }
        }
        var out: [ResolvedFormat] = []
        var start = 0
        for (index, paragraph) in shown.enumerated() {
            let length = paragraph.text.utf16.count
            let part = NSIntersectionRange(target, NSRange(location: start, length: length))
            if part.length > 0, !paragraph.attachmentTypes.contains(NativeNotesEdit.tableType) {
                out.append(
                    ResolvedFormat(
                        paragraph: index,
                        format: format,
                        start: part.location - start,
                        length: part.length
                    )
                )
            }
            start += length + 1
        }
        guard !out.isEmpty else { throw fail("text_not_found", "The note has no text to format.") }
        return out
    }

    /// The preview entry for one format, and whether it changes anything. A bold, italic, underline, strikethrough or
    /// link change is counted as a change, because the paragraph's current runs aren't part of the paragraph list.
    private static func describe(_ resolved: ResolvedFormat, in paragraphs: [Paragraph]) -> ([String: Any], Bool) {
        let format = resolved.format, paragraph = counted(paragraphs)[resolved.paragraph]
        var out: [String: Any] = [
            "paragraph": resolved.paragraph, "text": clip(paragraph.text, previewParagraphTextLimit),
            "styleBefore": paragraph.style,
        ]
        var changed = false
        if let style = format.style {
            out["styleAfter"] = style
            out["clearBold"] = format.clearBold
            changed = changed || paragraph.style != style || format.clearBold
        }
        if let checked = format.checked {
            out["checked"] = checked
            changed = changed || paragraph.checked != checked
        }
        if let find = format.find { out["find"] = clip(find, previewParagraphTextLimit) }
        for (name, value) in [
            ("bold", format.bold), ("italic", format.italic), ("underline", format.underline),
            ("strikethrough", format.strikethrough),
        ] {
            if let value {
                out[name] = value
                changed = true
            }
        }
        if let link = format.link {
            out["link"] = link.bridgeValue
            changed = true
        }
        if let highlight = format.highlight {
            switch highlight {
            case .set(let code):
                out["highlight"] = highlightColors.first { $0.value == code }?.key ?? code
            case .clear:
                out["highlight"] = NSNull()
            }
            changed = true
        }
        if let color = format.color {
            out["color"] = color.bridgeValue
            changed = true
        }
        out["changed"] = changed
        return (out, changed)
    }

    /// The paragraphs as the formats leave them, so the result's `paragraphs` agree with its `formats`:
    /// a paragraph's style and checklist state are what the call sets, not what the note had before.
    static func formatted(_ paragraphs: [Paragraph], by resolved: [ResolvedFormat]) -> [Paragraph] {
        var paragraphs = paragraphs
        for item in resolved where paragraphs.indices.contains(item.paragraph) {
            if let style = item.format.style { paragraphs[item.paragraph].style = style }
            if let checked = item.format.checked { paragraphs[item.paragraph].checked = checked }
        }
        return paragraphs
    }

    private static func formatArguments(_ resolved: [ResolvedFormat]) -> [[String: Any]] {
        resolved.map { item in
            var out: [String: Any] = ["paragraph": item.paragraph, "start": item.start, "length": item.length]
            let format = item.format
            if let style = format.style { out["style"] = style }
            if format.clearBold { out["clearBold"] = true }
            if let checked = format.checked { out["checked"] = checked }
            for (name, value) in [
                ("bold", format.bold), ("italic", format.italic), ("underline", format.underline),
                ("strikethrough", format.strikethrough),
            ] {
                if let value { out[name] = value }
            }
            if let link = format.link { out["link"] = link.bridgeValue }
            if let highlight = format.highlight { out["highlight"] = highlight.bridgeValue }
            if let color = format.color { out["color"] = color.bridgeValue }
            return out
        }
    }

    /// Everything a call does, with the bridge and TopoText's editor passed in so that tests can stand in for them.
    ///
    /// A dry run reads and plans only. A write checks the content hash and the note's revision first, plans
    /// against exactly the bytes the bridge read, and has the bridge refuse the write if those bytes or the
    /// note's text have changed by then.
    static func run(
        arguments: [String: Any],
        defaults: UserDefaults,
        bridge: NotesPrivate.Bridge,
        runner: any NotesScriptRunning,
        editor: any NotesEditing,
        cards: any NotesLinkCardFetching = LiveNotesLinkCardFetcher(),
        attachmentGuard: NotesAttachmentGuard = .unreadable
    ) async throws -> [String: Any] {
        var parsed = try parse(arguments)
        if let object = parsed.objectEdit {
            return try await runObject(
                object,
                parsed: parsed,
                defaults: defaults,
                bridge: bridge,
                runner: runner,
                attachmentGuard: attachmentGuard
            )
        }
        if !parsed.dryRun, !NotesWriteTools.writesEnabled(in: defaults) {
            throw fail("writes_disabled", NotesPrivate.writesDisabledMessage)
        }
        let held = try await NotesPrivate.holdingRevisions(snapshotRequest(parsed), bridge: bridge, runner: runner)
        let snapshot = try await bridge(held)
        guard let scriptID = snapshot["id"] as? String, let identifier = snapshot["identifier"] as? String,
            let encoded = snapshot["dataBase64"] as? String, let data = Data(base64Encoded: encoded),
            let dataDigest = snapshot["dataSHA256"] as? String
        else {
            throw fail("bridge_failed", "The NotesShared bridge gave no stored note to plan against.")
        }
        if let revision = parsed.revision {
            try await verifyRevision(revision, scriptID: scriptID, runner: runner)
        }
        let before = try paragraphs(from: snapshot["paragraphs"])
        if !parsed.operations.isEmpty {
            let edges = (snapshot["paragraphs"] as? [Any] ?? []).map {
                ($0 as? [String: Any])?["edges"] as? [Int] ?? []
            }
            let resolved = try resolve(parsed.operations, in: before, runEdges: edges)
            parsed.edits = resolved.edits
            parsed.paragraphStyles = resolved.paragraphStyles
            parsed.formats = resolved.formats
            parsed.objects = resolved.objects
            parsed.removed = resolved.removed
            parsed.removingEdits = resolved.removingEdits
        }
        let changesObjects = !parsed.objects.isEmpty || !parsed.removed.isEmpty
        // A file that can't be attached is found out in the preview, not in the write.
        var staged: [URL] = []
        defer { staged.forEach { try? FileManager.default.removeItem(at: $0) } }
        let files = try parsed.objects.map { try attachable($0, staged: &staged) }

        // The text edits: TopoText plans them on the stored bytes; the native planner on the paragraphs when TopoText
        // refuses something it can write, or when the call needs something TopoText has no name for.
        var edited: Data?
        var native: NativeNotesEdit.Result?
        let after: [Paragraph]
        if parsed.edits.isEmpty {
            after = before
        } else {
            let wantsNative =
                !parsed.paragraphStyles.isEmpty || parsed.carriesAttachmentMarks || !parsed.keepingAttachments.isEmpty
                || changesObjects
            if !wantsNative {
                do { edited = try await editor.edit(data, noteIdentifier: identifier, applying: parsed.edits) } catch {
                    guard nativeCanPlan(error) else { throw failure(error) }
                }
            }
            if let edited {
                let decoded = try await bridge(
                    NotesPrivate.Request(action: "edit_decode", args: ["dataBase64": edited.base64EncodedString()])
                )
                after = settledTail(before: before, after: try paragraphs(from: decoded["paragraphs"]))
            } else {
                let planned = try NativeNotesEdit.apply(
                    parsed.edits,
                    paragraphStyles: parsed.paragraphStyles,
                    keepingAttachments: parsed.keepingAttachments,
                    removingAttachments: parsed.removingEdits,
                    addsObjects: !parsed.objects.isEmpty,
                    to: before
                )
                native = planned
                after = settledTail(before: before, after: planned.after)
            }
        }
        let traced =
            native
            ?? (parsed.edits.isEmpty
                ? nil
                : try? NativeNotesEdit.apply(
                    parsed.edits,
                    paragraphStyles: parsed.paragraphStyles,
                    keepingAttachments: parsed.keepingAttachments,
                    to: before
                ))
        // The new paragraphs that hold an object, which are in the order of `parsed.objects`.
        let objectParagraphs = after.indices.filter { index in
            guard changesObjects, let native, native.origins.indices.contains(index),
                case .new = native.origins[index]
            else { return false }
            return after[index].text == "\u{FFFC}"
        }
        guard objectParagraphs.count == parsed.objects.count else {
            throw fail("edit_mismatch", "The planned text does not hold every new object, so nothing was written.")
        }
        let plan = try plan(
            before: before,
            after: after,
            wholeParagraph: edited != nil,
            lineage: traced.flatMap { $0.after.map(\.text) == after.map(\.text) ? $0.lineage : nil },
            adding: Set(objectParagraphs),
            removing: Set(parsed.removed.map(\.paragraph))
        )
        let resolved = try resolve(parsed.formats + (native?.formats ?? []), in: after)
        let described = resolved.map { describe($0, in: after) }
        let formatsChange = described.contains { $0.1 }

        // A dry run returns the revision its apply must match, minting from the note as it stands
        // when the caller gave no hash (or no folder) to mint from.
        var baseHash = parsed.expectedHash ?? ""
        var mintedRevision: String?
        if parsed.dryRun {
            let minted = try await mintRevision(
                scriptID: scriptID,
                parsed: parsed,
                runner: runner,
                bridgeRevision: snapshot["revision"] as? String
            )
            mintedRevision = minted.token
            baseHash = minted.hash
        }
        var shown = preview(
            id: scriptID,
            before: before,
            after: formatted(after, by: resolved),
            plan: plan,
            baseContentHash: baseHash,
            dryRun: parsed.dryRun
        )
        if let mintedRevision { shown["revisionBefore"] = mintedRevision }
        if parsed.dryRun { noteHashMismatch(parsed, current: baseHash, in: &shown) }
        if !resolved.isEmpty {
            shown["formats"] = described.map(\.0)
            shown["changed"] = !plan.hunks.isEmpty || formatsChange
        }
        if native != nil { shown["planner"] = "native" }
        if changesObjects {
            shown["attachmentsKept"] = (shown["attachmentsKept"] as? Int ?? 0) - parsed.objects.count
            shown["objects"] = zip(parsed.objects, objectParagraphs).map { describe($0, paragraph: $1) }
            shown["removedAttachments"] = parsed.removed.map {
                ["identifier": $0.identifier, "uti": $0.type, "paragraph": $0.paragraph]
            }
        }
        shown["replicasBefore"] = NotesPrivate.countOrUnknown(snapshot["replicas"])
        if parsed.dryRun { return shown }
        if plan.hunks.isEmpty, !formatsChange {
            return NotesPrivate.shape(shown.merging(["verified": true]) { _, new in new }, isWrite: true)
        }

        var hunkArguments: [[String: Any]] = []
        for hunk in plan.hunks {
            var item: [String: Any] = [
                "location": hunk.location, "length": hunk.length, "afterLocation": hunk.afterLocation,
                "afterLength": hunk.afterLength,
            ]
            if let native {
                item["segments"] = NativeNotesEdit.segments(
                    for: hunk,
                    before: before,
                    after: native.after,
                    origins: native.origins
                ).map { segment -> [String: Any] in
                    var out: [String: Any] = ["length": segment.length, "source": segment.source ?? -1]
                    if let style = segment.style { out["style"] = style }
                    if let checked = segment.checked { out["checked"] = checked }
                    return out
                }
            }
            hunkArguments.append(item)
        }
        var args: [String: Any] = [
            "id": parsed.id,
            "mode": edited != nil ? "topotext" : native != nil ? "native" : "none",
            "baseDataSHA256": dataDigest,
            "beforeTextSHA256": textHash(before),
            "afterTextSHA256": textHash(after),
            "hunks": hunkArguments,
            "after": after.map { ["text": $0.text, "key": $0.key, "fine": $0.fine] },
            "formats": formatArguments(resolved),
            "replicaID": NotesReplicaIdentity.current(in: defaults).uuidString,
            "linkify": parsed.linkify,
        ]
        if let edited { args["dataBase64"] = edited.base64EncodedString() }
        if native != nil { args["afterText"] = after.map(\.text).joined(separator: "\n") }
        args["expectedRevisions"] = held.args["expectedRevisions"]
        args.merge(parsed.guardArguments) { $1 }
        var saved: NotesAttachmentSnapshot?
        let title = String((before.first?.text ?? scriptID).prefix(80))
        var extra: [String: Any] = [:]
        if changesObjects {
            var bareCards: [String] = []
            args["objects"] = try await objectArguments(
                parsed.objects,
                files: files,
                cards: cards,
                staged: &staged,
                bareCards: &bareCards
            )
            if !bareCards.isEmpty {
                extra["cardNote"] =
                    "iMCP+ could not get a preview of these pages in time, so their cards show only the title and address: \(bareCards.joined(separator: ", "))."
            }
            saved = try await attachmentGuard.snapshot(
                scriptID: scriptID,
                title: title,
                action: "notes_edit",
                scriptAttachmentCount: contentAttachmentCount(before)
            )
            if let saved { extra["attachmentBackup"] = saved.backup.path }
            if !parsed.removed.isEmpty {
                guard let saved else {
                    throw fail(
                        "backup_failed",
                        "iMCP+ found no attachment rows for the note in the Notes database to back up, so nothing was changed."
                    )
                }
                args["removedAttachments"] = parsed.removed.map { ["identifier": $0.identifier, "uti": $0.type] }
                args["backupFolder"] = saved.backup.deletingLastPathComponent().path
            }
        }
        let written = try await bridge(NotesPrivate.Request(action: "edit_apply", args: args))
        var out = shown
        for (key, value) in written.merging(extra, uniquingKeysWith: { $1 }) { out[key] = value }
        if let saved {
            try await settle(
                saved,
                removing: Set(parsed.removed.map(\.identifier)),
                scriptID: scriptID,
                title: title,
                action: "notes_edit",
                bridge: bridge,
                attachmentGuard: attachmentGuard,
                into: &out
            )
        }
        out["dryRun"] = false
        out["replicasAfter"] = NotesPrivate.countOrUnknown(written["replicasAfter"])
        out["cloudSync"] = NotesPrivate.cloudSync(from: written["cloudSync"])
        // The hash to give the next edit, read the way notes_get reads it.
        if let current = try? await NotesOrganizeTools.fetchNote(scriptID, runner: runner) {
            out["contentHash"] = current.contentHash
        }
        return NotesPrivate.shape(out, isWrite: true)
    }
}

// MARK: - Tables and attachments

extension NotesEdit {
    /// An edit to a table's cell or to an attachment, made through Notes' own code by the bridge's `edit_object`.
    enum ObjectEdit: Equatable {
        case setCell(table: TableReference, row: Int, column: Int, text: String)
        /// New rows before row `at`, or after the last row when `at` is nil.
        case insertRows(table: TableReference, rows: [[String]], at: Int?)
        /// One row out: by its number (`row`), or by the exact key and value of its two cells
        /// (`key` and `value`, the engine's delete-table-row form). Exactly one of the two.
        case deleteRow(table: TableReference, row: Int?, key: String?, value: String?)
        case deleteAttachment(String)
        case moveAttachment(String, to: NoteEdit.ParagraphAnchor, after: Bool)
        case insertAttachment(AttachmentSource, uti: String? = nil, to: NoteEdit.ParagraphAnchor?, after: Bool)
        /// A Paper/PencilKit drawing at the end of the note, from SVG text or a
        /// drawing object (the engine's `notes_preview_drawing` /
        /// `notes_apply_drawing` pair). `strokes` is the normalized drawing the
        /// bridge builds a PKDrawing from; shapes have already been converted
        /// to strokes, as the engine's PaperKit helper converts them.
        case insertDrawing(strokes: [DrawingStroke], shapeCount: Int, widenedStrokes: Int, svgAnalysis: SVGAnalysis?)
        /// Removing a table attachment that no longer appears in the body (the
        /// engine's prune-orphan-table pair): `orphan` is tombstoned only while
        /// the five digests its dry run bound still hold.
        case pruneTable(orphan: String, visible: String)

        var op: String {
            switch self {
            case .setCell: return "set_cell"
            case .insertRows: return "insert_rows"
            case .deleteRow: return "delete_row"
            case .deleteAttachment: return "delete_attachment"
            case .moveAttachment: return "move_attachment"
            case .insertAttachment: return "insert_attachment"
            case .insertDrawing: return "insert_drawing"
            case .pruneTable: return "prune_table"
            }
        }
    }

    /// A table: its number among the note's tables (from 0, in the order of the text), or its attachment id.
    enum TableReference: Equatable {
        case index(Int)
        case attachment(String)
    }

    /// The file for `insert_attachment`: a path inside the attachments folder, or base64 contents with a file name.
    enum AttachmentSource: Equatable {
        case path(String)
        case base64(String, filename: String)
    }

    static let maxCellLength = 10_000
    static let maxBase64Length = (NotesAttachmentStaging.maximumBytes / 3 + 1) * 4 + 1_024

    /// An attachment's id: the UUID that notes_structure lists as an object's identifier, or the x-coredata:// id of
    /// an ICAttachment from notes_list_attachments.
    static func attachmentID(_ object: [String: Any]) throws -> String {
        guard let raw = object["attachment"] as? String else {
            throw fail(
                "missing_attachment",
                "attachment is required: the attachment's identifier from notes_structure."
            )
        }
        let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if UUID(uuidString: id) != nil { return id }
        if id.hasPrefix("x-coredata://"), id.contains("/ICAttachment/"), id.count <= 600 { return id }
        throw fail(
            "invalid_attachment",
            "attachment must be an attachment's identifier (a UUID, listed by notes_structure) or its x-coredata://…/ICAttachment/pN id."
        )
    }

    private static func place(_ object: [String: Any]) throws -> Bool {
        guard let raw = object["place"] else { return true }
        guard let value = raw as? String, ["before", "after"].contains(value) else {
            throw fail("invalid_place", "place must be before or after.")
        }
        return value == "after"
    }

    /// The table an edit names: `table` (its number, from 0) or `attachment` (its id), not both.
    private static func tableReference(_ object: [String: Any], op: String) throws -> TableReference {
        switch (object["table"], object["attachment"]) {
        case (.some, nil): return .index(try integer(object, "table", minimum: 0))
        case (nil, .some): return .attachment(try attachmentID(object))
        default:
            throw fail(
                "invalid_table",
                "\(op) takes table (its number, from 0) or attachment (its id), not both."
            )
        }
    }

    private static func objectEdit(
        _ object: [String: Any],
        op: String,
        budget: inout Budget,
        dryRun: Bool
    ) throws -> ObjectEdit {
        try NotesPrivate.reject(object, allowed: (opProperties[op] ?? []).union(["op"]))
        switch op {
        case "insert_rows":
            let rows = try NotesPrivate.tableRows(object)
            for cell in rows.joined() { try budget.spend(cell) }
            let at = object["at"] == nil ? nil : try integer(object, "at", minimum: 0)
            return .insertRows(table: try tableReference(object, op: op), rows: rows, at: at)
        case "set_cell":
            return .setCell(
                table: try tableReference(object, op: op),
                row: try integer(object, "row", minimum: 0),
                column: try integer(object, "column", minimum: 0),
                text: try text(object, "text", &budget, empty: true, limit: maxCellLength)
            )
        case "delete_row":
            let table = try tableReference(object, op: op)
            if let given = object["row"] {
                guard object["key"] == nil, object["value"] == nil else {
                    throw fail("invalid_arguments", "delete_row takes row, or key and value, not both.")
                }
                _ = given
                return .deleteRow(table: table, row: try integer(object, "row", minimum: 0), key: nil, value: nil)
            }
            guard let key = object["key"] as? String, !key.isEmpty else {
                throw fail("missing_key", "delete_row needs row, or key (and value) to name the row by its cells.")
            }
            let value = object["value"] as? String ?? ""
            if object["value"] != nil, object["value"] as? String == nil {
                throw fail("invalid_value", "value must be a string (it may be empty).")
            }
            return .deleteRow(table: table, row: nil, key: key, value: value)
        case "delete_attachment":
            return .deleteAttachment(try attachmentID(object))
        case "move_attachment":
            return .moveAttachment(
                try attachmentID(object),
                to: try anchor(object, "paragraph", &budget),
                after: try place(object)
            )
        case "insert_drawing":
            return try drawingObjectEdit(object, dryRun: dryRun)
        case "prune_table":
            let orphanRaw = object["orphan_attachment"] as? String ?? object["orphanAttachment"] as? String
            let visibleRaw = object["visible_table"] as? String ?? object["visibleTable"] as? String
            guard orphanRaw != nil, visibleRaw != nil else {
                throw fail(
                    "invalid_arguments",
                    "prune_table needs orphan_attachment and visible_table, the two table attachment ids."
                )
            }
            var probe = object
            probe["attachment"] = orphanRaw
            let orphan = try attachmentID(probe)
            probe["attachment"] = visibleRaw
            let visible = try attachmentID(probe)
            guard orphan.caseInsensitiveCompare(visible) != .orderedSame else {
                throw fail(
                    "invalid_arguments",
                    "prune_table needs two different tables: orphan_attachment and visible_table."
                )
            }
            return .pruneTable(orphan: orphan, visible: visible)
        default:
            let source: AttachmentSource
            switch (object["path"] as? String, object["base64"] as? String) {
            case (let path?, nil):
                guard object["filename"] == nil else {
                    throw fail("invalid_arguments", "filename goes with base64, not with path.")
                }
                guard path.hasPrefix("/"), path.utf16.count <= 4_096 else {
                    throw fail(
                        "invalid_path",
                        "path must be the absolute path of a file to attach."
                    )
                }
                source = .path(path)
            case (nil, let encoded?):
                guard encoded.utf16.count <= maxBase64Length else {
                    throw fail(
                        "invalid_base64",
                        "The file can have at most \(NotesAttachmentStaging.maximumBytes / 1024 / 1024) MB."
                    )
                }
                guard let name = object["filename"] as? String else {
                    throw fail(
                        "missing_filename",
                        "filename is required with base64: the file's name with its extension."
                    )
                }
                do { source = .base64(encoded, filename: try NotesAttachmentStaging.safeFilename(name)) } catch {
                    throw fail("invalid_filename", "filename must be a file name without folders.")
                }
            default:
                throw fail("invalid_arguments", "insert_attachment takes path, or base64 with filename.")
            }
            let to = object["paragraph"] == nil ? nil : try anchor(object, "paragraph", &budget)
            if to == nil, object["place"] != nil {
                throw fail(
                    "invalid_arguments",
                    "place goes with paragraph. Without one, the attachment goes at the end."
                )
            }
            return .insertAttachment(source, uti: try attachmentType(object["uti"]), to: to, after: try place(object))
        }
    }

    /// The number of the paragraph an anchor names in the note as it is, counted as notes_structure counts them.
    static func paragraphIndex(_ anchor: NoteEdit.ParagraphAnchor, in paragraphs: [Paragraph]) throws -> Int {
        let shown =
            paragraphs.count > 1 && paragraphs.last?.text.isEmpty == true
            ? Array(paragraphs.dropLast()) : paragraphs
        switch anchor {
        case .index(let given):
            guard shown.indices.contains(given) else {
                throw fail(
                    "paragraph_not_found",
                    "The note has \(shown.count) paragraphs; paragraph indexes start at 0."
                )
            }
            return given
        case .containing(let text):
            let hits = shown.indices.filter { shown[$0].text.contains(text) }
            guard let first = hits.first else { throw fail("paragraph_not_found", "No paragraph contains that text.") }
            guard hits.count == 1 else {
                throw fail("ambiguous_paragraph", "More than one paragraph contains that text. Use its index.")
            }
            return first
        }
    }

    /// The type a caller gives a new attachment (a uniform type identifier), or nil to have Notes infer it.
    private static func attachmentType(_ value: Any?) throws -> String? {
        guard let value else { return nil }
        guard let uti = value as? String, uti.utf8.count <= 512, uti.contains("."),
            uti.unicodeScalars.allSatisfy({
                $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "." || $0 == "-")
            })
        else {
            throw fail("invalid_uti", "uti must be a uniform type identifier, such as public.png or com.adobe.pdf.")
        }
        return uti
    }

    /// The file at `path` to attach, as `NotesAttachmentFolder.attachable` finds it. The bridge copies it into Notes
    /// with no cap of its own, so the cap applies here: a huge file must refuse in the plan, not fill the disk (or
    /// memory) on the way in. A file from a granted folder is copied first, and its staging folder goes in `staged`
    /// for the caller to remove.
    private static func attachablePath(_ path: String, staged: inout [URL]) throws -> String {
        do {
            let file = try NotesAttachmentFolder.attachable(path)
            if let cleanup = file.cleanup { staged.append(cleanup) }
            return file.path
        } catch let error as NotesPrivate.Failure {
            throw error
        } catch {
            throw fail("invalid_path", error.localizedDescription)
        }
    }

    /// The checked path of an attachment block's file, or nil for base64 and for other objects. The `uti` a caller gives
    /// is what the file's name must say it is, since that is where Notes takes the type from.
    private static func attachable(_ object: EngineObject, staged: inout [URL]) throws -> String? {
        guard case .file(let source, let filename, let uti) = object else { return nil }
        var path: String?
        let name: String
        switch source {
        case .path(let given):
            let resolved = try attachablePath(given, staged: &staged)
            path = resolved
            name = filename ?? (resolved as NSString).lastPathComponent
        case .base64(_, let given): name = given
        }
        if let uti {
            let type = UTType(filenameExtension: (name as NSString).pathExtension)
            guard let type, type.identifier == uti || UTType(uti).map({ type.conforms(to: $0) }) == true else {
                throw fail(
                    "invalid_uti",
                    "\(name) is \(type?.identifier ?? "of no known type"), not \(uti). Notes takes the type from the file's name, so give a filename with the right extension."
                )
            }
        }
        return path
    }

    private static func describe(_ object: EngineObject, paragraph: Int) -> [String: Any] {
        var out: [String: Any] = ["kind": object.kind, "paragraph": paragraph]
        switch object {
        case .divider: break
        case .table(let rows):
            out["rowCount"] = rows.count
            out["columnCount"] = rows.first?.count ?? 0
        case .file(.path(let path), let filename, _): out["file"] = filename ?? (path as NSString).lastPathComponent
        case .file(.base64(_, let filename), _, _): out["file"] = filename
        case .linkCard(let url, _): out["url"] = url
        }
        return out
    }

    /// The objects as the bridge takes them, with each file where the bridge can read it and each card's preview. A page
    /// that gives no preview still gets the card that was planned, with its title and address, and is named in `bareCards`.
    static func objectArguments(
        _ objects: [EngineObject],
        files: [String?],
        cards: any NotesLinkCardFetching,
        staged: inout [URL],
        bareCards: inout [String]
    ) async throws -> [[String: Any]] {
        let urls = Set(
            objects.compactMap { object -> URL? in
                guard case .linkCard(let url, _) = object else { return nil }
                return NotesLinkCards.validatedURL(url)
            }
        )
        let previews = await withTaskGroup(of: (URL, NotesLinkCards.Preview?).self) { group in
            for url in urls { group.addTask { (url, await cards.preview(for: url)) } }
            return await group.reduce(into: [URL: NotesLinkCards.Preview]()) { $0[$1.0] = $1.1 }
        }
        var out: [[String: Any]] = []
        for (object, file) in zip(objects, files) {
            var item: [String: Any] = ["kind": object.kind]
            switch object {
            case .divider: break
            case .table(let rows): item["rows"] = rows
            case .file(let source, let filename, _):
                do {
                    switch source {
                    case .path:
                        guard let file else { throw fail("invalid_path", "The file to attach is missing.") }
                        item["path"] = file
                        if let filename {
                            let copy = try NotesAttachmentStaging.stage(copying: file, filename: filename)
                            staged.append(copy.deletingLastPathComponent())
                            item["path"] = copy.path
                        }
                    case .base64(let encoded, let name):
                        let copy = try NotesAttachmentStaging.stage(base64: encoded, filename: name)
                        staged.append(copy.deletingLastPathComponent())
                        item["path"] = copy.path
                    }
                } catch let error as NotesPrivate.Failure {
                    throw error
                } catch {
                    throw fail("attach_failed", error.localizedDescription)
                }
            case .linkCard(let address, let title):
                guard let url = NotesLinkCards.validatedURL(address) else {
                    throw fail("invalid_link", "A link card needs an http or https address.")
                }
                var preview = previews[url]
                if preview == nil {
                    preview = await NotesLinkCards.bare(url, title: title)
                    bareCards.append(address)
                }
                guard var preview else {
                    throw fail("link_failed", "The link card could not be prepared, so nothing was changed.")
                }
                preview.title = title ?? preview.title
                item["url"] = address
                item = NotesLinkCards.args(item, adding: preview)
            }
            out.append(item)
        }
        return out
    }

    /// Reads the note's attachment rows again after a change, and clears a mark Notes put on one it kept. After a delete
    /// nothing is cleared, since clearing works on every attachment of the note and would bring back the deleted one.
    private static func settle(
        _ saved: NotesAttachmentSnapshot,
        removing: Set<String>,
        scriptID: String,
        title: String,
        action: String,
        bridge: NotesPrivate.Bridge,
        attachmentGuard: NotesAttachmentGuard,
        into out: inout [String: Any]
    ) async throws {
        // The repair runs only while `confirm` waits, so the bridge never outlives this call.
        let settled = try await withoutActuallyEscaping(bridge) { bridge in
            let unmark: @Sendable () async throws -> Void = {
                _ = try await bridge(NotesPrivate.Request(action: "attachments.unmark", args: ["id": scriptID]))
            }
            return try await attachmentGuard.confirm(
                saved,
                removing: removing,
                title: title,
                action: action,
                repair: removing.isEmpty ? unmark : nil
            )
        }
        out["attachmentsVerified"] = settled.warning == nil
        if let warning = settled.warning { out["warning"] = warning }
        if settled.repairs > 0 { out["marksCleared"] = settled.repairs }
    }

    /// How many attachments with content (not tags, mentions or note links) the paragraphs hold.
    static func contentAttachmentCount(_ paragraphs: [Paragraph]) -> Int {
        paragraphs.flatMap(\.attachmentTypes).filter { !$0.hasPrefix(inlineTypePrefix) }.count
    }

    /// Runs one object edit. A dry run checks and describes it through the bridge and writes nothing. A write backs the
    /// note's attachment rows up first (and, for a cell or a deleted table, the table's text; for a deleted attachment,
    /// its file), has the bridge make the change and read it back, and then reads the attachment rows again, clearing a
    /// mark Notes puts on one that was kept.
    ///
    /// Unlike text edits, an object edit is refused while "Allow tools that make changes" is off, dry run or not.
    static func runObject(
        _ object: ObjectEdit,
        parsed: Parsed,
        defaults: UserDefaults,
        bridge: NotesPrivate.Bridge,
        runner: any NotesScriptRunning,
        attachmentGuard: NotesAttachmentGuard
    ) async throws -> [String: Any] {
        // An SVG preview that could not be applied as it stands reads nothing
        // and changes nothing: it returns the receipt that says why.
        if case .insertDrawing(_, _, _, let analysis?) = object, analysis.blockedCode != nil {
            return svgPreviewResult(analysis)
        }
        guard NotesWriteTools.writesEnabled(in: defaults) else {
            throw fail("writes_disabled", NotesPrivate.writesDisabledMessage)
        }
        let held = try await NotesPrivate.holdingRevisions(snapshotRequest(parsed), bridge: bridge, runner: runner)
        let snapshot = try await bridge(held)
        guard let scriptID = snapshot["id"] as? String else {
            throw fail("bridge_failed", "The NotesShared bridge gave no note to edit.")
        }
        if let revision = parsed.revision {
            try await verifyRevision(revision, scriptID: scriptID, runner: runner)
        }
        let before = try paragraphs(from: snapshot["paragraphs"])
        var args: [String: Any] = [
            "id": parsed.id, "op": object.op, "beforeTextSHA256": textHash(before),
            "replicaID": NotesReplicaIdentity.current(in: defaults).uuidString, "linkify": parsed.linkify,
        ]
        // A dry run holds no hash, so it is held to the revision that it just read.
        args["expectedRevisions"] =
            held.args["expectedRevisions"] ?? (snapshot["revision"] as? String).map { [parsed.id: $0] }
        args.merge(parsed.guardArguments) { $1 }
        var staged: [URL] = []
        defer { staged.forEach { try? FileManager.default.removeItem(at: $0) } }
        switch object {
        case .setCell(let table, let row, let column, let text):
            switch table {
            case .index(let index): args["table"] = index
            case .attachment(let id): args["attachment"] = id
            }
            args["row"] = row
            args["column"] = column
            args["text"] = text
        case .insertRows(let table, let rows, let at):
            switch table {
            case .index(let index): args["table"] = index
            case .attachment(let id): args["attachment"] = id
            }
            args["rows"] = rows
            if let at { args["at"] = at }
        case .deleteRow(let table, let row, let key, let value):
            switch table {
            case .index(let index): args["table"] = index
            case .attachment(let id): args["attachment"] = id
            }
            if let row {
                args["row"] = row
            } else {
                args["key"] = key
                args["value"] = value
            }
        case .deleteAttachment(let id):
            args["attachment"] = id
            if let uti = parsed.expectedUTI { args["expectedUTI"] = uti }
        case .moveAttachment(let id, let to, let after):
            args["attachment"] = id
            args["paragraph"] = try paragraphIndex(to, in: before)
            args["after"] = after
        case .insertAttachment(let source, let uti, let to, let after):
            if let uti { args["uti"] = uti }
            if let to { args["paragraph"] = try paragraphIndex(to, in: before) }
            args["after"] = after
            switch source {
            case .path(let path):
                args["path"] = try attachablePath(path, staged: &staged)
            case .base64(let encoded, let filename):
                let file: URL
                do { file = try NotesAttachmentStaging.stage(base64: encoded, filename: filename) } catch {
                    throw fail("invalid_base64", error.localizedDescription)
                }
                staged.append(file.deletingLastPathComponent())
                args["path"] = file.path
            }
        case .insertDrawing(let strokes, let shapeCount, _, _):
            args["drawing"] = [
                "strokes": strokes.map { $0.bridgeObject() },
                "shapeCount": shapeCount,
            ]
        case .pruneTable(let orphan, let visible):
            args["orphanAttachment"] = orphan
            args["visibleTable"] = visible
        }

        // The bridge checks the edit and says what it would do, without writing.
        var planArgs = args
        planArgs["dryRun"] = true
        var plan = try await bridge(NotesPrivate.Request(action: "edit_object", args: planArgs))
        plan["replicasBefore"] = NotesPrivate.countOrUnknown(snapshot["replicas"])
        plan["planner"] = "object"
        let plannedRows = plan["tableBefore"] ?? plan["tableRows"]
        if let tokenTable = parsed.revision?.table {
            guard tableDigest(plannedRows) == tokenTable else {
                throw fail(
                    "stale",
                    "The table changed since the dry run that issued revisionBefore. Nothing was changed. Run the edit with dryRun again."
                )
            }
        }
        // A prune's dry run binds five digests (the engine's revision, body,
        // attachment snapshot, and both tables). The plan the bridge just made
        // recomputes them; a token that bound others is stale, and the write
        // carries the bound digests back for the bridge to recheck in the call
        // that tombstones.
        var pruneDigests: PruneDigests?
        if case .pruneTable = object {
            guard let revision = plan["revisionBefore"] as? String, !revision.isEmpty,
                let body = plan["bodyDigest"] as? String, !body.isEmpty,
                let snapshot = plan["attachmentSnapshotDigest"] as? String, !snapshot.isEmpty,
                let visible = plan["visibleTableDigest"] as? String, !visible.isEmpty,
                let orphan = plan["orphanTableDigest"] as? String, !orphan.isEmpty
            else {
                throw fail(
                    "bridge_failed",
                    "The NotesShared bridge gave no prune digests for the note, so nothing was changed."
                )
            }
            pruneDigests = PruneDigests(
                revision: revision,
                body: body,
                snapshot: snapshot,
                visible: visible,
                orphan: orphan
            )
            if let token = parsed.revision {
                guard let bound = token.prune else {
                    throw fail(
                        "invalid_revisionBefore",
                        "revisionBefore was not issued for a prune_table preview; run the prune with dryRun first."
                    )
                }
                guard bound == pruneDigests else {
                    throw fail(
                        "stale",
                        "The note or one of its tables changed since the dry run that issued revisionBefore. Nothing was changed. Run the prune with dryRun again."
                    )
                }
                args["pruneGuards"] = [
                    "revisionBefore": bound.revision,
                    "bodyDigest": bound.body,
                    "attachmentSnapshotDigest": bound.snapshot,
                    "visibleTableDigest": bound.visible,
                    "orphanTableDigest": bound.orphan,
                ]
            }
        }
        var drawingDigestValue: String?
        if case .insertDrawing(let strokes, let shapeCount, _, _) = object {
            drawingDigestValue = drawingDigest(strokes: strokes, shapeCount: shapeCount)
            if let token = parsed.revision, token.drawing != drawingDigestValue {
                throw fail(
                    "invalid_revisionBefore",
                    "revisionBefore was issued for a different drawing; run the drawing with dryRun first."
                )
            }
        }
        if case .insertDrawing(_, _, let widened, let svgAnalysis) = object {
            if widened > 0 { plan["widenedStrokes"] = widened }
            if let svgAnalysis { plan["svgAnalysis"] = svgAnalysis.resultObject() }
        }
        if parsed.dryRun {
            plan["dryRun"] = true
            plan["changed"] = true
            let minted = try await mintRevision(
                scriptID: scriptID,
                parsed: parsed,
                runner: runner,
                bridgeRevision: snapshot["revision"] as? String,
                table: tableDigest(plannedRows),
                prune: pruneDigests,
                drawing: drawingDigestValue
            )
            plan["revisionBefore"] = minted.token
            noteHashMismatch(parsed, current: minted.hash, in: &plan)
            return NotesPrivate.shape(plan, isWrite: false)
        }

        // A backup of the attachment rows, before anything changes.
        let title = String((before.first?.text ?? scriptID).prefix(80))
        let action = "notes_edit \(object.op)"
        // Every object edit but an insert changes or removes something that is already in the note.
        var removes = true
        var deletes = false
        switch object {
        case .insertAttachment, .insertDrawing: removes = false
        case .deleteAttachment, .pruneTable: deletes = true
        default: break
        }
        let deletedIdentifier = (plan["attachment"] as? [String: Any])?["identifier"] as? String
        if deletes, deletedIdentifier?.isEmpty != false {
            throw fail(
                "bridge_failed",
                "The NotesShared bridge did not name the attachment to delete, so nothing was changed."
            )
        }
        let saved = try await attachmentGuard.snapshot(
            scriptID: scriptID,
            title: title,
            action: action,
            scriptAttachmentCount: contentAttachmentCount(before)
        )
        if removes, saved == nil {
            throw fail(
                "backup_failed",
                "iMCP+ found no attachment rows for the note in the Notes database to back up, so nothing was changed."
            )
        }
        var extra: [String: Any] = [:]
        if let saved {
            let folder = saved.backup.deletingLastPathComponent()
            extra["attachmentBackup"] = saved.backup.path
            // A table's text is not in the attachment rows: it is saved beside them.
            let table = plan["tableBefore"] ?? plan["tableRows"]
            if let rows = table as? [Any], !(rows.isEmpty) {
                let identifier = (plan["attachment"] as? [String: Any])?["identifier"] as? String ?? "table"
                let file = folder.appendingPathComponent("table-\(identifier).json")
                do {
                    let data = try JSONSerialization.data(withJSONObject: ["rows": rows], options: [.prettyPrinted])
                    try data.write(to: file, options: .atomic)
                    extra["tableBackup"] = file.path
                } catch {
                    throw fail(
                        "backup_failed",
                        "The table's text could not be backed up first (\(error.localizedDescription)), so nothing was changed."
                    )
                }
            }
            if deletes { args["backupFolder"] = folder.path }
        }

        let written = try await bridge(NotesPrivate.Request(action: "edit_object", args: args))
        var out = written
        for (key, value) in extra { out[key] = value }
        out["dryRun"] = false
        out["planner"] = "object"
        out["replicasBefore"] = plan["replicasBefore"]
        out["replicasAfter"] = NotesPrivate.countOrUnknown(written["replicasAfter"])
        out["cloudSync"] = NotesPrivate.cloudSync(from: written["cloudSync"])
        if case .insertDrawing(_, _, let widened, let svgAnalysis) = object {
            if widened > 0 { out["widenedStrokes"] = widened }
            if let svgAnalysis { out["svgAnalysis"] = svgAnalysis.resultObject() }
        }
        if let saved {
            try await settle(
                saved,
                removing: deletes ? Set([deletedIdentifier].compactMap { $0 }) : [],
                scriptID: scriptID,
                title: title,
                action: action,
                bridge: bridge,
                attachmentGuard: attachmentGuard,
                into: &out
            )
        }
        if let current = try? await NotesOrganizeTools.fetchNote(scriptID, runner: runner) {
            out["contentHash"] = current.contentHash
        }
        return NotesPrivate.shape(out, isWrite: true)
    }

    // MARK: - Drawings (insert_drawing)

    // Portions ported from viticci/notesctl (MIT), Copyright (c) 2026 Federico Viticci:
    // the drawing normalization in notes-support/review.py (stroke widening and
    // shape line sizing), the shape-to-stroke fallback and bounds checks in
    // notesctl-paperkit-create.swift, and the SVG analysis in
    // notesctl/svg_import.py. See THIRD-PARTY-NOTICES.md.

    /// One drawing color as the engine's drawing objects carry it: channels
    /// 0 to 255, alpha 0 to 1.
    struct DrawingColor: Equatable {
        var red: Int
        var green: Int
        var blue: Int
        var alpha: Double

        var object: [String: Any] {
            ["red": red, "green": green, "blue": blue, "alpha": alpha]
        }
    }

    struct DrawingPoint: Equatable {
        var x: Double
        var y: Double
        var width: Double? = nil
        var opacity: Double? = nil

        var object: [String: Any] {
            var out: [String: Any] = ["x": x, "y": y]
            if let width { out["width"] = width }
            if let opacity { out["opacity"] = opacity }
            return out
        }
    }

    struct DrawingStroke: Equatable {
        var inkType: String
        var color: DrawingColor
        var width: Double
        var opacity: Double? = nil
        var points: [DrawingPoint]

        func bridgeObject() -> [String: Any] {
            var out: [String: Any] = [
                "inkType": inkType,
                "color": color.object,
                "width": width,
                "points": points.map(\.object),
            ]
            if let opacity { out["opacity"] = opacity }
            return out
        }
    }

    /// What an SVG preview decided, carried to the result as `svgAnalysis` the
    /// way the engine's receipt is shaped.
    struct SVGAnalysis: Equatable {
        var digest: String
        var requiredLosses: [String]
        var classification: String
        var importable: Bool
        var defaultWriteAllowed: Bool
        var canonicalNormalizedBytes: Int
        var acceptedLosses: [String]
        var issues: [SVGIssue]
        var sourceBytes: Int = 0
        var sourceSHA256: String = ""
        var strokeCount: Int = 0
        var pointCount: Int = 0
        var elementCount: Int = 0
        var issueTotal: Int = 0
        /// Why a dry run cannot be applied as it stands (the code and message a
        /// write would refuse with), or nil when it can.
        var blockedCode: String?
        var blockedMessage: String?

        struct SVGIssue: Equatable {
            var code: String
            var classification: String
            var location: String
            var message: String

            var object: [String: Any] {
                ["code": code, "classification": classification, "location": location, "message": message]
            }
        }

        /// The receipt, with the analysis it digests beside it, as the engine's
        /// `svgAnalysis` field carries both.
        func resultObject() -> [String: Any] {
            func count(_ used: Int, _ limit: Int) -> [String: Any] { ["used": used, "max": limit] }
            var analysis: [String: Any] = [
                "schemaVersion": 1,
                "classification": classification,
                "source": ["bytes": sourceBytes, "sha256": sourceSHA256],
                "counts": [
                    "inputBytes": count(sourceBytes, maxSVGBytes),
                    "normalizedBytes": count(canonicalNormalizedBytes, 8 * 1_048_576),
                    "strokes": count(strokeCount, maxDrawingStrokes),
                    "points": count(pointCount, maxDrawingPoints),
                    "elements": count(elementCount, 16_384),
                    "issues": count(issueTotal, 128),
                ],
                "limits": [
                    "inputBytes": maxSVGBytes,
                    "normalizedBytes": 8 * 1_048_576,
                    "strokes": maxDrawingStrokes,
                    "points": maxDrawingPoints,
                    "elements": 16_384,
                    "coordinateMagnitude": 1_000_000,
                ],
                "requiredLosses": requiredLosses,
                "issues": issues.map(\.object),
                "issuesTruncated": issueTotal > issues.count,
                "canonicalNormalizedBytes": canonicalNormalizedBytes,
                "importable": importable,
                "defaultWriteAllowed": defaultWriteAllowed,
                "analysisDigest": digest,
            ]
            analysis["acceptedLosses"] = acceptedLosses
            var out: [String: Any] = [
                "status": blockedCode == nil ? "ready" : "blocked",
                "analysis": analysis,
                "analysisDigest": digest,
                "requiredLosses": requiredLosses,
                "classification": classification,
                "importable": importable,
                "defaultWriteAllowed": defaultWriteAllowed,
                "canonicalNormalizedBytes": canonicalNormalizedBytes,
                "acceptedLosses": acceptedLosses,
            ]
            if let blockedCode {
                out["blocked"] = ["code": blockedCode, "message": blockedMessage ?? ""]
            }
            return out
        }
    }

    static let svgLosses = ["geometry-approximation", "paint-approximation", "drop-content"]
    static let maxSVGBytes = 1_048_576
    static let maxDrawingStrokes = 4_096
    static let maxDrawingPoints = 100_000
    static let maxDrawingShapes = 1_000
    static let supportedInkTypes: Set<String> = [
        "com.apple.ink.pen", "com.apple.ink.pencil", "com.apple.ink.marker", "com.apple.ink.monoline",
        "com.apple.ink.fountainPen", "com.apple.ink.watercolor", "com.apple.ink.crayon", "com.apple.ink.reed",
    ]
    /// The smallest PencilKit size that shows, by ink (review.py's table).
    static let minStrokeSizes: [String: Double] = [
        "com.apple.ink.pen": 2.5, "com.apple.ink.monoline": 2.5, "com.apple.ink.fountainPen": 4,
    ]

    /// A digest of a normalized drawing, for the revision token an insert_drawing
    /// dry run mints: the same strokes and shape count, or the apply refuses.
    static func drawingDigest(strokes: [DrawingStroke], shapeCount: Int) -> String {
        let object: [String: Any] = [
            "strokes": strokes.map { $0.bridgeObject() },
            "shapeCount": shapeCount,
        ]
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func drawingNumber(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        return double.isFinite ? double : nil
    }

    private static func drawingColor(_ raw: Any?) throws -> DrawingColor {
        guard let raw else { return DrawingColor(red: 0, green: 0, blue: 0, alpha: 1) }
        guard let object = raw as? [String: Any] else {
            throw fail("invalid_drawing", "A stroke color must be an object with red, green, blue, and alpha.")
        }
        func channel(_ key: String) throws -> Int {
            guard let value = drawingNumber(object[key]), value == value.rounded(), (0 ... 255).contains(value)
            else {
                throw fail("invalid_drawing", "A drawing color's \(key) must be a whole number from 0 to 255.")
            }
            return Int(value)
        }
        let alpha: Double
        if let rawAlpha = object["alpha"] {
            guard let value = drawingNumber(rawAlpha), (0 ... 1).contains(value) else {
                throw fail("invalid_drawing", "A drawing color's alpha must be from 0 to 1.")
            }
            alpha = value
        } else {
            alpha = 1
        }
        return DrawingColor(
            red: try channel("red"),
            green: try channel("green"),
            blue: try channel("blue"),
            alpha: alpha
        )
    }

    /// One stroke of a drawing object, checked as the engine's PaperKit boundary
    /// checks it (supported ink, finite widths and points, bounded counts).
    /// A missing ink is the pen, as review.py's widening assumes; a missing or
    /// unusable width is filled in by the widening there too.
    private static func drawingStroke(_ raw: Any) throws -> DrawingStroke {
        guard let object = raw as? [String: Any] else {
            throw fail("invalid_drawing", "Each drawing stroke must be an object.")
        }
        let inkType = (object["inkType"] as? String) ?? "com.apple.ink.pen"
        guard supportedInkTypes.contains(inkType) else {
            throw fail("invalid_drawing", "A drawing stroke's inkType \"\(inkType)\" is not one Notes draws with.")
        }
        guard let rawPoints = object["points"] as? [Any], !rawPoints.isEmpty else {
            throw fail("invalid_drawing", "Each drawing stroke needs points.")
        }
        var points: [DrawingPoint] = []
        for rawPoint in rawPoints {
            guard let point = rawPoint as? [String: Any],
                let x = drawingNumber(point["x"]), let y = drawingNumber(point["y"]),
                abs(x) <= 1_000_000, abs(y) <= 1_000_000
            else {
                throw fail("invalid_drawing", "A drawing point needs x and y in the supported range.")
            }
            var width: Double?
            if let rawWidth = point["width"] {
                guard let value = drawingNumber(rawWidth), value > 0, value <= 8_192 else {
                    throw fail("invalid_drawing", "A drawing point width must be positive and at most 8192.")
                }
                width = value
            }
            var opacity: Double?
            if let rawOpacity = point["opacity"] {
                guard let value = drawingNumber(rawOpacity), (0 ... 1).contains(value) else {
                    throw fail("invalid_drawing", "A drawing point opacity must be from 0 to 1.")
                }
                opacity = value
            }
            points.append(DrawingPoint(x: x, y: y, width: width, opacity: opacity))
        }
        var width: Double?
        if let rawWidth = object["width"] {
            guard let value = drawingNumber(rawWidth), value > 0, value <= 8_192 else {
                throw fail("invalid_drawing", "A stroke width must be positive and at most 8192.")
            }
            width = value
        }
        var opacity: Double?
        if let rawOpacity = object["opacity"] {
            guard let value = drawingNumber(rawOpacity), (0 ... 1).contains(value) else {
                throw fail("invalid_drawing", "A stroke opacity must be from 0 to 1.")
            }
            opacity = value
        }
        return DrawingStroke(
            inkType: inkType,
            color: try drawingColor(object["color"]),
            width: width ?? -1,
            opacity: opacity,
            points: points
        )
    }

    /// review.py's `_widen_thin_strokes`: raise sizes too small to show to the
    /// ink's minimum. A stroke with no width yet takes the minimum (the pen's
    /// when the ink names none the table knows); other inks with no width take
    /// the helper's default of 2. Returns how many strokes changed.
    private static func widenThinStrokes(_ strokes: inout [DrawingStroke]) -> Int {
        var widened = 0
        for index in strokes.indices {
            let smallest = minStrokeSizes[strokes[index].inkType]
            var changed = false
            if strokes[index].width < 0 {
                strokes[index].width = smallest ?? 2
                changed = true
            } else if let smallest, strokes[index].width < smallest {
                strokes[index].width = smallest
                changed = true
            }
            if let smallest {
                for point in strokes[index].points.indices {
                    if let width = strokes[index].points[point].width, width < smallest {
                        strokes[index].points[point].width = smallest
                        changed = true
                    }
                }
            }
            if changed { widened += 1 }
        }
        return widened
    }

    /// The preview bounds check the engine's PaperKit helper makes: the base
    /// canvas takes part, each point expands by its effective width, and the
    /// preview (at twice scale, plus its 24-point margin) must fit its limits.
    private static func drawingPreviewFits(_ strokes: [DrawingStroke]) throws {
        var bounds = CGRect(x: 0, y: 0, width: 800, height: 600)
        for stroke in strokes {
            for point in stroke.points {
                let width = point.width ?? stroke.width
                bounds = bounds.union(
                    CGRect(x: point.x - width, y: point.y - width, width: width * 2, height: width * 2)
                )
            }
        }
        bounds = bounds.insetBy(dx: -24, dy: -24)
        let rawWidth = ceil(bounds.width * 2), rawHeight = ceil(bounds.height * 2)
        // Range-check in the Double domain first: converting a huge bounds
        // value to Int traps before the pixel guard below could refuse it.
        guard bounds.width.isFinite, bounds.height.isFinite,
            rawWidth > 0, rawHeight > 0, rawWidth <= 8_192, rawHeight <= 8_192
        else {
            throw fail(
                "invalid_drawing",
                "The drawing's preview exceeds the 8192-pixel axis or pixel limit, so it cannot be added."
            )
        }
        let width = max(Int(rawWidth), 64), height = max(Int(rawHeight), 64)
        guard width <= 16_777_216 / height
        else {
            throw fail(
                "invalid_drawing",
                "The drawing's preview exceeds the 8192-pixel axis or pixel limit, so it cannot be added."
            )
        }
    }

    private static func checkDrawingCounts(_ strokes: [DrawingStroke]) throws {
        guard strokes.count <= maxDrawingStrokes else {
            throw fail("invalid_drawing", "A drawing can have at most \(maxDrawingStrokes) strokes.")
        }
        var points = 0
        for stroke in strokes {
            let effective = max(stroke.points.count, 2)
            guard points <= maxDrawingPoints - effective else {
                throw fail("invalid_drawing", "A drawing can have at most \(maxDrawingPoints) points.")
            }
            points += effective
        }
    }

    /// An SVG dry run's result when nothing goes to the note: a blocked
    /// preview, or an analysis with no note named.
    static func svgPreviewResult(_ analysis: SVGAnalysis, analysisOnly: Bool = false) -> [String: Any] {
        var out: [String: Any] = [
            "dryRun": true, "changed": false, "op": "insert_drawing", "svgAnalysis": analysis.resultObject(),
        ]
        if analysisOnly { out["analysisOnly"] = true }
        if let code = analysis.blockedCode {
            out["blocked"] = ["code": code, "message": analysis.blockedMessage ?? ""]
        }
        return out
    }

    /// A dry run of one insert_drawing with svg and no note: the SVG is
    /// analyzed alone, with no note, bridge, or write switch involved. Nil when
    /// the arguments name a note or carry anything else, so they parse as usual.
    static func svgAnalysisOnly(_ args: [String: Any]) throws -> [String: Any]? {
        let named = ["id", "note_uuid", "note_id"].contains { args[$0] != nil && !(args[$0] is NSNull) }
        guard !named, let edits = args["edits"] as? [Any], edits.count == 1,
            let object = edits[0] as? [String: Any], object["op"] as? String == "insert_drawing",
            object["svg"] != nil, !(object["svg"] is NSNull),
            Set(args.keys).isSubset(of: ["edits", "dryRun", "dry_run"])
        else { return nil }
        let dryRunCamel = try NotesPrivate.bool(args, "dryRun")
        let dryRunSnake = try NotesPrivate.bool(args, "dry_run")
        if let dryRunCamel, let dryRunSnake, dryRunCamel != dryRunSnake {
            throw fail("invalid_arguments", "Pass dryRun or dry_run, not both.")
        }
        guard dryRunCamel ?? dryRunSnake ?? false else {
            throw fail(
                "missing_id",
                "id is required to add a drawing. To analyze the SVG alone, pass dryRun: true without an id."
            )
        }
        try NotesPrivate.reject(object, allowed: (opProperties["insert_drawing"] ?? []).union(["op"]))
        guard case .insertDrawing(_, _, _, let analysis?) = try drawingObjectEdit(object, dryRun: true) else {
            return nil
        }
        return svgPreviewResult(analysis, analysisOnly: true)
    }

    /// The insert_drawing edit: exactly one of svg and drawing, with the
    /// engine's loss/digest rules for svg and its widening rules for a drawing
    /// object. Shapes become strokes here, as the engine's PaperKit helper
    /// converts them for persistence.
    private static func drawingObjectEdit(_ object: [String: Any], dryRun: Bool) throws -> ObjectEdit {
        let hasSVG = object["svg"] != nil && !(object["svg"] is NSNull)
        let hasDrawing = object["drawing"] != nil && !(object["drawing"] is NSNull)
        guard hasSVG != hasDrawing else {
            throw fail("invalid_arguments", "Pass exactly one of svg and drawing.")
        }
        if hasDrawing {
            guard object["allow_svg_loss"] == nil, object["svg_analysis_digest"] == nil else {
                throw fail("invalid_arguments", "allow_svg_loss and svg_analysis_digest go with svg only.")
            }
            let built = try drawingFromObject(object["drawing"]!)
            return .insertDrawing(
                strokes: built.strokes,
                shapeCount: built.shapeCount,
                widenedStrokes: built.widened,
                svgAnalysis: nil
            )
        }
        guard let svg = object["svg"] as? String, !svg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw fail("invalid_svg", "svg must be SVG source text.")
        }
        guard svg.count <= maxSVGBytes, svg.utf8.count <= maxSVGBytes else {
            throw fail("invalid_svg", "svg is larger than 1 MiB.")
        }
        var losses: [String] = []
        if let raw = object["allow_svg_loss"] {
            guard let list = raw as? [Any] else {
                throw fail("invalid_arguments", "allow_svg_loss must be an array of loss modes.")
            }
            guard list.count <= 3 else {
                throw fail("invalid_arguments", "allow_svg_loss can hold at most three loss modes.")
            }
            for item in list {
                guard let loss = item as? String, svgLosses.contains(loss) else {
                    throw fail(
                        "invalid_arguments",
                        "allow_svg_loss may hold only: \(svgLosses.joined(separator: ", "))."
                    )
                }
                if !losses.contains(loss) { losses.append(loss) }
            }
        }
        let digest = object["svg_analysis_digest"] as? String
        if object["svg_analysis_digest"] != nil, digest == nil {
            throw fail("invalid_arguments", "svg_analysis_digest must be a string.")
        }
        if let digest, digest.count > 256 {
            throw fail("invalid_arguments", "svg_analysis_digest can be at most 256 characters.")
        }
        if digest == nil, !losses.isEmpty {
            throw fail(
                "svg_analysis_required",
                "Pass the analysisDigest from the preview as svg_analysis_digest, with allow_svg_loss."
            )
        }
        if digest == nil, !dryRun {
            throw fail(
                "svg_analysis_required",
                "Applying an SVG drawing needs the svgAnalysis.analysisDigest from its preview as svg_analysis_digest."
            )
        }
        let analyzed = try analyzeSVG(svg)
        var analysis = analyzed.analysis
        analysis.acceptedLosses = losses
        let required = analysis.requiredLosses
        if let digest, digest != analysis.digest {
            throw fail(
                "svg_analysis_conflict",
                "SVG analysis digest \(digest) does not match the current source (analysisDigest \(analysis.digest)). "
                    + "Required losses: \(required.joined(separator: ", "))."
            )
        }
        var refusal: NotesPrivate.Failure?
        let unexpected = losses.filter { !required.contains($0) }
        let missing = required.filter { !losses.contains($0) }
        if !analysis.importable {
            refusal = fail(
                "svg_not_importable",
                "SVG contains no drawable output (analysisDigest \(analysis.digest)). "
                    + "Required losses: \(required.joined(separator: ", ")). svgAnalysis.analysis.issues says why."
            )
        } else if !unexpected.isEmpty {
            refusal = fail(
                "svg_lossy_import_refused",
                "SVG import received unreported visible-loss modes: \(unexpected.joined(separator: ", ")). "
                    + "Required losses: \(required.joined(separator: ", ")). Pass only the losses the preview's svgAnalysis lists."
            )
        } else if !missing.isEmpty {
            refusal = fail(
                "svg_lossy_import_refused",
                "SVG import would require unaccepted visible-loss modes: \(missing.joined(separator: ", ")). "
                    + "Preview it first, then call again with allow_svg_loss and svg_analysis_digest (\(analysis.digest))."
            )
        }
        if let refusal {
            // A preview returns the whole receipt, issues and all, so the
            // losses can be judged before they are accepted. A write refuses.
            guard dryRun else { throw refusal }
            analysis.blockedCode = refusal.code
            analysis.blockedMessage = refusal.message
            return .insertDrawing(strokes: [], shapeCount: 0, widenedStrokes: 0, svgAnalysis: analysis)
        }
        // review.py turns an imported SVG's painted widths into the monoline
        // sizes that paint them: width / 2 + 2, on the stroke and its points.
        var strokes = analyzed.strokes
        for index in strokes.indices {
            strokes[index].width = strokes[index].width / 2 + 2
            for point in strokes[index].points.indices {
                if let width = strokes[index].points[point].width {
                    strokes[index].points[point].width = width / 2 + 2
                }
            }
        }
        try checkDrawingCounts(strokes)
        try drawingPreviewFits(strokes)
        return .insertDrawing(strokes: strokes, shapeCount: 0, widenedStrokes: 0, svgAnalysis: analysis)
    }

    /// A drawing object (strokes and/or shapes) normalized as review.py and the
    /// PaperKit helper normalize it: shape lines sized, thin strokes widened,
    /// shapes converted to strokes.
    private static func drawingFromObject(_ raw: Any) throws -> (
        strokes: [DrawingStroke], shapeCount: Int, widened: Int
    ) {
        guard let object = raw as? [String: Any], !object.isEmpty,
            Set(object.keys).isSubset(of: ["strokes", "shapes"])
        else {
            throw fail("invalid_drawing", "drawing must be an object with strokes, shapes, or both.")
        }
        let rawStrokes = try drawingList(object["strokes"], "strokes")
        let rawShapes = try drawingList(object["shapes"], "shapes")
        guard !rawStrokes.isEmpty || !rawShapes.isEmpty else {
            throw fail("invalid_drawing", "drawing.strokes and drawing.shapes must have at least one entry.")
        }
        guard rawShapes.count <= maxDrawingShapes else {
            throw fail("invalid_drawing", "A drawing can have at most \(maxDrawingShapes) shapes.")
        }
        var strokes = try rawStrokes.map(drawingStroke)
        var shapes = try rawShapes.map(drawingShape)
        // review.py sizes each shape's line width, a painted width, into the
        // size the helper draws it with (2 becomes 3 when left out).
        for index in shapes.indices {
            let width = shapes[index].lineWidth ?? 2
            if width > 0 { shapes[index].lineWidth = width / 2 + 2 }
        }
        let widened = widenThinStrokes(&strokes)
        try checkDrawingCounts(strokes)
        for shape in shapes {
            try appendShapeFallbackStrokes(shape, into: &strokes)
        }
        try checkDrawingCounts(strokes)
        try drawingPreviewFits(strokes)
        return (strokes, shapes.count, widened)
    }

    private static func drawingList(_ raw: Any?, _ key: String) throws -> [Any] {
        guard let raw, !(raw is NSNull) else { return [] }
        guard let list = raw as? [Any] else {
            throw fail("invalid_drawing", "drawing.\(key) must be a list.")
        }
        return list
    }

    /// A shape of a drawing object, as the engine's PaperKit helper decodes it.
    struct DrawingShape: Equatable {
        var shape: String
        var frame: [Double]
        var rotation: Double? = nil
        var fillColor: DrawingColor? = nil
        var strokeColor: DrawingColor? = nil
        var lineWidth: Double? = nil
        var opacity: Double? = nil
        var cornerRadius: Double? = nil
        var sides: Int? = nil
        var starPoints: Int? = nil
        var innerRadius: Double? = nil
        var startLineMarker: String? = nil
        var endLineMarker: String? = nil
        var lineStart: [Double]? = nil
        var lineEnd: [Double]? = nil
    }

    static let supportedShapeTypes: Set<String> = [
        "rectangle", "roundedRectangle", "ellipse", "line", "star", "regularPolygon", "chatBubble", "arrowShape",
    ]

    private static func drawingShape(_ raw: Any) throws -> DrawingShape {
        guard let object = raw as? [String: Any] else {
            throw fail("invalid_drawing", "Each drawing shape must be an object.")
        }
        let allowed: Set<String> = [
            "shape", "frame", "rotation", "fillColor", "strokeColor", "lineWidth", "opacity", "cornerRadius",
            "sides", "starPoints", "innerRadius", "startLineMarker", "endLineMarker", "lineStart", "lineEnd",
        ]
        if let unknown = Set(object.keys).subtracting(allowed).sorted().first {
            throw fail("invalid_drawing", "A drawing shape cannot carry \"\(unknown)\".")
        }
        guard let type = object["shape"] as? String, supportedShapeTypes.contains(type) else {
            throw fail("invalid_drawing", "A drawing shape's type is not one Notes draws.")
        }
        guard let rawFrame = object["frame"] as? [Any], rawFrame.count == 4,
            let frame = rawFrame.map({ drawingNumber($0) }) as? [Double], frame.allSatisfy(\.isFinite)
        else {
            throw fail("invalid_drawing", "A drawing shape's frame must contain exactly four numbers.")
        }
        func optionalNumber(_ key: String) throws -> Double? {
            guard let raw = object[key] else { return nil }
            guard let value = drawingNumber(raw) else {
                throw fail("invalid_drawing", "A shape's \(key) must be a number.")
            }
            return value
        }
        func optionalColor(_ key: String) throws -> DrawingColor? {
            guard let raw = object[key] else { return nil }
            return try drawingColor(raw)
        }
        func optionalCount(_ key: String) throws -> Int? {
            guard let raw = object[key] else { return nil }
            let value = raw as? NSNumber
            guard let value, CFGetTypeID(value) != CFBooleanGetTypeID(), let count = Int(exactly: value.doubleValue)
            else {
                throw fail("invalid_drawing", "A shape's \(key) must be a whole number.")
            }
            return count
        }
        func optionalPair(_ key: String) throws -> [Double]? {
            guard let raw = object[key] else { return nil }
            guard let list = raw as? [Any], list.count == 2,
                let pair = list.map({ drawingNumber($0) }) as? [Double], pair.allSatisfy(\.isFinite)
            else {
                throw fail("invalid_drawing", "A shape's \(key) must contain two finite numbers.")
            }
            return pair
        }
        let shape = DrawingShape(
            shape: type,
            frame: frame,
            rotation: try optionalNumber("rotation"),
            fillColor: try optionalColor("fillColor"),
            strokeColor: try optionalColor("strokeColor"),
            lineWidth: try optionalNumber("lineWidth"),
            opacity: try optionalNumber("opacity"),
            cornerRadius: try optionalNumber("cornerRadius"),
            sides: try optionalCount("sides"),
            starPoints: try optionalCount("starPoints"),
            innerRadius: try optionalNumber("innerRadius"),
            startLineMarker: object["startLineMarker"] as? String,
            endLineMarker: object["endLineMarker"] as? String,
            lineStart: try optionalPair("lineStart"),
            lineEnd: try optionalPair("lineEnd")
        )
        try validateDrawingShape(shape)
        return shape
    }

    /// The helper's per-type shape rules: which fields a shape must not carry,
    /// and the ranges its counts and radii stay in.
    private static func validateDrawingShape(_ shape: DrawingShape) throws {
        // Frame and line endpoints stay in the range drawing points already
        // enforce (abs ≤ 1_000_000): densification turns these into Int counts,
        // and an unbounded coordinate traps that conversion before any count
        // check runs.
        guard shape.frame.allSatisfy({ abs($0) <= 1_000_000 }) else {
            throw fail("invalid_drawing", "A \(shape.shape) shape's frame is outside the supported range.")
        }
        for pair in [shape.lineStart, shape.lineEnd] {
            guard let pair else { continue }
            guard pair.allSatisfy({ abs($0) <= 1_000_000 }) else {
                throw fail(
                    "invalid_drawing",
                    "A \(shape.shape) shape's line endpoints are outside the supported range."
                )
            }
        }
        let width = shape.frame[2], height = shape.frame[3]
        let dimensionsOK =
            shape.shape == "line" ? (width >= 0 && height >= 0 && (width > 0 || height > 0)) : (width > 0 && height > 0)
        guard dimensionsOK else {
            throw fail("invalid_drawing", "A \(shape.shape) shape's frame has no size.")
        }
        if let opacity = shape.opacity, !(0 ... 1).contains(opacity) {
            throw fail("invalid_drawing", "A shape's opacity must be from 0 to 1.")
        }
        if let lineWidth = shape.lineWidth, !(lineWidth > 0 && lineWidth <= 8_192) {
            throw fail("invalid_drawing", "A shape's lineWidth must be positive and at most 8192.")
        }
        if let radius = shape.innerRadius, !(0 ... 1).contains(radius) {
            throw fail("invalid_drawing", "A shape's inner radius must be between 0 and 1.")
        }
        if let radius = shape.cornerRadius, radius < 0 || radius > 8_192 {
            throw fail("invalid_drawing", "A shape's corner radius is outside the supported range.")
        }
        if let sides = shape.sides, !(3 ... 512).contains(sides) {
            throw fail("invalid_drawing", "A shape's sides must be between 3 and 512.")
        }
        if let points = shape.starPoints, !(3 ... 512).contains(points) {
            throw fail("invalid_drawing", "A shape's star points must be between 3 and 512.")
        }
        let hasLineMetadata =
            shape.lineStart != nil || shape.lineEnd != nil
            || shape.startLineMarker != nil || shape.endLineMarker != nil
        func refuse(_ condition: Bool, _ field: String) throws {
            if condition { throw fail("invalid_drawing", "\(shape.shape) does not support \(field).") }
        }
        switch shape.shape {
        case "rectangle", "roundedRectangle":
            try refuse(shape.sides != nil, "sides")
            try refuse(shape.starPoints != nil, "starPoints")
            try refuse(shape.innerRadius != nil, "innerRadius")
            try refuse(hasLineMetadata, "line endpoint or marker fields")
            if let radius = shape.cornerRadius, radius > min(width, height) / 2 {
                throw fail("invalid_drawing", "\(shape.shape) cornerRadius exceeds half its shortest side.")
            }
        case "ellipse":
            try refuse(shape.cornerRadius != nil, "cornerRadius")
            try refuse(shape.sides != nil, "sides")
            try refuse(shape.starPoints != nil, "starPoints")
            try refuse(shape.innerRadius != nil, "innerRadius")
            try refuse(hasLineMetadata, "line endpoint or marker fields")
        case "line":
            try refuse(shape.fillColor != nil, "fillColor")
            try refuse(shape.cornerRadius != nil, "cornerRadius")
            try refuse(shape.sides != nil, "sides")
            try refuse(shape.starPoints != nil, "starPoints")
            try refuse(shape.innerRadius != nil, "innerRadius")
            guard (shape.lineStart == nil) == (shape.lineEnd == nil) else {
                throw fail("invalid_drawing", "lineStart and lineEnd must be supplied together.")
            }
            for marker in [shape.startLineMarker, shape.endLineMarker].compactMap({ $0 }) {
                guard marker == "none" || marker == "arrow" else {
                    throw fail("invalid_drawing", "Unsupported line marker: \(marker).")
                }
            }
            if let start = shape.lineStart, let end = shape.lineEnd, start[0] == end[0], start[1] == end[1] {
                throw fail("invalid_drawing", "lineStart and lineEnd must identify distinct points.")
            }
        case "star":
            try refuse(shape.cornerRadius != nil, "cornerRadius")
            try refuse(shape.sides != nil, "sides")
            try refuse(hasLineMetadata, "line endpoint or marker fields")
        case "regularPolygon":
            try refuse(shape.cornerRadius != nil, "cornerRadius")
            try refuse(shape.starPoints != nil, "starPoints")
            try refuse(shape.innerRadius != nil, "innerRadius")
            try refuse(hasLineMetadata, "line endpoint or marker fields")
        default:
            try refuse(shape.cornerRadius != nil, "cornerRadius")
            try refuse(shape.sides != nil, "sides")
            try refuse(shape.starPoints != nil, "starPoints")
            try refuse(shape.innerRadius != nil, "innerRadius")
            try refuse(hasLineMetadata, "line endpoint or marker fields")
        }
    }

    /// Densifies a straight segment so PencilKit's spline keeps its corners,
    /// as the helper's shape fallback does (step 4).
    private static func densifiedLine(_ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double, step: Double = 4)
        -> [DrawingPoint]
    {
        let distance = max(1, hypot(x2 - x1, y2 - y1))
        // Clamp in the Double domain: the conversion traps past Int.max, and
        // callers' coordinates are range-checked, so this only ever binds on
        // a programming error above.
        let count = max(2, Int(min(ceil(distance / step), 1_000_000)))
        return (0 ..< count).map { index in
            let t = Double(index) / Double(count - 1)
            return DrawingPoint(x: x1 + (x2 - x1) * t, y: y1 + (y2 - y1) * t)
        }
    }

    /// Converts one shape to monoline strokes, as notesctl-paperkit-create does
    /// for persistence: outlines densified, fills as overlapping horizontal
    /// spans, lines with any arrow markers.
    private static func appendShapeFallbackStrokes(_ shape: DrawingShape, into strokes: inout [DrawingStroke]) throws {
        let x = shape.frame[0], y = shape.frame[1], w = shape.frame[2], h = shape.frame[3]
        let strokeRGBA = shape.strokeColor ?? DrawingColor(red: 0, green: 0, blue: 0, alpha: 1)
        let lineWidth = shape.lineWidth ?? 2
        let opacity = shape.opacity ?? 1
        let rotation = shape.rotation ?? 0
        let centerX = x + w / 2, centerY = y + h / 2

        func point(_ px: Double, _ py: Double) -> DrawingPoint { DrawingPoint(x: px, y: py) }

        func rotated(_ points: [DrawingPoint]) -> [DrawingPoint] {
            guard rotation != 0 else { return points }
            let cosine = cos(rotation), sine = sin(rotation)
            return points.map { input in
                let dx = input.x - centerX, dy = input.y - centerY
                return DrawingPoint(
                    x: centerX + dx * cosine - dy * sine,
                    y: centerY + dx * sine + dy * cosine,
                    width: input.width,
                    opacity: input.opacity
                )
            }
        }

        func appendStroke(_ points: [DrawingPoint], color: DrawingColor, width: Double) throws {
            strokes.append(
                DrawingStroke(
                    inkType: "com.apple.ink.monoline",
                    color: color,
                    width: width,
                    opacity: opacity,
                    points: rotated(points)
                )
            )
            try checkDrawingCounts(strokes)
        }

        func appendOutline(_ vertices: [DrawingPoint], color: DrawingColor, width: Double) throws {
            guard vertices.count >= 2 else { return }
            var sampled: [DrawingPoint] = []
            for index in vertices.indices {
                let first = vertices[index], second = vertices[(index + 1) % vertices.count]
                sampled += densifiedLine(first.x, first.y, second.x, second.y)
            }
            try appendStroke(sampled, color: color, width: width)
        }

        func appendFill(_ vertices: [DrawingPoint], color: DrawingColor) throws {
            guard vertices.count >= 3 else { return }
            let minimumY = vertices.map(\.y).min() ?? 0
            let maximumY = vertices.map(\.y).max() ?? 0
            let fillWidth = max(4, lineWidth)
            let step = max(0.75, fillWidth * 0.75)
            let verticalInset = min(fillWidth / 2, (maximumY - minimumY) / 2)
            var scanY = minimumY + verticalInset
            let lastScanY = maximumY - verticalInset
            while scanY <= lastScanY {
                var intersections: [Double] = []
                for index in vertices.indices {
                    let first = vertices[index], second = vertices[(index + 1) % vertices.count]
                    let crosses = (first.y <= scanY && second.y > scanY) || (second.y <= scanY && first.y > scanY)
                    if crosses {
                        intersections.append(first.x + (scanY - first.y) * (second.x - first.x) / (second.y - first.y))
                    }
                }
                intersections.sort()
                var index = 0
                while index + 1 < intersections.count {
                    let inset = min(fillWidth / 2, (intersections[index + 1] - intersections[index]) / 2)
                    try appendStroke(
                        [point(intersections[index] + inset, scanY), point(intersections[index + 1] - inset, scanY)],
                        color: color,
                        width: fillWidth
                    )
                    index += 2
                }
                scanY += step
            }
        }

        func arc(
            centerX: Double,
            centerY: Double,
            radiusX: Double,
            radiusY: Double,
            start: Double,
            end: Double,
            segments: Int
        ) -> [DrawingPoint] {
            (0 ... segments).map { index in
                let fraction = Double(index) / Double(segments)
                let angle = start + (end - start) * fraction
                return point(centerX + cos(angle) * radiusX, centerY + sin(angle) * radiusY)
            }
        }

        func roundedRectangleVertices(radius requested: Double) -> [DrawingPoint] {
            let radius = min(requested, min(w, h) / 2)
            guard radius > 0 else { return [point(x, y), point(x + w, y), point(x + w, y + h), point(x, y + h)] }
            let segments = min(32, max(4, Int(min(ceil(Double.pi * radius / 2 / 4), 32))))
            return arc(
                centerX: x + radius,
                centerY: y + radius,
                radiusX: radius,
                radiusY: radius,
                start: .pi,
                end: .pi * 1.5,
                segments: segments
            )
                + arc(
                    centerX: x + w - radius,
                    centerY: y + radius,
                    radiusX: radius,
                    radiusY: radius,
                    start: -.pi / 2,
                    end: 0,
                    segments: segments
                )
                + arc(
                    centerX: x + w - radius,
                    centerY: y + h - radius,
                    radiusX: radius,
                    radiusY: radius,
                    start: 0,
                    end: .pi / 2,
                    segments: segments
                )
                + arc(
                    centerX: x + radius,
                    centerY: y + h - radius,
                    radiusX: radius,
                    radiusY: radius,
                    start: .pi / 2,
                    end: .pi,
                    segments: segments
                )
        }

        func ellipseVertices() -> [DrawingPoint] {
            let radiusX = w / 2, radiusY = h / 2
            let circumference = 2 * Double.pi * ((radiusX * radiusX + radiusY * radiusY) / 2).squareRoot()
            let segments = min(512, max(48, Int(min(ceil(circumference / 4), 512))))
            return (0 ..< segments).map { index in
                let angle = Double(index) / Double(segments) * 2 * Double.pi
                return point(centerX + cos(angle) * radiusX, centerY + sin(angle) * radiusY)
            }
        }

        func regularPolygonVertices(sides: Int) -> [DrawingPoint] {
            (0 ..< sides).map { index in
                let angle = Double(index) / Double(sides) * 2 * Double.pi - Double.pi / 2
                return point(centerX + cos(angle) * w / 2, centerY + sin(angle) * h / 2)
            }
        }

        func starVertices(points: Int) -> [DrawingPoint] {
            let inner = shape.innerRadius ?? 0.4
            return (0 ..< points * 2).map { index in
                let angle = Double(index) / Double(points * 2) * 2 * Double.pi - Double.pi / 2
                let radius = index.isMultiple(of: 2) ? 1.0 : inner
                return point(centerX + cos(angle) * w / 2 * radius, centerY + sin(angle) * h / 2 * radius)
            }
        }

        func chatBubbleVertices() -> [DrawingPoint] {
            let bodyHeight = h * 0.78
            let bodyBottom = y + bodyHeight
            let radius = min(w, bodyHeight) * 0.14
            let segments = min(24, max(4, Int(min(ceil(Double.pi * radius / 2 / 4), 24))))
            return arc(
                centerX: x + radius,
                centerY: y + radius,
                radiusX: radius,
                radiusY: radius,
                start: .pi,
                end: .pi * 1.5,
                segments: segments
            )
                + arc(
                    centerX: x + w - radius,
                    centerY: y + radius,
                    radiusX: radius,
                    radiusY: radius,
                    start: -.pi / 2,
                    end: 0,
                    segments: segments
                )
                + [point(x + w * 0.72, bodyBottom), point(x + w * 0.82, y + h), point(x + w * 0.52, bodyBottom)]
                + arc(
                    centerX: x + radius,
                    centerY: bodyBottom - radius,
                    radiusX: radius,
                    radiusY: radius,
                    start: .pi / 2,
                    end: .pi,
                    segments: segments
                )
        }

        func arrowShapeVertices() -> [DrawingPoint] {
            [
                point(x, y + h * 0.30), point(x + w * 0.58, y + h * 0.30), point(x + w * 0.58, y),
                point(x + w, y + h * 0.50), point(x + w * 0.58, y + h), point(x + w * 0.58, y + h * 0.70),
                point(x, y + h * 0.70),
            ]
        }

        func appendClosedShape(_ vertices: [DrawingPoint]) throws {
            if let fillColor = shape.fillColor {
                try appendFill(vertices, color: fillColor)
            }
            let outlineColor: DrawingColor
            if let explicit = shape.strokeColor {
                outlineColor = explicit
            } else if let fillColor = shape.fillColor {
                outlineColor = fillColor
            } else {
                outlineColor = strokeRGBA
            }
            let outlineWidth = shape.strokeColor == nil && shape.fillColor != nil ? max(4, lineWidth) : lineWidth
            try appendOutline(vertices, color: outlineColor, width: outlineWidth)
        }

        func appendArrowMarker(tip: DrawingPoint, toward: DrawingPoint) throws {
            let dx = toward.x - tip.x, dy = toward.y - tip.y
            let length = hypot(dx, dy)
            guard length > 0 else { return }
            let markerLength = min(max(8, lineWidth * 4), length * 0.35)
            let unitX = dx / length, unitY = dy / length
            let baseX = tip.x + unitX * markerLength, baseY = tip.y + unitY * markerLength
            let wing = markerLength * 0.55
            let firstWing = point(baseX - unitY * wing, baseY + unitX * wing)
            let secondWing = point(baseX + unitY * wing, baseY - unitX * wing)
            try appendStroke(
                densifiedLine(firstWing.x, firstWing.y, tip.x, tip.y)
                    + densifiedLine(tip.x, tip.y, secondWing.x, secondWing.y),
                color: strokeRGBA,
                width: lineWidth
            )
        }

        switch shape.shape {
        case "rectangle", "roundedRectangle":
            let defaultRadius = shape.shape == "roundedRectangle" ? min(w, h) * 0.2 : 0
            try appendClosedShape(roundedRectangleVertices(radius: shape.cornerRadius ?? defaultRadius))
        case "ellipse":
            try appendClosedShape(ellipseVertices())
        case "line":
            let startValues = shape.lineStart ?? [x, y]
            let endValues = shape.lineEnd ?? [x + w, y + h]
            let start = point(startValues[0], startValues[1])
            let end = point(endValues[0], endValues[1])
            try appendStroke([start, end], color: strokeRGBA, width: lineWidth)
            if shape.startLineMarker == "arrow" { try appendArrowMarker(tip: start, toward: end) }
            if shape.endLineMarker == "arrow" { try appendArrowMarker(tip: end, toward: start) }
        case "star":
            try appendClosedShape(starVertices(points: shape.starPoints ?? 5))
        case "regularPolygon":
            try appendClosedShape(regularPolygonVertices(sides: shape.sides ?? 6))
        case "chatBubble":
            try appendClosedShape(chatBubbleVertices())
        case "arrowShape":
            try appendClosedShape(arrowShapeVertices())
        default:
            throw fail("invalid_drawing", "Unsupported shape type: \(shape.shape).")
        }
    }

    // MARK: - SVG import (svg_import.py, bounded)

    // A bounded port of the engine's SVG analyzer: the same elements, limits,
    // loss taxonomy (geometry-approximation, paint-approximation, drop-content),
    // dash/fill/clip handling, and analysis digest shape, over the geometry
    // subset below. Constructs the port does not render are recorded as losses
    // or refused by name, never silently dropped: a visible element outside the
    // subset drops with drop-content, a named paint or visual modifier drops
    // its element, and active content (script, style, handlers, DTD, external
    // or data URLs) is refused as unsafe, as the engine refuses it. The digest
    // covers this port's own analysis and drawing, so a preview and its apply
    // must both use notes_edit; it is not interchangeable with an engine digest.

    private static func svgFail(_ code: String, _ message: String) -> NotesPrivate.Failure {
        NotesPrivate.Failure(code: code, message: message)
    }

    private static let svgNumberPattern = "[+-]?(?:(?:\\d+(?:\\.\\d*)?)|(?:\\.\\d+))(?:[eE][+-]?\\d+)?"
    private static let svgNumberRegex = try! NSRegularExpression(
        pattern: "^\\s*(\(svgNumberPattern))(px|pt|pc|mm|cm|in)?\\s*$",
        options: [.caseInsensitive]
    )
    private static let svgPlainNumberRegex = try! NSRegularExpression(pattern: "^\\s*(\(svgNumberPattern))\\s*$")
    private static let svgTokenRegex = try! NSRegularExpression(pattern: svgNumberPattern)
    private static let svgDTDRegex = try! NSRegularExpression(
        pattern: "<!\\s*(DOCTYPE|ENTITY)\\b",
        options: [.caseInsensitive]
    )
    private static let svgXMLDeclRegex = try! NSRegularExpression(
        pattern: "^\\s*<\\?xml\\s[^?]*\\?>",
        options: [.caseInsensitive]
    )
    private static let svgPIRegex = try! NSRegularExpression(
        pattern: "<\\?(?!xml(?:\\s|\\?>))",
        options: [.caseInsensitive]
    )

    private static func svgNumber(_ value: String?, default fallback: Double? = nil, what: String) throws -> Double {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            if let fallback { return fallback }
            throw svgFail("invalid_svg", "\(what) requires a number.")
        }
        let range = NSRange(value.startIndex ..< value.endIndex, in: value)
        guard let match = svgNumberRegex.firstMatch(in: value, range: range),
            let numberRange = Range(match.range(at: 1), in: value),
            let number = Double(value[numberRange])
        else {
            throw svgFail("invalid_svg", "\(what) must be a finite number or absolute length.")
        }
        let unitRange = Range(match.range(at: 2), in: value)
        let unit = unitRange.map { value[$0].lowercased() } ?? "px"
        let scales: [String: Double] = [
            "px": 1, "pt": 96.0 / 72.0, "pc": 16, "mm": 96.0 / 25.4, "cm": 96.0 / 2.54, "in": 96,
        ]
        guard let scale = scales[unit] else {
            throw svgFail("invalid_svg", "\(what) must be a finite number or absolute length.")
        }
        let result = number * scale
        guard result.isFinite, abs(result) <= 1_000_000 else {
            throw svgFail("invalid_svg", "\(what) is outside the supported coordinate range.")
        }
        return result
    }

    private static func svgUnitNumber(_ value: String?, default fallback: Double, what: String) throws -> Double {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return fallback }
        let range = NSRange(value.startIndex ..< value.endIndex, in: value)
        guard let match = svgPlainNumberRegex.firstMatch(in: value, range: range),
            let numberRange = Range(match.range(at: 1), in: value), let number = Double(value[numberRange]),
            number.isFinite
        else {
            throw svgFail("invalid_svg", "\(what) must be a finite number.")
        }
        return number
    }

    private static func svgOpacity(_ value: String, default fallback: Double, what: String) throws -> Double {
        let result: Double
        if value.hasSuffix("%") {
            result = try svgUnitNumber(String(value.dropLast()), default: fallback, what: what) / 100
        } else {
            result = try svgUnitNumber(value, default: fallback, what: what)
        }
        guard (0 ... 1).contains(result) else {
            throw svgFail("invalid_svg", "\(what) must be between 0 and 1.")
        }
        return result
    }

    /// The engine's number-list grammar: numbers separated by whitespace and
    /// single commas, never a leading, repeated, or trailing comma.
    private static func svgNumberList(_ text: String, what: String, maxValues: Int) throws -> [Double] {
        var values: [Double] = []
        // A copied NSString keeps UTF-16 storage, so each in-place match
        // reads it directly instead of re-bridging the whole text.
        let string = NSString(string: text)
        let units = Array(text.utf16)
        let comma = UInt16(UInt8(ascii: ","))
        var index = 0
        var first = true
        func skipWhitespace() {
            while index < units.count, SVGAnalyzer.PathScanner.isWhitespace(units[index]) { index += 1 }
        }
        while true {
            skipWhitespace()
            if index >= units.count { break }
            if !first, units[index] == comma {
                index += 1
                skipWhitespace()
                if index >= units.count || units[index] == comma {
                    throw svgFail("invalid_svg", "\(what) contains an empty number.")
                }
            } else if first, units[index] == comma {
                throw svgFail("invalid_svg", "\(what) cannot begin with a comma.")
            }
            guard let (number, end) = svgToken(in: string, at: index) else {
                throw svgFail("invalid_svg", "\(what) contains an unsupported token.")
            }
            guard values.count < maxValues else {
                throw svgFail("svg_complexity_limit", "\(what) has too many numbers.")
            }
            guard number.isFinite, abs(number) <= 1_000_000 else {
                throw svgFail("invalid_svg", "\(what) contains an out-of-range number.")
            }
            values.append(number)
            index = end
            first = false
        }
        return values
    }

    /// The number that starts exactly at a UTF-16 offset, matched in place,
    /// and the offset just past it.
    static func svgToken(in text: NSString, at start: Int) -> (Double, Int)? {
        guard start < text.length,
            let match = svgTokenRegex.firstMatch(
                in: text as String,
                options: [.anchored],
                range: NSRange(location: start, length: text.length - start)
            ),
            let value = Double(text.substring(with: match.range))
        else { return nil }
        return (value, match.range.location + match.range.length)
    }

    struct SVGMatrix: Equatable {
        var a: Double, b: Double, c: Double, d: Double, e: Double, f: Double
        static let identity = SVGMatrix(a: 1, b: 0, c: 0, d: 1, e: 0, f: 0)

        func multiplied(by other: SVGMatrix) throws -> SVGMatrix {
            let result = SVGMatrix(
                a: a * other.a + c * other.b,
                b: b * other.a + d * other.b,
                c: a * other.c + c * other.d,
                d: b * other.c + d * other.d,
                e: a * other.e + c * other.f + e,
                f: b * other.e + d * other.f + f
            )
            guard
                [result.a, result.b, result.c, result.d, result.e, result.f]
                    .allSatisfy({ $0.isFinite && abs($0) <= 1_000_000_000_000 })
            else {
                throw svgFail("invalid_svg", "SVG transform is outside the supported range.")
            }
            return result
        }

        func point(_ x: Double, _ y: Double) throws -> (Double, Double) {
            let result = (a * x + c * y + e, b * x + d * y + f)
            guard result.0.isFinite, result.1.isFinite, abs(result.0) <= 1_000_000, abs(result.1) <= 1_000_000 else {
                throw svgFail("invalid_svg", "SVG coordinates are outside the supported range.")
            }
            return result
        }

        /// The matrix's singular values, as the engine's `_matrix_scales`.
        var scales: (Double, Double) {
            let trace = a * a + b * b + c * c + d * d
            let determinant = a * d - b * c
            let disc = max(0, trace * trace - 4 * determinant * determinant)
            let maximum = ((trace + disc.squareRoot()) / 2).squareRoot().clampedNonNegative
            let minimum = ((trace - disc.squareRoot()) / 2).squareRoot().clampedNonNegative
            return (minimum, maximum)
        }
    }

    private static func svgParseTransform(_ value: String?) throws -> SVGMatrix {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .identity }
        var result = SVGMatrix.identity
        var index = value.startIndex
        var first = true
        func skipWhitespace() {
            while index < value.endIndex, value[index].isWhitespace { index = value.index(after: index) }
        }
        while index < value.endIndex {
            skipWhitespace()
            if index >= value.endIndex { break }
            if value[index] == "," {
                if first { throw svgFail("invalid_svg", "transform list cannot begin with a comma.") }
                index = value.index(after: index)
                skipWhitespace()
                if index < value.endIndex, value[index] == "," {
                    throw svgFail("invalid_svg", "transform list contains a repeated comma.")
                }
                if index >= value.endIndex { break }
            }
            let nameStart = index
            while index < value.endIndex, value[index].isLetter { index = value.index(after: index) }
            guard index > nameStart else {
                throw svgFail("invalid_svg", "transform contains an invalid token.")
            }
            let name = String(value[nameStart ..< index])
            skipWhitespace()
            guard index < value.endIndex, value[index] == "(" else {
                throw svgFail("invalid_svg", "transform \(name) requires parentheses.")
            }
            guard let close = value[index...].firstIndex(of: ")") else {
                throw svgFail("invalid_svg", "transform \(name) has malformed arguments.")
            }
            let raw = String(value[value.index(after: index) ..< close])
            if raw.contains("(") {
                throw svgFail("invalid_svg", "transform \(name) has malformed arguments.")
            }
            let args = try svgNumberList(raw, what: "transform", maxValues: 64)
            index = value.index(after: close)
            let lower = name.lowercased()
            let operation: SVGMatrix
            switch lower {
            case "matrix" where args.count == 6:
                operation = SVGMatrix(a: args[0], b: args[1], c: args[2], d: args[3], e: args[4], f: args[5])
            case "translate" where args.count == 1 || args.count == 2:
                operation = SVGMatrix(a: 1, b: 0, c: 0, d: 1, e: args[0], f: args.count == 2 ? args[1] : 0)
            case "scale" where args.count == 1 || args.count == 2:
                operation = SVGMatrix(a: args[0], b: 0, c: 0, d: args[args.count - 1], e: 0, f: 0)
            case "rotate" where args.count == 1 || args.count == 3:
                let radians = args[0] * Double.pi / 180
                let cosine = cos(radians), sine = sin(radians)
                let rotation = SVGMatrix(a: cosine, b: sine, c: -sine, d: cosine, e: 0, f: 0)
                if args.count == 3 {
                    let cx = args[1], cy = args[2]
                    operation = try SVGMatrix(a: 1, b: 0, c: 0, d: 1, e: cx, f: cy)
                        .multiplied(by: rotation)
                        .multiplied(by: SVGMatrix(a: 1, b: 0, c: 0, d: 1, e: -cx, f: -cy))
                } else {
                    operation = rotation
                }
            case "skewx" where args.count == 1:
                let tangent = tan(args[0] * Double.pi / 180)
                guard tangent.isFinite else { throw svgFail("invalid_svg", "transform \(name) is not finite.") }
                operation = SVGMatrix(a: 1, b: 0, c: tangent, d: 1, e: 0, f: 0)
            case "skewy" where args.count == 1:
                let tangent = tan(args[0] * Double.pi / 180)
                guard tangent.isFinite else { throw svgFail("invalid_svg", "transform \(name) is not finite.") }
                operation = SVGMatrix(a: 1, b: tangent, c: 0, d: 1, e: 0, f: 0)
            default:
                throw svgFail("invalid_svg", "transform \(name) has unsupported arguments.")
            }
            result = try result.multiplied(by: operation)
            first = false
        }
        return result
    }

    private static func svgParseViewBox(_ value: String?) throws -> (Double, Double, Double, Double)? {
        guard let value else { return nil }
        let numbers = try svgNumberList(value, what: "viewBox", maxValues: 4)
        guard numbers.count == 4, numbers[2] >= 0, numbers[3] >= 0 else {
            throw svgFail("invalid_svg", "viewBox must contain x, y, non-negative width, and non-negative height.")
        }
        return (numbers[0], numbers[1], numbers[2], numbers[3])
    }

    private static func svgViewBoxMatrix(
        viewBox: (Double, Double, Double, Double)?,
        width: Double,
        height: Double,
        preserve: String?
    ) throws -> SVGMatrix {
        guard let viewBox else { return .identity }
        let (vx, vy, vw, vh) = viewBox
        guard width > 0, height > 0 else {
            throw svgFail("invalid_svg", "SVG viewport dimensions must be positive.")
        }
        var tokens = (preserve ?? "xMidYMid meet").split(separator: " ").map(String.init)
        if tokens.first == "defer" { tokens.removeFirst() }
        if tokens.isEmpty { tokens = ["xMidYMid", "meet"] }
        let align = tokens[0]
        let mode = tokens.count > 1 ? tokens[1] : "meet"
        guard tokens.count <= 2, mode == "meet" || mode == "slice" else {
            throw svgFail("invalid_svg", "preserveAspectRatio is invalid.")
        }
        let sx = width / vw, sy = height / vh
        if align == "none" {
            return SVGMatrix(a: sx, b: 0, c: 0, d: sy, e: -vx * sx, f: -vy * sy)
        }
        guard let xPart = align.range(of: "^x(Min|Mid|Max)Y(Min|Mid|Max)$", options: .regularExpression) else {
            throw svgFail("invalid_svg", "preserveAspectRatio alignment is invalid.")
        }
        _ = xPart
        let xAlign = String(align.dropFirst().prefix(3))
        let yAlign = String(align.dropFirst(5).prefix(3))
        let scale = mode == "meet" ? min(sx, sy) : max(sx, sy)
        let extraX = width - vw * scale, extraY = height - vh * scale
        func factor(_ part: String) -> Double {
            switch part {
            case "Min": return 0
            case "Max": return 1
            default: return 0.5
            }
        }
        return SVGMatrix(
            a: scale,
            b: 0,
            c: 0,
            d: scale,
            e: factor(xAlign) * extraX - vx * scale,
            f: factor(yAlign) * extraY - vy * scale
        )
    }

    /// Absolute-length units, as `_viewport_length` reads them (auto and 100%
    /// take the automatic size).
    private static func svgViewportLength(_ value: String?, what: String, automatic: Double) throws -> Double {
        guard let value else { return automatic }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased() == "auto" || trimmed == "100%" { return automatic }
        return try svgNumber(value, what: what)
    }

    private static func svgRootViewportSize(
        _ element: SVGElement,
        viewBox: (Double, Double, Double, Double)?
    ) throws -> (Double, Double) {
        func length(_ name: String) throws -> Double {
            guard let value = element.attributes[name] else { return .nan }
            // A percentage has no box to resolve against here.
            if value.trimmingCharacters(in: .whitespacesAndNewlines).contains("%") { return .nan }
            return try svgViewportLength(value, what: "svg \(name)", automatic: .nan)
        }
        var width = try length("width")
        var height = try length("height")
        if let viewBox, viewBox.2 > 0, viewBox.3 > 0 {
            if width.isNaN, height.isNaN { return (viewBox.2, viewBox.3) }
            if width.isNaN { width = height * viewBox.2 / viewBox.3 }
            if height.isNaN { height = width * viewBox.3 / viewBox.2 }
            return (width, height)
        }
        if width.isNaN { width = 300 }
        if height.isNaN { height = 150 }
        return (width, height)
    }
}

private extension Double {
    var clampedNonNegative: Double { isFinite ? max(self, 0) : 0 }
}

extension NotesEdit {
    /// One element of a parsed SVG document, with its engine-style location.
    final class SVGElement {
        var localName: String
        var namespaceURI: String?
        var attributes: [String: String]
        var children: [SVGElement] = []
        var location: String

        init(localName: String, namespaceURI: String?, attributes: [String: String], location: String) {
            self.localName = localName
            self.namespaceURI = namespaceURI
            self.attributes = attributes
            self.location = location
        }

        func attribute(_ name: String) -> String? { attributes[name] }
    }

    /// Builds the element tree with no external resolution. The documents
    /// reaching it have already been refused a DTD and processing instructions.
    final class SVGTreeBuilder: NSObject, XMLParserDelegate {
        var root: SVGElement?
        var failed = false
        var detail = ""
        private var stack: [SVGElement] = []

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            let parent = stack.last
            var location = "/\(elementName)[1]"
            if let parent {
                var index = 1
                for sibling in parent.children where sibling.localName == elementName { index += 1 }
                location = "\(parent.location)/\(elementName)[\(index)]"
            }
            let element = SVGElement(
                localName: elementName,
                namespaceURI: namespaceURI,
                attributes: attributeDict,
                location: String(location.prefix(240))
            )
            if let parent { parent.children.append(element) } else { root = element }
            stack.append(element)
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            if !stack.isEmpty { stack.removeLast() }
        }

        func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
            failed = true
            detail = String(parseError.localizedDescription.prefix(160))
        }
    }

    struct SVGColor: Equatable {
        var red: Int
        var green: Int
        var blue: Int
        var alpha: Double
    }

    enum SVGPaint: Equatable {
        case color(SVGColor)
        case currentColor
    }

    /// The resolved style the engine's `_Style` carries, with its copy rules:
    /// inherited paint and metrics, but opacity, display, vector-effect, and
    /// overflow reset on every element.
    struct SVGStyle {
        var fill: SVGPaint? = .color(SVGColor(red: 0, green: 0, blue: 0, alpha: 1))
        var stroke: SVGPaint?
        var color = SVGColor(red: 0, green: 0, blue: 0, alpha: 1)
        var strokeWidth = 1.0
        var fillOpacity = 1.0
        var strokeOpacity = 1.0
        var opacity = 1.0
        var fillRule = "nonzero"
        var visibility = "visible"
        var display = "inline"
        var linecap = "butt"
        var linejoin = "miter"
        var miterlimit = 4.0
        var dasharray: [Double]?
        var dashoffset = 0.0
        var vectorEffect = "none"
        var overflow = "visible"

        func copied() -> SVGStyle {
            var copy = self
            copy.opacity = 1
            copy.display = "inline"
            copy.vectorEffect = "none"
            copy.overflow = "visible"
            return copy
        }
    }

    static let svgNamedColors: [String: String] = {
        var table: [String: String] = [:]
        let packed = """
            aliceblue:f0f8ff antiquewhite:faebd7 aqua:00ffff aquamarine:7fffd4 azure:f0ffff beige:f5f5dc \
            bisque:ffe4c4 black:000000 blanchedalmond:ffebcd blue:0000ff blueviolet:8a2be2 brown:a52a2a \
            burlywood:deb887 cadetblue:5f9ea0 chartreuse:7fff00 chocolate:d2691e coral:ff7f50 cornflowerblue:6495ed \
            cornsilk:fff8dc crimson:dc143c cyan:00ffff darkblue:00008b darkcyan:008b8b darkgoldenrod:b8860b \
            darkgray:a9a9a9 darkgreen:006400 darkgrey:a9a9a9 darkkhaki:bdb76b darkmagenta:8b008b \
            darkolivegreen:556b2f darkorange:ff8c00 darkorchid:9932cc darkred:8b0000 darksalmon:e9967a \
            darkseagreen:8fbc8f darkslateblue:483d8b darkslategray:2f4f4f darkslategrey:2f4f4f darkturquoise:00ced1 \
            darkviolet:9400d3 deeppink:ff1493 deepskyblue:00bfff dimgray:696969 dimgrey:696969 dodgerblue:1e90ff \
            firebrick:b22222 floralwhite:fffaf0 forestgreen:228b22 fuchsia:ff00ff gainsboro:dcdcdc ghostwhite:f8f8ff \
            gold:ffd700 goldenrod:daa520 gray:808080 green:008000 greenyellow:adff2f grey:808080 honeydew:f0fff0 \
            hotpink:ff69b4 indianred:cd5c5c indigo:4b0082 ivory:fffff0 khaki:f0e68c lavender:e6e6fa \
            lavenderblush:fff0f5 lawngreen:7cfc00 lemonchiffon:fffacd lightblue:add8e6 lightcoral:f08080 \
            lightcyan:e0ffff lightgoldenrodyellow:fafad2 lightgray:d3d3d3 lightgreen:90ee90 lightgrey:d3d3d3 \
            lightpink:ffb6c1 lightsalmon:ffa07a lightseagreen:20b2aa lightskyblue:87cefa lightslategray:778899 \
            lightslategrey:778899 lightsteelblue:b0c4de lightyellow:ffffe0 lime:00ff00 limegreen:32cd32 linen:faf0e6 \
            magenta:ff00ff maroon:800000 mediumaquamarine:66cdaa mediumblue:0000cd mediumorchid:ba55d3 \
            mediumpurple:9370db mediumseagreen:3cb371 mediumslateblue:7b68ee mediumspringgreen:00fa9a \
            mediumturquoise:48d1cc mediumvioletred:c71585 midnightblue:191970 mintcream:f5fffa mistyrose:ffe4e1 \
            moccasin:ffe4b5 navajowhite:ffdead navy:000080 oldlace:fdf5e6 olive:808000 olivedrab:6b8e23 \
            orange:ffa500 orangered:ff4500 orchid:da70d6 palegoldenrod:eee8aa palegreen:98fb98 paleturquoise:afeeee \
            palevioletred:db7093 papayawhip:ffefd5 peachpuff:ffdab9 peru:cd853f pink:ffc0cb plum:dda0dd \
            powderblue:b0e0e6 purple:800080 rebeccapurple:663399 red:ff0000 rosybrown:bc8f8f royalblue:4169e1 \
            saddlebrown:8b4513 salmon:fa8072 sandybrown:f4a460 seagreen:2e8b57 seashell:fff5ee sienna:a0522d \
            silver:c0c0c0 skyblue:87ceeb slateblue:6a5acd slategray:708090 slategrey:708090 snow:fffafa \
            springgreen:00ff7f steelblue:4682b4 tan:d2b48c teal:008080 thistle:d8bfd8 tomato:ff6347 turquoise:40e0d0 \
            violet:ee82ee wheat:f5deb3 white:ffffff whitesmoke:f5f5f5 yellow:ffff00 yellowgreen:9acd32
            """
        for pair in packed.split(whereSeparator: { $0.isWhitespace }) {
            let parts = pair.split(separator: ":")
            if parts.count == 2 { table[String(parts[0])] = String(parts[1]) }
        }
        return table
    }()

    /// The engine's `_parse_color`: none, currentColor, transparent, a named
    /// or hex color, or rgb()/rgba(). Anything else is refused.
    private static func svgParseColor(_ value: String, current: SVGColor) throws -> SVGColor? {
        var text = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if text == "none" { return nil }
        if text == "currentcolor" { return current }
        if text == "transparent" { return SVGColor(red: 0, green: 0, blue: 0, alpha: 0) }
        if let hex = svgNamedColors[text] { text = "#" + hex }
        if text.hasPrefix("#") {
            let digits = String(text.dropFirst())
            func byte(_ pair: Substring) -> Int { Int(pair, radix: 16) ?? 0 }
            if [3, 4].contains(digits.count), digits.allSatisfy({ $0.isHexDigit }) {
                let parts = digits.map { Int(String(repeating: String($0), count: 2), radix: 16) ?? 0 }
                let alpha = parts.count == 4 ? Double(parts[3]) / 255 : 1
                return SVGColor(red: parts[0], green: parts[1], blue: parts[2], alpha: alpha)
            }
            if [6, 8].contains(digits.count), digits.allSatisfy({ $0.isHexDigit }) {
                var pairs: [Int] = []
                var pairIndex = digits.startIndex
                while pairIndex < digits.endIndex {
                    let nextIndex = digits.index(pairIndex, offsetBy: 2)
                    pairs.append(byte(digits[pairIndex ..< nextIndex]))
                    pairIndex = nextIndex
                }
                let alpha = pairs.count == 4 ? Double(pairs[3]) / 255 : 1
                return SVGColor(red: pairs[0], green: pairs[1], blue: pairs[2], alpha: alpha)
            }
            throw svgFail("invalid_svg", "SVG color has invalid hexadecimal syntax.")
        }
        guard let open = text.firstIndex(of: "("), text.hasSuffix(")") else {
            throw svgFail("invalid_svg", "SVG color is not a supported named, hex, rgb, or rgba color.")
        }
        let function = String(text[..<open])
        guard function == "rgb" || function == "rgba" else {
            throw svgFail("invalid_svg", "SVG color is not a supported named, hex, rgb, or rgba color.")
        }
        let body = String(text[text.index(after: open) ..< text.index(before: text.endIndex)]).trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        var alphaText: String?
        var parts: [String]
        if body.contains(",") {
            if body.contains("/") {
                throw svgFail("invalid_svg", "comma-form SVG colors cannot use slash alpha.")
            }
            parts = body.split(separator: ",", omittingEmptySubsequences: false).map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            if parts.count == 4 { alphaText = parts.removeLast() }
            guard parts.count == 3 else {
                throw svgFail("invalid_svg", "SVG rgb color needs three channels.")
            }
        } else {
            let slashParts = body.split(separator: "/", omittingEmptySubsequences: false)
            guard slashParts.count == 1 || slashParts.count == 2 else {
                throw svgFail("invalid_svg", "SVG rgb color has invalid alpha syntax.")
            }
            parts = slashParts[0].split(separator: " ").map(String.init)
            if slashParts.count == 2 { alphaText = slashParts[1].trimmingCharacters(in: .whitespaces) }
            guard parts.count == 3 else {
                throw svgFail("invalid_svg", "SVG rgb color needs three channels.")
            }
        }
        func channel(_ raw: String) throws -> Int {
            if raw.hasSuffix("%") {
                let amount = try svgUnitNumber(String(raw.dropLast()), default: 0, what: "RGB percentage")
                guard (0 ... 100).contains(amount) else {
                    throw svgFail("invalid_svg", "RGB percentage must be between 0 and 100.")
                }
                return Int((amount * 2.55).rounded())
            }
            let amount = try svgUnitNumber(raw, default: 0, what: "RGB channel")
            guard (0 ... 255).contains(amount) else {
                throw svgFail("invalid_svg", "RGB channel must be between 0 and 255.")
            }
            return Int(amount.rounded())
        }
        var alpha = 1.0
        if let alphaText {
            if alphaText.hasSuffix("%") {
                alpha = try svgUnitNumber(String(alphaText.dropLast()), default: 0, what: "alpha") / 100
            } else {
                alpha = try svgUnitNumber(alphaText, default: 0, what: "alpha")
            }
            guard (0 ... 1).contains(alpha) else {
                throw svgFail("invalid_svg", "alpha must be between 0 and 1.")
            }
        }
        let rgb = try parts.map(channel)
        return SVGColor(red: rgb[0], green: rgb[1], blue: rgb[2], alpha: alpha)
    }

    static let svgNamespace = "http://www.w3.org/2000/svg"
    static let svgContainers: Set<String> = ["svg", "g", "a", "defs", "symbol", "use"]
    static let svgGeometryTags: Set<String> = ["path", "rect", "circle", "ellipse", "line", "polyline", "polygon"]
    static let svgNonRendering: Set<String> = [
        "title", "desc", "metadata", "linearGradient", "radialGradient", "stop", "clipPath", "mask", "pattern",
        "marker",
    ]
    static let svgUnsafeTags: Set<String> = [
        "script", "style", "foreignObject", "iframe", "object", "embed", "audio", "video", "canvas", "animate",
        "animateMotion", "animateTransform", "set",
    ]
    static let svgStyleProperties: Set<String> = [
        "fill", "stroke", "color", "stroke-width", "opacity", "fill-opacity", "stroke-opacity", "fill-rule",
        "visibility", "display", "stroke-linecap", "stroke-linejoin", "stroke-miterlimit", "stroke-dasharray",
        "stroke-dashoffset", "vector-effect", "overflow",
    ]
    static let svgVisualModifiers: Set<String> = [
        "clip-path", "mask", "filter", "marker", "marker-start", "marker-mid", "marker-end", "paint-order",
        "mix-blend-mode", "isolation", "transform-origin", "transform-box",
    ]
    static let svgIgnoredStyleProperties: Set<String> = [
        "enable-background", "color-interpolation", "color-interpolation-filters", "color-rendering",
        "image-rendering", "shape-rendering", "text-rendering",
    ]

    struct SVGRect: Equatable {
        var x1: Double, y1: Double, x2: Double, y2: Double
    }

    struct SVGSubpath {
        var points: [(Double, Double)]
        var closed: Bool = false
    }

    /// The engine's `_clean_float`: zero below 5e-10, else rounded to 9 places.
    static func svgClean(_ value: Double) -> Double {
        if abs(value) < 0.0000000005 { return 0 }
        return (value * 1_000_000_000).rounded() / 1_000_000_000
    }

    /// A cleaned number as JSON carries it: an integer when whole.
    static func svgCleanNumber(_ value: Double) -> Any {
        let cleaned = svgClean(value)
        if cleaned == cleaned.rounded(), abs(cleaned) <= 9_007_199_254_740_992 { return Int(cleaned) }
        return cleaned
    }

    static func svgCanonicalData(_ value: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])) ?? Data()
    }

    static func svgSHA256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Analyzes SVG text into normalized strokes (painted widths, as the
    /// engine's plan carries them) and its receipt. Throws the engine's codes.
    static func analyzeSVG(_ svg: String) throws -> (strokes: [DrawingStroke], analysis: SVGAnalysis) {
        let bytes = Data(svg.utf8)
        guard bytes.count <= maxSVGBytes else {
            throw svgFail(
                "svg_complexity_limit",
                "SVG exceeds the UTF-8 input byte limit (used \(bytes.count), maximum \(maxSVGBytes))."
            )
        }
        if bytes.contains(0) {
            throw svgFail("unsafe_svg", "SVG input contains a NUL byte.")
        }
        if Self.svgDTDRegex.firstMatch(in: svg, range: NSRange(svg.startIndex ..< svg.endIndex, in: svg)) != nil {
            throw svgFail("unsafe_svg", "SVG DTD and entity declarations are not allowed.")
        }
        var stripped = svg
        if let match = Self.svgXMLDeclRegex.firstMatch(
            in: stripped,
            range: NSRange(stripped.startIndex ..< stripped.endIndex, in: stripped)
        ),
            let range = Range(match.range, in: stripped)
        {
            stripped.removeSubrange(range)
        }
        if Self.svgPIRegex.firstMatch(
            in: stripped,
            range: NSRange(stripped.startIndex ..< stripped.endIndex, in: stripped)
        ) != nil {
            throw svgFail("unsafe_svg", "SVG processing instructions are not allowed.")
        }
        let builder = SVGTreeBuilder()
        let parser = XMLParser(data: bytes)
        parser.delegate = builder
        parser.shouldProcessNamespaces = true
        guard parser.parse(), !builder.failed, let root = builder.root else {
            var message = "SVG is not well-formed XML."
            if !builder.detail.isEmpty { message += " (\(builder.detail))" }
            throw svgFail("invalid_svg", message)
        }
        let analyzer = SVGAnalyzer(sourceBytes: bytes)
        return try analyzer.analyze(root)
    }

    /// The bounded SVG analyzer: indexes and validates the document, renders
    /// the supported geometry to strokes, and digests the receipt.
    final class SVGAnalyzer {
        var ids: [String: SVGElement] = [:]
        var losses: Set<String> = []
        var issues: [SVGAnalysis.SVGIssue] = []
        var issueTotal = 0
        var strokes: [DrawingStroke] = []
        var sourceElements = 0
        var expandedElements = 0
        var referenceExpansions = 0
        var geometrySegments = 0
        var pathCommands = 0
        var pointTotal = 0
        var scanWork = 0
        var dashWork = 0
        var expandedAttributeCharacters = 0
        static let maxExpandedAttributeCharacters = 32 * 1_048_576
        let source: Data

        init(sourceBytes: Data) { source = sourceBytes }

        func fail(_ code: String, _ message: String) -> NotesPrivate.Failure {
            NotesPrivate.Failure(code: code, message: message)
        }

        func analyze(_ root: SVGElement) throws -> (strokes: [DrawingStroke], analysis: SVGAnalysis) {
            try indexAndValidate(root)
            try validateReferences(root)
            lastRoot = root
            try render(
                root,
                parentStyle: SVGStyle(),
                parentMatrix: .identity,
                parentOpacity: 1,
                direct: true,
                referenceStack: [],
                depth: 0,
                clipRect: nil,
                viewportSize: nil
            )
            try validateNativeBounds()
            let drawing: [String: Any] = [
                "strokes": strokes.map { stroke in
                    var object = stroke.bridgeObject()
                    // The canonical drawing carries cleaned numbers, so the
                    // digest does not turn on float formatting.
                    object["width"] = svgCleanNumber(stroke.width)
                    if let opacity = stroke.opacity { object["opacity"] = svgCleanNumber(opacity) }
                    object["points"] = stroke.points.map { point -> [String: Any] in
                        var entry: [String: Any] = ["x": svgCleanNumber(point.x), "y": svgCleanNumber(point.y)]
                        if let width = point.width { entry["width"] = svgCleanNumber(width) }
                        if let opacity = point.opacity { entry["opacity"] = svgCleanNumber(opacity) }
                        return entry
                    }
                    return object
                },
                "shapes": [Any](),
            ]
            let normalized = svgCanonicalData(drawing)
            guard normalized.count <= 8 * 1_048_576 else {
                throw fail(
                    "svg_complexity_limit",
                    "normalized drawing exceeds the byte limit (used \(normalized.count), maximum \(8 * 1_048_576))."
                )
            }
            let orderedLosses = ["paint-approximation", "geometry-approximation", "drop-content"].filter {
                losses.contains($0)
            }
            let classification =
                losses.contains("drop-content") || strokes.isEmpty
                ? "unsupported" : orderedLosses.isEmpty ? "safe" : "lossy"
            let importable = !strokes.isEmpty
            func count(_ used: Int, _ limit: Int) -> [String: Any] { ["used": used, "max": limit] }
            let analysisWithoutDigest: [String: Any] = [
                "schemaVersion": 1,
                "classification": classification,
                "source": ["bytes": source.count, "sha256": svgSHA256Hex(source)],
                "counts": [
                    "inputBytes": count(source.count, maxSVGBytes),
                    "normalizedBytes": count(normalized.count, 8 * 1_048_576),
                    "strokes": count(strokes.count, maxDrawingStrokes),
                    "points": count(pointTotal, maxDrawingPoints),
                    "elements": count(sourceElements, 16_384),
                    "issues": count(issueTotal, 128),
                ],
                "limits": [
                    "inputBytes": maxSVGBytes,
                    "normalizedBytes": 8 * 1_048_576,
                    "strokes": maxDrawingStrokes,
                    "points": maxDrawingPoints,
                    "elements": 16_384,
                    "coordinateMagnitude": 1_000_000,
                ],
                "requiredLosses": orderedLosses,
                "issues": issues.map(\.object),
                "issuesTruncated": issueTotal > issues.count,
                "canonicalNormalizedBytes": normalized.count,
                "importable": importable,
                "defaultWriteAllowed": importable && classification == "safe",
            ]
            let digestData = svgCanonicalData(["analysis": analysisWithoutDigest, "drawing": drawing])
            let digest = "sha256:" + svgSHA256Hex(digestData)
            let analysis = SVGAnalysis(
                digest: digest,
                requiredLosses: orderedLosses,
                classification: classification,
                importable: importable,
                defaultWriteAllowed: importable && classification == "safe",
                canonicalNormalizedBytes: normalized.count,
                acceptedLosses: [],
                issues: issues,
                sourceBytes: source.count,
                sourceSHA256: svgSHA256Hex(source),
                strokeCount: strokes.count,
                pointCount: pointTotal,
                elementCount: sourceElements,
                issueTotal: issueTotal
            )
            return (strokes, analysis)
        }

        func issue(_ code: String, _ classification: String, _ element: SVGElement, _ message: String) {
            issueTotal += 1
            if issues.count < 128 {
                issues.append(
                    SVGAnalysis.SVGIssue(
                        code: code,
                        classification: classification,
                        location: String(element.location.prefix(240)),
                        message: String(message.prefix(256))
                    )
                )
            }
        }

        func approximation(_ element: SVGElement, _ message: String) {
            losses.insert("paint-approximation")
            issue("paint-approximation", "lossy", element, message)
        }

        func geometryApproximation(_ element: SVGElement, _ message: String) {
            losses.insert("geometry-approximation")
            issue("geometry-approximation", "lossy", element, message)
        }

        func drop(_ element: SVGElement, _ message: String) {
            losses.insert("drop-content")
            issue("drop-content", "unsupported", element, message)
        }

        /// The use target, from href or the older xlink:href, refusing two
        /// that disagree.
        func href(_ element: SVGElement) throws -> String {
            let modern = element.attributes["href"]?.trimmingCharacters(in: .whitespacesAndNewlines)
            let legacy = element.attributes["xlink:href"]?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let modern, let legacy, !modern.isEmpty, !legacy.isEmpty, modern != legacy {
                throw fail(
                    "svg_reference_error",
                    "use has conflicting href and xlink:href attributes (at \(element.location))."
                )
            }
            let href = [modern, legacy].compactMap { $0 }.first { !$0.isEmpty } ?? ""
            guard href.hasPrefix("#"), href.count > 1, href.filter({ $0 == "#" }).count == 1 else {
                throw fail(
                    "svg_reference_error",
                    "use references must be local #id fragments (at \(element.location))."
                )
            }
            return String(href.dropFirst())
        }

        func indexAndValidate(_ root: SVGElement) throws {
            guard root.localName == "svg", root.namespaceURI == nil || root.namespaceURI == svgNamespace else {
                throw fail("invalid_svg", "document root must be one SVG svg element.")
            }
            var stack: [(SVGElement, Int)] = [(root, 0)]
            while let (element, depth) = stack.popLast() {
                guard depth <= 64 else {
                    throw fail("svg_complexity_limit", "SVG nesting exceeds the traversal depth limit.")
                }
                sourceElements += 1
                guard sourceElements <= 16_384 else {
                    throw fail("svg_complexity_limit", "SVG exceeds the source element limit.")
                }
                let tag = element.localName
                if svgUnsafeTags.contains(tag) || tag.hasPrefix("animate") {
                    throw fail("unsafe_svg", "active SVG element \(tag) is not allowed (at \(element.location)).")
                }
                for (name, value) in element.attributes {
                    // The parser keeps a namespace prefix on attribute names
                    // (xlink:href), so the checks compare the local name.
                    let loweredName = (name.split(separator: ":").last.map(String.init) ?? name).lowercased()
                    if loweredName.hasPrefix("on") {
                        throw fail(
                            "unsafe_svg",
                            "SVG event-handler attributes are not allowed (at \(element.location))."
                        )
                    }
                    if loweredName == "href" || loweredName == "src" {
                        let lowered = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        if lowered.hasPrefix("javascript:") || lowered.hasPrefix("data:")
                            || lowered.hasPrefix("file:") || lowered.hasPrefix("blob:")
                        {
                            throw fail(
                                "unsafe_svg",
                                "SVG active or embedded URLs are not allowed (at \(element.location))."
                            )
                        }
                    }
                }
                if let rawID = element.attributes["id"] {
                    let identifier = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !identifier.isEmpty, identifier.count <= 256 else {
                        throw fail("svg_reference_error", "SVG id is empty or too long (at \(element.location)).")
                    }
                    guard ids[identifier] == nil else {
                        throw fail("svg_reference_error", "SVG contains a duplicate id \"\(identifier)\".")
                    }
                    ids[identifier] = element
                }
                for child in element.children.reversed() { stack.append((child, depth + 1)) }
            }
        }

        func subtreeUses(_ element: SVGElement) -> [SVGElement] {
            var result: [SVGElement] = []
            var stack = [element]
            while let current = stack.popLast() {
                if current.localName == "use" { result.append(current) }
                stack.append(contentsOf: current.children.reversed())
            }
            return result
        }

        func validateReferences(_ root: SVGElement) throws {
            var graph: [String: [String]] = [:]
            for (identifier, element) in ids {
                var targets: [String] = []
                for use in subtreeUses(element) {
                    let target = try href(use)
                    guard ids[target] != nil else {
                        throw fail("svg_reference_error", "use references a missing id \"\(target)\".")
                    }
                    targets.append(target)
                }
                graph[identifier] = targets
            }
            var uses = 0
            var stack = [root]
            while let current = stack.popLast() {
                if current.localName == "use" {
                    uses += 1
                    let target = try href(current)
                    guard ids[target] != nil else {
                        throw fail("svg_reference_error", "use references a missing id \"\(target)\".")
                    }
                }
                stack.append(contentsOf: current.children)
            }
            guard uses <= 8_192 else {
                throw fail("svg_complexity_limit", "SVG contains too many use references.")
            }
            var visiting: Set<String> = []
            var visited: Set<String> = []
            func visit(_ identifier: String, _ depth: Int) throws {
                guard depth <= 32 else {
                    throw fail("svg_complexity_limit", "SVG reference depth exceeds the limit.")
                }
                if visiting.contains(identifier) {
                    throw fail("svg_reference_cycle", "SVG use references contain a cycle (\"\(identifier)\").")
                }
                if visited.contains(identifier) { return }
                visiting.insert(identifier)
                for target in graph[identifier] ?? [] { try visit(target, depth + 1) }
                visiting.remove(identifier)
                visited.insert(identifier)
            }
            for identifier in graph.keys.sorted() { try visit(identifier, 0) }
        }

        // MARK: Styles

        func style(_ element: SVGElement, parent: SVGStyle) throws -> (SVGStyle, Set<String>) {
            var style = parent.copied()
            var declarations: [String: String] = [:]
            var important: Set<String> = []
            var unsupported: Set<String> = []
            for key in svgStyleProperties.union(svgVisualModifiers) {
                if let value = element.attributes[key] {
                    declarations[key] = value.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
            if let inline = element.attributes["style"] {
                guard inline.count <= 65_536 else {
                    throw fail("svg_complexity_limit", "inline SVG style exceeds the size limit.")
                }
                for item in inline.split(separator: ";", omittingEmptySubsequences: false) {
                    let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.isEmpty { continue }
                    guard let colon = trimmed.firstIndex(of: ":") else {
                        throw fail("invalid_svg", "inline SVG style declaration is malformed (at \(element.location)).")
                    }
                    let name = trimmed[..<colon].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    var value = trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
                    let loweredValue = value.lowercased()
                    let isImportant = loweredValue.hasSuffix("!important")
                    if isImportant {
                        value = String(value.dropLast("!important".count)).trimmingCharacters(
                            in: .whitespacesAndNewlines
                        )
                    }
                    if svgStyleProperties.contains(name) || svgVisualModifiers.contains(name) {
                        if !important.contains(name) || isImportant {
                            declarations[name] = value
                            if isImportant { important.insert(name) }
                        }
                    } else if svgIgnoredStyleProperties.contains(name) || name.hasPrefix("-inkscape-") {
                        continue
                    } else {
                        unsupported.insert(name)
                    }
                }
            }
            for name in svgVisualModifiers {
                let value = (declarations[name] ?? "").lowercased()
                if !["", "none", "normal"].contains(value) { unsupported.insert(name) }
            }
            func inherited(_ name: String) -> String? {
                guard let value = declarations[name] else { return nil }
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.lowercased() == "inherit" ? nil : trimmed
            }
            if let colorValue = inherited("color") {
                guard let parsed = try svgParseColor(colorValue, current: style.color) else {
                    throw fail("invalid_svg", "color cannot be none (at \(element.location)).")
                }
                style.color = parsed
            }
            if let fillValue = inherited("fill") {
                if fillValue.lowercased().hasPrefix("url(") {
                    unsupported.insert("fill")
                } else if fillValue.lowercased() == "currentcolor" {
                    style.fill = .currentColor
                } else {
                    style.fill = try svgParseColor(fillValue, current: style.color).map(SVGPaint.color)
                }
            }
            if let strokeValue = inherited("stroke") {
                if strokeValue.lowercased().hasPrefix("url(") {
                    unsupported.insert("stroke")
                } else if strokeValue.lowercased() == "currentcolor" {
                    style.stroke = .currentColor
                } else {
                    style.stroke = try svgParseColor(strokeValue, current: style.color).map(SVGPaint.color)
                }
            }
            if let widthValue = inherited("stroke-width") {
                style.strokeWidth = try svgNumber(widthValue, what: "stroke-width")
                guard style.strokeWidth >= 0, style.strokeWidth <= 8_192 else {
                    throw fail("invalid_svg", "stroke-width is outside the supported range (at \(element.location)).")
                }
            }
            style.fillOpacity = try svgOpacity(
                inherited("fill-opacity") ?? String(style.fillOpacity),
                default: style.fillOpacity,
                what: "fill-opacity"
            )
            style.strokeOpacity = try svgOpacity(
                inherited("stroke-opacity") ?? String(style.strokeOpacity),
                default: style.strokeOpacity,
                what: "stroke-opacity"
            )
            style.opacity = try svgOpacity(declarations["opacity"] ?? "1", default: 1, what: "opacity")
            style.fillRule = (inherited("fill-rule") ?? style.fillRule).lowercased()
            guard style.fillRule == "nonzero" || style.fillRule == "evenodd" else {
                throw fail("invalid_svg", "fill-rule must be nonzero or evenodd (at \(element.location)).")
            }
            style.visibility = (inherited("visibility") ?? style.visibility).lowercased()
            guard ["visible", "hidden", "collapse"].contains(style.visibility) else {
                throw fail("invalid_svg", "visibility must be visible, hidden, or collapse (at \(element.location)).")
            }
            style.display = (declarations["display"] ?? "inline").lowercased()
            style.linecap = (inherited("stroke-linecap") ?? style.linecap).lowercased()
            guard ["butt", "round", "square"].contains(style.linecap) else {
                throw fail("invalid_svg", "stroke-linecap is invalid (at \(element.location)).")
            }
            style.linejoin = (inherited("stroke-linejoin") ?? style.linejoin).lowercased()
            guard ["miter", "miter-clip", "round", "bevel", "arcs"].contains(style.linejoin) else {
                throw fail("invalid_svg", "stroke-linejoin is invalid (at \(element.location)).")
            }
            style.miterlimit = try svgUnitNumber(
                inherited("stroke-miterlimit"),
                default: style.miterlimit,
                what: "stroke-miterlimit"
            )
            guard style.miterlimit >= 1 else {
                throw fail("invalid_svg", "stroke-miterlimit must be at least 1 (at \(element.location)).")
            }
            if let dash = inherited("stroke-dasharray") {
                style.dasharray = try svgParseDashArray(dash)
            }
            if let offset = inherited("stroke-dashoffset") {
                style.dashoffset = try svgNumber(offset, what: "stroke-dashoffset")
            }
            if let vectorValue = declarations["vector-effect"] {
                let lowered = vectorValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                style.vectorEffect = lowered == "inherit" ? parent.vectorEffect : lowered
            } else {
                style.vectorEffect = "none"
            }
            if style.vectorEffect != "none" && style.vectorEffect != "non-scaling-stroke" {
                unsupported.insert("vector-effect")
            }
            let defaultOverflow = (element.localName == "svg" || element.localName == "symbol") ? "hidden" : "visible"
            style.overflow = (declarations["overflow"] ?? defaultOverflow).lowercased()
            if !["visible", "hidden", "clip", "scroll", "auto"].contains(style.overflow) {
                unsupported.insert("overflow")
            }
            return (style, unsupported)
        }

        func svgParseDashArray(_ value: String) throws -> [Double]? {
            if value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "none" { return nil }
            var numbers = try svgNumberList(value, what: "stroke-dasharray", maxValues: 1_024)
            guard !numbers.isEmpty, !numbers.contains(where: { $0 < 0 }), numbers.reduce(0, +) > 0 else {
                throw fail("invalid_svg", "stroke-dasharray requires non-negative lengths with a positive sum.")
            }
            if numbers.count % 2 == 1 { numbers += numbers }
            return numbers
        }

        // MARK: Rendering

        func mappedAxisAlignedRect(_ matrix: SVGMatrix, _ x: Double, _ y: Double, _ width: Double, _ height: Double)
            throws -> SVGRect?
        {
            let axisAligned =
                (abs(matrix.b) <= 1e-9 && abs(matrix.c) <= 1e-9) || (abs(matrix.a) <= 1e-9 && abs(matrix.d) <= 1e-9)
            guard axisAligned else { return nil }
            let corners = try [
                matrix.point(x, y), matrix.point(x + width, y), matrix.point(x, y + height),
                matrix.point(x + width, y + height),
            ]
            return SVGRect(
                x1: corners.map { $0.0 }.min() ?? 0,
                y1: corners.map { $0.1 }.min() ?? 0,
                x2: corners.map { $0.0 }.max() ?? 0,
                y2: corners.map { $0.1 }.max() ?? 0
            )
        }

        func intersectRect(_ clip: SVGRect?, _ rect: SVGRect) -> SVGRect {
            guard let clip else { return rect }
            let x1 = max(clip.x1, rect.x1), y1 = max(clip.y1, rect.y1)
            let x2 = min(clip.x2, rect.x2), y2 = min(clip.y2, rect.y2)
            if x2 <= x1 || y2 <= y1 { return SVGRect(x1: x1, y1: y1, x2: x1, y2: y1) }
            return SVGRect(x1: x1, y1: y1, x2: x2, y2: y2)
        }

        func render(
            _ element: SVGElement,
            parentStyle: SVGStyle,
            parentMatrix: SVGMatrix,
            parentOpacity: Double,
            direct: Bool,
            referenceStack: [String],
            depth: Int,
            clipRect: SVGRect?,
            viewportOverride: (Double, Double)? = nil,
            viewportSize: (Double, Double)? = nil
        ) throws {
            guard depth <= 64 else {
                throw fail("svg_complexity_limit", "expanded SVG nesting exceeds the traversal depth limit.")
            }
            expandedElements += 1
            guard expandedElements <= 16_384 else {
                throw fail("svg_complexity_limit", "expanded SVG exceeds the element limit.")
            }
            // Every visit re-parses the element's attributes, so text reused
            // through use counts once per expansion.
            expandedAttributeCharacters += element.attributes.reduce(0) {
                $0 + $1.key.utf16.count + $1.value.utf16.count
            }
            guard expandedAttributeCharacters <= Self.maxExpandedAttributeCharacters else {
                throw fail(
                    "svg_complexity_limit",
                    "expanded SVG attributes exceed the parsing limit (used \(expandedAttributeCharacters), maximum \(Self.maxExpandedAttributeCharacters))."
                )
            }
            let tag = element.localName
            let (style, unsupported) = try style(element, parent: parentStyle)
            let opacity = parentOpacity * style.opacity
            if style.display == "none" || opacity <= 0 { return }
            if element.namespaceURI != nil && element.namespaceURI != svgNamespace {
                drop(element, "foreign element \(tag) cannot be rendered")
                return
            }
            if !unsupported.isEmpty {
                drop(element, "unsupported visual properties: \(unsupported.sorted().joined(separator: ", "))")
                return
            }
            if tag == "defs" || (direct && tag == "symbol") { return }
            if (svgContainers.contains(tag) || svgGeometryTags.contains(tag)), style.opacity != 1,
                svgContainers.contains(tag) || style.visibility == "visible"
            {
                approximation(element, "element opacity is applied to individual editable strokes")
            }
            var matrix = try parentMatrix.multiplied(by: svgParseTransform(element.attributes["transform"]))

            if tag == "use" {
                referenceExpansions += 1
                guard referenceExpansions <= 8_192 else {
                    throw fail("svg_complexity_limit", "SVG exceeds the use expansion limit.")
                }
                let identifier = try href(element)
                guard !referenceStack.contains(identifier) else {
                    throw fail("svg_reference_cycle", "SVG use references contain a cycle (\"\(identifier)\").")
                }
                let useX = try svgNumber(element.attributes["x"], default: 0, what: "use x")
                let useY = try svgNumber(element.attributes["y"], default: 0, what: "use y")
                var useMatrix = try matrix.multiplied(by: SVGMatrix(a: 1, b: 0, c: 0, d: 1, e: useX, f: useY))
                guard let target = ids[identifier] else {
                    throw fail("svg_reference_error", "use references a missing id \"\(identifier)\".")
                }
                var targetClip = clipRect
                var targetViewportOverride: (Double, Double)?
                var targetParentViewport = viewportSize
                let targetTag = target.localName
                if targetTag == "symbol" {
                    let (targetStyle, _) = try self.style(target, parent: style)
                    let viewBox = try svgParseViewBox(target.attributes["viewBox"])
                    let parentWidth = viewportSize?.0 ?? 300
                    let parentHeight = viewportSize?.1 ?? 150
                    let automaticWidth = try svgViewportLength(
                        target.attributes["width"],
                        what: "symbol width",
                        automatic: parentWidth
                    )
                    let automaticHeight = try svgViewportLength(
                        target.attributes["height"],
                        what: "symbol height",
                        automatic: parentHeight
                    )
                    let width = try svgViewportLength(
                        element.attributes["width"],
                        what: "use width",
                        automatic: automaticWidth
                    )
                    let height = try svgViewportLength(
                        element.attributes["height"],
                        what: "use height",
                        automatic: automaticHeight
                    )
                    if width <= 0 || height <= 0 { return }
                    if let viewBox, viewBox.2 == 0 || viewBox.3 == 0 { return }
                    if targetStyle.overflow != "visible" {
                        if let symbolRect = try mappedAxisAlignedRect(useMatrix, 0, 0, width, height) {
                            targetClip = intersectRect(targetClip, symbolRect)
                        } else {
                            geometryApproximation(
                                element,
                                "transformed symbol viewport clipping cannot be represented exactly"
                            )
                        }
                    }
                    useMatrix = try useMatrix.multiplied(
                        by: svgViewBoxMatrix(
                            viewBox: viewBox,
                            width: width,
                            height: height,
                            preserve: target.attributes["preserveAspectRatio"]
                        )
                    )
                    targetParentViewport = viewBox.map { ($0.2, $0.3) } ?? (width, height)
                } else if targetTag == "svg", element.attributes["width"] != nil || element.attributes["height"] != nil
                {
                    let targetDefaultWidth = try svgViewportLength(
                        target.attributes["width"],
                        what: "referenced svg width",
                        automatic: viewportSize?.0 ?? 300
                    )
                    let targetDefaultHeight = try svgViewportLength(
                        target.attributes["height"],
                        what: "referenced svg height",
                        automatic: viewportSize?.1 ?? 150
                    )
                    targetViewportOverride = (
                        try svgViewportLength(
                            element.attributes["width"],
                            what: "use width",
                            automatic: targetDefaultWidth
                        ),
                        try svgViewportLength(
                            element.attributes["height"],
                            what: "use height",
                            automatic: targetDefaultHeight
                        )
                    )
                    if let override = targetViewportOverride, override.0 <= 0 || override.1 <= 0 { return }
                }
                try render(
                    target,
                    parentStyle: style,
                    parentMatrix: useMatrix,
                    parentOpacity: opacity,
                    direct: false,
                    referenceStack: referenceStack + [identifier],
                    depth: depth + 1,
                    clipRect: targetClip,
                    viewportOverride: targetViewportOverride,
                    viewportSize: targetParentViewport
                )
                return
            }

            if tag == "svg" || tag == "symbol" {
                var childClip = clipRect
                var childViewportSize = viewportSize
                if tag == "svg" {
                    let viewBox = try svgParseViewBox(element.attributes["viewBox"])
                    let width: Double, height: Double
                    if viewportOverride == nil, element === lastRoot {
                        (width, height) = try svgRootViewportSize(element, viewBox: viewBox)
                    } else if let viewportOverride {
                        width = viewportOverride.0
                        height = viewportOverride.1
                    } else {
                        width = try svgViewportLength(
                            element.attributes["width"],
                            what: "svg width",
                            automatic: viewportSize?.0 ?? 300
                        )
                        height = try svgViewportLength(
                            element.attributes["height"],
                            what: "svg height",
                            automatic: viewportSize?.1 ?? 150
                        )
                    }
                    guard width > 0, height > 0 else {
                        throw fail("invalid_svg", "SVG viewport dimensions must be positive (at \(element.location)).")
                    }
                    if let viewBox, viewBox.2 == 0 || viewBox.3 == 0 { return }
                    let isRoot = element === lastRoot
                    let x = isRoot ? 0 : try svgNumber(element.attributes["x"], default: 0, what: "svg x")
                    let y = isRoot ? 0 : try svgNumber(element.attributes["y"], default: 0, what: "svg y")
                    if style.overflow != "visible" {
                        if let viewportRect = try mappedAxisAlignedRect(matrix, x, y, width, height) {
                            childClip = intersectRect(childClip, viewportRect)
                        } else {
                            geometryApproximation(
                                element,
                                "transformed SVG viewport clipping cannot be represented exactly"
                            )
                        }
                        if style.overflow == "scroll" || style.overflow == "auto" {
                            geometryApproximation(
                                element,
                                "scrollable SVG overflow is normalized to static viewport clipping"
                            )
                        }
                    }
                    let viewport = try SVGMatrix(a: 1, b: 0, c: 0, d: 1, e: x, f: y)
                        .multiplied(
                            by: svgViewBoxMatrix(
                                viewBox: viewBox,
                                width: width,
                                height: height,
                                preserve: element.attributes["preserveAspectRatio"]
                            )
                        )
                    matrix = try matrix.multiplied(by: viewport)
                    childViewportSize = viewBox.map { ($0.2, $0.3) } ?? (width, height)
                }
                for child in element.children {
                    try render(
                        child,
                        parentStyle: style,
                        parentMatrix: matrix,
                        parentOpacity: opacity,
                        direct: true,
                        referenceStack: referenceStack,
                        depth: depth + 1,
                        clipRect: childClip,
                        viewportSize: childViewportSize
                    )
                }
                return
            }

            if tag == "g" || tag == "a" {
                for child in element.children {
                    try render(
                        child,
                        parentStyle: style,
                        parentMatrix: matrix,
                        parentOpacity: opacity,
                        direct: true,
                        referenceStack: referenceStack,
                        depth: depth + 1,
                        clipRect: clipRect,
                        viewportSize: viewportSize
                    )
                }
                return
            }
            if svgNonRendering.contains(tag) { return }
            guard svgGeometryTags.contains(tag) else {
                drop(element, "visible element \(tag) is unsupported")
                return
            }
            guard style.visibility == "visible" else { return }
            let tolerance = 0.25 / max(matrix.scales.1, 1e-9)
            let paths = try geometry(element, tag, tolerance)
            var transformed: [SVGSubpath] = []
            for path in paths where !path.points.isEmpty {
                var points: [(Double, Double)] = []
                for point in path.points { points.append(try matrix.point(point.0, point.1)) }
                transformed.append(SVGSubpath(points: points, closed: path.closed))
            }
            try paint(element, transformed, style, matrix, opacity, clipRect)
        }

        var lastRoot: SVGElement?

        func chargeGeometry(_ count: Int) throws {
            guard count <= 100_000 - geometrySegments else {
                throw fail(
                    "svg_complexity_limit",
                    "SVG geometry exceeds the cumulative segment-work limit (used \(geometrySegments + count), maximum 100000)."
                )
            }
            geometrySegments += count
        }

        func ellipseSteps(_ rx: Double, _ ry: Double, angle: Double, tolerance: Double) throws -> Int {
            let radius = max(rx, ry)
            let step = tolerance >= radius ? Double.pi / 2 : 2 * acos(max(-1, min(1, 1 - tolerance / radius)))
            guard step > 0, step.isFinite else {
                throw fail("svg_complexity_limit", "ellipse cannot meet the flattening tolerance.")
            }
            // Clamp before converting: the guard below refuses, the conversion must not trap.
            let count = max(2, Int(min(ceil(abs(angle) / step), 100_001)))
            guard count <= 100_000 else {
                throw fail("svg_complexity_limit", "ellipse exceeds the flattening limit.")
            }
            return count
        }

        func geometry(_ element: SVGElement, _ tag: String, _ tolerance: Double) throws -> [SVGSubpath] {
            func number(_ name: String, _ what: String, _ fallback: Double = 0) throws -> Double {
                try svgNumber(element.attributes[name], default: fallback, what: what)
            }
            if tag == "path" {
                return try parsePath(element.attributes["d"] ?? "", tolerance)
            }
            if tag == "line" {
                try chargeGeometry(1)
                return [
                    SVGSubpath(
                        points: [
                            (try number("x1", "line x1"), try number("y1", "line y1")),
                            (try number("x2", "line x2"), try number("y2", "line y2")),
                        ]
                    )
                ]
            }
            if tag == "polyline" || tag == "polygon" {
                let numbers = try svgNumberList(
                    element.attributes["points"] ?? "",
                    what: "\(tag) points",
                    maxValues: 200_000
                )
                guard numbers.count % 2 == 0 else {
                    throw fail("invalid_svg", "\(tag) points must contain complete x/y pairs.")
                }
                var points = stride(from: 0, to: numbers.count, by: 2).map { (numbers[$0], numbers[$0 + 1]) }
                guard points.count >= 2 else { return [] }
                let closed = tag == "polygon"
                if closed, let lastPoint = points.last, let firstPoint = points.first,
                    !(lastPoint.0 == firstPoint.0 && lastPoint.1 == firstPoint.1)
                {
                    points.append(points[0])
                }
                try chargeGeometry(points.count - 1)
                return [SVGSubpath(points: points, closed: closed)]
            }
            if tag == "rect" {
                let x = try number("x", "rect x"), y = try number("y", "rect y")
                let width = try number("width", "rect width"), height = try number("height", "rect height")
                guard width >= 0, height >= 0 else {
                    throw fail("invalid_svg", "rect dimensions cannot be negative (at \(element.location)).")
                }
                if width == 0 || height == 0 { return [] }
                var rx = element.attributes["rx"] != nil ? try number("rx", "rect rx") : nil
                var ry = element.attributes["ry"] != nil ? try number("ry", "rect ry") : nil
                if rx == nil { rx = ry ?? 0 }
                if ry == nil { ry = rx }
                guard (rx ?? 0) >= 0, (ry ?? 0) >= 0 else {
                    throw fail("invalid_svg", "rect corner radii cannot be negative (at \(element.location)).")
                }
                let radiusX = min(rx ?? 0, width / 2), radiusY = min(ry ?? 0, height / 2)
                if radiusX == 0 || radiusY == 0 {
                    try chargeGeometry(4)
                    return [
                        SVGSubpath(
                            points: [(x, y), (x + width, y), (x + width, y + height), (x, y + height), (x, y)],
                            closed: true
                        )
                    ]
                }
                var points: [(Double, Double)] = [(x + radiusX, y), (x + width - radiusX, y)]
                let corners: [((Double, Double), Double, Double)] = [
                    ((x + width - radiusX, y + radiusY), -Double.pi / 2, 0),
                    ((x + width - radiusX, y + height - radiusY), 0, Double.pi / 2),
                    ((x + radiusX, y + height - radiusY), Double.pi / 2, Double.pi),
                    ((x + radiusX, y + radiusY), Double.pi, 3 * Double.pi / 2),
                ]
                for (index, corner) in corners.enumerated() {
                    let count = try ellipseSteps(radiusX, radiusY, angle: corner.2 - corner.1, tolerance: tolerance)
                    for step in 1 ... count {
                        let angle = corner.1 + (corner.2 - corner.1) * Double(step) / Double(count)
                        points.append((corner.0.0 + radiusX * cos(angle), corner.0.1 + radiusY * sin(angle)))
                    }
                    if index == 0 {
                        points.append((x + width, y + height - radiusY))
                    } else if index == 1 {
                        points.append((x + radiusX, y + height))
                    } else if index == 2 {
                        points.append((x, y + radiusY))
                    }
                }
                points.append(points[0])
                try chargeGeometry(points.count - 1)
                return [SVGSubpath(points: points, closed: true)]
            }
            let cx = try number("cx", "\(tag) cx"), cy = try number("cy", "\(tag) cy")
            let radiusX: Double, radiusY: Double
            if tag == "circle" {
                radiusX = try number("r", "circle r")
                radiusY = radiusX
            } else {
                radiusX = try number("rx", "ellipse rx")
                radiusY = try number("ry", "ellipse ry")
            }
            guard radiusX >= 0, radiusY >= 0 else {
                throw fail("invalid_svg", "\(tag) radii cannot be negative (at \(element.location)).")
            }
            if radiusX == 0 || radiusY == 0 { return [] }
            let count = try ellipseSteps(radiusX, radiusY, angle: 2 * Double.pi, tolerance: tolerance)
            var points = (0 ..< count).map { index in
                (
                    cx + radiusX * cos(2 * Double.pi * Double(index) / Double(count)),
                    cy + radiusY * sin(2 * Double.pi * Double(index) / Double(count))
                )
            }
            points.append(points[0])
            try chargeGeometry(count)
            return [SVGSubpath(points: points, closed: true)]
        }
    }
}

extension NotesEdit.SVGAnalyzer {
    // MARK: Painting

    func paint(
        _ element: NotesEdit.SVGElement,
        _ paths: [NotesEdit.SVGSubpath],
        _ style: NotesEdit.SVGStyle,
        _ matrix: NotesEdit.SVGMatrix,
        _ opacity: Double,
        _ clipRect: NotesEdit.SVGRect?
    ) throws {
        let fillPaint: NotesEdit.SVGPaint? = style.fill == .currentColor ? .color(style.color) : style.fill
        if let fillPaint, case .color(let fillColor) = fillPaint, fillColor.alpha > 0, style.fillOpacity * opacity > 0 {
            try fill(
                element,
                paths,
                fillColor,
                style.fillOpacity * opacity,
                style.fillRule,
                clipRect
            )
        }
        let strokePaint: NotesEdit.SVGPaint? = style.stroke == .currentColor ? .color(style.color) : style.stroke
        guard let strokePaint, case .color(let strokeColor) = strokePaint, strokeColor.alpha > 0,
            style.strokeWidth > 0, style.strokeOpacity * opacity > 0
        else { return }
        let (minimumScale, maximumScale) = matrix.scales
        let scale = style.vectorEffect == "non-scaling-stroke" ? 1 : maximumScale
        let width = style.strokeWidth * scale
        guard width > 0, width <= 8_192 else {
            throw fail(
                "invalid_svg",
                "transformed stroke-width is outside the supported range (at \(element.location))."
            )
        }
        if style.vectorEffect == "none", maximumScale > 0, abs(maximumScale - minimumScale) > maximumScale * 1e-6 {
            geometryApproximation(element, "non-uniform stroke scaling is normalized to one monoline width")
        }
        if style.linecap != "round" || style.linejoin != "round" {
            geometryApproximation(element, "stroke cap and join geometry is represented by editable monoline ink")
        }
        var dashScale: Double = 1
        if let pathLengthValue = element.attributes["pathLength"] {
            let authorLength = try NotesEdit.svgNumber(pathLengthValue, what: "pathLength")
            guard authorLength > 0 else {
                throw fail("invalid_svg", "pathLength must be positive (at \(element.location)).")
            }
            var measured = 0.0
            for path in paths {
                for pair in zip(path.points, path.points.dropFirst()) {
                    measured += hypot(pair.1.0 - pair.0.0, pair.1.1 - pair.0.1)
                }
            }
            dashScale = measured > 0 ? measured / authorLength : 1
        } else {
            dashScale = style.vectorEffect == "non-scaling-stroke" ? 1 : maximumScale
        }
        var clippingReported = false
        var omissionReported = false
        for path in paths {
            var subpath = path.points
            if subpath.count == 1 {
                if !path.closed { continue }
                subpath = [subpath[0], subpath[0]]
            }
            var candidates: [[(Double, Double)]] = [subpath]
            if let dasharray = style.dasharray {
                candidates = try dashPath(
                    subpath,
                    pattern: dasharray.map { $0 * dashScale },
                    offset: style.dashoffset * dashScale,
                    dots: style.linecap != "butt"
                )
            }
            for points in candidates {
                var pieces: [[(Double, Double)]] = [points]
                if let clipRect {
                    let clipped = clipPolyline(points, clipRect)
                    pieces = clipped.pieces
                    let margin = width / 2
                    let touches = points.contains {
                        $0.0 < clipRect.x1 + margin || $0.0 > clipRect.x2 - margin
                            || $0.1 < clipRect.y1 + margin || $0.1 > clipRect.y2 - margin
                    }
                    if (clipped.changed || touches), !clippingReported {
                        geometryApproximation(element, "viewport clipping is applied to editable stroke centerlines")
                        clippingReported = true
                    }
                }
                for piece in pieces where piece.count >= 2 {
                    let painted = try appendStroke(
                        piece,
                        strokeColor,
                        width,
                        style.strokeOpacity * opacity,
                        style,
                        fill: false
                    )
                    if !painted, !omissionReported {
                        geometryApproximation(
                            element,
                            "zero-length subpaths with butt caps paint nothing and are omitted"
                        )
                        omissionReported = true
                    }
                }
            }
        }
    }

    func fill(
        _ element: NotesEdit.SVGElement,
        _ paths: [NotesEdit.SVGSubpath],
        _ color: NotesEdit.SVGColor,
        _ opacity: Double,
        _ rule: String,
        _ clipRect: NotesEdit.SVGRect?
    ) throws {
        var segments: [((Double, Double), (Double, Double))] = []
        for path in paths where path.points.count >= 2 {
            for pair in zip(path.points, path.points.dropFirst()) where pair.0 != pair.1 {
                segments.append(pair)
            }
            if let first = path.points.first, let last = path.points.last, first != last {
                segments.append((last, first))
            }
        }
        guard !segments.isEmpty else { return }
        var minY = segments.map { min($0.0.1, $0.1.1) }.min() ?? 0
        var maxY = segments.map { max($0.0.1, $0.1.1) }.max() ?? 0
        if let clipRect {
            minY = max(minY, clipRect.y1)
            maxY = min(maxY, clipRect.y2)
        }
        guard maxY - minY > 1e-9 else { return }
        let span = maxY - minY
        let brushWidth = max(3, min(16, span / (96 * 0.75)))
        let rows = max(1, Int(ceil(span / (brushWidth * 0.75))))
        let step = span / Double(rows)
        var rowYs = (0 ..< rows).map { minY + (Double($0) + 0.5) * span / Double(rows) }
        for path in paths where path.points.count >= 2 {
            let low = max(path.points.map { $0.1 }.min() ?? minY, minY)
            let high = min(path.points.map { $0.1 }.max() ?? maxY, maxY)
            guard high - low > 1e-9 else { continue }
            let nearest = Int(ceil((low - minY) / step - 0.5))
            let covered = [nearest - 1, nearest, nearest + 1].contains {
                $0 >= 0 && $0 < rows && low <= rowYs[$0] && rowYs[$0] < high
            }
            if !covered { rowYs.append((low + high) / 2) }
        }
        rowYs.sort()
        guard rowYs.count <= NotesEdit.maxDrawingStrokes - strokes.count else {
            throw fail("svg_complexity_limit", "solid fill scan conversion exceeds the stroke limit.")
        }
        let work = rowYs.count * segments.count
        guard work <= 5_000_000 - scanWork else {
            throw fail(
                "svg_complexity_limit",
                "solid fill scan conversion exceeds the cumulative scan-work limit (used \(scanWork + work), maximum 5000000)."
            )
        }
        scanWork += work
        var scanlines: [((Double, Double), (Double, Double))] = []
        for y in rowYs {
            var crossings: [(Double, Int)] = []
            for segment in segments {
                let (left, right) = segment
                if left.1 == right.1 || y < min(left.1, right.1) || y >= max(left.1, right.1) { continue }
                crossings.append(
                    (left.0 + (y - left.1) * (right.0 - left.0) / (right.1 - left.1), right.1 > left.1 ? 1 : -1)
                )
            }
            crossings.sort { $0.0 < $1.0 }
            var intervals: [(Double, Double)] = []
            if rule == "evenodd" {
                for index in stride(from: 0, to: max(crossings.count - 1, 0), by: 2) {
                    intervals.append((crossings[index].0, crossings[index + 1].0))
                }
            } else {
                var winding = 0
                var start: Double?
                var index = 0
                while index < crossings.count {
                    let x = crossings[index].0
                    let before = winding
                    while index < crossings.count && abs(crossings[index].0 - x) <= 1e-9 {
                        winding += crossings[index].1
                        index += 1
                    }
                    if before == 0 && winding != 0 {
                        start = x
                    } else if before != 0 && winding == 0, let start {
                        intervals.append((start, x))
                    }
                }
            }
            for interval in intervals {
                var x1 = interval.0, x2 = interval.1
                if let clipRect {
                    x1 = max(x1, clipRect.x1)
                    x2 = min(x2, clipRect.x2)
                }
                if x2 - x1 > 1e-9 {
                    scanlines.append(((x1, y), (x2, y)))
                    guard strokes.count + scanlines.count <= NotesEdit.maxDrawingStrokes,
                        pointTotal + 2 * scanlines.count <= NotesEdit.maxDrawingPoints
                    else {
                        throw fail("svg_complexity_limit", "solid fill scan conversion exceeds drawing limits.")
                    }
                }
            }
        }
        guard !scanlines.isEmpty else { return }
        approximation(element, "filled paint is scan-converted into solid overlapping monoline ink")
        var fillStyle = NotesEdit.SVGStyle()
        fillStyle.linecap = "round"
        fillStyle.linejoin = "round"
        for line in scanlines {
            _ = try appendStroke([line.0, line.1], color, brushWidth, opacity, fillStyle, fill: true)
        }
    }

    /// Appends one editable stroke; returns false when SVG paints nothing (a
    /// zero-length subpath with butt caps). Longer outlines are resampled into
    /// PencilKit control points.
    func appendStroke(
        _ points: [(Double, Double)],
        _ color: NotesEdit.SVGColor,
        _ width: Double,
        _ opacity: Double,
        _ style: NotesEdit.SVGStyle,
        fill: Bool
    ) throws -> Bool {
        var raw: [(Double, Double)] = []
        for point in points where !(raw.last.map { $0.0 == point.0 && $0.1 == point.1 } ?? false) { raw.append(point) }
        var cleaned: [(Double, Double)] = []
        for point in raw {
            let cleanedPoint = (NotesEdit.svgClean(point.0), NotesEdit.svgClean(point.1))
            if !(cleaned.last.map { $0.0 == cleanedPoint.0 && $0.1 == cleanedPoint.1 } ?? false) {
                cleaned.append(cleanedPoint)
            }
        }
        if cleaned.count < 2 && style.linecap == "butt" { return false }
        guard strokes.count < NotesEdit.maxDrawingStrokes else {
            throw fail("svg_complexity_limit", "SVG exceeds the output stroke limit.")
        }
        let cleanWidth = NotesEdit.svgClean(width)
        let cleanOpacity = NotesEdit.svgClean(opacity)
        let cleanAlpha = NotesEdit.svgClean(color.alpha)
        guard cleanWidth > 0, cleanWidth <= 8_192 else {
            throw fail("invalid_svg", "stroke width is not representable by the native drawing boundary.")
        }
        if opacity > 0 && cleanOpacity <= 0 {
            throw fail("invalid_svg", "stroke opacity is below normalized drawing precision.")
        }
        if color.alpha > 0 && cleanAlpha <= 0 {
            throw fail("invalid_svg", "stroke color alpha is below normalized drawing precision.")
        }
        var normalized = cleaned
        if normalized.count < 2 {
            let anchor = normalized[0]
            normalized = [anchor, (NotesEdit.svgClean(anchor.0 + 0.01), anchor.1)]
        } else if !fill {
            normalized = try controlPoints(normalized)
        }
        guard normalized.count <= NotesEdit.maxDrawingPoints - pointTotal else {
            throw fail("svg_complexity_limit", "SVG exceeds the output point limit.")
        }
        strokes.append(
            NotesEdit.DrawingStroke(
                inkType: "com.apple.ink.monoline",
                color: NotesEdit.DrawingColor(
                    red: color.red,
                    green: color.green,
                    blue: color.blue,
                    alpha: cleanAlpha
                ),
                width: cleanWidth,
                opacity: cleanOpacity,
                points: normalized.map { NotesEdit.DrawingPoint(x: $0.0, y: $0.1) }
            )
        )
        pointTotal += normalized.count
        return true
    }

    /// Resamples a polyline as PencilKit control points: segments split to at
    /// most 4 points apart, and a vertex the spline would cut by more than the
    /// flattening tolerance repeated to pin it.
    func controlPoints(_ points: [(Double, Double)]) throws -> [(Double, Double)] {
        guard points.count >= 3 else { return points }
        var counts: [Int] = []
        for pair in zip(points, points.dropFirst()) {
            counts.append(max(1, Int(ceil(hypot(pair.1.0 - pair.0.0, pair.1.1 - pair.0.1) / 4 - 1e-9))))
        }
        guard 1 + counts.reduce(0, +) <= NotesEdit.maxDrawingPoints - pointTotal else {
            throw fail("svg_complexity_limit", "SVG exceeds the output point limit.")
        }
        var dense: [(Double, Double)] = [points[0]]
        for (index, pair) in zip(points, points.dropFirst()).enumerated() {
            let count = counts[index]
            for step in 1 ..< count {
                dense.append(
                    (
                        pair.0.0 + (pair.1.0 - pair.0.0) * Double(step) / Double(count),
                        pair.0.1 + (pair.1.1 - pair.0.1) * Double(step) / Double(count)
                    )
                )
            }
            dense.append(pair.1)
        }
        var result: [(Double, Double)] = [dense[0]]
        if dense.count > 2 {
            for index in 1 ..< dense.count - 1 {
                let previous = dense[index - 1], current = dense[index], following = dense[index + 1]
                result.append(current)
                let bend = hypot(previous.0 - 2 * current.0 + following.0, previous.1 - 2 * current.1 + following.1)
                if bend > 6 * 0.25 { result.append(current) }
            }
        }
        result.append(dense[dense.count - 1])
        return result
    }

    // MARK: Dashes

    func dashPath(
        _ points: [(Double, Double)],
        pattern: [Double],
        offset: Double,
        dots: Bool
    ) throws -> [[(Double, Double)]] {
        let total = pattern.reduce(0, +)
        guard total > 0, points.count >= 2 else { return [points] }
        var pathLength = 0.0
        for pair in zip(points, points.dropFirst()) { pathLength += hypot(pair.1.0 - pair.0.0, pair.1.1 - pair.0.1) }
        let projectedCycles = pathLength / total
        // Bound in the Double domain before converting: a cycle count past
        // Int.max traps the conversion, and the multiplication below can
        // overflow Int even when the count itself fits.
        let projectedWorkDouble =
            ceil(projectedCycles) * Double(pattern.count) + Double(pattern.count + points.count)
        guard projectedCycles.isFinite, projectedWorkDouble <= Double(100_000 - dashWork) else {
            throw fail(
                "svg_complexity_limit",
                "stroke dash expansion exceeds the cumulative work limit (maximum 100000)."
            )
        }
        let projectedWork = Int(projectedWorkDouble)
        guard projectedWork <= 100_000 - dashWork else {
            throw fail(
                "svg_complexity_limit",
                "stroke dash expansion exceeds the cumulative work limit (used \(dashWork + projectedWork), maximum 100000)."
            )
        }
        func advance(_ startIndex: Int, _ carry: Double) throws -> (index: Int, remaining: Double, crossedDot: Bool) {
            var remainingCarry = carry
            var crossedDot = false
            var index = startIndex
            for _ in 0 ... pattern.count {
                let length = pattern[index]
                if length > 0 {
                    if remainingCarry < length { return (index, length - remainingCarry, crossedDot) }
                    remainingCarry -= length
                } else if index % 2 == 0 && remainingCarry <= 1e-12 {
                    crossedDot = true
                }
                index = (index + 1) % pattern.count
            }
            throw fail("invalid_svg", "stroke dash pattern makes no positive progress.")
        }
        var result: [[(Double, Double)]] = []
        var resultPoints = 0
        let maxPieces = NotesEdit.maxDrawingStrokes - strokes.count
        let maxPoints = NotesEdit.maxDrawingPoints - pointTotal
        func emit(_ piece: [(Double, Double)]) throws {
            guard result.count < maxPieces, resultPoints + piece.count <= maxPoints else {
                throw fail("svg_complexity_limit", "stroke dash expansion exceeds drawing limits.")
            }
            result.append(piece)
            resultPoints += piece.count
        }
        let phase = offset.truncatingRemainder(dividingBy: total)
        var advanced = try advance(0, phase >= 0 ? phase : phase + total)
        var patternIndex = advanced.index
        var remaining = advanced.remaining
        var drawing = patternIndex % 2 == 0
        if dots && advanced.crossedDot && !drawing {
            try emit([points[0], points[0]])
        }
        var work = 0
        var pendingDot: (Double, Double)?
        var current: [(Double, Double)]? = drawing ? [points[0]] : nil
        for pair in zip(points, points.dropFirst()) {
            let (start, end) = pair
            let dx = end.0 - start.0, dy = end.1 - start.1
            let length = hypot(dx, dy)
            if length == 0 { continue }
            var consumed = 0.0
            while consumed < length - 1e-12 {
                work += 1
                guard work <= 100_000 else {
                    throw fail("svg_complexity_limit", "stroke dash expansion exceeds the work limit.")
                }
                if let dot = pendingDot {
                    try emit([dot, dot])
                    pendingDot = nil
                }
                let step = min(remaining, length - consumed)
                guard step > 0 else {
                    throw fail("invalid_svg", "stroke dash expansion made no positive progress.")
                }
                consumed += step
                let point = (start.0 + dx * consumed / length, start.1 + dy * consumed / length)
                if drawing {
                    if current == nil {
                        current = [
                            (start.0 + dx * (consumed - step) / length, start.1 + dy * (consumed - step) / length)
                        ]
                    }
                    current?.append(point)
                }
                remaining -= step
                if remaining <= 1e-12 {
                    let endedDash = drawing
                    if drawing, let piece = current, piece.count >= 2 {
                        try emit(piece)
                        current = nil
                    }
                    advanced = try advance((patternIndex + 1) % pattern.count, 0)
                    patternIndex = advanced.index
                    remaining = advanced.remaining
                    drawing = patternIndex % 2 == 0
                    if drawing {
                        current = [point]
                    } else if dots && advanced.crossedDot && !endedDash {
                        pendingDot = point
                    }
                }
            }
        }
        if drawing, let current, current.count >= 2 {
            try emit(current)
        } else if dots && drawing && pathLength <= 1e-12 {
            try emit([points[0], points[0]])
        }
        dashWork += work
        return result
    }

    // MARK: Clipping

    func clipSegment(_ start: (Double, Double), _ end: (Double, Double), _ rect: NotesEdit.SVGRect) -> (
        (Double, Double), (Double, Double)
    )? {
        guard rect.x2 > rect.x1, rect.y2 > rect.y1 else { return nil }
        let dx = end.0 - start.0, dy = end.1 - start.1
        var lower = 0.0, upper = 1.0
        for (p, q) in [
            (-dx, start.0 - rect.x1), (dx, rect.x2 - start.0), (-dy, start.1 - rect.y1), (dy, rect.y2 - start.1),
        ] {
            if abs(p) <= 1e-15 {
                if q < 0 { return nil }
                continue
            }
            let value = q / p
            if p < 0 { lower = max(lower, value) } else { upper = min(upper, value) }
            if lower > upper { return nil }
        }
        return ((start.0 + lower * dx, start.1 + lower * dy), (start.0 + upper * dx, start.1 + upper * dy))
    }

    func clipPolyline(
        _ points: [(Double, Double)],
        _ rect: NotesEdit.SVGRect
    ) -> (pieces: [[(Double, Double)]], changed: Bool) {
        guard points.count >= 2 else { return ([], false) }
        var pieces: [[(Double, Double)]] = []
        var current: [(Double, Double)]?
        var changed = false
        for pair in zip(points, points.dropFirst()) {
            guard let clipped = clipSegment(pair.0, pair.1, rect) else {
                changed = true
                current = nil
                continue
            }
            if clipped.0 != pair.0 || clipped.1 != pair.1 { changed = true }
            if var piece = current, let last = piece.last, last == clipped.0 {
                piece.append(clipped.1)
                pieces[pieces.count - 1] = piece
                current = piece
            } else {
                current = [clipped.0, clipped.1]
                pieces.append(current!)
            }
        }
        return (pieces, changed)
    }

    func validateNativeBounds() throws {
        guard !strokes.isEmpty else { return }
        var minX = 0.0, minY = 0.0, maxX = 800.0, maxY = 600.0
        for stroke in strokes {
            for point in stroke.points {
                minX = min(minX, point.x - stroke.width)
                minY = min(minY, point.y - stroke.width)
                maxX = max(maxX, point.x + stroke.width)
                maxY = max(maxY, point.y + stroke.width)
            }
        }
        minX -= 24
        minY -= 24
        maxX += 24
        maxY += 24
        let pixelWidth = max(1, Int(ceil((maxX - minX) * 2)))
        let pixelHeight = max(1, Int(ceil((maxY - minY) * 2)))
        guard pixelWidth <= 8_192, pixelHeight <= 8_192 else {
            throw fail(
                "svg_complexity_limit",
                "normalized drawing exceeds the native preview axis limit (width \(pixelWidth), height \(pixelHeight), maximum 8192)."
            )
        }
        guard pixelWidth * pixelHeight <= 16_777_216 else {
            throw fail(
                "svg_complexity_limit",
                "normalized drawing exceeds the native preview pixel limit (pixels \(pixelWidth * pixelHeight), maximum 16777216)."
            )
        }
    }
}

extension NotesEdit.SVGAnalyzer {
    // MARK: Paths

    /// Scans path data over UTF-16 units, matching each number in place so
    /// a long path costs time in proportion to its length.
    struct PathScanner {
        var text: NSString
        var units: [UInt16]
        var pos = 0
        var afterCommand = false
        var fail: (String, String) -> NotesPrivate.Failure

        init(_ value: String, fail: @escaping (String, String) -> NotesPrivate.Failure) {
            text = NSString(string: value)
            units = Array(value.utf16)
            self.fail = fail
        }

        static func isWhitespace(_ unit: UInt16) -> Bool {
            Unicode.Scalar(unit).map { Character($0).isWhitespace } ?? false
        }

        static func isLetter(_ unit: UInt16) -> Bool {
            Unicode.Scalar(unit).map { Character($0).isLetter } ?? false
        }

        static let comma = UInt16(UInt8(ascii: ","))

        func skipWhitespace(from start: Int) -> Int {
            var index = start
            while index < units.count, Self.isWhitespace(units[index]) { index += 1 }
            return index
        }

        mutating func eof() throws -> Bool {
            pos = skipWhitespace(from: pos)
            if pos < units.count, units[pos] == Self.comma {
                throw fail("invalid_svg", "path contains a repeated, trailing, or command-adjacent comma.")
            }
            return pos >= units.count
        }

        mutating func command() throws -> Character? {
            pos = skipWhitespace(from: pos)
            if pos < units.count, units[pos] == Self.comma {
                throw fail("invalid_svg", "path contains a command-adjacent comma.")
            }
            guard pos < units.count, Self.isLetter(units[pos]), let scalar = Unicode.Scalar(units[pos]) else {
                return nil
            }
            let value = Character(scalar)
            pos += 1
            guard "MmLlHhVvCcSsQqTtAaZz".contains(value) else {
                throw fail("invalid_svg", "path contains unsupported command \(value).")
            }
            afterCommand = true
            return value
        }

        func numberPosition() throws -> Int {
            var index = skipWhitespace(from: pos)
            if index < units.count, units[index] == Self.comma {
                if afterCommand {
                    throw fail("invalid_svg", "path contains a command-adjacent comma.")
                }
                index += 1
                index = skipWhitespace(from: index)
                if index >= units.count || units[index] == Self.comma || Self.isLetter(units[index]) {
                    throw fail("invalid_svg", "path contains a repeated, trailing, or command-adjacent comma.")
                }
            }
            return index
        }

        func token(at start: Int) -> (Double, Int)? {
            NotesEdit.svgToken(in: text, at: start)
        }

        func hasNumber() throws -> Bool {
            token(at: try numberPosition()) != nil
        }

        mutating func number() throws -> Double {
            pos = try numberPosition()
            guard let (value, end) = token(at: pos) else {
                throw fail("invalid_svg", "path command has incomplete parameters.")
            }
            pos = end
            afterCommand = false
            guard value.isFinite, abs(value) <= 1_000_000 else {
                throw fail("invalid_svg", "path coordinate is outside the supported range.")
            }
            return value
        }

        mutating func flag() throws -> Bool {
            pos = try numberPosition()
            let zero = UInt16(UInt8(ascii: "0")), one = UInt16(UInt8(ascii: "1"))
            guard pos < units.count, units[pos] == zero || units[pos] == one else {
                throw fail("invalid_svg", "path arc flags must be 0 or 1.")
            }
            let result = units[pos] == one
            pos += 1
            afterCommand = false
            return result
        }
    }

    func distanceToLine(_ point: (Double, Double), _ start: (Double, Double), _ end: (Double, Double)) -> Double {
        let dx = end.0 - start.0, dy = end.1 - start.1
        if dx == 0 && dy == 0 { return hypot(point.0 - start.0, point.1 - start.1) }
        return abs(dy * point.0 - dx * point.1 + end.0 * start.1 - end.1 * start.0) / hypot(dx, dy)
    }

    func flattenCubic(
        _ p0: (Double, Double),
        _ p1: (Double, Double),
        _ p2: (Double, Double),
        _ p3: (Double, Double),
        tolerance: Double
    ) throws -> [(Double, Double)] {
        func mid(_ a: (Double, Double), _ b: (Double, Double)) -> (Double, Double) {
            ((a.0 + b.0) / 2, (a.1 + b.1) / 2)
        }
        var result: [(Double, Double)] = []
        var stack: [((Double, Double), (Double, Double), (Double, Double), (Double, Double), Int)] = [
            (p0, p1, p2, p3, 0)
        ]
        while let (a, b, c, d, depth) = stack.popLast() {
            if depth >= 16 || max(distanceToLine(b, a, d), distanceToLine(c, a, d)) <= tolerance {
                result.append(d)
                continue
            }
            let ab = mid(a, b), bc = mid(b, c), cd = mid(c, d)
            let abc = mid(ab, bc), bcd = mid(bc, cd)
            let middle = mid(abc, bcd)
            stack.append((middle, bcd, cd, d, depth + 1))
            stack.append((a, ab, abc, middle, depth + 1))
            guard stack.count + result.count <= 100_000 else {
                throw fail("svg_complexity_limit", "path curve exceeds the flattening limit.")
            }
        }
        return result
    }

    func flattenQuadratic(
        _ p0: (Double, Double),
        _ p1: (Double, Double),
        _ p2: (Double, Double),
        tolerance: Double
    ) throws -> [(Double, Double)] {
        let cubic1 = (p0.0 + 2 * (p1.0 - p0.0) / 3, p0.1 + 2 * (p1.1 - p0.1) / 3)
        let cubic2 = (p2.0 + 2 * (p1.0 - p2.0) / 3, p2.1 + 2 * (p1.1 - p2.1) / 3)
        return try flattenCubic(p0, cubic1, cubic2, p2, tolerance: tolerance)
    }

    func flattenArc(
        start: (Double, Double),
        radii: (Double, Double),
        rotation: Double,
        largeArc: Bool,
        sweep: Bool,
        end: (Double, Double),
        tolerance: Double
    ) throws -> [(Double, Double)] {
        if start == end { return [] }
        var rx = abs(radii.0), ry = abs(radii.1)
        if rx < 1e-150 || ry < 1e-150 { return [end] }
        let phi = (rotation.truncatingRemainder(dividingBy: 360)) * Double.pi / 180
        let cosine = cos(phi), sine = sin(phi)
        let dx = (start.0 - end.0) / 2, dy = (start.1 - end.1) / 2
        let x1p = cosine * dx + sine * dy, y1p = -sine * dx + cosine * dy
        let scale = x1p * x1p / (rx * rx) + y1p * y1p / (ry * ry)
        if scale > 1 {
            let multiplier = scale.squareRoot()
            rx *= multiplier
            ry *= multiplier
        }
        let numerator = max(0.0, rx * rx * ry * ry - rx * rx * y1p * y1p - ry * ry * x1p * x1p)
        let denominator = rx * rx * y1p * y1p + ry * ry * x1p * x1p
        var factor = denominator > 0 ? (numerator / denominator).squareRoot() : 0
        if largeArc == sweep { factor = -factor }
        let cxp = factor * rx * y1p / ry
        let cyp = factor * -ry * x1p / rx
        let cx = cosine * cxp - sine * cyp + (start.0 + end.0) / 2
        let cy = sine * cxp + cosine * cyp + (start.1 + end.1) / 2
        func angle(_ ux: Double, _ uy: Double, _ vx: Double, _ vy: Double) -> Double {
            let size = hypot(ux, uy) * hypot(vx, vy)
            if size == 0 { return 0 }
            let value = acos(max(-1, min(1, (ux * vx + uy * vy) / size)))
            return ux * vy - uy * vx < 0 ? -value : value
        }
        let ux = (x1p - cxp) / rx, uy = (y1p - cyp) / ry
        let vx = (-x1p - cxp) / rx, vy = (-y1p - cyp) / ry
        let theta = angle(1, 0, ux, uy)
        var delta = angle(ux, uy, vx, vy)
        if sweep && delta < 0 { delta += 2 * Double.pi } else if !sweep && delta > 0 { delta -= 2 * Double.pi }
        let maxRadius = max(rx, ry)
        let step = tolerance >= maxRadius ? Double.pi / 2 : 2 * acos(max(-1, min(1, 1 - tolerance / maxRadius)))
        guard step > 0, step.isFinite else {
            throw fail("svg_complexity_limit", "path arc cannot meet the flattening tolerance.")
        }
        // Clamp before converting: the guard below refuses, the conversion must not trap.
        let count = max(2, Int(min(ceil(abs(delta) / step), 100_001)))
        guard count <= 100_000 else {
            throw fail("svg_complexity_limit", "path arc exceeds the flattening limit.")
        }
        var points: [(Double, Double)] = []
        for index in 1 ... count {
            let value = theta + delta * Double(index) / Double(count)
            points.append(
                (
                    cosine * rx * cos(value) - sine * ry * sin(value) + cx,
                    sine * rx * cos(value) + cosine * ry * sin(value) + cy
                )
            )
        }
        points[points.count - 1] = end
        return points
    }

    func parsePath(_ value: String, _ tolerance: Double) throws -> [NotesEdit.SVGSubpath] {
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        var lexicalCommands = 0
        for character in value where "MmLlHhVvCcSsQqTtAaZz".contains(character) {
            lexicalCommands += 1
            guard lexicalCommands <= 100_000 else {
                throw fail("svg_complexity_limit", "SVG path command count exceeds the safety limit.")
            }
        }
        var scanner = PathScanner(value) { code, message in
            NotesPrivate.Failure(code: code, message: message)
        }
        var paths: [NotesEdit.SVGSubpath] = []
        var currentPoints: [(Double, Double)]?
        var current: (Double, Double) = (0, 0)
        var start = current
        var previousControl: (Double, Double)?
        var previousDraw: Character = "M"
        var command: Character?
        var first = true

        func finish() {
            if let currentPoints, !currentPoints.isEmpty {
                paths.append(NotesEdit.SVGSubpath(points: currentPoints))
            }
            currentPoints = nil
        }
        while try !scanner.eof() {
            pathCommands += 1
            guard pathCommands <= 100_000 else {
                throw fail("svg_complexity_limit", "SVG path command count exceeds the safety limit.")
            }
            if let explicit = try scanner.command() {
                command = explicit
            } else if command == nil || command == "Z" || command == "z" {
                throw fail("invalid_svg", "path contains coordinates without a drawing command.")
            }
            guard let activeCommand = command else {
                throw fail("invalid_svg", "path contains coordinates without a drawing command.")
            }
            if first && activeCommand != "M" && activeCommand != "m" {
                throw fail("invalid_svg", "path must begin with moveto.")
            }
            first = false
            let relative = activeCommand.isLowercase
            let op = Character(String(activeCommand).uppercased())
            let origin = current

            if op == "Z" {
                if currentPoints == nil { currentPoints = [current] }
                if !(currentPoints?.last.map { $0.0 == start.0 && $0.1 == start.1 } ?? false) {
                    currentPoints?.append(start)
                    try chargeGeometry(1)
                }
                if let points = currentPoints {
                    paths.append(NotesEdit.SVGSubpath(points: points, closed: true))
                }
                currentPoints = nil
                current = start
                previousControl = nil
                previousDraw = "Z"
                command = nil
                continue
            }

            func pair() throws -> (Double, Double) {
                let x = try scanner.number(), y = try scanner.number()
                return relative ? (x + origin.0, y + origin.1) : (x, y)
            }

            let added: [(Double, Double)]
            let end: (Double, Double)
            if op == "M" {
                let point = try pair()
                finish()
                currentPoints = [point]
                current = point
                start = point
                previousControl = nil
                previousDraw = "M"
                command = relative ? "l" : "L"
                continue
            } else if op == "L" {
                end = try pair()
                added = [end]
                previousControl = nil
            } else if op == "H" {
                let x = try scanner.number() + (relative ? origin.0 : 0)
                end = (x, origin.1)
                added = [end]
                previousControl = nil
            } else if op == "V" {
                let y = try scanner.number() + (relative ? origin.1 : 0)
                end = (origin.0, y)
                added = [end]
                previousControl = nil
            } else if op == "C" {
                let control1 = try pair(), control2 = try pair()
                end = try pair()
                added = try flattenCubic(origin, control1, control2, end, tolerance: tolerance)
                previousControl = control2
            } else if op == "S" {
                let control2 = try pair()
                end = try pair()
                let control1: (Double, Double)
                if (previousDraw == "C" || previousDraw == "S"), let previousControl {
                    control1 = (2 * origin.0 - previousControl.0, 2 * origin.1 - previousControl.1)
                } else {
                    control1 = origin
                }
                added = try flattenCubic(origin, control1, control2, end, tolerance: tolerance)
                previousControl = control2
            } else if op == "Q" {
                let control1 = try pair()
                end = try pair()
                added = try flattenQuadratic(origin, control1, end, tolerance: tolerance)
                previousControl = control1
            } else if op == "T" {
                end = try pair()
                let control1: (Double, Double)
                if (previousDraw == "Q" || previousDraw == "T"), let previousControl {
                    control1 = (2 * origin.0 - previousControl.0, 2 * origin.1 - previousControl.1)
                } else {
                    control1 = origin
                }
                added = try flattenQuadratic(origin, control1, end, tolerance: tolerance)
                previousControl = control1
            } else if op == "A" {
                let rx = try scanner.number(), ry = try scanner.number(), rotation = try scanner.number()
                guard rx >= 0, ry >= 0 else {
                    throw fail("invalid_svg", "path arc radii cannot be negative.")
                }
                let large = try scanner.flag(), sweep = try scanner.flag()
                end = try pair()
                added = try flattenArc(
                    start: origin,
                    radii: (rx, ry),
                    rotation: rotation,
                    largeArc: large,
                    sweep: sweep,
                    end: end,
                    tolerance: tolerance
                )
                previousControl = nil
            } else {
                throw fail("invalid_svg", "path command is unsupported.")
            }
            if currentPoints == nil { currentPoints = [current] }
            currentPoints?.append(contentsOf: added)
            try chargeGeometry(added.count)
            current = end
            previousDraw = op
            _ = try scanner.hasNumber()
        }
        finish()
        return paths
    }
}

/// Plans edits with TopoText against a note's stored bytes.
protocol NotesEditing: Sendable {
    /// Applies `edits` to the stored contents of the note, as TopoText's `NoteEditor` does.
    /// - Returns: The edited document, gzip-compressed. Nothing is written anywhere.
    func edit(_ data: Data, noteIdentifier: String, applying edits: [NoteEdit]) async throws -> Data
}

/// What a build without the live Notes reader uses.
struct NotesEditingUnavailable: NotesEditing {
    func edit(_ data: Data, noteIdentifier: String, applying edits: [NoteEdit]) async throws -> Data {
        throw NotesPrivate.Failure(code: "edit_unavailable", message: "This build of iMCP+ cannot plan note edits.")
    }
}
