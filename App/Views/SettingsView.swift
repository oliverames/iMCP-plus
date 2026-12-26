import AppKit
import ServiceManagement
import Sparkle
import SwiftUI

/// The Settings window: a sidebar with the app tabs and the Services section, and the pane that is selected.
/// The window can be resized, and the sidebar can be collapsed.
struct SettingsView: View {
    @ObservedObject var serverController: ServerController
    var isMenuBarExtraInserted: Bool
    var updater: SPUUpdater?

    // Settings reopens to the pane that was open last.
    @AppStorage("settingsPane") private var pane = SettingsPane.general
    @State private var columnVisibility = NavigationSplitViewVisibility.all
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

    var body: some View {
        let configs = serverController.computedServiceConfigs
        let selection = selection(in: configs)

        NavigationSplitView(columnVisibility: $columnVisibility) {
            List(
                selection: Binding(
                    get: { selection },
                    set: { newValue in
                        if let newValue { pane = newValue }
                    }
                )
            ) {
                ForEach(SettingsPane.tabs, id: \.self) { tab in
                    Label(tab.title, systemImage: tab.symbol)
                        .tag(tab)
                }

                Section("Services") {
                    ForEach(configs) { config in
                        let isOn = config.binding.wrappedValue
                        let needsAccess = isOn && !serverController.permissionCheck.missing(for: config.id).isEmpty
                        Label {
                            HStack {
                                Text(config.name)
                                Spacer(minLength: 0)
                                if needsAccess {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .foregroundStyle(.orange)
                                        .help("\(config.name) needs access")
                                } else if isOn, differentiateWithoutColor {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(.secondary)
                                }
                            }
                        } icon: {
                            // The colored circles fill the same box as the app tabs' symbols above them.
                            ServiceIcon(config: config, isOn: isOn, size: 24)
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(config.name)
                        .accessibilityValue(needsAccess ? "On, needs access" : isOn ? "On" : "Off")
                        .tag(SettingsPane.service(config.id))
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 170, ideal: 200, max: 260)
        } detail: {
            Group {
                switch selection {
                case .general:
                    GeneralSettingsView(
                        serverController: serverController,
                        isMenuBarExtraInserted: isMenuBarExtraInserted,
                        updater: updater
                    )
                case .clients:
                    ClientsSettingsView(serverController: serverController)
                case .mobile:
                    MobileSettingsView(serverController: serverController)
                case .helper:
                    HelperSettingsView(serverController: serverController)
                case .remoteAccess:
                    RemoteAccessSettingsView(serverController: serverController)
                case .advanced:
                    AdvancedSettingsView(serverController: serverController)
                case .service(let id):
                    if let config = configs.first(where: { $0.id == id }) {
                        ServiceSettingsView(serverController: serverController, config: config)
                            // Each service starts at the top, with its own state.
                            .id(id)
                    }
                }
            }
        }
        .task { await serverController.permissionCheck.check() }
        .navigationSplitViewStyle(.prominentDetail)
        .toolbarBackground(.bar, for: .windowToolbar)
        .toolbarBackgroundVisibility(.visible, for: .windowToolbar)
        .frame(
            minWidth: SettingsWindowMetrics.minimumSize.width,
            minHeight: SettingsWindowMetrics.minimumSize.height
        )
    }

    /// The stored pane, or General if the stored pane is for a service that this build doesn't include.
    private func selection(in configs: [ServiceConfig]) -> SettingsPane {
        if case .service(let id) = pane, !configs.contains(where: { $0.id == id }) {
            return .general
        }
        return pane
    }
}

struct GeneralSettingsView: View {
    @ObservedObject var serverController: ServerController
    @AppStorage("showMenuBarExtra") private var showMenuBarExtra = true
    @AppStorage("isEnabled") private var isEnabled = true
    @AppStorage(ConnectionNotificationMode.defaultsKey)
    private var notificationModeRaw = ConnectionNotificationMode.default.rawValue
    @AppStorage(Unattended.defaultsKey) private var approveAutomatically = false
    @AppStorage(MessageDrafts.sendsFromCardKey) private var sendsFromDraftCards = false
    @AppStorage(AppWidget.cardModeKey) private var cardMode = AppWidget.CardMode.asked
    @State private var mutedApps = MutedConnectionApps.load()
    var isMenuBarExtraInserted: Bool
    var updater: SPUUpdater?
    @State private var loginItemStatus = SMAppService.mainApp.status
    @State private var loginItemError: String?

    private var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(short) (\(build))"
    }

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $isEnabled) {
                    RowLabel(
                        title: "Let AI apps connect",
                        subtitle: isEnabled ? nil : "Off. AI apps can't use this Mac."
                    ) {
                        SettingsIcon(symbol: "power", color: .green)
                    }
                }

                Toggle(isOn: $showMenuBarExtra) {
                    RowLabel(
                        title: "Show in menu bar",
                        subtitle: showMenuBarExtra && !isMenuBarExtraInserted
                            ? "macOS hid the icon. Check System Settings."
                            : nil
                    ) {
                        SettingsIcon(symbol: "menubar.rectangle", color: .blue)
                    }
                }

                Toggle(
                    isOn: Binding(
                        // An item that waits for approval is registered, so it reads as on.
                        get: { loginItemStatus == .enabled || loginItemStatus == .requiresApproval },
                        set: setLaunchAtLogin
                    )
                ) {
                    RowLabel(title: "Launch at login") {
                        SettingsIcon(symbol: "sunrise.fill", color: .orange)
                    }
                }
                if loginItemStatus == .requiresApproval {
                    LabeledContent {
                        Button("Open Login Items") { SMAppService.openSystemSettingsLoginItems() }
                    } label: {
                        Label("Allow iMCP+ in Login Items", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                } else if let loginItemError {
                    Label(loginItemError, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                }
            }

            Section {
                Toggle(
                    isOn: Binding(
                        get: { approveAutomatically },
                        set: {
                            approveAutomatically = $0
                            Unattended.setEnabled($0)
                        }
                    )
                ) {
                    RowLabel(
                        title: "Approve automatically",
                        subtitle: "No confirmation windows, for a Mac no one is watching"
                    ) {
                        SettingsIcon(symbol: "hand.raised.fill", color: .purple)
                    }
                }
                Toggle(isOn: $sendsFromDraftCards) {
                    RowLabel(
                        title: "Send from message cards",
                        subtitle: "Pressing Send on a message draft in an AI app sends it, with no window on this Mac"
                    ) {
                        SettingsIcon(symbol: "paperplane.fill", color: .green)
                    }
                }
            } header: {
                Text("Approvals")
            }

            Section {
                Picker(selection: $cardMode) {
                    Text("No cards").tag(AppWidget.CardMode.none)
                    Text("Key results").tag(AppWidget.CardMode.asked)
                    Text("Changes only").tag(AppWidget.CardMode.changes)
                    Text("Every result").tag(AppWidget.CardMode.every)
                } label: {
                    RowLabel(title: "Show cards", subtitle: "For tool results in AI apps") {
                        SettingsIcon(symbol: "rectangle.on.rectangle.fill", color: .indigo)
                    }
                }
                .onChange(of: cardMode) { _, _ in
                    // Clients learn which tools draw a card from the tool list.
                    serverController.toolListChanged()
                }
            } header: {
                Text("Result Cards")
            } footer: {
                switch cardMode {
                case .none: Text("Everything comes back as text.")
                case .asked:
                    Text(
                        "Today's reminders, weather, directions, drafts, and new reminders, events, and contacts get a card. Other lookups and changes come back as text."
                    )
                case .changes: Text("New and changed items get a card. Lookups come back as text.")
                case .every: Text("Everything iMCP+ can draw gets a card.")
                }
            }

            Section {
                Picker(
                    selection: Binding(
                        get: { ConnectionNotificationMode(rawValue: notificationModeRaw) ?? .default },
                        set: { notificationModeRaw = $0.rawValue }
                    )
                ) {
                    ForEach(ConnectionNotificationMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                } label: {
                    RowLabel(
                        title: "Connection notifications",
                        subtitle: "When an AI app connects"
                    ) {
                        SettingsIcon(symbol: "bell.badge.fill", color: .red)
                    }
                }
                ForEach(mutedApps.entries, id: \.client) { entry in
                    LabeledContent {
                        Button("Remove") {
                            mutedApps.unmute(entry.client)
                            mutedApps.save()
                        }
                    } label: {
                        RowLabel(title: "Muted: \(entry.name)", subtitle: "No banners when this app connects") {
                            SettingsIcon(symbol: "bell.slash.fill", color: .gray)
                        }
                    }
                }
            } header: {
                Text("Notifications")
            }
            .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
                // A banner's "Don't Notify for This App" button changes the list while Settings is open.
                let latest = MutedConnectionApps.load()
                if latest != mutedApps { mutedApps = latest }
            }

            PermissionCheckSection(model: serverController.permissionCheck)

            Section {
                LabeledContent {
                    Button("Open…") {
                        OnboardingWindowController.shared.present(
                            serverController: serverController,
                            isEnabled: $isEnabled
                        )
                    }
                } label: {
                    RowLabel(title: "Setup Assistant") {
                        SettingsIcon(symbol: "wand.and.stars", color: .indigo)
                    }
                }

                LabeledContent {
                    // This build doesn't check for updates, so it shows its version without a button that can't work.
                    if updater?.canCheckForUpdates == true {
                        Button("Check Now") { updater?.checkForUpdates() }
                    }
                } label: {
                    RowLabel(title: "Version", subtitle: version) {
                        SettingsIcon(symbol: "info.circle.fill", color: .gray)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("General")
        .onAppear { refreshLoginItem() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshLoginItem()
        }
    }

    private func refreshLoginItem() {
        loginItemStatus = SMAppService.mainApp.status
        // The person can have turned it on in System Settings since it failed here.
        if loginItemStatus == .enabled { loginItemError = nil }
    }

    private func setLaunchAtLogin(_ isOn: Bool) {
        loginItemError = nil
        do {
            if isOn {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            loginItemError = error.localizedDescription
        }
        loginItemStatus = SMAppService.mainApp.status
    }
}
