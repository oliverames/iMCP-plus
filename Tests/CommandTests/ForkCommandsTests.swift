import ArgumentParser
import Foundation
import MCP
import XCTest

final class ForkCommandsTests: XCTestCase {
    private struct NoMobile: MobileBackend {
        struct Unavailable: Error {}
        func call(_ tool: String, _ input: [String: Value]) async throws -> Value { throw Unavailable() }
    }

    func testSafariCommandsMatchTheTools() throws {
        try assertCommands(of: SafariCommand.self, match: SafariService.shared.tools)
    }

    func testHealthCommandsMatchTheTools() throws {
        let tools = MobileTools.tools(for: .health, backend: NoMobile()).filter { $0.name != MobileTools.statusTool }
        try assertCommands(of: HealthCommand.self, match: tools)
    }

    func testAlarmsCommandsMatchTheTools() throws {
        let tools = MobileTools.tools(for: .alarms, backend: NoMobile()).filter { $0.name != MobileTools.statusTool }
        try assertCommands(of: AlarmsCommand.self, match: tools)
    }

    func testDeviceCommandsMatchTheTools() throws {
        let tools = MobileTools.tools(for: .device, backend: NoMobile())
        try assertCommands(of: DeviceCommand.self, match: tools)
    }

    func testTerminalCoreCommandsMatchCoreTools() throws {
        let core: Set<String> = ["terminal_discover", "terminal_job"]
        let tools = TerminalService.shared.tools.filter { core.contains($0.name) }
        try assertCommands(of: TerminalServiceCommand.self, match: tools)
    }

    func testStatusIncludesForkServicesAndExtraForkTools() {
        let services = StatusCommand.Report.services(
            in: CommandTable.services,
            offered: [
                "safari_tabs_list",
                "health_fetch",
                "alarms_list",
                "device_status",
                "terminal_discover",
                "files_download",
                "notes_status",
                "messages_send",
            ]
        )
        XCTAssertEqual(services.first { $0.id == "safari" }?.tools, ["safari_tabs_list"])
        XCTAssertEqual(services.first { $0.id == "health" }?.tools, ["health_fetch"])
        XCTAssertEqual(services.first { $0.id == "alarms" }?.tools, ["alarms_list"])
        XCTAssertEqual(services.first { $0.id == "device" }?.tools, ["device_status"])
        XCTAssertEqual(services.first { $0.id == "terminal" }?.tools, ["terminal_discover"])
        XCTAssertTrue(services.first { $0.id == "files" }?.tools.contains("files_download") == true)
        XCTAssertTrue(services.first { $0.id == "notes" }?.tools.contains("notes_status") == true)
        XCTAssertTrue(services.first { $0.id == "messages" }?.tools.contains("messages_send") == true)
    }
}
