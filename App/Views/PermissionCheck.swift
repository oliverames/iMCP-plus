import Foundation
import Observation

/// Something that a service needs before its tools work: a folder grant or a macOS permission.
struct PermissionRequirement: Identifiable {
    let id: String
    /// The service that needs it, which can need several things.
    let serviceID: String
    /// The service or permission, as Settings names it.
    let name: String
    /// What is missing, said under the name.
    let detail: String
    /// The Privacy & Security pane that lists it, or nil for a folder, which only the app can ask for.
    var settingsURL: URL?
    /// Whether the app can show a prompt for it. Full Disk Access has none.
    var canAsk = true
    /// Reads the state. It never shows a prompt.
    let isMet: @MainActor () async -> Bool
    /// Shows the folder picker or the macOS prompt.
    var ask: @MainActor () async -> Void = {}
}

/// Finds the services that are on without the access they need.
///
/// A service's switch says only that the person turned it on. A folder grant can disappear later,
/// such as when macOS makes the app's container again, and every call then fails while the switch stays on.
@MainActor
@Observable
final class PermissionCheckModel {
    /// What is missing, in the order the services are listed. Nil until the first check.
    private(set) var missing: [PermissionRequirement]?
    private(set) var isWorking = false
    /// What was asked for and is still missing. macOS shows its prompt only once, so these need System Settings.
    private(set) var refused: Set<String> = []

    private let requirements: @MainActor () -> [PermissionRequirement]

    init(requirements: @escaping @MainActor () -> [PermissionRequirement]) {
        self.requirements = requirements
    }

    /// What one service is missing. Empty until the first check.
    func missing(for serviceID: String) -> [PermissionRequirement] {
        (missing ?? []).filter { $0.serviceID == serviceID }
    }

    enum Action: Equatable {
        case ask
        case openSettings(URL)
        /// The detail says what to do.
        case none
    }

    func action(for requirement: PermissionRequirement) -> Action {
        if let url = requirement.settingsURL, !requirement.canAsk || refused.contains(requirement.id) {
            return .openSettings(url)
        }
        return requirement.canAsk ? .ask : .none
    }

    /// Reads everything again. It asks for nothing.
    func check() async {
        guard !isWorking else { return }
        await read()
    }

    func ask(for requirement: PermissionRequirement) async {
        await ask(for: [requirement])
    }

    /// Asks for everything that can be asked for, one after another, so prompts don't cover each other.
    func askForAll() async {
        await ask(for: (missing ?? []).filter { action(for: $0) == .ask })
    }

    private func ask(for requirements: [PermissionRequirement]) async {
        guard !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        for requirement in requirements {
            // An earlier answer can cover this one, as Location does for Maps.
            if await requirement.isMet() { continue }
            await requirement.ask()
            if await !requirement.isMet() { refused.insert(requirement.id) }
        }
        await read()
    }

    private func read() async {
        var found: [PermissionRequirement] = []
        for requirement in requirements() where await !requirement.isMet() {
            found.append(requirement)
        }
        refused.formIntersection(found.map(\.id))
        missing = found
    }
}

/// Why a service that the person turned on went back to off.
struct ServiceEnableFailure: Equatable, Identifiable {
    /// What macOS blocks, and where the person can allow it.
    struct Refusal: Equatable {
        let subject: String
        let settingsURL: URL
    }

    let serviceID: String
    let message: String
    /// The pane of System Settings that can allow it, or nil when macOS didn't refuse anything.
    var settingsURL: URL?

    var id: String { serviceID }

    /// Runs a service's `activate`. A service that fails goes back to off, with a reason unless the person said no.
    /// `refusal` is read after the failure, because macOS may have asked in between.
    static func activating(
        serviceID: String,
        name: String,
        refusal: (any Error) -> Refusal?,
        activate: () async throws -> Void
    ) async -> (isOn: Bool, failure: ServiceEnableFailure?) {
        do {
            try await activate()
            return (true, nil)
        } catch {
            if error is CancellationError || (error as? any DeclinableError)?.isDeclined == true {
                return (false, nil)
            }
            guard let refusal = refusal(error) else {
                return (
                    false,
                    ServiceEnableFailure(
                        serviceID: serviceID,
                        message: "\(name) didn’t turn on. \(error.localizedDescription)"
                    )
                )
            }
            return (
                false,
                ServiceEnableFailure(
                    serviceID: serviceID,
                    message: "macOS blocked access to \(refusal.subject). Allow iMCP+ in System Settings.",
                    settingsURL: refusal.settingsURL
                )
            )
        }
    }
}
