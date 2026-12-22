import XCTest

@MainActor
final class PermissionCheckTests: XCTestCase {
    /// Stands in for macOS: what is allowed, and what a prompt would allow.
    @MainActor
    private final class Fake {
        var allowed: Set<String> = []
        var accepts: Set<String> = []
        private(set) var asked: [String] = []

        func requirement(
            _ id: String,
            service: String? = nil,
            url: URL? = nil,
            canAsk: Bool = true
        ) -> PermissionRequirement {
            PermissionRequirement(
                id: id,
                serviceID: service ?? id,
                name: id,
                detail: "",
                settingsURL: url,
                canAsk: canAsk,
                isMet: { self.allowed.contains(id) },
                ask: {
                    self.asked.append(id)
                    if self.accepts.contains(id) { self.allowed.insert(id) }
                }
            )
        }
    }

    private let pane = URL(string: "x-apple.systempreferences:test")!

    func testCheckingListsWhatIsMissingAndAsksForNothing() async {
        let fake = Fake()
        fake.allowed = ["Notes"]
        let model = PermissionCheckModel { [fake.requirement("Messages"), fake.requirement("Notes")] }
        XCTAssertNil(model.missing)
        await model.check()
        XCTAssertEqual(model.missing?.map(\.id), ["Messages"])
        XCTAssertEqual(fake.asked, [])
    }

    func testAskingForAllClearsWhatWasGranted() async {
        let fake = Fake()
        fake.accepts = ["Messages", "Mail"]
        let model = PermissionCheckModel {
            [
                fake.requirement("Messages"), fake.requirement("Mail"),
                fake.requirement("Safari", url: self.pane, canAsk: false),
            ]
        }
        await model.check()
        await model.askForAll()
        XCTAssertEqual(fake.asked, ["Messages", "Mail"])
        XCTAssertEqual(model.missing?.map(\.id), ["Safari"])
    }

    func testARefusedPermissionPointsAtSystemSettingsAndARefusedFolderCanBeAskedForAgain() async {
        let fake = Fake()
        let calendar = fake.requirement("Calendar", url: pane)
        let messages = fake.requirement("Messages")
        let model = PermissionCheckModel { [calendar, messages] }
        await model.check()
        XCTAssertEqual(model.action(for: calendar), .ask)
        await model.askForAll()
        XCTAssertEqual(model.action(for: calendar), .openSettings(pane))
        XCTAssertEqual(model.action(for: messages), .ask)
    }

    func testAServicePaneShowsOnlyWhatThatServiceIsMissing() async {
        let fake = Fake()
        fake.allowed = ["Calendar"]
        let model = PermissionCheckModel {
            [
                fake.requirement("Calendar", service: "CalendarService"),
                fake.requirement("Automation-Notes", service: "NotesService"),
                fake.requirement("Automation-Mail", service: "MailService"),
            ]
        }
        await model.check()
        XCTAssertEqual(model.missing(for: "NotesService").map(\.id), ["Automation-Notes"])
        XCTAssertEqual(model.missing(for: "CalendarService").map(\.id), [])
    }

    // MARK: Turning a service on

    private struct Refused: Error {}
    private struct Declined: DeclinableError { let isDeclined = true }

    private func activate(_ error: Error?) async -> (isOn: Bool, failure: ServiceEnableFailure?) {
        await ServiceEnableFailure.activating(
            serviceID: "CaptureService",
            name: "Capture",
            refusal: { $0 is Refused ? .init(subject: "the camera", settingsURL: self.pane) : nil },
            activate: { if let error { throw error } }
        )
    }

    func testAServiceThatMacOSRefusesStaysOffAndSaysWhereToAllowIt() async {
        let result = await activate(Refused())
        XCTAssertFalse(result.isOn)
        XCTAssertEqual(result.failure?.serviceID, "CaptureService")
        XCTAssertEqual(result.failure?.settingsURL, pane)
        XCTAssertEqual(result.failure?.message.contains("the camera"), true)
    }

    func testAnotherErrorIsShownInItsOwnWords() async {
        let result = await activate(NSError(domain: "t", code: 1, userInfo: [NSLocalizedDescriptionKey: "No disk."]))
        XCTAssertFalse(result.isOn)
        XCTAssertEqual(result.failure?.message.hasSuffix("No disk."), true)
        XCTAssertNil(result.failure?.settingsURL)
    }

    func testCancellingIsNotAFailure() async {
        for error in [Declined(), CancellationError()] as [Error] {
            let result = await activate(error)
            XCTAssertFalse(result.isOn)
            XCTAssertNil(result.failure)
        }
        let success = await activate(nil)
        XCTAssertTrue(success.isOn)
        XCTAssertNil(success.failure)
    }
}
