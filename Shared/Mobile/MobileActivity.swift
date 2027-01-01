import Foundation

// Activity history events synced from the Mac to a paired iPhone or iPad.
// This file uses only Foundation, so the Mac app, the iOS app, and tests compile it.

enum MobileActivityLink {
    static let syncTool = "activity_sync"
}

/// One MCP tool call recorded on the Mac and synced to paired iOS devices.
struct MobileActivityEvent: Codable, Equatable, Identifiable, Sendable {
    enum Outcome: String, Codable, CaseIterable, Sendable {
        case succeeded
        case failed
        case denied
    }

    var id: UUID
    var sequence: Int64
    var timestamp: Date
    var clientName: String
    var serviceName: String
    var toolName: String
    /// The tool's name as people read it, such as "Create Note". Absent in events from older Macs.
    var toolTitle: String?
    var isWrite: Bool
    var outcome: Outcome
    var detail: String?
    var durationMs: Int

    init(
        id: UUID = UUID(),
        sequence: Int64 = 0,
        timestamp: Date = Date(),
        clientName: String,
        serviceName: String,
        toolName: String,
        toolTitle: String? = nil,
        isWrite: Bool,
        outcome: Outcome,
        detail: String? = nil,
        durationMs: Int = 0
    ) {
        self.id = id
        self.sequence = sequence
        self.timestamp = timestamp
        self.clientName = clientName
        self.serviceName = serviceName
        self.toolName = toolName
        self.toolTitle = toolTitle
        self.isWrite = isWrite
        self.outcome = outcome
        self.detail = detail
        self.durationMs = durationMs
    }
}

extension MobileActivityEvent {
    /// The tool's name for people: its title, or one made from its identifier.
    var displayTitle: String {
        if let toolTitle, !toolTitle.isEmpty { return toolTitle }
        return ToolTitle.from(toolName)
    }

    /// When the call ran, for a list without day headings: the time today, "Yesterday", or the date.
    /// A time alone would read as today's.
    func shortWhen(relativeTo now: Date, calendar: Calendar = .current, locale: Locale = .current) -> String {
        var style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
        if calendar.isDate(timestamp, inSameDayAs: now) {
            return timestamp.formatted(style.hour().minute())
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
            calendar.isDate(timestamp, inSameDayAs: yesterday)
        {
            return String(localized: "Yesterday")
        }
        style = style.month(.abbreviated).day()
        if !calendar.isDate(timestamp, equalTo: now, toGranularity: .year) { style = style.year() }
        return timestamp.formatted(style)
    }
}

/// A tool's name as people read it, for tools that don't have a title.
enum ToolTitle {
    /// "notes_apply_edit" becomes "Notes Apply Edit".
    static func from(_ name: String) -> String {
        name.split(whereSeparator: { $0 == "_" || $0 == "-" || $0 == "." })
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " ")
    }
}

/// What Settings shows of a tool's description.
enum ToolDescription {
    /// The sentence that says what a tool does, without what is meant for AI apps:
    /// code marks, and notes in parentheses such as "(by its UUID or x-coredata:// id)". The whole description is in the tool's help tag.
    static func summary(of description: String) -> String {
        var sentence = description
        description.enumerateSubstrings(in: description.startIndex..., options: .bySentences) { substring, _, _, stop in
            if let substring {
                sentence = substring.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            stop = true
        }
        var plain = ""
        var depth = 0
        for character in sentence {
            if character == "(" {
                depth += 1
            } else if character == ")", depth > 0 {
                depth -= 1
            } else if depth == 0, character != "`" {
                plain.append(character)
            }
        }
        while plain.contains("  ") { plain = plain.replacingOccurrences(of: "  ", with: " ") }
        for mark in [",", ".", ";", ":"] { plain = plain.replacingOccurrences(of: " " + mark, with: mark) }
        let result = plain.trimmingCharacters(in: .whitespaces)
        return result.isEmpty ? sentence : result
    }
}

struct MobileActivitySyncRequest: Codable, Equatable, Sendable {
    var events: [MobileActivityEvent]
    /// Which history the events' sequence numbers count in: each Mac numbers its own, and starts a new one
    /// when its history is lost. Absent from an older Mac.
    var source: String?
}

struct MobileActivitySyncResponse: Codable, Equatable, Sendable {
    var ackedSequence: Int64
}

/// The activity that a phone keeps from every Mac it works for, and how far the person cleared each one's.
struct MobileActivityHistory: Codable, Equatable, Sendable {
    private(set) var events: [MobileActivityEvent] = []
    private var highest: [String: Int64] = [:]
    private var cleared: [String: Int64] = [:]
    /// Where each event came from, by event ID.
    private var sources: [String: String] = [:]

    private enum CodingKeys: String, CodingKey {
        case events, highest, cleared, sources
        // What a phone saved when it kept one position for all Macs.
        case highestAckedSequence, clearedThroughSequence
    }

    /// The source of events from a Mac that doesn't name one.
    private static let unnamed = ""

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        events = try container.decode([MobileActivityEvent].self, forKey: .events)
        sources = try container.decodeIfPresent([String: String].self, forKey: .sources) ?? [:]
        highest =
            try container.decodeIfPresent([String: Int64].self, forKey: .highest)
            ?? [Self.unnamed: container.decodeIfPresent(Int64.self, forKey: .highestAckedSequence) ?? 0]
        cleared =
            try container.decodeIfPresent([String: Int64].self, forKey: .cleared)
            ?? [Self.unnamed: container.decodeIfPresent(Int64.self, forKey: .clearedThroughSequence) ?? 0]
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(events, forKey: .events)
        try container.encode(highest, forKey: .highest)
        try container.encode(cleared, forKey: .cleared)
        try container.encode(sources, forKey: .sources)
    }

    /// The highest sequence this device has received (or cleared) from each Mac source.
    var highestBySource: [String: Int64] {
        var combined = highest
        for (source, seq) in cleared {
            combined[source] = max(combined[source] ?? 0, seq)
        }
        return combined
    }

    /// Takes the events that a Mac sent, and returns the number to acknowledge.
    mutating func add(_ request: MobileActivitySyncRequest, limit: Int) -> Int64 {
        let source = request.source ?? Self.unnamed
        let newest = request.events.map(\.sequence).max() ?? 0
        // An older Mac doesn't say that its numbering started over.
        if request.source == nil, newest > 0, newest < cleared[source] ?? 0,
            request.events.contains(where: { $0.sequence == 1 })
        {
            cleared[source] = 0
            highest[source] = 0
        }
        for event in request.events { sources[event.id.uuidString] = source }
        highest[source] = max(highest[source] ?? 0, newest)
        merge(request.events, limit: limit)
        return newest
    }

    /// Removes every event, and keeps the ones removed from coming back if a Mac sends them again.
    mutating func clear() {
        cleared.merge(highest) { max($0, $1) }
        events = []
        sources = [:]
    }

    /// Adds what was saved earlier to what arrived before it could be read.
    mutating func restore(_ saved: MobileActivityHistory, limit: Int) {
        highest.merge(saved.highest) { max($0, $1) }
        cleared.merge(saved.cleared) { max($0, $1) }
        sources.merge(saved.sources) { current, _ in current }
        merge(saved.events, limit: limit)
    }

    /// Newest first. Sequences from different Macs don't compare, so the time decides.
    private mutating func merge(_ added: [MobileActivityEvent], limit: Int) {
        let byID = Dictionary((added + events).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        events = Array(
            byID.values
                .filter { $0.sequence > cleared[sources[$0.id.uuidString] ?? Self.unnamed] ?? 0 }
                .sorted {
                    if $0.timestamp != $1.timestamp { return $0.timestamp > $1.timestamp }
                    return $0.sequence > $1.sequence
                }
                .prefix(limit)
        )
        let kept = Set(events.map(\.id.uuidString))
        sources = sources.filter { kept.contains($0.key) }
    }
}
