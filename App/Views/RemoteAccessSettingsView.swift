import AppKit
import SwiftUI
import UniformTypeIdentifiers
import UserNotifications

/// The Remote Access tab: how AI apps and your devices reach this Mac from outside.
/// It shares the Setup Assistant's choices and checklists.
struct RemoteAccessSettingsView: View {
    @ObservedObject var serverController: ServerController
    @ObservedObject private var cloudflare: CloudflareTunnelController
    /// The Setup Assistant's model, which holds the chosen way and its live checklist state.
    @StateObject private var remote: OnboardingModel

    @State private var isConfirmingTailscaleLogOut = false
    @State private var isConfirmingCloudflareLogOut = false
    @State private var isChangingCloudflareAddress = false
    @State private var isShowingTailscaleSignIn = false
    @State private var domainRefresh = DomainRefresh.idle
    @StateObject private var tailscaleAccess = TailscaleAccessController()

    private enum DomainRefresh {
        case idle, running, done, failed
    }

    init(serverController: ServerController) {
        self.serverController = serverController
        self.cloudflare = serverController.cloudflareTunnel
        _remote = StateObject(
            wrappedValue: OnboardingModel(
                mode: .finishSetup,
                serverController: serverController,
                isEnabled: Binding(
                    get: { UserDefaults.standard.object(forKey: "isEnabled") as? Bool ?? true },
                    set: { UserDefaults.standard.set($0, forKey: "isEnabled") }
                )
            )
        )
    }

    var body: some View {
        Form {
            // A Mac that joined a hub (Oliver's own Macs, through the dev bootstrap) is reached through it.
            // Everyone else starts with Tailscale, and can use their own Cloudflare domain instead.
            if serverController.hub.identity != nil {
                HubSettingsSection(hub: serverController.hub, cloudflare: cloudflare)
            } else if remote.remoteSelection == .cloudflare {
                cloudflareSection
                Section {
                    Button("Use Tailscale Instead") { remote.choose(.funnel) }
                }
                publicAddressSection
                codingAgentSection
                advancedJoinHubSection
            } else {
                tailscaleSection
                publicAddressSection
                codingAgentSection
                advancedSection
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Remote Access")
        .onAppear {
            remote.reset(mode: .finishSetup)
            #if DEBUG
                // Screenshots show a way's checklist without turning anything on.
                if let raw = UserDefaults.standard.string(forKey: "debugRemoteSelection"),
                    let choice = RemoteChoice.allCases.first(where: { String(describing: $0) == raw })
                {
                    remote.remoteSelection = choice
                }
            #endif
            cloudflare.refreshEnvironment()
        }
        .onDisappear { remote.windowWillClose() }
        .sheet(isPresented: $isShowingTailscaleSignIn) {
            TailscaleSignInSheet(remote: remote, serverController: serverController) {
                isShowingTailscaleSignIn = false
            }
        }
        .alert("Log out of Tailscale?", isPresented: $isConfirmingTailscaleLogOut) {
            Button("Log Out", role: .destructive) {
                serverController.logOutOfRemoteAccess()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your devices can't connect until iMCP+ logs in again.")
        }
        .alert("Log out of Cloudflare?", isPresented: $isConfirmingCloudflareLogOut) {
            Button("Log Out", role: .destructive) {
                cloudflare.logOut()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This stops the tunnel and removes the saved sign-in.")
        }
    }

    // MARK: Tailscale

    /// Tailscale is the default way in: iMCP+ joins the person's tailnet as its own device, and Funnel gives it a
    /// public https address that cloud apps can reach. Tailscale's free Personal plan covers it.
    private var tailscaleSection: some View {
        Section {
            switch serverController.remoteAccessState {
            case .running(let endpoint):
                RowLabel(title: "Tailscale is on", subtitle: "iMCP+ is a device on your tailnet") {
                    SettingsIcon(symbol: "lock.shield", color: .indigo)
                }
                if let expires = endpoint.signInExpires, expires < Date.now.addingTimeInterval(14 * 24 * 3600) {
                    Label(
                        "Your Tailscale sign-in ends on \(expires.formatted(date: .long, time: .omitted)). Devices can't connect after that until you sign in again.",
                        systemImage: "calendar.badge.exclamationmark"
                    )
                    .foregroundStyle(.secondary)
                }
                if remote.remoteSelection == .funnel, endpoint.funnelCapabilityGranted == false {
                    FunnelACLGuidanceView(ipv4Address: endpoint.ipv4Address)
                    TailscaleAutoEnable(access: tailscaleAccess, target: endpoint.ipv4Address, compact: true)
                        .onChange(of: tailscaleAccess.phase) {
                            if tailscaleAccess.phase == .done {
                                serverController.refreshRemoteMobileConfiguration()
                            }
                        }
                }
                Toggle(
                    isOn: Binding(
                        get: { remote.remoteSelection == .funnel },
                        set: { remote.choose($0 ? .funnel : .tailscale) }
                    )
                ) {
                    RowLabel(
                        title: "Public address with Funnel",
                        subtitle: "Lets cloud apps like Claude on the web reach this Mac"
                    ) {
                        SettingsIcon(symbol: "globe", color: .blue)
                    }
                }
                // Without the permission, the guidance above already says what to do.
                if remote.remoteSelection == .funnel, endpoint.funnelCapabilityGranted != false,
                    case .failed(let reason) = endpoint.funnel
                {
                    LabeledContent {
                        if let url = TailscaleEnablementLink.url(in: reason) {
                            Button("Open Tailscale") { remote.openTailscalePage(url) }
                        } else {
                            Button("Try Again") { serverController.restartRemoteAccessNode() }
                        }
                    } label: {
                        RowLabel(title: "The public address didn't turn on", subtitle: reason, subtitleLines: 6) {
                            SettingsIcon(symbol: "exclamationmark.triangle.fill", color: .red)
                        }
                    }
                }
                logOutOfTailscaleButton
            case .needsApproval:
                RowLabel(title: "Waiting for approval", subtitle: "An admin of your tailnet needs to approve iMCP+") {
                    SettingsIcon(symbol: "hourglass", color: .orange)
                }
                logOutOfTailscaleButton
            case .starting:
                tailscaleProgress("Connecting to Tailscale…")
            case .loggingOut:
                tailscaleProgress("Signing out…")
            case .failed(let reason):
                LabeledContent {
                    Button("Try Again") { serverController.restartRemoteAccessNode() }
                } label: {
                    RowLabel(title: "Tailscale couldn't connect", subtitle: reason, subtitleLines: 6) {
                        SettingsIcon(symbol: "exclamationmark.triangle.fill", color: .red)
                    }
                }
                logOutOfTailscaleButton
            case .off, .needsLogin:
                LabeledContent {
                    Button("Sign In…") { isShowingTailscaleSignIn = true }
                        .buttonStyle(.borderedProminent)
                } label: {
                    RowLabel(
                        title: "Sign in with Tailscale",
                        subtitle: "Reach this Mac from your other devices and from cloud apps"
                    ) {
                        SettingsIcon(symbol: "person.badge.key.fill", color: .indigo)
                    }
                }
            }
        } header: {
            Text("Tailscale")
        } footer: {
            Text("iMCP+ joins your tailnet as its own device. Tailscale's free Personal plan covers it.")
        }
    }

    private func tailscaleProgress(_ title: String) -> some View {
        LabeledContent {
            ProgressView().controlSize(.small)
        } label: {
            RowLabel(title: title) {
                SettingsIcon(symbol: "lock.shield", color: .gray)
            }
        }
    }

    private var logOutOfTailscaleButton: some View {
        Button {
            isConfirmingTailscaleLogOut = true
        } label: {
            RowLabel(title: "Log out of Tailscale…") {
                SettingsIcon(symbol: "rectangle.portrait.and.arrow.right", color: .red)
            }
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder private var publicAddressSection: some View {
        if let url = serverController.activePublicURLs.first?.url {
            Section {
                LabeledContent {
                    CopyButton(accessibilityName: "Copy connector address", text: url)
                } label: {
                    RowLabel(title: "Connector address", subtitle: url) {
                        SettingsIcon(symbol: "link", color: .teal)
                    }
                }
            } header: {
                Text("Public Address")
            }
        }
    }

    private var codingAgentSection: some View {
        Section {
            ForEach(RemoteSetupInstructions.allCases, id: \.self) { instructions in
                LabeledContent {
                    CopyButton(
                        accessibilityName: "Copy \(instructions.title) instructions",
                        text: instructions.text
                    )
                } label: {
                    RowLabel(title: "\(instructions.title) instructions") {
                        SettingsIcon(symbol: "terminal", color: .gray)
                    }
                }
            }
        } header: {
            Text("Set Up with a Coding Agent")
        } footer: {
            Text("Paste these into the coding agent you use, and it walks you through the setup.")
        }
    }

    private var advancedSection: some View {
        Section {
            DisclosureGroup("Advanced") {
                LabeledContent {
                    Button("Set Up…") { remote.choose(.cloudflare) }
                } label: {
                    RowLabel(
                        title: "Use your own Cloudflare domain",
                        subtitle: "A public address on a domain in your Cloudflare account, through a Cloudflare Tunnel"
                    ) {
                        SettingsIcon(symbol: "cloud.fill", color: .orange)
                    }
                }
                JoinHubInlineControls(hub: serverController.hub)
            }
        }
    }

    private var advancedJoinHubSection: some View {
        Section {
            DisclosureGroup("Advanced") {
                JoinHubInlineControls(hub: serverController.hub)
            }
        }
    }

    // MARK: Cloudflare

    private var cloudflareSection: some View {
        Section {
            CloudflareChecklistView(
                cloudflare: cloudflare,
                compact: true,
                showsAddressFields: isChangingCloudflareAddress
            )

            ForEach(cloudflare.legacyHostnames, id: \.self) { host in
                LabeledContent {
                    Button("Stop Serving") { cloudflare.stopServingLegacyHostname(host) }
                } label: {
                    RowLabel(title: "Old address", subtitle: "\(host) still works for connectors set up with it") {
                        SettingsIcon(symbol: "clock.arrow.circlepath", color: .gray)
                    }
                }
            }

            if cloudflare.account != nil {
                // The account's actions share one menu, as a paired device's do, so the row stays calm.
                // Changing the address shows its own two buttons until it's done.
                LabeledContent {
                    if isChangingCloudflareAddress, case .connected = cloudflare.state {
                        HStack {
                            Button("Cancel") {
                                if !cloudflare.configuredHostname.isEmpty {
                                    cloudflare.hostnameDraft = cloudflare.configuredHostname
                                }
                                isChangingCloudflareAddress = false
                            }
                            Button("Update and Reconnect") {
                                isChangingCloudflareAddress = false
                                Task { await cloudflare.provisionAndConnect() }
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(!isHostnameDirty)
                        }
                    } else {
                        Menu {
                            if case .connected = cloudflare.state {
                                Button("Change Address…") { isChangingCloudflareAddress = true }
                            }
                            Button("Refresh Domains") { Task { await refreshDomains() } }
                                .disabled(domainRefresh == .running)
                            Divider()
                            Button("Log Out of Cloudflare…", role: .destructive) {
                                isConfirmingCloudflareLogOut = true
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .accessibilityLabel("Cloudflare account actions")
                    }
                } label: {
                    RowLabel(title: "Cloudflare account", subtitle: accountStatus) {
                        SettingsIcon(symbol: "person.crop.circle.fill", color: .orange)
                    }
                }
            }
        } header: {
            Text("Cloudflare Tunnel")
        } footer: {
            Text(
                "iMCP+ creates one tunnel and one address on your domain, and nothing else. Turning it off stops the tunnel on this Mac; you can delete the tunnel and DNS record in Cloudflare."
            )
        }
    }

    private var accountStatus: String {
        switch domainRefresh {
        case .idle: "Signed in"
        case .running: "Refreshing domains…"
        case .done: "Signed in, domains updated"
        case .failed: "Couldn't refresh the domains. Try again."
        }
    }

    private func refreshDomains() async {
        domainRefresh = .running
        domainRefresh = await cloudflare.refreshZones() ? .done : .failed
        // The result is about this refresh, so it doesn't stay for whatever happens to the account later.
        try? await Task.sleep(for: .seconds(8))
        if domainRefresh != .running { domainRefresh = .idle }
    }

    private var isHostnameDirty: Bool {
        guard let zone = cloudflare.selectedZone,
            let resolved = CloudflareTunnelController.resolvedHostname(
                input: cloudflare.hostnameDraft,
                zoneName: zone.name
            )
        else { return false }
        return resolved != cloudflare.configuredHostname
    }
}

extension ServerController {
    /// The way into this Mac that is turned on and failed, if one did.
    var remoteAccessProblem: RemoteAccessProblem? {
        RemoteAccessProblem.find(
            isTunnelOn: cloudflareTunnel.isEnabled,
            tunnel: cloudflareTunnel.state,
            isTailscaleOn: isRemoteAccessEnabled,
            isFunnelOn: isRemoteAccessFunnelEnabled,
            tailscale: remoteAccessState
        )
    }
}

extension RemoteAccessServer.State {
    var endpoint: String? {
        if case .running(let endpoint) = self { endpoint.url } else { nil }
    }
}

/// Shows a copyable Tailscale ACL `nodeAttrs` snippet when the node lacks the `funnel` capability.
private struct FunnelACLGuidanceView: View {
    let ipv4Address: String
    @Environment(\.openURL) private var openURL

    private var snippet: String {
        FunnelPolicy.tailscaleNodeAttrsSnippet(ipv4Address: ipv4Address)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Tailscale must allow public addresses for this Mac", systemImage: "exclamationmark.triangle.fill")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.orange)
            HStack {
                CopyButton(title: "Copy Policy Snippet", text: snippet)
                Button("Open Tailscale Policy…") {
                    if let url = URL(string: "https://login.tailscale.com/admin/acls/file") {
                        openURL(url)
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }
}

/// The hub at the shared address: where connectors and the iPhone connect, which Mac serves them now, and each Mac
/// in the order they serve, with its nickname. Each Mac's menu renames it, pauses it, moves it, or forgets it.
/// The arrangement is kept by the hub, so every Mac shows the same. Trust is per Mac: another Mac's settings and
/// approvals are taken only once this Mac trusts its signing key.
private struct HubSettingsSection: View {
    @ObservedObject var hub: HubController
    @ObservedObject var cloudflare: CloudflareTunnelController

    @State private var renaming: String?
    @State private var nickname = ""
    @State private var forgetting: String?
    @State private var trusting: String?
    @State private var isConfirmingLeaveHub = false
    /// The key shown when Trust was pressed, which is the only key that Trust pins.
    @State private var trustingKey: String?
    /// The server being dragged and the live preview order while dragging.
    @State private var draggingSource: String?
    @State private var dragOrder: [String]?

    var body: some View {
        Section {
            if let identity = hub.identity {
                let address = FunnelPolicy.publicURL(host: identity.hubHost)
                LabeledContent {
                    CopyButton(accessibilityName: "Copy connector address", text: address)
                } label: {
                    RowLabel(title: "Connector address", subtitle: address) {
                        SettingsIcon(symbol: "link", color: .teal)
                    }
                }
                RowLabel(title: "Serving now", subtitle: servingText(identity)) {
                    SettingsIcon(symbol: "arrow.triangle.branch", color: .blue)
                }
                if let code = hub.joinCode {
                    LabeledContent {
                        CopyButton(accessibilityName: "Copy join details", text: code)
                    } label: {
                        RowLabel(title: "Join details", subtitle: "Add another of your Macs to this hub with them") {
                            SettingsIcon(symbol: "plus.circle.fill", color: .teal)
                        }
                    }
                }
                if isManuallyJoined(identity) {
                    Button {
                        isConfirmingLeaveHub = true
                    } label: {
                        RowLabel(title: "Leave Hub…") {
                            SettingsIcon(symbol: "rectangle.portrait.and.arrow.right", color: .red)
                        }
                    }
                    .buttonStyle(.plain)
                    .alert("Leave this hub?", isPresented: $isConfirmingLeaveHub) {
                        Button("Leave Hub", role: .destructive) { hub.leaveHub() }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text(
                            "This Mac stops syncing with the hub and forgets its hub key. The other Macs keep serving."
                        )
                    }
                }
            }
            if let error = hub.lastError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
        } header: {
            Text(hub.identity?.hubHost ?? "Hub")
        } footer: {
            Text(
                "AI apps and your iPhone connect to this address. Whichever of your Macs answers serves them, "
                    + "and the Macs share settings and app approvals."
            )
        }
        if let identity = hub.identity {
            let sources = dragOrder ?? hub.sourceOrder
            Section {
                ForEach(Array(sources.enumerated()), id: \.element) { index, source in
                    Group {
                        if source == "ios" {
                            iosRow(index: index, count: sources.count)
                        } else {
                            macRow(source, identity: identity, index: index, count: sources.count)
                        }
                    }
                    .opacity(draggingSource == source ? 0.45 : 1)
                    .onDrag {
                        draggingSource = source
                        dragOrder = hub.sourceOrder
                        return NSItemProvider(object: source as NSString)
                    }
                    .onDrop(
                        of: [.plainText],
                        delegate: ServerReorderDropDelegate(
                            target: source,
                            dragging: $draggingSource,
                            order: $dragOrder,
                            commit: { newOrder in
                                Task {
                                    await hub.setSourceOrder(newOrder)
                                    if draggingSource == nil { dragOrder = nil }
                                }
                            }
                        )
                    )
                }
            } header: {
                Text("Servers")
            } footer: {
                Text(
                    "The first server that is available answers AI apps. Drag to change the order. "
                        + "A paused server answers only if every Mac is paused."
                )
            }
            .task(id: draggingSource) {
                guard draggingSource != nil else { return }
                var sawMouseDown = false
                while !Task.isCancelled, draggingSource != nil {
                    if NSEvent.pressedMouseButtons != 0 {
                        sawMouseDown = true
                    } else if sawMouseDown {
                        // Give performDrop time to commit before treating the drag as cancelled.
                        try? await Task.sleep(for: .milliseconds(300))
                        if !Task.isCancelled, draggingSource != nil, NSEvent.pressedMouseButtons == 0 {
                            withAnimation(.easeInOut(duration: 0.15)) {
                                draggingSource = nil
                                dragOrder = nil
                            }
                        }
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
            .alert("Rename Mac", isPresented: isRenaming) {
                TextField("Name", text: $nickname)
                Button("Rename") {
                    if let node = renaming { Task { await hub.rename(node, to: nickname) } }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Leave it empty to use \(renaming ?? "its") name.")
            }
            .alert(
                "Forget \(forgetting.map(hub.macs.name(for:)) ?? "this Mac")?",
                isPresented: isForgetting
            ) {
                Button("Forget", role: .destructive) {
                    if let node = forgetting { Task { await hub.forget(node) } }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(
                    "The hub stops sending it requests and drops its approvals, and this Mac stops trusting its key. "
                        + "If it is still running, it stays paused until you resume it."
                )
            }
            .alert(
                "Trust \(trusting.map(hub.macs.name(for:)) ?? "this Mac")?",
                isPresented: isTrusting
            ) {
                Button("Trust") {
                    if let node = trusting, let key = trustingKey {
                        Task { await hub.trust(node, expectedKey: key) }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(trustMessage(trusting, key: trustingKey))
            }
            if !hub.peers.isEmpty {
                Section {
                    ForEach(hub.peers) { peer in
                        RowLabel(
                            title: hub.macs.name(for: peer.node),
                            subtitle: "\(peer.node).\(identity.domain), \(otherServerStatus(peer))"
                        ) {
                            SettingsIcon(
                                symbol: "desktopcomputer",
                                color: hub.serving == peer.node ? .green : .gray
                            )
                        }
                    }
                } header: {
                    Text("Other Servers")
                }
            }
        }
    }

    @ViewBuilder
    private func macRow(_ node: String, identity: HubIdentity, index: Int, count: Int) -> some View {
        let isThisMac = node == identity.node
        let paused = hub.macs.isPaused(node)
        LabeledContent {
            HStack {
                if !isThisMac && needsTrust(node) {
                    Button("Trust…") {
                        trustingKey = hub.peers.first { $0.node == node }?.signingKey
                        trusting = node
                    }
                }
                Menu {
                    Button("Rename…") {
                        nickname = hub.macs.nicknames[node] ?? ""
                        renaming = node
                    }
                    Button(paused ? "Resume Serving" : "Pause Serving") {
                        Task { await hub.setPaused(node, !paused) }
                    }
                    Divider()
                    Button("Move Up") { Task { await hub.move(node, by: -1) } }
                        .disabled(index == 0)
                    Button("Move Down") { Task { await hub.move(node, by: 1) } }
                        .disabled(index == count - 1)
                    if !isThisMac {
                        Divider()
                        Toggle(
                            "Tell me when this Mac goes offline",
                            isOn: Binding(
                                get: { hub.macsReportedOffline.contains(node) },
                                set: { reports in
                                    hub.setReportsOffline(node, reports)
                                    guard reports else { return }
                                    Task {
                                        _ = try? await UNUserNotificationCenter.current()
                                            .requestAuthorization(options: [.alert, .sound, .badge])
                                    }
                                }
                            )
                        )
                        Divider()
                        Button("Forget…", role: .destructive) { forgetting = node }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("Actions for \(hub.macs.name(for: node))")
                if count > 1 {
                    dragHandle
                }
            }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                RowLabel(title: hub.macs.name(for: node), subtitle: macStatus(node, identity: identity, paused: paused))
                {
                    SettingsIcon(
                        symbol: isThisMac ? "laptopcomputer" : "desktopcomputer",
                        color: paused
                            ? .gray : (macHealthy(node, identity: identity) && !needsTrust(node) ? .green : .orange)
                    )
                }
                Group {
                    if isThisMac, case .failed(let reason) = cloudflare.state {
                        Text("The tunnel failed. \(reason)")
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let key = macKey(node, identity: identity) {
                        HStack(spacing: 6) {
                            Text("Key").foregroundStyle(.secondary)
                            Text(key).monospaced().textSelection(.enabled)
                            CopyButton(accessibilityName: "Copy the key of \(hub.macs.name(for: node))", text: key)
                                .buttonStyle(.link)
                        }
                    }
                }
                .font(.caption)
                // Under the title, past the row's icon.
                .padding(.leading, 42)
            }
        }
    }

    /// The iOS app as a server: its tools ride the Mac the phone is connected to, so there is
    /// nothing to rename or forget, only to pause and to order.
    @ViewBuilder
    private func iosRow(index: Int, count: Int) -> some View {
        let paused = hub.macs.isPaused("ios")
        LabeledContent {
            HStack(spacing: 8) {
                Menu {
                    Button(paused ? "Resume Serving" : "Pause Serving") {
                        Task { await hub.setPaused("ios", !paused) }
                    }
                    Divider()
                    Button("Move Up") { Task { await hub.moveSource("ios", by: -1) } }
                        .disabled(index == 0)
                    Button("Move Down") { Task { await hub.moveSource("ios", by: 1) } }
                        .disabled(index == count - 1)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("Actions for iOS App")
                if count > 1 {
                    dragHandle
                }
            }
        } label: {
            RowLabel(
                title: "iOS App",
                subtitle: paused
                    ? hub.serving.map { "Paused. \(hub.macs.name(for: $0)) answers instead" } ?? "Paused"
                    : "Paired iPhone or iPad tools, through the Mac it is connected to"
            ) {
                SettingsIcon(symbol: "iphone", color: paused ? .gray : .green)
            }
        }
    }

    private var dragHandle: some View {
        Image(systemName: "line.3.horizontal")
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(.tertiary)
            .frame(width: 20, height: 24)
            .contentShape(Rectangle())
            .help("Drag to reorder")
            .accessibilityHidden(true)
    }

    private var isRenaming: Binding<Bool> {
        Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })
    }

    private var isForgetting: Binding<Bool> {
        Binding(get: { forgetting != nil }, set: { if !$0 { forgetting = nil } })
    }

    private var isTrusting: Binding<Bool> {
        Binding(get: { trusting != nil }, set: { if !$0 { trusting = nil } })
    }

    private func trust(of node: String) -> HubPeerTrust? {
        hub.peers.first { $0.node == node }?.trust
    }

    /// A Mac whose key this Mac doesn't trust, so its settings and approvals aren't taken.
    private func needsTrust(_ node: String) -> Bool {
        switch trust(of: node) {
        case .notTrusted, .keyChanged: true
        default: false
        }
    }

    private func trustMessage(_ node: String?, key: String?) -> String {
        let check = "Check that this matches the key shown for This Mac in iMCP+ on that Mac."
        guard let node, let key else { return check }
        let fingerprint = HubSigning.fingerprint(key)
        if hub.trustStore.pins[node] != nil {
            return
                "Its key changed to \(fingerprint). Trust the new key only if you reset iMCP+ on that Mac. \(check)"
        }
        return "Its key is \(fingerprint). \(check) iMCP+ then shares settings and app approvals with it."
    }

    /// How this Mac came to trust `node`'s key.
    private func trustedText(_ node: String) -> String? {
        guard hub.trustStore.pins[node] != nil else { return nil }
        return switch hub.trustStore.origins[node] {
        case .automatic: "trusted automatically on first use"
        case .owner: "trusted by you"
        case nil: "trusted"
        }
    }

    /// The fingerprint of a Mac's key, to compare with what that Mac shows for itself.
    private func macKey(_ node: String, identity: HubIdentity) -> String? {
        if node == identity.node { return hub.signingPublicKey.map(HubSigning.fingerprint) }
        switch trust(of: node) {
        case .notTrusted(let fingerprint), .keyChanged(let fingerprint): return fingerprint
        default: return hub.trustStore.pins[node].map(HubSigning.fingerprint)
        }
    }

    private func macHealthy(_ node: String, identity: HubIdentity) -> Bool {
        if node == identity.node { return hub.lastError == nil && cloudflare.state.activeURL != nil }
        return isRecent(hub.peers.first { $0.node == node }?.lastSeen)
    }

    /// This Mac's tunnel and sync, or when another Mac was seen and whether it is trusted.
    /// The address comes last, since it is the part to lose when the line is too long.
    private func macStatus(_ node: String, identity: HubIdentity, paused: Bool) -> String {
        var parts: [String] = []
        if paused { parts.append("Paused") }
        if node == identity.node {
            parts.append("This Mac")
            switch cloudflare.state {
            case .connected: parts.append("tunnel up")
            case .failed: parts.append("tunnel down")
            case .off: parts.append("tunnel off")
            default: parts.append("tunnel starting")
            }
            if let synced = hub.lastSync {
                parts.append("synced \(synced.formatted(.relative(presentation: .named)))")
            }
            parts.append(identity.nodeHost)
        } else {
            parts.append(seenText(hub.peers.first { $0.node == node }?.lastSeen))
            switch trust(of: node) {
            case .notTrusted: parts.append("not trusted")
            case .keyChanged: parts.append("its key changed, not trusted")
            case .noKey: parts.append("not trusted until iMCP+ is updated on it")
            case .trusted: if let text = trustedText(node) { parts.append(text) }
            case nil: break
            }
            if hub.macs.name(for: node) != node { parts.append(node) }
        }
        return parts.joined(separator: ", ")
    }

    /// A Mac that joined by a join code, rather than through the dev bootstrap's domain.
    private func isManuallyJoined(_ identity: HubIdentity) -> Bool {
        identity.domain != FunnelPolicy.normalizedHost(DevBootstrap.cloudflareNodeDomain ?? "")
    }

    private func otherServerStatus(_ peer: HubController.PeerStatus) -> String {
        if hub.serving == peer.node { return "Serving now" }
        if hub.macs.isPaused(peer.node) { return "Paused" }
        if let lastSeen = peer.lastSeen {
            return "Last seen \(lastSeen.formatted(.relative(presentation: .named)))"
        }
        return "Not seen"
    }

    private func servingText(_ identity: HubIdentity) -> String {
        guard let serving = hub.serving else { return "Not known yet" }
        let name = hub.macs.name(for: serving)
        return serving == identity.node ? "This Mac (\(name))" : name
    }

    private func isRecent(_ date: Date?) -> Bool {
        guard let date else { return false }
        return Date().timeIntervalSince(date) < 30
    }

    private func seenText(_ date: Date?) -> String {
        guard let date else { return "Not seen" }
        return isRecent(date) ? "Up" : "Last seen \(date.formatted(.relative(presentation: .named)))"
    }
}

/// Live drag-to-reorder delegate for the Hub `Servers` list.
private struct ServerReorderDropDelegate: DropDelegate {
    let target: String
    @Binding var dragging: String?
    @Binding var order: [String]?
    let commit: ([String]) -> Void

    func dropEntered(info: DropInfo) {
        guard let dragging, let current = order,
            let updated = HubController.reorderedSources(current, moving: dragging, to: target)
        else { return }
        withAnimation(.easeInOut(duration: 0.15)) {
            order = updated
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        let finalOrder = order
        dragging = nil
        if let finalOrder {
            commit(finalOrder)
        } else {
            order = nil
        }
        return true
    }
}

/// Joining a hub with a join code copied from a Mac that is in it, tucked inside Advanced.
private struct JoinHubInlineControls: View {
    @ObservedObject var hub: HubController

    @State private var code = ""
    @State private var macName = ""
    @State private var isJoining = false

    var body: some View {
        TextField("Join code", text: $code)
        TextField("Mac name (optional)", text: $macName)
        LabeledContent {
            Button("Join Hub") {
                isJoining = true
                let name = macName.trimmingCharacters(in: .whitespacesAndNewlines)
                Task {
                    _ = await hub.join(code: code, name: name.isEmpty ? nil : name)
                    isJoining = false
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(isJoining || code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } label: {
            RowLabel(
                title: "Join a Hub",
                subtitle: "Copy join details from another Mac in Settings to share settings and app approvals"
            ) {
                SettingsIcon(symbol: "link.circle.fill", color: .indigo)
            }
        }
        if isJoining {
            Label("Joining…", systemImage: "hourglass")
                .foregroundStyle(.secondary)
        }
        if let error = hub.lastError {
            Label(error, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
        }
    }
}

/// The sheet that signs iMCP+ in to Tailscale and turns on Funnel, step by step.
private struct TailscaleSignInSheet: View {
    @ObservedObject var remote: OnboardingModel
    @ObservedObject var serverController: ServerController
    let done: () -> Void
    @StateObject private var tailscaleAccess = TailscaleAccessController()

    private var activeFunnelURL: String? {
        if case .running(let endpoint) = serverController.remoteAccessState,
            case .active(let url) = endpoint.funnel
        {
            return url
        }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                SettingsIcon(symbol: "person.badge.key.fill", color: .indigo)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Sign In with Tailscale").font(.title3.bold())
                    Text("iMCP+ joins your tailnet as its own device, and Funnel gives it a public address.")
                        .foregroundStyle(.secondary)
                }
            }
            TailscaleChecklistView(
                inputs: remote.tailscaleInputs,
                openTailscalePage: remote.openTailscalePage,
                getSignInLink: { serverController.restartRemoteAccessNode() }
            )
            if case .running(let endpoint) = serverController.remoteAccessState,
                endpoint.funnelCapabilityGranted != true,
                activeFunnelURL == nil
            {
                TailscaleAutoEnable(access: tailscaleAccess, target: endpoint.ipv4Address, compact: true)
                    .onChange(of: tailscaleAccess.phase) {
                        if tailscaleAccess.phase == .done {
                            serverController.refreshRemoteMobileConfiguration()
                        }
                    }
            }
            if let url = activeFunnelURL {
                HStack {
                    Label("Public address ready", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Spacer()
                    CopyButton(title: "Copy Address", text: url)
                }
            } else {
                Text("No Tailscale account? Signing in creates one on the free Personal plan.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                if activeFunnelURL != nil {
                    Button("Done", action: done)
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button("Done", action: done)
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .frame(width: 480)
        .onAppear {
            // Signing in starts with Tailscale and Funnel on; the checklist follows what's left to do.
            if remote.currentRemoteChoice != .funnel { remote.choose(.funnel) }
        }
    }
}
