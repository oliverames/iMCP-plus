import Foundation

/// Messages shown on a draft card in a chat and not sent yet.
///
/// The card gets a key with its draft, in the part of the result that only a card reads. Pressing Send on the card
/// sends the key back, so a call with the right key came from the card and not from the model. Each draft is sent at
/// most once, and exactly as the card showed it: the call names the draft, never its text or recipient.
actor MessageDrafts {
    static let shared = MessageDrafts()

    /// The setting that lets Send on a card stand in for the Mac's own confirmation.
    static let sendsFromCardKey = "sendFromDraftCards"

    static let lifetime: TimeInterval = 60 * 60
    private static let limit = 100

    struct Draft: Sendable {
        let request: MessageService.SendRequest
        let target: MessageService.SendTarget
        fileprivate let key: String
        fileprivate let expires: Date
        fileprivate var state: State = .waiting
    }

    fileprivate enum State { case waiting, sending, sent }

    enum Failure: LocalizedError, Equatable {
        case unknown, sending, sent

        var errorDescription: String? {
            switch self {
            case .unknown: "This draft has expired. Ask for it again. Nothing was sent."
            case .sending: "This draft is already being sent."
            case .sent: "iMCP+ already tried to send this draft, so it wasn't sent again. Check Messages."
            }
        }
    }

    private var drafts: [String: Draft] = [:]

    func add(
        _ request: MessageService.SendRequest,
        target: MessageService.SendTarget,
        now: Date = Date()
    ) -> (id: String, key: String) {
        drafts = drafts.filter { $0.value.expires > now }
        if drafts.count >= Self.limit, let oldest = drafts.min(by: { $0.value.expires < $1.value.expires }) {
            drafts[oldest.key] = nil
        }
        let id = UUID().uuidString
        let key = UUID().uuidString + UUID().uuidString
        drafts[id] = Draft(
            request: request,
            target: target,
            key: key,
            expires: now.addingTimeInterval(Self.lifetime)
        )
        return (id, key)
    }

    /// Takes the draft to send it. `fromCard` is whether the key is the one its card was given.
    func take(_ id: String, key: String?, now: Date = Date()) throws -> (draft: Draft, fromCard: Bool) {
        guard let draft = drafts[id], draft.expires > now else { throw Failure.unknown }
        switch draft.state {
        case .sending: throw Failure.sending
        case .sent: throw Failure.sent
        case .waiting: break
        }
        drafts[id]?.state = .sending
        return (draft, key == draft.key)
    }

    /// Ends a send. A draft that certainly didn't go out can be sent again from its card.
    func finish(_ id: String, mayHaveSent: Bool) {
        drafts[id]?.state = mayHaveSent ? .sent : .waiting
    }
}

/// Answers for a person who pressed Send on the message's own card.
struct ApprovedOnCard: OutboundConfirming {
    func confirm(_ request: OutboundConfirmationRequest) async -> OutboundConfirmationAnswer { .approved }
}
