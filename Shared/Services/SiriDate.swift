import Foundation

/// Dates as Siri's actions pass them to a tool and read them back to the person.
enum SiriDate {
    /// The moment with its offset, so a Mac in another time zone keeps it.
    static func text(_ date: Date, timeZone: TimeZone = .current) -> String {
        date.formatted(
            Date.ISO8601FormatStyle(timeZone: timeZone).year().month().day().time(includingFractionalSeconds: false)
                .timeZone(separator: .colon)
        )
    }

    static func spoken(_ date: Date) -> String {
        date.formatted(date: .complete, time: .shortened)
    }
}
