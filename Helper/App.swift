import OSLog
import SwiftUI
import UIKit

@main
enum HelperMain {
    @MainActor
    static func main() {
        switch HelperRole.current {
        case .agent:
            // launchd's agent serves iMCP and runs the privileged work without UIKit.
            // macOS gives a process that launchd starts no window scene, and HomeKit needs one,
            // so Home goes to the HomeKit host (see `HelperRole`). Without UIKit this copy never
            // checks in with LaunchServices, which then starts the host as a new app.
            HelperRuntime.shared.startAgent()
            dispatchMain()
        case .homeKitHost:
            // Before UIKit starts, so that the agent can reach the host while the window opens.
            HelperRuntime.shared.startHomeKitHost()
            HelperApp.main()
        }
    }
}

/// iMCP Helper is a UIKit app with one window that nobody can see or click.
/// HomeKit refused a value read and accessory identification from a helper that had no window,
/// likely because it counts a process without a visible scene as running in the background.
/// Whether this window changes that isn't confirmed.
/// iMCP's Settings show the helper's status, so the window shows nothing.
/// launchd starts the helper for its Mach service, and it answers iMCP over XPC until launchd ends it.
struct HelperApp: App {
    @UIApplicationDelegateAdaptor(HelperAppDelegate.self) private var delegate

    init() {
        // Before UIKit makes the window, so that it never shows.
        HelperWindow.concealEveryWindow()
    }

    /// The window keeps its default size. Forcing it to a point made AppKit lay it out
    /// again and again until it raised an exception, and an invisible window's size doesn't matter.
    var body: some Scene {
        WindowGroup {
            Color.clear
                .accessibilityHidden(true)
                .onAppear { HelperWindow.concealScenes() }
        }
    }
}

/// Tells `HelperWindow` when UIKit has launched.
final class HelperAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        HelperWindow.applicationDidLaunch()
        return true
    }
}

@MainActor
final class HelperRuntime {
    static let shared = HelperRuntime()

    /// Made only in the HomeKit host, so that the agent never touches HomeKit.
    private lazy var homeKit = HomeKitBackend()
    /// What `status()` over XPC reports.
    private let published = HelperPublishedStatus()
    private var listener: HelperXPCListener?
    private var hostLink: HomeKitHostLink?
    private var hostConnection: HomeKitHostConnection?
    private let log = Logger.service("helper")

    /// launchd's agent: serves iMCP over XPC, runs the privileged work itself,
    /// and hands the Home calls to the HomeKit host, which it starts when they need it.
    func startAgent() {
        let link = HomeKitHostLink()
        link.resume()
        hostLink = link
        do {
            let listener = try HelperXPCListener(exported: AgentXPCService(link: link))
            listener.resume()
            self.listener = listener
        } catch {
            // Without a listener iMCP can't ask, and says that the helper didn't answer.
            log.error("iMCP Helper failed: \(homeErrorMessage(error), privacy: .public)")
        }
        // Once Home access was asked for, start the host now, so that the first Home call doesn't wait for it.
        if HomeAccessGate.isRequested(in: .standard) { link.prepareHost() }
    }

    /// The HomeKit host: this app started by LaunchServices, which gives it a window scene, so HomeKit serves it.
    /// It checks in with the agent and serves the Home calls that the agent hands it.
    func startHomeKitHost() {
        let gate = makeHomeAccessGate()
        homeKit.store.onAccessChange = { [weak gate] in gate?.accessChanged() }
        // Before the agent can ask, so that the first status that iMCP reads is right.
        gate.start()
        // Home calls reach HomeKit after the helper's window is on screen.
        let backend = WindowEnsuringBackend(base: homeKit) { await HelperWindow.ensureOnScreen() }
        // The service keeps the gate, which asks for Home access when iMCP says that the person did.
        let service = HelperXPCService(
            dispatcher: HomeToolDispatcher(backend: backend),
            status: published
        ) { await gate.request() }
        do {
            let connection = try HomeKitHostConnection(exported: service)
            connection.start()
            hostConnection = connection
        } catch {
            log.error("iMCP Helper's HomeKit host failed: \(homeErrorMessage(error), privacy: .public)")
        }
    }

    /// Loads HomeKit once the person has asked for Home access in iMCP.
    private func makeHomeAccessGate() -> HomeAccessGate {
        let store = homeKit.store
        let published = published
        return HomeAccessGate(
            defaults: .standard,
            homeKit: .init(
                load: { try await store.ensureLoaded() },
                access: { store.access },
                message: { homeErrorMessage($0) }
            ),
            publish: { access, ready, detail in published.set(access: access, ready: ready, detail: detail) }
        )
    }
}
