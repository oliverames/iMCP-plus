import Foundation
import MCP
import OSLog

private let log = Logger.server

/// The guides that iMCP+ serves to agents through the MCP Skills extension, one per area.
///
/// Each is a folder in `ServerSkills.bundle` named for the skill, with a `SKILL.md` at its root.
/// They are public text about the tools and hold nothing of the person's.
enum ServerSkills {
    /// The start of the names of the tools that each skill is about.
    /// A client gets a skill only while it is offered one of them.
    /// A skill with no entry here covers every service.
    static let toolPrefixes: [String: [String]] = [
        "calendar": ["events_", "calendars_"],
        "contacts": ["contacts_"],
        "device": [
            "alarms_", "timers_", "clinical_records_", "device_", "health_", "workouts_", "mobile_status",
        ],
        "files": ["files_"],
        "home": [
            "accessories_", "automations_", "characteristics_", "home_", "homes_", "rooms_", "scenes_", "services_",
            "zones_",
        ],
        "mail": ["mail_"],
        "messages": ["messages_"],
        "music": ["music_"],
        "notes": ["notes_"],
        "phone": ["phone_", "voicemail", "voice_memo"],
        "photos": ["photos_", "photo_"],
        "places": ["location_", "maps_", "weather_"],
        "reminders": ["reminders_"],
        "safari": ["safari_"],
        "shortcuts": ["shortcuts_"],
        "system": ["capture_", "terminal_", "utilities_"],
    ]

    /// Tells an agent that the skills exist, because some clients show only their names, or nothing.
    static let instructions = """
        iMCP has a skill for each area, also at skill://<name>/SKILL.md. \
        Read the one for the area before your first change there, and when a call is refused. \
        Most are named for the app. The others are access (missing tools, refused calls), \
        device (alarms, timers, Health), phone (calls, voicemail, Voice Memos), \
        places (location, maps, weather), and system (camera, microphone, screen, Terminal).
        """

    /// The skills in the app, or none if the app was built without them.
    static let bundled: [SkillPackage] = {
        guard let directory = Bundle.main.url(forResource: "ServerSkills", withExtension: "bundle") else {
            log.fault("The app has no ServerSkills.bundle, so it serves no skills")
            return []
        }
        do {
            return try load(from: directory)
        } catch {
            log.fault("Couldn't load the skills: \(String(describing: error), privacy: .public)")
            return []
        }
    }()

    /// Reads each folder in `directory` as a skill, by name.
    static func load(from directory: URL) throws -> [SkillPackage] {
        try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: .skipsHiddenFiles
        )
        .filter { FileManager.default.fileExists(atPath: $0.appending(path: Skill.manifestFileName).path) }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }
        .map { try SkillPackage(path: $0.lastPathComponent, directory: $0) }
    }

    /// Whether a client that is offered `tools` gets the skill named `name`.
    static func isOffered(_ name: String, tools: Set<String>) -> Bool {
        guard let prefixes = toolPrefixes[name] else { return !tools.isEmpty }
        return tools.contains { tool in prefixes.contains { tool.hasPrefix($0) } }
    }
}

/// The skills that one client gets: those about the tools it is offered now.
///
/// The SDK answers skill requests, and reads of a skill's files, before the app's own handlers,
/// so the approval check is here.
struct ServerSkillCatalog: SkillCatalog {
    let skills: [SkillPackage]
    let gate: ConnectionApprovalGate
    /// The names of the tools that the client is offered.
    let offeredTools: @Sendable () async -> Set<String>

    private func offered() async throws -> [SkillPackage] {
        try await gate.requireApproval()
        let tools = await offeredTools()
        return skills.filter { ServerSkills.isOffered($0.path, tools: tools) }
    }

    func listSkills(cursor: String?, context: MCP.Server.HandlerContext) async throws -> ListSkills.Result {
        guard cursor == nil else { throw MCPError.invalidParams("Unknown cursor") }
        return ListSkills.Result(skills: try await offered().map(\.skill))
    }

    func skill(uri: String, context: MCP.Server.HandlerContext) async throws -> Skill? {
        try await offered().first { $0.skill.uri == uri }?.skill
    }

    func readResource(uri: String, context: MCP.Server.HandlerContext) async throws -> ReadResource.Result? {
        guard uri.hasPrefix("skill://") else { return nil }
        return try await InMemorySkillCatalog(offered()).readResource(uri: uri, context: context)
    }
}
