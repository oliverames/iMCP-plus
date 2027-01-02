import ArgumentParser

/// `imcp terminal`
struct TerminalServiceCommand: ServiceCommand {
    static let serviceName = "Terminal"
    static let configuration = CommandConfiguration(
        commandName: "terminal",
        abstract: "Discover configured Terminal tools and inspect background Terminal runs.",
        subcommands: [Discover.self, Job.self]
    )

    struct Discover: ToolCommand {
        static let configuration = CommandConfiguration(
            abstract: "List the Terminal command-line tools configured in iMCP+.",
            discussion: """
                Examples:
                  imcp terminal discover
                  imcp terminal discover --refresh

                Tool: terminal_discover
                """
        )
        static let uses = [ToolUse("terminal_discover", ["refresh": "refresh"])]

        @Flag(name: .long, help: "Re-scan for installed command-line programs.")
        var refresh = false

        @OptionGroup var output: OutputOptions

        func call() -> ToolCall {
            Self.use.call(["refresh": refresh ? true : nil])
        }
    }

    struct Job: ToolCommand {
        static let configuration = CommandConfiguration(
            abstract: "Read the status or output of a background Terminal run.",
            discussion: """
                Examples:
                  imcp terminal job 00000000-0000-0000-0000-000000000001

                Tool: terminal_job
                """
        )
        static let uses = [ToolUse("terminal_job", ["job-id": "job_id"])]

        @Argument(help: "The run ID returned by a background Terminal tool. Omit to list recent runs.")
        var jobID: String?

        @OptionGroup var output: OutputOptions

        func call() -> ToolCall {
            Self.use.call(["job-id": jobID])
        }
    }
}
