import XCTest

/// Checks which items the menu bar panel has and how they group.
final class MenuStructureTests: XCTestCase {
    private let services = [
        MenuServiceItem(id: "A", name: "Calendar", symbol: "calendar", isOn: true),
        MenuServiceItem(id: "B", name: "Mail", symbol: "envelope.fill", isOn: false),
    ]

    func testGroupsAreServerServicesActivityAppAndQuit() {
        let sections = MenuStructure.make(isServerEnabled: true, services: services, status: [])
        XCTAssertEqual(sections.count, 5)
        XCTAssertEqual(sections[0], .server(isOn: true, status: []))
        XCTAssertEqual(sections[1], .services(items: services))
        XCTAssertEqual(sections[2], .activity)
        XCTAssertEqual(sections[3], .actions([.settings, .checkForUpdates, .about]))
        XCTAssertEqual(sections[4], .actions([.quit]))
    }

    func testServicesAndStatusAreHiddenWhileServerIsOff() {
        let sections = MenuStructure.make(
            isServerEnabled: false,
            services: services,
            status: [MenuStatusLine(text: "Remote access: Tailscale Funnel")]
        )
        XCTAssertEqual(sections.count, 4)
        XCTAssertEqual(sections[0], .server(isOn: false, status: []))
        XCTAssertEqual(sections[1], .activity, "activity stays reachable while the server is off")
        XCTAssertFalse(sections.contains { if case .services = $0 { true } else { false } })
    }

    func testStatusLinesAppearUnderTheServerSwitch() {
        let sections = MenuStructure.make(
            isServerEnabled: true,
            services: services,
            status: [MenuStatusLine(text: "Remote access: Tailscale Funnel")]
        )
        XCTAssertEqual(
            sections[0],
            .server(isOn: true, status: [MenuStatusLine(text: "Remote access: Tailscale Funnel")])
        )
    }

    func testRemoteAccessLinesSayWhatIsUpWhatIsDownAndWhichMacAnswers() {
        XCTAssertEqual(MenuStatusLine.remoteAccess(up: [], down: nil, otherMacServing: nil), [])
        XCTAssertEqual(
            MenuStatusLine.remoteAccess(up: [], down: "Cloudflare Tunnel", otherMacServing: nil),
            [MenuStatusLine(text: "Remote access is down…", isProblem: true)]
        )
        XCTAssertEqual(
            MenuStatusLine.remoteAccess(up: ["Tailscale Funnel"], down: "Cloudflare Tunnel", otherMacServing: "Studio"),
            [
                MenuStatusLine(text: "Remote access: Tailscale Funnel"),
                MenuStatusLine(text: "Cloudflare Tunnel is down…", isProblem: true),
                MenuStatusLine(text: "AI apps are using Studio"),
            ]
        )
    }

    func testAPressedActivityRowKeepsItsFlyoutWhenThePointerLeaves() {
        var flyout = ActivityFlyoutState()
        flyout.isOverRow = true
        XCTAssertFalse(flyout.shouldHide)
        flyout.isOverRow = false
        XCTAssertTrue(flyout.shouldHide)
        flyout.togglePin()
        XCTAssertFalse(flyout.shouldHide)
        flyout.togglePin()
        XCTAssertTrue(flyout.shouldHide)
    }

    func testMissingAccessAddsARowAboveSettings() {
        let sections = MenuStructure.make(
            isServerEnabled: true,
            services: services,
            status: [],
            isAccessMissing: true
        )
        XCTAssertEqual(sections[3], .actions([.fixAccess, .settings, .checkForUpdates, .about]))
    }

    func testEveryActionAppearsOnceAndHasATitle() {
        let sections = MenuStructure.make(
            isServerEnabled: true,
            services: services,
            status: [],
            isAccessMissing: true
        )
        let actions = sections.flatMap { section -> [MenuAction] in
            if case .actions(let actions) = section { return actions }
            return []
        }
        XCTAssertEqual(Set(actions), Set(MenuAction.allCases))
        XCTAssertEqual(actions.count, MenuAction.allCases.count)
        XCTAssertTrue(MenuAction.allCases.allSatisfy { !$0.title.isEmpty })
    }
}
