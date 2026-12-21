import Foundation
import MCP

/// iMCP+'s own Reminders prompts and resources, served beside the engines' offers
/// under the same per-client tool access. The prompt texts follow the behavior of
/// the Reminders engine these replace (see THIRD-PARTY-NOTICES.md).
enum RemindersOffers {
    /// The prompt descriptors, with the native tools each one needs.
    static let prompts: [(prompt: Prompt, needs: [String])] = [
        (
            Prompt(
                name: "daily_review",
                title: "Daily Review",
                description: "Review today's and overdue reminders, then propose what to do, reschedule, or drop."
            ),
            ["reminders_today"]
        ),
        (
            Prompt(
                name: "plan_week",
                title: "Plan the Week",
                description: "Summarize the upcoming reminders and suggest a realistic plan.",
                arguments: [
                    Prompt.Argument(
                        name: "days",
                        description: "Days to look ahead (default 7).",
                        isRequired: false
                    )
                ]
            ),
            ["reminders_upcoming"]
        ),
    ]

    /// One prompt's messages, or nil when the name is not a native Reminders prompt.
    /// `days` coerces like the engine's: an integer in 1...365, else 7.
    static func promptResult(name: String, arguments: [String: String]) -> GetPrompt.Result? {
        func days() -> Int {
            guard let raw = arguments["days"],
                let value = Int(raw), (1 ... 365).contains(value)
            else { return 7 }
            return value
        }
        let text: String
        let description: String
        switch name {
        case "daily_review":
            description = "Review today's and overdue reminders, then propose what to do, reschedule, or drop."
            text =
                "Call reminders_today with include_overdue true. Group the results into overdue, due today, and flagged (each record carries its flagged state). For each overdue reminder propose one action: do it today, reschedule to a specific date, or ask me whether to delete it. Do not change anything until I confirm."
        case "plan_week":
            description = "Summarize the upcoming reminders and suggest a realistic plan."
            text =
                "Call reminders_upcoming with days=\(days()). Summarize what is due per day, flag days that look overloaded, and suggest which reminders to move earlier or later. Ask before rescheduling anything."
        default:
            return nil
        }
        return GetPrompt.Result(
            messages: [.user(.text(text))],
            description: description
        )
    }

    /// The tools a native prompt needs, for the access check. Nil for other names.
    static func promptNeeds(_ name: String) -> [String]? {
        prompts.first { $0.prompt.name == name }?.needs
    }

    // MARK: - Reminder and list resources

    static let reminderTemplate = "reminders://reminder/{identifier}"
    static let listTemplate = "reminders://list/{identifier}"

    static let resourceTemplates: [(template: Resource.Template, needs: String)] = [
        (
            Resource.Template(
                uriTemplate: reminderTemplate,
                name: "reminder",
                title: "Reminder",
                description: "One reminder as its complete record, as JSON.",
                mimeType: "application/json"
            ),
            "reminders_get"
        ),
        (
            Resource.Template(
                uriTemplate: listTemplate,
                name: "reminder-list",
                title: "Reminder List",
                description: "A list's active reminders as complete records, as JSON.",
                mimeType: "application/json"
            ),
            "reminders_fetch"
        ),
    ]

    enum ResourceKind: Equatable {
        case reminder(identifier: String)
        case reminderAttachment(identifier: String, index: Int)
        case reminderLink(identifier: String, index: Int)
        case list(identifier: String)
    }

    /// The native resource a URI names, when it is one of ours.
    static func resourceKind(for uri: String) -> ResourceKind? {
        func suffix(_ prefix: String) -> String? {
            uri.lowercased().hasPrefix(prefix) ? String(uri.dropFirst(prefix.count)) : nil
        }
        if let rest = suffix("reminders://reminder/") {
            let parts = rest.split(separator: "/", omittingEmptySubsequences: false)
            if parts.count == 1, !parts[0].isEmpty {
                return .reminder(identifier: String(parts[0]))
            }
            if parts.count == 3, let index = Int(parts[2]) {
                if parts[1] == "attachment" {
                    return .reminderAttachment(identifier: String(parts[0]), index: index)
                }
                if parts[1] == "link" {
                    return .reminderLink(identifier: String(parts[0]), index: index)
                }
            }
            return nil
        }
        if let rest = suffix("reminders://list/"), !rest.isEmpty, !rest.contains("/") {
            return .list(identifier: rest)
        }
        return nil
    }
}
