import CoreGraphics
import CoreLocation
import EventKit
import Foundation
import OSLog
import Ontology

private let log = Logger.service("calendar")

final class CalendarService: Service {
    /// The event store, created the first time that a tool or Settings uses it,
    /// so that creating the service to list its tools doesn't call EventKit.
    private var eventStore: EKEventStore { Self.eventStore }
    private static let eventStore = EKEventStore()
    private static let writeQueue = DispatchQueue(label: "iMCP.calendar.writes", qos: .userInitiated)

    private func runWrite<T>(_ operation: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            Self.writeQueue.async {
                continuation.resume(with: Result { try operation() })
            }
        }
    }

    /// The calendars the person using iMCP has chosen to share.
    /// Every tool gets its calendars from here
    /// or checks them against the selection, so no tool sees the others.
    let calendarSelectionStore = CalendarSelectionStore()

    private let createdEvents = CreatedEvents()

    private func key(for event: EKEvent) -> CreatedEvents.Key? {
        .init(
            calendar: event.calendar?.calendarIdentifier,
            item: event.calendarItemIdentifier,
            recurring: event.hasRecurrenceRules || event.isDetached
        )
    }

    private func requireWrite(_ event: EKEvent) throws {
        try calendarSelectionStore.selection.requireWrite(
            event.calendar,
            editable: event.calendar?.allowsContentModifications == true,
            owned: createdEvents.contains(key(for: event))
        )
    }

    static let shared = CalendarService()

    /// The fields of a calendar in `calendars_list` that say what clients can change.
    static func writeFields(_ access: CalendarSelection.WriteAccess) -> [String: Value] {
        [
            "isEditable": .bool(access != .readOnly),
            "writeAccess": .string(access.rawValue),
        ]
    }

    var isActivated: Bool {
        get async {
            return EKEventStore.authorizationStatus(for: .event) == .fullAccess
        }
    }

    func activate() async throws {
        try await eventStore.requestFullAccessToEvents()
    }

    var tools: [Tool] {
        Tool(
            name: "calendars_list",
            description:
                "List the shared calendars. When two have the same title, pass identifier as calendarIdentifier to events_create or events_update. writeAccess says what clients can change in the calendar now: all events (all), only events created by iMCP+ on this Mac (createdByIMCP), or nothing (readOnly). Events can be created in any calendar that isn't readOnly. While Calendar's \"Allow tools that make changes\" setting in iMCP+ is off, every calendar is readOnly.",
            inputSchema: .object(
                properties: [:],
                additionalProperties: false
            ),
            annotations: .init(
                title: "List Calendars",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments in
            guard try await self.eventStore.requestFullAccessToEvents() else {
                log.error("Calendar access not authorized")
                throw NSError(
                    domain: "CalendarError",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Calendar access not authorized"]
                )
            }

            let calendars = self.sharedCalendars()

            let selection = self.calendarSelectionStore.selection
            let writesEnabled = self.areWritesEnabled()
            return calendars.map { calendar in
                let access = selection.effectiveAccess(
                    for: calendar.calendarIdentifier,
                    allowsContentModifications: calendar.allowsContentModifications,
                    writesEnabled: writesEnabled
                )
                var object: [String: Value] = [
                    "identifier": .string(calendar.calendarIdentifier),
                    "title": .string(calendar.title),
                    "source": .string(calendar.source.title),
                    "isSubscribed": .bool(calendar.isSubscribed),
                ]
                #if os(macOS)
                    object["color"] = .string(calendar.color.accessibilityName)
                #endif
                return Value.object(object.merging(Self.writeFields(access), uniquingKeysWith: { $1 }))
            }
        }

        Tool(
            name: "events_fetch",
            description: "Get calendar events that match all the filters given",
            inputSchema: .object(
                properties: [
                    "start": .string(
                        description:
                            "Defaults to now, or to end's local midnight if end is date-only. Local time unless a time zone is given.",
                        format: .dateTime
                    ),
                    "end": .string(
                        description:
                            "Defaults to one week from start, or one day if start is date-only. Local time unless a time zone is given; a date-only value includes that whole day. At most 200 years after start.",
                        format: .dateTime
                    ),
                    "calendars": .array(
                        description: "Calendar names; if empty, fetches from all calendars",
                        items: .string(),
                    ),
                    "query": .string(description: "Text to find in titles and locations"),
                    "includeAllDay": .boolean(
                        default: true
                    ),
                    "status": .string(enum: FetchFilters.statuses.map { .string($0) }),
                    "availability": .string(
                        enum: EKEventAvailability.allCases.map { .string($0.stringValue) }
                    ),
                    "hasAlarms": .boolean(),
                    "isRecurring": .boolean(),
                ],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Fetch Events",
                readOnlyHint: true,
                openWorldHint: false
            ),
            meta: AppWidget.view.toolMeta(kind: "events")
        ) { arguments in
            let filters = try FetchFilters(arguments)

            guard try await self.eventStore.requestFullAccessToEvents() else {
                log.error("Calendar access not authorized")
                throw NSError(
                    domain: "CalendarError",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Calendar access not authorized"]
                )
            }

            // Filter calendars based on provided names
            var calendars = self.sharedCalendars()
            if !filters.calendars.isEmpty {
                calendars = try self.calendarSelectionStore.selection.resolve(
                    names: filters.calendars,
                    in: self.eventStore.calendars(for: .event)
                )
            }

            // Parse dates and set defaults
            let now = Date()
            let calendar = Calendar.current
            var startDate = now
            var endDate = calendar.date(byAdding: .weekOfYear, value: 1, to: now)!
            var hasStart = false
            var hasEnd = false
            var startIsDateOnly = false
            var endIsDateOnly = false

            if let start = filters.start {
                hasStart = true
                startDate = start.date
                startIsDateOnly = start.isDateOnly
            }

            if let end = filters.end {
                hasEnd = true
                endDate = end.date
                endIsDateOnly = end.isDateOnly
            }

            if !hasStart, endIsDateOnly {
                startDate = endDate
                startIsDateOnly = true
            }

            startDate = calendar.normalizedStartDate(from: startDate, isDateOnly: startIsDateOnly)

            if endIsDateOnly {
                endDate = calendar.normalizedEndDate(from: endDate, isDateOnly: true)
            } else if !hasEnd {
                if startIsDateOnly {
                    endDate = calendar.normalizedEndDate(from: startDate, isDateOnly: true)
                } else if let nextWeek = calendar.date(
                    byAdding: .weekOfYear,
                    value: 1,
                    to: startDate
                ) {
                    endDate = nextWeek
                }
            }

            // Fetch events. EventKit treats an empty calendar list like nil and searches
            // every calendar, so keep only events from the calendars resolved above.
            let allowed = Set(calendars.map(\.calendarIdentifier))
            var events = try Self.searchInParts(from: startDate, to: endDate, startDate: { $0.startDate }) {
                self.eventStore.events(
                    matching: self.eventStore.predicateForEvents(withStart: $0, end: $1, calendars: calendars)
                )
            }
            .filter { allowed.contains($0.calendar.calendarIdentifier) }

            // Apply additional filters
            if !filters.includeAllDay {
                events = events.filter { !$0.isAllDay }
            }

            if let searchText = filters.query, !searchText.isEmpty {
                events = events.filter {
                    ($0.title?.localizedCaseInsensitiveContains(searchText) == true)
                        || ($0.location?.localizedCaseInsensitiveContains(searchText) == true)
                }
            }

            if let status = filters.status {
                let statusValue = EKEventStatus(status)
                events = events.filter { $0.status == statusValue }
            }

            if let availability = filters.availability {
                let availabilityValue = EKEventAvailability(availability)
                events = events.filter { $0.availability == availabilityValue }
            }

            if let hasAlarms = filters.hasAlarms {
                events = events.filter { ($0.hasAlarms) == hasAlarms }
            }

            if let isRecurring = filters.isRecurring {
                events = events.filter { ($0.hasRecurrenceRules) == isRecurring }
            }

            // The view draws each event in its calendar's color, as Calendar does.
            var colors: [String: Value] = [:]
            for calendar in Set(events.compactMap(\.calendar)) {
                // CoreGraphics rather than NSColor, so the iPhone builds this service too.
                if let srgb = CGColorSpace(name: CGColorSpace.sRGB),
                    let components = calendar.cgColor.converted(to: srgb, intent: .defaultIntent, options: nil)?
                        .components,
                    components.count >= 3
                {
                    let channel = { (value: CGFloat) in Int((value * 255).rounded()) }
                    colors[calendar.title] = .string(
                        String(
                            format: "#%02x%02x%02x",
                            channel(components[0]),
                            channel(components[1]),
                            channel(components[2])
                        )
                    )
                }
            }
            ToolCallContext.viewData?.set("calendarColors", .object(colors))

            return JSONLDGraph(
                events.map { event -> Event in
                    var e = Event(event)
                    e.identifier = event.eventIdentifier
                    return e
                }
            )
        }
        Tool(
            name: "events_create",
            description: "Create a calendar event",
            inputSchema: .object(
                properties: [
                    "title": .string(),
                    "start": .string(
                        description: "Local time unless a time zone is given; date-only uses local midnight",
                        format: .dateTime
                    ),
                    "end": .string(
                        description: "Read the same way as start. In an all-day event, a date-only end includes that day",
                        format: .dateTime
                    ),
                    "calendar": .string(
                        description:
                            "Calendar title, which must match exactly one shared calendar. If calendar and calendarIdentifier are both omitted, uses the default calendar."
                    ),
                    "calendarIdentifier": .string(
                        description:
                            "Identifier from calendars_list, for when two calendars have the same title. Takes precedence over calendar."
                    ),
                    "location": .string(),
                    "notes": .string(),
                    "url": .string(format: .uri),
                    "isAllDay": .boolean(
                        default: false
                    ),
                    "availability": .string(
                        default: .string(EKEventAvailability.busy.stringValue),
                        enum: EKEventAvailability.allCases.map { .string($0.stringValue) }
                    ),
                    "alarms": .array(
                        items: .anyOf(
                            [
                                // Relative alarm (minutes before event)
                                .object(
                                    properties: [
                                        "type": .string(
                                            const: "relative",
                                        ),
                                        "minutes": .integer(
                                            description: "Minutes before the event start; negative is after"
                                        ),
                                        "sound": .string(
                                            enum: Sound.allCases.map { .string($0.rawValue) }
                                        ),
                                        "emailAddress": .string(
                                            description: "Address to notify. The user approves it on the Mac"
                                        ),
                                    ],
                                    required: ["minutes"],
                                    additionalProperties: false
                                ),
                                // Absolute alarm (specific date/time)
                                .object(
                                    properties: [
                                        "type": .string(
                                            const: "absolute",
                                        ),
                                        "datetime": .string(
                                            description:
                                                "Local time unless a time zone is given; date-only uses local midnight",
                                            format: .dateTime
                                        ),
                                        "sound": .string(
                                            enum: Sound.allCases.map { .string($0.rawValue) }
                                        ),
                                        "emailAddress": .string(
                                            description: "Address to notify. The user approves it on the Mac"
                                        ),
                                    ],
                                    required: ["type", "datetime"],
                                    additionalProperties: false
                                ),
                                // Proximity alarm (location-based)
                                .object(
                                    properties: [
                                        "type": .string(
                                            const: "proximity",
                                        ),
                                        "proximity": .string(
                                            default: "enter",
                                            enum: ["enter", "leave"]
                                        ),
                                        "locationTitle": .string(),
                                        "latitude": .number(
                                            minimum: -90,
                                            maximum: 90
                                        ),
                                        "longitude": .number(
                                            minimum: -180,
                                            maximum: 180
                                        ),
                                        "radius": .number(
                                            description: "In meters; omit for the system default",
                                            minimum: 0
                                        ),
                                        "sound": .string(
                                            enum: Sound.allCases.map { .string($0.rawValue) }
                                        ),
                                        "emailAddress": .string(
                                            description: "Address to notify. The user approves it on the Mac"
                                        ),
                                    ],
                                    required: ["type", "locationTitle", "latitude", "longitude"],
                                    additionalProperties: false
                                ),
                            ]
                        )
                    ),
                    "recurrence": .anyOf([
                        .string(
                            description:
                                "Recurrence spec: daily, weekly, monthly, or yearly, then optionally an interval xN and details. Examples: \"weekly mon,wed,fri\", \"monthly 1,15\", \"monthly last-fri\", \"daily x2\". To set an end, pass an object."
                        ),
                        recurrenceRuleSchema(
                            description: "The rule as an object. The first occurrence is at start."
                        ),
                    ]),
                ],
                required: ["title", "start", "end"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Create Event",
                destructiveHint: true,
                openWorldHint: false
            )
        ) { arguments in
            try Self.checkCreateArguments(arguments)

            // Isolate staged changes. A failed save must not leak into a later request.
            let store = EKEventStore()
            guard try await store.requestFullAccessToEvents() else {
                log.error("Calendar access not authorized")
                throw NSError(
                    domain: "CalendarError",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Calendar access not authorized"]
                )
            }

            // Built and checked in full first, so the person isn't asked about an event that can't be saved.
            let event = try await self.runWrite {
                // Create new event
                let event = EKEvent(eventStore: store)

                // Set required properties
                guard case .string(let title) = arguments["title"] else {
                    throw NSError(
                        domain: "CalendarError",
                        code: 2,
                        userInfo: [NSLocalizedDescriptionKey: "Event title is required"]
                    )
                }
                event.title = title

                // Parse dates
                guard case .string(let startDateStr) = arguments["start"],
                    let parsedStart = ISO8601DateFormatter.parsedLenientISO8601Date(
                        fromISO8601String: startDateStr
                    ),
                    case .string(let endDateStr) = arguments["end"],
                    let parsedEnd = ISO8601DateFormatter.parsedLenientISO8601Date(
                        fromISO8601String: endDateStr
                    )
                else {
                    throw NSError(
                        domain: "CalendarError",
                        code: 2,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "Invalid start or end date format. Expected ISO 8601 format."
                        ]
                    )
                }

                let calendar = Calendar.current
                let startDate = calendar.normalizedStartDate(
                    from: parsedStart.date,
                    isDateOnly: parsedStart.isDateOnly
                )
                let endDate = calendar.normalizedStartDate(
                    from: parsedEnd.date,
                    isDateOnly: parsedEnd.isDateOnly
                )

                // For all-day events, ensure we use local midnight
                let resolvedStart: Date
                let resolvedEnd: Date
                if case .bool(true) = arguments["isAllDay"] {
                    var startComponents = calendar.dateComponents(
                        [.year, .month, .day],
                        from: startDate
                    )
                    startComponents.hour = 0
                    startComponents.minute = 0
                    startComponents.second = 0

                    var endComponents = calendar.dateComponents([.year, .month, .day], from: endDate)
                    endComponents.hour = 23
                    endComponents.minute = 59
                    endComponents.second = 59

                    guard let snappedStart = calendar.date(from: startComponents),
                        let snappedEnd = calendar.date(from: endComponents)
                    else {
                        throw NSError(
                            domain: "CalendarError",
                            code: 2,
                            userInfo: [NSLocalizedDescriptionKey: "Could not resolve all-day boundaries."]
                        )
                    }
                    resolvedStart = snappedStart
                    resolvedEnd = snappedEnd
                    event.isAllDay = true
                } else {
                    resolvedStart = startDate
                    resolvedEnd = endDate
                }
                guard resolvedEnd >= resolvedStart else {
                    throw NSError(
                        domain: "CalendarError",
                        code: 2,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "End date \(resolvedEnd.formatted(.iso8601)) is before start date \(resolvedStart.formatted(.iso8601))."
                        ]
                    )
                }
                event.startDate = resolvedStart
                event.endDate = resolvedEnd

                let selection = self.calendarSelectionStore.selection
                let target =
                    try selection.destination(
                        identifier: arguments.string("calendarIdentifier"),
                        named: arguments.string("calendar"),
                        in: store.calendars(for: .event)
                    ) ?? selection.defaultDestination(store.defaultCalendarForNewEvents)
                try selection.requireWrite(
                    target,
                    editable: target?.allowsContentModifications == true,
                    creating: true
                )
                event.calendar = target

                // Set optional properties
                if case .string(let location) = arguments["location"] {
                    event.location = location
                }

                if case .string(let notes) = arguments["notes"] {
                    event.notes = notes
                }

                switch arguments["url"] {
                case nil: break
                case .string(let urlString):
                    // .uri is absolute by definition; URL(string:) alone would
                    // accept relative references like an empty string.
                    guard let url = URL(string: urlString), url.scheme != nil else {
                        throw NSError(
                            domain: "CalendarError",
                            code: 2,
                            userInfo: [
                                NSLocalizedDescriptionKey:
                                    "URL \"\(urlString)\" must be absolute (carry a scheme)."
                            ]
                        )
                    }
                    event.url = url
                default:
                    // inputSchema is advertised, not enforced: a present value
                    // of any other shape is an error, not a silently unset URL.
                    throw NSError(
                        domain: "CalendarError",
                        code: 2,
                        userInfo: [NSLocalizedDescriptionKey: "URL must be a string."]
                    )
                }

                if case .string(let availability) = arguments["availability"] {
                    guard
                        EKEventAvailability.allCases.contains(where: {
                            $0.stringValue == availability.lowercased()
                        })
                    else {
                        throw NSError(
                            domain: "CalendarError",
                            code: 2,
                            userInfo: [
                                NSLocalizedDescriptionKey:
                                    "Invalid availability \"\(availability)\". Expected one of \(EKEventAvailability.allCases.map(\.stringValue).joined(separator: ", "))."
                            ]
                        )
                    }
                    event.availability = EKEventAvailability(availability)
                }

                // Set alarms
                switch arguments["alarms"] {
                case nil: break
                case .array(let alarmConfigs):
                    event.alarms = try alarmConfigs.map { try Self.alarm(from: $0) }
                default:
                    throw NSError(
                        domain: "CalendarError",
                        code: 2,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "Alarms must be an array of alarm configurations."
                        ]
                    )
                }

                // Set recurrence
                if let recurrenceRule = try Self.recurrenceRule(from: arguments["recurrence"]) {
                    event.recurrenceRules = [recurrenceRule]
                }
                return event
            }

            #if os(macOS)
                try await self.approveEmailAlarms(
                    of: [EmailAlarms(arguments)],
                    label: "Event",
                    tool: "events_create",
                    action: "Create Event"
                )
            #endif

            return try await self.runWrite {
                // The person can hide or limit the calendar while the window is open.
                try self.calendarSelectionStore.selection.requireWrite(
                    event.calendar,
                    editable: event.calendar?.allowsContentModifications == true,
                    creating: true
                )

                // Save the event
                try store.save(event, span: .thisEvent)
                self.createdEvents.record(self.key(for: event))

                var result = Event(event)
                result.identifier = event.eventIdentifier
                return result
            }
        }

        Tool(
            name: "events_delete",
            description:
                "Delete a calendar event",
            inputSchema: .object(
                properties: [
                    "identifier": .string(),
                    "start": .string(
                        description:
                            "Start date of the occurrence to delete (ISO 8601). Required for recurring events, since every occurrence shares the same identifier."
                    ),
                    "span": .string(
                        description: "For recurring events: only this occurrence, or this and all future events",
                        default: .string("thisEvent"),
                        enum: ["thisEvent", "futureEvents"]
                    ),
                ],
                required: ["identifier"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Delete Event",
                readOnlyHint: false,
                destructiveHint: true,
                idempotentHint: true,
                openWorldHint: false
            )
        ) { arguments in
            try arguments.rejectUnknownKeys(allowed: Self.deleteProperties)

            // Isolate staged changes. A failed save must not leak into a later request.
            let store = EKEventStore()
            guard try await store.requestFullAccessToEvents() else {
                log.error("Calendar access not authorized")
                throw NSError(
                    domain: "CalendarError",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Calendar access not authorized"]
                )
            }

            guard case .string(let identifier) = arguments["identifier"] else {
                throw NSError(
                    domain: "CalendarError",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "Event identifier is required"]
                )
            }

            let span: EKSpan
            switch arguments["span"]?.stringValue {
            case nil, "thisEvent":
                span = .thisEvent
            case "futureEvents":
                span = .futureEvents
            case let other?:
                throw NSError(
                    domain: "CalendarError",
                    code: 2,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Invalid span \"\(other)\". Expected \"thisEvent\" or \"futureEvents\"."
                    ]
                )
            }

            // Every occurrence of a recurring event shares one identifier,
            // and `event(withIdentifier:)` always resolves it to the first occurrence.
            // When a start date is given,
            // refetch that exact occurrence so `thisEvent` removes the right one
            // and `futureEvents` starts from it rather than from the whole series.
            // Detached-exception identifiers carry an occurrence suffix
            // ("<series>/RID=<n>"); the shared resolver falls back to the
            // series prefix, and the start date still selects the exact
            // occurrence.
            guard
                let resolved = self.eventPossiblyDetached(identifier, in: store)
            else {
                throw NSError(
                    domain: "CalendarError",
                    code: 3,
                    userInfo: [
                        NSLocalizedDescriptionKey: "No event found with identifier \(identifier)"
                    ]
                )
            }
            let anyOccurrence = resolved.event
            let seriesIdentifier = resolved.seriesIdentifier
            try self.requireWrite(anyOccurrence)

            let event: EKEvent
            if case .string(let startString) = arguments["start"] {
                guard
                    let parsedStart = ISO8601DateFormatter.parsedLenientISO8601Date(
                        fromISO8601String: startString
                    )
                else {
                    throw NSError(
                        domain: "CalendarError",
                        code: 2,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "Invalid start date format. Expected ISO 8601 format."
                        ]
                    )
                }
                let startDate = Calendar.current.normalizedStartDate(
                    from: parsedStart.date,
                    isDateOnly: parsedStart.isDateOnly
                )
                guard
                    let occurrence = self.occurrence(
                        in: store,
                        ofEventWithIdentifier: seriesIdentifier,
                        startingAt: startDate
                    )
                else {
                    throw NSError(
                        domain: "CalendarError",
                        code: 3,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "No occurrence of event \(identifier) starts at \(startString)"
                        ]
                    )
                }
                event = occurrence
            } else if anyOccurrence.hasRecurrenceRules {
                throw NSError(
                    domain: "CalendarError",
                    code: 2,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Event \(identifier) is recurring. Pass the start date of the occurrence to delete."
                    ]
                )
            } else {
                event = anyOccurrence
            }

            // Check write access in the calendar of the event that is actually removed.
            try self.requireWrite(event)
            let oldKey = self.key(for: event)
            try await self.runWrite {
                try store.remove(event, span: span, commit: true)
            }
            if let oldKey { self.createdEvents.record(nil, replacing: oldKey) }

            return Value.object([
                "deleted": .bool(true),
                "identifier": .string(identifier),
            ])
        }

        Tool(
            name: "events_update",
            description:
                "Update a calendar event. Omitted properties stay unchanged. To reschedule an event and preserve its duration, provide both start and end. Passing null clears title, location, notes, url, or alarms.",
            inputSchema: .object(
                properties: [
                    "identifier": .string(),
                    "title": .anyOf([
                        .string(),
                        .null,
                    ]),
                    "start": .string(
                        description: "Local time unless a time zone is given; date-only uses local midnight",
                        format: .dateTime
                    ),
                    "end": .string(
                        description: "Read the same way as start. In an all-day event, a date-only end includes that day",
                        format: .dateTime
                    ),
                    "occurrence": .string(
                        description:
                            "Start date of the occurrence to update. Required for recurring events, since every occurrence shares the same identifier.",
                        format: .dateTime
                    ),
                    "calendar": .string(
                        description:
                            "Title of the calendar to move the event to, which must match exactly one shared calendar"
                    ),
                    "calendarIdentifier": .string(
                        description:
                            "Identifier from calendars_list of the calendar to move the event to, for when two have the same title. Takes precedence over calendar."
                    ),
                    "location": .anyOf([
                        .string(),
                        .null,
                    ]),
                    "notes": .anyOf([
                        .string(),
                        .null,
                    ]),
                    "url": .anyOf([
                        .string(format: .uri),
                        .null,
                    ]),
                    "isAllDay": .boolean(),
                    "availability": .string(
                        enum: EKEventAvailability.allCases.map { .string($0.stringValue) }
                    ),
                    "alarms": .anyOf([
                        .array(
                            description: "Replaces any existing alarms. Pass null to remove all alarms.",
                            items: .anyOf([
                                // Relative alarm (minutes before event)
                                .object(
                                    properties: [
                                        "type": .string(
                                            const: "relative"
                                        ),
                                        "minutes": .integer(
                                            description: "Minutes before the event start; negative is after"
                                        ),
                                        "sound": .string(
                                            enum: Sound.allCases.map { .string($0.rawValue) }
                                        ),
                                        "emailAddress": .string(
                                            description: "Address to notify. The user approves it on the Mac"
                                        ),
                                    ],
                                    required: ["minutes"],
                                    additionalProperties: false
                                ),
                                // Absolute alarm (specific date/time)
                                .object(
                                    properties: [
                                        "type": .string(
                                            const: "absolute"
                                        ),
                                        "datetime": .string(
                                            description:
                                                "Local time unless a time zone is given; date-only uses local midnight",
                                            format: .dateTime
                                        ),
                                        "sound": .string(
                                            enum: Sound.allCases.map { .string($0.rawValue) }
                                        ),
                                        "emailAddress": .string(
                                            description: "Address to notify. The user approves it on the Mac"
                                        ),
                                    ],
                                    required: ["type", "datetime"],
                                    additionalProperties: false
                                ),
                                // Proximity alarm (location-based)
                                .object(
                                    properties: [
                                        "type": .string(
                                            const: "proximity"
                                        ),
                                        "proximity": .string(
                                            default: "enter",
                                            enum: ["enter", "leave"]
                                        ),
                                        "locationTitle": .string(),
                                        "latitude": .number(
                                            minimum: -90,
                                            maximum: 90
                                        ),
                                        "longitude": .number(
                                            minimum: -180,
                                            maximum: 180
                                        ),
                                        "radius": .number(
                                            description: "In meters; omit for the system default",
                                            minimum: 0
                                        ),
                                        "sound": .string(
                                            enum: Sound.allCases.map { .string($0.rawValue) }
                                        ),
                                        "emailAddress": .string(
                                            description: "Address to notify. The user approves it on the Mac"
                                        ),
                                    ],
                                    required: ["type", "locationTitle", "latitude", "longitude"],
                                    additionalProperties: false
                                ),
                            ])
                        ),
                        .null,
                    ]),
                    "span": .string(
                        description: "For recurring events: only this occurrence, or this and all future events",
                        default: .string("thisEvent"),
                        enum: ["thisEvent", "futureEvents"]
                    ),
                ],
                required: ["identifier"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Update Event",
                readOnlyHint: false,
                destructiveHint: true,
                openWorldHint: false
            )
        ) { arguments in
            try arguments.rejectUnknownKeys(allowed: Self.updateProperties)

            // Isolate staged changes. A failed save must not leak into a later request.
            let store = EKEventStore()
            guard try await store.requestFullAccessToEvents() else {
                log.error("Calendar access not authorized")
                throw NSError(
                    domain: "CalendarError",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Calendar access not authorized"]
                )
            }

            guard case .string(let identifier) = arguments["identifier"] else {
                throw NSError(
                    domain: "CalendarError",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "Event identifier is required"]
                )
            }

            let span: EKSpan
            switch arguments["span"] {
            case nil, .string("thisEvent"):
                span = .thisEvent
            case .string("futureEvents"):
                span = .futureEvents
            case .string(let other):
                throw NSError(
                    domain: "CalendarError",
                    code: 2,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Invalid span \"\(other)\". Expected \"thisEvent\" or \"futureEvents\"."
                    ]
                )
            default:
                throw NSError(
                    domain: "CalendarError",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "Span must be a string."]
                )
            }

            // Every occurrence of a recurring event shares one identifier,
            // and `event(withIdentifier:)` always resolves it to the first occurrence.
            // When an occurrence date is given, refetch that exact occurrence so
            // `thisEvent` updates the right one and `futureEvents` starts from it.
            // Detached-exception identifiers carry an occurrence suffix
            // ("<series>/RID=<n>"); the shared resolver falls back to the
            // series prefix, and the occurrence date still selects the
            // exact occurrence.
            guard
                let resolved = self.eventPossiblyDetached(identifier, in: store)
            else {
                throw NSError(
                    domain: "CalendarError",
                    code: 3,
                    userInfo: [
                        NSLocalizedDescriptionKey: "No event found with identifier \(identifier)"
                    ]
                )
            }
            let anyOccurrence = resolved.event
            let seriesIdentifier = resolved.seriesIdentifier
            try self.requireWrite(anyOccurrence)

            let event: EKEvent
            switch arguments["occurrence"] {
            case .string(let occurrenceString):
                guard
                    let parsedOccurrence = ISO8601DateFormatter.parsedLenientISO8601Date(
                        fromISO8601String: occurrenceString
                    )
                else {
                    throw NSError(
                        domain: "CalendarError",
                        code: 2,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "Invalid occurrence date format. Expected ISO 8601 format."
                        ]
                    )
                }
                let occurrenceDate = Calendar.current.normalizedStartDate(
                    from: parsedOccurrence.date,
                    isDateOnly: parsedOccurrence.isDateOnly
                )
                guard
                    let occurrence = self.occurrence(
                        in: store,
                        ofEventWithIdentifier: seriesIdentifier,
                        startingAt: occurrenceDate
                    )
                else {
                    throw NSError(
                        domain: "CalendarError",
                        code: 3,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "No occurrence of event \(identifier) starts at \(occurrenceString)"
                        ]
                    )
                }
                event = occurrence
            case nil:
                if anyOccurrence.hasRecurrenceRules {
                    throw NSError(
                        domain: "CalendarError",
                        code: 2,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "Event \(identifier) is recurring. Pass the occurrence parameter: the start date of the occurrence to update."
                        ]
                    )
                }
                event = anyOccurrence
            default:
                throw NSError(
                    domain: "CalendarError",
                    code: 2,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Occurrence must be an ISO 8601 date string."
                    ]
                )
            }

            // Check write access in the calendar of the event that is actually updated.
            try self.requireWrite(event)
            let oldKey = self.key(for: event)

            // Validate the entire change before mutating this occurrence.
            var newStartDate: Date? = nil
            switch arguments["start"] {
            case nil: break
            case .string(let startDateString):
                guard
                    let parsedStart = ISO8601DateFormatter.parsedLenientISO8601Date(
                        fromISO8601String: startDateString
                    )
                else {
                    throw NSError(
                        domain: "CalendarError",
                        code: 2,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "Invalid start date format. Expected ISO 8601 format."
                        ]
                    )
                }
                newStartDate = Calendar.current.normalizedStartDate(
                    from: parsedStart.date,
                    isDateOnly: parsedStart.isDateOnly
                )
            default:
                throw NSError(
                    domain: "CalendarError",
                    code: 2,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Start must be an ISO 8601 date string."
                    ]
                )
            }

            var newEndDate: Date? = nil
            var newEndIsDateOnly = false
            switch arguments["end"] {
            case nil: break
            case .string(let endDateString):
                guard
                    let parsedEnd = ISO8601DateFormatter.parsedLenientISO8601Date(
                        fromISO8601String: endDateString
                    )
                else {
                    throw NSError(
                        domain: "CalendarError",
                        code: 2,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "Invalid end date format. Expected ISO 8601 format."
                        ]
                    )
                }
                newEndIsDateOnly = parsedEnd.isDateOnly
                newEndDate = Calendar.current.normalizedStartDate(
                    from: parsedEnd.date,
                    isDateOnly: parsedEnd.isDateOnly
                )
            default:
                throw NSError(
                    domain: "CalendarError",
                    code: 2,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "End must be an ISO 8601 date string."
                    ]
                )
            }

            // Compute effective all-day state and snap boundaries before validating the range
            // so converting a timed event to all-day with a date-only end does not falsely fail.
            switch arguments["isAllDay"] {
            case nil, .bool: break
            default:
                throw NSError(
                    domain: "CalendarError",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "isAllDay must be a boolean."]
                )
            }

            let effectiveIsAllDay: Bool
            if case .bool(let isAllDay) = arguments["isAllDay"] {
                effectiveIsAllDay = isAllDay
            } else {
                effectiveIsAllDay = event.isAllDay
            }

            var resolvedStart = newStartDate ?? event.startDate
            var resolvedEnd = newEndDate ?? event.endDate
            if effectiveIsAllDay, let startToSnap = resolvedStart, let endToSnap = resolvedEnd {
                let calendar = Calendar.current
                var startComponents = calendar.dateComponents([.year, .month, .day], from: startToSnap)
                startComponents.hour = 0
                startComponents.minute = 0
                startComponents.second = 0

                var endComponents = calendar.dateComponents([.year, .month, .day], from: endToSnap)
                endComponents.hour = 23
                endComponents.minute = 59
                endComponents.second = 59

                guard let snappedStart = calendar.date(from: startComponents),
                    let snappedEnd = calendar.date(from: endComponents)
                else {
                    throw NSError(
                        domain: "CalendarError",
                        code: 2,
                        userInfo: [NSLocalizedDescriptionKey: "Could not resolve all-day boundaries."]
                    )
                }
                resolvedStart = snappedStart
                resolvedEnd = snappedEnd
            }

            // An inverted range only fails at save, after the shared EKEvent
            // has been mutated; check the effective bounds first.
            if let effectiveStart = resolvedStart, let effectiveEnd = resolvedEnd, effectiveEnd < effectiveStart {
                let formatter = ISO8601DateFormatter()
                formatter.timeZone = .current
                throw NSError(
                    domain: "CalendarError",
                    code: 2,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "End date \(formatter.string(from: effectiveEnd)) is before start date \(formatter.string(from: effectiveStart))."
                    ]
                )
            }

            // Move to another calendar when requested; an unmatched title or
            // identifier is an error rather than a silent default.
            for name in ["calendar", "calendarIdentifier"] where arguments[name]?.isNull == true {
                throw ArgumentError.invalid("\(name) must be a string")
            }
            let selection = self.calendarSelectionStore.selection
            let targetCalendar = try selection.destination(
                identifier: arguments.string("calendarIdentifier"),
                named: arguments.string("calendar"),
                in: store.calendars(for: .event)
            )
            if let targetCalendar {
                try selection.requireWrite(
                    targetCalendar,
                    editable: targetCalendar.allowsContentModifications,
                    owned: self.createdEvents.contains(oldKey)
                )
            }

            var newURL: URL? = nil
            switch arguments["url"] {
            case nil, .null: break
            case .string(let urlString):
                // .uri is absolute by definition; URL(string:) alone would
                // accept relative references like an empty string.
                guard let url = URL(string: urlString), url.scheme != nil else {
                    throw NSError(
                        domain: "CalendarError",
                        code: 2,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "URL \"\(urlString)\" must be absolute (carry a scheme)."
                        ]
                    )
                }
                newURL = url
            default:
                throw NSError(
                    domain: "CalendarError",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "URL must be a string or null."]
                )
            }

            // inputSchema is advertised, not enforced: a present argument
            // of the wrong shape is an error, never a silent no-op.
            try Self.validateStringOrNull(arguments["title"], name: "Title")
            try Self.validateStringOrNull(arguments["location"], name: "Location")
            try Self.validateStringOrNull(arguments["notes"], name: "Notes")

            if case .string(let availability) = arguments["availability"] {
                guard
                    EKEventAvailability.allCases.contains(where: {
                        $0.stringValue == availability.lowercased()
                    })
                else {
                    throw NSError(
                        domain: "CalendarError",
                        code: 2,
                        userInfo: [
                            NSLocalizedDescriptionKey:
                                "Invalid availability \"\(availability)\". Expected one of \(EKEventAvailability.allCases.map(\.stringValue).joined(separator: ", "))."
                        ]
                    )
                }
            } else if arguments["availability"] != nil {
                throw NSError(
                    domain: "CalendarError",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "Availability must be a string."]
                )
            }

            var newAlarms: [EKAlarm]?
            var clearAlarms = false
            switch arguments["alarms"] {
            case nil: break
            case .array(let alarmConfigs):
                // Built in full before any mutation so a malformed entry
                // cannot replace an event's alarms with a partial list.
                newAlarms = try alarmConfigs.map { try Self.alarm(from: $0) }
            case .null:
                clearAlarms = true
            default:
                throw NSError(
                    domain: "CalendarError",
                    code: 2,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Alarms must be an array of alarm configurations or null."
                    ]
                )
            }

            #if os(macOS)
                try await self.approveEmailAlarms(
                    of: [EmailAlarms(arguments, title: event.title, notes: event.notes)],
                    label: "Event",
                    tool: "events_update",
                    action: "Update Event"
                )
            #endif

            return try await self.runWrite {
                // The person can hide or limit a calendar while the window is open.
                try self.requireWrite(event)
                if let targetCalendar {
                    try self.calendarSelectionStore.selection.requireWrite(
                        targetCalendar,
                        editable: targetCalendar.allowsContentModifications,
                        owned: self.createdEvents.contains(oldKey)
                    )
                }

                if case .string(let title) = arguments["title"] {
                    event.title = title
                } else if case .null = arguments["title"] {
                    event.title = nil
                }

                if let targetCalendar {
                    event.calendar = targetCalendar
                }

                if case .string(let location) = arguments["location"] {
                    event.location = location
                } else if case .null = arguments["location"] {
                    event.location = nil
                }

                if case .string(let notes) = arguments["notes"] {
                    event.notes = notes
                } else if case .null = arguments["notes"] {
                    event.notes = nil
                }

                if let newURL {
                    event.url = newURL
                } else if case .null = arguments["url"] {
                    event.url = nil
                }

                if case .string(let availability) = arguments["availability"] {
                    event.availability = EKEventAvailability(availability)
                }

                var newIsAllDay: Bool?
                if case .bool(let isAllDay) = arguments["isAllDay"] {
                    newIsAllDay = isAllDay
                }
                Self.setDates(
                    of: event,
                    start: newStartDate,
                    end: newEndDate,
                    endIsDateOnly: newEndIsDateOnly,
                    isAllDay: newIsAllDay
                )

                if let newAlarms {
                    event.alarms = newAlarms
                } else if clearAlarms {
                    event.alarms = []
                }

                do {
                    try store.save(event, span: span)
                } catch {
                    event.rollback()
                    throw error
                }
                if let oldKey, oldKey != self.key(for: event) {
                    self.createdEvents.record(self.key(for: event), replacing: oldKey)
                }

                var result = Event(event)
                result.identifier = event.eventIdentifier
                return result
            }
        }
    }

    /// Changes when an event happens. A `nil` argument leaves that part of the event as it is.
    ///
    /// The last day of an all-day event is the day of a date-only end,
    /// or the last day that the event reaches into:
    /// an event that ends at midnight doesn't cover the day that starts then.
    static func setDates(
        of event: EKEvent,
        start: Date?,
        end: Date?,
        endIsDateOnly: Bool = false,
        isAllDay: Bool?,
        calendar: Calendar = .current
    ) {
        // EventKit removes or moves alarms, in place, when isAllDay changes.
        let wasAllDay = event.isAllDay
        let alarms = event.alarms?.compactMap { $0.copy() as? EKAlarm }
        defer {
            if event.isAllDay != wasAllDay, let alarms {
                event.alarms = alarms
            }
        }

        guard isAllDay ?? event.isAllDay else {
            // EventKit cuts the dates of an all-day event to whole days when they're set.
            if isAllDay == false {
                event.isAllDay = false
            }
            if let start {
                event.startDate = start
            }
            if let end {
                event.endDate = end
            }
            return
        }

        // An already-all-day event that moves one bound without resending
        // isAllDay still snaps to whole days, as in events_create.
        let first: Date = start ?? event.startDate
        var last: Date = end ?? event.endDate
        if !endIsDateOnly, last > first, last == calendar.startOfDay(for: last) {
            last = calendar.date(byAdding: .day, value: -1, to: last)!
        }

        var startComponents = calendar.dateComponents([.year, .month, .day], from: first)
        startComponents.hour = 0
        startComponents.minute = 0
        startComponents.second = 0

        var endComponents = calendar.dateComponents([.year, .month, .day], from: last)
        endComponents.hour = 23
        endComponents.minute = 59
        endComponents.second = 59

        // Setting this after the dates would move them for an event in another time zone.
        if isAllDay == true {
            event.isAllDay = true
        }
        event.startDate = calendar.date(from: startComponents)!
        event.endDate = calendar.date(from: endComponents)!
    }

    /// inputSchema is advertised, not enforced: a present value of any
    /// other shape is rejected rather than treated as omitted.
    private static func validateStringOrNull(_ value: Value?, name: String) throws {
        switch value {
        case nil, .string, .null: return
        default:
            throw NSError(
                domain: "CalendarError",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "\(name) must be a string or null."]
            )
        }
    }

    /// The integer a JSON Schema "integer" accepts, whether the decoder
    /// produced an Int or an integral Double (30.0).
    private static func integer(_ value: Value?) -> Int? {
        switch value {
        case .int(let int): return int
        case .double(let double) where double.rounded() == double:
            return Int(exactly: double)
        default: return nil
        }
    }

    /// The recurrence rule of a new event, in the forms that the reminders tools
    /// accept, or nil for an event that doesn't repeat.
    static func recurrenceRule(from value: Value?) throws -> EKRecurrenceRule? {
        switch value {
        case nil, .null:
            return nil
        case .string(let spec):
            switch try RemindersQuery.parseRecurrence(spec) {
            case .clear: return nil
            case .rule(let rule): return RemindersService.recurrenceRule(from: rule)
            }
        case .object(let config):
            return try RemindersService.recurrenceRule(from: config)
        default:
            // inputSchema is advertised, not enforced: a present value of any
            // other shape is an error, not a silently non-recurring event.
            throw NSError(
                domain: "CalendarError",
                code: 2,
                userInfo: [
                    NSLocalizedDescriptionKey: "Recurrence must be a spec string or an object."
                ]
            )
        }
    }

    /// Builds an alarm from an alarm configuration object, throwing on any
    /// malformed entry: a silent nil would drop out of compactMap and
    /// replace an event's alarms with a shorter, partial list.
    private static func alarm(from value: Value) throws -> EKAlarm {
        guard case .object(let config) = value else {
            throw NSError(
                domain: "CalendarError",
                code: 2,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Invalid alarm configuration. Expected an object with type relative, absolute, or proximity."
                ]
            )
        }

        var alarm: EKAlarm

        // inputSchema is advertised, not enforced: a present type of the
        // wrong shape is the caller's choice failing, not the relative
        // default.
        let alarmType: String
        switch config["type"] {
        case nil: alarmType = "relative"
        case .string(let type): alarmType = type
        default:
            throw NSError(
                domain: "CalendarError",
                code: 2,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Alarm type must be a string; expected relative, absolute, or proximity."
                ]
            )
        }
        switch alarmType {
        case "relative":
            guard let minutes = Self.integer(config["minutes"]) else {
                throw NSError(
                    domain: "CalendarError",
                    code: 2,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Relative alarm requires integer minutes."
                    ]
                )
            }
            alarm = EKAlarm(relativeOffset: -Double(minutes) * 60)

        case "absolute":
            guard case .string(let datetimeString) = config["datetime"] else {
                throw NSError(
                    domain: "CalendarError",
                    code: 2,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Absolute alarm requires an ISO 8601 datetime string."
                    ]
                )
            }
            // Date-only values mean local midnight, like every other date
            // parameter of these tools.
            guard
                let parsed = ISO8601DateFormatter.parsedLenientISO8601Date(
                    fromISO8601String: datetimeString
                )
            else {
                throw NSError(
                    domain: "CalendarError",
                    code: 2,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Absolute alarm datetime is not a valid ISO 8601 datetime."
                    ]
                )
            }
            alarm = EKAlarm(
                absoluteDate: Calendar.current.normalizedStartDate(
                    from: parsed.date,
                    isDateOnly: parsed.isDateOnly
                )
            )

        case "proximity":
            guard case .string(let locationTitle) = config["locationTitle"] else {
                throw NSError(
                    domain: "CalendarError",
                    code: 2,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Proximity alarm requires a locationTitle string."
                    ]
                )
            }
            guard
                let latitude = Self.number(config["latitude"]),
                let longitude = Self.number(config["longitude"])
            else {
                throw NSError(
                    domain: "CalendarError",
                    code: 2,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Proximity alarm requires numeric latitude and longitude alongside locationTitle."
                    ]
                )
            }
            guard (-90.0 ... 90.0).contains(latitude) else {
                throw NSError(
                    domain: "CalendarError",
                    code: 2,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Latitude \(latitude) is outside the geographic range of -90 to 90 degrees."
                    ]
                )
            }
            guard (-180.0 ... 180.0).contains(longitude) else {
                throw NSError(
                    domain: "CalendarError",
                    code: 2,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Longitude \(longitude) is outside the geographic range of -180 to 180 degrees."
                    ]
                )
            }
            // EKStructuredLocation uses the system default radius
            // when its radius is 0,
            // so an absent radius stays at 0.
            // A present radius must be a number of meters that is not negative.
            let radius: Double
            switch config["radius"] {
            case nil: radius = 0
            case .int(let value): radius = Double(value)
            case .double(let value): radius = value
            default:
                throw NSError(
                    domain: "CalendarError",
                    code: 2,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Proximity alarm radius must be a number of meters."
                    ]
                )
            }
            guard radius >= 0 else {
                throw NSError(
                    domain: "CalendarError",
                    code: 2,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Radius \(radius) is negative; a geofence radius is zero or more meters."
                    ]
                )
            }
            switch config["proximity"] {
            case nil, .string("enter"), .string("leave"): break
            case .string(let other):
                throw NSError(
                    domain: "CalendarError",
                    code: 2,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Invalid proximity \"\(other)\". Expected \"enter\" or \"leave\"."
                    ]
                )
            default:
                throw NSError(
                    domain: "CalendarError",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "Proximity must be a string."]
                )
            }

            alarm = EKAlarm()

            let structuredLocation = EKStructuredLocation(title: locationTitle)
            structuredLocation.geoLocation = CLLocation(
                latitude: latitude,
                longitude: longitude
            )
            structuredLocation.radius = radius

            alarm.proximity = config["proximity"]?.stringValue == "leave" ? .leave : .enter
            alarm.structuredLocation = structuredLocation

        default:
            throw NSError(
                domain: "CalendarError",
                code: 2,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Unknown alarm type \(alarmType). Expected relative, absolute, or proximity."
                ]
            )
        }

        if let soundValue = config["sound"] {
            guard case .string(let soundName) = soundValue else {
                throw NSError(
                    domain: "CalendarError",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "Alarm sound must be a string."]
                )
            }
            guard Sound(rawValue: soundName) != nil else {
                throw NSError(
                    domain: "CalendarError",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "Unknown alarm sound \"\(soundName)\"."]
                )
            }
            #if os(macOS)
                alarm.soundName = soundName
            #endif
        }

        #if os(macOS)
            switch config["emailAddress"] {
            case nil: break
            case .string(let email): alarm.emailAddress = email
            default:
                throw NSError(
                    domain: "CalendarError",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "Alarm emailAddress must be a string."]
                )
            }
        #endif

        return alarm
    }

    /// The double a JSON Schema "number" accepts, whether the decoder
    /// produced an Int (no fraction) or a Double.
    private static func number(_ value: Value?) -> Double? {
        switch value {
        case .double(let double): return double
        case .int(let int): return Double(int)
        default: return nil
        }
    }

    /// The event calendars clients may see.
    private func sharedCalendars() -> [EKCalendar] {
        calendarSelectionStore.selection.filter(eventStore.calendars(for: .event))
    }

    /// Every calendar on this Mac, grouped by account, for choosing which to share.
    ///
    /// The accounts are in Finder order of name,
    /// and the calendars in each account are in Finder order of title,
    /// then in order of identifier.
    func calendarsBySource() -> [(source: String, calendars: [EKCalendar])] {
        EKCalendar.groupedBySource(eventStore.calendars(for: .event))
    }

    /// Resolves the exact occurrence of a recurring event at a start date. Detached
    /// exceptions from earlier `thisEvent` edits carry `<series-id>/RID=<n>` instead of
    /// the series identifier, so match that prefix as well.
    private func occurrence(
        in eventStore: EKEventStore,
        ofEventWithIdentifier identifier: String,
        startingAt date: Date
    ) -> EKEvent? {
        let predicate = eventStore.predicateForEvents(
            withStart: date,
            end: date.addingTimeInterval(1),
            calendars: nil
        )
        return eventStore.events(matching: predicate).first {
            guard let occurrenceIdentifier = $0.eventIdentifier, isShared($0) else { return false }
            return
                (occurrenceIdentifier == identifier || occurrenceIdentifier.hasPrefix(identifier + "/"))
                && abs($0.startDate.timeIntervalSince(date)) < 1
        }
    }

    /// Whether the event is in a shared calendar.
    ///
    /// An event in a calendar that isn't shared is treated as if it didn't exist,
    /// so a client that sends only its identifier learns nothing about the calendar.
    private func isShared(_ event: EKEvent) -> Bool {
        guard let calendar = event.calendar else { return false }
        return calendarSelectionStore.selection.isSelected(calendar.calendarIdentifier)
    }

    /// Resolves an event identifier that may carry a detached-exception
    /// suffix ("<series>/RID=<n>"), which `event(withIdentifier:)` does not
    /// resolve, returning the event and the series identifier its occurrences
    /// are addressed by.
    private func eventPossiblyDetached(_ identifier: String, in eventStore: EKEventStore) -> (
        event: EKEvent, seriesIdentifier: String
    )? {
        if let event = eventStore.event(withIdentifier: identifier) {
            return isShared(event) ? (event, identifier) : nil
        }
        guard let separator = identifier.range(of: "/RID=") else { return nil }
        let prefix = String(identifier[..<separator.lowerBound])
        guard let event = eventStore.event(withIdentifier: prefix), isShared(event) else { return nil }
        return (event, prefix)
    }
}

extension CalendarService {
    // The properties in the input schemas of the tools that change events.
    static let createProperties: Set<String> = [
        "title", "start", "end", "calendar", "calendarIdentifier", "location", "notes", "url", "isAllDay",
        "availability", "alarms", "recurrence",
    ]
    static let updateProperties: Set<String> = [
        "identifier", "title", "start", "end", "occurrence", "calendar", "calendarIdentifier", "location", "notes",
        "url", "isAllDay", "availability", "alarms", "span",
    ]
    static let deleteProperties: Set<String> = ["identifier", "start", "span"]

    /// Throws if `events_create` would ignore an argument, because it's unknown or has the wrong type.
    /// The tool checks its other arguments where it reads them.
    static func checkCreateArguments(_ arguments: [String: Value]) throws {
        try arguments.rejectUnknownKeys(allowed: createProperties)
        _ = try arguments.bool("isAllDay")
        for name in ["location", "notes", "availability"] {
            _ = try arguments.string(name)
        }
    }

    /// The arguments of `events_fetch`.
    struct FetchFilters {
        /// The values that `status` can have.
        static let statuses = ["none", "tentative", "confirmed", "canceled"]

        let start: (date: Date, isDateOnly: Bool)?
        let end: (date: Date, isDateOnly: Bool)?
        /// The names of the calendars to fetch from, or an empty array for every shared calendar.
        let calendars: [String]
        let query: String?
        let includeAllDay: Bool
        let status: String?
        let availability: String?
        let hasAlarms: Bool?
        let isRecurring: Bool?

        init(_ arguments: [String: Value]) throws {
            start = try arguments.date("start")
            end = try arguments.date("end")
            calendars = try arguments.strings("calendars") ?? []
            query = try arguments.string("query")
            includeAllDay = try arguments.bool("includeAllDay") ?? true
            status = try arguments.string("status", oneOf: Self.statuses)
            availability = try arguments.string(
                "availability",
                oneOf: EKEventAvailability.allCases.map(\.stringValue)
            )
            hasAlarms = try arguments.bool("hasAlarms")
            isRecurring = try arguments.bool("isRecurring")
        }
    }

    /// Searches a date range for events, three years at a time.
    ///
    /// `EKEventStore.predicateForEvents(withStart:end:calendars:)` shortens a range
    /// of more than four years to its first four years, without an error.
    ///
    /// An event that crosses from one part into the next is found in both.
    /// It's returned once, from the part that it starts in,
    /// or from the first part if it starts before the range.
    ///
    /// - Throws: ``ArgumentError`` when the range is longer than 200 years,
    ///   or `CancellationError` when the task is cancelled before the last search.
    static func searchInParts<Element>(
        from start: Date,
        to end: Date,
        calendar: Calendar = .current,
        startDate: (Element) -> Date,
        search: (_ start: Date, _ end: Date) -> [Element]
    ) throws -> [Element] {
        guard let limit = calendar.date(byAdding: .year, value: 200, to: start), end <= limit else {
            throw ArgumentError.invalid("end must not be more than 200 years after start")
        }

        var found: [Element] = []
        var partStart = start
        while true {
            // Each search is synchronous, so a cancelled task can stop only between them.
            try Task.checkCancellation()
            let next = calendar.date(byAdding: .year, value: 3, to: partStart) ?? end
            let isFirst = partStart == start
            let isLast = next >= end
            let partEnd = isLast ? end : next
            // Searching from a second earlier finds an event without a length right where two parts meet.
            let searchStart = isFirst ? start : partStart.addingTimeInterval(-1)
            found += search(searchStart, partEnd).filter {
                let date = startDate($0)
                return (isFirst || date >= partStart) && (isLast || date < partEnd)
            }
            if isLast { return found }
            partStart = partEnd
        }
    }
}

/// What one event or reminder would send with the email alarms that a call gives it.
struct EmailAlarms {
    let title: String?
    let notes: String?
    let addresses: [String]

    /// Reads the alarms in every argument that takes one. `title` and `notes` are those the item has now,
    /// for a call that leaves them out, and `current` the addresses its alarms already have.
    init(_ arguments: [String: Value], title: String? = nil, notes: String? = nil, current: [String] = []) {
        self.title = arguments["title"].map(\.stringValue) ?? title
        self.notes = arguments["notes"].map(\.stringValue) ?? notes
        let alarms =
            (arguments["alarms"]?.arrayValue ?? [])
            + ["alarm", "location_alarm"].compactMap { arguments[$0] }
        addresses = alarms.compactMap { $0.objectValue?["emailAddress"]?.stringValue }.filter { address in
            !address.isEmpty && !current.contains { $0.caseInsensitiveCompare(address) == .orderedSame }
        }
    }
}

#if os(macOS)
    extension Service {
        /// An email alarm can send its event or reminder to any address that the call names, so the person
        /// approves it first, as for anything else that reaches another person. A call without one isn't asked about.
        func approveEmailAlarms(
            of items: [EmailAlarms],
            label: String,
            tool: String,
            action: String,
            confirmer: any OutboundConfirming = MacOutboundConfirmer(),
            defaults: UserDefaults = .standard
        ) async throws {
            let items = items.filter { !$0.addresses.isEmpty }
            guard !items.isEmpty else { return }
            var addresses: [String] = []
            for address in items.flatMap(\.addresses) where !addresses.contains(address) { addresses.append(address) }
            let notes = items.compactMap(\.notes).filter { !$0.isEmpty }
            let request = OutboundConfirmationRequest(
                action: action,
                clientName: ToolCallContext.clientName,
                details: [
                    .init(label: "Email alarm to", value: addresses.joined(separator: ", "), maxLength: 4000),
                    .init(label: label, value: items.compactMap(\.title).joined(separator: ", "), maxLength: 4000),
                ],
                body: notes.isEmpty ? nil : notes.joined(separator: "\n\n")
            )
            try await confirmer.approve(request) {
                // The person can turn the setting off while the window is open.
                guard areWritesEnabled(defaults: defaults) else { throw WritesDisabledError(tool: tool) }
            }
        }
    }
#endif
