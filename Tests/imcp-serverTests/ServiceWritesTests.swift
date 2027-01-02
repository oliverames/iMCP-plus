import Foundation
import MCP
import XCTest
import os

/// These tests use a private `UserDefaults` suite and fake services; they change no real data.
final class ServiceWritesTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "ServiceWritesTests.\(UUID().uuidString)"
        defaults = TestDefaults.suite(named: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    /// A service with one read tool, one tool that says it writes,
    /// and one that doesn't say either way, which MCP treats as a write.
    private final class FakeService: Service, @unchecked Sendable {
        let writesEnabledByDefault: Bool
        let ran = OSAllocatedCounter()

        init(writesEnabledByDefault: Bool) {
            self.writesEnabledByDefault = writesEnabledByDefault
        }

        var tools: [Tool] {
            Tool(
                name: "fake_read",
                description: "Reads",
                inputSchema: .object(properties: [:], additionalProperties: false),
                annotations: .init(readOnlyHint: true, openWorldHint: false)
            ) { _ in
                self.ran.increment()
                return "read"
            }
            Tool(
                name: "fake_write",
                description: "Writes",
                inputSchema: .object(properties: [:], additionalProperties: false),
                annotations: .init(readOnlyHint: false, destructiveHint: true, openWorldHint: false)
            ) { _ in
                self.ran.increment()
                return "wrote"
            }
            Tool(
                name: "fake_unmarked",
                description: "Doesn't say",
                inputSchema: .object(properties: [:], additionalProperties: false),
                annotations: .init(destructiveHint: true, openWorldHint: false)
            ) { _ in
                self.ran.increment()
                return "wrote"
            }
        }
    }

    private func listed(_ service: FakeService) -> Set<String> {
        Set(service.listedTools(defaults: defaults).map(\.name))
    }

    // MARK: - Classification

    func testAToolThatDoesNotSayItOnlyReadsIsAWrite() {
        let service = FakeService(writesEnabledByDefault: true)
        XCTAssertEqual(service.writeToolNames, ["fake_write", "fake_unmarked"])
        XCTAssertTrue(service.hasWriteTools)
    }

    func testShippedServicesClassifyTheirWriteTools() {
        XCTAssertEqual(
            MusicService.shared.writeToolNames,
            MusicPlaylistWrites.toolNames.union(["music_control", "music_library_add"])
        )
        XCTAssertEqual(
            MailService.shared.writeToolNames,
            [
                "mail_compose", "mail_draft_create", "mail_forward_draft", "mail_reply_draft",
                "mail_messages_archive", "mail_messages_move", "mail_messages_flag",
                "mail_messages_mark_read", "mail_messages_open", "mail_mailboxes_create",
                "mail_rule_set_enabled", "mail_template_save", "mail_template_delete",
            ]
        )
    }

    /// The camera, microphone, and screen tools need "Allow tools that make changes", like any write.
    func testCaptureToolsAreWrites() {
        let annotations = CaptureConfirmation.annotations(title: "Take Picture")
        XCTAssertEqual(annotations.readOnlyHint, false)
        XCTAssertEqual(annotations.destructiveHint, false)
        let tool = Tool(
            name: "capture_take_picture",
            description: "Takes a picture.",
            inputSchema: .object(properties: [:], additionalProperties: false),
            annotations: annotations
        ) { _ in "captured" }
        XCTAssertTrue(tool.isWrite)
    }

    // MARK: - Defaults

    func testServicesThatAlreadyHadWritesStartWithThemOn() {
        XCTAssertTrue(MailService.shared.writesEnabledByDefault)
    }

    /// Music's write tools are off for new installs, and stay on for installs that used Music before.
    func testMusicWritesAreOffForNewInstallsOnly() {
        let music = MusicService.shared
        XCTAssertFalse(music.writesEnabledByDefault)
        ServiceWrites.keepEarlierDefault(true, serviceID: music.serviceID, ifOn: "musicEnabled", defaults: defaults)
        XCTAssertFalse(music.areWritesEnabled(defaults: defaults))

        defaults.removePersistentDomain(forName: suiteName)
        defaults.set(true, forKey: "musicEnabled")
        ServiceWrites.keepEarlierDefault(true, serviceID: music.serviceID, ifOn: "musicEnabled", defaults: defaults)
        XCTAssertTrue(music.areWritesEnabled(defaults: defaults))

        // Someone who has Music off gets the new default, also when they turn it on later.
        defaults.removePersistentDomain(forName: suiteName)
        defaults.set(false, forKey: "musicEnabled")
        ServiceWrites.keepEarlierDefault(true, serviceID: music.serviceID, ifOn: "musicEnabled", defaults: defaults)
        defaults.set(true, forKey: "musicEnabled")
        ServiceWrites.keepEarlierDefault(true, serviceID: music.serviceID, ifOn: "musicEnabled", defaults: defaults)
        XCTAssertFalse(music.areWritesEnabled(defaults: defaults))

        // A choice the person made is kept, and the step runs once.
        defaults.removePersistentDomain(forName: suiteName)
        defaults.set(true, forKey: "musicEnabled")
        ServiceWrites.setEnabled(false, serviceID: music.serviceID, defaults: defaults)
        ServiceWrites.keepEarlierDefault(true, serviceID: music.serviceID, ifOn: "musicEnabled", defaults: defaults)
        XCTAssertFalse(music.areWritesEnabled(defaults: defaults))
        defaults.removeObject(forKey: ServiceWrites.settingKey(forService: music.serviceID))
        ServiceWrites.keepEarlierDefault(true, serviceID: music.serviceID, ifOn: "musicEnabled", defaults: defaults)
        XCTAssertFalse(music.areWritesEnabled(defaults: defaults))
    }

    func testANewServiceWithWritesStartsWithThemOff() {
        let service = FakeService(writesEnabledByDefault: false)
        XCTAssertFalse(service.areWritesEnabled(defaults: defaults))
        XCTAssertEqual(listed(service), ["fake_read"])
    }

    func testAChoiceOverridesTheDefaultEitherWay() {
        let off = FakeService(writesEnabledByDefault: true)
        ServiceWrites.setEnabled(false, serviceID: off.serviceID, defaults: defaults)
        XCTAssertFalse(off.areWritesEnabled(defaults: defaults))

        defaults.removePersistentDomain(forName: suiteName)
        let on = FakeService(writesEnabledByDefault: false)
        ServiceWrites.setEnabled(true, serviceID: on.serviceID, defaults: defaults)
        XCTAssertTrue(on.areWritesEnabled(defaults: defaults))
    }

    // MARK: - Names in the log

    /// A tool that is off keeps its name in the log, and text that a client makes up doesn't appear.
    func testLogNamesOnlyTheToolsThatServicesHave() {
        let service = FakeService(writesEnabledByDefault: false)
        XCTAssertFalse(service.isToolListed("fake_write", defaults: defaults))

        let names = LoggableToolNames(services: [service])
        XCTAssertEqual(names.label(for: "fake_read"), "fake_read")
        XCTAssertEqual(names.label(for: "fake_write"), "fake_write")
        XCTAssertEqual(names.label(for: "alice@example.com"), "unknown tool")
    }

    // MARK: - Listing and refusing

    func testListingHidesWriteToolsWhileOffAndShowsThemWhenOn() {
        let service = FakeService(writesEnabledByDefault: false)
        XCTAssertFalse(service.isToolListed("fake_write", defaults: defaults))
        XCTAssertFalse(service.isToolListed("fake_unmarked", defaults: defaults))
        XCTAssertTrue(service.isToolListed("fake_read", defaults: defaults))

        ServiceWrites.setEnabled(true, serviceID: service.serviceID, defaults: defaults)
        XCTAssertEqual(listed(service), ["fake_read", "fake_write", "fake_unmarked"])
    }

    func testCallsToWriteToolsAreRefusedWhileOffAndChangeNothing() async throws {
        let service = FakeService(writesEnabledByDefault: false)
        for name in ["fake_write", "fake_unmarked"] {
            do {
                _ = try await service.call(tool: name, with: [:], defaults: defaults)
                XCTFail("\(name) ran while writes were off")
            } catch {
                XCTAssertEqual(error as? WritesDisabledError, WritesDisabledError(tool: name))
                XCTAssertTrue("\(error)".contains("Allow tools that make changes"))
            }
        }
        XCTAssertEqual(service.ran.value, 0)

        let value = try await service.call(tool: "fake_read", with: [:], defaults: defaults)
        XCTAssertEqual(value, "read")
        XCTAssertEqual(service.ran.value, 1)
    }

    func testCallsRunOnceWritesAreOnAndStopWhenTurnedOffAgain() async throws {
        let service = FakeService(writesEnabledByDefault: false)
        ServiceWrites.setEnabled(true, serviceID: service.serviceID, defaults: defaults)
        let value = try await service.call(tool: "fake_write", with: [:], defaults: defaults)
        XCTAssertEqual(value, "wrote")

        ServiceWrites.setEnabled(false, serviceID: service.serviceID, defaults: defaults)
        do {
            _ = try await service.call(tool: "fake_write", with: [:], defaults: defaults)
            XCTFail("ran after writes were turned off")
        } catch {
            XCTAssertTrue(error is WritesDisabledError)
        }
    }

    func testAnUnknownToolStillGetsNoAnswer() async throws {
        let service = FakeService(writesEnabledByDefault: false)
        let value = try await service.call(tool: "nope", with: [:], defaults: defaults)
        XCTAssertNil(value)
    }

    func testSettingsAreKeptPerService() {
        let a = FakeService(writesEnabledByDefault: false)
        ServiceWrites.setEnabled(true, serviceID: "OtherService", defaults: defaults)
        XCTAssertFalse(a.areWritesEnabled(defaults: defaults))
        XCTAssertEqual(ServiceWrites.settingKey(forService: "NotesService"), "writesEnabled.NotesService")
    }

    // MARK: - Migration

    private var notesKey: String { ServiceWrites.settingKey(forService: ServiceWrites.notesServiceID) }

    func testTheOldNotesSettingMovesToTheNewKey() {
        defaults.set(true, forKey: ServiceWrites.legacyNotesKey)
        ServiceWrites.migrateLegacySettings(defaults: defaults)
        XCTAssertEqual(defaults.object(forKey: notesKey) as? Bool, true)
        XCTAssertNil(defaults.object(forKey: ServiceWrites.legacyNotesKey))
    }

    func testAnOldOffChoiceStaysOff() {
        defaults.set(false, forKey: ServiceWrites.legacyNotesKey)
        ServiceWrites.migrateLegacySettings(defaults: defaults)
        XCTAssertEqual(defaults.object(forKey: notesKey) as? Bool, false)
    }

    func testMigrationKeepsAChoiceAlreadyMadeUnderTheNewKey() {
        defaults.set(false, forKey: notesKey)
        defaults.set(true, forKey: ServiceWrites.legacyNotesKey)
        ServiceWrites.migrateLegacySettings(defaults: defaults)
        XCTAssertEqual(defaults.object(forKey: notesKey) as? Bool, false)
        XCTAssertNil(defaults.object(forKey: ServiceWrites.legacyNotesKey))
    }

    func testMigrationWithNothingToMoveSetsNothing() {
        ServiceWrites.migrateLegacySettings(defaults: defaults)
        XCTAssertNil(defaults.object(forKey: notesKey))
    }

    func testMigratingTwiceChangesNothingMore() {
        defaults.set(true, forKey: ServiceWrites.legacyNotesKey)
        ServiceWrites.migrateLegacySettings(defaults: defaults)
        ServiceWrites.setEnabled(false, serviceID: ServiceWrites.notesServiceID, defaults: defaults)
        ServiceWrites.migrateLegacySettings(defaults: defaults)
        XCTAssertEqual(defaults.object(forKey: notesKey) as? Bool, false)
    }

    // MARK: - Settings pane

    func testSettingsPutsReadToolsAndWriteToolsInTheirOwnSections() {
        let sections = ServiceToolSections(tools: FakeService(writesEnabledByDefault: true).tools)
        XCTAssertEqual(sections.readTools.map(\.name), ["fake_read"])
        XCTAssertEqual(sections.writeTools.map(\.name), ["fake_write", "fake_unmarked"])
        XCTAssertEqual(sections.readToolsHeader, "Read-Only Tools")
    }

    func testAServiceWithOnlyOneKindOfToolHasOneSection() {
        let reads = ServiceToolSections(tools: FakeService(writesEnabledByDefault: true).tools.filter { !$0.isWrite })
        XCTAssertEqual(reads.readTools.map(\.name), ["fake_read"])
        XCTAssertTrue(reads.writeTools.isEmpty)
        // Without write tools, "Read-Only" says nothing, so the section is just "Tools".
        XCTAssertEqual(reads.readToolsHeader, "Tools")

        let writes = ServiceToolSections(tools: FakeService(writesEnabledByDefault: true).tools.filter(\.isWrite))
        XCTAssertTrue(writes.readTools.isEmpty)
        XCTAssertEqual(writes.writeTools.map(\.name), ["fake_write", "fake_unmarked"])
    }

    func testAllowWritesIsDimmedWithItsStoredStateWhileTheServiceIsOff() {
        XCTAssertEqual(
            ToolSwitchState.allowWrites(isServiceOn: false, areWritesEnabled: true),
            ToolSwitchState(isOn: true, isEnabled: false)
        )
        XCTAssertEqual(
            ToolSwitchState.allowWrites(isServiceOn: false, areWritesEnabled: false),
            ToolSwitchState(isOn: false, isEnabled: false)
        )
        XCTAssertEqual(
            ToolSwitchState.allowWrites(isServiceOn: true, areWritesEnabled: true),
            ToolSwitchState(isOn: true, isEnabled: true)
        )
        XCTAssertEqual(
            ToolSwitchState.allowWrites(isServiceOn: true, areWritesEnabled: false),
            ToolSwitchState(isOn: false, isEnabled: true)
        )
    }

    func testAWriteToolShowsNoSwitchWhileWritesAreOff() {
        for isServiceOn in [false, true] {
            for isToolEnabled in [false, true] {
                XCTAssertEqual(
                    ToolSwitchState.tool(
                        isWrite: true,
                        isToolEnabled: isToolEnabled,
                        isServiceOn: isServiceOn,
                        areWritesEnabled: false
                    ),
                    // The stored setting is kept for when writes come back on.
                    ToolSwitchState(isOn: isToolEnabled, isEnabled: false, showsSwitch: false)
                )
            }
        }
    }

    func testAWriteToolShowsItsOwnSwitchWhileWritesAreOn() {
        XCTAssertEqual(
            ToolSwitchState.tool(isWrite: true, isToolEnabled: true, isServiceOn: true, areWritesEnabled: true),
            ToolSwitchState(isOn: true, isEnabled: true)
        )
        XCTAssertEqual(
            ToolSwitchState.tool(isWrite: true, isToolEnabled: false, isServiceOn: true, areWritesEnabled: true),
            ToolSwitchState(isOn: false, isEnabled: true)
        )
        // While the service is off, the row is dimmed but keeps its switch.
        XCTAssertEqual(
            ToolSwitchState.tool(isWrite: true, isToolEnabled: true, isServiceOn: false, areWritesEnabled: true),
            ToolSwitchState(isOn: true, isEnabled: false)
        )
    }

    func testAReadToolDoesNotDependOnWrites() {
        XCTAssertEqual(
            ToolSwitchState.tool(isWrite: false, isToolEnabled: true, isServiceOn: true, areWritesEnabled: false),
            ToolSwitchState(isOn: true, isEnabled: true)
        )
        XCTAssertEqual(
            ToolSwitchState.tool(isWrite: false, isToolEnabled: true, isServiceOn: false, areWritesEnabled: false),
            ToolSwitchState(isOn: true, isEnabled: false)
        )
    }

    /// The server lists a tool when its service is on, `listedTools` includes it, and it isn't turned off.
    /// For every combination of the three switches, a tool's row in Settings is enabled with its switch on exactly then.
    func testEachToolSwitchShowsWhatClientsAreOffered() {
        let service = FakeService(writesEnabledByDefault: false)
        for isServiceOn in [false, true] {
            for areWritesEnabled in [false, true] {
                ServiceWrites.setEnabled(areWritesEnabled, serviceID: service.serviceID, defaults: defaults)
                for tool in service.tools {
                    for isToolEnabled in [false, true] {
                        let state = ToolSwitchState.tool(
                            isWrite: tool.isWrite,
                            isToolEnabled: isToolEnabled,
                            isServiceOn: isServiceOn,
                            areWritesEnabled: service.areWritesEnabled(defaults: defaults)
                        )
                        let isOffered =
                            isServiceOn && isToolEnabled && service.isToolListed(tool.name, defaults: defaults)
                        XCTAssertEqual(
                            state.isAvailable,
                            isOffered,
                            "\(tool.name), service \(isServiceOn), writes \(areWritesEnabled), tool \(isToolEnabled)"
                        )
                    }
                }
            }
        }
    }

    // MARK: - Capture confirmations

    func testCaptureConfirmationsNameWhatWillBeCaptured() {
        let picture = CaptureConfirmation.picture(camera: "FaceTime HD Camera", delay: 2.5, clientName: "Claude")
        XCTAssertEqual(picture.action, "Take Picture")
        XCTAssertEqual(picture.clientName, "Claude")
        XCTAssertEqual(picture.details.map(\.label), ["Camera", "Delay"])
        XCTAssertEqual(picture.details.map(\.value), ["FaceTime HD Camera", "2.5 seconds"])

        let audio = CaptureConfirmation.audio(
            currentInput: "Studio Display Microphone",
            duration: 300,
            clientName: nil
        )
        XCTAssertEqual(audio.action, "Record Audio")
        XCTAssertNil(audio.clientName)
        XCTAssertEqual(
            audio.details.map(\.value),
            ["The system input when recording starts, now \"Studio Display Microphone\"", "300 seconds"]
        )
        let noInput = CaptureConfirmation.audio(currentInput: nil, duration: 10, clientName: nil)
        XCTAssertEqual(noInput.details.first?.value, "The system input when recording starts")

        XCTAssertEqual(CaptureConfirmation.seconds(1), "1 second")
        XCTAssertEqual(CaptureConfirmation.seconds(0), "0 seconds")
        XCTAssertEqual(CaptureConfirmation.seconds(0.25), "0.3 seconds")
    }

    func testScreenshotConfirmationsNameTheAppBeforeTheTitle() {
        let display = CaptureConfirmation.screenshot(.display(id: 1), clientName: nil)
        XCTAssertEqual(display.action, "Take Screenshot")
        XCTAssertEqual(display.details.map(\.value), ["The whole screen of display 1"])

        let title = String(repeating: "A long title ", count: 100)
        let window = CaptureConfirmation.screenshot(.window(id: 42, app: "Mail", title: title), clientName: nil)
        XCTAssertEqual(window.details.map(\.label), ["Captures", "App", "Window ID", "Title"])
        XCTAssertEqual(window.details.prefix(3).map(\.value), ["One window", "Mail", "42"])
        XCTAssertTrue(window.details[3].value.hasSuffix("…"))

        let untitled = CaptureConfirmation.screenshot(.window(id: 7, app: nil, title: ""), clientName: nil)
        XCTAssertEqual(untitled.details.map(\.value), ["One window", "An unknown app", "7"])

        let app = CaptureConfirmation.screenshot(
            .application(name: "Mail", bundleID: "com.apple.mail", displayID: 2),
            clientName: nil
        )
        XCTAssertEqual(app.details.map(\.label), ["Captures", "App", "Bundle ID"])
        XCTAssertEqual(
            app.details.map(\.value),
            ["The app's on-screen windows on display 2", "Mail", "com.apple.mail"]
        )

    }

    /// Approves after turning the setting off, as if the person turned it off while the window was open.
    private struct ApproveAfter: OutboundConfirming {
        let whileOpen: @Sendable () -> Void
        func confirm(_ request: OutboundConfirmationRequest) async -> OutboundConfirmationAnswer {
            whileOpen()
            return .approved
        }
    }

    func testACaptureStopsWhenWritesAreTurnedOffWhileTheWindowIsOpen() async {
        let writes = WritesSwitch()
        do {
            try await CaptureConfirmation.approve(
                CaptureConfirmation.picture(camera: "FaceTime HD Camera", delay: 0, clientName: nil),
                tool: "capture_take_picture",
                confirmer: ApproveAfter { writes.isOn = false },
                areWritesEnabled: { writes.isOn }
            )
            XCTFail("An approved capture went ahead after writes were turned off")
        } catch {
            XCTAssertEqual(error as? WritesDisabledError, WritesDisabledError(tool: "capture_take_picture"))
        }
    }

    func testACaptureGoesAheadWhenWritesStayOn() async throws {
        let writes = WritesSwitch()
        try await CaptureConfirmation.approve(
            CaptureConfirmation.picture(camera: "FaceTime HD Camera", delay: 0, clientName: nil),
            tool: "capture_take_picture",
            confirmer: ApproveAfter {},
            areWritesEnabled: { writes.isOn }
        )
    }

    func testAHomeChangeStopsWhenWritesAreTurnedOffWhileTheWindowIsOpen() async throws {
        let writes = WritesSwitch()
        let sent = OSAllocatedCounter()
        let request = try HomeConfirmation.request(
            tool: "scenes_execute",
            input: ["scene": "id"],
            names: [:],
            clientName: nil
        )
        do {
            try await HomeConfirmation.approve(
                request,
                tool: "scenes_execute",
                confirmer: ApproveAfter { writes.isOn = false },
                connect: {},
                areWritesEnabled: { writes.isOn },
                send: { sent.increment() }
            )
            XCTFail("An approved Home change went ahead after writes were turned off")
        } catch {
            XCTAssertEqual(error as? WritesDisabledError, WritesDisabledError(tool: "scenes_execute"))
        }
        XCTAssertEqual(sent.value, 0)
    }

    func testAMessageStopsWhenWritesAreTurnedOffWhileTheWindowIsOpen() async throws {
        let writes = WritesSwitch()
        do {
            _ = try await MessageService.send(
                .init(destination: .recipient("+15551234567", .iMessage), text: "Hi"),
                identity: .init(conversation: "handle:+15551234567", service: "iMessage", text: "Hi"),
                confirmation: OutboundConfirmationRequest(action: "Send Message", clientName: nil, details: []),
                confirmer: ApproveAfter { writes.isOn = false },
                areWritesEnabled: { writes.isOn },
                deliver: { _ in
                    XCTFail("An approved message was sent after writes were turned off")
                    return nil
                },
                locate: { _, _ in nil }
            )
            XCTFail("An approved message went ahead after writes were turned off")
        } catch {
            XCTAssertEqual(error as? WritesDisabledError, WritesDisabledError(tool: "messages_send"))
        }
    }

    func testAnAttachmentStopsWhenWritesAreTurnedOffWhileTheWindowIsOpen() async throws {
        let name = "ServiceWritesTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(TestDefaults.suite(named: name))
        defer { defaults.removePersistentDomain(forName: name) }
        ServiceWrites.setEnabled(true, serviceID: "MessageService", defaults: defaults)
        nonisolated(unsafe) let shared = defaults
        let service = MessageService(
            confirmer: ApproveAfter {
                ServiceWrites.setEnabled(false, serviceID: "MessageService", defaults: shared)
            },
            defaults: defaults,
            automationCheck: {},
            // Sending needs the staged file, so this error keeps a failing test from sending anything.
            stager: .init(stage: { _, _ in throw MessageService.SendError.stagingFailed("staged") }, remove: { _ in })
        )
        do {
            _ = try await service.call(
                tool: "messages_send_attachment",
                with: ["recipient": "+15551234567", "name": "a.txt", "base64": "YQ=="],
                defaults: defaults
            )
            XCTFail("An approved attachment went ahead after writes were turned off")
        } catch {
            XCTAssertEqual(error as? WritesDisabledError, WritesDisabledError(tool: "messages_send_attachment"))
        }
    }

    /// An email alarm can send the event to someone else, so the person sees every address. Other alarms don't ask.
    func testAnEmailAlarmIsApprovedFirst() async throws {
        struct Declining: OutboundConfirming {
            let asked: OSAllocatedUnfairLock<[OutboundConfirmationRequest]>
            func confirm(_ request: OutboundConfirmationRequest) async -> OutboundConfirmationAnswer {
                asked.withLock { $0.append(request) }
                return .declined
            }
        }
        let asked = OSAllocatedUnfairLock<[OutboundConfirmationRequest]>(initialState: [])
        func approve(_ items: [EmailAlarms]) async throws {
            try await CalendarService.shared.approveEmailAlarms(
                of: items,
                label: "Event",
                tool: "events_create",
                action: "Create Event",
                confirmer: Declining(asked: asked)
            )
        }
        let email: Value = ["minutes": 0, "emailAddress": "a@example.com"]
        try await approve([EmailAlarms([:]), EmailAlarms(["alarms": [["minutes": 5]]])])
        // An address that the alarms already have needs no answer.
        try await approve([EmailAlarms(["alarms": [email]], current: ["A@example.com"])])
        XCTAssertTrue(asked.withLock { $0.isEmpty })
        XCTAssertEqual(EmailAlarms(["alarm": email]).addresses, ["a@example.com"])
        XCTAssertEqual(EmailAlarms(["location_alarm": email]).addresses, ["a@example.com"])
        do {
            // Only what is emailed is shown, and only once.
            try await approve([
                EmailAlarms(["alarms": [["minutes": 5], email]], title: "Lunch", notes: "Bring cash"),
                EmailAlarms(["title": "Dinner", "alarms": [["minutes": 5]]]),
                EmailAlarms(["title": "Tea", "alarms": [email]]),
            ])
            XCTFail("A declined email alarm went ahead")
        } catch is OutboundConfirmationError {}
        let request = try XCTUnwrap(asked.withLock { $0.first })
        XCTAssertEqual(request.details.map(\.value), ["a@example.com", "Lunch, Tea"])
        XCTAssertEqual(request.body, "Bring cash")
    }

    func testAListInvitationStopsWhenWritesAreTurnedOffWhileTheWindowIsOpen() async throws {
        let writes = WritesSwitch()
        do {
            _ = try await RemindersPrivate.shareWithApproval(
                .init(
                    action: RemindersPrivate.sharingAction,
                    args: ["mode": "invite", "list": "Trip", "address": "a@example.com"]
                ),
                performer: { request in
                    XCTAssertEqual(request.action, RemindersPrivate.sharingPreviewAction)
                    return [:]
                },
                confirmer: ApproveAfter { writes.isOn = false },
                areWritesEnabled: { writes.isOn },
                clientName: nil
            )
            XCTFail("An approved invitation went ahead after writes were turned off")
        } catch {
            XCTAssertEqual(error as? WritesDisabledError, WritesDisabledError(tool: "reminders_list_sharing"))
        }
    }

    /// The setting is read after the connection is back, immediately before the change is sent.
    func testAHomeChangeStopsWhenWritesAreTurnedOffWhileReconnecting() async throws {
        let writes = WritesSwitch()
        let sent = OSAllocatedCounter()
        let request = try HomeConfirmation.request(
            tool: "scenes_execute",
            input: ["scene": "id"],
            names: [:],
            clientName: nil
        )
        do {
            try await HomeConfirmation.approve(
                request,
                tool: "scenes_execute",
                confirmer: ApproveAfter {},
                connect: { writes.isOn = false },
                areWritesEnabled: { writes.isOn },
                send: { sent.increment() }
            )
            XCTFail("An approved Home change went ahead after writes were turned off")
        } catch {
            XCTAssertEqual(error as? WritesDisabledError, WritesDisabledError(tool: "scenes_execute"))
        }
        XCTAssertEqual(sent.value, 0)
    }

    /// A reconnect can finish after the caller cancels, and the change must not go out then.
    func testAHomeChangeStopsWhenCancelledWhileReconnecting() async throws {
        let sent = OSAllocatedCounter()
        let request = try HomeConfirmation.request(
            tool: "scenes_execute",
            input: ["scene": "id"],
            names: [:],
            clientName: nil
        )
        let change = Task {
            try await HomeConfirmation.approve(
                request,
                tool: "scenes_execute",
                confirmer: ApproveAfter {},
                connect: { withUnsafeCurrentTask { $0?.cancel() } },
                areWritesEnabled: { true },
                send: { sent.increment() }
            )
        }
        do {
            try await change.value
            XCTFail("An approved Home change went ahead after the call was cancelled")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(sent.value, 0)
    }

    func testAHomeChangeGoesAheadOnceWhenWritesStayOn() async throws {
        let writes = WritesSwitch()
        let sent = OSAllocatedCounter()
        let request = try HomeConfirmation.request(
            tool: "scenes_execute",
            input: ["scene": "id"],
            names: [:],
            clientName: nil
        )
        try await HomeConfirmation.approve(
            request,
            tool: "scenes_execute",
            confirmer: ApproveAfter {},
            connect: {},
            areWritesEnabled: { writes.isOn },
            send: { sent.increment() }
        )
        XCTAssertEqual(sent.value, 1)
    }
}

/// An "Allow tools that make changes" setting that a `Sendable` closure can turn off.
private final class WritesSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var value = true

    var isOn: Bool {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

/// A counter that a `Sendable` tool closure can bump.
final class OSAllocatedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
    func decrement() { lock.withLock { count -= 1 } }
    func raise(to value: Int) { lock.withLock { count = max(count, value) } }
}

/// These tests encode a fake tool; they change no real data.
final class ToolDefinitionTests: XCTestCase {
    private let tool = Tool(
        name: "fake_write",
        description: "Writes a thing.",
        inputSchema: .object(
            properties: ["path": .string(description: "A/B path")],
            required: ["path"],
            additionalProperties: false
        ),
        annotations: .init(title: "Write a Thing", readOnlyHint: false, destructiveHint: true)
    ) { _ in "wrote" }

    func testTheDefinitionIsTheListedToolAsPrettyJSONWithSortedKeys() throws {
        let json = try tool.definitionJSON()

        // The same value that the server lists.
        let listed = try JSONEncoder().encode(try tool.listing())
        XCTAssertEqual(
            try JSONDecoder().decode(Value.self, from: Data(json.utf8)),
            try JSONDecoder().decode(Value.self, from: listed)
        )

        // Clients show the top-level title in place of the name.
        XCTAssertEqual(try tool.listing().title, "Write a Thing")
        XCTAssertTrue(json.contains("\n"))
        XCTAssertTrue(json.contains("A/B path"), "slashes aren't escaped")
        let keys = ["annotations", "description", "inputSchema", "name"]
        let positions = keys.map { json.range(of: "\"\($0)\"")!.lowerBound }
        XCTAssertEqual(positions, positions.sorted())
        XCTAssertTrue(json.contains("\"title\" : \"Write a Thing\""))
    }

    func testClientsReadAnErrorsMessageNotItsSwiftDescription() {
        XCTAssertEqual(
            ToolErrorText.message(for: CalendarSelectionError.notShared("Groceries", kind: .reminderList)),
            CalendarSelectionError.notShared("Groceries", kind: .reminderList).errorDescription
        )
        XCTAssertFalse(
            ToolErrorText.message(for: CalendarSelectionError.notShared("Groceries", kind: .reminderList))
                .contains("SelectionKind")
        )
        XCTAssertEqual(
            ToolErrorText.message(for: WritesDisabledError(tool: "x")),
            WritesDisabledError(tool: "x").description
        )
        // An error nobody reviewed for clients can hold private data, so it's only named.
        struct Plain: Error, CustomNSError { static let errorDomain = "PlainError" }
        XCTAssertEqual(ToolErrorText.message(for: Plain()), "The operation failed (PlainError 1)")
        let system = NSError(
            domain: "MusicServiceError",
            code: 1,
            userInfo: [
                NSLocalizedDescriptionKey: "Apple Music access not authorized.",
                NSLocalizedRecoverySuggestionErrorKey: "Allow it in System Settings.",
            ]
        )
        XCTAssertEqual(
            ToolErrorText.message(for: system),
            "Apple Music access not authorized. Allow it in System Settings. (MusicServiceError 1)"
        )
        struct Music: Error, CustomStringConvertible {
            let description = """
                MusicDataRequest.Error(
                  status: 400,
                  title: "Invalid Parameter Value",
                  detailText: "Value must be an integer less than or equal to 25",
                  originalResponse: MusicDataResponse(data: 300 bytes)
                )
                """
        }
        XCTAssertEqual(
            ToolErrorText.message(for: Music()),
            "Apple Music refused the request: Invalid Parameter Value. Value must be an integer less than or equal to 25"
        )
        // Apple's fixed sentences say what to do next, and a file error's text can name a file.
        // MKErrorDomain uses iMCP's own fixed messages (tested in ConnectionApprovalGateTests).
        for domain in ["EKErrorDomain", "com.apple.healthkit", "WeatherKit.WeatherError"] {
            let refusal = NSError(domain: domain, code: 2, userInfo: [NSLocalizedDescriptionKey: "Not available."])
            XCTAssertEqual(ToolErrorText.message(for: refusal), "Not available. (\(domain) 2)")
        }
        XCTAssertEqual(
            ToolErrorText.message(
                for: CocoaError(
                    .fileReadNoPermission,
                    userInfo: [NSLocalizedDescriptionKey: "/Users/example/private.txt can't be read."]
                )
            ),
            "The operation failed (NSCocoaErrorDomain 257)"
        )
        XCTAssertEqual(
            ToolErrorText.message(for: JournalStorage.NotReplaced(fileName: "operations.json")),
            "could not replace operations.json"
        )
        // What iMCP+ writes about an unclear change stays, and the system's text in it doesn't.
        let unclear = NotesUnclearOutcome(
            underlying: CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: "/Users/example/private.txt"]),
            advice: "Read the note before trying again."
        )
        XCTAssertEqual(
            ToolErrorText.message(for: unclear),
            "The operation failed (NSCocoaErrorDomain 4) Read the note before trying again."
        )
    }
}

/// "Show cards only for changes" leaves the widget off tools that only read, and keeps it on the rest.
final class ResultCardsTests: XCTestCase {
    private let suiteName = "ResultCardsTests.\(UUID().uuidString)"
    private lazy var defaults: UserDefaults = TestDefaults.suite(named: suiteName)!

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func tool(_ name: String, readOnly: Bool?, meta: [String: Value]? = nil) -> Tool {
        Tool(
            name: name,
            description: name,
            inputSchema: .object(properties: [:], additionalProperties: false),
            annotations: .init(readOnlyHint: readOnly),
            meta: meta
        ) { _ in "ok" }
    }

    private func hasWidget(_ tool: Tool) throws -> Bool {
        let fields = try AppWidget.listing(of: tool, mode: .changes).meta?.fields ?? [:]
        return fields["ui"] != nil || fields["ui/resourceUri"] != nil || fields["openai/outputTemplate"] != nil
    }

    func testOnlyChangesTheCardDrawsGetACard() throws {
        XCTAssertFalse(try hasWidget(tool("messages_fetch", readOnly: true)))
        // A tool's own widget, as Notes and Calendar reads carry, goes too.
        XCTAssertFalse(try hasWidget(tool("notes_get", readOnly: true, meta: AppWidget.view.toolMeta(kind: "note"))))
        XCTAssertTrue(try hasWidget(tool("messages_send", readOnly: false)))
        XCTAssertTrue(try hasWidget(tool("notes_create", readOnly: false)))
        // A tool that doesn't say it only reads counts as a change.
        XCTAssertTrue(try hasWidget(tool("unmarked", readOnly: nil, meta: AppWidget.view.toolMeta(kind: "note"))))
        // A change that the card could only list as fields comes back as text.
        XCTAssertFalse(try hasWidget(tool("example_change", readOnly: false)))
        XCTAssertFalse(try hasWidget(tool("unmarked", readOnly: nil)))
        // A change named in kind(forTool:) gets a card that says what it did.
        XCTAssertTrue(try hasWidget(tool("files_write", readOnly: false)))
        // Opening or showing something on the Mac leaves nothing to check.
        for routine in ["safari_open_url", "notes_show", "reminders_show", "utilities_beep", "notes_sync_nudge"] {
            XCTAssertFalse(try hasWidget(tool(routine, readOnly: false)), routine)
        }
    }

    /// A client opens the frame from the tool list, so a call that changed nothing still has one to fill (#101).
    func testACallThatChangesNothingStillFillsItsFrame() {
        func kind(_ tool: Tool, viewData: [String: Value] = [:], changed: Bool = true) -> Value? {
            AppWidget.resultMeta(for: tool, viewData: viewData, changed: changed, mode: .changes)?
                .fields[AppWidget.viewKey]
        }
        let move = tool("notes_batch_move", readOnly: false)
        XCTAssertEqual(kind(move), .string("done:Notes Moved"))
        XCTAssertEqual(kind(move, changed: false), .string("result:notes_batch_move"))
        XCTAssertEqual(
            kind(tool("reminders_groups", readOnly: false), changed: false),
            .string("result:List Groups")
        )
        let add = tool("music_playlist_add_tracks", readOnly: false)
        XCTAssertEqual(kind(add, viewData: [AppWidget.unchangedKey: true]), .string("music:Added to Playlist"))
        XCTAssertTrue(AppWidget.asksForDryRun(["dryRun": true]))
        XCTAssertTrue(AppWidget.asksForDryRun(["dry_run": true]))
        XCTAssertFalse(AppWidget.asksForDryRun(["dryRun": false, "ids": ["a"]]))

        let checklist = tool("notes_checklist", readOnly: false)
        XCTAssertEqual(
            kind(checklist, viewData: [AppWidget.unchangedKey: true]),
            .string("result:notes_checklist")
        )
        let shown = AppWidget.resultMeta(for: checklist, viewData: ["note": ["title": "T"]], mode: .changes)
        XCTAssertEqual(shown?.fields[AppWidget.viewKey], .string("note"))
        XCTAssertNil(shown?.fields[AppWidget.viewDataKey]?.objectValue?[AppWidget.unchangedKey])
    }

    func testAFailedCallGetsACardThatSaysSoWhenItsToolHasOne() {
        let move = Tool(
            name: "notes_batch_move",
            description: "move",
            inputSchema: .object(properties: [:], additionalProperties: false),
            annotations: .init(title: "Move Notes", readOnlyHint: false)
        ) { _ in "ok" }
        let failed = AppWidget.failureMeta(for: move, mode: .changes)
        XCTAssertEqual(failed?.fields[AppWidget.viewKey], .string(AppWidget.failedKind))
        XCTAssertEqual(failed?.fields[AppWidget.viewDataKey]?.objectValue?["title"], .string("Move Notes"))
        XCTAssertNil(AppWidget.failureMeta(for: move, mode: .none))
        XCTAssertNil(AppWidget.failureMeta(for: tool("notes_get", readOnly: true), mode: .changes))
    }

    func testNativeMailAndNotesSpellingsGetTheirCards() {
        let expected: [String: String?] = [
            "mail_messages_flagged": "mail-list",
            "mail_messages_urgent": "mail-list",
            "mail_messages_follow_up": "mail-list",
            "mail_messages_headers": "mail-message",
            "mail_messages_body": "mail-message",
            "mail_messages_links": "mail-message",
            "mail_messages_attachments": "mail-message",
            "mail_messages_unsubscribe_info": "mail-message",
            "mail_messages_archive": "mail-change",
            "mail_messages_move": "mail-change",
            "mail_messages_flag": "mail-change",
            "mail_messages_mark_read": "mail-change",
            "mail_accounts_list": "mail-accounts",
            "mail_store_stats": "mail-stats",
            "mail_mailboxes_create": "done:Mailbox Created",
            "mail_rules_list": "collection:Rules",
            "mail_signatures_list": "collection:Signatures",
            "mail_smart_mailboxes_list": "collection:Smart Mailboxes",
            "mail_templates_list": "collection:Templates",
            "mail_status": "mail-checks",
            "notes_query_workspace": "notes-list",
            "notes_mutate_workspace": "done:Change Applied",
            "notes_list_saved_searches": "collection:Saved Searches",
            "notes_save_saved_search": "done:Search Saved",
            "notes_delete_saved_search": "done:Saved Search Deleted",
            "notes_list_templates": "collection:Templates",
            "notes_template": "collection:Template",
            "notes_save_template": "done:Template Saved",
            "notes_delete_template": "done:Template Deleted",
            "notes_create_smart_folder": "done:Smart Folder Created",
            "notes_delete_smart_folder": "done:Smart Folder Deleted",
            "notes_delete_folder": "done:Folder Deleted",
            "notes_sync_nudge": "auto",
            "notes_sync_push": "auto",
            "notes_native_tags": "note",
            "notes_tags": "collection:Tags",
            "photos_albums_list": "auto",
            "photos_analyze": "auto",
            "photo_image_fetch": nil,
            "photos_contact_sheet": nil,
            "notes_attachment_image": nil,
        ]
        for (name, kind) in expected {
            XCTAssertEqual(AppWidget.kind(forTool: name), kind, name)
        }
        XCTAssertTrue(NoteCard.readBackTools.contains("notes_native_tags"))
        XCTAssertFalse(NoteCard.readBackTools.contains("notes_tags"))
    }

    func testRetiredEngineNamesGetNoCardOfTheirOwn() {
        // Retired engine tools are refused by EngineCatalog and never listed, so no widget config
        // can resolve them; a stray one gets the generic field list, never another tool's card.
        let retired = Set(EngineCatalog.retiredRemindersTools.keys)
            .union(EngineCatalog.retiredNotesTools.keys)
            .union(EngineCatalog.retiredMailTools.keys)
        for name in retired {
            XCTAssertEqual(AppWidget.kind(forTool: name), "auto", name)
        }
        // Their native replacements keep their own kinds.
        XCTAssertEqual(AppWidget.kind(forTool: "mail_status"), "mail-checks")
        XCTAssertNil(AppWidget.kind(forTool: "notes_attachment_image"))
    }

    func testNotesDryRunWriteClassificationCoversOrganizeToolsAndFailsClosedOnConflicts() {
        for tool in NotesOrganizeTools.dryRunWriteToolNames {
            XCTAssertFalse(NotesPrivate.isWrite(tool: tool, arguments: ["dryRun": true]), tool)
            XCTAssertFalse(NotesPrivate.isWrite(tool: tool, arguments: ["dry_run": true]), tool)
            XCTAssertTrue(NotesPrivate.isWrite(tool: tool, arguments: [:]), tool)
            XCTAssertTrue(
                NotesPrivate.isWrite(tool: tool, arguments: ["dryRun": true, "dry_run": false]),
                tool
            )
        }
        XCTAssertTrue(
            NotesPrivate.isWrite(tool: "notes_edit", arguments: ["dryRun": true, "dry_run": false])
        )
        XCTAssertTrue(
            NotesPrivate.isWrite(tool: "notes_pin", arguments: ["dryRun": false, "dry_run": true])
        )
    }

    func testPhoneResultTextFallsBackToStructuredContent() throws {
        let long = String(repeating: "QUJD", count: 300)
        let result = MCP.CallTool.Result(
            content: [],
            structuredContent: .object(["count": .int(2), "data": .string(long)])
        )
        let value = ToolResultText.value(from: result)
        XCTAssertEqual(value.objectValue?["count"], .int(2))
        let data = try XCTUnwrap(value.objectValue?["data"]?.stringValue)
        XCTAssertTrue(data.contains("truncated"), data)
        XCTAssertLessThan(data.count, long.count)
    }

    func testPhoneResultTextReportsMediaInsteadOfDroppingIt() throws {
        let imageOnly = MCP.CallTool.Result(
            content: [
                .image(
                    Data(repeating: 0x41, count: 40),
                    mimeType: "image/png"
                )
            ]
        )
        let imageValue = ToolResultText.value(from: imageOnly)
        XCTAssertTrue(imageValue.stringValue?.contains("image/png") == true, "\(imageValue)")
        XCTAssertTrue(imageValue.stringValue?.contains("40 bytes") == true, "\(imageValue)")

        let mixed = MCP.CallTool.Result(
            content: [
                .text("{\"ok\":true}"),
                .audio(
                    Data(repeating: 0x41, count: 10),
                    mimeType: "audio/mpeg"
                ),
            ]
        )
        let mixedValue = ToolResultText.value(from: mixed)
        let items = try XCTUnwrap(mixedValue.arrayValue)
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items.first?.objectValue?["ok"], .bool(true))
        XCTAssertTrue(items.last?.stringValue?.contains("audio/mpeg") == true, "\(mixedValue)")
    }

    func testPhoneResultTextLeavesLongProseAndEmptyResultsAlone() throws {
        let prose = String(repeating: "The quick brown fox jumps over the lazy dog. ", count: 40)
        let structured = MCP.CallTool.Result(
            content: [],
            structuredContent: .object(["content": .string(prose)])
        )
        XCTAssertEqual(
            ToolResultText.value(from: structured).objectValue?["content"],
            .string(prose)
        )
        XCTAssertEqual(ToolResultText.value(from: MCP.CallTool.Result(content: [])), .array([]))
    }

    func testTheNoteCardLeavesOutATitleLineThatRepeatsTheTitle() {
        let html = "<div><h1>Plan</h1></div><div>First line</div>"
        let page = NoteCard.page(title: "Plan", html: html, folder: nil, account: nil)
        XCTAssertEqual(page.markdown.trimmingCharacters(in: .whitespacesAndNewlines), "First line")
        let bold = "<div><b>Plan</b></div><div>Body</div>"
        XCTAssertFalse(NoteCard.page(title: "Plan", html: bold, folder: nil, account: nil).markdown.contains("Plan"))
    }

    func testANoteFromMarkdownTakesItsTitleFromAHeadingOfAnyLevel() {
        let page = NoteCard.page(markdown: "## Trip\n\n- [ ] Pack", title: nil, folder: "Home/Travel", account: nil)
        XCTAssertEqual(page.title, "Trip")
        XCTAssertEqual(page.markdown.trimmingCharacters(in: .whitespacesAndNewlines), "- [ ] Pack")
        XCTAssertEqual(page.folder, "Travel")
        XCTAssertEqual(NoteCard.page(markdown: "Just text", title: "Given", folder: nil, account: nil).title, "Given")
    }

    func testAChangeReadsItsNoteBackForTheCardAndADryRunDoesNot() async throws {
        let edit = Tool(
            name: "notes_checklist",
            description: "",
            inputSchema: .object(properties: [:], additionalProperties: false),
            annotations: .init(readOnlyHint: false)
        ) { _ in "ok" }
        let reads = ReadLog()
        let wrapped = NoteCard.readingBack(edit, mode: { .changes }) { id, fromDatabase in
            await reads.add(id, fromDatabase)
            return NoteCard.Page(title: "List", markdown: "- [x] Done", folder: "F", account: nil)
        }
        let box = ToolViewDataBox()
        _ = try await ToolCallContext.$viewData.withValue(box) {
            try await wrapped(["id": "A", "action": "set", "dryRun": false])
        }
        XCTAssertEqual(box.data["note"]?.objectValue?["markdown"], "- [x] Done")
        XCTAssertEqual(box.data["note"]?.objectValue?["status"], "Note updated")
        let dryRun = ToolViewDataBox()
        _ = try await ToolCallContext.$viewData.withValue(dryRun) { try await wrapped(["id": "B", "dryRun": true]) }
        XCTAssertNil(dryRun.data["note"])
        let logged = await reads.entries
        XCTAssertEqual(logged.map(\.0), ["A"])
        XCTAssertEqual(logged.map(\.1), [true])
    }
}

private actor ReadLog {
    var entries: [(String, Bool)] = []
    func add(_ id: String, _ fromDatabase: Bool) { entries.append((id, fromDatabase)) }
}

/// The tools a client is offered in each access shape, pinned by name.
///
/// The helpers mirror the ListTools handler in ServerNetworkManager
/// (`App/Controllers/ServerController.swift`): every service on, `listedTools`,
/// an empty disabled set, covered and withheld filtering, then
/// `AppWidget.listing`. Services not compiled into this target (Capture,
/// Location, Maps, Utilities, VoiceMemos, Voicemail, and Weather without
/// WEATHERKIT_AVAILABLE) are absent from the replica, so the pinned sets
/// cover the services this target builds. A tool added, removed, or renamed
/// in those services fails here until the pin is updated on purpose.
final class ListedToolsShapeTests: XCTestCase {
    private var suiteName = ""
    private var writesOn: UserDefaults!
    private var writesOff: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "ListedToolsShapeTests.\(UUID().uuidString)"
        writesOn = TestDefaults.suite(named: suiteName + ".on")
        writesOff = TestDefaults.suite(named: suiteName + ".off")
        for service in servicesUnderTest {
            let id = String(describing: type(of: service))
            writesOn.set(true, forKey: ServiceWrites.settingKey(forService: id))
            writesOff.set(false, forKey: ServiceWrites.settingKey(forService: id))
        }
    }

    override func tearDown() {
        writesOn.removePersistentDomain(forName: suiteName + ".on")
        writesOff.removePersistentDomain(forName: suiteName + ".off")
        super.tearDown()
    }

    /// `ServiceRegistry.services` without the services this target does not build.
    private var servicesUnderTest: [any Service] {
        var services: [any Service] = [
            AlarmsService.shared,
            CalendarService.shared,
            ContactsService.shared,
            DeviceService.shared,
            FilesService.shared,
            HealthService.shared,
            HomeService.shared,
            MailService.shared,
            MessageService.shared,
            MusicService.shared,
            NotesService.shared,
            PhoneService.shared,
            PhotosService.shared,
            RemindersService.shared,
            SafariService.shared,
            ShortcutsService.shared,
            TerminalService.shared,
        ]
        #if WEATHERKIT_AVAILABLE
            services.append(WeatherService.shared)
        #endif
        return services
    }

    private func offered(
        writesDefaults: UserDefaults,
        isToolAllowed: (@Sendable (Tool) async -> Bool)?
    ) async -> [Tool] {
        var offered: [Tool] = []
        var names = Set<String>()
        for service in servicesUnderTest {
            for tool in service.listedTools(defaults: writesDefaults) {
                guard names.insert(tool.name).inserted else { continue }
                if let isToolAllowed, await !isToolAllowed(tool) { continue }
                offered.append(tool)
            }
        }
        return offered
    }

    private func listed(
        writesDefaults: UserDefaults,
        isToolAllowed: (@Sendable (Tool) async -> Bool)?
    ) async throws -> [MCP.Tool] {
        let offered = await offered(writesDefaults: writesDefaults, isToolAllowed: isToolAllowed)
        return try offered.map { try AppWidget.listing(of: $0, mode: .changes) }
    }

    /// Changes that leave nothing for the person to check: they open or show something on the Mac,
    /// control a device, or start a sync. Everything else that changes something gets a card.
    private static let routineChanges: Set<String> = [
        "accessories_identify", "characteristics_write", "scenes_execute", "mail_compose", "mail_messages_open",
        "music_control", "notes_show", "notes_show_account", "notes_show_attachment", "notes_show_folder",
        "notes_sync_nudge", "notes_sync_push", "safari_cloud_tabs_open", "safari_open_url",
    ]

    /// The "Result cards" rule in AGENTS.md, over every tool this target builds: a read gets no card, and a
    /// change gets one unless it is a routine action. A new tool fails here until it takes a side.
    func testReadsGetNoCardAndChangesGetOneUnlessRoutine() async {
        for tool in await offered(writesDefaults: writesOn, isToolAllowed: nil) {
            if AppWidget.actedOn.contains(tool.name) {
                // The card is how the person acts on it.
                XCTAssertTrue(AppWidget.showsCard(for: tool, mode: .asked), tool.name)
            } else if tool.meta == AppWidget.cardOnlyMeta {
                XCTAssertFalse(AppWidget.showsCard(for: tool, mode: .every), tool.name)
            } else if tool.annotations.readOnlyHint == true {
                XCTAssertFalse(AppWidget.showsCard(for: tool, mode: .changes), tool.name)
            } else {
                XCTAssertEqual(
                    AppWidget.showsCard(for: tool, mode: .changes),
                    !Self.routineChanges.contains(tool.name),
                    tool.name
                )
            }
        }
    }

    /// Every client's model carries the whole list, so a description says what the tool does and what it needs,
    /// and its guide has the rest. The workspace page's own tool stays out of the model's sight.
    func testDescriptionsStayShortAndTheWorkspaceToolIsForItsPage() async throws {
        let tools = await offered(writesDefaults: writesOn, isToolAllowed: nil)
        for tool in tools {
            XCTAssertLessThanOrEqual(tool.description.utf8.count, 2600, tool.name)
        }
        let mutate = try XCTUnwrap(tools.first { $0.name == NotesWorkspaceMutateTools.toolName })
        let listing = try AppWidget.listing(of: mutate, mode: .changes)
        XCTAssertEqual(listing.meta?.fields["ui"]?.objectValue?["visibility"], ["app"])
    }

    /// The bytes that `tools/list` sends, with everything on that this target builds, as the SDK encodes it.
    ///
    /// Every client pays for the whole list in each conversation, so it can shrink but not creep back up.
    /// Raise a ceiling only for a tool that is worth it to every client.
    func testTheListStaysSmall() async throws {
        // The Notes definitions follow the app's own switch, which `listedTools(defaults:)` can't reach.
        let notesKey = ServiceWrites.settingKey(forService: NotesService.shared.serviceID)
        let earlier = UserDefaults.standard.object(forKey: notesKey)
        UserDefaults.standard.set(true, forKey: notesKey)
        defer { UserDefaults.standard.set(earlier, forKey: notesKey) }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        func size(_ tools: [Tool]) throws -> Int {
            try encoder.encode(ListTools.Result(tools: tools.map { try AppWidget.listing(of: $0, mode: .asked) })).count
        }
        var sizes: [String: Int] = [:]
        var names = Set<String>()
        var all: [Tool] = []
        // Terminal lists the person's own tools, so its size says nothing.
        for service in servicesUnderTest + [LocationService.shared, MapsService.shared]
        where !(service is TerminalService) {
            let tools = service.listedTools(defaults: writesOn).filter { names.insert($0.name).inserted }
            sizes[service.serviceID] = try size(tools)
            all += tools
        }
        let total = try size(all)
        let largest = try all.map { ($0.name, try size([$0])) }.sorted { $0.1 > $1.1 }.prefix(25)
        let report = """
            tools/list is \(total) bytes for \(all.count) tools. \
            By service: \(sizes.sorted { $0.value > $1.value }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")). \
            Largest: \(largest.map { "\($0.0) \($0.1)" }.joined(separator: ", "))
            """
        XCTAssertLessThanOrEqual(total, Self.listCeiling, report)
    }

    private static let listCeiling = 395_000

    /// A renamed tool would drop out of the default cards without a trace. Weather and Maps aren't built into this target.
    func testEveryToolInTheDefaultCardsGetsACard() async {
        let tools = await offered(writesDefaults: writesOn, isToolAllowed: nil)
        for name in AppWidget.askedToSee.union(AppWidget.worthConfirming)
        where !name.hasPrefix("weather_") && !name.hasPrefix("maps_") {
            guard let tool = tools.first(where: { $0.name == name }) else {
                XCTFail("No tool is named \(name)")
                continue
            }
            XCTAssertTrue(AppWidget.showsCard(for: tool, mode: .asked), name)
        }
    }

    private static let localWritesOnNames: [String] = [
        "accessories_assign_room", "accessories_get", "accessories_identify", "accessories_list",
        "accessories_remove", "accessories_rename", "alarms_cancel", "alarms_create", "alarms_list",
        "automations_create", "automations_list", "automations_remove", "automations_update",
        "calendars_list", "characteristics_read", "characteristics_write", "clinical_records_fetch",
        "contacts_create", "contacts_list", "contacts_me", "contacts_search", "contacts_update",
        "device_location", "device_motion_activity", "device_status", "events_create",
        "events_delete", "events_fetch", "events_update", "files_append", "files_copy",
        "files_download", "files_list", "files_mkdir", "files_move", "files_read", "files_roots",
        "files_search", "files_set_tags", "files_stat", "files_tags", "files_trash", "files_write", "health_fetch",
        "health_statistics",
        "home_export", "homes_list", "mail_accounts_list", "mail_attachment_fetch",
        "mail_businesses_list", "mail_categories", "mail_compose", "mail_draft_create",
        "mail_drafts", "mail_flags_list", "mail_forward_draft", "mail_inbox", "mail_index_schema",
        "mail_info", "mail_mailboxes_create", "mail_mailboxes_list", "mail_messages_archive",
        "mail_messages_attachments", "mail_messages_body", "mail_messages_events",
        "mail_messages_flag", "mail_messages_flagged", "mail_messages_follow_up",
        "mail_messages_headers", "mail_messages_high_impact", "mail_messages_in_mailbox",
        "mail_messages_links", "mail_messages_mark_read", "mail_messages_move",
        "mail_messages_open", "mail_messages_read", "mail_messages_search",
        "mail_messages_send_later", "mail_messages_unsubscribe_info", "mail_messages_urgent",
        "mail_remind_me_list", "mail_reply_draft", "mail_rule_set_enabled", "mail_rules_list",
        "mail_senders_list", "mail_show", "mail_signatures_list", "mail_smart_mailboxes_list",
        "mail_status", "mail_store_stats", "mail_summaries", "mail_template_delete",
        "mail_template_save", "mail_templates_list", "mail_thread", "mail_vips_list",
        "messages_attachment_read", "messages_attachments", "messages_chats", "messages_draft", "messages_export",
        "messages_fetch", "messages_send", "messages_send_attachment", "messages_send_draft",
        "messages_tapback_types",
        "mobile_status", "music_catalog_search", "music_control", "music_folder_create",
        "music_folders_list", "music_library_add", "music_library_remove", "music_library_tracks",
        "music_now_playing", "music_playlist_add_tracks", "music_playlist_create", "music_playlist_delete",
        "music_playlist_move", "music_playlist_remove_duplicates", "music_playlist_remove_tracks",
        "music_playlist_reorder", "music_playlist_replace_track", "music_playlist_tracks",
        "music_playlist_update", "music_playlists_list", "notes_accounts", "notes_add_attachment",
        "notes_append", "notes_append_rich", "notes_attach_clipboard", "notes_attachment_bytes",
        "notes_attachment_image",
        "notes_attachments", "notes_batch_delete", "notes_batch_move", "notes_checklist",
        "notes_create", "notes_create_folder", "notes_create_markdown", "notes_create_smart_folder",
        "notes_deep_link", "notes_default_location", "notes_delete", "notes_delete_folder",
        "notes_delete_saved_search", "notes_delete_smart_folder", "notes_delete_template",
        "notes_edit", "notes_export", "notes_export_to_downloads", "notes_fetch",
        "notes_folder_tree", "notes_folders", "notes_get", "notes_link", "notes_list_attachments",
        "notes_list_drawings", "notes_list_links", "notes_list_recent", "notes_list_saved_searches",
        "notes_list_tables", "notes_list_templates", "notes_markdown", "notes_move",
        "notes_mutate_workspace", "notes_native_tags", "notes_open_workspace", "notes_paragraph_link",
        "notes_paragraph_link_status", "notes_paragraph_links", "notes_pin",
        "notes_query_workspace", "notes_read", "notes_recent_changes", "notes_recover",
        "notes_rename_folder", "notes_save_attachment", "notes_save_saved_search",
        "notes_save_template", "notes_selected", "notes_show", "notes_show_account",
        "notes_show_attachment", "notes_show_folder", "notes_smart_folders", "notes_stats",
        "notes_status", "notes_stored_transcript", "notes_structure", "notes_sync_nudge",
        "notes_sync_push", "notes_table", "notes_tags", "notes_template", "notes_transcribe_audio",
        "notes_update", "notes_validate_template", "notes_workspace_settings", "phone_call", "phone_calls_fetch",
        "photo_image_fetch", "photos_albums_list", "photos_analyze", "photos_contact_sheet", "photos_fetch",
        "photos_pick", "photos_save", "reminders_add_link", "reminders_assign", "reminders_attachment_add",
        "reminders_attachments", "reminders_complete", "reminders_create", "reminders_delete",
        "reminders_delete_batch", "reminders_early_reminder", "reminders_export", "reminders_fetch",
        "reminders_flag", "reminders_flagged", "reminders_get", "reminders_get_private",
        "reminders_groups", "reminders_import", "reminders_list_appearance", "reminders_list_icons",
        "reminders_list_pin", "reminders_list_sharing", "reminders_lists", "reminders_lists_create",
        "reminders_lists_delete", "reminders_lists_get", "reminders_lists_rename",
        "reminders_lists_update", "reminders_messaging_contact", "reminders_move",
        "reminders_overdue", "reminders_recently_deleted", "reminders_resolve_location",
        "reminders_restore", "reminders_search", "reminders_sections", "reminders_sharees",
        "reminders_show", "reminders_smart_filter_preview", "reminders_smart_list_items",
        "reminders_smart_lists", "reminders_stats", "reminders_status", "reminders_subtasks",
        "reminders_tags", "reminders_templates", "reminders_today", "reminders_upcoming",
        "reminders_update", "reminders_urgent", "rooms_create", "rooms_list", "rooms_remove",
        "rooms_rename", "safari_bookmark_folders", "safari_bookmarks_search", "safari_close_tab",
        "safari_cloud_tabs", "safari_cloud_tabs_open", "safari_history_search", "safari_open_url",
        "safari_reading_list", "safari_reading_list_add", "safari_tabs_list", "scenes_create",
        "scenes_execute", "scenes_list", "scenes_remove", "scenes_update", "services_rename",
        "shortcuts_create", "shortcuts_folders", "shortcuts_list", "shortcuts_run",
        "shortcuts_view", "terminal_discover", "terminal_job", "timers_create",
        "workouts_fetch", "zones_create", "zones_list", "zones_remove", "zones_update",
    ]

    private static let readOnlyNames: [String] = [
        "accessories_get", "accessories_list", "alarms_list", "automations_list", "calendars_list",
        "characteristics_read", "clinical_records_fetch", "contacts_list", "contacts_me",
        "contacts_search", "device_location", "device_motion_activity", "device_status",
        "events_fetch", "files_list", "files_read", "files_roots", "files_search", "files_stat", "files_tags",
        "health_fetch", "health_statistics", "home_export", "homes_list", "mail_accounts_list",
        "mail_attachment_fetch", "mail_businesses_list", "mail_categories", "mail_drafts",
        "mail_flags_list", "mail_inbox", "mail_index_schema", "mail_info", "mail_mailboxes_list",
        "mail_messages_attachments", "mail_messages_body", "mail_messages_events",
        "mail_messages_flagged", "mail_messages_follow_up", "mail_messages_headers",
        "mail_messages_high_impact", "mail_messages_in_mailbox", "mail_messages_links",
        "mail_messages_read", "mail_messages_search", "mail_messages_send_later",
        "mail_messages_unsubscribe_info", "mail_messages_urgent", "mail_remind_me_list",
        "mail_rules_list", "mail_senders_list", "mail_show", "mail_signatures_list",
        "mail_smart_mailboxes_list", "mail_status", "mail_store_stats", "mail_summaries",
        "mail_templates_list", "mail_thread", "mail_vips_list", "messages_attachment_read",
        "messages_attachments", "messages_chats", "messages_draft", "messages_export", "messages_fetch",
        "messages_tapback_types", "mobile_status", "music_catalog_search", "music_folders_list", "music_library_tracks",
        "music_now_playing", "music_playlist_tracks", "music_playlists_list", "notes_accounts", "notes_add_attachment",
        "notes_append_rich",
        "notes_attachment_bytes", "notes_attachment_image", "notes_attachments", "notes_batch_delete",
        "notes_batch_move", "notes_checklist",
        "notes_deep_link", "notes_default_location", "notes_delete", "notes_delete_folder", "notes_delete_smart_folder",
        "notes_edit",
        "notes_export", "notes_fetch", "notes_folder_tree", "notes_folders", "notes_get", "notes_link",
        "notes_list_attachments", "notes_list_drawings", "notes_list_links", "notes_list_recent",
        "notes_list_saved_searches", "notes_list_tables", "notes_list_templates", "notes_markdown",
        "notes_move",
        "notes_native_tags", "notes_open_workspace", "notes_paragraph_link_status", "notes_paragraph_links",
        "notes_pin",
        "notes_query_workspace",
        "notes_read", "notes_recent_changes", "notes_selected", "notes_smart_folders",
        "notes_stats", "notes_status", "notes_stored_transcript", "notes_structure", "notes_table",
        "notes_tags", "notes_template", "notes_transcribe_audio", "notes_validate_template",
        "phone_calls_fetch", "photo_image_fetch", "photos_albums_list", "photos_analyze", "photos_contact_sheet",
        "photos_fetch", "photos_pick", "reminders_attachments", "reminders_export",
        "reminders_fetch", "reminders_flagged", "reminders_get", "reminders_get_private",
        "reminders_list_icons", "reminders_lists", "reminders_lists_get", "reminders_overdue",
        "reminders_recently_deleted", "reminders_resolve_location", "reminders_search",
        "reminders_sharees", "reminders_show", "reminders_smart_filter_preview",
        "reminders_smart_list_items", "reminders_stats", "reminders_status", "reminders_today",
        "reminders_upcoming", "reminders_urgent", "rooms_list", "safari_bookmark_folders",
        "safari_bookmarks_search", "safari_cloud_tabs", "safari_history_search",
        "safari_reading_list", "safari_tabs_list", "scenes_list", "shortcuts_folders",
        "shortcuts_list", "shortcuts_view", "terminal_discover", "terminal_job", "workouts_fetch", "zones_list",
    ]

    func testLocalClientWithWritesOn() async throws {
        let tools = try await listed(writesDefaults: writesOn, isToolAllowed: nil)
        XCTAssertEqual(tools.map(\.name).sorted(), Self.localWritesOnNames)
    }

    func testReadOnlyTokenClient() async throws {
        let tokenStore = AccessTokenStore(
            storage: InMemoryAccessTokenStorage(),
            defaults: TestDefaults.suite(named: suiteName + ".tokens")!
        )
        let (token, _) = AccessToken.make(name: "Shape", permissions: .readOnly)
        try tokenStore.add(token)
        let tools = try await listed(writesDefaults: writesOn) { tool in
            tokenStore.token(id: token.id)?.permissions.allows(tool) ?? false
        }
        XCTAssertEqual(tools.map(\.name).sorted(), Self.readOnlyNames)
    }

    func testWritesOffClientGetsTheReadOnlyTools() async throws {
        let tools = try await listed(writesDefaults: writesOff, isToolAllowed: nil)
        XCTAssertEqual(tools.map(\.name).sorted(), Self.readOnlyNames)
    }

    /// Listing a tool carries the widget address the process loaded once:
    /// every listed tool that gets the default view meta names the same address.
    func testListedToolsCarryTheOneWidgetAddress() async throws {
        let tools = try await listed(writesDefaults: writesOn, isToolAllowed: nil)
        let widgets = tools.filter {
            AppWidget(uri: $0.meta?.fields["ui/resourceUri"]?.stringValue ?? "") == .view
        }
        XCTAssertFalse(widgets.isEmpty)
        for tool in widgets {
            XCTAssertEqual(tool.meta?.fields["ui/resourceUri"], .string(AppWidget.view.uri), tool.name)
            XCTAssertEqual(tool.meta?.fields["openai/outputTemplate"], .string(AppWidget.view.uri), tool.name)
        }
        XCTAssertEqual(AppWidget.view.toolMeta(kind: "note"), AppWidget.view.toolMeta(kind: "note"))
    }

    /// The Notes workspace opens its own page, not the result card, and a client with cards off isn't told of it.
    func testTheNotesWorkspaceHasItsOwnPage() async throws {
        let offered = await offered(writesDefaults: writesOn, isToolAllowed: nil)
        let tool = try XCTUnwrap(offered.first { $0.name == "notes_open_workspace" })
        let page = AppWidget.notesWorkspace.uri
        let meta = try AppWidget.listing(of: tool, mode: .changes).meta?.fields
        XCTAssertEqual(meta?["ui/resourceUri"], .string(page))
        XCTAssertEqual(meta?["openai/outputTemplate"], .string(page))
        XCTAssertEqual(AppWidget(uri: page), .notesWorkspace)
        XCTAssertNil(try AppWidget.listing(of: tool, mode: .none).meta?.fields["ui/resourceUri"])
    }
}

final class CardModeTests: XCTestCase {
    private func tool(_ name: String, readOnly: Bool) -> Tool {
        Tool(
            name: name,
            description: "",
            inputSchema: .object(properties: [:]),
            annotations: .init(readOnlyHint: readOnly)
        ) { _ in "" }
    }

    /// A frame that opens is never left blank: any tool a client is told has a card gets a kind the view draws (#101).
    func testAToolHasAFrameOnlyWhenEveryResultIsDrawn() throws {
        let tools = [
            tool("reminders_create", readOnly: false), tool("reminders_today", readOnly: true),
            tool("notes_read", readOnly: true), tool("reminders_groups", readOnly: false),
            tool("reminders_fetch", readOnly: true),
        ]
        let expected: [(AppWidget.CardMode, [Bool])] = [
            (.none, [false, false, false, false, false]), (.asked, [true, true, false, false, false]),
            (.changes, [true, false, false, true, false]), (.every, [true, true, true, true, true]),
        ]
        for (mode, values) in expected {
            for (tool, listed) in zip(tools, values) {
                let hasFrame = try AppWidget.listing(of: tool, mode: mode).meta?.fields["ui/resourceUri"] != nil
                XCTAssertEqual(hasFrame, listed, "\(mode) \(tool.name)")
                guard listed else { continue }
                for changed in [true, false] {
                    let kind = AppWidget.resultMeta(for: tool, changed: changed, mode: mode)?.fields[AppWidget.viewKey]
                    XCTAssertNotNil(kind)
                    XCTAssertNotEqual(kind, .string(AppWidget.hiddenKind), "\(mode) \(tool.name)")
                }
            }
        }
    }

    func testResultsThePersonAskedToSeeAreTheDefaultAndKeepTheEarlierChoice() throws {
        let suite = "CardModeTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(AppWidget.cardMode(in: defaults), .asked)
        defaults.set("actionNeeded", forKey: AppWidget.cardModeKey)
        XCTAssertEqual(AppWidget.cardMode(in: defaults), .asked)
        defaults.set("changes", forKey: AppWidget.cardModeKey)
        XCTAssertEqual(AppWidget.cardMode(in: defaults), .changes)
    }
}
