import AppKit
import EventKit
import Speech

/// Reads and asks for the permissions that iMCP Helper's engines need, from iMCP itself.
enum SystemPermissions {
    static func state(of permission: EnginePermission) async -> PermissionState {
        switch permission {
        case .fullDiskAccess:
            return hasFullDiskAccess() ? .granted : .denied
        case .reminders:
            switch EKEventStore.authorizationStatus(for: .reminder) {
            case .fullAccess, .authorized: return .granted
            case .notDetermined: return .notDetermined
            default: return .denied
            }
        case .speechRecognition:
            switch SFSpeechRecognizer.authorizationStatus() {
            case .authorized: return .granted
            case .notDetermined: return .notDetermined
            default: return .denied
            }
        case .automation(let target):
            guard isRunning(target) else { return .notChecked }
            guard let status = await AutomationPermission.shared.status(of: target.rawValue) else { return .notChecked }
            return PermissionState(automationStatus: status) ?? .notChecked
        }
    }

    /// Shows the macOS prompt for a permission that wasn't decided yet.
    static func request(_ permission: EnginePermission) async throws {
        switch permission {
        case .fullDiskAccess:
            // macOS has no prompt for it.
            break
        case .reminders:
            _ = try await EKEventStore().requestFullAccessToReminders()
        case .speechRecognition:
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                SFSpeechRecognizer.requestAuthorization { @Sendable _ in continuation.resume() }
            }
        case .automation(let target):
            try await requestAutomation(target)
        }
    }

    /// Whether the Notes database opens. It is only opened, never read.
    private static func hasFullDiskAccess() -> Bool {
        let path = FileManager.userHomeDirectoryURL
            .appendingPathComponent("Library/Group Containers/group.com.apple.notes/NoteStore.sqlite")
            .path
        let descriptor = open(path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        close(descriptor)
        return true
    }

    private static func isRunning(_ target: EnginePermission.AutomationTarget) -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: target.rawValue).isEmpty
    }

    /// macOS answers only while the target runs, so this holds it open through ``AppLauncher``,
    /// which opens it hidden when it isn't running and closes it again afterwards.
    private static func requestAutomation(_ target: EnginePermission.AutomationTarget) async throws {
        do {
            try await AppLauncher.shared.withApp(target.rawValue) {
                // An app that just opened can take a moment to receive Apple events.
                var status = await askForAutomation(target)
                for _ in 0 ..< 20 where PermissionState(automationStatus: status) == .notChecked {
                    try await Task.sleep(for: .milliseconds(250))
                    status = await askForAutomation(target)
                }
                switch PermissionState(automationStatus: status) {
                case .granted, .denied, .notDetermined: return
                case .notChecked, nil:
                    throw AutomationError(
                        message: "macOS couldn't ask to control \(target.appName) (error \(status)). Try again."
                    )
                }
            }
        } catch is LiveAppWorkspace.NotInstalled {
            throw AutomationError(message: "\(target.appName) isn't installed.")
        }
    }

    /// The call blocks while macOS shows its prompt, so it runs off the main thread, with no time limit.
    private static func askForAutomation(_ target: EnginePermission.AutomationTarget) async -> OSStatus {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: AutomationPermission.determine(target.rawValue, asking: true))
            }
        }
    }

    private struct AutomationError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }
}
