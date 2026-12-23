import Foundation
import MCP
import XCTest

final class ServerSkillsTests: XCTestCase {
    static let directory = URL(filePath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "App/ServerSkills.bundle")

    /// The tools of the services that this target doesn't build.
    private static let unbuilt: Set<String> = [
        "capture_record_audio", "capture_take_picture", "capture_take_screenshot",
        "location_current", "location_geocode", "location_reverse-geocode",
        "maps_directions", "maps_eta", "maps_explore", "maps_generate", "maps_search",
        "utilities_beep",
        "voice_memo_audio_fetch", "voice_memo_rename", "voice_memo_transcript_fetch", "voice_memos_fetch",
        "voicemail_audio_fetch", "voicemail_transcript_fetch", "voicemails_fetch",
        "weather_current", "weather_daily", "weather_hourly", "weather_minute",
    ]

    /// The services that this target builds.
    private let services: [any Service] = [
        AlarmsService.shared, CalendarService.shared, ContactsService.shared, DeviceService.shared,
        FilesService.shared, HealthService.shared, HomeService.shared, MailService.shared,
        MessageService.shared, MusicService.shared, NotesService.shared, PhoneService.shared,
        PhotosService.shared, RemindersService.shared, SafariService.shared, ShortcutsService.shared,
        TerminalService.shared,
    ]

    /// The tools of those services, whatever their settings.
    private var tools: Set<String> {
        Set(services.flatMap { $0.tools.map(\.name) }).union(Self.unbuilt)
    }

    func testEverySkillIsValidAndEveryToolHasOne() throws {
        let names = Set(try ServerSkills.load(from: Self.directory).map(\.path))
        XCTAssertEqual(names, Set(ServerSkills.toolPrefixes.keys).union(["access"]))
        for tool in tools {
            let covering = names.filter { $0 != "access" && ServerSkills.isOffered($0, tools: [tool]) }
            XCTAssertEqual(covering.count, 1, "\(tool) is in \(covering)")
        }
    }

    /// A renamed or removed tool must not live on in a skill.
    func testSkillsNameOnlyToolsAndFilesThatExist() throws {
        let tools = tools
        let prefixes = ServerSkills.toolPrefixes.values.flatMap { $0 }
        // Fields and examples that begin like a tool.
        let others: Set<String> = ["terminal_", "terminal_git"]
        for skill in try ServerSkills.load(from: Self.directory) {
            for (file, data) in skill.files {
                let text = String(decoding: data, as: UTF8.self)
                for match in text.matches(of: /`([a-z]+_[a-z_-]*)`/) {
                    let name = String(match.1)
                    guard prefixes.contains(where: { name.hasPrefix($0) }), !others.contains(name) else { continue }
                    XCTAssertTrue(tools.contains(name), "\(skill.path)/\(file) names \(name)")
                }
                for match in text.matches(of: /\]\(([^)]+)\)/) {
                    XCTAssertNotNil(skill.files[String(match.1)], "\(skill.path)/\(file) links to \(match.1)")
                }
            }
        }
    }

    /// "`tool` with `argument`" must name an argument, or one of its values, in the tool's schema.
    func testSkillsNameOnlyArgumentsThatTheToolTakes() throws {
        var schemas: [String: String] = [:]
        for tool in services.flatMap(\.tools) {
            schemas[tool.name] = String(decoding: try JSONEncoder().encode(tool.inputSchema), as: UTF8.self)
        }
        var checked = 0
        for skill in try ServerSkills.load(from: Self.directory) {
            for (file, data) in skill.files {
                let text = String(decoding: data, as: UTF8.self)
                for match in text.matches(of: /`([a-z_-]+)`,? with (?:only )?`([A-Za-z_]+)(?:: [^`]*)?`/) {
                    guard let schema = schemas[String(match.1)] else { continue }
                    checked += 1
                    XCTAssertTrue(
                        schema.contains("\"\(match.2)\""),
                        "\(skill.path)/\(file) passes \(match.2) to \(match.1)"
                    )
                }
            }
        }
        XCTAssertGreaterThan(checked, 10)
    }

    /// A client may show the agent only the skills' names, so the instructions explain the ones that aren't an app's.
    func testTheInstructionsNameTheSkillsThatArentAnApps() throws {
        XCTAssertFalse(ServerSkills.instructions.contains("\n"))
        for name in ["access", "device", "phone", "places", "system"] {
            XCTAssertTrue(ServerSkills.instructions.contains("\(name) ("), name)
        }
    }

    /// These services start with changes off, so their skills name tools that a client may not have.
    func testSkillsSayWhyAToolThatMakesChangesIsMissing() throws {
        let skills = try ServerSkills.load(from: Self.directory)
        for name in ["files", "messages", "music", "phone", "photos", "safari"] {
            let skill = try XCTUnwrap(skills.first { $0.path == name })
            let text = String(decoding: try XCTUnwrap(skill.files["SKILL.md"]), as: UTF8.self)
            XCTAssertTrue(text.contains("The `access` skill says which one it is."), name)
        }
    }

    func testAnUnapprovedClientGetsNoSkills() async throws {
        let gate = ConnectionApprovalGate()
        let server = MCP.Server(name: "test", version: "1", admissionCheck: gate.admissionCheck)
        await server.serveSkills(
            from: ServerSkillCatalog(skills: try ServerSkills.load(from: Self.directory), gate: gate) {
                ["notes_fetch"]
            }
        )
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await server.start(transport: serverTransport)
        let client = MCP.Client(name: "test", version: "1", configuration: .handshake)
        try await client.connect(transport: clientTransport)
        do {
            _ = try await client.readResource(uri: "skill://notes/SKILL.md")
            XCTFail("An unapproved client read a skill")
        } catch {}

        try await gate.approve { true }
        let read = try await client.readResource(uri: "skill://notes/SKILL.md")
        XCTAssertFalse(read.contents.isEmpty)
        let resources = try await client.listResources().resources.map(\.uri)
        XCTAssertEqual(Set(resources), ["skill://access/SKILL.md", "skill://notes/SKILL.md"])
        await client.disconnect()
        await server.stop()
    }
}
