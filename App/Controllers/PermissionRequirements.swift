import AVFoundation
import CoreLocation
import Foundation

extension PermissionRequirement {
    /// What the services that are on need. Building the list asks for nothing.
    @MainActor
    static func all(for configs: [ServiceConfig]) -> [PermissionRequirement] {
        configs.filter { $0.binding.wrappedValue }.flatMap { config -> [PermissionRequirement] in
            switch config.service {
            case is AlarmsService, is DeviceService, is HealthService:
                // These depend on a paired device, which the iPhone & iPad pane covers.
                return []
            case is FilesService:
                return sharedFolders(config)
            case is HomeService:
                return home(config)
            case is MailService:
                return [service(config)] + automation(.mail, for: config)
            case is NotesService:
                return [service(config)] + automation(.notes, for: config)
            default:
                return [service(config)]
            }
        }
    }

    @MainActor
    private static func service(_ config: ServiceConfig) -> PermissionRequirement {
        let pane = privacyPane(for: config.service)
        let isSafari = config.service is SafariService
        return PermissionRequirement(
            id: config.id,
            serviceID: config.id,
            name: config.name,
            detail: isSafari
                ? "Needs Full Disk Access to read bookmarks, history and iCloud Tabs"
                : pane == nil ? "Needs access to its folder" : "Needs permission from macOS",
            settingsURL: pane.map(privacyURL),
            canAsk: !isSafari,
            isMet: { await config.isActivated },
            // A refusal leaves the service on, so it stays in the list. Turning it off is the person's choice.
            ask: { try? await config.service.activate() }
        )
    }

    /// Folders shared with the Files tools whose grant no longer works.
    @MainActor
    private static func sharedFolders(_ config: ServiceConfig) -> [PermissionRequirement] {
        FilesRootStore.shared.statuses().filter { $0.state == .needsReAdd }.map { folder in
            PermissionRequirement(
                id: "\(config.id)/\(folder.name)",
                serviceID: config.id,
                name: "\(config.name): \(folder.name)",
                detail: "Remove this folder in Files settings and add it again",
                canAsk: false,
                isMet: {
                    !FilesRootStore.shared.statuses().contains { $0.name == folder.name && $0.state == .needsReAdd }
                }
            )
        }
    }

    @MainActor
    private static func home(_ config: ServiceConfig) -> [PermissionRequirement] {
        guard HomeService.shared.state() != .notBundled else { return [] }
        return [
            PermissionRequirement(
                id: config.id,
                serviceID: config.id,
                name: config.name,
                detail: "Needs permission from macOS",
                settingsURL: privacyURL("Privacy_HomeKit"),
                isMet: {
                    guard HomeService.shared.state() == .registered else { return false }
                    // A helper that doesn't answer is the iMCP+ Helper pane's problem, not a missing permission.
                    guard let status = try? await HomeService.shared.homeKitStatus() else { return true }
                    return status.access != .denied && status.access != .notRequested
                },
                ask: { _ = try? await HomeService.shared.activateAskingUser() }
            )
        ]
    }

    /// macOS asks for Automation by itself the first time, so only a refusal counts as missing.
    @MainActor
    private static func automation(
        _ target: EnginePermission.AutomationTarget,
        for config: ServiceConfig
    ) -> [PermissionRequirement] {
        let permission = EnginePermission.automation(target)
        return [
            PermissionRequirement(
                id: permission.name,
                serviceID: config.id,
                name: permission.name,
                detail: "Needs permission from macOS",
                settingsURL: permission.settingsURL,
                canAsk: false,
                isMet: { await SystemPermissions.state(of: permission) != .denied }
            )
        ]
    }

    private static func privacyPane(for service: any Service) -> String? {
        switch service {
        case is CalendarService: "Privacy_Calendars"
        case is CaptureService: "Privacy_Camera"
        case is ContactsService: "Privacy_Contacts"
        case is LocationService, is MapsService: "Privacy_LocationServices"
        case is MusicService: "Privacy_Media"
        case is PhotosService: "Privacy_Photos"
        case is RemindersService: "Privacy_Reminders"
        case is SafariService: "Privacy_AllFiles"
        default: nil
        }
    }

    static func privacyURL(_ pane: String) -> URL {
        URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!
    }
}

extension ServiceEnableFailure {
    /// What macOS refuses this service, or nil when the failure is something else:
    /// a folder that can't be read, or a prompt that nobody answered.
    @MainActor
    static func refusal(for service: any Service, after error: any Error) -> Refusal? {
        func refusal(_ subject: String, _ pane: String) -> Refusal {
            Refusal(subject: subject, settingsURL: PermissionRequirement.privacyURL(pane))
        }
        switch service {
        case is CaptureService:
            if isRefused(.video) { return refusal("the camera", "Privacy_Camera") }
            if isRefused(.audio) { return refusal("the microphone", "Privacy_Microphone") }
            return refusal("screen recording", "Privacy_ScreenCapture")
        case is ContactsService: return refusal("Contacts", "Privacy_Contacts")
        case is HomeService:
            return error as? HomeService.SetupError == .accessDenied ? refusal("Home", "Privacy_HomeKit") : nil
        case is LocationService, is MapsService:
            let status = CLLocationManager().authorizationStatus
            return status == .denied || status == .restricted
                ? refusal("Location", "Privacy_LocationServices") : nil
        case is PhotosService: return refusal("Photos", "Privacy_Photos")
        default: return nil
        }
    }

    private static func isRefused(_ mediaType: AVMediaType) -> Bool {
        let status = AVCaptureDevice.authorizationStatus(for: mediaType)
        return status == .denied || status == .restricted
    }
}
