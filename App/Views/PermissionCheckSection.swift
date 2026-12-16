import AppKit
import SwiftUI

/// The part of General settings that checks every service that is on and asks for what it is missing.
struct PermissionCheckSection: View {
    let model: PermissionCheckModel

    var body: some View {
        Section {
            LabeledContent {
                Button("Check Permissions") { Task { await model.check() } }
                    .disabled(model.isWorking)
            } label: {
                RowLabel(title: "Access", subtitle: summary) {
                    SettingsIcon(
                        symbol: "checkmark.shield.fill",
                        color: model.missing?.isEmpty == false ? .orange : .green
                    )
                }
            }

            ForEach(model.missing ?? []) { requirement in
                PermissionRow(
                    name: requirement.name,
                    status: "Missing",
                    kind: .attention,
                    detail: requirement.detail
                ) {
                    switch model.action(for: requirement) {
                    case .none:
                        EmptyView()
                    case .ask:
                        Button("Allow…") { run { await model.ask(for: requirement) } }
                            .disabled(model.isWorking)
                            .accessibilityLabel("Allow access for \(requirement.name)")
                    case .openSettings(let url):
                        Button("Open Settings") { _ = NSWorkspace.shared.open(url) }
                            .accessibilityLabel("Open System Settings for \(requirement.name)")
                    }
                }
            }

            if askable > 1 {
                LabeledContent {
                    Button("Allow All…") { run { await model.askForAll() } }
                        .disabled(model.isWorking)
                } label: {
                    Text("Ask for everything, one at a time")
                }
            }
        } header: {
            Text("Permissions")
        }
        .task { await model.check() }
        // Coming back from System Settings is when an answer can have changed.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await model.check() }
        }
    }

    private var askable: Int {
        (model.missing ?? []).count { model.action(for: $0) == .ask }
    }

    private var summary: String {
        guard let missing = model.missing else { return "Checking the services that are on" }
        switch missing.count {
        case 0: return "Every service that is on has what it needs"
        case 1: return "1 thing is missing"
        default: return "\(missing.count) things are missing"
        }
    }

    /// Settings goes behind other windows when a prompt closes, so bring it back.
    private func run(_ action: @escaping @MainActor () async -> Void) {
        Task {
            await action()
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}
