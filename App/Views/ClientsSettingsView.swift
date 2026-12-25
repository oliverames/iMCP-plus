import AppKit
import SwiftUI

/// The Clients tab: the AI apps that connect to iMCP, and the ones it trusts.
struct ClientsSettingsView: View {
    @ObservedObject var serverController: ServerController
    @ObservedObject private var oauthConnections: OAuthConnectionsModel
    @AppStorage("settingsPane") private var tab = SettingsPane.clients
    @State private var isConfirmingRemoveAll = false
    @State private var expanded: Set<String> = []
    /// Read again after Claude Desktop or Claude Code is set up.
    @State private var setupRevision = 0
    @State private var isClaudeDesktopConfigured = false
    @State private var isClaudeCodeConfigured = false
    /// The approved apps that haven't loaded the current tool list.
    @State private var outdatedGrants: Set<UUID> = []

    init(serverController: ServerController) {
        self.serverController = serverController
        self.oauthConnections = serverController.oauthConnections
    }

    var body: some View {
        let trustedClients = serverController.trustedClients
        let legacyNames = serverController.legacyTrustedClientNames
        let publicURL = serverController.activePublicURLs.first?.url

        Form {
            Section {
                // Cloud apps can't connect without a public address, so the way to get one comes first.
                if publicURL == nil, let problem = serverController.remoteAccessProblem {
                    LabeledContent {
                        Button("Open Remote Access") { tab = .remoteAccess }
                    } label: {
                        RowLabel(title: "Remote access is down", subtitle: problem.reason, subtitleLines: 4) {
                            SettingsIcon(symbol: "exclamationmark.triangle.fill", color: .red)
                        }
                    }
                } else if publicURL == nil, serverController.hub.identity == nil {
                    LabeledContent {
                        Button("Set Up Remote Access…") { tab = .remoteAccess }
                    } label: {
                        RowLabel(
                            title: "Cloud apps need a public address",
                            subtitle: "Apps on the web reach this Mac through it"
                        ) {
                            SettingsIcon(symbol: "network", color: .orange)
                        }
                    }
                }
                ForEach(KnownClient.all) { client in
                    clientRow(client, publicURL: publicURL)
                }
                if let publicURL {
                    ExpandableRow(name: "Connector address", isExpanded: expansion(of: "connectorAddress")) {
                        HStack {
                            RowLabel(title: "Connector address", subtitle: publicURL) {
                                SettingsIcon(symbol: "link", color: .teal)
                            }
                            Spacer(minLength: 8)
                            CopyButton(accessibilityName: "Copy connector address", text: publicURL)
                        }
                    } content: {
                        Text(
                            "Copy this address. In your AI app, add a custom connector and paste it. The first time the app connects, iMCP+ asks once to allow it."
                        )
                        .font(.callout)
                        .padding(.vertical, 4)
                    }
                }
            }

            Section {
                if trustedClients.isEmpty && legacyNames.isEmpty {
                    EmptyRow(symbol: "checkmark.shield", text: "No trusted apps yet")
                }
                ForEach(trustedClients) { client in
                    TrustedAppRow(client: client) {
                        serverController.removeTrustedClient(client)
                    }
                }
                ForEach(legacyNames, id: \.self) { name in
                    LabeledContent {
                        Button("Remove") { serverController.removeLegacyTrustedClient(name) }
                    } label: {
                        RowLabel(title: name, subtitle: "Needs approval again") {
                            ClientIdentityIcon(name: name) {
                                SettingsIcon(symbol: "questionmark.app.fill", color: .gray)
                            }
                        }
                    }
                }
                if !trustedClients.isEmpty || !legacyNames.isEmpty {
                    Button("Remove All…", role: .destructive) { isConfirmingRemoveAll = true }
                }
            } header: {
                Text("Trusted Apps")
            }

            if !oauthConnections.grants.isEmpty || oauthConnections.storageError != nil {
                ConnectedOAuthAppsSection(
                    model: oauthConnections,
                    services: serverController.computedServiceConfigs.map(ServiceAccessList.Item.init)
                )
            }
        }
        .formStyle(.grouped)
        .task {
            while !Task.isCancelled {
                outdatedGrants = await serverController.outdatedToolLists()
                try? await Task.sleep(for: .seconds(5))
            }
        }
        .navigationTitle("AI Apps")
        .task(id: setupRevision) {
            let (desktop, code) = await Task.detached(priority: .utility) {
                (ClaudeDesktop.isConfigured, ClaudeCode.isConfigured)
            }.value
            isClaudeDesktopConfigured = desktop
            isClaudeCodeConfigured = code
        }
        .alert("Remove all trusted apps?", isPresented: $isConfirmingRemoveAll) {
            Button("Remove All", role: .destructive) {
                serverController.resetTrustedClients()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Each app asks again the next time it connects.")
        }
    }

    // MARK: Rows

    private func clientRow(_ client: KnownClient, publicURL: String?) -> some View {
        return ExpandableRow(name: client.name, isExpanded: expansion(of: client.id)) {
            HStack(spacing: 10) {
                ClientLogo(client: client)
                VStack(alignment: .leading, spacing: 2) {
                    Text(client.name)
                    clientStatus(client, hasAddress: publicURL != nil)
                }
                Spacer(minLength: 8)
                clientAction(client, publicURL: publicURL)
            }
        } content: {
            VStack(alignment: .leading, spacing: 8) {
                Text(client.steps)
                if hasOutdatedTools(client) {
                    Text("To load the latest tools, refresh or reconnect iMCP+ in the app's connector settings.")
                }
            }
            .font(.callout)
            .padding(.vertical, 4)
        }
    }

    @ViewBuilder
    private func clientStatus(_ client: KnownClient, hasAddress: Bool) -> some View {
        switch client.kind {
        case .onThisMac:
            if isSetUp(client) {
                StatusBadge(text: "Set up", kind: .good, symbol: "checkmark")
            } else {
                StatusBadge(text: "Not set up")
            }
        case .cloud:
            let grant = grant(for: client)
            let hub = serverController.hub
            let status = CloudAppStatus(
                isApproved: grant != nil,
                hasAddress: hasAddress,
                isInHub: hub.identity != nil,
                // This Mac's own address counts in hasAddress.
                isHubServing: hub.serving != nil && hub.serving != hub.identity?.node
            )
            HStack(spacing: 6) {
                switch status {
                case .connected: StatusBadge(text: "Connected", kind: .good, symbol: "checkmark")
                case .approved: StatusBadge(text: "Connected")
                case .unreachable:
                    StatusBadge(
                        text: "Can't reach this Mac",
                        kind: .attention,
                        symbol: "exclamationmark.triangle.fill"
                    )
                case .notConnected: StatusBadge(text: "Not connected")
                case .needsAddress: StatusBadge(text: "Needs address", kind: .attention)
                }
                if let grant {
                    Text(
                        hasOutdatedTools(client)
                            ? "Hasn't loaded the latest tools"
                            : grant.lastUsedAt.map { $0.formatted(.relative(presentation: .named)) } ?? "Not used yet"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func hasOutdatedTools(_ client: KnownClient) -> Bool {
        client.kind == .cloud && grant(for: client).map { outdatedGrants.contains($0.id) } == true
    }

    @ViewBuilder
    private func clientAction(_ client: KnownClient, publicURL: String?) -> some View {
        switch client.kind {
        case .onThisMac:
            Button(isSetUp(client) ? "Set Up Again" : "Set Up") {
                if client == .claudeDesktop {
                    ClaudeDesktop.showConfigurationPanel()
                } else {
                    ClaudeCode.showConfigurationPanel()
                }
                setupRevision += 1
            }
        case .cloud:
            // Without an address there is nothing to copy; the row's badge and the first row say why.
            if let publicURL {
                CopyButton(
                    title: "Copy Address",
                    accessibilityName: "Copy address for \(client.name)",
                    text: publicURL
                )
            }
        }
    }

    private func isSetUp(_ client: KnownClient) -> Bool {
        switch client {
        case .claudeDesktop: isClaudeDesktopConfigured
        case .claudeCode: isClaudeCodeConfigured
        default: false
        }
    }

    /// The approved cloud app that belongs to this client, if there is one.
    private func grant(for client: KnownClient) -> OAuthGrant? {
        oauthConnections.grants
            .filter { $0.knownClient == client }
            .max { ($0.lastUsedAt ?? $0.createdAt) < ($1.lastUsedAt ?? $1.createdAt) }
    }

    private func expansion(of id: String) -> Binding<Bool> {
        Binding(
            get: { expanded.contains(id) },
            set: { isExpanded in
                if isExpanded { expanded.insert(id) } else { expanded.remove(id) }
            }
        )
    }
}

/// The cloud apps that the owner approved, with what each may use and a button to end it.
struct ConnectedOAuthAppsSection: View {
    @ObservedObject var model: OAuthConnectionsModel
    let services: [ServiceAccessList.Item]
    @State private var expanded: Set<UUID> = []
    @State private var appToRevoke: OAuthGrant?
    @State private var revokeError: String?
    @State private var accessError: String?

    var body: some View {
        Section {
            if let error = model.storageError {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
            }
            ForEach(model.grants) { grant in
                ExpandableRow(name: grant.displayName, isExpanded: expansion(of: grant.id)) {
                    HStack(spacing: 8) {
                        RowLabel(title: grant.displayName, subtitle: subtitle(of: grant)) { icon(of: grant) }
                        Spacer(minLength: 8)
                        Picker("Access for \(grant.displayName)", selection: readOnly(of: grant)) {
                            Text("Read and write").tag(false)
                            Text("Read only").tag(true)
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                } content: {
                    VStack(alignment: .leading, spacing: 12) {
                        ServiceAccessList(items: services, services: chosenServices(of: grant), columns: 2)
                        Button("Revoke…", role: .destructive) { appToRevoke = grant }
                    }
                    .padding(.vertical, 4)
                }
            }
        } header: {
            Text("Connected Cloud Apps")
        }
        .confirmationDialog(
            "Revoke “\(appToRevoke?.displayName ?? "")”?",
            isPresented: Binding(get: { appToRevoke != nil }, set: { if !$0 { appToRevoke = nil } }),
            presenting: appToRevoke
        ) { grant in
            Button("Revoke", role: .destructive) {
                do {
                    try model.revoke(grant.id)
                } catch {
                    revokeError = "\(error.localizedDescription) The app can't connect until iMCP+ saves the change."
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("The app loses access right away.")
        }
        .alert(
            "Couldn't change the app's access",
            isPresented: Binding(get: { accessError != nil }, set: { if !$0 { accessError = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(accessError ?? "")
        }
        .alert(
            "Couldn't revoke the app",
            isPresented: Binding(get: { revokeError != nil }, set: { if !$0 { revokeError = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(revokeError ?? "")
        }
    }

    private func subtitle(of grant: OAuthGrant) -> String {
        let used =
            grant.lastUsedAt.map { "Used \($0.formatted(.relative(presentation: .named)))" } ?? "Not used yet"
        return "\(grant.servicesSummary(known: Set(services.map(\.id)))) · \(used)"
    }

    @ViewBuilder
    private func icon(of grant: OAuthGrant) -> some View {
        if let known = grant.knownClient {
            ClientLogo(client: known)
        } else {
            ClientIdentityIcon(name: grant.displayName) {
                SettingsIcon(symbol: "cloud.fill", color: .teal)
            }
        }
    }

    private func expansion(of id: UUID) -> Binding<Bool> {
        Binding(
            get: { expanded.contains(id) },
            set: { if $0 { expanded.insert(id) } else { expanded.remove(id) } }
        )
    }

    private func readOnly(of grant: OAuthGrant) -> Binding<Bool> {
        Binding(
            get: { grant.isReadOnly },
            set: { readOnly in change { try model.setReadOnly(readOnly, for: grant.id) } }
        )
    }

    private func chosenServices(of grant: OAuthGrant) -> Binding<Set<String>?> {
        Binding(
            get: { model.services(of: grant) },
            set: { services in change { try model.setServices(services, for: grant.id) } }
        )
    }

    private func change(_ body: () throws -> Void) {
        do {
            try body()
        } catch {
            accessError = error.localizedDescription
        }
    }
}
