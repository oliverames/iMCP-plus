import Foundation
import JSONSchema
import MCP
import OrderedCollections

/// The private Reminders tools, built on Apple's unsupported ReminderKit framework.
/// They work while "Private Reminders features" is on in iMCP Settings, which it is unless the person turns it off.
/// While "Allow tools that make changes" is off, a tool that both reads and changes is offered as a read-only tool
/// that has only its reading actions (`RemindersPrivate.readActions`).
/// Identifiers are the ones the other Reminders tools return (`calendarItemIdentifier`
/// and `calendarIdentifier`), which are the same UUIDs ReminderKit uses.
enum RemindersPrivateTools {
    private static let idHelp =
        "Reminder identifier or deepLink"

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
        defaults: UserDefaults = .standard
    ) -> Tool {
        var description = description
        var properties = properties
        let reads = RemindersPrivate.readActions[name]
        // Whether this definition offers only the reading actions of a tool that can also change things.
        let readsOnly = reads != nil && !RemindersPrivate.writesEnabled(in: defaults)
        if readsOnly, let reads {
            properties["action"] = actions(reads)
            description +=
                " \"Allow tools that make changes\" is off, so only \(reads.joined(separator: " and ")) can be used now."
        }
        if !(readOnly || readsOnly), properties["operation_id"] == nil {
            properties["operation_id"] = reminderOperationID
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
            let plain = try plainArguments(arguments)
            // The write gate let this definition through as a reader,
            // so it changes nothing, whatever the setting says by now.
            if readsOnly, RemindersPrivate.isWrite(tool: name, arguments: plain) {
                throw WritesDisabledError(tool: name)
            }
            let result = try await RemindersPrivate.run(tool: name, arguments: plain, defaults: settings.defaults)
            RemindersService.shared.showListColors()
            return try Value(jsonObject: result)
        }
    }

    /// MCP arguments as plain JSON values, which is what the pure layer validates.
    static func plainArguments(_ arguments: [String: Value]) throws -> [String: Any] {
        let data = try JSONEncoder().encode(arguments)
        return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
    }

    private static func actions(_ names: [String]) -> JSONSchema {
        .string(enum: names.map { .string($0) })
    }

    static var tags: Tool { tagsTool(defaults: .standard) }

    static func tagsTool(defaults: UserDefaults) -> Tool {
        make(
            name: "reminders_tags",
            title: "Reminder Tags",
            description:
                "Read or change a reminder's synced tags (not hashtags in the title). Actions: list (the tags in use, with counts, in one list, or across every shared list when no list is given), add (keeps existing tags), set (replaces the tag set), remove, and clear. Tags are single words, with or without a leading #.",
            properties: [
                "action": actions(["list", "add", "set", "remove", "clear"]),
                "id": .string(description: idHelp),
                "tags": .array(description: "For add, set, and remove", items: .string()),
                "list": .string(description: "List name, for action list"),
                "list_id": .string(description: "For action list"),
            ],
            required: ["action"],
            defaults: defaults
        )
    }

    static var addLink: Tool {
        make(
            name: "reminders_add_link",
            title: "Add Reminder Rich Link",
            description:
                "Attach a rich link to a reminder: a public http or https page, or an app link such as obsidian://open?vault=Notes&file=Plan. Existing links stay. Local, private, and file-server addresses are refused.",
            properties: [
                "id": .string(description: idHelp),
                "url": .string(format: .uri),
            ],
            required: ["id", "url"]
        )
    }

    static var flag: Tool {
        make(
            name: "reminders_flag",
            title: "Flag or Mark Urgent",
            description:
                "Flag or unflag a reminder, and turn its urgent state on or off. Pass flagged, urgent, or both.",
            properties: [
                "id": .string(description: idHelp),
                "flagged": .boolean(),
                "urgent": .boolean(),
            ],
            required: ["id"]
        )
    }

    static var getPrivate: Tool {
        make(
            name: "reminders_get_private",
            title: "Get Reminder Private Details",
            description:
                "Read a reminder's tags, rich links, flag, urgent state, section, and parent reminder.",
            properties: ["id": .string(description: idHelp)],
            required: ["id"],
            readOnly: true
        )
    }

    static var sections: Tool { sectionsTool(defaults: .standard) }

    static func sectionsTool(defaults: UserDefaults) -> Tool {
        make(
            name: "reminders_sections",
            title: "Reminder Sections",
            description:
                "Manage a list's sections. Actions: list, create (name), rename (section or section_id, then name), delete (its reminders move out, they are not deleted), assign (put the reminder id in a section), and unassign (take the reminder id out of its section, which leaves it in its list). Pick a list by list or list_id; a duplicate section name is refused with the ids to choose from. With smart_list or smart_list_id instead of a list, action list shows a custom smart list's sections, and create adds an empty one.",
            properties: [
                "action": actions(["list", "create", "rename", "delete", "assign", "unassign"]),
                "list": .string(description: "List name"),
                "list_id": .string(),
                "smart_list": .string(description: "Custom smart list name"),
                "smart_list_id": .string(),
                "section": .string(description: "Section name"),
                "section_id": .string(description: "From action list"),
                "name": .string(description: "New section name"),
                "id": .string(description: "Reminder identifier or deepLink"),
            ],
            required: ["action"],
            destructive: true,
            defaults: defaults
        )
    }

    static var subtasks: Tool { subtasksTool(defaults: .standard) }

    static func subtasksTool(defaults: UserDefaults) -> Tool {
        make(
            name: "reminders_subtasks",
            title: "Reminder Subtasks",
            description:
                "Create subtasks and move reminders between levels. Actions: create (parent_id, title), list (parent_id), and move (id, then parent_id to nest it, or top_level true to make it a top-level reminder; position places it among its new siblings). A reminder keeps its identifier. There is one level of subtasks, so a parent cannot itself be a subtask, a reminder with subtasks cannot be nested, and a parent must be in the same list.",
            properties: [
                "action": actions(["create", "list", "move"]),
                "id": .string(description: "Reminder to move, by identifier or deepLink"),
                "parent_id": .string(description: "Parent reminder identifier or deepLink"),
                "title": .string(),
                "top_level": .boolean(),
                "position": .string(
                    description: "For move. before and after need target_id",
                    enum: [.string("first"), .string("last"), .string("before"), .string("after")]
                ),
                "target_id": .string(description: "New sibling to place it next to, by identifier or deepLink"),
            ],
            required: ["action"],
            defaults: defaults
        )
    }

    static var listAppearance: Tool {
        make(
            name: "reminders_list_appearance",
            title: "List Icon or Emoji",
            description:
                "Set a list's icon to one of Reminders' own emblem names, or to an emoji. Pass icon or emoji, not both. Arbitrary SF Symbol names are refused.",
            properties: [
                "list": .string(description: "List name"),
                "list_id": .string(),
                "icon": .string(description: "Reminders emblem name such as education3"),
                "emoji": .string(description: "A single emoji such as 🎯"),
            ]
        )
    }

    static var groups: Tool { groupsTool(defaults: .standard) }

    static func groupsTool(defaults: UserDefaults) -> Tool {
        make(
            name: "reminders_groups",
            title: "Reminder List Groups",
            description:
                "Manage list groups, which hold lists, not reminders. Actions: list (every group with its lists and their positions), get (one group, always with counts), create (name, optional add_lists), rename (group or group_id, then name), delete (its lists move to the top level first), add_list and remove_list (group plus list or list_id), and move_list (group, the list to move, then position, with sibling or sibling_id for before and after). Counts cover top-level reminders only. The order may differ from the one Reminders shows.",
            properties: [
                "action": actions(["list", "get", "create", "rename", "delete", "add_list", "remove_list", "move_list"]
                ),
                "name": .string(description: "New group name"),
                "group": .string(description: "Group name"),
                "group_id": .string(),
                "add_lists": .array(description: "List names to put in a new group", items: .string()),
                "list": .string(description: "List name"),
                "list_id": .string(),
                "counts": .boolean(description: "For action list: include active and completed counts"),
                "position": .string(
                    description: "For move_list",
                    enum: [.string("first"), .string("last"), .string("before"), .string("after")]
                ),
                "sibling": .string(description: "Name of the list to place it before or after"),
                "sibling_id": .string(),
            ],
            required: ["action"],
            destructive: true,
            defaults: defaults
        )
    }

    private static let filterHelp =
        "A filter in Reminders' own format, for example {\"operation\": \"and\", \"flagged\": true, \"location\": {\"location\": {\"title\": \"Home\", \"latitude\": 44.4, \"longitude\": -73.2, \"radius\": 100, \"proximity\": \"enter\"}}}"

    private static let filterRules: JSONSchema = .object(
        description: "The rules in plain words. Pass one date rule at most.",
        properties: [
            "flagged": .boolean(description: "true for flagged reminders"),
            "priorities": .array(
                items: .string(enum: [.string("high"), .string("medium"), .string("low"), .string("none")])
            ),
            "tags": .array(description: "Tag names", items: .string()),
            "tag_match": .string(
                description: "Whether any (default) or all of tags must be there",
                enum: [.string("any"), .string("all")]
            ),
            "exclude_tags": .array(description: "Tags that must not be there", items: .string()),
            "date": .string(enum: [.string("any"), .string("today"), .string("today_or_overdue")]),
            "on": .string(description: "Due on this date (YYYY-MM-DD)"),
            "before": .string(description: "Due before this date"),
            "after": .string(description: "Due after this date"),
            "from": .string(description: "First date of a range, with to"),
            "to": .string(description: "Last date of a range"),
            "time": .string(
                enum: [.string("morning"), .string("afternoon"), .string("evening"), .string("night")]
            ),
            "list": .string(description: "Only this list, by name"),
            "list_id": .string(description: "Only this list, by identifier"),
            "match": .string(
                description: "Whether all rules (default) or any must match",
                enum: [.string("all"), .string("any")]
            ),
        ],
        additionalProperties: false
    )

    static var smartLists: Tool { smartListsTool(defaults: .standard) }

    static func smartListsTool(defaults: UserDefaults) -> Tool {
        make(
            name: "reminders_smart_lists",
            title: "Custom Smart Lists",
            description:
                "Manage custom smart lists. Actions: list (custom lists with their filters, and built-in ones when Reminders exposes them), get (one list with its filter and sections), create (name, then one of rules, filter, or tags), edit (new rules, filter, or tags in place of the old ones, a symbol or emoji, or a color), and delete. get, edit, and delete take smart_list or smart_list_id. Built-in smart lists are never changed. Needs an iCloud Reminders account. rules covers most needs; filter also takes a place or a car. What Reminders shows no rule for is refused; reminders_smart_filter_preview can still match it.",
            properties: [
                "action": actions(["list", "get", "create", "edit", "delete"]),
                "name": .string(description: "Name of the new smart list"),
                "rules": filterRules,
                "filter": .object(description: filterHelp, properties: [:]),
                "tags": .array(description: "Match reminders with any of these tags", items: .string()),
                "symbol": .string(description: "Icon name from reminders_list_icons"),
                "emoji": .string(description: "A single emoji instead of symbol"),
                "color": .string(description: "A color name that reminders_lists_create takes, or #RRGGBB"),
                "smart_list": .string(description: "Smart list name"),
                "smart_list_id": .string(),
            ],
            required: ["action"],
            destructive: true,
            defaults: defaults
        )
    }

    static var templates: Tool { templatesTool(defaults: .standard) }

    static func templatesTool(defaults: UserDefaults) -> Tool {
        make(
            name: "reminders_templates",
            title: "Reminder Templates",
            description:
                "Manage list templates. Actions: list, get (the template and the reminders it stores), create (name, from list or list_id), apply (Reminders names the new list), and delete (the template only, never lists made from it). get, apply, and delete take template or template_id. Needs an iCloud Reminders account.",
            properties: [
                "action": actions(["list", "get", "create", "apply", "delete"]),
                "name": .string(description: "New template name"),
                "list": .string(description: "Source list name"),
                "list_id": .string(description: "Source list identifier"),
                "include_completed": .boolean(description: "Keep completed reminders in the template"),
                "template": .string(description: "Template name"),
                "template_id": .string(),
            ],
            required: ["action"],
            destructive: true,
            defaults: defaults
        )
    }

    static var listPin: Tool {
        make(
            name: "reminders_list_pin",
            title: "Pin or Unpin List",
            description:
                "Pin a list, or a custom smart list, to the top of the Reminders sidebar, or unpin it. Pass list or list_id, or smart_list or smart_list_id. Built-in smart lists can't be pinned here.",
            properties: [
                "list": .string(description: "List name"),
                "list_id": .string(),
                "smart_list": .string(description: "Custom smart list name"),
                "smart_list_id": .string(),
                "pinned": .boolean(description: "Pin (true, the default) or unpin (false)"),
            ]
        )
    }

    static var sharees: Tool {
        make(
            name: "reminders_sharees",
            title: "List Sharees",
            description:
                "Read who a list is shared with, and which person is its owner. Pass list or list_id. reminders_list_sharing and reminders_assign take a person's id as sharee_id.",
            properties: [
                "list": .string(description: "List name"),
                "list_id": .string(),
            ],
            readOnly: true
        )
    }

    static var listSharing: Tool {
        make(
            name: "reminders_list_sharing",
            title: "Invite or Remove People on a List",
            description:
                "Share a list in an iCloud account with someone, or stop sharing it with them. Actions: invite (address; they may see and change the list's reminders) and remove (sharee_id or address). Pass list or list_id. The person using iMCP+ approves each invite and removal on the Mac; declining or not answering changes nothing. Only the list's owner can do this, and never for the owner. iMCP+ doesn't send the person a message: the result has the list's shareURL, which they can open to join. reminders_sharees can take a moment to catch up.",
            properties: [
                "action": actions(["invite", "remove"]),
                "list": .string(description: "List name"),
                "list_id": .string(),
                "address": .string(description: "The person's email address or phone number"),
                "sharee_id": .string(description: "From reminders_sharees"),
            ],
            required: ["action"],
            destructive: true
        )
    }

    static var recentlyDeleted: Tool {
        make(
            name: "reminders_recently_deleted",
            title: "Recently Deleted Reminders",
            description:
                "List the reminders in Recently Deleted, from the last 30 days, in pages. Pass an id to reminders_restore. lastModified is usually when it was deleted, and notes has the first 500 characters. A reminder deleted through reminders_delete or another EventKit app often has no list. While some lists aren't shared with iMCP+, reminders from them and ones whose list is unknown are left out, and leftOut says how many. While hasMore is true, call again with offset set to nextOffset.",
            properties: [
                "limit": .integer(description: "1 to 500 (100 by default)"),
                "offset": .integer(description: "From nextOffset"),
            ],
            readOnly: true
        )
    }

    /// A view of the flagged or urgent reminders. `read` builds the answer from EventKit and ReminderKit,
    /// and refuses while Private Reminders features is off.
    private static func flaggedView(
        name: String,
        title: String,
        description: String,
        read: @escaping @Sendable () async throws -> Value
    ) -> Tool {
        Tool(
            name: name,
            description: description,
            inputSchema: .object(properties: [:], additionalProperties: false),
            annotations: .init(title: title, readOnlyHint: true, openWorldHint: false)
        ) { arguments in
            guard arguments.isEmpty else {
                throw RemindersInputError(code: "unknown_property", message: "\(name) takes no properties.")
            }
            return try await read()
        }
    }

    static func flagged(_ read: @escaping @Sendable () async throws -> Value) -> Tool {
        flaggedView(
            name: "reminders_flagged",
            title: "Flagged Reminders",
            description:
                "Every incomplete reminder that is flagged, in shared lists, by due date with the undated last. Each is the complete reminder record. Needs Private Reminders features.",
            read: read
        )
    }

    static func urgent(_ read: @escaping @Sendable () async throws -> Value) -> Tool {
        flaggedView(
            name: "reminders_urgent",
            title: "Urgent Reminders",
            description:
                "Every incomplete reminder that is marked urgent, in shared lists, by due date with the undated last. Each is the complete reminder record. Needs Private Reminders features.",
            read: read
        )
    }

    /// A smart-list view the service builds itself (contents, filter preview), like the flagged view.
    private static func smartView(
        name: String,
        title: String,
        description: String,
        properties: OrderedDictionary<String, JSONSchema>,
        read: @escaping @Sendable ([String: Value]) async throws -> Value
    ) -> Tool {
        Tool(
            name: name,
            description: description,
            inputSchema: .object(properties: properties, additionalProperties: false),
            annotations: .init(title: title, readOnlyHint: true, openWorldHint: false)
        ) { arguments in
            try await read(arguments)
        }
    }

    static func smartListItems(
        _ read: @escaping @Sendable ([String: Value]) async throws -> Value
    ) -> Tool {
        smartView(
            name: "reminders_smart_list_items",
            title: "Smart List Contents",
            description:
                "The reminders in a custom smart list, as complete records by due date, in pages: while hasMore is true, pass nextOffset as offset. Pass smart_list or smart_list_id. Only reminders iMCP+ can see are matched, and with Private Reminders features off only by their EventKit fields, which privateNote says. A smart list with a car rule is refused. The result can't tell which of the smart list's sections a reminder is in.",
            properties: [
                "smart_list": .string(description: "Custom smart list name"),
                "smart_list_id": .string(description: "From reminders_smart_lists"),
                "limit": .integer(description: "1 to 500 (100 by default)"),
                "offset": .integer(description: "From nextOffset"),
            ],
            read: read
        )
    }

    static func smartFilterPreview(
        _ read: @escaping @Sendable ([String: Value]) async throws -> Value
    ) -> Tool {
        smartView(
            name: "reminders_smart_filter_preview",
            title: "Preview Smart List Filter",
            description:
                "Preview a smart-list filter without saving anything: how many visible reminders it matches, and the first few complete records. Pass one of rules, filter, or tags, as reminders_smart_lists takes them. An invalid filter, or one with a car rule, is refused with the reason. With Private Reminders features off only EventKit fields are matched, which privateNote says.",
            properties: [
                "rules": filterRules,
                "filter": .object(description: filterHelp, properties: [:]),
                "tags": .array(description: "Match reminders with any of these tags", items: .string()),
                "limit": .integer(description: "Sample records to return, 1 to 100 (20 by default)"),
            ],
            read: read
        )
    }

    static func exportReminders(
        _ read: @escaping @Sendable ([String: Value]) async throws -> Value
    ) -> Tool {
        smartView(
            name: "reminders_export",
            title: "Export Reminders",
            description:
                "Export reminders as JSON or CSV text in the result (no file is written on the Mac). Pass list or list_id to export one list, or neither for every shared list. When truncated is true, call again with offset set to nextOffset, and join the reminders arrays before an import. reminders_import takes the JSON form back; note says what it can't bring back. CSV has the main fields only. Tags, links, flag, urgent state, section, and early reminder need Private Reminders features.",
            properties: [
                "list": .string(description: "List name"),
                "list_id": .string(),
                "completed": .boolean(description: "Also include completed reminders (default false)"),
                "format": .string(
                    description: "json (default) or csv",
                    enum: [.string("json"), .string("csv")]
                ),
                "offset": .integer(description: "From nextOffset", minimum: 0),
            ],
            read: read
        )
    }

    static func importReminders(
        _ run: @escaping @Sendable ([String: Value]) async throws -> Value
    ) -> Tool {
        Tool(
            name: "reminders_import",
            description:
                "Import reminders from the reminders array of a JSON reminders_export, or from objects with the fields reminders_create takes: title, notes, due, start, priority, recurrence, alarms, url, list, tags, links, flagged, urgent, section, subtasks. ignoredFields and note name what a new reminder can't take, such as an assignment or attachments. allDay true makes a due date with a time all-day. With dry_run true everything is validated, nothing is created, and every item's error is listed. Without it, one bad item refuses the whole import before anything is created. An item that fails while it is created doesn't stop the rest: status is then partial, with the failures listed. Private fields need Private Reminders features; without them, subtask rows come in as reminders of their own. Completed reminders are created incomplete.",
            inputSchema: .object(
                properties: [
                    "reminders": .array(
                        description: "At most 500",
                        items: .object(properties: [:], additionalProperties: true)
                    ),
                    "dry_run": .boolean(description: "Validate only; create nothing (default false)"),
                    "operation_id": reminderOperationID,
                ],
                required: ["reminders"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Import Reminders",
                readOnlyHint: false,
                destructiveHint: false,
                openWorldHint: true
            )
        ) { arguments in
            try await run(arguments)
        }
    }

    static func stats(
        _ read: @escaping @Sendable ([String: Value]) async throws -> Value
    ) -> Tool {
        smartView(
            name: "reminders_stats",
            title: "Reminder Statistics",
            description:
                "Counts over the reminders iMCP+ can see: total, active, completed, overdue, flagged, urgent, lists, and sections. Flagged, urgent, and sections need Private Reminders features; while they are off they count as zero and privateNote says so. Pass list or list_id to count one list only.",
            properties: [
                "list": .string(description: "List name"),
                "list_id": .string(),
            ],
            read: read
        )
    }

    static var move: Tool {
        make(
            name: "reminders_move",
            title: "Move Reminder Order",
            description:
                "Change a reminder's manual order in its list (or in a custom smart list with smart_list or smart_list_id): first, last, before another reminder, or after another one. before and after need target_id. Subtasks move among their siblings. To nest a reminder under a parent or take it back to the top level, use reminders_subtasks. Needs Private Reminders features.",
            properties: [
                "action": actions(["first", "last", "before", "after"]),
                "id": .string(description: idHelp),
                "target_id": .string(description: "Sibling to move next to, by identifier or deepLink"),
                "smart_list": .string(description: "Custom smart list name"),
                "smart_list_id": .string(description: "From reminders_smart_lists"),
            ],
            required: ["action", "id"]
        )
    }

    static var assign: Tool {
        make(
            name: "reminders_assign",
            title: "Assign Reminder",
            description:
                "Assign a reminder to a person the list is shared with, or clear its assignment. Actions: set (exactly one of sharee_id, address, or name) and clear. The name \"me\" is the person using iMCP+ on a list they own; on someone else's list it is refused unless Reminders says which person that is. Works only on shared lists, where the person must be one of its sharees.",
            properties: [
                "action": actions(["set", "clear"]),
                "id": .string(description: idHelp),
                "sharee_id": .string(description: "From reminders_sharees"),
                "address": .string(description: "Their email address or phone number"),
                "name": .string(description: "Their name as reminders_sharees shows it, or me"),
            ],
            required: ["action", "id"]
        )
    }

    static var earlyReminder: Tool {
        make(
            name: "reminders_early_reminder",
            title: "Early Reminder",
            description:
                "Set or clear a reminder's early reminder: the extra alert before its due date. The reminder needs a due date. This is separate from its alarms and from the urgent state.",
            properties: [
                "id": .string(description: idHelp),
                "early_reminder": .string(description: "Like 15m, 1h, 2d, 1w, or 1mo, or clear to remove it"),
            ],
            required: ["id", "early_reminder"]
        )
    }

    static var messagingContact: Tool {
        make(
            name: "reminders_messaging_contact",
            title: "When Messaging a Person",
            description:
                "Set who Reminders suggests when you message someone about this reminder (its When Messaging a Person trigger), or clear it. Actions: set (messaging_contact) and clear. A name, or a contact identifier from contacts_search, is looked up in Contacts and all of its phone numbers and email addresses are used, which needs Contacts access in System Settings > Privacy & Security > Contacts. A name that several contacts share is refused.",
            properties: [
                "action": actions(["set", "clear"]),
                "id": .string(description: idHelp),
                "messaging_contact": .array(
                    description: "Names, phone numbers, email addresses, or contact identifiers, up to 10",
                    items: .string()
                ),
            ],
            required: ["action", "id"]
        )
    }

    static var attachments: Tool {
        make(
            name: "reminders_attachments",
            title: "Reminder Attachments",
            description:
                "List a reminder's image and file attachments, or read one. Actions: list, and get (index from list), which returns dataBase64, at most 8 MB, when the file is on this Mac. Rich links are not attachments here; reminders_get has them as links. Needs Private Reminders features.",
            properties: [
                "action": actions(["list", "get"]),
                "id": .string(description: idHelp),
                "index": .integer(description: "For get: the position from action list"),
            ],
            required: ["action", "id"],
            readOnly: true
        )
    }

    static var attachmentAdd: Tool {
        make(
            name: "reminders_attachment_add",
            title: "Add Image Attachment",
            description:
                "Attach an image to a reminder, at most 8 MB decoded. No file path is accepted, only the image's bytes. Needs Private Reminders features.",
            properties: [
                "id": .string(description: idHelp),
                "mimeType": .string(
                    enum: [
                        .string("image/png"), .string("image/jpeg"), .string("image/webp"), .string("image/heic"),
                    ]
                ),
                "data": .string(description: "The image bytes as base64"),
            ],
            required: ["id", "mimeType", "data"]
        )
    }

    static var restore: Tool {
        make(
            name: "reminders_restore",
            title: "Restore Deleted Reminder",
            description:
                "Restore a reminder from Recently Deleted by its id from reminders_recently_deleted. Without list or list_id it goes back to the list it came from, when Reminders still knows it; a reminder deleted through EventKit often has no list, and then you name the list to restore into.",
            properties: [
                "id": .string(description: idHelp),
                "list": .string(description: "Name of the list to restore into"),
                "list_id": .string(),
            ],
            required: ["id"]
        )
    }
}

extension Value {
    /// A value decoded from plain JSON objects, arrays, strings, numbers, and booleans.
    init(jsonObject: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: jsonObject)
        self = try JSONDecoder().decode(Value.self, from: data)
    }
}
