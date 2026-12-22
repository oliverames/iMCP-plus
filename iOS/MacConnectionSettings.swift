import SwiftUI
import UIKit

/// Enter the Mac's `/mcp` address and an iMCP access token so the Siri tools can
/// reach the Mac. The values are stored in the Keychain and never shown again.
struct MacConnectionSection: View {
    @State private var endpoint = MacEndpoint.load()
    @State private var isPaired = PhoneCredentials.load() != nil
    @State private var urlText = ""
    @State private var tokenText = ""
    @State private var error: String?
    @State private var saved = false
    @State private var isEditing = false
    @State private var confirmingRemoval = false
    @State private var findsMacItems = MacEntityIndex.isEnabled
    @State private var macItemsSummary = "Lets Siri find your Mac's notes and contacts by name."

    var body: some View {
        Section {
            if let endpoint, !isEditing {
                RowLabel(title: "Connects to", subtitle: endpoint.url.absoluteString) {
                    SettingsIcon(symbol: "point.3.connected.trianglepath.dotted", color: .green)
                }
                if saved {
                    Text("Saved. The Siri tools can reach the Mac now.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Button("Change…") { edit(endpoint) }
                Button("Remove…", role: .destructive) { confirmingRemoval = true }
                    .confirmationDialog(
                        "Remove this address and its access token?",
                        isPresented: $confirmingRemoval,
                        titleVisibility: .visible
                    ) {
                        Button("Remove", role: .destructive) { clear() }
                    } message: {
                        Text(
                            isPaired
                                ? "Siri then uses the Mac you paired."
                                : "Siri can't reach your Mac until you pair it or add an address again."
                        )
                    }
            } else if isEditing || !isPaired {
                TextField("https://imcp.dev/mcp", text: $urlText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                SecureField(
                    "Access token",
                    text: $tokenText,
                    prompt: Text(endpoint == nil ? "Access token (imcp_…)" : "Keep current token")
                )
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                Button("Save") { save() }
                    .disabled(
                        urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || (endpoint == nil
                                && tokenText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    )
                if isEditing {
                    Button("Cancel", role: .cancel) { stopEditing() }
                }
                if let error {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
            }
            if isPaired || endpoint != nil {
                Toggle(isOn: $findsMacItems) {
                    Text("Find Mac Notes and Contacts")
                    Text(macItemsSummary)
                }
                .onChange(of: findsMacItems) { _, on in
                    UserDefaults.standard.set(on, forKey: MacEntityIndex.enabledKey)
                    Task {
                        if on {
                            try? await MacEntityIndex.refresh(force: true)
                        } else {
                            await MacEntityIndex.removeAll()
                        }
                        await loadMacItemsSummary()
                    }
                }
                .task { await loadMacItemsSummary() }
            }
        } header: {
            if !isPaired { Text("Mac Connection") }
        } footer: {
            Text(
                isPaired
                    ? "To let Siri make changes after you confirm them, turn on \"Siri can make changes\" for this \(UIDevice.current.model) in iMCP+ on your Mac, under Settings > iPhone & iPad."
                    : "Enter the Mac address and an access token from iMCP+ on your Mac (Settings > Advanced), or pair from the Mac tab. The token stays in the Keychain and is only sent to that Mac."
            )
        }
    }

    /// How many of the Mac's notes and contacts this device keeps for Siri.
    private func loadMacItemsSummary() async {
        let held = await MacEntityStore.shared.load()
        guard findsMacItems, held.refreshedAt != nil else {
            macItemsSummary =
                "Lets Siri find your Mac's notes and contacts by name. Titles, folders, names, phone numbers, and email addresses stay on this \(UIDevice.current.model)."
            return
        }
        macItemsSummary =
            "\(held.notes.count) notes and \(held.contacts.count) contacts from your Mac, kept on this \(UIDevice.current.model) for Siri. Note text stays on the Mac."
    }

    private func save() {
        let url = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = tokenText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = URL(string: url) else {
            error = "Enter a full https:// address."
            return
        }
        // The token is a bearer credential: plain http only where the traffic stays local or on the tailnet.
        if let problem = MobileLink.bearerEndpointProblem(parsed) {
            error = problem
            return
        }
        // The saved token is never shown, so an empty field keeps it, but only for the server it was given to.
        let savedToken = endpoint.flatMap { Self.isSameServer($0.url, parsed) ? $0.token : nil }
        guard let token = token.isEmpty ? savedToken : token else {
            error = "Enter the access token for this address."
            return
        }
        let value = MacEndpoint(url: parsed, token: token)
        do {
            try value.save()
            endpoint = value
            stopEditing()
            saved = true
        } catch {
            self.error = error.localizedDescription
        }
    }

    private static func isSameServer(_ one: URL, _ other: URL) -> Bool {
        func server(_ url: URL) -> [String] {
            let scheme = url.scheme?.lowercased() ?? ""
            let port = url.port ?? (scheme == "https" ? 443 : 80)
            return [scheme, url.host()?.lowercased() ?? "", String(port)]
        }
        return server(one) == server(other)
    }

    /// The saved address stays in use until Save.
    private func edit(_ endpoint: MacEndpoint) {
        urlText = endpoint.url.absoluteString
        saved = false
        isEditing = true
    }

    private func stopEditing() {
        isEditing = false
        urlText = ""
        tokenText = ""
        error = nil
    }

    private func clear() {
        MacEndpoint.delete()
        endpoint = nil
        saved = false
        stopEditing()
    }
}
