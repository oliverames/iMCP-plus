import Foundation
import JSONSchema
import MCP
import OrderedCollections

/// The private Notes tools, built on Apple's unsupported NotesShared framework.
/// They follow the "Private Notes features" setting (on by default), and the ones that
/// change a note also need "Allow tools that make changes".
/// While "Allow tools that make changes" is off, a tool that both reads and changes is offered as a read-only tool
/// that has only its reading actions (`NotesPrivate.readActions`).
/// Note ids are the ones the other Notes tools return (`x-coredata://…/ICNote/pN`).
enum NotesPrivateTools {
    private static let idHelp =
        "The note's UUID or x-coredata:// id"

    private static let hashHelp: JSONSchema =
        .string(
            description:
                "The contentHash from notes_get. The change is refused if the note changed since"
        )

    private static let folderGuardHelp =
        "Refuse the change unless the note is still in this folder (its @id or x-coredata:// id from notes_folders)"

    /// The engine's scope guard, as notes_edit and the bridge-side writes take it.
    private static let scopeGuardSchema: JSONSchema = .object(
        description:
            "Refuse the change unless the named notes and folders are where you expect. Checked in a dry run and again when writing. Name the note being changed in notes. Not with folderIdentifier",
        properties: [
            "notes": .array(
                description: "Notes, by id or UUID, and the identifier of the folder each must be in",
                items: .object(
                    properties: [
                        "identifier": .string(),
                        "expectedFolderIdentifier": .string(),
                    ],
                    required: ["identifier", "expectedFolderIdentifier"],
                    additionalProperties: false
                )
            ),
            "folders": .array(
                description: "Folders that must still exist",
                items: .string()
            ),
            "forbiddenFolderIdentifiers": .array(
                description: "Folders that no note or folder here may be in, at any depth",
                items: .string()
            ),
        ],
        additionalProperties: false
    )

    private static let smartFolderQuerySchema: JSONSchema =
        .anyOf([
            .object(
                description: "The Notes smart-folder query, as an object",
                properties: [:],
                additionalProperties: true
            ),
            .string(description: "The query as JSON text"),
        ])

    /// `UserDefaults` is thread safe, so a tool's closure may keep the one it was made with.
    private struct Settings: @unchecked Sendable {
        let defaults: UserDefaults
    }

    private static func make(
        name: String,
        title: String,
        description: String,
        properties: OrderedDictionary<String, JSONSchema>,
        required: [String] = [],
        readOnly: Bool = false,
        destructive: Bool = false,
        defaults: UserDefaults = .standard,
        editor: any NotesEditing = NotesEditingUnavailable(),
        attachmentGuard: NotesAttachmentGuard = .unreadable
    ) -> Tool {
        var description = description
        var properties = properties
        let reads = NotesPrivate.readActions[name]
        // Whether this definition offers only the reading actions of a tool that can also change things.
        // notes_edit has one: a dry run. So do the pin, rich-append and smart-folder-delete tools:
        // `isWrite` already counts their dry runs as reads, so they offer the same way (the
        // handler-side gate below refuses an actual change), instead of vanishing from the
        // list and refusing previews while writes are off.
        let dryRunOnlyTools: Set<String> = [
            "notes_pin", "notes_append_rich", "notes_delete_smart_folder", "notes_delete_folder",
        ]
        let readsOnly =
            (reads != nil || name == NotesEdit.toolName || dryRunOnlyTools.contains(name))
            && !NotesWriteTools.writesEnabled(in: defaults)
        if readsOnly, let reads {
            properties["action"] = actions(reads)
            description +=
                " \"Allow tools that make changes\" is off, so only \(reads.joined(separator: " and ")) can be used now."
        } else if readsOnly {
            description +=
                " \"Allow tools that make changes\" is off, so only a dry run (dryRun: true) can be used now."
        }
        let settings = Settings(defaults: defaults)
        return Tool(
            name: name,
            description: description,
            inputSchema: .object(
                properties: properties,
                required: required,
                additionalProperties: false
            ),
            annotations: .init(
                title: title,
                readOnlyHint: readOnly || readsOnly,
                destructiveHint: destructive && !readsOnly,
                idempotentHint: false,
                openWorldHint: false
            )
        ) { arguments in
            let plain = try NotesPrivateArguments.plain(arguments)
            // The write gate let this definition through as a reader,
            // so it changes nothing, whatever the setting says by now.
            if readsOnly, NotesPrivate.isWrite(tool: name, arguments: plain) {
                throw WritesDisabledError(tool: name)
            }
            let result = try await NotesPrivate.run(
                tool: name,
                arguments: plain,
                defaults: settings.defaults,
                editor: editor,
                attachmentGuard: attachmentGuard
            )
            if name == "notes_create_markdown", let markdown = plain["markdown"] as? String {
                let page = NoteCard.page(
                    markdown: markdown,
                    title: plain["title"] as? String,
                    folder: plain["folder"] as? String,
                    account: plain["account"] as? String
                )
                NoteCard.show(page, status: "Created")
            }
            if NotesPrivate.isWrite(tool: name, arguments: plain) {
                NotesUploadNudge.shared.noteWritten(
                    ids: NotesUploadNudge.noteIDs(in: [plain, result] as [Any], keys: NotesUploadNudge.privateNoteKeys)
                )
            }
            return try NotesPrivateArguments.value(result)
        }
    }

    private static func actions(_ names: [String]) -> JSONSchema {
        .string(description: "What to do", enum: names.map { .string($0) })
    }

    /// The tools, for the Notes service to append to its own. `editor` plans `notes_edit` with TopoText.
    /// `attachmentGuard` reads and saves a note's attachment rows for `notes_recover`, `notes_edit` and `notes_table`.
    static func tools(editor: any NotesEditing, attachmentGuard: NotesAttachmentGuard = .unreadable) -> [Tool] {
        all(defaults: .standard, editor: editor, attachmentGuard: attachmentGuard)
    }

    /// The tools as `defaults` has them. "Allow tools that make changes" decides what the mixed tools offer.
    static func all(
        defaults: UserDefaults,
        editor: any NotesEditing = NotesEditingUnavailable(),
        attachmentGuard: NotesAttachmentGuard = .unreadable
    ) -> [Tool] {
        [
            statusTool(defaults: defaults),
            structure(defaults: defaults), tags(defaults: defaults), pin(defaults: defaults),
            checklist(defaults: defaults), table(defaults: defaults, attachmentGuard: attachmentGuard),
            link(defaults: defaults), storedTranscript(defaults: defaults), drawings(defaults: defaults),
            syncNudge(defaults: defaults), syncPush(defaults: defaults),
            appendRich(defaults: defaults), createMarkdown(defaults: defaults),
            edit(defaults: defaults, editor: editor, attachmentGuard: attachmentGuard),
            recover(defaults: defaults, attachmentGuard: attachmentGuard),
            createSmartFolder(defaults: defaults), deleteSmartFolder(defaults: defaults),
            deleteFolder(defaults: defaults),
        ]
    }

    static func recover(defaults: UserDefaults, attachmentGuard: NotesAttachmentGuard = .unreadable) -> Tool {
        make(
            name: NotesRecover.toolName,
            title: "Recover Note",
            description:
                "Take a note out of Recently Deleted and put it in a folder with Notes' own recover code, so its attachments are kept. The note goes to folder in its own account, or to its account's default folder. The attachments' details are saved first (attachmentBackup). If an error says that an attachment is missing or still marked for deletion, Notes must not be quit. Takes about 30 seconds for a note with attachments. Needs Private Notes features and Allow tools that make changes.",
            properties: [
                "id": .string(description: idHelp),
                "folder": .string(
                    description:
                        "The folder, as Parent/Child or its x-coredata:// id from notes_folders. Left out, its account's default folder"
                ),
                "account": .string(description: "Account name, to choose among folders with the same name"),
                "expectedContentHash": hashHelp,
            ],
            required: ["id"],
            destructive: false,
            defaults: defaults,
            attachmentGuard: attachmentGuard
        )
    }

    /// How the private Notes tools stand, without reading any note: whether the Notes store opens,
    /// whether every private selector this macOS needs is present, and which native features are live.
    /// Unlike the other private tools it answers while Private Notes features is off, and says so in
    /// helpers.private.ready and the features' reasons.
    static func statusTool(defaults: UserDefaults) -> Tool {
        let settings = Settings(defaults: defaults)
        return Tool(
            name: "notes_status",
            description:
                "Say which private Notes features work on this Mac, with a reason for each that doesn't, without reading any note: the Notes store, the private selectors, the native features (deep edits, tags, smart folders, links, drawings), and whether iMCP+ may control the Notes app and transcribe audio.",
            inputSchema: .object(properties: [:], additionalProperties: false),
            annotations: .init(title: "Notes Status", readOnlyHint: true, openWorldHint: false)
        ) { _ in
            let bridge: [String: Any]
            do {
                bridge = try await NotesPrivate.perform(NotesPrivate.Request(action: "status", args: [:]))
            } catch let failure as NotesPrivate.Failure {
                // Notes being out of reach is what this tool is asked to report.
                bridge = ["storeOpen": false, "storeError": failure.message]
            }
            return try Value(
                jsonObject: NotesPrivate.statusReport(
                    bridge,
                    privateEnabled: NotesPrivate.isEnabled(defaults: settings.defaults),
                    notesAppAccess: await MailSystemPermissions.automation(of: "com.apple.Notes"),
                    speechRecognition: NotesTranscription.liveAuthorization().label
                )
            )
        }
    }

    static func structure(defaults: UserDefaults) -> Tool {
        make(
            name: "notes_structure",
            title: "Read Note Structure",
            description:
                "Read a note's native structure: pinned state, native tags, checklist items with their done state, tables with their cells, links to other notes, drawings (read their strokes with notes_list_drawings), and, with blocks, every paragraph with its style. cloudSync is the note's upload state on this Mac; reading it never forces a sync. After an edit, call this again until uploadPending is false to confirm the upload. A value that can't be read is \"unknown\", not a guess. Password protected notes are refused. Requires Private Notes features.",
            properties: [
                "id": .string(description: idHelp),
                "blocks": .boolean(description: "Also return every paragraph as a typed block", default: false),
                "paragraphs": .boolean(
                    description:
                        "Also return the paragraphs numbered as notes_edit counts them, with style, text (cut at 200 characters, U+FFFC marks an attachment), and links. Use it to find indexes for notes_edit",
                    default: false
                ),
            ],
            required: ["id"],
            readOnly: true,
            defaults: defaults
        )
    }

    static func tags(defaults: UserDefaults) -> Tool {
        make(
            name: "notes_native_tags",
            title: "Native Note Tags",
            description:
                "Read or change a note's native tags (the tag chips Notes keeps, not plain #text). Actions: list (one note's tags with id, a folder's with folder, or the whole account's with neither), add, remove (only from that note; the tag itself stays), and replace (old with new, in id or ids). A tag is a single word, with or without a leading #. To guard a change, pass expectedContentHash (or expectedContentHashes for replace on several notes). Or, for add and remove, preview with dryRun, then repeat the call with the revisionBefore it returned; a dry run works while Allow tools that make changes is off. Changes are read back and need Allow tools that make changes.",
            properties: [
                "action": actions(["list", "add", "remove", "replace"]),
                "id": .string(description: idHelp),
                "ids": .array(description: "Notes to change, for replace (up to 100)", items: .string()),
                "folder": .string(description: "For list: the folder, written as Parent/Child"),
                "account": .string(description: "Account name, to choose among folders with the same name"),
                "tags": .array(description: "Tag names for add and remove", items: .string()),
                "old": .string(description: "Tag to remove, for replace"),
                "new": .string(description: "Tag to add, for replace"),
                "expectedContentHash": hashHelp,
                "expectedContentHashes": .object(
                    description:
                        "For replace on several notes: each note's contentHash from notes_get, keyed by its id as given in ids. It must cover every note; the whole call is refused if one changed",
                    additionalProperties: .schema(.string())
                ),
                "folderIdentifier": .string(description: folderGuardHelp),
                "scopeGuard": scopeGuardSchema,
                "dryRun": .boolean(
                    description:
                        "add and remove: preview without writing; the result carries revisionBefore",
                    default: false
                ),
                "revisionBefore": .string(
                    description:
                        "The revisionBefore from a dry run of this same change. Refused unless the note, its folder, its text, and the arguments still match it"
                ),
            ],
            required: ["action"],
            defaults: defaults
        )
    }

    static func pin(defaults: UserDefaults) -> Tool {
        make(
            name: "notes_pin",
            title: "Pin or Unpin Note",
            description:
                "Pin a note to the top of its list or unpin it, without touching its text. To guard it, pass expected_pinned, expectedContentHash, or the revisionBefore that a dryRun returned. The pinned state is read back. Needs Allow tools that make changes; a dry run works while they are off.",
            properties: [
                "id": .string(description: idHelp),
                "pinned": .boolean(description: "true to pin, false to unpin"),
                "expected_pinned": .boolean(
                    description: "The pinned state you last read; the call is refused if it differs"
                ),
                "expectedContentHash": hashHelp,
                "folderIdentifier": .string(description: folderGuardHelp),
                "scopeGuard": scopeGuardSchema,
                "dryRun": .boolean(
                    description: "Preview without writing; the result carries revisionBefore",
                    default: false
                ),
                "revisionBefore": .string(
                    description:
                        "The revisionBefore from a dry run of this pin. Refused unless the note, its folder, its text, and its pinned state still match it"
                ),
            ],
            required: ["id", "pinned"],
            defaults: defaults
        )
    }

    static func checklist(defaults: UserDefaults) -> Tool {
        make(
            name: "notes_checklist",
            title: "Note Checklist",
            description:
                "Work with a note's real checklist items. Actions: get (every item with its done state), add (append 1 to 128 one-line items at the end), and set (mark one item done or not done, by index or text). To guard add or set, pass expectedContentHash, or preview with dryRun and repeat the call with the revisionBefore it returned. A dry run of set also refuses a missing or ambiguous item. Dry runs work while Allow tools that make changes is off; add and set need it on. Changes are read back.",
            properties: [
                "action": actions(["get", "add", "set"]),
                "id": .string(description: idHelp),
                "items": .array(description: "One-line item texts, for add", items: .string()),
                "done": .boolean(
                    description: "For add, whether the new items start done (default false). For set, the state to set"
                ),
                "index": .integer(
                    description: "For set: the item's number from 0, as get returns it"
                ),
                "text": .string(
                    description:
                        "For set, instead of index: the item's whole text, or a part that only one item contains (case-insensitive)"
                ),
                "linkify": .boolean(
                    description:
                        "Turn web and mail addresses in the text into links (default true). A bare domain such as example.com is not linked. false keeps plain text",
                    default: true
                ),
                "expectedContentHash": hashHelp,
                "folderIdentifier": .string(description: folderGuardHelp),
                "scopeGuard": scopeGuardSchema,
                "replace": .boolean(
                    description:
                        "For add: remove the existing items first and put the new list where the first one was. Refused if an item holds a tag, link, or attachment",
                    default: false
                ),
                "dryRun": .boolean(
                    description:
                        "add and set: preview without writing; the result carries revisionBefore",
                    default: false
                ),
                "revisionBefore": .string(
                    description:
                        "The revisionBefore from a dry run of this same change. Refused unless the note, its folder, its text, and the arguments still match it"
                ),
            ],
            required: ["action", "id"],
            defaults: defaults
        )
    }

    /// `attachmentGuard` backs the note's attachment rows up before an edit to an existing table.
    static func table(defaults: UserDefaults, attachmentGuard: NotesAttachmentGuard = .unreadable) -> Tool {
        make(
            name: "notes_table",
            title: "Note Table",
            description:
                "Work with a note's native tables. Actions: get (every table with its cells), create (append a table of rows, or an empty two by two table without rows), append_rows (after the last row), insert_rows (before row at), and set_cell. A table has at most 1000 rows, 1000 columns, and 10,000 cells. create fills a short row with empty cells; append_rows and insert_rows need exactly one cell for each column. append_rows, insert_rows, and set_cell need expectedContentHash from notes_get, or revisionBefore from a dry run. They save the table's cells first (tableBackup), then read every cell and the note's text back (verified). With dryRun: true, create and these edits write nothing and return revisionBefore. Every change needs Allow tools that make changes; a dry run of create works while they are off.",
            properties: [
                "action": actions(["get", "create", "append_rows", "insert_rows", "set_cell"]),
                "id": .string(description: idHelp),
                "rows": .array(
                    description:
                        "create, append_rows, insert_rows: cell text, row by row, with no tabs or line breaks",
                    items: .array(items: .string())
                ),
                "table": .integer(
                    description:
                        "append_rows, insert_rows, set_cell: which of the note's tables, from 0 in text order (default 0)",
                    minimum: 0
                ),
                "attachment": .string(
                    description:
                        "The table's identifier (objects[].identifier from notes_structure), instead of table"
                ),
                "at": .integer(description: "insert_rows: the row the new rows go before, from 0", minimum: 0),
                "row": .integer(description: "set_cell: the cell's row, from 0", minimum: 0),
                "column": .integer(description: "set_cell: the cell's column, from 0", minimum: 0),
                "text": .string(description: "set_cell: the cell's new text, on one line (empty clears it)"),
                "folderIdentifier": .string(description: folderGuardHelp),
                "scopeGuard": scopeGuardSchema,
                "dryRun": .boolean(
                    description:
                        "Preview create or an edit without writing; the result carries revisionBefore",
                    default: false
                ),
                "revisionBefore": .string(
                    description:
                        "The revisionBefore from a dry run of this same change. Refused unless the note, its folder, its text, and the table or new rows still match it"
                ),
                "linkify": .boolean(
                    description:
                        "Turn web and mail addresses in the text into links (default true). A bare domain such as example.com is not linked. false keeps plain text",
                    default: true
                ),
                "expectedContentHash": hashHelp,
            ],
            required: ["action", "id"],
            defaults: defaults,
            attachmentGuard: attachmentGuard
        )
    }

    static func link(defaults: UserDefaults) -> Tool {
        make(
            name: "notes_link",
            title: "Note Links",
            description:
                "Links between notes, and web links. Actions: get (the note's notes://showNote link, for Mac and iPhone), list (the links to other notes inside a note), insert (add a link chip to another note, at the end or after a paragraph), insert_section (add a chip that links to one heading or paragraph of a note: by heading, by paragraphId, or its first heading with neither), and insert_url (add a web address at the end as a link card, with a preview that iMCP+ fetches from the web; if it can't, the address is added as a text link and cardNote says so). To link words inside text, write the address in the text with another write tool. To guard a change, pass expectedContentHash (of the note, not the target), folderIdentifier, or the revisionBefore that a dryRun returned. A dry run also refuses a missing or ambiguous paragraph, heading, or target, and works while Allow tools that make changes is off. Changes are read back and need Allow tools that make changes.",
            properties: [
                "action": actions(["get", "list", "insert", "insert_url", "insert_section"]),
                "id": .string(description: idHelp),
                "target": .string(
                    description:
                        "insert: the note to link to. insert_section: the note that holds the section (default: this note). Same forms as id"
                ),
                "label": .string(
                    description:
                        "The link's visible text, for insert (default: the target's title) or insert_url with card false (default: the address)"
                ),
                "url": .string(
                    description:
                        "insert_url: an http or https address, or with card false any scheme but about, blob, data, file, filesystem and javascript"
                ),
                "card": .boolean(
                    description:
                        "insert_url: make a link card (default true). false adds a line of text that is a link",
                    default: true
                ),
                "afterMatch": .string(
                    description:
                        "insert, or insert_url with card false: the whole visible text of the paragraph to put the link right after, instead of at the end. Refused if none or several match"
                ),
                "heading": .string(
                    description:
                        "insert_section: the text of the target's heading or subheading (exact, else the one containing it)"
                ),
                "paragraphId": .string(
                    description: "insert_section, instead of heading: the target paragraph's UUID"
                ),
                "position": .string(
                    description:
                        "insert_section: end (default) or below_title (under the title and any section chips there)",
                    default: .string("end"),
                    enum: [.string("end"), .string("below_title")]
                ),
                "clearExistingSectionLinks": .boolean(
                    description: "insert_section: first remove the note's existing section-link chips",
                    default: false
                ),
                "targetFolderIdentifier": .string(
                    description:
                        "insert_section into another note, where it is required: the folder that note must still be in, by its @id or x-coredata:// id"
                ),
                "expectedContentHash": hashHelp,
                "folderIdentifier": .string(description: folderGuardHelp),
                "scopeGuard": scopeGuardSchema,
                "dryRun": .boolean(
                    description:
                        "insert, insert_url, insert_section: preview without writing; the result carries revisionBefore",
                    default: false
                ),
                "revisionBefore": .string(
                    description:
                        "The revisionBefore from a dry run of this same change. Refused unless the note, its folder, its text, and the arguments still match it. A section link into another note is also held to that note's folder and text"
                ),
            ],
            required: ["action", "id"],
            defaults: defaults
        )
    }

    static func storedTranscript(defaults: UserDefaults) -> Tool {
        make(
            name: "notes_stored_transcript",
            title: "Read Stored Transcripts",
            description:
                "Read the transcripts that Apple Notes already stored for a note's voice recordings (null, with needsTranscription, when there is none yet). This does not run speech recognition. Requires Private Notes features.",
            properties: [
                "id": .string(description: idHelp),
                "attachmentIdentifier": .string(
                    description: "Read only this audio attachment, by its identifier from notes_attachments"
                ),
            ],
            required: ["id"],
            readOnly: true,
            defaults: defaults
        )
    }

    static func drawings(defaults: UserDefaults) -> Tool {
        make(
            name: "notes_list_drawings",
            title: "Read Note Drawings",
            description:
                "Read a note's classic (PencilKit) and Paper drawings as vector strokes and SVG, in body order. Classic drawings decode in full. For a Paper drawing, svg holds strokes only. To also get its shapes (shapesSvg) and a PDF of the whole drawing (pdfBase64), read it alone with attachmentIdentifier. The shapes are placed on the PDF's page, which need not match the strokes' coordinates, and shapesIncomplete marks a PDF with content that is not read as a shape. notes_attachment_image returns the picture Notes keeps of a drawing. Requires Private Notes features.",
            properties: [
                "id": .string(description: idHelp),
                "attachmentIdentifier": .string(
                    description:
                        "Read only this drawing, by its identifier from notes_structure's objects"
                ),
            ],
            required: ["id"],
            readOnly: true,
            defaults: defaults
        )
    }

    static func syncNudge(defaults: UserDefaults) -> Tool {
        make(
            name: "notes_sync_nudge",
            title: "Nudge Notes Sync",
            description:
                "Ask Notes to upload now the notes that wait to upload, or only the ones in ids. Notes saves each one by moving it into the folder it is already in, which changes no text, and the tool then checks until none is pending or timeout passes. verified is true only when nothing is left pending; notes that still wait are listed under pending. Refused when Notes is not running (its next launch uploads everything) or when the pending notes cannot be read. Needs Private Notes features and Allow tools that make changes.",
            properties: [
                "ids": .array(
                    description:
                        "Only nudge these notes, up to 200",
                    items: .string()
                ),
                "timeout": .integer(
                    description: "Seconds to wait for the uploads to finish",
                    default: .int(120),
                    minimum: 1,
                    maximum: 600
                ),
                "wait": .integer(
                    description:
                        "Seconds to wait before the first check",
                    default: .int(3),
                    minimum: 0,
                    maximum: 60
                ),
            ],
            required: [],
            defaults: defaults
        )
    }

    static func syncPush(defaults: UserDefaults) -> Tool {
        make(
            name: "notes_sync_push",
            title: "Relaunch Notes to Sync",
            description:
                "Quit and relaunch the Notes app so its launch-time sync picks up changes written outside Notes. This quits Notes.app gracefully and relaunches it hidden: Notes windows close and reopen, and unsaved editing can be lost if Notes cannot save it on quit. Ask the person before using it. It never forces Notes to quit. When Notes is not running, it launches Notes in the background instead. uploadVerified is always false, because a relaunch doesn't prove that any upload finished: check the change on another device before calling it synced. A folder in verifyFolder or verifyFolders that is not in the Notes database, matches more than one, or is in another account is refused before Notes is quit. Afterwards folderVerification says whether the running app shows each folder (adoptedByNotes), which doesn't prove an upload either; one not shown within timeout makes verified false. Needs Private Notes features and Allow tools that make changes.",
            properties: [
                "timeout": .integer(
                    description:
                        "Seconds that each wait may take: for Notes to quit, to relaunch, and to show a verified folder",
                    default: .int(60),
                    minimum: 1,
                    maximum: 600
                ),
                "verifyFolder": .string(
                    description:
                        "One folder to verify after the relaunch, by its @id from notes_folders, its exact name, or a path such as Parent/Child. Not with verifyFolders"
                ),
                "verifyFolders": .array(
                    description:
                        "Several folders to verify, up to 200, in the same forms. Not with verifyFolder",
                    items: .string()
                ),
                "account": .string(
                    description:
                        "The account the folders to verify are in, such as iCloud"
                ),
            ],
            required: [],
            destructive: true,
            defaults: defaults
        )
    }

    static func appendRich(defaults: UserDefaults) -> Tool {
        make(
            name: "notes_append_rich",
            title: "Append to Note Without Rewriting It",
            description:
                "Append text to a note through Notes' own editor, so its checklists, tags, tables, links and attachments are kept (notes_append rewrites the whole body). Pass content or blocks. The write is refused unless expectedContentHash, or revisionBefore from a dryRun of this tool, still matches the note; unguarded: true skips that check. The result is read back, and attachmentsPreserved says whether every attachment is as it was. Needs Allow tools that make changes; a dry run works while they are off.",
            properties: [
                "id": .string(description: idHelp),
                "content": .string(description: "The text to append. Pass content or blocks, not both"),
                "blocks": .array(
                    description:
                        "Blocks instead of content, saved in one change: objects with a type (body, heading, subheading, quote, code, bulleted, dashed, numbered, checklist, divider, link, table) and text or runs, items, or rows as that type takes. A link block makes a link card unless its linkMode is raw or hyperlink. A run {\"noteLink\": UUID} becomes a link chip that shows that note's title. Attachment and title blocks are refused",
                    items: .object(properties: [:], additionalProperties: true)
                ),
                "format": .string(
                    description: "How content is written. Leave it out with blocks",
                    default: .string("plaintext"),
                    enum: [.string("plaintext"), .string("markdown")]
                ),
                "position": .string(
                    description:
                        "Add after the existing body (end, the same as append) or below the title (start, the same as prepend)",
                    default: .string("end"),
                    enum: [.string("end"), .string("start"), .string("append"), .string("prepend")]
                ),
                "linkify": .boolean(
                    description:
                        "Turn web and mail addresses in the text into links (default true). A bare domain such as example.com is not linked. false keeps plain text",
                    default: true
                ),
                "expectedContentHash": hashHelp,
                "folderIdentifier": .string(description: folderGuardHelp),
                "scopeGuard": scopeGuardSchema,
                "dryRun": .boolean(
                    description:
                        "Preview without writing; the result carries revisionBefore",
                    default: false
                ),
                "revisionBefore": .string(
                    description:
                        "The revisionBefore from a dry run of this append. Refused unless the note, its folder, its text, its revision, and its attachments still match it"
                ),
                "preserveAttachments": .boolean(
                    description:
                        "Refuse the append when the note's existing attachments can't be read first, and check afterwards that they are unchanged. With blocks, only text and inline hyperlinks are accepted then",
                    default: false
                ),
                "unguarded": .boolean(
                    description:
                        "Write without the expectedContentHash or revisionBefore check. Not with dryRun, revisionBefore, or expectedContentHash",
                    default: false
                ),
                "requireNonSystemPaper": .boolean(
                    description:
                        "Refuse the append when the note is a Quick Note",
                    default: false
                ),
            ],
            required: [],
            defaults: defaults
        )
    }

    private static let anchorHelp: JSONSchema =
        .object(
            description:
                "A paragraph: index, from 0, or containing, text that exactly one paragraph contains",
            properties: [
                "index": .integer(minimum: 0),
                "containing": .string(),
            ],
            additionalProperties: false
        )

    private static let matchHelp: JSONSchema =
        .object(
            description:
                "Text to find, which must match once unless occurrence is given",
            properties: [
                "find": .string(),
                "in_paragraph": anchorHelp,
                "occurrence": .integer(description: "Which match of find to take, from 1", minimum: 1),
            ],
            required: ["find"],
            additionalProperties: false
        )

    static func edit(
        defaults: UserDefaults,
        editor: any NotesEditing = NotesEditingUnavailable(),
        attachmentGuard: NotesAttachmentGuard = .unreadable
    ) -> Tool {
        let edit: JSONSchema = .object(
            description: "One edit. op decides which other properties it takes, and any other is refused",
            properties: [
                "op": .string(
                    description:
                        "replace_text (find or range, with), delete_text (find or range), insert_text (text and one of before, after, start_of_paragraph, end_of_paragraph, offset), replace_paragraph (paragraph, with), delete_paragraph (paragraph, through), delete_range (from, to, keep_attachments), insert_paragraphs (paragraphs, position), set_checked (paragraph, checked), set_style (paragraph, style, clear_bold), format_text (paragraph or whole_note, optional find and occurrence, and bold, italic, underline, strikethrough, highlight or link), set_cell (table or attachment, row, column, text), insert_rows (table or attachment, rows, at), delete_row (table or attachment, and row, or key and value), delete_attachment (attachment), move_attachment (attachment, paragraph, place), insert_attachment (path, or base64 with filename; optional paragraph and place), insert_drawing (svg or drawing), prune_table (orphan_attachment, visible_table). The last eight go alone, one per call",
                    enum: NotesEdit.opProperties.keys.sorted().map { .string($0) }
                ),
                "find": .string(description: "The text to find"),
                "in_paragraph": anchorHelp,
                "occurrence": .integer(
                    description: "replace_text and delete_text: which match to take, from 1",
                    minimum: 1
                ),
                "range": .array(
                    description:
                        "Instead of find: [start, end] in the note's stored text in UTF-16 units; an attachment is one unit",
                    items: .integer(minimum: 0)
                ),
                "with": .string(description: "The new text, on one line"),
                "text": .string(
                    description:
                        "insert_text: the text to insert, on one line. set_cell: the cell's new text (empty clears it)"
                ),
                "table": .integer(
                    description:
                        "Which of the note's tables, from 0 in text order",
                    minimum: 0
                ),
                "rows": .array(
                    description:
                        "insert_rows: the new rows, each with one cell per column; no tabs or line breaks",
                    items: .array(items: .string())
                ),
                "at": .integer(
                    description: "insert_rows: the row the new rows go before, from 0 (default: after the last row)",
                    minimum: 0
                ),
                "key": .string(
                    description:
                        "delete_row, instead of row: the exact first-cell text of the row to delete. The table must have two columns and be the note's only attachment"
                ),
                "value": .string(
                    description:
                        "delete_row with key: the exact second-cell text of that row (default empty)"
                ),
                "attachment": .string(
                    description:
                        "The attachment's or table's identifier (objects[].identifier from notes_structure), or its x-coredata:// id from notes_list_attachments"
                ),
                "svg": .string(
                    description:
                        "SVG source text, at most 1 MiB, never a file name. A dry run returns svgAnalysis with analysisDigest and requiredLosses, or why it is blocked. An SVG that would lose something is refused until it is called again with allow_svg_loss and svg_analysis_digest from the preview. A dry run with no id analyzes the SVG alone, without a note"
                ),
                "drawing": .object(
                    description:
                        "Instead of svg: an object with strokes and/or shapes. A stroke is {inkType (one of com.apple.ink.pen, pencil, marker, monoline, fountainPen, watercolor, crayon, reed), color {red, green, blue (0 to 255), alpha (0 to 1)}, width, optional opacity, points [{x, y, optional width, optional opacity}]}; a width is a PencilKit size (pen and monoline paint twice it minus 4 points), and sizes too small to show are raised. A shape is {shape (rectangle, roundedRectangle, ellipse, line, star, regularPolygon, chatBubble or arrowShape), frame [x, y, width, height], and optional rotation, fillColor, strokeColor, lineWidth, opacity, cornerRadius, sides, starPoints, innerRadius, startLineMarker/endLineMarker (none or arrow), lineStart/lineEnd}; shapes are saved as strokes",
                    properties: [:],
                    additionalProperties: true
                ),
                "allow_svg_loss": .array(
                    description:
                        "The visible losses to accept, each one named in the preview's requiredLosses",
                    items: .string(enum: NotesEdit.svgLosses.map { .string($0) }),
                    maxItems: 3
                ),
                "svg_analysis_digest": .string(
                    description:
                        "svgAnalysis.analysisDigest from the preview, unchanged. Required to apply an SVG"
                ),
                "orphan_attachment": .string(
                    description:
                        "The identifier (a UUID from notes_structure) of the table that no longer appears in the note's body"
                ),
                "visible_table": .string(
                    description:
                        "The identifier of the table the body shows. The note must hold exactly these two tables"
                ),
                "orphanAttachment": .string(
                    description: "The same as orphan_attachment"
                ),
                "visibleTable": .string(
                    description: "The same as visible_table"
                ),
                "row": .integer(description: "The cell's row, or the row to delete, from 0", minimum: 0),
                "column": .integer(description: "The cell's column, from 0", minimum: 0),
                "place": .string(
                    description:
                        "Put the attachment in its own paragraph before or after paragraph (default after)",
                    enum: ["before", "after"].map { .string($0) }
                ),
                "path": .string(
                    description:
                        "insert_attachment: the absolute path of a file, up to \(NotesAttachmentStaging.maximumPathBytes / 1024 / 1024) MB, inside the attachments folder (\(NotesAttachmentFolder.defaultURL.path)). \(NotesAttachmentFolder.grantedRootsNotice)"
                ),
                "base64": .string(
                    description: "Instead of path: the file's contents, base64 encoded, with filename"
                ),
                "filename": .string(description: "The file's name, with its extension, for base64"),
                "uti": .string(
                    description:
                        "The attachment's type, such as public.png, instead of the one Notes infers"
                ),
                "before": matchHelp,
                "after": matchHelp,
                "start_of_paragraph": anchorHelp,
                "end_of_paragraph": anchorHelp,
                "offset": .integer(description: "insert_text: position in the stored text in UTF-16 units", minimum: 0),
                "paragraph": anchorHelp,
                "through": anchorHelp,
                "from": anchorHelp,
                "to": anchorHelp,
                "keep_attachments": .boolean(
                    description:
                        "delete_range: when the range holds attachments or tables, keep those paragraphs and delete the others, instead of refusing"
                ),
                "checked": .boolean(description: "set_checked: whether the item is done"),
                "style": .string(
                    description:
                        "The paragraph's new style",
                    enum: NotesEdit.paragraphStyleNames.map { .string($0) }
                ),
                "clear_bold": .boolean(
                    description:
                        "set_style: also remove bold from the paragraph's text"
                ),
                "whole_note": .boolean(
                    description:
                        "format_text, instead of paragraph: true to format all of the note's text, its title included. find then looks in the whole note, ignoring case, and occurrence counts there"
                ),
                "bold": .boolean(description: "true for bold, false to remove it"),
                "italic": .boolean(description: "true for italic, false to remove it"),
                "underline": .boolean(description: "true to underline, false to remove it"),
                "strikethrough": .boolean(
                    description: "true to strike through, false to remove it"
                ),
                "link": .anyOf([
                    .string(
                        description:
                            "The address to link the text to, with any scheme except about, blob, data, file, filesystem and javascript (to link to another note, use notes_link). null removes the links on the text"
                    ),
                    .null,
                ]),
                "highlight": .anyOf([
                    .string(
                        description:
                            "A highlight color: Purple, Pink, Orange, Mint or Blue. null removes highlighting"
                    ),
                    .null,
                ]),
                "paragraphs": .array(
                    description: "1 to \(NotesEdit.maxParagraphs) paragraphs to insert",
                    items: .object(
                        properties: [
                            "text": .string(
                                description:
                                    "A line feed starts another paragraph of the same style"
                            ),
                            "style": .string(
                                description:
                                    "Default body",
                                enum: NotesEdit.newParagraphStyleNames.map { .string($0) }
                            ),
                            "checked": .boolean(description: "For a checklist item, whether it is done"),
                        ],
                        required: ["text"],
                        additionalProperties: false
                    )
                ),
                "position": .object(
                    description:
                        "insert_paragraphs: {\"end\": true}, {\"before\": paragraph}, or {\"after\": paragraph}",
                    properties: [
                        "end": .boolean(description: "true for the end of the note"),
                        "before": anchorHelp,
                        "after": anchorHelp,
                    ],
                    additionalProperties: false
                ),
            ],
            required: ["op"],
            additionalProperties: false
        )
        return make(
            name: NotesEdit.toolName,
            title: "Edit Note In Place",
            description:
                """
                Change part of a note in place and keep everything else byte for byte: links, checklists, tables, drawings, tags, and attachments. Give 1 to \(NotesEdit.maxEdits) edits. The notes guide has more. \
                Preview with dryRun: true, which writes nothing and shows the paragraphs as the edits would leave them, then repeat the call with the revisionBefore it returned, or pass expectedContentHash from notes_get. A write is refused if the note changed since. iMCP+ can't see what someone is typing in the note, so ask them to stop first.
                Text edits (replace_text, delete_text, insert_text, replace_paragraph, delete_paragraph, delete_range, insert_paragraphs, set_checked) apply in order, all or none. index and occurrence count in the note as each edit leaves it, so prefer text anchors, which must match exactly once. New text is one line and takes its neighbor's formatting; use insert_paragraphs for more lines. set_style and format_text (link takes an address, or null to remove its links) change looks only, and apply after the text edits, so their indexes count the edited note.
                An attachment is U+FFFC in a paragraph's text. A text edit never deletes, adds or moves one: keep one U+FFFC in the new text for each one that replace_text or replace_paragraph covers, or the edit is refused. delete_range refuses a range that holds an attachment or table unless keep_attachments is true. A table's paragraph takes neither text nor a style.
                Tables and attachments have eight edits, each alone in its call: set_cell, insert_rows, delete_row, move_attachment, insert_attachment, insert_drawing, delete_attachment (Notes removes the file when it quits) and prune_table (removes a table that the note holds but no longer shows). These need Allow tools that make changes even for a dry run.
                A write first saves the attachment details and what it takes out to iMCP+'s backup folder, then reads the note back. With verified: false the change can still have landed, so read the note and don't repeat it. If an error says that an attachment is missing or still marked for deletion, Notes must not be quit.
                Private Notes features must be on. Writing needs Allow tools that make changes.
                """,
            properties: [
                "id": .string(description: idHelp),
                "expectedContentHash": .string(
                    description:
                        "The contentHash from notes_get. Required for a write unless revisionBefore is passed. A dry run may omit it, and with an old one previews the note as it is now and says so (expectedContentHashMatches)"
                ),
                "folderIdentifier": .string(description: folderGuardHelp),
                "revisionBefore": .string(
                    description:
                        "The revisionBefore from a dry run of this edit, unchanged. Refused unless the note, its folder, its text, and for a table edit the table still match it"
                ),
                "dryRun": .boolean(description: "Plan and preview the edits without writing anything", default: false),
                "linkify": .boolean(
                    description:
                        "Turn web and mail addresses in the text into links (default true). A bare domain such as example.com is not linked. false keeps plain text",
                    default: true
                ),
                "requireNonSystemPaper": .boolean(
                    description:
                        "Refuse the edit when the note is a Quick Note",
                    default: false
                ),
                "scopeGuard": scopeGuardSchema,
                "edits": .array(
                    description:
                        "The edits, in order. A paragraph given by containing is refused if none or several contain the text. Take indexes from a dry run's paragraphs",
                    items: edit,
                    minItems: 1,
                    maxItems: NotesEdit.maxEdits
                ),
                "operations": .array(
                    description:
                        "Edit operations instead of edits: objects with op, a selector, a replacement (exactly one of text, runs or blocks) and expectedCount (default 1), the exact number of matches the note must have. Every match is changed unless the selector's occurrence picks one. Selectors: {kind: text, text, scope: body (default), title or all, match: substring (default) or equals, occurrence}; {kind: blank, style, occurrence}, an empty paragraph of a style, which a replace with empty blocks deletes; {kind: styled, style, occurrence}, which only anchors an insert; {kind: attachment, identifier, expectedUti}, an attachment or table alone in its paragraph, which blocks replace and empty blocks delete. op is replace (the default), insert_after (blocks after the matched paragraph), or trim_line_breaks_before (no replacement: a text selector with match equals and expectedStyle, expectedLineBreaksBefore, and lineBreaksBefore, the smaller number to leave; applying it needs revisionBefore). Runs take bold, italic, underline, strikethrough, highlight, color (#RRGGBB) and link. A text replacement that spans more than one kind of formatting is refused: give runs instead. Blocks are heading, subheading, body, quote, code, bulleted, dashed, numbered, checklist, divider, table (rows of cells), attachment (file: a path that insert_attachment would take, with an optional filename, or base64 with filename; optional uti, the type it must have) and link (linkMode rich, a link card and the default, raw or hyperlink); at most \(NotesEdit.maxEngineObjects) dividers, tables, files and cards per call. A title block goes alone, in place of the whole title. Selectors match the note as it stands, and operations that overlap are refused. So are a noteLink run (use notes_link) and an attachment block from the clipboard (use notes_attach_clipboard). Pass edits or operations, not both",
                    items: .object(properties: [:], additionalProperties: true),
                    minItems: 1,
                    maxItems: 256
                ),
            ],
            required: [],
            defaults: defaults,
            editor: editor,
            attachmentGuard: attachmentGuard
        )
    }

    static func createMarkdown(defaults: UserDefaults) -> Tool {
        make(
            name: "notes_create_markdown",
            title: "Create Note From Markdown",
            description:
                "Create a note from Markdown with Notes' own importer: # becomes the title and headings, - [ ] becomes a real checklist, bold and italic are kept. Markdown that opens with the same heading as title has it taken off; any other opening stays below the title. Pass blocks instead of markdown for literal text, formatted runs, dashed lists, dividers and link cards; the title is then title, or a first title block, and given both, they must match. Attachment blocks are refused. The new note is read back. Needs Allow tools that make changes.",
            properties: [
                "markdown": .string(description: "The note's Markdown"),
                "blocks": .array(
                    description:
                        "Blocks instead of markdown, saved in one change: objects with a type (title, body, heading, subheading, quote, code, bulleted, dashed, numbered, checklist, divider, link, table) and text or runs, items, or rows as that type takes. A link block makes a link card unless its linkMode is raw or hyperlink. A run {\"noteLink\": UUID} becomes a link chip that shows that note's title",
                    items: .object(properties: [:], additionalProperties: true)
                ),
                "title": .string(
                    description:
                        "The note's title, which becomes its first line"
                ),
                "folder": .string(
                    description:
                        "The folder, as Parent/Child, its @id, or its x-coredata:// id. Left out, the account's default folder"
                ),
                "account": .string(
                    description:
                        "Account name, for the default folder or to choose among folders with the same name"
                ),
                "linkify": .boolean(
                    description:
                        "Turn web and mail addresses in the text into links (default true). A bare domain such as example.com is not linked. false keeps plain text",
                    default: true
                ),
                "scopeGuard": NotesOrganizeTools.scopeGuardValue,
            ],
            required: [],
            defaults: defaults
        )
    }

    static func createSmartFolder(defaults: UserDefaults) -> Tool {
        make(
            name: "notes_create_smart_folder",
            title: "Create Smart Folder",
            description:
                "Create a native smart folder in Notes, which collects notes by a query and holds none of its own. queryJSON is the query, for example {\"entity\": \"note\", \"type\": {\"and\": [{\"tag\": \"Coding\"}]}}; a tag filter must name a tag that exists in the destination account, and a folder filter an ordinary folder there. Repeating the same title, destination, and query returns the existing folder unchanged; a same-title folder with a different query is refused. To change an existing smart folder's query, pass repairExisting with its current query (from notes_smart_folders) as ifCurrentQueryJSON; it is refused if the query changed since. The folder is read back. Needs Private Notes features and Allow tools that make changes.",
            properties: [
                "title": .string(description: "The smart folder's title. Required, here or as name"),
                "name": .string(description: "The same as title"),
                "queryJSON": smartFolderQuerySchema,
                "account": .string(
                    description:
                        "The account (name or @id) to put the folder at the root of. Left out, the default account. Not with parent"
                ),
                "parent": .string(
                    description:
                        "The ordinary folder to put it in, by name, Parent/Child path, or @id. Not with account"
                ),
                "repairExisting": .boolean(
                    description:
                        "Replace an existing smart folder's query. Requires ifCurrentQueryJSON",
                    default: false
                ),
                "ifCurrentQueryJSON": smartFolderQuerySchema,
                "scopeGuard": NotesOrganizeTools.scopeGuardValue,
            ],
            required: [],
            defaults: defaults
        )
    }

    static func deleteSmartFolder(defaults: UserDefaults) -> Tool {
        make(
            name: "notes_delete_smart_folder",
            title: "Delete Smart Folder",
            description:
                "Delete one empty native smart folder, in two guarded steps. Copy the guards from a fresh notes_smart_folders row and call with dryRun, which deletes nothing and returns revisionBefore. Then pass the same guards with that as ifRevision; it is refused if anything changed since the dry run. Ordinary folders, and smart folders holding child folders or notes, are refused. The delete is read back. Needs Private Notes features; a dry run works while changes are off, the delete needs Allow tools that make changes.",
            properties: [
                "identifier": .string(
                    description:
                        "The smart folder's @id or x-coredata:// id from notes_smart_folders. Required, here or as id"
                ),
                "id": .string(description: "The same as identifier"),
                "ifTitle": .string(
                    description: "Its exact current name in notes_smart_folders. Required"
                ),
                "ifCurrentQueryJSON": smartFolderQuerySchema,
                "ifAccountIdentifier": .string(
                    description:
                        "The @id, from notes_accounts, of the account it is in. Required"
                ),
                "ifParentIdentifier": .string(
                    description:
                        "Its current parentFolder @id from notes_smart_folders. Required unless ifRoot"
                ),
                "ifRoot": .boolean(
                    description:
                        "The smart folder has no parentFolder and must be at the account root. Not with ifParentIdentifier",
                    default: false
                ),
                "dryRun": .boolean(
                    description: "Delete nothing and return revisionBefore",
                    default: false
                ),
                "ifRevision": .string(
                    description: "The revisionBefore from the dry run. Required to delete"
                ),
            ],
            required: [],
            destructive: true,
            defaults: defaults
        )
    }

    static func deleteFolder(defaults: UserDefaults) -> Tool {
        make(
            name: "notes_delete_folder",
            title: "Delete Folder",
            description:
                "Delete one empty ordinary folder, in two guarded steps. Copy the guards from a fresh notes_folders row and call with dryRun, which deletes nothing and returns revisionBefore. Then pass the same guards with that as ifRevision; it is refused if anything changed since the dry run. Recently Deleted, smart folders, system and default folders, shared folders, and folders holding notes or child folders are refused; move or delete the contents first. The delete is read back. Needs Private Notes features; a dry run works while changes are off, the delete needs Allow tools that make changes.",
            properties: [
                "identifier": .string(
                    description:
                        "The folder's @id or x-coredata:// id from notes_folders. Required, here or as id"
                ),
                "id": .string(description: "The same as identifier"),
                "ifTitle": .string(
                    description: "Its exact current name in notes_folders. Required"
                ),
                "ifAccountIdentifier": .string(
                    description:
                        "The @id, from notes_accounts, of the account it is in. Required"
                ),
                "ifParentIdentifier": .string(
                    description:
                        "Its current parentFolder @id from notes_folders. Required unless ifRoot"
                ),
                "ifRoot": .boolean(
                    description:
                        "The folder has no parentFolder and must be at the account root. Not with ifParentIdentifier",
                    default: false
                ),
                "dryRun": .boolean(
                    description: "Delete nothing and return revisionBefore",
                    default: false
                ),
                "ifRevision": .string(
                    description: "The revisionBefore from the dry run. Required to delete"
                ),
            ],
            required: [],
            destructive: true,
            defaults: defaults
        )
    }
}

/// MCP arguments as plain JSON values, which is what the pure layer validates.
enum NotesPrivateArguments {
    static func plain(_ arguments: [String: Value]) throws -> [String: Any] {
        let data = try JSONEncoder().encode(arguments)
        return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
    }

    /// A result as an MCP value.
    static func value(_ object: [String: Any]) throws -> Value {
        let data = try JSONSerialization.data(withJSONObject: object)
        return try JSONDecoder().decode(Value.self, from: data)
    }
}
