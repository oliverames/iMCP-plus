import ArgumentParser

/// `imcp status`: the app, the client's approval, and the services.
struct StatusCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Show whether iMCP+ is running and which services commands can use.",
        discussion: """
            Examples:
              imcp status
              imcp status --json | jq '.services[] | select(.enabled) | .id'

            JSON fields: app.running, app.version, client.approved, client.name,
            and services[] with id, name, enabled, and tools.
            A value that imcp can't find out is null: client.name, for example,
            when \(LocalSocketHello.credentialEnvironmentVariable) sets the credential.
            tools has the tools that iMCP offers now, so a service that is on
            with every tool turned off shows as not enabled.
            The command exits with 3 when iMCP isn't running, and 4 when the client isn't approved.
            """
    )

    @OptionGroup var output: OutputOptions

    /// The fields of `--json`.
    struct Report: Codable, Equatable {
        struct App: Codable, Equatable {
            var running: Bool
            var version: String?

            func encode(to encoder: any Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encode(running, forKey: .running)
                try container.encode(version, forKey: .version)
            }
        }

        struct Client: Codable, Equatable {
            var approved: Bool
            var name: String?

            func encode(to encoder: any Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encode(approved, forKey: .approved)
                try container.encode(name, forKey: .name)
            }
        }

        struct Service: Codable, Equatable {
            var id: String
            var name: String
            var enabled: Bool
            var tools: [String]
        }

        var app: App
        var client: Client
        var services: [Service]

        /// Prefix mapping for fork-only tools offered by services whose extra tools aren't all individual subcommands.
        private static let extraPrefixes: [String: [String]] = [
            "alarms": ["alarms_", "timers_"],
            "calendar": ["calendars_", "events_"],
            "capture": ["capture_"],
            "contacts": ["contacts_"],
            "device": ["device_", "mobile_"],
            "files": ["files_"],
            "health": ["health_", "workouts_", "clinical_records_"],
            "home": [
                "homes_", "home_", "rooms_", "zones_", "accessories_", "characteristics_", "services_", "scenes_",
                "automations_",
            ],
            "location": ["location_"],
            "mail": ["mail_"],
            "maps": ["maps_"],
            "messages": ["messages_"],
            "music": ["music_"],
            "notes": ["notes_"],
            "phone": ["phone_"],
            "photos": ["photos_", "photo_"],
            "reminders": ["reminders_"],
            "safari": ["safari_"],
            "shortcuts": ["shortcuts_"],
            "terminal": ["terminal_"],
            "utilities": ["utilities_"],
            "voice-memos": ["voice_memo"],
            "voicemail": ["voicemail"],
            "weather": ["weather_"],
        ]

        /// Returns the services in `table`, each with its tools that are in `offered`.
        static func services(in table: [CommandTable.Service], offered: [String]) -> [Service] {
            let offeredSet = Set(offered)
            let knownByTable = Set(table.flatMap(\.tools))
            let extraOffered = offeredSet.subtracting(knownByTable)
            return table.map { service in
                var tools = Set(service.tools.filter { offeredSet.contains($0) })
                if let prefixes = extraPrefixes[service.id] {
                    for name in extraOffered where prefixes.contains(where: { name.hasPrefix($0) }) {
                        tools.insert(name)
                    }
                }
                let sorted = tools.sorted()
                // `mobile_status` is shared by Health, Alarms, and Device; don't mark Device on from it alone.
                if service.id == "device", !sorted.contains(where: { $0 != "mobile_status" }) {
                    return Service(id: service.id, name: service.name, enabled: false, tools: [])
                }
                return Service(id: service.id, name: service.name, enabled: !sorted.isEmpty, tools: sorted)
            }
        }
    }

    func run() throws {
        try reportingFailures { environment in
            var report = Report(app: .init(running: false), client: .init(approved: false), services: [])
            var failure: CommandFailure?
            do {
                let source = try environment.presentedCredential()?.source
                let session = try ToolSession(environment: environment)
                report.app = .init(running: true, version: session.serverVersion)
                report.client = .init(approved: true, name: source == .keychain ? "Command Line" : nil)
                report.services = Report.services(in: CommandTable.services, offered: try session.listTools())
            } catch let error as CommandFailure where error.code == .unavailable || error.code == .notApproved {
                report.app.running = error.code == .notApproved
                failure = error
            }
            if output.json {
                try environment.printJSON(report)
            } else {
                try environment.printLine(Self.text(for: report, style: environment.textStyle))
            }
            if let failure { throw failure }
        }
    }

    static func text(for report: Report, style: TextStyle) -> String {
        var lines = [
            "\(style.bold("iMCP+:")) \(report.app.running ? "running" : "not available")"
                + (report.app.version.map { " (\(TextStyle.singleLine($0)))" } ?? "")
        ]
        if report.app.running {
            lines.append("\(style.bold("Client:")) \(report.client.approved ? "approved" : "not approved")")
        }
        let width = report.services.map(\.name.count).max() ?? 0
        lines += report.services.map { service in
            let count = service.tools.count
            let state = service.enabled ? "\(count) \(count == 1 ? "tool" : "tools")" : "off"
            return "\(service.name.padding(toLength: width, withPad: " ", startingAt: 0))  \(state)"
        }
        return lines.joined(separator: "\n")
    }
}
