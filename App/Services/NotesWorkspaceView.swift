import Foundation

// The Notes workspace: a page in the conversation that browses and changes notes through the other Notes tools.
// The page is App/Widgets/notes-workspace.html. This file has the tool that opens it, and its settings.

/// How the person set up the workspace page. Kept on this Mac, since a page in a chat can't keep anything itself.
struct NotesWorkspaceSettings: Equatable, Sendable {
    static let key = "notesWorkspaceSettings"
    static let refreshRange = 15 ... 300
    static let startViews = ["library", "all", "pinned", "today", "week", "checklists", "attachments"]

    /// Each choice's allowed values, the default first.
    static let choices: [(name: String, values: [String])] = [
        ("startView", startViews),
        ("listStyle", ["list", "gallery"]),
        ("density", ["comfortable", "compact"]),
        ("noteFont", ["system", "serif", "mono"]),
        ("theme", ["system", "light", "dark"]),
    ]

    private(set) var values: [String: Value]

    static let standard: NotesWorkspaceSettings = {
        var values: [String: Value] = ["defaultFolder": "", "showThumbnails": true, "refreshSeconds": 60]
        for choice in choices { values[choice.name] = .string(choice.values[0]) }
        return NotesWorkspaceSettings(values: values)
    }()

    private init(values: [String: Value]) { self.values = values }

    /// These settings with `changes` made. Throws, naming the setting, when one doesn't exist or can't have that value.
    func setting(_ changes: [String: Value]) throws -> NotesWorkspaceSettings {
        var copy = self
        for (name, value) in changes.sorted(by: { $0.key < $1.key }) {
            if let choice = Self.choices.first(where: { $0.name == name }) {
                guard let text = value.stringValue, choice.values.contains(text) else {
                    throw NotesWriteError.invalid("\(name) must be one of \(choice.values.joined(separator: ", "))")
                }
            } else if name == "defaultFolder" {
                guard let text = value.stringValue, text.count <= 128 else {
                    throw NotesWriteError.invalid("defaultFolder must be a folder's identifier, or empty")
                }
            } else if name == "showThumbnails" {
                guard value.boolValue != nil else {
                    throw NotesWriteError.invalid("showThumbnails must be true or false")
                }
            } else if name == "refreshSeconds" {
                guard let seconds = value.intValue, Self.refreshRange.contains(seconds) else {
                    throw NotesWriteError.invalid("refreshSeconds must be between 15 and 300")
                }
            } else {
                throw NotesWriteError.invalid("the workspace has no setting named \(name)")
            }
            copy.values[name] = value
        }
        return copy
    }

    /// The saved settings. A value that is no longer allowed goes back to its default.
    static func load(from defaults: UserDefaults) -> NotesWorkspaceSettings {
        guard let data = defaults.data(forKey: key),
            let saved = try? JSONDecoder().decode([String: Value].self, from: data)
        else { return .standard }
        return saved.reduce(into: .standard) { settings, item in
            if let changed = try? settings.setting([item.key: item.value]) { settings = changed }
        }
    }

    func save(to defaults: UserDefaults) throws {
        defaults.set(try JSONEncoder().encode(values), forKey: Self.key)
    }
}

enum NotesWorkspaceViewTools {
    /// The views the page can open in. The ones that need more than a name come from the other arguments.
    static let views =
        ["library"] + workspaceListViews.filter { !["folder", "smart", "tag", "search", "day"].contains($0) }

    static func tools(defaults: UserDefaults = .standard) -> [Tool] {
        // UserDefaults is safe to use from any thread, but isn't marked Sendable.
        nonisolated(unsafe) let defaults = defaults
        let page = AppWidget.notesWorkspace.uri
        return [
            Tool(
                name: "notes_open_workspace",
                description:
                    "Open the Notes workspace, a page in the conversation where the user can browse, search, read, edit and organize their notes. Call it when the user asks to open, browse or work through their notes themselves, or to see one note in full. Give at most one of identifier (a note to open), view, tag or query (a search in the Notes query syntax that notes_fetch's structuredQuery takes). It shows the page and returns no notes: to read or find notes for an answer, use notes_read or notes_fetch. A client that can't show pages in a conversation shows nothing.",
                inputSchema: .object(
                    properties: [
                        "identifier": .string(description: "The note to open, by its UUID", maxLength: 128),
                        "view": .string(
                            description: "The list to open; left out, the user's own choice",
                            enum: views.map { .string($0) }
                        ),
                        "tag": .string(description: "Show the notes with this tag, with or without #", maxLength: 256),
                        "query": .string(description: "Show the results of this search", maxLength: 4096),
                    ],
                    additionalProperties: false
                ),
                annotations: .init(title: "Open Notes Workspace", readOnlyHint: true, openWorldHint: false),
                meta: [
                    "ui": ["resourceUri": .string(page)],
                    "ui/resourceUri": .string(page),
                    "openai/outputTemplate": .string(page),
                ]
            ) { arguments in
                [
                    "surface": "notes-workspace",
                    "open": .object(try target(arguments)),
                    "settings": .object(NotesWorkspaceSettings.load(from: defaults).values),
                    "message":
                        "The Notes workspace is open for the user. It holds no notes for you: read them with the other Notes tools.",
                ] as Value
            },

            Tool(
                name: "notes_workspace_settings",
                description:
                    "For the page that notes_open_workspace shows, not for the model: the page calls it when the person changes how it looks.",
                inputSchema: .object(
                    properties: [
                        "set": .object(
                            description: "The settings to change",
                            properties: [:],
                            additionalProperties: true
                        )
                    ],
                    required: ["set"],
                    additionalProperties: false
                ),
                annotations: .init(
                    title: "Change Notes Workspace Settings",
                    readOnlyHint: false,
                    destructiveHint: false,
                    idempotentHint: true,
                    openWorldHint: false
                ),
                meta: AppWidget.cardOnlyMeta
            ) { arguments in
                guard let changes = arguments["set"]?.objectValue else {
                    throw NotesWriteError.invalid("set must be an object")
                }
                let settings = try NotesWorkspaceSettings.load(from: defaults).setting(changes)
                try settings.save(to: defaults)
                return ["settings": .object(settings.values)] as Value
            },
        ]
    }

    /// What the page opens to: a note, or a view with what the view needs.
    static func target(_ arguments: [String: Value]) throws -> [String: Value] {
        let given = ["identifier", "view", "tag", "query"].compactMap { name -> (name: String, text: String)? in
            guard let text = arguments[name]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                !text.isEmpty
            else { return nil }
            return (name, text)
        }
        guard given.count <= 1 else {
            throw NotesWriteError.invalid(
                "give only one of \(given.map(\.name).joined(separator: ", "))"
            )
        }
        guard let (name, text) = given.first else { return [:] }
        switch name {
        case "identifier":
            guard UUID(uuidString: text) != nil else {
                throw NotesWriteError.invalid("identifier must be a note's UUID, as notes_fetch returns it")
            }
            return ["identifier": .string(text)]
        case "view":
            guard views.contains(text) else {
                throw NotesWriteError.invalid("view must be one of \(views.joined(separator: ", "))")
            }
            return ["view": .string(text)]
        case "tag":
            let tag = String(text.drop { $0 == "#" })
            guard !tag.isEmpty else { throw NotesWriteError.invalid("tag must name a tag") }
            return ["view": "tag", "tag": .string(tag)]
        default:
            return ["view": "search", "query": .string(text)]
        }
    }
}
