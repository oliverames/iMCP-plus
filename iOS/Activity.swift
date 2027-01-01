import Foundation
import OSLog
import SwiftUI

/// Stores synced Mac tool-call activity events on the iPhone or iPad.
///
/// Persisted in Application Support (never in the App Group container,
/// avoiding shared-container file locks while iOS suspends the app).
@MainActor
final class PhoneActivityStore: ObservableObject {
    static let shared = PhoneActivityStore()
    nonisolated static let maxEvents = 500

    private static let log = Logger(subsystem: "co.dododo.iMCP.iOS", category: "activity")

    private static let lastCheckedDefaultsKey = "activity.lastChecked"

    @Published private(set) var events: [MobileActivityEvent] = []
    /// When this device last heard from a Mac with activity history enabled (sync or check-in).
    @Published private(set) var lastChecked: Date? =
        MobileAppGroup.defaults.object(forKey: PhoneActivityStore.lastCheckedDefaultsKey) as? Date

    private let url: URL?
    private let maxEvents: Int
    private var history = MobileActivityHistory() {
        didSet { events = history.events }
    }
    /// Whether the saved history has been read. A launch while the phone is locked can't read it,
    /// and saving before it has been read would replace the history with what arrived since.
    private var loaded = false

    init(
        url: URL? = try? MobileAppGroup.supportDirectory().appendingPathComponent("activity.json"),
        maxEvents: Int = PhoneActivityStore.maxEvents
    ) {
        self.url = url
        self.maxEvents = max(1, maxEvents)
        load()
    }

    /// Highest received/cleared sequence per Mac source, reported in `mobile_status` so Macs can
    /// reconcile stale acknowledgement watermarks automatically.
    var highestBySource: [String: Int64] {
        loadIfNeeded()
        return history.highestBySource
    }

    /// Throws when the events couldn't be saved, such as while the phone is locked. The Mac sends events
    /// until they are acknowledged, so acknowledging unsaved ones would lose them when iOS ends the app.
    func sync(_ request: MobileActivitySyncRequest) throws -> MobileActivitySyncResponse {
        let acked = history.add(request, limit: maxEvents)
        guard save() else { throw MobileError("The activity history can't be saved right now.") }
        noteChecked()
        return MobileActivitySyncResponse(ackedSequence: acked)
    }

    /// Notes that the connected Mac checked in with activity history enabled.
    func noteChecked(at date: Date = Date()) {
        lastChecked = date
        MobileAppGroup.defaults.set(date, forKey: Self.lastCheckedDefaultsKey)
    }

    func clear() {
        loadIfNeeded()
        history.clear()
        save()
    }

    func reset() {
        history = MobileActivityHistory()
        lastChecked = nil
        MobileAppGroup.defaults.removeObject(forKey: Self.lastCheckedDefaultsKey)
        if let url {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// The history is shown only in the app, but the Mac can send activity while the phone is locked,
    /// in the grace period after the app leaves the screen. A file that is protected unless open can be
    /// written then, and can't be read until the next unlock.
    private static let protection = FileProtectionType.completeUnlessOpen

    private func load() {
        guard let url else {
            loaded = true
            return
        }
        guard FileManager.default.fileExists(atPath: url.path) else {
            loaded = true
            return
        }
        // Unreadable while locked: try again at the next save. That refusal is the protection
        // above at work, not a failure, so it isn't logged: `loaded` stays false and every sync
        // the Mac pushes meanwhile would repeat it. Other read errors are logged.
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoPermission {
            return
        } catch {
            Self.log.error(
                "Couldn't read the saved activity history at \(url.path, privacy: .private): \(error.localizedDescription, privacy: .private)"
            )
            return
        }
        loaded = true
        // Files from earlier builds had the default protection.
        try? FileManager.default.setAttributes([.protectionKey: Self.protection], ofItemAtPath: url.path)
        do {
            let saved = try MobileCoding.decoder.decode(MobileActivityHistory.self, from: data)
            history.restore(saved, limit: maxEvents)
        } catch {
            Self.log.error(
                "Couldn't decode the saved activity history at \(url.path, privacy: .private): \(error.localizedDescription, privacy: .private)"
            )
        }
    }

    /// Reads the saved history if a launch while the phone was locked couldn't.
    func loadIfNeeded() {
        if !loaded { load() }
    }

    /// Returns whether the history is as safe as it can be: on disk, or in memory when there is no file to use.
    @discardableResult
    private func save() -> Bool {
        guard let url else { return true }
        if !loaded {
            load()
            guard loaded else { return false }
        }
        let data: Data
        do {
            data = try MobileCoding.encoder.encode(history)
        } catch {
            Self.log.error(
                "Couldn't encode the activity history to save at \(url.path, privacy: .private): \(error.localizedDescription, privacy: .private)"
            )
            return false
        }
        do {
            try data.write(to: url, options: [.atomic, .completeFileProtectionUnlessOpen])
            return true
        } catch {
            Self.log.error(
                "Couldn't write the saved activity history at \(url.path, privacy: .private): \(error.localizedDescription, privacy: .private)"
            )
            return false
        }
    }
}

// MARK: - Views

enum ActivityFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case writes = "Changes"
    case reads = "Reads"
    case deniedOrFailed = "Denied or Failed"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .all: return "tray.full"
        case .writes: return "pencil"
        case .reads: return "eye"
        case .deniedOrFailed: return "exclamationmark.triangle"
        }
    }

    func matches(_ event: MobileActivityEvent) -> Bool {
        switch self {
        case .all: return true
        case .writes: return event.isWrite
        case .reads: return !event.isWrite
        case .deniedOrFailed: return event.outcome != .succeeded
        }
    }
}

/// Every tool call that iMCP on the Mac handled, newest first, grouped by day.
struct ActivityView: View {
    @ObservedObject var activity: PhoneActivityStore
    var onRefresh: (() async -> Void)? = nil
    @State private var filter: ActivityFilter = .all
    @State private var searchText = ""
    @State private var confirmingClear = false
    @State private var now = Date()

    private func computeFilteredEvents() -> [MobileActivityEvent] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return activity.events.filter { event in
            guard filter.matches(event) else { return false }
            guard !query.isEmpty else { return true }
            return event.clientName.localizedCaseInsensitiveContains(query)
                || event.serviceName.localizedCaseInsensitiveContains(query)
                || event.toolName.localizedCaseInsensitiveContains(query)
                || event.displayTitle.localizedCaseInsensitiveContains(query)
                || (event.detail?.localizedCaseInsensitiveContains(query) ?? false)
        }
    }

    private func groupedDays(from events: [MobileActivityEvent]) -> [(day: Date, events: [MobileActivityEvent])] {
        let calendar = Calendar.current
        let grouped = Dictionary(grouping: events) { calendar.startOfDay(for: $0.timestamp) }
        return grouped.keys.sorted(by: >).map { ($0, grouped[$0] ?? []) }
    }

    var body: some View {
        let filtered = computeFilteredEvents()
        let days = groupedDays(from: filtered)
        List {
            ForEach(days, id: \.day) { day in
                Section {
                    ForEach(day.events) { event in
                        NavigationLink(value: event.id) {
                            ActivityRow(event: event)
                        }
                    }
                } header: {
                    Text(dayTitle(day.day))
                }
            }
        }
        .overlay {
            if filtered.isEmpty {
                if activity.events.isEmpty {
                    ContentUnavailableView(
                        "No Activity",
                        systemImage: "clock.arrow.circlepath",
                        description: Text("Tool calls that AI apps make through iMCP+ on your Mac appear here.")
                    )
                } else if !searchText.isEmpty {
                    ContentUnavailableView.search(text: searchText)
                } else {
                    ContentUnavailableView(
                        "No \(filter.rawValue)",
                        systemImage: filter.symbol,
                        description: Text("Choose another filter to see more.")
                    )
                }
            }
        }
        .listStyle(.insetGrouped)
        .refreshable {
            if let onRefresh { await onRefresh() }
        }
        .onCalendarDayChange { now = Date() }
        .navigationTitle(filter == .all ? "Activity" : filter.rawValue)
        .navigationDestination(for: UUID.self) { id in
            if let event = activity.events.first(where: { $0.id == id }) {
                ActivityDetailView(event: event)
            }
        }
        .searchable(text: $searchText, prompt: "Search activity")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Picker("Show", selection: $filter) {
                        ForEach(ActivityFilter.allCases) { option in
                            Label(option.rawValue, systemImage: option.symbol).tag(option)
                        }
                    }
                    Divider()
                    Button("Clear History", systemImage: "trash", role: .destructive) { confirmingClear = true }
                        .disabled(activity.events.isEmpty)
                } label: {
                    Label(
                        "Filter",
                        systemImage: filter == .all
                            ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill"
                    )
                }
            }
        }
        .confirmationDialog("Clear activity history?", isPresented: $confirmingClear, titleVisibility: .visible) {
            Button("Clear History", role: .destructive) { activity.clear() }
        } message: {
            Text("Removes the history from this device. The Mac keeps its own.")
        }
    }

    private func dayTitle(_ day: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDate(day, inSameDayAs: now) { return "Today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
            calendar.isDate(day, inSameDayAs: yesterday)
        {
            return "Yesterday"
        }
        return day.formatted(.dateTime.weekday(.wide).month(.wide).day())
    }
}

/// The service a tool belongs to, with the Mac app's symbol and color.
private struct ActivityServiceIcon: View {
    let serviceName: String
    var size: CGFloat?

    var body: some View {
        if let service = MacService.all.first(where: { $0.name.caseInsensitiveCompare(serviceName) == .orderedSame }) {
            ServiceIcon(symbol: service.symbol, color: service.color, size: size)
        } else if let domain = MobileDomain.allCases.first(where: {
            $0.title.caseInsensitiveCompare(serviceName) == .orderedSame
        }) {
            ServiceIcon(symbol: domain.symbolName, color: domain.tint, size: size)
        } else {
            ServiceIcon(symbol: "wrench.and.screwdriver.fill", color: .gray, size: size)
        }
    }
}

extension View {
    /// Runs `action` when the day changes, or when the app comes back after it did,
    /// so that "Today" and a time without a date don't outlive their day.
    func onCalendarDayChange(_ action: @escaping () -> Void) -> some View {
        onReceive(
            NotificationCenter.default.publisher(for: .NSCalendarDayChanged).receive(on: DispatchQueue.main)
        ) { _ in action() }
    }
}

struct ActivityRow: View {
    let event: MobileActivityEvent
    /// Now, in a list without day headings, where the row itself has to say the day. Nil under a heading.
    var sayingDayAsOf: Date?

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            ActivityServiceIcon(serviceName: event.serviceName)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline) {
                    Text(event.displayTitle)
                        .lineLimit(2)
                    Spacer(minLength: 8)
                    // The same marks as the Mac's Recent Activity menu: a pencil for a change,
                    // a hand for a denial, and a warning for a failure.
                    HStack(spacing: 4) {
                        if event.isWrite {
                            Image(systemName: "pencil")
                                .foregroundStyle(.secondary)
                                .accessibilityLabel("Made a change")
                        }
                        if event.outcome != .succeeded {
                            Image(
                                systemName: event.outcome == .denied
                                    ? "hand.raised.fill" : "exclamationmark.circle.fill"
                            )
                            .foregroundStyle(event.outcome.badgeKind.color)
                            .accessibilityLabel(event.outcome.label)
                        }
                        Group {
                            if let sayingDayAsOf {
                                Text(event.shortWhen(relativeTo: sayingDayAsOf))
                            } else {
                                Text(event.timestamp, format: .dateTime.hour().minute())
                            }
                        }
                        .foregroundStyle(.secondary)
                    }
                    .font(.subheadline)
                }
                Text("\(event.clientName) · \(event.serviceName)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

/// One tool call, in full.
struct ActivityDetailView: View {
    let event: MobileActivityEvent

    var body: some View {
        List {
            Section {
                HStack(spacing: 14) {
                    ActivityServiceIcon(serviceName: event.serviceName, size: 44)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(event.displayTitle)
                            .font(.headline)
                        Text("\(event.clientName) used \(event.serviceName)")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 6)
                .accessibilityElement(children: .combine)
            }
            Section {
                BadgeRow(title: "Result") {
                    StatusBadge(text: event.outcome.label, kind: event.outcome.badgeKind)
                }
                LabeledContent("Made a change", value: event.isWrite ? "Yes" : "No")
                LabeledContent("When") {
                    Text(event.timestamp, format: .dateTime.month(.abbreviated).day().hour().minute())
                }
                LabeledContent("Took") {
                    Text(Duration.milliseconds(event.durationMs), format: .units(allowed: [.seconds, .milliseconds]))
                }
            } footer: {
                Text("Tool: \(event.toolName)")
                    .textSelection(.enabled)
            }
            if let detail = event.detail, !detail.isEmpty {
                Section("Details") {
                    Text(detail)
                        .font(.callout)
                        .textSelection(.enabled)
                }
            }
        }
        .navigationTitle(event.displayTitle)
        .navigationBarTitleDisplayMode(.inline)
    }
}

extension MobileActivityEvent.Outcome {
    var label: String {
        switch self {
        case .succeeded: return "Succeeded"
        case .failed: return "Failed"
        case .denied: return "Denied"
        }
    }

    var badgeKind: StatusBadge.Kind {
        switch self {
        case .succeeded: return .good
        case .failed: return .bad
        case .denied: return .attention
        }
    }
}

#Preview("Activity") {
    let store = PhoneActivityStore(url: nil)
    let now = Date()
    _ = try? store.sync(
        MobileActivitySyncRequest(events: [
            .init(
                sequence: 4,
                timestamp: now,
                clientName: "Claude",
                serviceName: "Messages",
                toolName: "messages_send",
                toolTitle: "Send Message",
                isWrite: true,
                outcome: .denied,
                detail: "You denied it on the Mac.",
                durationMs: 4200
            ),
            .init(
                sequence: 3,
                timestamp: now.addingTimeInterval(-600),
                clientName: "Claude",
                serviceName: "Notes",
                toolName: "notes_search",
                toolTitle: "Search Notes",
                isWrite: false,
                outcome: .succeeded,
                durationMs: 180
            ),
            .init(
                sequence: 2,
                timestamp: now.addingTimeInterval(-3600),
                clientName: "Claude Code",
                serviceName: "Calendar",
                toolName: "events_create",
                toolTitle: "Create Event",
                isWrite: true,
                outcome: .succeeded,
                durationMs: 320
            ),
            .init(
                sequence: 1,
                timestamp: now.addingTimeInterval(-90_000),
                clientName: "ChatGPT",
                serviceName: "Health",
                toolName: "health_statistics",
                isWrite: false,
                outcome: .failed,
                detail: "Health is off on the iPhone.",
                durationMs: 95
            ),
        ])
    )
    return NavigationStack { ActivityView(activity: store) }
}
