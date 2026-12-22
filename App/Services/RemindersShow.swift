import AppKit
import EventKit
import JSONSchema
import MCP

/// `reminders_show`: opens one reminder or list in the Reminders app on this Mac.
///
/// It is part of the Reminders service, so it stays when the Reminders engine is removed.
/// It acts on this Mac's screen, so a client on another device can't use it (`EngineCompanions.localOnly`).
enum RemindersShow {
    static let name = "reminders_show"

    static var tool: Tool { make(defaults: .standard) { url in await MainActor.run { NSWorkspace.shared.open(url) } } }

    /// Shows a reminder, given its deepLink or its identifier, or a list, given its deepLink.
    /// - Parameters:
    ///   - defaults: Where the person's choice of shared reminder lists is kept.
    ///   - listExists: Whether Reminders has a list with this identifier.
    ///   - open: Opens the link, and returns whether Reminders took it.
    static func make(
        defaults: UserDefaults,
        listExists: @escaping @Sendable (String) -> Bool = { id in
            EKEventStore().calendars(for: .reminder).contains { $0.calendarIdentifier.uppercased() == id }
        },
        open: @escaping @Sendable (URL) async -> Bool
    ) -> Tool {
        // `UserDefaults` is thread safe, so the tool may keep the one it was made with.
        struct Settings: @unchecked Sendable { let defaults: UserDefaults }
        let settings = Settings(defaults: defaults)
        return Tool(
            name: name,
            description:
                "Show one reminder or list in the Reminders app on this Mac, given the deepLink that a reminder or list result carries, or a reminder's identifier. It changes nothing. Only for clients on this Mac.",
            inputSchema: .object(
                properties: [
                    "link": .string(
                        description:
                            "The deepLink of a reminder, such as x-apple-reminderkit://REMCDReminder/<UUID>, or of a list, or a reminder's identifier"
                    )
                ],
                required: ["link"],
                additionalProperties: false
            ),
            annotations: .init(title: "Show Reminder", readOnlyHint: true, openWorldHint: false)
        ) { arguments in
            var target: (url: URL, args: [String: Any])?
            if case .string(let text) = arguments["link"] {
                if let listID = RemindersDeepLink.listIdentifier(from: text) {
                    target = URL(string: RemindersDeepLink.listLink(for: listID)).map { ($0, ["list_id": listID]) }
                } else {
                    target = RemindersDeepLink.url(from: text).map { ($0, ["id": $0.lastPathComponent]) }
                }
            }
            guard let target else {
                throw RemindersInputError(
                    code: "invalid_link",
                    message:
                        "link must be the deepLink of a reminder or list, as the Reminders tools give it, or a reminder's identifier."
                )
            }
            // A list that isn't shared, or a reminder in one, stays closed too.
            let gate = ReminderListGate.live(defaults: settings.defaults)
            try await gate.check(
                RemindersPrivate.Request(action: "show", args: target.args),
                performer: { _ in [:] }
            )
            if let listID = target.args["list_id"] as? String, !listExists(listID) {
                throw RemindersInputError(code: "list_not_found", message: "Reminders has no list with that link.")
            }
            guard await open(target.url) else {
                throw RemindersInputError(code: "open_failed", message: "Reminders didn't open the link.")
            }
            return ["shown": .string(target.url.absoluteString)] as Value
        }
    }
}
