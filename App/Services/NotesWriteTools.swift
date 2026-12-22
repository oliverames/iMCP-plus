import Foundation
import JSONSchema
import MCP

/// Runs the script that changes the Notes app.
///
/// The Notes service uses the Notes app through `NSAppleScript`;
/// tests use a stand-in that sends nothing.
protocol NotesScriptRunning: Sendable {
    /// Runs `subroutine` of the script `source`, and returns the strings of the list that it returns.
    func run(_ source: String, calling subroutine: NSAppleScript.Subroutine) async throws -> [String]
}

/// Runs the script in the Notes app, which asks the person to allow it the first time.
struct AppleNotesScriptRunner: NotesScriptRunning {
    /// The strings of a list reply. An item that has no text, such as `missing value`, is an empty string,
    /// so that the items that follow it keep their places (a handler's fields are read by position).
    static func strings(of result: NSAppleEventDescriptor) -> [String] {
        guard result.descriptorType == typeAEList else { return [] }
        return (0 ..< result.numberOfItems).map { result.atIndex($0 + 1)?.stringValue ?? "" }
    }

    func run(_ source: String, calling subroutine: NSAppleScript.Subroutine) async throws -> [String] {
        do {
            let result = try await NSAppleScript.execute(source, calling: subroutine, in: "com.apple.Notes")
            return Self.strings(of: result)
        } catch let error as NSAppleScript.ExecutionError {
            if error.number == Int(errAEEventNotPermitted) {
                throw NotesWriteError.automationDenied
            }
            // The script raises 4007 when a note changed after it was read.
            if error.number == 4007 {
                throw NotesWriteError.stale
            }
            // iMCP+'s own scripts raise these before they change anything.
            if let number = error.number, NotesScriptRefusal.numbers.contains(number) {
                throw NotesScriptRefusal(message: error.message)
            }
            throw NotesWriteError.scriptFailed(error.message)
        }
    }
}

/// The tools that create notes and folders.
///
/// They only add to the Notes app: nothing they do changes or removes what is already there.
/// The Notes service's "Allow tools that make changes" setting decides whether clients are offered them (see `NotesService.writesEnabledByDefault`).
enum NotesWriteTools {
    /// The Notes-only setting that "Allow tools that make changes" replaced. `ServiceWrites.migrateLegacySettings` moves it.
    static let settingKey = ServiceWrites.legacyNotesKey

    static let toolNames: Set<String> = ["notes_create", "notes_create_folder"]

    /// The `linkify` argument that the tools which write text through scripting share.
    static let linkifyValue: JSONSchema = .boolean(
        description:
            "Make web and mail addresses in the text into links that open when tapped (default true). Notes links an address by itself only while someone types it. A bare domain such as example.com is not linked. Pass false to keep the addresses as plain text",
        default: true
    )

    static var isEnabledInSettings: Bool {
        writesEnabled(in: .standard)
    }

    /// Whether "Allow tools that make changes" is on for Notes in `defaults`.
    static func writesEnabled(in defaults: UserDefaults) -> Bool {
        ServiceWrites.isEnabled(serviceID: ServiceWrites.notesServiceID, defaultValue: false, defaults: defaults)
    }

    /// Turns "Allow tools that make changes" for Notes on or off in `defaults`. Used by tests and the DEBUG self-test.
    static func setWritesEnabled(_ isEnabled: Bool, in defaults: UserDefaults) {
        ServiceWrites.setEnabled(isEnabled, serviceID: ServiceWrites.notesServiceID, defaults: defaults)
    }

    /// Throws unless `isEnabled`, so that a tool changes nothing while the setting is off.
    static func requireEnabled(_ isEnabled: Bool) throws {
        guard isEnabled else { throw NotesWriteError.writesDisabled }
    }

    /// The tools. They run only while the service's "Allow tools that make changes" setting is on, which `Service.call` checks.
    static func tools(
        runner: any NotesScriptRunning,
        mapper: any NotesIDMapping,
        rich: NotesRichRewrite? = nil,
        folderTree: any NotesFolderTreeReading = NoNotesFolderTree(),
        scopeCheck: @escaping NotesScopeCheck = NotesOrganizeTools.liveScopeCheck
    ) -> [Tool] {
        [
            Tool(
                name: "notes_create",
                description:
                    "Create a note in the Notes app. The title becomes the note's first line, and the body follows it. The note goes in the account's default folder unless a folder is given. Creating a note never changes existing notes. The result's identifier is the note's UUID (when the Notes database can be read) and scriptIdentifier is the Notes app's id; every Notes tool accepts either. Notes keeps less than Markdown can say: a link becomes its text followed by its address, which is made a tappable link unless linkify is false, a checklist becomes bullets that start with ☐ or ☑, and a numbered list becomes lines that start with their numbers. With macPath or dataBase64, the file is attached to the new note before it reports back, and the result carries attachmentIdentifier with sha256 and size; if attaching fails the note still exists and the result carries attachmentError instead of failing. Allowed only while \"Allow tools that make changes\" is on in iMCP+'s Notes settings.",
                inputSchema: .object(
                    properties: [
                        "title": .string(
                            description:
                                "The note's title, on one line, up to \(NotesWriteInput.maximumTitleLength) characters"
                        ),
                        "body": .string(
                            description:
                                "The note's contents, written in the given format, up to \(NotesWriteInput.maximumBodyLength) characters. Leave it out for a note with only a title"
                        ),
                        "format": .string(
                            description:
                                "How the body is written: plaintext shows it as written, and markdown converts it",
                            default: .string(NotesContentFormat.plaintext.rawValue),
                            enum: NotesContentFormat.allCases.map { .string($0.rawValue) }
                        ),
                        "folder": .string(
                            description:
                                "The folder for the note, written as Parent/Child for a folder inside another, or its @id (UUID, or a stored identifier such as DefaultFolder-CloudKit) or x-coredata:// id from notes_folders. Folder names can't contain \"/\". Leave it out for the account's default folder. Recently Deleted and smart folders are refused"
                        ),
                        "account": .string(
                            description:
                                "The name of the account that holds the folder, such as iCloud. Leave it out for the default account"
                        ),
                        "createMissingFolders": .boolean(
                            description:
                                "Create the folders of the path that don't exist. Without this, a folder that doesn't exist is an error",
                            default: false
                        ),
                        "linkify": NotesWriteTools.linkifyValue,
                        "macPath": .string(
                            description:
                                "Attach this file to the new note: its absolute path, up to \(NotesAttachmentStaging.maximumPathBytes / 1024 / 1024) MB, inside the attachments folder (\(NotesAttachmentFolder.defaultURL.path)). \(NotesAttachmentFolder.grantedRootsNotice) Give macPath or dataBase64, not both"
                        ),
                        "mac_path": .string(
                            description: "The same path as macPath, under the spelling the Notes engine took."
                        ),
                        "dataBase64": .string(
                            description: "Attach this file instead: its contents, base64 encoded, with filename"
                        ),
                        "data_base64": .string(
                            description: "The same contents as dataBase64, under the spelling the Notes engine took."
                        ),
                        "filename": .string(
                            description: "The attached file's name, with its extension, for dataBase64 contents"
                        ),
                        "uti": .string(
                            description:
                                "The attachment's type, such as public.png, instead of the one Notes infers from the file. Needs Private Notes features"
                        ),
                        "scopeGuard": NotesOrganizeTools.scopeGuardValue,
                    ],
                    required: ["title"],
                    additionalProperties: false
                ),
                annotations: .init(
                    title: "Create Note",
                    readOnlyHint: false,
                    destructiveHint: false,
                    openWorldHint: false
                )
            ) { arguments in
                let folderText = try string("folder", in: arguments)
                let createMissing = try bool("createMissingFolders", in: arguments) ?? false
                var request = try NotesNoteRequest(
                    title: try requiredString("title", in: arguments),
                    body: try string("body", in: arguments) ?? "",
                    format: try format(in: arguments),
                    folder: nil,
                    account: try string("account", in: arguments),
                    createMissingFolders: createMissing,
                    linkify: try bool("linkify", in: arguments) ?? true
                )
                let account = request.account
                // A folder named by an identifier is created in through its scripting id, which a path can't
                // name when folder names repeat or contain "/".
                var destination: (path: NotesFolderPath, folderID: String?) = (NotesFolderPath(components: []), nil)
                if let folderText {
                    destination = try await NotesOrganizeInput.resolvedMove(
                        try NotesOrganizeInput.moveTarget(folderText),
                        account: account,
                        allowMissingLeaves: createMissing,
                        mapper: mapper,
                        runner: runner
                    )
                    if destination.folderID != nil, createMissing {
                        throw NotesWriteError.invalid("createMissingFolders can't be used with a folder id")
                    }
                    request.folder = destination.path
                }
                var checked = NotesDestinationGuard.Checked()
                if folderText != nil {
                    checked = try await NotesDestinationGuard.check(
                        destination,
                        account: account,
                        purpose: .create,
                        runner: runner,
                        folderTree: folderTree
                    )
                }
                if let scope = try NotesOrganizeTools.scopeGuard(in: arguments) {
                    // The note is created by the id of the folder that was checked, unless that folder is still to be made.
                    let target: (created: String?, checked: [String])
                    if folderText == nil {
                        let folderID = try await defaultFolderID(account: account, runner: runner)
                        target = (folderID, [folderID])
                    } else if createMissing, checked.folderID == nil {
                        target = try await existingAncestor(of: destination.path, account: account, runner: runner)
                    } else {
                        let folderID = try NotesOrganizeTools.scopeDestination(checked, path: destination.path)
                        target = (folderID, [folderID])
                    }
                    try await NotesOrganizeTools.checkScope(
                        scope,
                        notes: [],
                        requireNamed: false,
                        destinations: target.checked,
                        check: scopeCheck
                    )
                    destination.folderID = target.created
                }
                let result: [String]
                if let folderID = destination.folderID {
                    result = try await runner.run(
                        NotesOrganizeScripts.source,
                        calling: NotesOrganizeScripts.createNote(inFolder: folderID, bodyHTML: request.bodyHTML)
                    )
                } else {
                    result = try await runner.run(NotesScripts.source, calling: NotesScripts.createNote(request))
                }
                guard result.count >= 4 else {
                    throw NotesWriteError.scriptFailed("Notes returned an unexpected answer")
                }
                var object: [String: Value] = [
                    "@context": "https://schema.org",
                    "@type": "NoteDigitalDocument",
                    "scriptIdentifier": .string(result[0]),
                    "name": .string(result[1]),
                    "folder": .string(result[2]),
                    "account": .string(result[3]),
                ]
                // The database can lag behind Notes by a moment, so the lookup waits a little.
                let uuids = await mapper.uuids(forResultIDs: [result[0]], awaitingNew: true)
                object.merge(NotesIdentifiers.fields(result[0], uuids: uuids)) { $1 }
                if object["identifier"] == nil {
                    object["description"] = .string(Self.unresolvedNote)
                }
                // Attach before reporting back, as the engine's create-with-attachment does in one
                // save: the note exists from here on, so a failed attach is reported on it, not thrown.
                let givenAttachPath = try aliasedString(["macPath", "mac_path"], in: arguments)
                let encodedAttach = try aliasedString(["dataBase64", "data_base64"], in: arguments)
                if givenAttachPath != nil || encodedAttach != nil {
                    let uti = try string("uti", in: arguments)
                    var cleanup: URL?
                    do {
                        let attachPath: String
                        if let givenAttachPath {
                            guard encodedAttach == nil else {
                                throw NotesWriteError.invalid("Give macPath or dataBase64, not both")
                            }
                            let absolute = try NotesOrganizeInput.validatedPath(givenAttachPath, called: "path")
                            let file = try NotesAttachmentFolder.attachable(absolute)
                            attachPath = file.path
                            cleanup = file.cleanup
                        } else if let encodedAttach {
                            let staged = try NotesAttachmentStaging.stage(
                                base64: encodedAttach,
                                filename: try requiredString("filename", in: arguments)
                            )
                            attachPath = staged.path
                            cleanup = staged.deletingLastPathComponent()
                        } else {
                            attachPath = ""
                        }
                        let digest = try NotesAttachmentStaging.digest(
                            of: URL(fileURLWithPath: attachPath),
                            limit: givenAttachPath == nil
                                ? NotesAttachmentStaging.maximumBytes : NotesAttachmentStaging.maximumPathBytes
                        )
                        let fields = try await NotesAttach.add(
                            id: result[0],
                            path: attachPath,
                            encoded: encodedAttach.map { ($0, URL(fileURLWithPath: attachPath).lastPathComponent) },
                            uti: uti,
                            runner: runner,
                            rich: rich
                        )
                        object["attachmentIdentifier"] = .string(fields.first ?? "")
                        if let name = fields.dropFirst().first {
                            object["attachmentName"] = .string(name)
                        }
                        object["sha256"] = .string(digest.sha256)
                        object["size"] = .int(digest.bytes)
                    } catch {
                        object["attachmentError"] = .string(error.localizedDescription)
                    }
                    cleanup.map { try? FileManager.default.removeItem(at: $0) }
                }
                NoteCard.show(
                    title: result[1],
                    html: request.bodyHTML,
                    folder: result[2],
                    account: result[3],
                    status: "Created"
                )
                return Value.object(object)
            },

            Tool(
                name: "notes_create_folder",
                description:
                    "Create a folder in the Notes app, at the top level of an account or inside a folder that exists. It is an error if the parent already has a folder with that name. The result's identifier is the folder's UUID (when the Notes database can be read) and scriptIdentifier is the Notes app's id. Allowed only while \"Allow tools that make changes\" is on in iMCP+'s Notes settings.",
                inputSchema: .object(
                    properties: [
                        "name": .string(
                            description:
                                "The new folder's name, up to \(NotesFolderPath.maximumNameLength) characters, without \"/\""
                        ),
                        "parent": .string(
                            description:
                                "The folder that holds the new one, written as Parent/Child for a folder inside another, or as its @id or x-coredata:// id from notes_folders. It must exist. Leave it out for the top level of the account"
                        ),
                        "account": .string(
                            description:
                                "The name of the account that holds the folder, such as iCloud. Leave it out for the default account"
                        ),
                        "scopeGuard": NotesOrganizeTools.scopeGuardValue,
                    ],
                    required: ["name"],
                    additionalProperties: false
                ),
                annotations: .init(
                    title: "Create Note Folder",
                    readOnlyHint: false,
                    destructiveHint: false,
                    openWorldHint: false
                )
            ) { arguments in
                let parentText = try string("parent", in: arguments)
                let accountText = try string("account", in: arguments)
                var parentValue = parentText
                // A parent named by its identifier (as the Notes engine's notes_mkfolder takes it)
                // is turned into its real path through the account's folder tree, which the
                // create-folder script walks.
                if let parentText,
                    let target = try? NotesOrganizeInput.moveTarget(parentText),
                    case .folder(let reference) = target
                {
                    parentValue = try await NotesFolderResolver.components(
                        forReference: reference,
                        account: accountText,
                        runner: runner,
                        mapper: mapper
                    ).joined(separator: "/")
                }
                let request = try NotesFolderRequest(
                    name: try requiredString("name", in: arguments),
                    parent: parentValue,
                    account: accountText
                )
                let resolved = try await request.resolvingParent(runner: runner)
                if let scope = try NotesOrganizeTools.scopeGuard(in: arguments) {
                    var destinations: [String] = []
                    if !resolved.parent.components.isEmpty {
                        let parent = try await existingAncestor(
                            of: resolved.parent,
                            account: resolved.account,
                            runner: runner
                        )
                        destinations = [
                            try NotesOrganizeTools.scopeDestination(
                                NotesDestinationGuard.Checked(folderID: parent.created),
                                path: resolved.parent
                            )
                        ]
                    }
                    try await NotesOrganizeTools.checkScope(
                        scope,
                        notes: [],
                        requireNamed: false,
                        destinations: destinations,
                        check: scopeCheck
                    )
                }
                let result = try await runner.run(NotesScripts.source, calling: NotesScripts.createFolder(resolved))
                guard result.count >= 3 else {
                    throw NotesWriteError.scriptFailed("Notes returned an unexpected answer")
                }
                var object: [String: Value] = [
                    "@context": "https://schema.org",
                    "@type": "Collection",
                    "scriptIdentifier": .string(result[0]),
                    "name": .string(result[1]),
                    "account": .string(result[2]),
                ]
                let uuids = await mapper.uuids(forResultIDs: [result[0]], awaitingNew: true)
                object.merge(NotesIdentifiers.fields(result[0], uuids: uuids)) { $1 }
                if object["identifier"] == nil {
                    object["description"] = .string(Self.unresolvedFolder)
                }
                return Value.object(object)
            },
        ]
    }

    // MARK: - The folder a scope guard is held to

    /// The scripting id of the default folder of `account` (the default account when nil), where a note without a folder
    /// goes. Throws when it can't be read, because the guard then can't be checked.
    private static func defaultFolderID(account: String?, runner: any NotesScriptRunning) async throws -> String {
        let fields: [String]
        do {
            fields = try await runner.run(
                NotesOrganizeScripts.source,
                calling: NotesOrganizeScripts.defaultFolder(account: account)
            )
        } catch let error as CancellationError {
            throw error
        } catch {
            throw NotesWriteError.invalid(
                "the account's default folder could not be read to check scopeGuard (\(error.localizedDescription)). Nothing was created."
            )
        }
        guard let folderID = fields.first, !folderID.isEmpty else {
            throw NotesWriteError.invalid(
                "the account's default folder could not be read to check scopeGuard. Nothing was created. Pass folder to name one."
            )
        }
        return folderID
    }

    /// The deepest folder of `path` that exists, in which the rest of the path will be made. Its chain is the one that
    /// matters to a guard. `checked` is empty when no part of the path exists, since the folders are then made at the
    /// top of the account, inside no folder; `created` is set only when the whole path turns out to exist.
    ///
    /// Names are compared exactly, as the script that makes the missing folders compares them.
    static func existingAncestor(
        of path: NotesFolderPath,
        account: String?,
        runner: any NotesScriptRunning
    ) async throws -> (created: String?, checked: [String]) {
        let folders: [NotesScriptFolder]
        do {
            folders = try NotesScriptFolder.list(
                from: try await runner.run(
                    NotesOrganizeScripts.source,
                    calling: NotesOrganizeScripts.listFolders(account: account)
                )
            )
        } catch let error as CancellationError {
            throw error
        } catch {
            throw NotesWriteError.invalid(
                "the account's folders could not be read to check scopeGuard (\(error.localizedDescription)). Nothing was changed."
            )
        }
        // Every account has at least its default folder, so an empty list is not an answer.
        guard !folders.isEmpty else {
            throw NotesWriteError.invalid(
                "the account's folders could not be read to check scopeGuard. Nothing was changed."
            )
        }
        let entries = folders.map { NotesFolderResolver.Entry(id: $0.id, name: $0.name, parentID: $0.parentID) }
        let paths = entries.map { (id: $0.id, components: NotesFolderResolver.components(of: $0, in: entries)) }
        for length in stride(from: path.components.count, to: 0, by: -1) {
            let prefix = Array(path.components.prefix(length))
            let found = paths.filter { $0.components == prefix }
            guard found.count <= 1 else {
                throw NotesWriteError.invalid(
                    "\"\(prefix.joined(separator: "/"))\" matches more than one folder, so scopeGuard could not be checked. Nothing was changed."
                )
            }
            if let folder = found.first {
                return (length == path.components.count ? folder.id : nil, [folder.id])
            }
        }
        return (nil, [])
    }

    private static let unresolvedNote =
        "The note was created. Its UUID could not be found in the Notes database yet, so only scriptIdentifier is given; the tools take it too, and notes_fetch finds the UUID later."
    private static let unresolvedFolder =
        "The folder was created. Its UUID could not be found in the Notes database yet, so only scriptIdentifier is given; notes_folders finds the UUID later."

    // MARK: - Arguments

    private static func string(_ name: String, in arguments: [String: Value]) throws -> String? {
        guard let value = arguments[name], !value.isNull else { return nil }
        guard let string = value.stringValue else {
            throw NotesWriteError.invalid("\(name) must be a string")
        }
        return string
    }

    private static func requiredString(_ name: String, in arguments: [String: Value]) throws -> String {
        guard let string = try string(name, in: arguments) else {
            throw NotesWriteError.invalid("\(name) is required")
        }
        return string
    }

    private static func bool(_ name: String, in arguments: [String: Value]) throws -> Bool? {
        guard let value = arguments[name], !value.isNull else { return nil }
        guard let bool = value.boolValue else {
            throw NotesWriteError.invalid("\(name) must be true or false")
        }
        return bool
    }

    /// A string under any of its spellings: both given and disagreeing refuses,
    /// so a path can't silently win over the base64 beside it (or the reverse).
    private static func aliasedString(_ names: [String], in arguments: [String: Value]) throws -> String? {
        var agreed: String?
        for name in names {
            guard let value = try string(name, in: arguments) else { continue }
            if let agreed, agreed != value {
                throw NotesWriteError.invalid("Pass \(names.joined(separator: " or ")), not both.")
            }
            agreed = value
        }
        return agreed
    }

    private static func format(in arguments: [String: Value]) throws -> NotesContentFormat {
        guard let name = try string("format", in: arguments) else { return .plaintext }
        guard let format = NotesContentFormat(rawValue: name) else {
            let choices = NotesContentFormat.allCases.map(\.rawValue).joined(separator: ", ")
            throw NotesWriteError.invalid("format must be one of: \(choices)")
        }
        return format
    }
}
