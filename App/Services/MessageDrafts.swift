import CryptoKit
import Foundation

/// Messages shown on a draft card in a chat and not sent yet.
///
/// The card gets a key with its draft, in the part of the result that only a card reads. Pressing Send on the card
/// sends the key back, so a call with the right key came from the card and not from the model. Each draft is sent at
/// most once, and exactly as the card showed it: the call names the draft, never its text or recipient.
///
/// Waiting drafts are kept in a file that only this account can read, so a card still works after iMCP+ restarts.
actor MessageDrafts {
    static let shared = MessageDrafts(
        file: URL.applicationSupportDirectory.appending(path: "iMCP/MessageDrafts.json")
    )

    /// The setting that lets Send on a card stand in for the Mac's own confirmation.
    static let sendsFromCardKey = "sendFromDraftCards"

    static let lifetime: TimeInterval = 60 * 60
    private static let limit = 100

    struct Draft: Codable, Sendable {
        let request: MessageService.SendRequest
        let target: MessageService.SendTarget
        fileprivate let keyHash: Data
        fileprivate let expires: Date
        fileprivate var state: State = .waiting
    }

    fileprivate enum State: String, Codable { case waiting, sending, sent }

    enum Failure: ClientReadableError, Equatable {
        case unknown, sending, sent

        var errorDescription: String? {
            switch self {
            case .unknown: "This draft has expired. Ask for it again. Nothing was sent."
            case .sending: "This draft is already being sent."
            case .sent: "iMCP+ already tried to send this draft, so it wasn't sent again. Check Messages."
            }
        }
    }

    private var drafts: [String: Draft]
    private let file: URL?

    init(file: URL? = nil, now: Date = Date()) {
        self.file = file
        var kept: [String: Draft] = [:]
        if let file, let data = try? Data(contentsOf: file) {
            kept = ((try? JSONDecoder().decode([String: Draft].self, from: data)) ?? [:]).filter {
                $0.value.expires > now
            }
            // A send that iMCP+ quit during may have gone out.
            for (id, draft) in kept where draft.state == .sending { kept[id]?.state = .sent }
        }
        drafts = kept
        Self.save(kept, to: file)
    }

    private static func hash(_ key: String) -> Data { Data(SHA256.hash(data: Data(key.utf8))) }

    /// A file that can't be written is removed, so an old copy can't bring back a draft that was sent.
    private static func save(_ drafts: [String: Draft], to file: URL?) {
        guard let file else { return }
        let manager = FileManager.default
        guard !drafts.isEmpty else {
            try? manager.removeItem(at: file)
            return
        }
        do {
            try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let new = file.appendingPathExtension("new")
            try? manager.removeItem(at: new)
            guard
                manager.createFile(
                    atPath: new.path,
                    contents: try JSONEncoder().encode(drafts),
                    attributes: [.posixPermissions: 0o600]
                )
            else { throw CocoaError(.fileWriteUnknown) }
            guard rename(new.path, file.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        } catch {
            try? manager.removeItem(at: file)
        }
    }

    private func save() { Self.save(drafts, to: file) }

    private func removeExpired(now: Date = Date()) {
        drafts = drafts.filter { $0.value.expires > now }
        save()
    }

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
            keyHash: Self.hash(key),
            expires: now.addingTimeInterval(Self.lifetime)
        )
        save()
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.lifetime + 1))
            await self?.removeExpired()
        }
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
        save()
        return (draft, key.map(Self.hash) == draft.keyHash)
    }

    /// Ends a send. A draft that certainly didn't go out can be sent again from its card.
    func finish(_ id: String, mayHaveSent: Bool) {
        drafts[id]?.state = mayHaveSent ? .sent : .waiting
        save()
    }
}

/// Answers for a person who pressed Send on the message's own card.
struct ApprovedOnCard: OutboundConfirming {
    func confirm(_ request: OutboundConfirmationRequest) async -> OutboundConfirmationAnswer { .approved }
}
