import AppKit
import EventKit
import SwiftUI

/// The Settings pane for one service:
/// whether the service is on, and which of its tools clients can use.
struct ServiceSettingsView: View {
    @ObservedObject var serverController: ServerController
    let config: ServiceConfig

    @State private var toolFilter = ""

    var body: some View {
        let isOn = config.binding.wrappedValue

        Form {
            Section {
                HStack(spacing: 12) {
                    ServiceIcon(config: config, isOn: isOn, size: 40)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(config.name)
                            .font(.headline)
                        Text(config.summary)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    // A regular switch for the service and mini switches for its tools
                    // show which setting the others depend on.
                    Toggle(config.name, isOn: serviceBinding)
                        .toggleStyle(.switch)
                        .controlSize(.regular)
                        .labelsHidden()
                }
                if let failure = serverController.enableFailures[config.id] {
                    ServiceEnableFailureRow(failure: failure)
                }
                // Home and Files show what they miss in their own sections below.
                if isOn, !(config.service is HomeService), !(config.service is FilesService) {
                    ForEach(serverController.permissionCheck.missing(for: config.id)) { requirement in
                        MissingPermissionRow(model: serverController.permissionCheck, requirement: requirement)
                    }
                }
            }

            // Fork-only: what iMCP Helper does for this service. Its controls are in the iMCP Helper pane.
            if config.service is HomeService {
                HelperServiceSection(
                    serverController: serverController,
                    engine: nil,
                    line: "Home reaches HomeKit through iMCP+ Helper.",
                    isOn: isOn,
                    includesHomeAccess: true
                )
            }

            if config.service is FilesService {
                FilesFoldersSection()
                    .disabled(!isOn)
            }

            if config.service is CalendarService {
                CalendarSelectionSection(
                    isOn: isOn,
                    store: CalendarService.shared.calendarSelectionStore,
                    load: { CalendarService.shared.calendarsBySource() },
                    kind: .calendars
                )
            }

            if config.service is NotesService {
                PrivateNotesSection(serverController: serverController)
                    .disabled(!isOn)
                NotesDownloadsSection()
                    .disabled(!isOn)
                NotesTemplatesSection()
            }

            if config.service is MailService {
                MailFolderSection()
                    .disabled(!isOn)
            }

            if config.service is MailService {
                MailAccountsSection()
                    .disabled(!isOn)
            }

            if config.service is RemindersService {
                CalendarSelectionSection(
                    isOn: isOn,
                    store: RemindersService.shared.listSelectionStore,
                    load: { RemindersService.shared.listsBySource() },
                    kind: .reminderLists
                )
                PrivateRemindersSection(serverController: serverController)
            }

            // Terminal's tools are the person's own, so its list also adds and edits them,
            // and holds the switch for tools that make changes in its header.
            let isTerminal = config.service is TerminalService
            if isTerminal {
                if HomeService.shared.state() != .notBundled {
                    HelperServiceSection(
                        serverController: serverController,
                        engine: nil,
                        line: "Terminal's tools run in iMCP+ Helper.",
                        isOn: isOn
                    )
                }
                TerminalToolsSection(serverController: serverController, isOn: isOn)
            }

            let tools = isTerminal ? [] : config.service.tools
            let shownTools = tools.matching(toolFilter)
            let sections = ServiceToolSections(tools: shownTools)

            if tools.count > ToolFilter.threshold {
                Section {
                    ToolFilterField(filter: $toolFilter, hasMatches: !shownTools.isEmpty)
                }
            }

            if !sections.readTools.isEmpty {
                Section {
                    ForEach(sections.readTools, id: \.name) { tool in
                        ToolRow(
                            tool: tool,
                            state: .tool(
                                isWrite: false,
                                isToolEnabled: serverController.isToolEnabled(tool.name),
                                isServiceOn: isOn,
                                areWritesEnabled: config.service.areWritesEnabled()
                            ),
                            serverController: serverController
                        )
                    }
                } header: {
                    Text(sections.readToolsHeader)
                }
                .animation(.default, value: isOn)
            }

            // The switch in its header stays while the filter hides the tools.
            if tools.contains(where: \.isWrite) {
                WritesSection(
                    serverController: serverController,
                    service: config.service,
                    writeTools: sections.writeTools,
                    isServiceOn: isOn
                )
            }
        }
        .formStyle(.grouped)
        .navigationTitle(config.name)
        .task { await serverController.permissionCheck.check() }
        // Coming back from System Settings is when an answer can have changed.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await serverController.permissionCheck.check() }
        }
    }

    // Delegate to ServerController so toggling activates the service (permission
    // prompt, revert on failure) and pushes updated bindings to connected clients.
    private var serviceBinding: Binding<Bool> {
        Binding(
            get: { config.binding.wrappedValue },
            set: { serverController.setService(config, enabled: $0) }
        )
    }
}

/// A tool's switch, with its title and what it does.
///
/// While "Allow tools that make changes" is off, a write tool's row is dimmed and shows no switch,
/// whether the service is on or off.
/// Otherwise, while the service is off, the row is dimmed and keeps its switch.
/// The tool keeps its own setting in all cases.
private struct ToolRow: View {
    let tool: Tool
    let state: ToolSwitchState
    @ObservedObject var serverController: ServerController

    var body: some View {
        LabeledContent {
            Toggle(title, isOn: binding)
                .labelsHidden()
                .toggleStyle(.switch)
                // A hidden switch keeps its place, so the row doesn't move when "Allow tools that make changes" changes.
                .opacity(state.showsSwitch ? 1 : 0)
                .accessibilityHidden(!state.showsSwitch)
        } label: {
            Text(title)
            Text(ToolDescription.summary(of: tool.description))
                .lineLimit(2)
        }
        .controlSize(.mini)
        .help(tool.description)
        // A disabled switch alone looks almost the same, so dim the whole row.
        .disabled(!state.isEnabled)
        .opacity(state.isEnabled ? 1 : 0.5)
        // Without its switch, the row tells VoiceOver why the tool is off.
        .accessibilityElement(children: state.showsSwitch ? .contain : .combine)
        .accessibilityValue(state.showsSwitch ? "" : "Off because “Allow tools that make changes” is off")
        // After `disabled(_:)`, so that a dimmed row's definition can still be copied.
        .contextMenu {
            Button("Copy Tool Definition", action: copyDefinition)
        }
    }

    private var title: String {
        tool.annotations.title ?? ToolTitle.from(tool.name)
    }

    /// Puts the tool's `tools/list` entry on the pasteboard as JSON.
    private func copyDefinition() {
        guard let json = try? tool.definitionJSON() else {
            NSSound.beep()
            return
        }
        copyToSettingsPasteboard(json)
    }

    private var binding: Binding<Bool> {
        Binding(
            get: { state.isOn },
            set: { serverController.setTool(tool.name, enabled: $0) }
        )
    }

}

/// The switch for the Reminders tools that use Apple's private ReminderKit framework:
/// tags, rich links, sections, subtasks, flags, list icons, groups, smart lists, and templates.
private struct PrivateRemindersSection: View {
    let serverController: ServerController
    @AppStorage(RemindersPrivate.settingKey) private var isEnabled = true
    @State private var moved = RemindersMigration.pendingNote()

    var body: some View {
        Section {
            Toggle("Private Reminders features", isOn: $isEnabled)
                .onChange(of: isEnabled) { _, _ in
                    serverController.toolListChanged()
                }
        } footer: {
            Text(
                "Lets AI apps change tags, links, sections, subtasks, flags, list icons, groups, list order, pins, Groceries lists, smart lists, and templates. They use parts of Reminders that Apple doesn't support, so a macOS update can stop them."
            )
        }
        if !moved.isEmpty {
            Section {
                ForEach(moved, id: \.self) { line in
                    Text(line)
                }
                Button("Dismiss") {
                    RemindersMigration.dismissNote()
                    moved = []
                }
            } header: {
                Text("Switches that moved")
            } footer: {
                Text(
                    "A new Reminders tool that takes over from one you had switched off starts off too. Nothing was turned on."
                )
            }
        }
    }
}

/// A service's symbol on a circle,
/// in the service's color while the service is on and in gray while it's off,
/// as in the menu.
struct ServiceIcon: View {
    let config: ServiceConfig
    let isOn: Bool
    var size: CGFloat = 20

    var body: some View {
        Image(systemName: config.iconName)
            .resizable()
            .scaledToFit()
            .foregroundStyle(.white)
            .padding(size * 0.2)
            .frame(width: size, height: size)
            .background(isOn ? config.color : .gray, in: Circle())
            .animation(.default, value: isOn)
            .accessibilityHidden(true)
    }
}

/// The tools of a service that make changes, in a section whose header holds
/// the service's "Allow tools that make changes" switch.
///
/// Services that had write tools before this setting existed start on, so an update changes nothing for them.
/// The others start off, until the person turns the switch on.
private struct WritesSection: View {
    @ObservedObject var serverController: ServerController
    let service: any Service
    let writeTools: [Tool]
    let isServiceOn: Bool
    @AppStorage private var isWriteEnabled: Bool

    init(
        serverController: ServerController,
        service: any Service,
        writeTools: [Tool],
        isServiceOn: Bool
    ) {
        self.serverController = serverController
        self.service = service
        self.writeTools = writeTools
        self.isServiceOn = isServiceOn
        _isWriteEnabled = AppStorage(
            wrappedValue: service.writesEnabledByDefault,
            ServiceWrites.settingKey(forService: service.serviceID)
        )
    }

    var body: some View {
        let allowWrites = ToolSwitchState.allowWrites(
            isServiceOn: isServiceOn,
            areWritesEnabled: isWriteEnabled
        )

        Section {
            ForEach(writeTools, id: \.name) { tool in
                ToolRow(
                    tool: tool,
                    state: .tool(
                        isWrite: true,
                        isToolEnabled: serverController.isToolEnabled(tool.name),
                        isServiceOn: isServiceOn,
                        areWritesEnabled: isWriteEnabled
                    ),
                    serverController: serverController
                )
            }
        } header: {
            // The switch is in the header, across from the name,
            // so that this header pairs with the "Read-Only Tools" header above it.
            HStack {
                // The switch has the same name, so VoiceOver reads the name once, with the switch.
                Text(Self.title)
                    .accessibilityHidden(true)
                Spacer()
                Toggle(Self.title, isOn: allowWritesBinding(showing: allowWrites))
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .labelsHidden()
            }
            .disabled(!allowWrites.isEnabled)
            .opacity(allowWrites.isEnabled ? 1 : 0.5)
        }
        .onChange(of: isWriteEnabled) {
            // Tell clients to list the tools again.
            serverController.toolListChanged()
        }
        .animation(.default, value: isServiceOn)
        .animation(.default, value: isWriteEnabled)
    }

    /// The setting's name, which the refusal message, the tool descriptions, and the README quote.
    private static let title = "Allow tools that make changes"

    /// Shows the switch's state, and changes the stored setting.
    private func allowWritesBinding(showing state: ToolSwitchState) -> Binding<Bool> {
        Binding(
            get: { state.isOn },
            set: { isWriteEnabled = $0 }
        )
    }
}

/// The switch for the Notes tools that use Apple's private NotesShared framework:
/// native tags, checklists, tables, pinning, note links, rich append, and Markdown notes.
private struct PrivateNotesSection: View {
    let serverController: ServerController
    @AppStorage(NotesPrivate.settingKey) private var isEnabled = true

    var body: some View {
        Section {
            Toggle("Private Notes features", isOn: $isEnabled)
                .onChange(of: isEnabled) { _, _ in
                    serverController.toolListChanged()
                }
        } footer: {
            Text(
                "Lets AI apps read and change tags, checklists, tables, pins, links between notes, and Markdown notes. They use parts of Notes that Apple doesn't support, so a macOS update can stop them. Changes also need “Allow tools that make changes”."
            )
        }
    }
}

/// The read-write grant of the real Downloads folder that the Notes export and
/// save-to-Downloads tools write through.
///
/// iMCP+ runs in a sandbox, so its own Downloads folder is inside its container rather
/// than the folder the person looks in. The grant is a security-scoped bookmark for
/// ~/Downloads, chosen here in a panel, as the Notes and Mail folder grants are chosen,
/// and it can be removed again. Without a grant those tools refuse and write nothing.
private struct NotesDownloadsSection: View {
    @State private var hasGrant = NotesDownloadsGrant().hasGrant
    @State private var errorMessage: String?

    private var grant: NotesDownloadsGrant { NotesDownloadsGrant() }

    var body: some View {
        Section {
            HStack {
                Text("Downloads folder")
                Spacer()
                Text(hasGrant ? grant.expectedFolder.path : "Not granted")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Button(hasGrant ? "Choose Downloads Folder Again…" : "Grant Downloads Access…", action: grantFolder)
            if hasGrant {
                Button("Remove Downloads Access", role: .destructive) {
                    grant.removeGrant()
                    reload()
                }
            }
            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        } header: {
            Text("Downloads")
        } footer: {
            Text(
                "Lets AI apps save exported notes and attachments to your Downloads folder. They never replace a file. Without access, those tools stop with a message."
            )
        }
        .task { reload() }
    }

    private func reload() {
        hasGrant = grant.hasGrant
    }

    private func grantFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Grant Access"
        panel.message = "Select your Downloads folder (~/Downloads) for notes exports to write into."
        let expected = grant.expectedFolder
        panel.directoryURL =
            FileManager.default.fileExists(atPath: expected.path) ? expected : expected.deletingLastPathComponent()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try grant.storeGrant(for: url)
            errorMessage = nil
        } catch let failure as NotesDownloadsGrant.Failure {
            errorMessage = failure.errorDescription
        } catch {
            errorMessage = error.localizedDescription
        }
        reload()
    }
}

/// Opens the window that edits the Markdown export templates. It touches the templates only, never a note,
/// so it works while the service or its changes are off.
private struct NotesTemplatesSection: View {
    var body: some View {
        Section {
            Button("Edit Export Templates…") { NotesTemplateWindowController.shared.show() }
        } header: {
            Text("Export Templates")
        } footer: {
            Text("A template decides how notes are written when an AI app exports them as Markdown.")
        }
    }
}

/// The read-only grant of the Mail folder (`~/Library/Mail`) that native Mail
/// reads run under. Rule toggles and message writes go through Mail scripting,
/// so the folder bookmark stays read-only.
private struct MailFolderSection: View {
    @State private var hasGrant = MailDirectoryGrant().hasGrant
    @State private var errorMessage: String?

    private var grant: MailDirectoryGrant { MailDirectoryGrant() }

    private var grantButtonTitle: String {
        hasGrant ? "Choose Mail Folder Again…" : "Grant Mail Folder Access…"
    }

    var body: some View {
        Section {
            HStack {
                Text("Mail folder")
                Spacer()
                Text(hasGrant ? grant.expectedFolder.path : "Not granted")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if hasGrant {
                HStack {
                    Text("Access")
                    Spacer()
                    Text("Read-only")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Button(grantButtonTitle, action: grantFolder)
                .help("Your Mail folder is ~/Library/Mail.")
            if hasGrant {
                Button("Remove Mail Access", role: .destructive) {
                    grant.removeGrant()
                    reload()
                }
            }
            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        } header: {
            Text("Mail Folder")
        } footer: {
            Text(
                "Lets AI apps read the mail stored on this Mac. iMCP+ can’t change files in this folder. It asks Mail to make changes."
            )
        }
        .task { reload() }
    }

    private func reload() {
        let grant = MailDirectoryGrant()
        hasGrant = grant.hasGrant
    }

    private func grantFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Grant Access"
        panel.message = "Choose your Mail folder (~/Library/Mail) so AI apps can read your mail."
        let expected = grant.expectedFolder
        panel.directoryURL =
            FileManager.default.fileExists(atPath: expected.path) ? expected : expected.deletingLastPathComponent()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try grant.storeGrant(for: url, accessLevel: .readOnly)
            errorMessage = nil
        } catch let failure as MailDirectoryGrant.Failure {
            errorMessage = failure.errorDescription
        } catch {
            errorMessage = error.localizedDescription
        }
        reload()
    }
}

/// The read-only grant of the real Accounts folder that the full Mail
/// account records read through.
///
/// Accounts4.sqlite sits in ~/Library/Accounts, outside the Mail folder
/// grant (~/Library/Mail), so account names, types and special-mailbox
/// settings need their own grant: a security-scoped bookmark chosen
/// here in a panel, as the Notes Downloads grant is chosen, and it can
/// be removed again. Without a grant those records are not read and the
/// tools say so; the Envelope-derived account list stands.
private struct MailAccountsSection: View {
    @State private var hasGrant = MailAccountsGrant().hasGrant
    @State private var errorMessage: String?

    private var grant: MailAccountsGrant { MailAccountsGrant() }

    var body: some View {
        Section {
            HStack {
                Text("Accounts folder")
                Spacer()
                Text(hasGrant ? grant.expectedFolder.path : "Not granted")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Button(hasGrant ? "Choose Accounts Folder Again…" : "Grant Accounts Access…", action: grantFolder)
            if hasGrant {
                Button("Remove Accounts Access", role: .destructive) {
                    grant.removeGrant()
                    reload()
                }
            }
            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        } header: {
            Text("Mail Accounts")
        } footer: {
            Text(
                "Lets AI apps see your mail accounts’ names and addresses, and which mailbox is Sent, Trash, or Junk. Without access, they see a basic list of accounts."
            )
        }
        .task { reload() }
    }

    private func reload() {
        hasGrant = grant.hasGrant
    }

    private func grantFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Grant Access"
        panel.message = "Select your Accounts folder (~/Library/Accounts) to read Mail account records."
        let expected = grant.expectedFolder
        panel.directoryURL =
            FileManager.default.fileExists(atPath: expected.path) ? expected : expected.deletingLastPathComponent()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try grant.storeGrant(for: url)
            errorMessage = nil
        } catch let failure as MailAccountsGrant.Failure {
            errorMessage = failure.errorDescription
        } catch {
            errorMessage = error.localizedDescription
        }
        reload()
    }
}

/// The folders that the Files service shares.
private struct FilesFoldersSection: View {
    @State private var folders: [(id: UUID, status: FilesRootStatus)] = []
    @State private var errorMessage: String?

    var body: some View {
        Section {
            if folders.isEmpty {
                Text("No folders are shared. AI apps can't see any files until you add one.")
                    .foregroundStyle(.secondary)
            }
            ForEach(folders, id: \.id) { folder in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(folder.status.name)
                        Text(folder.status.path ?? "Can't be opened")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if folder.status.state == .needsReAdd {
                            Text("Remove this folder and add it again.")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    }
                    Spacer()
                    Button("Remove", role: .destructive) {
                        FilesRootStore.shared.remove(folder.id)
                        reload()
                    }
                }
            }
            Button("Add Folder…", action: addFolder)
            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        } header: {
            Text("Shared Folders")
        } footer: {
            Text(
                "AI apps can read and search these folders and everything inside them, and nothing else. Remove a folder to stop sharing it. iMCP+ never opens a Photos library."
            )
        }
        .task { reload() }
    }

    /// Reads the folders off the main thread, since checking one on a slow disk or a share takes as long as the disk does.
    private func reload() {
        Task {
            folders = await Task.detached { FilesRootStore.shared.summaries() }.value
        }
    }

    private func addFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Share Folder"
        panel.message = "Choose a folder to share with the apps that use iMCP+."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        // A folder that exposes more than it seems to is shared only after the person confirms it.
        if let risk = FilesRootStore.risk(of: url) {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = risk.title
            alert.informativeText = risk.message
            // Cancel comes first, so Return doesn't share the folder.
            alert.addButton(withTitle: "Cancel")
            let share = alert.addButton(withTitle: "Share Anyway")
            share.hasDestructiveAction = true
            guard alert.runModal() == .alertSecondButtonReturn else { return }
        }
        do {
            try FilesRootStore.shared.add(url)
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
        reload()
    }
}

/// Which calendars or reminder lists clients can see, grouped by account,
/// and whether ones added later are shown.
///
/// Each account is a row that discloses its calendars, as in "Files & Folders" in System Settings.
/// The accounts start collapsed, and each says how many of its calendars are on.
private struct CalendarSelectionSection: View {
    /// The words the section uses for what it chooses between.
    struct Kind {
        var header: String
        var empty: String
        /// What the section says instead while iMCP+ can't see any.
        var blocked: String
        var notAsked: String
        /// The same while the service is on, where its header has the button that asks.
        var notAllowed: String
        var entityType: EKEntityType
        var privacyPane: String
        var footer: String
        var newToggle: String
        /// Whether each item has its own write access, as calendars do.
        var hasWriteAccess = false

        static let calendars = Kind(
            header: "Calendars",
            empty: "No calendars",
            blocked: "iMCP+ can’t see your calendars",
            notAsked: "Turn on Calendar to choose calendars",
            notAllowed: "Allow access to choose calendars",
            entityType: .event,
            privacyPane: "Privacy_Calendars",
            footer:
                "Choose what AI apps can change in each shared calendar. iMCP+ remembers events it creates on this Mac. With “Created by iMCP+”, apps can’t edit or delete recurring events. Those changes require “All Events”.",
            newToggle: "Show new calendars automatically",
            hasWriteAccess: true
        )
        static let reminderLists = Kind(
            header: "Reminder Lists",
            empty: "No reminder lists",
            blocked: "iMCP+ can’t see your reminder lists",
            notAsked: "Turn on Reminders to choose lists",
            notAllowed: "Allow access to choose lists",
            entityType: .reminder,
            privacyPane: "Privacy_Reminders",
            footer: "AI apps can only see and change reminders in the lists that you choose.",
            newToggle: "Show new lists automatically"
        )

        /// Whether macOS refuses to show any. Write-only access can add events, but not list calendars.
        var isBlocked: Bool {
            switch EKEventStore.authorizationStatus(for: entityType) {
            case .denied, .restricted, .writeOnly: true
            default: false
            }
        }

        func emptyText(isOn: Bool) -> String {
            if isBlocked { return blocked }
            guard EKEventStore.authorizationStatus(for: entityType) == .notDetermined else { return empty }
            return isOn ? notAllowed : notAsked
        }
    }

    /// Whether the service these calendars belong to is on.
    var isOn: Bool
    let store: CalendarSelectionStore
    let load: () -> [(source: String, calendars: [EKCalendar])]
    let kind: Kind

    @State private var selection = CalendarSelection()
    @State private var accounts: [(source: String, calendars: [EKCalendar])] = []
    @State private var expandedAccounts: Set<String> = []

    /// How far a calendar's row is indented,
    /// so that its color dot lines up with its account's name after the chevron.
    private static let calendarIndent: CGFloat = 18

    var body: some View {
        // While the service is on, its header has the same button. While it's off, this section is disabled.
        if !isOn, kind.isBlocked {
            Section {
                LabeledContent {
                    Button("Open Settings") {
                        _ = NSWorkspace.shared.open(PermissionRequirement.privacyURL(kind.privacyPane))
                    }
                    .accessibilityLabel("Open System Settings")
                } label: {
                    Text(kind.blocked)
                    Text("Allow full access in System Settings.")
                }
            }
        }
        Group {
            Section {
                if accounts.isEmpty {
                    Text(kind.emptyText(isOn: isOn))
                        .foregroundStyle(.secondary)
                }

                ForEach(accounts, id: \.source) { account in
                    let isExpanded = expandedAccounts.contains(account.source)
                    AccountRow(
                        name: account.source,
                        selectedCount: selection.selectedCount(of: account.calendars),
                        totalCount: account.calendars.count,
                        isExpanded: isExpanded
                    ) {
                        withAnimation { toggleExpanded(account.source) }
                    }

                    if isExpanded {
                        ForEach(account.calendars, id: \.calendarIdentifier) { calendar in
                            calendarRow(calendar)
                        }
                    }
                }
            } header: {
                Text(kind.header)
            } footer: {
                Text(kind.footer)
            }

            Section {
                Toggle(kind.newToggle, isOn: showsNewCalendars)
                if kind.hasWriteAccess {
                    Picker(
                        "Default write access",
                        selection: Binding(
                            get: { selection.defaultWriteAccess },
                            set: {
                                selection.defaultWriteAccess = $0
                                store.selection = selection
                            }
                        )
                    ) { accessChoices }
                }
            }
        }
        .disabled(!isOn)
        .opacity(isOn ? 1 : 0.5)
        .task(id: isOn) { reload() }
        .onReceive(NotificationCenter.default.publisher(for: .EKEventStoreChanged)) { _ in
            reload()
        }
    }

    /// Hidden pop-up buttons, one for each "Default (…)" label,
    /// which together are as wide as the widest label a write-access picker can show.
    /// Each other label is shorter than the "Default (…)" label that contains it.
    ///
    /// They set the width of the column between a calendar's title and its switch,
    /// which holds the write-access picker or the "Read Only" label.
    /// Every row reserves that width, so that the switches line up at the trailing edge
    /// and nothing moves when a calendar is turned on or off or the default changes.
    /// A pop-up button in a form is as wide as its selected item,
    /// so each one shows a different label.
    private var writeAccessColumnSizer: some View {
        ZStack {
            ForEach(CalendarSelection.WriteAccess.allCases, id: \.self) { access in
                Picker("", selection: .constant(access)) {
                    Text(Self.defaultTitle(for: access)).tag(access)
                }
                .labelsHidden()
                .fixedSize()
            }
        }
        .hidden()
        .accessibilityHidden(true)
    }

    /// The title of the choice in a write-access picker that follows the default,
    /// which names the value of the "Default write access" setting.
    private static func defaultTitle(for access: CalendarSelection.WriteAccess) -> String {
        "Default (\(access.title))"
    }

    private func calendarRow(_ calendar: EKCalendar) -> some View {
        HStack(spacing: 6) {
            // A new calendar can have no color, so `cgColor` can be nil.
            // The dot's space stays, so that every title lines up.
            let color: CGColor? = calendar.cgColor
            Circle()
                .fill(color.map { Color(cgColor: $0) } ?? .clear)
                .frame(width: 8, height: 8)
                .accessibilityHidden(true)
            // The switch carries the title for VoiceOver.
            Text(calendar.title)
                .accessibilityHidden(true)
            Spacer(minLength: 12)
            if kind.hasWriteAccess {
                writeAccessColumnSizer
                    .overlay(alignment: .trailing) { writeAccessColumn(for: calendar) }
            }
            Toggle(calendar.title, isOn: binding(for: calendar))
                .labelsHidden()
                .fixedSize()
                .padding(.leading, 12)
        }
        .padding(.leading, Self.calendarIndent)
    }

    /// The write-access picker for a calendar that allows changes,
    /// or a label for one that doesn't.
    ///
    /// The picker stays in place for a calendar that is off, but is disabled,
    /// as System Settings does with a setting that depends on a switch.
    @ViewBuilder
    private func writeAccessColumn(for calendar: EKCalendar) -> some View {
        if calendar.allowsContentModifications {
            Picker(
                "Write access for \(calendar.title)",
                selection: Binding(
                    get: { selection.writeAccess[calendar.calendarIdentifier] },
                    set: {
                        selection.writeAccess[calendar.calendarIdentifier] = $0
                        store.selection = selection
                    }
                )
            ) {
                // Name the default's value, because its picker is below the list,
                // often out of view. The title changes with that picker.
                Text(Self.defaultTitle(for: selection.defaultWriteAccess))
                    .tag(nil as CalendarSelection.WriteAccess?)
                accessChoices
            }
            .labelsHidden()
            .disabled(!selection.isSelected(calendar.calendarIdentifier))
        } else {
            // The label takes the place of the picker's text and arrows,
            // so that "Read Only" lines up with the choices in other rows.
            // SwiftUI doesn't expose where a pop-up button draws its title and arrows,
            // so the lock's frame and the trailing inset match them by measurement.
            // A disabled picker would line up by itself,
            // but it would look like a calendar that is off and suggest a choice.
            HStack(spacing: 12) {
                Text(CalendarSelection.WriteAccess.readOnly.title)
                Image(systemName: "lock.fill")
                    .imageScale(.small)
                    .frame(width: 20)
            }
            .foregroundStyle(.secondary)
            // The pop-up button's arrows are inset from its trailing edge.
            .padding(.trailing, 3.5)
            // VoiceOver reads this as it reads the picker in other rows.
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Write access for \(calendar.title)")
            .accessibilityValue(CalendarSelection.WriteAccess.readOnly.title)
            .accessibilityHint("The calendar provider doesn’t allow changes.")
            .help("The calendar provider doesn’t allow changes.")
        }
    }

    @ViewBuilder private var accessChoices: some View {
        ForEach(CalendarSelection.WriteAccess.allCases, id: \.self) { access in
            Text(access.title).tag(access)
        }
    }

    private func toggleExpanded(_ source: String) {
        if expandedAccounts.contains(source) {
            expandedAccounts.remove(source)
        } else {
            expandedAccounts.insert(source)
        }
    }

    private var showsNewCalendars: Binding<Bool> {
        Binding(
            get: { selection.showsNewCalendars },
            set: { newValue in
                selection.setShowsNewCalendars(
                    newValue,
                    existing: accounts.flatMap(\.calendars).map(\.calendarIdentifier)
                )
                store.selection = selection
            }
        )
    }

    private func binding(for calendar: EKCalendar) -> Binding<Bool> {
        Binding(
            get: { selection.isSelected(calendar.calendarIdentifier) },
            set: { newValue in
                selection.setSelected(newValue, for: calendar.calendarIdentifier)
                store.selection = selection
            }
        )
    }

    private func reload() {
        selection = store.selection
        accounts = load()
    }
}

/// An account in the Calendar pane: a chevron, the account's name, and how many of its calendars are on.
///
/// The whole row is one button, so a click anywhere on it expands or collapses the account,
/// and with keyboard navigation on, Tab reaches it and Space presses it.
/// VoiceOver reads it as one button with the account's name,
/// the count, and whether it is expanded.
private struct AccountRow: View {
    let name: String
    let selectedCount: Int
    let totalCount: Int
    let isExpanded: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .frame(width: 12)
                Text(name)
                Spacer()
                Text("\(selectedCount) of \(totalCount)")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            // Without a shape, the space between the name and the count doesn't take clicks.
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // The label replaces the button's combined text, so VoiceOver reads the count once.
        .accessibilityLabel(name)
        .accessibilityValue(
            "\(selectedCount) of \(totalCount) selected, \(isExpanded ? "expanded" : "collapsed")"
        )
    }
}

extension CalendarSelection.WriteAccess {
    /// The choice's name in Settings.
    fileprivate var title: String {
        switch self {
        case .readOnly: "Read Only"
        case .createdByIMCP: "Created by iMCP+"
        case .all: "All Events"
        }
    }
}
