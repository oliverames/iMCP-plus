import Foundation

/// The commands in the menu bar menu that run an action.
enum MenuAction: String, CaseIterable, Equatable {
    case fixAccess
    case settings
    case checkForUpdates
    case about
    case quit

    var title: String {
        switch self {
        case .fixAccess: "Fix Missing Access…"
        case .settings: "Settings…"
        case .checkForUpdates: "Check for Updates…"
        case .about: "About iMCP+"
        case .quit: "Quit iMCP+"
        }
    }
}

/// A service as a checkable menu item.
struct MenuServiceItem: Equatable, Identifiable {
    let id: String
    let name: String
    let symbol: String
    let isOn: Bool
}

/// A line under the server switch. A problem opens the Remote Access settings.
struct MenuStatusLine: Equatable, Hashable {
    let text: String
    var isProblem = false

    /// How AI apps on the web reach this Mac: the providers that are up, the one that failed,
    /// and the name of the Mac in the hub that answers instead of this one.
    static func remoteAccess(up: [String], down: String?, otherMacServing: String?) -> [MenuStatusLine] {
        var lines: [MenuStatusLine] = []
        if !up.isEmpty { lines.append(MenuStatusLine(text: "Remote access: \(up.joined(separator: ", "))")) }
        if let down {
            lines.append(MenuStatusLine(text: "\(up.isEmpty ? "Remote access" : down) is down…", isProblem: true))
        }
        if let otherMacServing { lines.append(MenuStatusLine(text: "AI apps are using \(otherMacServing)")) }
        return lines
    }
}

/// When the activity flyout beside the menu goes away. The pointer opens it for as long as it stays;
/// a click, the keyboard, or VoiceOver opens it until the row is pressed again or the menu closes.
struct ActivityFlyoutState: Equatable {
    private(set) var isPinned = false
    var isOverRow = false
    var isOverFlyout = false

    var shouldHide: Bool { !isPinned && !isOverRow && !isOverFlyout }

    mutating func togglePin() { isPinned.toggle() }

    mutating func reset() { self = ActivityFlyoutState() }
}

/// A group of menu items. The menu draws a separator between groups.
enum MenuSection: Equatable {
    /// The "Let AI Apps Connect" switch, and status lines under it.
    case server(isOn: Bool, status: [MenuStatusLine])
    /// The services, under a "Services" header. Not shown while the server is off.
    case services(items: [MenuServiceItem])
    /// One row that opens the recent tool calls in a flyout beside the menu while the pointer is over it
    /// or after a press.
    case activity
    case actions([MenuAction])
}

/// What the menu bar menu contains, built from the app's state so that tests can check it.
///
/// This only decides which items appear, and in which groups; ``ContentView`` draws them.
enum MenuStructure {
    static func make(
        isServerEnabled: Bool,
        services: [MenuServiceItem],
        status: [MenuStatusLine],
        isAccessMissing: Bool = false
    ) -> [MenuSection] {
        var sections: [MenuSection] = [
            .server(isOn: isServerEnabled, status: isServerEnabled ? status : [])
        ]
        if isServerEnabled { sections.append(.services(items: services)) }
        return sections + [
            .activity,
            .actions((isAccessMissing ? [.fixAccess] : []) + [.settings, .checkForUpdates, .about]),
            .actions([.quit]),
        ]
    }
}
