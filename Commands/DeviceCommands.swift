import ArgumentParser

/// `imcp device`
struct DeviceCommand: ServiceCommand {
    static let serviceName = "Device"
    static let configuration = CommandConfiguration(
        commandName: "device",
        abstract: "Check status, battery, motion activity, and location of your paired iPhone or iPad.",
        subcommands: [Status.self, Motion.self, Location.self, MobileStatus.self]
    )

    struct Status: ToolCommand {
        static let configuration = CommandConfiguration(
            abstract: "Read the paired iPhone or iPad's battery, charging, Low Power Mode, and Focus state.",
            discussion: """
                Examples:
                  imcp device status

                Tool: device_status
                """
        )
        static let uses = [ToolUse("device_status")]

        @OptionGroup var output: OutputOptions

        func call() -> ToolCall { Self.use.call() }
    }

    struct Motion: ToolCommand {
        static let configuration = CommandConfiguration(
            abstract: "Fetch recent Core Motion activity intervals from the paired iPhone or iPad.",
            discussion: """
                Examples:
                  imcp device motion --limit 20

                Tool: device_motion_activity
                """
        )
        static let uses = [
            ToolUse("device_motion_activity", ["start": "start", "end": "end", "limit": "limit"])
        ]

        @Option(name: .long, help: "Start of the date range (ISO 8601).")
        var start: String?

        @Option(name: .long, help: "End of the date range (ISO 8601).")
        var end: String?

        @Option(name: .long, help: "Maximum number of intervals.")
        var limit: Int?

        @OptionGroup var output: OutputOptions

        func call() -> ToolCall {
            Self.use.call(["start": start, "end": end, "limit": limit])
        }
    }

    struct Location: ToolCommand {
        static let configuration = CommandConfiguration(
            abstract: "Get the paired iPhone or iPad's most recent location fix.",
            discussion: """
                Examples:
                  imcp device location

                Tool: device_location
                """
        )
        static let uses = [ToolUse("device_location")]

        @OptionGroup var output: OutputOptions

        func call() -> ToolCall { Self.use.call() }
    }

    struct MobileStatus: ToolCommand {
        static let configuration = CommandConfiguration(
            commandName: "mobile-status",
            abstract: "Report whether an iPhone or iPad is paired and connected, and when each service last synced.",
            discussion: """
                Examples:
                  imcp device mobile-status

                Tool: mobile_status
                """
        )
        static let uses = [ToolUse("mobile_status")]

        @OptionGroup var output: OutputOptions

        func call() -> ToolCall { Self.use.call() }
    }
}
