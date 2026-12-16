import XCTest

@MainActor
final class PermissionCheckTests: XCTestCase {
    /// Stands in for macOS: what is allowed, and what a prompt would allow.
    @MainActor
    private final class Fake {
        var allowed: Set<String> = []
        var accepts: Set<String> = []
        private(set) var asked: [String] = []

        func requirement(_ id: String, url: URL? = nil, canAsk: Bool = true) -> PermissionRequirement {
            PermissionRequirement(
                id: id,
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
}
