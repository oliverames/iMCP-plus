import ArgumentParser

/// `imcp alarms`
struct AlarmsCommand: ServiceCommand {
    static let serviceName = "Alarms"
    static let configuration = CommandConfiguration(
        commandName: "alarms",
        abstract: "List, schedule, and cancel alarms and timers on your paired iPhone or iPad.",
        subcommands: [List.self, Create.self, Timer.self, Cancel.self]
    )

    struct List: ToolCommand {
        static let configuration = CommandConfiguration(
            abstract: "List alarms and timers created by iMCP+.",
            discussion: """
                Examples:
                  imcp alarms list

                Tool: alarms_list
                """
        )
        static let uses = [ToolUse("alarms_list")]

        @OptionGroup var output: OutputOptions

        func call() -> ToolCall { Self.use.call() }
    }

    struct Create: ToolCommand {
        static let configuration = CommandConfiguration(
            abstract: "Schedule an alarm on your paired iPhone or iPad.",
            discussion: """
                Examples:
                  imcp alarms create "Wake up" --hour 7 --minute 0 --weekday monday --weekday wednesday
                  imcp alarms create "Leave" --fire-at 2027-01-02T14:30:00-05:00

                Tool: alarms_create
                """
        )
        static let uses = [
            ToolUse(
                "alarms_create",
                [
                    "title": "title", "id": "id", "fire-at": "fire_at",
                    "hour": "hour", "minute": "minute", "weekday": "weekdays",
                ]
            )
        ]

        @Argument(help: "Text that the alarm shows.")
        var title: String

        @Option(name: .long, help: "Optional UUID for idempotent retries.")
        var id: String?

        @Option(name: .long, help: "One-time ISO 8601 timestamp with a time zone.")
        var fireAt: String?

        @Option(name: .long, help: "Hour (0-23). Requires --minute.")
        var hour: Int?

        @Option(name: .long, help: "Minute (0-59). Requires --hour.")
        var minute: Int?

        @Option(name: .long, help: "Weekday to repeat weekly (repeatable). Requires --hour and --minute.")
        var weekday: [String] = []

        @OptionGroup var output: OutputOptions

        func call() -> ToolCall {
            Self.use.call([
                "title": title, "id": id, "fire-at": fireAt,
                "hour": hour, "minute": minute, "weekday": weekday,
            ])
        }
    }

    struct Timer: ToolCommand {
        static let configuration = CommandConfiguration(
            abstract: "Start a countdown timer on your paired iPhone or iPad.",
            discussion: """
                Examples:
                  imcp alarms timer "Pasta" --duration 600

                Tool: timers_create
                """
        )
        static let uses = [
            ToolUse("timers_create", ["title": "title", "duration": "duration_seconds", "id": "id"])
        ]

        @Argument(help: "Text that the timer shows.")
        var title: String

        @Option(name: .long, help: "Length of the timer in seconds (1-86400).")
        var duration: Int

        @Option(name: .long, help: "Optional UUID for idempotent retries.")
        var id: String?

        @OptionGroup var output: OutputOptions

        func call() -> ToolCall {
            Self.use.call(["title": title, "duration": duration, "id": id])
        }
    }

    struct Cancel: ToolCommand {
        static let configuration = CommandConfiguration(
            abstract: "Cancel an alarm or timer created by iMCP+.",
            discussion: """
                Examples:
                  imcp alarms cancel 00000000-0000-0000-0000-000000000001

                Tool: alarms_cancel
                """
        )
        static let uses = [ToolUse("alarms_cancel", ["id": "id"])]

        @Argument(help: "Identifier of the alarm or timer to cancel.")
        var id: String

        @OptionGroup var output: OutputOptions

        func call() -> ToolCall {
            Self.use.call(["id": id])
        }
    }
}
