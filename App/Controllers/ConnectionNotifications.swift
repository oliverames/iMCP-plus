import Foundation
import UserNotifications

/// How often iMCP posts a notification when an AI app connects.
enum ConnectionNotificationMode: String, CaseIterable, Identifiable, Sendable {
    /// A banner for every connection.
    case everyConnection
    /// A banner the first time a client connects, then again after it has been gone a while.
    case firstConnection
    case off

    /// The `UserDefaults` key that stores the choice.
    static let defaultsKey = "connectionNotificationMode"

    static let `default`: ConnectionNotificationMode = .firstConnection

    var id: String { rawValue }

    var label: String {
        switch self {
        case .everyConnection: "Every connection"
        case .firstConnection: "First connection from an app"
        case .off: "Off"
        }
    }

    /// The saved choice, or the default when nothing valid is saved.
    static func current(_ defaults: UserDefaults = .standard) -> ConnectionNotificationMode {
        defaults.string(forKey: defaultsKey).flatMap(Self.init(rawValue:)) ?? .default
    }
}

/// Decides which connections get a notification in "First connection" mode.
///
/// A client gets a banner the first time it connects after iMCP launches.
/// After that it stays quiet while it has a connection open,
/// and for ``quietInterval`` after its last connection closed.
struct ConnectionNotificationCoalescer: Sendable {
    /// How long a client must be disconnected before its next connection is announced again.
    static let quietInterval: TimeInterval = 10 * 60

    private struct Entry {
        var openCount: Int
        var lastClosed: Date?
    }

    private var entries: [String: Entry] = [:]

    init() {}

    /// Records a connection from `client` and returns whether to post a notification.
    ///
    /// Every mode records the connection, so switching modes later doesn't announce known clients.
    mutating func connected(client: String, mode: ConnectionNotificationMode, now: Date) -> Bool {
        let entry = entries[client]
        entries[client] = Entry(openCount: (entry?.openCount ?? 0) + 1, lastClosed: nil)
        switch mode {
        case .off:
            return false
        case .everyConnection:
            return true
        case .firstConnection:
            guard let entry else { return true }
            if entry.openCount > 0 { return false }
            guard let lastClosed = entry.lastClosed else { return true }
            return now.timeIntervalSince(lastClosed) > Self.quietInterval
        }
    }

    /// Records that one connection from `client` closed.
    mutating func disconnected(client: String, now: Date) {
        guard var entry = entries[client] else { return }
        entry.openCount = max(0, entry.openCount - 1)
        if entry.openCount == 0 { entry.lastClosed = now }
        entries[client] = entry
    }
}

/// Decides when to say that one of the owner's other Macs went offline, and that it is back.
///
/// It is asked after each sync that worked, because only then does this Mac know when the others were last seen.
struct MacOfflineWatch: Sendable {
    enum Change: Equatable, Sendable {
        case offline(String, since: Date)
        case back(String)
    }

    /// The `UserDefaults` key for the Macs to tell the owner about. Each Mac has its own, because the owner wants
    /// the notifications on the Mac they use.
    static let defaultsKey = "macsReportedOffline"
    /// How long a Mac must be unseen, and how long this Mac must have been looking.
    static let limit: TimeInterval = 15 * 60
    /// A longer time without a look means that this Mac slept or was offline. What it then hears first about the
    /// others can be old, so it looks for ``limit`` again before it says anything.
    static let longestGap: TimeInterval = 5 * 60

    private var lookingSince: Date?
    private var lastLook: Date?
    private var offline: Set<String> = []

    /// `lastSeen` holds the other Macs, `chosen` the ones that the owner wants to hear about.
    mutating func look(
        at lastSeen: [String: Date],
        chosen: Set<String>,
        paused: Set<String>,
        now: Date
    ) -> [Change] {
        if lastLook.map({ now.timeIntervalSince($0) > Self.longestGap }) ?? true { lookingSince = now }
        lastLook = now
        let watched = lastSeen.filter { chosen.contains($0.key) && !paused.contains($0.key) }
        offline.formIntersection(watched.keys)
        let isReady = lookingSince.map { now.timeIntervalSince($0) >= Self.limit } ?? false

        var changes: [Change] = []
        for (node, seen) in watched.sorted(by: { $0.key < $1.key }) {
            if now.timeIntervalSince(seen) < Self.limit {
                if offline.remove(node) != nil { changes.append(.back(node)) }
            } else if isReady, offline.insert(node).inserted {
                changes.append(.offline(node, since: seen))
            }
        }
        return changes
    }
}

/// What iMCP knows about a connection when it announces it.
struct ConnectionNotificationInfo: Equatable, Sendable {
    enum Route: Equatable, Sendable {
        /// A client on this Mac, through `imcp-server`.
        case thisMac
        /// A device on the tailnet, by name.
        case tailnet(device: String)
        /// A request through Funnel or Cloudflare Tunnel.
        case internet
    }

    enum Trust: Equatable, Sendable {
        /// A trusted code signature.
        case signature
        /// An iMCP credential in the client's settings.
        case credential
        /// An access token that iMCP issued.
        case accessToken
        /// An app that the owner approved for public access.
        case oauth
    }

    /// What the client may do, when iMCP knows.
    enum Access: Equatable, Sendable {
        case readOnly
        case canChange
        /// Only the tools that the owner picked.
        case limited

        init(_ permissions: ToolPermissions) {
            switch permissions {
            case .readOnly: self = .readOnly
            case .allTools: self = .canChange
            case .custom: self = .limited
            }
        }
    }

    /// The name that iMCP shows for the client.
    var clientName: String
    /// The publisher from the signature check, if iMCP verified one.
    var publisher: String?
    /// Whether iMCP verified the client's code signature.
    var isSigned: Bool
    var route: Route
    var trust: Trust
    /// What the client may do, or `nil` when iMCP doesn't know at connect time.
    /// A client on this Mac has no permission record, so its access is unknown.
    var access: Access? = nil
}

/// The text of a connection notification, and what its buttons act on.
struct ConnectionNotificationContent: Equatable, Sendable {
    var title: String
    var body: String
    var threadIdentifier: String
    /// The identity that "Don't Notify for This App" mutes.
    var clientKey: String
    /// The name shown in the muted list.
    var clientTitle: String

    /// The category that gives the banner its buttons.
    static let categoryIdentifier = "client-connection"
    static let muteActionIdentifier = "client-connection.mute"
    static let settingsActionIdentifier = "client-connection.settings"
    static let clientKeyInfoKey = "clientKey"
    static let clientTitleInfoKey = "clientTitle"
    /// The Settings pane that a notification opens, when it isn't the clients.
    static let settingsPaneInfoKey = "settingsPane"

    init(_ info: ConnectionNotificationInfo) {
        let name = Self.friendlyName(info.clientName, isSigned: info.isSigned)
        title = String(localized: "\(name) connected")
        threadIdentifier = "client-connection-\(info.clientName)"
        clientKey = info.clientName
        clientTitle = name

        let what: String
        switch info.route {
        case .thisMac:
            if info.isSigned {
                if let publisher = info.publisher.map(Self.shortPublisher), !publisher.isEmpty {
                    what = String(localized: "An app from \(publisher) on this Mac.")
                } else {
                    what = String(localized: "An app on this Mac.")
                }
            } else {
                what = String(localized: "A script on this Mac.")
            }
        case .tailnet(let device):
            what = String(localized: "From “\(device)” over Tailscale.")
        case .internet:
            switch info.trust {
            case .oauth: what = String(localized: "Over the internet, approved with sign-in.")
            default: what = String(localized: "Over the internet, with an access token.")
            }
        }

        switch info.access {
        case .readOnly: body = "\(what) \(String(localized: "Read only."))"
        case .canChange: body = "\(what) \(String(localized: "It can read and change your data."))"
        case .limited: body = "\(what) \(String(localized: "Limited to the tools you chose."))"
        case nil: body = what
        }
    }

    /// The notification's buttons: mute this app, or open Settings.
    static var category: UNNotificationCategory {
        UNNotificationCategory(
            identifier: categoryIdentifier,
            actions: [
                UNNotificationAction(
                    identifier: muteActionIdentifier,
                    title: String(localized: "Don’t Notify for This App"),
                    options: []
                ),
                UNNotificationAction(
                    identifier: settingsActionIdentifier,
                    title: String(localized: "Show in Settings"),
                    options: [.foreground]
                ),
            ],
            intentIdentifiers: [],
            options: []
        )
    }

    /// What the notification carries so a button can find the app.
    var userInfo: [String: String] {
        [Self.clientKeyInfoKey: clientKey, Self.clientTitleInfoKey: clientTitle]
    }

    /// "Anthropic PBC" becomes "Anthropic".
    static func shortPublisher(_ publisher: String) -> String {
        let suffixes: Set<String> = [
            "pbc", "inc", "inc.", "llc", "l.l.c.", "ltd", "ltd.", "corp", "corp.", "gmbh", "co.",
        ]
        var words = publisher.split(separator: " ").map(String.init)
        while words.count > 1, let last = words.last, suffixes.contains(last.trimmingCharacters(in: [","]).lowercased())
        {
            words.removeLast()
        }
        return words.joined(separator: " ").trimmingCharacters(in: [","])
    }

    /// Turns a signing identifier such as `com.anthropic.claude-code` into "Claude Code".
    /// Other names stay as they are.
    static func friendlyName(_ name: String, isSigned: Bool) -> String {
        guard isSigned, name.contains("."), !name.contains(" "),
            let last = name.split(separator: ".").last, !last.isEmpty
        else { return name }
        return last.split(whereSeparator: { $0 == "-" || $0 == "_" })
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " ")
    }
}

/// What a tap on the notification does.
enum ConnectionNotificationAction: Equatable, Sendable {
    case mute
    case showSettings
    case none

    init(actionIdentifier: String) {
        switch actionIdentifier {
        case ConnectionNotificationContent.muteActionIdentifier: self = .mute
        // The banner body, and the "Show in Settings" button.
        case UNNotificationDefaultActionIdentifier, ConnectionNotificationContent.settingsActionIdentifier:
            self = .showSettings
        default: self = .none
        }
    }
}

/// The apps whose connection banners the owner turned off, by client identity, with the name to list them by.
struct MutedConnectionApps: Equatable, Sendable {
    /// The `UserDefaults` key that stores the list.
    static let defaultsKey = "mutedConnectionNotificationApps"

    private var names: [String: String]

    init(_ names: [String: String] = [:]) { self.names = names }

    static func load(_ defaults: UserDefaults = .standard) -> MutedConnectionApps {
        MutedConnectionApps(defaults.dictionary(forKey: defaultsKey) as? [String: String] ?? [:])
    }

    func save(_ defaults: UserDefaults = .standard) {
        defaults.set(names, forKey: Self.defaultsKey)
    }

    func isMuted(_ client: String) -> Bool { names[client] != nil }

    mutating func mute(_ client: String, name: String) { names[client] = name }

    mutating func unmute(_ client: String) { names[client] = nil }

    /// The muted apps, sorted by name for the Settings list.
    var entries: [(client: String, name: String)] {
        names.map { (client: $0.key, name: $0.value) }
            .sorted { ($0.name.lowercased(), $0.client) < ($1.name.lowercased(), $1.client) }
    }
}
