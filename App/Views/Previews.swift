import Sparkle
import SwiftUI

// Previews build a ServerController, which starts iMCP's network manager.
// They keep the server off (`isEnabled` is false) and don't toggle services.

#Preview("Menu") {
    // A native menu renders its items in a list here, not as a real menu.
    VStack(alignment: .leading) {
        ContentView(
            serverManager: ServerController(),
            isEnabled: .constant(false),
            updater: SPUStandardUpdaterController(
                startingUpdater: false,
                updaterDelegate: nil,
                userDriverDelegate: nil
            ).updater
        )
    }
    .padding()
}

#Preview("Settings") {
    SettingsView(serverController: ServerController(), isMenuBarExtraInserted: true, updater: nil)
}

#Preview("General") {
    GeneralSettingsView(serverController: ServerController(), isMenuBarExtraInserted: true, updater: nil)
        .frame(width: 500, height: 300)
}

#Preview("AI Apps") {
    ClientsSettingsView(serverController: ServerController())
        .frame(width: 500, height: 560)
}

#Preview("Remote Access") {
    RemoteAccessSettingsView(serverController: ServerController())
        .frame(width: 500, height: 560)
}

#Preview("Service") {
    let controller = ServerController()
    if let config = controller.computedServiceConfigs.first {
        ServiceSettingsView(serverController: controller, config: config)
            .frame(width: 500, height: 560)
    }
}

#Preview("Set Up iMCP+") {
    let controller = ServerController()
    OnboardingView(
        model: OnboardingModel(mode: .firstRun, serverController: controller, isEnabled: .constant(false))
    )
}

#if DEBUG
    #Preview("Remote Access, failed") {
        let controller = ServerController()
        RemoteAccessSettingsView(serverController: controller)
            .frame(width: 500, height: 560)
            .onAppear { controller.debugShowTailscale("failed") }
    }

    #Preview("Remote Access, no public address") {
        let controller = ServerController()
        RemoteAccessSettingsView(serverController: controller)
            .frame(width: 500, height: 560)
            .onAppear { controller.debugShowTailscale("funnelfailed") }
    }

    #Preview("Service, refused") {
        let controller = ServerController()
        if let config = controller.computedServiceConfigs.first(where: { $0.service is CaptureService }) {
            ServiceSettingsView(serverController: controller, config: config)
                .frame(width: 500, height: 560)
                .onAppear {
                    controller.debugShowEnableFailure(
                        ServiceEnableFailure(
                            serviceID: config.id,
                            message:
                                "macOS blocked access to the camera, microphone, or screen. Allow iMCP+ in System Settings.",
                            settingsURL: URL(string: "x-apple.systempreferences:")
                        )
                    )
                }
        }
    }

    #Preview("Rows") {
        Form {
            Section {
                LabeledContent {
                    HStack {
                        StatusBadge(text: "Connected", kind: .good, symbol: "checkmark")
                        StatusBadge(text: "Needs approval", kind: .attention)
                        StatusBadge(text: "Failed", kind: .bad)
                        StatusBadge(text: "Off")
                    }
                } label: {
                    Text("Badges")
                }
                LabeledContent {
                    CopyButton(text: "")
                } label: {
                    RowLabel(
                        title: "One line",
                        subtitle:
                            "A sentence that is longer than the row is wide keeps its start and shows in full on hover"
                    ) {
                        SettingsIcon(symbol: "link", color: .teal)
                    }
                }
                LabeledContent {
                    CopyButton(title: "Copy Address", text: "")
                } label: {
                    RowLabel(
                        title: "Several lines",
                        subtitle:
                            "A reason that must be read here wraps onto as many lines as it needs, up to the limit",
                        subtitleLines: 6
                    ) {
                        SettingsIcon(symbol: "exclamationmark.triangle.fill", color: .red)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 500)
    }
#endif
