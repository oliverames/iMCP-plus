import Foundation
import OSLog

/// Submits the helper's own job to launchd, on a Mac where macOS refuses to register it.
///
/// macOS treats a job that launchd loads from a plist as a service and refuses it a window,
/// which HomeKit needs. It treats a submitted job as an app, like the one that `SMAppService` submits.
/// The Mac Catalyst SDK has no `SMJobSubmit`, so this finds it at runtime.
enum HelperJob {
    private static let log = Logger.service("helper.job")

    /// Returns whether launchd took the job. It ends when the person logs out.
    static func submit() -> Bool {
        typealias Submit =
            @convention(c) (CFString, CFDictionary, UnsafeRawPointer?, UnsafeMutablePointer<Unmanaged<CFError>?>?) ->
            Bool
        guard let executable = Bundle.main.executablePath,
            let framework = dlopen(
                "/System/Library/Frameworks/ServiceManagement.framework/ServiceManagement",
                RTLD_LAZY
            ),
            let function = dlsym(framework, "SMJobSubmit"),
            let domain = dlsym(framework, "kSMDomainUserLaunchd")
        else {
            log.error("Can't find what submits the helper's job.")
            return false
        }
        let app = HomeHelperIdentity.appBundleIdentifier(helperBundleIdentifier: Bundle.main.bundleIdentifier)
        let job = HomeHelperIdentity.submittedJob(appBundleIdentifier: app, helperExecutable: executable)
        var error: Unmanaged<CFError>?
        let isSubmitted = unsafeBitCast(function, to: Submit.self)(
            domain.load(as: Unmanaged<CFString>.self).takeUnretainedValue(),
            job as CFDictionary,
            nil,
            &error
        )
        if !isSubmitted {
            let reason = error?.takeRetainedValue().localizedDescription ?? "unknown error"
            log.error("launchd refused the helper's job: \(reason, privacy: .public)")
        }
        return isSubmitted
    }
}
