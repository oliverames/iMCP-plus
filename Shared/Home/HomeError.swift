import Foundation

struct HomeError: ClientReadableError, CustomStringConvertible {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
    var description: String { message }
}

extension HomeError {
    /// Returns the error that a Home tool call throws for `error`.
    ///
    /// A `CancellationError` passes through unchanged,
    /// so that the server sends no response to a call that the client cancelled.
    /// Any other error becomes a `HomeError` with the message that `message` gives for it.
    static func toolCallError(for error: any Error, message: (any Error) -> String) -> any Error {
        if error is CancellationError { return error }
        return HomeError(message(error))
    }

    /// Returns the error for a call that HomeKit refused without a usable reason.
    ///
    /// The message keeps HomeKit's description, domain, and code,
    /// and says what is known about the cause.
    static func unexplainedRefusal(_ error: NSError) -> HomeError {
        HomeError(
            "\(error.localizedDescription) (\(error.domain) \(error.code)) HomeKit refused this call. It has refused an iMCP+ Helper that had no window, likely because it counted the helper as running in the background. Whether the helper's hidden window prevents this isn't confirmed."
        )
    }

    /// Returns whether HomeKit's error is one of those refusals.
    ///
    /// HomeKit reports them as `HMErrorDomain` code 80
    /// ("Missing entitlement for API.")
    /// or as code 14 in the private `HMFErrorDomain` ("Request not handled.").
    /// A helper with no window got code 80 for a characteristic read
    /// and "Request not handled" for accessory identification.
    /// Scene action edits have been reported to fail the same way.
    /// That the missing window is the cause is an inference.
    /// The domains are matched by name,
    /// because `HMFErrorDomain` is private
    /// and native macOS targets can't use HomeKit's `HMErrorDomain` constant.
    static func isUnexplainedRefusal(_ error: NSError) -> Bool {
        switch (error.domain, error.code) {
        case ("HMErrorDomain", 80), ("HMFErrorDomain", 14): return true
        default: return false
        }
    }
}
