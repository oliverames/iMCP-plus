import ArgumentParser

/// `imcp health`
struct HealthCommand: ServiceCommand {
    static let serviceName = "Health"
    static let configuration = CommandConfiguration(
        commandName: "health",
        abstract:
            "Read HealthKit samples, daily statistics, workouts, and clinical records from your paired iPhone or iPad.",
        subcommands: [Fetch.self, Statistics.self, Workouts.self, ClinicalRecords.self]
    )

    struct Fetch: ToolCommand {
        static let configuration = CommandConfiguration(
            abstract: "Fetch HealthKit samples of one type.",
            discussion: """
                Examples:
                  imcp health fetch stepCount --limit 10
                  imcp health fetch heartRate --start 2027-01-01

                Tool: health_fetch
                """
        )
        static let uses = [
            ToolUse(
                "health_fetch",
                ["type": "type", "start": "start", "end": "end", "limit": "limit", "ascending": "ascending"]
            )
        ]

        @Argument(help: "HealthKit type, such as stepCount, heartRate, or sleepAnalysis.")
        var type: String

        @Option(name: .long, help: "Start of the date range (ISO 8601).")
        var start: String?

        @Option(name: .long, help: "End of the date range (ISO 8601).")
        var end: String?

        @Option(name: .long, help: "Maximum number of samples.")
        var limit: Int?

        @Flag(name: .long, help: "Return the oldest samples first.")
        var ascending = false

        @OptionGroup var output: OutputOptions

        func call() -> ToolCall {
            Self.use.call([
                "type": type, "start": start, "end": end,
                "limit": limit, "ascending": ascending ? true : nil,
            ])
        }
    }

    struct Statistics: ToolCommand {
        static let configuration = CommandConfiguration(
            abstract: "Summarize a HealthKit quantity type by hour, day, week, or month.",
            discussion: """
                Examples:
                  imcp health statistics stepCount --interval day --start 2027-01-01

                Tool: health_statistics
                """
        )
        static let uses = [
            ToolUse(
                "health_statistics",
                ["type": "type", "start": "start", "end": "end", "interval": "interval"]
            )
        ]

        @Argument(help: "HealthKit quantity type, such as stepCount or heartRate.")
        var type: String

        @Option(name: .long, help: "Start of the date range (ISO 8601).")
        var start: String?

        @Option(name: .long, help: "End of the date range (ISO 8601).")
        var end: String?

        @Option(name: .long, help: "Bucket size: hour, day, week, or month.")
        var interval: String?

        @OptionGroup var output: OutputOptions

        func call() -> ToolCall {
            Self.use.call(["type": type, "start": start, "end": end, "interval": interval])
        }
    }

    struct Workouts: ToolCommand {
        static let configuration = CommandConfiguration(
            abstract: "Fetch workouts from HealthKit.",
            discussion: """
                Examples:
                  imcp health workouts --activity-type running --limit 10

                Tool: workouts_fetch
                """
        )
        static let uses = [
            ToolUse(
                "workouts_fetch",
                ["activity-type": "activity_type", "start": "start", "end": "end", "limit": "limit"]
            )
        ]

        @Option(name: .long, help: "HKWorkoutActivityType name, such as running or cycling.")
        var activityType: String?

        @Option(name: .long, help: "Start of the date range (ISO 8601).")
        var start: String?

        @Option(name: .long, help: "End of the date range (ISO 8601).")
        var end: String?

        @Option(name: .long, help: "Maximum number of workouts.")
        var limit: Int?

        @OptionGroup var output: OutputOptions

        func call() -> ToolCall {
            Self.use.call(["activity-type": activityType, "start": start, "end": end, "limit": limit])
        }
    }

    struct ClinicalRecords: ToolCommand {
        static let configuration = CommandConfiguration(
            commandName: "clinical-records",
            abstract: "Fetch FHIR clinical records from HealthKit.",
            discussion: """
                Examples:
                  imcp health clinical-records --limit 10

                Tool: clinical_records_fetch
                """
        )
        static let uses = [
            ToolUse(
                "clinical_records_fetch",
                ["type": "type", "start": "start", "end": "end", "limit": "limit"]
            )
        ]

        @Option(name: .long, help: "Clinical record type (omit for all types).")
        var type: String?

        @Option(name: .long, help: "Start of the date range (ISO 8601).")
        var start: String?

        @Option(name: .long, help: "End of the date range (ISO 8601).")
        var end: String?

        @Option(name: .long, help: "Maximum number of records.")
        var limit: Int?

        @OptionGroup var output: OutputOptions

        func call() -> ToolCall {
            Self.use.call(["type": type, "start": start, "end": end, "limit": limit])
        }
    }
}
