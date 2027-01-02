import AppKit
import OSLog
import os
import SQLite3
import iMessage
import UniformTypeIdentifiers

private let log = Logger.service("messages")
private let messagesDirectoryPath = FileManager.userHomeDirectoryURL.appendingPathComponent("Library/Messages").path
private let messagesDatabasePath = messagesDirectoryPath + "/chat.db"
private let messagesDatabaseBookmarkKey: String = "me.mattt.iMCP.messagesDatabaseBookmark"
private let messagesAttachmentsBookmarkKey: String = "me.mattt.iMCP.messagesAttachmentsBookmark"
private let defaultLimit = 30
private let defaultAttachmentMaxBytes = 25 * 1024 * 1024

/// Files are served base64-encoded, so one read allocates several times the
/// file's size; the ceiling keeps a single call from taking the process down.
private let maxAttachmentMaxBytes = 100 * 1024 * 1024

final class MessageService: NSObject, Service, NSOpenSavePanelDelegate {
    static let shared = MessageService()

    /// Asks the person to approve each send. Tests replace it so that no window opens.
    private let confirmer: any OutboundConfirming
    private let drafts: MessageDrafts
    private let defaults: UserDefaults
    /// Rejects a known Automation denial before the person is asked.
    private let automationCheck: @Sendable () async throws -> Void
    /// Puts a file where Messages can read it. Tests replace it so that no helper is needed.
    private let stager: AttachmentStager

    init(
        confirmer: any OutboundConfirming = MacOutboundConfirmer(),
        drafts: MessageDrafts = .shared,
        defaults: UserDefaults = .standard,
        automationCheck: @escaping @Sendable () async throws -> Void = {
            try await MessageService.checkAutomationPermission()
        },
        stager: AttachmentStager = .helper
    ) {
        self.confirmer = confirmer
        self.drafts = drafts
        self.defaults = defaults
        self.stager = stager
        self.automationCheck = automationCheck
        super.init()
    }

    /// Sending reaches another person, so it stays off until the person turns on "Allow tools that make changes",
    /// and each send is confirmed in a window whether or not it is on, unless Approve automatically is on.
    var writesEnabledByDefault: Bool { false }

    /// Whether the once-per-launch warning about a grant on `chat.db` alone has been logged.
    /// Tool calls run concurrently, so the check-and-set is guarded.
    private let fileGrantWarningLogged = OSAllocatedUnfairLock(initialState: false)

    /// Set while the Attachments folder picker is on screen, so the shared
    /// panel delegate enables that folder for that panel alone.
    private var activePanelAcceptsAttachments = false

    func activate() async throws {
        try await activate(offeringUpgrade: true)
    }

    /// Makes sure the database is reachable, asking for the Messages folder when nothing is
    /// granted yet. `offeringUpgrade` decides what happens with a grant on `chat.db` alone, as
    /// earlier versions requested: that grant cannot reach the write-ahead log next to it,
    /// where Messages keeps everything since its last checkpoint, so the newest messages stay
    /// invisible for hours. The menu-bar toggle passes `true` and offers the folder; tool calls
    /// pass `false` and keep working with the old grant instead of parking the whole server
    /// behind a modal alert that nobody may be there to answer.
    func activate(offeringUpgrade: Bool) async throws {
        log.debug("Starting message service activation")

        if canAccessDatabaseAtDefaultPath {
            log.debug("Successfully activated using default database path")
            return
        }

        let grant = try? resolveBookmarkedGrant()
        var upgrading = false
        if canAccessDatabaseUsingBookmark {
            switch grant {
            case .directory:
                log.debug("Successfully activated using stored bookmark")
                // Existing installs already hold the Messages folder grant;
                // offer the Attachments grant they are missing. Dismissing
                // keeps the service on; only attachment reads stay limited.
                if offeringUpgrade,
                    UserDefaults.standard.data(forKey: messagesAttachmentsBookmarkKey) == nil
                {
                    await offerAttachmentsGrant()
                }
                return
            case .file:
                upgrading = true
            case nil:
                break
            }
        }

        if upgrading, !offeringUpgrade {
            let isFirstWarning = fileGrantWarningLogged.withLock { logged in
                defer { logged = true }
                return !logged
            }
            if isFirstWarning {
                log.warning(
                    "The Messages grant covers chat.db alone, so messages since its last checkpoint are not visible. Switch Messages off and on in the iMCP+ menu to grant the Messages folder."
                )
            }
            return
        }

        log.debug("Opening folder picker for manual database selection")
        guard try await showDatabaseAccessAlert(upgrading: upgrading) else {
            // Keeping the old grant is a valid answer; the service stays on.
            if upgrading { return }
            throw ToolCallContext.isClientCall
                ? DatabaseAccessError.accessNotGranted : DatabaseAccessError.userDeclinedAccess
        }

        guard let selectedURL = try await showFolderPicker() else {
            // Dismissing the picker is the same answer as Cancel on the alert.
            if upgrading { return }
            throw ToolCallContext.isClientCall
                ? DatabaseAccessError.accessNotGranted : DatabaseAccessError.userDeclinedAccess
        }

        guard FileManager.default.isReadableFile(atPath: databaseURL(in: selectedURL).path) else {
            throw DatabaseAccessError.fileNotReadable
        }

        try storeBookmark(for: selectedURL)

        // The Attachments subfolder needs a grant of its own (see
        // withAttachmentsGrantScope). Offer it in the same user-initiated
        // flow only — a tool call that just walked the Messages picker must
        // not stack a second modal panel on top. Declining leaves only
        // messages_attachment_read unable to read files.
        if offeringUpgrade,
            UserDefaults.standard.data(forKey: messagesAttachmentsBookmarkKey) == nil
        {
            await offerAttachmentsGrant()
        }

        log.debug("Successfully activated message service")
    }

    var isActivated: Bool {
        get async {
            // A grant on chat.db alone still serves tool calls, but the service is only fully set
            // up once the Messages folder is granted; until then the toggle offers the upgrade.
            var isActivated = canAccessDatabaseAtDefaultPath
            if case .directory = try? resolveBookmarkedGrant() {
                isActivated = isActivated || canAccessDatabaseUsingBookmark
            }
            // The Attachments grant is optional, but while it is missing
            // the toggle must keep calling activate(), whose directory
            // branch offers it — otherwise the remediation the read errors
            // and the README point at ("switch off and on") never runs.
            if !canAccessDatabaseAtDefaultPath, isActivated,
                UserDefaults.standard.data(forKey: messagesAttachmentsBookmarkKey) == nil
            {
                isActivated = false
            }
            log.debug("Message service activation status: \(isActivated)")
            return isActivated
        }
    }

    var tools: [Tool] {
        // `return` turns off the protocol's result builder.
        return readTools + moreReadTools + [draftTool] + writeTools
    }

    @ToolBuilder private var readTools: [Tool] {
        Tool(
            name: "messages_chats",
            description:
                """
                List Messages conversations, newest activity first: one-to-one and group chats, \
                each with its @id (the chatId that the other Messages tools take), participants, service, \
                unread count, and last message.
                """,
            inputSchema: .object(
                properties: [
                    "query": .string(
                        description:
                            "Only conversations whose name, participant handle, or contact name contains this text"
                    ),
                    "participants": .array(
                        description:
                            "Phone numbers (E.164 preferred), email addresses, or contact names, up to \(Self.maxChatParticipants). Only conversations that include every one of them",
                        items: .string(),
                        maxItems: Self.maxChatParticipants
                    ),
                    "service": .string(
                        description: "Only conversations on this service",
                        enum: SendService.allCases.map { .string($0.rawValue) }
                    ),
                    "isGroup": .boolean(
                        description: "If true, only group chats; if false, only one-to-one chats; if omitted, both"
                    ),
                    "unreadOnly": .boolean(
                        description: "Only conversations with unread messages",
                        default: false
                    ),
                    "limit": .integer(
                        description: "Maximum conversations to return",
                        default: .int(Self.defaultChatLimit),
                        minimum: 1,
                        maximum: Self.maxChatLimit
                    ),
                ],
                additionalProperties: false
            ),
            annotations: .init(
                title: "List Conversations",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments in
            try await self.activate(offeringUpgrade: false)
            let names = MessagesContactNames.isAuthorized ? MessagesContactNames.shared : nil
            return try self.withStore { try Self.conversations(from: arguments, in: $0, names: names) }
        }

        Tool(
            name: "messages_fetch",
            description:
                """
                Fetch messages from the Messages app, newest first: from one conversation (chatId), \
                with people (participants), in a date range, or matching a search over the whole history. \
                Messages can carry reactions, replies, edits, links, polls and Send Later details. \
                A missing isDelivered means unknown, not undelivered: \
                Messages records no delivery for group conversations or text messages. \
                Each message names its conversation (isPartOf); only the first message from each conversation \
                includes that conversation's name and participants.
                """,
            inputSchema: .object(
                properties: [
                    "participants": .array(
                        description:
                            "Phone numbers (E.164 preferred), email addresses, or contact names. Fetches their messages and mine in conversations with them",
                        items: .string()
                    ),
                    "chatId": .string(
                        description:
                            "Conversation @id from messages_chats or a message's isPartOf"
                    ),
                    "messageId": .string(
                        description:
                            "A message's @id. Fetches only that message, even if it was unsent or edited, with its reactions and edit history"
                    ),
                    "threadRootId": .string(
                        description:
                            "With chatId: only the threaded iMessage replies whose thread starts at this message @id. The root may differ from the message directly replied to"
                    ),
                    "start": .string(
                        description:
                            "Start of the date range (inclusive). Local time if no timezone is given; date-only uses local midnight",
                        format: .dateTime
                    ),
                    "end": .string(
                        description:
                            "End of the date range (exclusive). Local time if no timezone is given; date-only includes that whole day",
                        format: .dateTime
                    ),
                    "query": .string(
                        description:
                            "Text to find in messages, ignoring case, across the whole history. If the result has truncated: true, the search stopped early; pass its searchedBackTo as end to go on"
                    ),
                    "isRead": .boolean(
                        description: "If true, only read messages; if false, only unread incoming; if omitted, both"
                    ),
                    "isFromMe": .boolean(
                        description: "If true, only my messages; if false, only others'; if omitted, both"
                    ),
                    "attachmentType": .array(
                        description: "Only messages with an attachment of one of these kinds",
                        items: .string(enum: MessagesDecoding.AttachmentKind.allCases.map { .string($0.rawValue) })
                    ),
                    "includeEvents": .boolean(
                        description:
                            "Also return group events, such as renames and people added or removed, as messages with an event",
                        default: false
                    ),
                    "limit": .integer(
                        description: "Maximum messages to return",
                        default: .int(defaultLimit)
                    ),
                    "attachments": .boolean(
                        description:
                            "List each message's attachments, with the @id for messages_attachment_read",
                        default: false
                    ),
                ],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Fetch Messages",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments in
            log.debug("Starting message fetch with arguments: \(arguments)")
            try await self.activate(offeringUpgrade: false)

            let participants = try Self.participants(from: arguments)

            var requestedChatID: String?
            if let value = arguments["chatId"], !value.isNull {
                guard let string = value.stringValue else {
                    throw ArgumentError.invalid("chatId has the wrong type")
                }
                requestedChatID = string.trimmingCharacters(in: .whitespacesAndNewlines)
            }

            let dateRange = try Self.dateRange(from: arguments)

            let limit = max(1, min(try arguments.integer("limit") ?? defaultLimit, 500))
            let includeAttachments = try arguments.bool("attachments") ?? false
            let names = MessagesContactNames.isAuthorized ? MessagesContactNames.shared : nil

            var filter = MessagesStore.MessageFilter()
            if let requestedChatID { filter.chatGUIDs = [requestedChatID] }
            if let id = try Self.string("messageId", in: arguments) { filter.guids = [id] }
            var threadRootID: String?
            if let value = arguments["threadRootId"], !value.isNull {
                guard let root = value.stringValue, UUID(uuidString: root) != nil, requestedChatID != nil else {
                    throw ArgumentError.invalid("threadRootId requires a message UUID and chatId")
                }
                threadRootID = root
            }
            filter.threadOriginatorGUID = threadRootID
            filter.dateRange = dateRange
            filter.search = try arguments.string("query")
            filter.isRead = try arguments.bool("isRead")
            filter.isFromMe = try arguments.bool("isFromMe")
            filter.attachmentKinds = try Self.attachmentKinds(from: arguments)
            filter.includeEvents = try arguments.bool("includeEvents") ?? false

            var page = MessagesStore.MessagePage()
            let parts: [[String: Value]]? = try self.withStore { store -> [[String: Value]]? in
                try store.snapshot { () -> [[String: Value]]? in
                    if !participants.isEmpty {
                        filter.handles = try Self.handles(for: participants, in: store, names: names)
                        guard !filter.handles.isEmpty else { return nil }
                    }
                    page = try store.messagePage(filter, limit: limit, accept: Self.isWorthShowing)
                    let described = try Self.describe(
                        page.rows,
                        in: store,
                        includeAttachments: includeAttachments,
                        names: names,
                        attachmentSizes: self.attachmentSizes
                    )
                    guard let threadRootID else { return described }
                    return described.map { $0.merging(["threadRoot": ["@id": .string(threadRootID)]]) { $1 } }
                }
            }

            var result: [String: Value] = [
                "@context": "https://schema.org",
                "@type": "Conversation",
                "hasPart": .array((parts ?? []).map { .object($0) }),
            ]
            result.merge(Self.truncation(of: page)) { $1 }
            if parts == nil {
                result["description"] = .string(
                    "No one in the Messages database matches the participants given. Pass a phone number, an email address, or a contact name."
                )
            }
            log.debug("Successfully fetched \(parts?.count ?? 0) messages")
            return result
        }

        Tool(
            name: "messages_attachment_read",
            description:
                """
                Read one attachment of a message, by the @id that messages_fetch lists with attachments=true: \
                the file, base64-encoded, with its name, type, and size. \
                Images are scaled down to maxDimension and returned as JPEG or PNG. \
                Pass original=true for the file's own bytes, which can be too big for a client to accept.
                """,
            inputSchema: .object(
                properties: [
                    "id": .string(description: "The attachment @id"),
                    "maxBytes": .integer(
                        description: "Refuse files larger than this, in bytes",
                        default: .int(defaultAttachmentMaxBytes),
                        minimum: 1,
                        maximum: maxAttachmentMaxBytes
                    ),
                    "convert": .boolean(
                        description: "Return HEIC, HEIF, and TIFF images as JPEG",
                        default: true
                    ),
                    "maxDimension": .integer(
                        description:
                            "Longest edge of a returned image, in pixels. Ignored with original=true",
                        default: .int(ImageDownscale.defaultMaxDimension),
                        minimum: 64,
                        maximum: ImageDownscale.maximumMaxDimension
                    ),
                    "original": .boolean(
                        description: "Return an image unscaled (convert still applies)",
                        default: false
                    ),
                    "output": .string(
                        description:
                            "object: base64 content. content: an image or audio file as MCP content; other files fall back to object",
                        default: "object",
                        enum: ["object", "content"]
                    ),
                ],
                required: ["id"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Read Message Attachment",
                readOnlyHint: true,
                openWorldHint: false
            )
        ) { arguments in
            try await self.activate(offeringUpgrade: false)
            guard let id = arguments["id"]?.stringValue, !id.isEmpty else {
                throw AttachmentError.missingID
            }
            // inputSchema is advertised, not enforced: a present maxBytes
            // of the wrong shape is an error, not a silent default.
            let maxBytes: Int
            switch arguments["maxBytes"] {
            case nil:
                maxBytes = defaultAttachmentMaxBytes
            case .int(let value):
                maxBytes = value
            case .double(let value):
                // JSON Schema counts 30.0 as a valid integer.
                guard let asInt = Int(exactly: value), value.rounded() == value else {
                    throw AttachmentError.maxBytesNotAnInteger
                }
                maxBytes = asInt
            default:
                throw AttachmentError.maxBytesNotAnInteger
            }
            guard maxBytes >= 1, maxBytes <= maxAttachmentMaxBytes else {
                throw AttachmentError.invalidMaxBytes(maxBytes, maxAttachmentMaxBytes)
            }
            let output = arguments["output"]?.stringValue ?? "object"
            guard output == "object" || output == "content" else {
                throw ArgumentError.invalid("output must be object or content")
            }
            let read = { (preread: (data: Data, name: String)?) throws -> Value in
                try self.readAttachment(
                    preread: preread,
                    id: id,
                    maxBytes: maxBytes,
                    convert: arguments["convert"]?.boolValue ?? true,
                    asContent: output == "content",
                    maxDimension: try {
                        let value = arguments["maxDimension"]?.intValue ?? ImageDownscale.defaultMaxDimension
                        guard (64 ... ImageDownscale.maximumMaxDimension).contains(value) else {
                            throw ArgumentError.invalid(
                                "maxDimension must be between 64 and \(ImageDownscale.maximumMaxDimension)"
                            )
                        }
                        return value
                    }(),
                    original: arguments["original"]?.boolValue ?? false
                )
            }
            do {
                return try read(nil)
            } catch let needed as NeedsHelper {
                // The person hasn't granted the Attachments folder, which a remote caller can't do.
                return try read(try await Self.helperAttachment(needed, id: id, maxBytes: maxBytes))
            }
        }

    }

    private var draftTool: Tool {
        Tool(
            name: "messages_draft",
            description:
                """
                Show a text message to the user before it is sent, on a card with the recipient, the full text and a Send button. \
                Use it whenever the user should look at a message first. It sends nothing itself. \
                Give either recipient or chatId. Call it once for each message, and again for a new wording. \
                The user sends it by pressing Send on the card, so don't ask them to type that they approve, and don't call messages_send for the same message. \
                If they say the card has no Send button, or agree in the chat instead, call messages_send. \
                canSend false means that this client can't send messages now, and status says why.
                """,
            inputSchema: .object(
                properties: [
                    "recipient": .string(
                        description:
                            "Phone number (E.164 preferred) or email address"
                    ),
                    "chatId": .string(
                        description:
                            "Conversation @id from messages_chats or messages_fetch"
                    ),
                    "text": .string(description: "The message text, exactly as it would be sent"),
                    "service": .string(
                        description: "Service for recipient, as in messages_send. Default iMessage",
                        enum: SendService.allCases.map { .string($0.rawValue) } + [.string("auto")]
                    ),
                ],
                required: ["text"],
                additionalProperties: false
            ),
            annotations: .init(title: "Draft Message", readOnlyHint: true, openWorldHint: false)
        ) { arguments in
            let (arguments, serviceReason) = self.resolvingAutomaticService(arguments)
            let request = try SendRequest(arguments: arguments)
            let chat = try self.chatDetails(for: request)
            let target = try Self.resolvedTarget(for: request, chat: chat)
            var recipient: [String: Value] = ["@id": .string(target.recipient)]
            let names: MessagesContactNames? = MessagesContactNames.isAuthorized ? .shared : nil
            if case .recipient(let handle, _) = request.destination, let name = names?.name(for: handle) {
                recipient["name"] = .string(name)
            }
            var result: [String: Value] = [
                "recipient": .object(recipient),
                "service": .string(target.service),
                "text": .string(request.text),
            ]
            if let obstacle = self.cardSendObstacle {
                result["status"] = .string("Not sent. This card has no Send button, because \(obstacle).")
                result["canSend"] = false
            } else {
                let (id, key) = await self.drafts.add(request, target: target)
                ToolCallContext.viewData?.set("draft", ["id": .string(id), "key": .string(key)])
                result["status"] = "Not sent. The user can send it with the card's Send button."
                result["draftId"] = .string(id)
            }
            Self.addConversationName(of: request, chat: chat, to: &result)
            Self.addServiceReason(serviceReason, to: &result)
            return result
        }
    }

    /// Why the Send button of a draft's card wouldn't work for this client, or `nil` when it would.
    /// The button calls `messages_send_draft`, which makes changes, while drafting only reads.
    private var cardSendObstacle: String? {
        guard areWritesEnabled(defaults: defaults) else {
            return "\"Allow tools that make changes\" is off in iMCP+'s Messages settings"
        }
        if let offered = ToolCallContext.offeredToolNames, !offered.contains("messages_send_draft") {
            return "iMCP+ doesn't let this client send messages"
        }
        return nil
    }

    /// The conversation a draft was for is no longer the one its card showed.
    struct DraftChanged: ClientReadableError {
        var errorDescription: String? {
            "The conversation changed after this draft was shown. Ask for the draft again. Nothing was sent."
        }
    }

    /// Runs a send, so that every error says whether anything went out.
    ///
    /// The errors of the send itself, of the confirmation, and of a refusal say so already. Any other comes from
    /// before Messages got the request, such as a failed read of chat.db, and would leave the client guessing.
    static func reportingOutcome<T>(_ send: () async throws -> T) async throws -> T {
        do {
            return try await send()
        } catch let error
            where error is SendError || error is OutboundConfirmationError || error is any ToolRefusalError
            || error is DraftChanged
        {
            throw error
        } catch is CancellationError {
            // The client gets no answer to a call that it cancelled itself.
            if Task.isCancelled { throw CancellationError() }
            throw SendError.notStarted("the request was cancelled before Messages got it")
        } catch {
            throw SendError.notStarted(ToolErrorText.message(for: error))
        }
    }

    /// Whether a send that ended with `error` can still have gone out. Only an error that Messages reported
    /// during the send leaves that open; every other one comes from before it.
    static func mayHaveSent(after error: any Error) -> Bool {
        (error as? SendError)?.isCertainlyUnsent == false
    }

    /// Sends `request` once `confirmer` approves it. `shown` is what a draft's card named, when there is one.
    private func sendApproved(
        _ request: SendRequest,
        tool: String,
        shown: SendTarget? = nil,
        serviceReason: String? = nil,
        confirmer: any OutboundConfirming
    ) async throws -> [String: Value] {
        try await Self.reportingOutcome {
            try await self.sendApprovedRequest(
                request,
                tool: tool,
                shown: shown,
                serviceReason: serviceReason,
                confirmer: confirmer
            )
        }
    }

    private func sendApprovedRequest(
        _ request: SendRequest,
        tool: String,
        shown: SendTarget?,
        serviceReason: String?,
        confirmer: any OutboundConfirming
    ) async throws -> [String: Value] {
        let approvedChat = try self.chatDetails(for: request)
        let target = try Self.resolvedTarget(for: request, chat: approvedChat)
        if let shown, shown != target { throw DraftChanged() }
        try await self.automationCheck()
        var result = try await Self.send(
            request,
            identity: Self.sendIdentity(for: request, target: target, chat: approvedChat),
            confirmation: Self.explaining(
                Self.confirmation(
                    for: request,
                    target: target,
                    chat: approvedChat,
                    contactName: MessagesContactNames.lookup,
                    clientName: ToolCallContext.clientName
                ),
                serviceReason: serviceReason
            ),
            tool: tool,
            confirmer: confirmer,
            areWritesEnabled: { self.areWritesEnabled(defaults: self.defaults) },
            deliver: { request in
                try await self.deliver(request, approvedChat: approvedChat)
            },
            locate: { request, baseline in
                guard
                    let found = await Self.awaitSentMessage(
                        for: request,
                        service: target.service,
                        after: baseline,
                        timeout: Self.sentMessageLookupTimeout,
                        interval: .milliseconds(250),
                        read: { try self.outgoingMessages(after: baseline) }
                    )
                else { return nil }
                return await Self.settledDelivery(
                    of: found,
                    timeout: Self.deliveryReceiptWait,
                    interval: .milliseconds(250)
                ) {
                    (try? self.outgoingMessages(after: baseline))?.first { $0.rowID == found.rowID }
                }
            }
        )
        Self.addServiceReason(serviceReason, to: &result)
        Self.addConversationName(of: request, chat: approvedChat, to: &result)
        return result
    }

    @ToolBuilder private var writeTools: [Tool] {
        Tool(
            name: "messages_send",
            description:
                """
                Send a text message with the Messages app. Calling this tool is what sends. \
                When the user hasn't agreed to the exact text yet, call messages_draft instead: it shows the message on a card with a Send button. \
                Once the user has agreed to the text in the chat, call this tool rather than asking them to send it themselves. \
                Give exactly one destination: recipient, with an optional service, or chatId (including a group chat), without service. \
                Unless the user has turned on Approve automatically, they must confirm the recipient, service, and full text in iMCP. \
                Canceling or leaving the confirmation unanswered for \(Int(OutboundConfirmation.timeout.components.seconds)) seconds sends nothing. \
                iMCP can't send a tapback, a threaded reply, an edit, or an unsend. \
                outcome is sent when Messages accepted the message, not that it was delivered, \
                and notSent when Messages then failed to deliver it. An error says that nothing was sent or that the message may have been sent; \
                if it may have, look for it with messages_fetch before sending it again. \
                The result's object has the message's @id, createdAt, and conversation (isPartOf) when iMCP finds it. \
                The @id is the best match found in the Messages database, not a guarantee: \
                an identical message sent at the same moment can make it wrong or missing. \
                To check delivery, call messages_fetch with chatId set to the isPartOf @id and start set to createdAt, \
                then read isDelivered and error on the message with that @id. \
                A group conversation or text message has no isDelivered, because Messages records none: \
                without an error, treat it as sent and don't send it again. \
                iMCP never sends again on its own. If error is set, or a one-to-one iMessage's isDelivered stays false, \
                tell the user and ask before sending it again with service SMS or RCS.
                """,
            inputSchema: .object(
                properties: [
                    "recipient": .string(
                        description:
                            "Phone number (E.164 preferred) or email address"
                    ),
                    "chatId": .string(
                        description:
                            "Conversation @id from messages_chats or messages_fetch"
                    ),
                    "text": .string(description: "The message text, sent exactly as given"),
                    "service": .string(
                        description:
                            "Service for recipient. Default iMessage. auto uses the service of the newest one-to-one message with them, else the first of iMessage, RCS, and SMS that Messages knows them on, else iMessage. SMS and RCS need an iPhone with Text Message Forwarding. Omit with chatId",
                        enum: SendService.allCases.map { .string($0.rawValue) } + [.string("auto")]
                    ),
                ],
                required: ["text"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Send Message",
                readOnlyHint: false,
                destructiveHint: true,
                idempotentHint: false,
                openWorldHint: true
            )
        ) { arguments in
            let (arguments, serviceReason) = self.resolvingAutomaticService(arguments)
            return try await self.sendApproved(
                try SendRequest(arguments: arguments),
                tool: "messages_send",
                serviceReason: serviceReason,
                confirmer: self.confirmer
            )
        }

        Tool(
            name: "messages_send_draft",
            description:
                """
                For the card that messages_draft shows, not for the model: the card calls it when the person presses Send. \
                To send a message without a card, call messages_send.
                """,
            inputSchema: .object(
                properties: [
                    "draft": .string(description: "The draft's identifier"),
                    "key": .string(
                        description: "The key that the draft's card was given. Without it, the user is asked on the Mac"
                    ),
                ],
                required: ["draft"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Send Message Draft",
                readOnlyHint: false,
                destructiveHint: true,
                idempotentHint: false,
                openWorldHint: true
            ),
            meta: AppWidget.cardOnlyMeta
        ) { arguments in
            guard let id = arguments["draft"]?.stringValue else {
                throw SendError.invalidArgument("draft is required")
            }
            let (draft, fromCard) = try await self.drafts.take(id, key: arguments["key"]?.stringValue)
            let preapproved = fromCard && self.defaults.bool(forKey: MessageDrafts.sendsFromCardKey)
            do {
                let result = try await self.sendApproved(
                    draft.request,
                    tool: "messages_send_draft",
                    shown: draft.target,
                    confirmer: preapproved ? ApprovedOnCard() : self.confirmer
                )
                await self.drafts.finish(id, mayHaveSent: true)
                return result
            } catch {
                await self.drafts.finish(id, mayHaveSent: Self.mayHaveSent(after: error))
                throw error
            }
        }

        Tool(
            name: "messages_send_attachment",
            description:
                """
                Send a file (a photo, video, audio file, or document) with the Messages app. \
                Give the file as name and base64; iMCP doesn't read files on this Mac by path. \
                Give exactly one destination: recipient, with an optional service, or chatId (including a group chat), without service. \
                Unless the user has turned on Approve automatically, they must confirm the recipient, service, file name, type, and size in iMCP. \
                Canceling or leaving the confirmation unanswered for \(Int(OutboundConfirmation.timeout.components.seconds)) seconds sends nothing. \
                outcome and errors mean the same as in messages_send.
                """,
            inputSchema: .object(
                properties: [
                    "recipient": .string(
                        description:
                            "Phone number (E.164 preferred) or email address"
                    ),
                    "chatId": .string(
                        description:
                            "Conversation @id from messages_chats or messages_fetch"
                    ),
                    "service": .string(
                        description:
                            "Service for recipient, as in messages_send. Default iMessage. Omit with chatId",
                        enum: SendService.allCases.map { .string($0.rawValue) } + [.string("auto")]
                    ),
                    "name": .string(description: "The file name, with its extension, such as photo.jpg"),
                    "base64": .string(description: "The file's contents, base64-encoded"),
                ],
                required: ["name", "base64"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Send Message Attachment",
                readOnlyHint: false,
                destructiveHint: true,
                idempotentHint: false,
                openWorldHint: true
            )
        ) { arguments in
            let (arguments, serviceReason) = self.resolvingAutomaticService(arguments)
            let request = try AttachmentSendRequest(arguments: arguments)
            return try await Self.reportingOutcome { () async throws -> [String: Value] in
                let approvedChat = try self.chatDetails(for: request.destinationRequest)
                let target = try Self.resolvedTarget(for: request.destinationRequest, chat: approvedChat)
                try await self.automationCheck()
                var result = try await self.confirmer.approve(
                    Self.explaining(
                        Self.confirmation(
                            for: request,
                            target: target,
                            chat: approvedChat,
                            contactName: MessagesContactNames.lookup,
                            clientName: ToolCallContext.clientName
                        ),
                        serviceReason: serviceReason
                    )
                ) {
                    guard self.areWritesEnabled(defaults: self.defaults) else {
                        throw WritesDisabledError(tool: "messages_send_attachment")
                    }
                    return try await self.deliverAttachment(request, approvedChat: approvedChat)
                }
                Self.addServiceReason(serviceReason, to: &result)
                Self.addConversationName(of: request.destinationRequest, chat: approvedChat, to: &result)
                return result
            }
        }
    }

    /// Names the conversation a message went to, so a result never shows its bare id:
    /// the group's name, else the people in it.
    static func addConversationName(
        of request: SendRequest,
        chat: ChatDetails?,
        to result: inout [String: Value],
        names: MessagesContactNames? = MessagesContactNames.isAuthorized ? .shared : nil
    ) {
        guard case .chat = request.destination, let chat, var recipient = result["recipient"]?.objectValue
        else { return }
        var name = OutboundConfirmationRequest.sanitized(chat.displayName ?? "", maxLength: 80)
        if name.isEmpty {
            name = chat.participants.map { names?.name(for: $0) ?? $0 }.joined(separator: ", ")
        }
        guard !name.isEmpty else { return }
        recipient["name"] = .string(name)
        result["recipient"] = .object(recipient)
    }

    /// Runs `body` with a read-only store on the granted database.
    /// The grant stays open until the last read: SQLite opens the write-ahead log lazily.
    func withStore<T>(_ body: (MessagesStore) throws -> T) throws -> T {
        let access = try openDatabase()
        defer { access.stop() }
        let store = try MessagesStore(path: access.path, immutable: access.immutable)
        defer { store.close() }
        return try body(store)
    }

    /// A person in a result: `me`, or a handle with its contact name when known.
    static func person(_ handle: String?, isFromMe: Bool, names: MessagesContactNames?) -> Value {
        if isFromMe { return ["@id": "me"] }
        guard let handle, !handle.isEmpty else { return ["@id": "unknown"] }
        var object: [String: Value] = ["@id": .string(handle)]
        if let name = names?.name(for: handle) { object["name"] = .string(name) }
        return .object(object)
    }

    /// A conversation's identity: its @id, name, whether it is a group, service, and participants.
    static func conversationObject(_ chat: MessagesStore.ChatRow, names: MessagesContactNames?) -> [String: Value] {
        var object: [String: Value] = [
            "@id": .string(chat.guid),
            "@type": "Conversation",
            "isGroup": .bool(chat.isGroup),
            "participant": .array(chat.participants.map { person($0, isFromMe: false, names: names) }),
        ]
        if let name = chat.displayName {
            object["name"] = .string(name)
        } else if !chat.participants.isEmpty {
            // Messages names an unnamed conversation after its people.
            object["name"] = .string(chat.participants.map { names?.name(for: $0) ?? $0 }.joined(separator: ", "))
        }
        if let service = chat.service { object["service"] = .string(service) }
        if let lastRead = chat.lastReadAt { object["lastReadAt"] = .string(lastRead.formatted(.iso8601)) }
        if chat.isFiltered { object["isFiltered"] = true }
        return object
    }

    /// An attachment as `messages_fetch` lists it. Its file path is never included:
    /// clients read the bytes with `messages_attachment_read`.
    /// `contentSize` is the size of the file on disk when `onDiskSize` has it, which is what
    /// `messages_attachment_read` returns. Otherwise it is the byte count chat.db recorded,
    /// which can differ from the file (an edited or re-encoded image, for one).
    static func attachmentObject(_ attachment: MessagesStore.AttachmentRow, onDiskSize: Int? = nil) -> Value {
        var object: [String: Value] = [
            "@id": .string(attachment.guid),
            "contentSize": .int(onDiskSize ?? Int(attachment.totalBytes)),
        ]
        if let name = attachment.name, !name.isEmpty { object["name"] = .string(name) }
        if let mime = attachment.mimeType, !mime.isEmpty {
            object["encodingFormat"] = .string(mime)
        } else if let uti = attachment.uti, let mime = UTType(uti)?.preferredMIMEType {
            object["encodingFormat"] = .string(mime)
        }
        object["kind"] = .string(attachment.kind.rawValue)
        if attachment.isSticker { object["sticker"] = true }
        if let source = attachment.stickerSource { object["stickerType"] = .string(source) }
        if let description = attachment.emojiDescription { object["description"] = .string(description) }
        if let app = attachment.appName { object["provider"] = .string(app) }
        if let created = attachment.createdAt { object["uploadDate"] = .string(created.formatted(.iso8601)) }
        return .object(object)
    }

    /// What an app balloon shows: its kind and app, a poll's options and voters,
    /// a Check In's state, or another app's title and captions.
    static func appObject(
        _ row: MessagesStore.MessageRow,
        votes: [String: [String]],
        names: MessagesContactNames?
    ) -> [String: Value]? {
        guard let found = MessagesDecoding.appKind(row.balloonBundleID) else { return nil }
        let (kind, name) = found
        var app: [String: Value] = ["kind": .string(kind), "name": .string(name)]
        guard let payload = row.payloadData else { return app }
        if kind == "poll" {
            let target = MessagesDecoding.associatedTarget(row.associatedGUID)?.guid
            let poll = MessagesDecoding.poll(payload: payload)
            if let target, target != row.guid {
                app["kind"] = "pollVote"
                app["poll"] = ["@id": .string(target)]
                if let poll, !poll.votes.isEmpty {
                    app["vote"] = .array(poll.votes.map { .string($0.optionID) })
                }
            } else if let poll {
                var chosen: [String: [String]] = [:]
                for (handle, optionIDs) in Dictionary(grouping: poll.votes, by: \.handle) {
                    chosen[handle] = optionIDs.map(\.optionID)
                }
                chosen.merge(votes) { _, latest in latest }
                app["option"] = .array(
                    poll.options.map { option in
                        let voters = chosen.filter { $0.value.contains(option.id) }.keys.sorted()
                        return [
                            "@id": .string(option.id),
                            "text": .string(option.text),
                            "voter": .array(voters.map { person($0, isFromMe: false, names: names) }),
                        ]
                    }
                )
            }
            return app
        }
        guard let message = MessagesDecoding.appMessage(payload: payload) else { return app }
        if kind == "app", let appName = message.appName { app["name"] = .string(appName) }
        if let title = message.title { app["title"] = .string(title) }
        if let subtitle = message.subtitle { app["subtitle"] = .string(subtitle) }
        if let caption = message.caption { app["caption"] = .string(caption) }
        if let url = message.url, !url.hasPrefix("data:") { app["url"] = .string(url) }
        if kind == "checkIn", let checkIn = MessagesDecoding.checkIn(url: message.url) {
            app["status"] = .string(checkIn.status)
            if let date = checkIn.date { app["date"] = .string(date.formatted(.iso8601)) }
        }
        return app
    }

    /// What a result says when older messages were left out: that it did, and the `end` to go on from.
    static func truncation(of page: MessagesStore.MessagePage) -> [String: Value] {
        guard page.isTruncated else { return [:] }
        var fields: [String: Value] = ["truncated": true]
        if let date = page.searchedBackTo { fields["searchedBackTo"] = .string(date.formatted(.iso8601)) }
        return fields
    }

    /// Whether a row is worth returning: text, attachments, an app, an edit or unsend, or an event.
    static func isWorthShowing(_ row: MessagesStore.MessageRow) -> Bool {
        !MessagesDecoding.displayText(row.body.text).isEmpty || row.hasAttachments
            || row.dateRetracted != nil || row.balloonBundleID != nil || row.summaryInfo != nil
            || row.itemType != 0
    }

    /// The sizes of attachment files that can be read, by attachment guid.
    /// A file counts only when it resolves to a regular file inside `root`
    /// (the Messages folder by default), as `messages_attachment_read` requires.
    /// The caller must have the Attachments scope active; without it nothing is found.
    static func onDiskSizes(of attachments: [MessagesStore.AttachmentRow], under root: String? = nil) -> [String: Int] {
        let root = root ?? messagesDirectoryPath
        var sizes: [String: Int] = [:]
        for attachment in attachments {
            guard var path = attachment.filename, !path.isEmpty else { continue }
            if path.hasPrefix("~/") {
                path = FileManager.userHomeDirectoryURL.appendingPathComponent(String(path.dropFirst(2))).path
            }
            let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
            guard url.path.hasPrefix(root + "/"),
                FileManager.default.isReadableFile(atPath: url.path),
                let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                attributes[.type] as? FileAttributeType == .typeRegular,
                let size = attributes[.size] as? Int
            else { continue }
            sizes[attachment.guid] = size
        }
        return sizes
    }

    /// Describes a page of messages, with what takes more queries: reactions, reply counts,
    /// the messages that replies answer, attachments, and the conversations.
    /// `attachmentSizes` looks up the on-disk sizes of the listed attachments, once for the page.
    static func describe(
        _ rows: [MessagesStore.MessageRow],
        in store: MessagesStore,
        includeAttachments: Bool,
        names: MessagesContactNames?,
        attachmentSizes: ([MessagesStore.AttachmentRow]) -> [String: Int] = { _ in [:] }
    ) throws -> [[String: Value]] {
        let guids = rows.map(\.guid)
        let reactions = MessagesDecoding.currentReactions(try store.reactions(to: guids))
        let replyCounts = try store.replyCounts(of: guids)
        var originals = Dictionary(rows.map { ($0.guid, $0) }, uniquingKeysWith: { first, _ in first })
        let missingOriginals = Set(rows.compactMap(\.threadOriginatorGUID)).subtracting(originals.keys)
        for row in try store.messages(guids: Array(missingOriginals)) { originals[row.guid] = row }
        let attachments = try store.attachments(ofMessages: rows.map(\.rowID))
        let diskSizes = includeAttachments ? attachmentSizes(attachments.values.flatMap { $0 }) : [:]
        let polls = rows.filter { row in
            MessagesDecoding.appKind(row.balloonBundleID)?.kind == "poll"
                && (MessagesDecoding.associatedTarget(row.associatedGUID).map { $0.guid == row.guid } ?? true)
        }
        let pollVotes = try store.pollVotes(for: polls.map(\.guid))
        let chats = Dictionary(
            try store.chatRows(guids: Array(Set(rows.compactMap(\.chatGUID)))).values.map { ($0.guid, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        func date(_ date: Date?) -> Value? { date.map { .string($0.formatted(.iso8601)) } }

        var described: Set<String> = []
        var result: [[String: Value]] = []
        for row in rows {
            let body = row.body
            let rowAttachments = attachments[row.rowID] ?? []
            let attachmentGUIDs = Set(rowAttachments.map(\.guid) + body.attachmentGUIDs)
            var object: [String: Value] = [
                "@id": .string(row.guid),
                "sender": person(row.senderHandle, isFromMe: row.isFromMe, names: names),
                "isFromMe": .bool(row.isFromMe),
                "text": .string(MessagesDecoding.displayText(body.text, attachmentGUIDs: attachmentGUIDs)),
            ]
            let reportsReceipts = Self.reportsReceipts(service: row.serviceName, chatID: row.chatGUID)
            if !row.isFromMe || row.dateRead != nil || reportsReceipts {
                object["isRead"] = .bool(row.dateRead != nil || (!row.isFromMe && row.isRead))
            }
            object["createdAt"] = date(row.date)
            object["dateRead"] = date(row.dateRead)
            if let service = row.serviceName { object["service"] = .string(service) }
            if row.isFromMe {
                if row.isDelivered || reportsReceipts { object["isDelivered"] = .bool(row.isDelivered) }
                object["deliveredAt"] = date(row.dateDelivered)
                if row.error != 0 { object["error"] = .int(row.error) }
            }

            let edits = row.summaryInfo.flatMap(MessagesDecoding.editInfo(summaryInfo:))
            object["dateModified"] = date(row.dateEdited)
            if let edits, !edits.edits.isEmpty {
                object["editHistory"] = .array(
                    edits.edits.map { edit in
                        var version: [String: Value] = ["text": .string(edit.text)]
                        if body.partCount > 1 || edit.part != 0 { version["part"] = .int(edit.part) }
                        version["createdAt"] = date(edit.date)
                        return .object(version)
                    }
                )
            }
            let unsentParts = edits?.unsentParts ?? []
            if row.dateRetracted != nil || !unsentParts.isEmpty {
                object["unsent"] = true
                object["unsentAt"] = date(row.dateRetracted)
                if !unsentParts.isEmpty, body.partCount > 1 || unsentParts != [0] {
                    object["unsentParts"] = .array(unsentParts.map { .int($0) })
                }
            }

            if let effect = MessagesDecoding.effectName(row.expressiveStyle) { object["effect"] = .string(effect) }
            if !body.mentions.isEmpty {
                object["mention"] = .array(
                    body.mentions.map { mention in
                        var value: [String: Value] = ["@id": .string(mention.handle), "text": .string(mention.text)]
                        if let name = names?.name(for: mention.handle) { value["name"] = .string(name) }
                        return .object(value)
                    }
                )
            }
            if !body.links.isEmpty { object["url"] = .array(body.links.map { .string($0) }) }
            if row.balloonBundleID == MessagesDecoding.urlBalloonBundleID {
                if let preview = row.payloadData.flatMap(MessagesDecoding.linkPreview(payload:)) {
                    var value: [String: Value] = [:]
                    if let url = preview.url { value["url"] = .string(url) }
                    if let title = preview.title { value["name"] = .string(title) }
                    if let summary = preview.summary { value["description"] = .string(summary) }
                    if let site = preview.siteName { value["publisher"] = .string(site) }
                    object["linkPreview"] = .object(value)
                }
            } else if let app = appObject(row, votes: pollVotes[row.guid] ?? [:], names: names) {
                object["app"] = .object(app)
            }
            if row.isAudioMessage { object["isAudioMessage"] = true }
            object["playedAt"] = date(row.datePlayed)
            if let account = row.sentFrom { object["account"] = .string(account) }
            if row.wasDowngraded { object["sentAsText"] = true }
            if row.scheduleType != 0 {
                var scheduled: [String: Value] = ["type": .int(row.scheduleType), "state": .int(row.scheduleState)]
                if row.isFromMe, let sendDate = row.date, sendDate > Date() {
                    scheduled["sendsAt"] = .string(sendDate.formatted(.iso8601))
                }
                object["scheduled"] = .object(scheduled)
            }
            if let event = MessagesDecoding.eventType(
                itemType: row.itemType,
                actionType: row.groupActionType,
                groupTitle: row.groupTitle
            ) {
                object["event"] = .string(event)
                if let other = row.otherHandle, row.itemType == 1 {
                    object["object"] = person(other, isFromMe: false, names: names)
                }
                if row.itemType == 2, let title = row.groupTitle { object["name"] = .string(title) }
                if row.itemType == 4 {
                    object["sharing"] = .string(row.shareStatus == 0 ? "started" : "stopped")
                }
            }
            if !body.transcriptions.isEmpty {
                object["transcript"] = .string(body.transcriptions.joined(separator: "\n"))
            }

            if let originator = row.threadOriginatorGUID {
                var reply: [String: Value] = ["@id": .string(originator)]
                if let part = MessagesDecoding.threadPart(row.threadOriginatorPart), part != 0 {
                    reply["part"] = .int(part)
                }
                if let original = originals[originator] {
                    let text = MessagesDecoding.displayText(original.body.text)
                    reply["text"] = .string(text.count > 280 ? String(text.prefix(280)) + "…" : text)
                    reply["sender"] = person(original.senderHandle, isFromMe: original.isFromMe, names: names)
                }
                object["replyTo"] = .object(reply)
            }
            if let count = replyCounts[row.guid], count > 0 { object["replyCount"] = .int(count) }

            if let reactions = reactions[row.guid], !reactions.isEmpty {
                object["reaction"] = .array(
                    reactions.map { reaction in
                        var value: [String: Value] = [
                            "kind": .string(reaction.tapback.kind),
                            "agent": person(
                                reaction.sender == "me" ? nil : reaction.sender,
                                isFromMe: reaction.sender == "me",
                                names: names
                            ),
                        ]
                        if let emoji = reaction.tapback.emoji { value["emoji"] = .string(emoji) }
                        if reaction.part != 0 { value["part"] = .int(reaction.part) }
                        value["createdAt"] = date(reaction.date)
                        return .object(value)
                    }
                )
            }

            if !rowAttachments.isEmpty {
                if includeAttachments {
                    object["attachment"] = .array(
                        rowAttachments.map { attachmentObject($0, onDiskSize: diskSizes[$0.guid]) }
                    )
                } else {
                    object["attachmentCount"] = .int(rowAttachments.count)
                }
            }

            if let chatGUID = row.chatGUID {
                if described.insert(chatGUID).inserted, let chat = chats[chatGUID] {
                    object["isPartOf"] = .object(conversationObject(chat, names: names))
                } else {
                    object["isPartOf"] = ["@id": .string(chatGUID)]
                }
            }
            result.append(object)
        }
        return result
    }

    /// Reads one attachment file and returns it base64-encoded, or as MCP content when
    /// `asContent` is set and it is an image or audio file. With `convert`, HEIC, HEIF, and TIFF
    /// images become JPEG. The file sits under `~/Library/Messages/Attachments`, which the
    /// sandbox hides from the Messages folder grant, so the read goes through the Attachments
    /// grant's own scope. Only bytes are returned, never the file's path on this Mac.
    private func readAttachment(
        preread: (data: Data, name: String)? = nil,
        id: String,
        maxBytes: Int,
        convert: Bool,
        asContent: Bool,
        maxDimension: Int = ImageDownscale.defaultMaxDimension,
        original: Bool = false
    ) throws -> Value {
        let access = try openDatabase()
        defer { access.stop() }
        let raw = try RawDatabase(access)
        defer { raw.close() }
        var found: (filename: String?, name: String?, mime: String?)?
        try raw.query(
            "SELECT filename, transfer_name, mime_type FROM attachment WHERE guid = ? LIMIT 1",
            bindings: [id]
        ) { stmt in
            found = (RawDatabase.text(stmt, 0), RawDatabase.text(stmt, 1), RawDatabase.text(stmt, 2))
        }
        guard let found else { throw AttachmentError.notFound(id) }
        guard var path = found.filename, !path.isEmpty else { throw AttachmentError.noFile(id) }
        if path.hasPrefix("~/") {
            path = FileManager.userHomeDirectoryURL.appendingPathComponent(String(path.dropFirst(2))).path
        }
        // Only what sits in the Messages folder is served: that is what the grant covers, and
        // an arbitrary path in chat.db must not turn this tool into a file reader. Symlinks
        // are resolved and checked inside the Attachments scope: before it starts, the
        // sandbox hides that subtree, so resolution cannot see through a planted link and
        // one could pass by its /Messages/Attachments/... spelling alone, with FileHandle
        // following it anywhere readable once the scopes are active.
        let data: Data
        let resolvedName: String
        let readThroughGrant = { () throws -> (Data, String) in
            try self.withAttachmentsGrantScope {
                let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
                guard url.path.hasPrefix(messagesDirectoryPath + "/") else {
                    throw AttachmentError.outsideMessagesFolder(id)
                }
                guard FileManager.default.isReadableFile(atPath: url.path) else {
                    throw AttachmentError.fileMissing(id)
                }
                // A file whose size cannot be read is not readable either; reporting it
                // as zero bytes would slip past the limit instead of failing honestly.
                guard
                    let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                    let size = attributes[.size] as? Int
                else {
                    throw AttachmentError.fileMissing(id)
                }
                guard size <= maxBytes else { throw AttachmentError.tooLarge(id, size, maxBytes) }
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                // The checks above name a path,
                // and the open follows whatever that path is by now:
                // a link swapped in after them would lead out of the Messages folder.
                // Check the file that was actually opened.
                guard let openedPath = Self.openedPath(of: handle) else {
                    throw AttachmentError.fileMissing(id)
                }
                guard openedPath.hasPrefix(messagesDirectoryPath + "/") else {
                    throw AttachmentError.outsideMessagesFolder(id)
                }
                // Read to EOF or one byte past the limit: read(upToCount:) can
                // return short before EOF, so serving a single chunk could
                // silently truncate, and stopping at the limit alone would let
                // a file that grew past it during the read pass as complete.
                var data = Data()
                while data.count <= maxBytes {
                    guard let chunk = try handle.read(upToCount: maxBytes + 1 - data.count) else {
                        break
                    }
                    if chunk.isEmpty { break }
                    data.append(chunk)
                }
                guard data.count <= maxBytes else {
                    // The file grew past the limit mid-read; the pre-read size
                    // is stale and data.count is capped at the limit, so report
                    // the size as of now for a number the caller can act on.
                    let grownSize =
                        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int
                        ?? data.count
                    throw AttachmentError.tooLarge(id, grownSize, maxBytes)
                }
                return (data, url.lastPathComponent)
            }
        }
        if let preread {
            (data, resolvedName) = preread
        } else {
            do {
                (data, resolvedName) = try readThroughGrant()
            } catch let error as AttachmentError where error.isAboutTheGrant {
                throw NeedsHelper(path: path, grantError: error)
            }
        }
        var content = data
        var name = found.name ?? resolvedName
        var mime =
            found.mime.flatMap { $0.isEmpty ? nil : $0 }
            ?? UTType(filenameExtension: (resolvedName as NSString).pathExtension)?.preferredMIMEType
        var convertedFrom: String?
        var scaleSummary: String?
        let isImage =
            (mime?.hasPrefix("image/") ?? false) || MessagesDecoding.needsImageConversion(mimeType: mime, name: name)
        if !original, isImage,
            let scaled = ImageDownscale.scaled(
                data,
                maxDimension: maxDimension,
                mimeType: mime,
                reencodeUnsupported: convert
            ), scaled.data != data
        {
            if scaled.mimeType != mime {
                convertedFrom = mime ?? (name as NSString).pathExtension
                name = ((name as NSString).deletingPathExtension) + (scaled.mimeType == "image/png" ? ".png" : ".jpg")
            }
            content = scaled.data
            mime = scaled.mimeType
            scaleSummary = ImageDownscale.summary(scaled)
        } else if convert, MessagesDecoding.needsImageConversion(mimeType: mime, name: name),
            let jpeg = MessagesDecoding.jpegData(fromImage: data)
        {
            convertedFrom = mime ?? (name as NSString).pathExtension
            content = jpeg
            mime = "image/jpeg"
            name = ((name as NSString).deletingPathExtension) + ".jpg"
        }
        if asContent, let mime, mime.hasPrefix("image/") || mime.hasPrefix("audio/") {
            return .binary(mimeType: mime, content)
        }
        var part: [String: Value] = [
            "@type": "MediaObject",
            "@id": .string(id),
            "contentSize": .int(content.count),
            "encoding": "base64",
            "content": .string(content.base64EncodedString()),
        ]
        if !name.isEmpty {
            part["name"] = .string(name)
        }
        if let mime {
            part["encodingFormat"] = .string(mime)
        }
        if let scaleSummary {
            part["description"] = .string(
                (convertedFrom.map { "Converted from \($0). " } ?? "") + scaleSummary
            )
        } else if let convertedFrom {
            part["description"] = .string("Converted to JPEG from \(convertedFrom)")
        }
        return .object(part)
    }

    /// The path of the file that an open handle refers to,
    /// as the kernel reports it after following any symbolic links.
    private static func openedPath(of handle: FileHandle) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(handle.fileDescriptor, F_GETPATH, &buffer) != -1 else { return nil }
        return buffer.withUnsafeBufferPointer { $0.baseAddress.map { String(cString: $0) } }
    }

    /// The on-disk sizes of attachment files, read through the Attachments grant.
    /// Without that grant the listing keeps chat.db's byte counts.
    func attachmentSizes(_ attachments: [MessagesStore.AttachmentRow]) -> [String: Int] {
        (try? withAttachmentsGrantScope { Self.onDiskSizes(of: attachments) }) ?? [:]
    }

    /// `~/Library/Messages/Attachments` is walled off from a grant on the Messages folder:
    /// with that folder's security scope active, everything else is readable (chat.db and its
    /// log, sibling folders like StickerCache) but the Attachments subtree is denied outright,
    /// listing included. A grant on the Attachments folder itself lifts the wall, so
    /// attachment files are read through their own scope.
    private func withAttachmentsGrantScope<T>(_ operation: () throws -> T) throws -> T {
        // Without the sandbox in the way (development builds on the default path),
        // no grant is needed. The Attachments folder itself is the probe: it stays
        // unreadable under the Messages folder grant even while that grant's scope
        // is active (tool calls open one around chat.db), so only a process the
        // sandbox does not confine passes here. A stored grant takes precedence
        // over the probe — another call's scope could make the probe pass, and
        // starting a scope of our own is always safe.
        let storedBookmark = UserDefaults.standard.data(forKey: messagesAttachmentsBookmarkKey)
        if storedBookmark == nil {
            let attachmentsPath = messagesDirectoryPath + "/Attachments"
            if FileManager.default.isReadableFile(atPath: attachmentsPath) {
                return try operation()
            }
            // Under a grant on chat.db alone the Messages folder itself is
            // unreachable: the Attachments folder is walled off, not
            // deleted, and the remediation that fixes it is the folder
            // upgrade the grantMissing error points at.
            guard FileManager.default.isReadableFile(atPath: messagesDirectoryPath) else {
                throw AttachmentError.grantMissing
            }
            // The Messages folder is readable, so the sandbox is either out
            // of the way or held to the folder grant whose wall leaves the
            // Attachments directory entry stat-able while denying the
            // subtree: a folder that does not exist is deleted — let the
            // per-file checks speak — while one that exists is walled.
            if !FileManager.default.fileExists(atPath: attachmentsPath) {
                return try operation()
            }
        }

        guard let bookmarkData = storedBookmark else {
            throw AttachmentError.grantMissing
        }
        // A grant that cannot be used is dropped rather than kept: the
        // re-grant path the errors point at (switch Messages off and on)
        // only offers the picker when no bookmark is stored.
        let url: URL
        do {
            var isStale = false
            url = try URL(
                resolvingBookmarkData: bookmarkData,
                options: .withSecurityScope,
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
            // A stale bookmark can still resolve and start its scope while
            // pointing nowhere useful; re-store it from the resolved URL
            // while it works.
            if isStale {
                storeAttachmentsBookmark(for: url)
            }
        } catch {
            UserDefaults.standard.removeObject(forKey: messagesAttachmentsBookmarkKey)
            throw AttachmentError.grantScopeFailed
        }
        guard url.startAccessingSecurityScopedResource() else {
            UserDefaults.standard.removeObject(forKey: messagesAttachmentsBookmarkKey)
            throw AttachmentError.grantScopeFailed
        }
        // Starting the scope does not prove the bookmark still covers the
        // Attachments folder: a stale bookmark can resolve and start a
        // scope while pointing elsewhere, and the read would then fail
        // against the fixed current path while the unusable grant stays
        // stored, hiding the re-grant the errors point at. Drop the grant
        // unless the folder is readable through it.
        if !FileManager.default.isReadableFile(atPath: messagesDirectoryPath + "/Attachments") {
            url.stopAccessingSecurityScopedResource()
            UserDefaults.standard.removeObject(forKey: messagesAttachmentsBookmarkKey)
            throw AttachmentError.grantScopeFailed
        }
        defer { url.stopAccessingSecurityScopedResource() }
        return try operation()
    }

    /// The Attachments folder isn't granted, so iMCP Helper has to read the file.
    private struct NeedsHelper: Error {
        let path: String
        let grantError: any Error
    }

    private static func helperAttachment(
        _ needed: NeedsHelper,
        id: String,
        maxBytes: Int
    ) async throws -> (data: Data, name: String) {
        let response: StageFileResponse
        do {
            response = try await HomeService.shared.stageFile(
                StageFileRequest(operation: .read, path: needed.path, maxBytes: maxBytes)
            )
        } catch is HomeService.SetupError {
            // Without the helper installed or running, the Attachments grant is still the way in.
            throw needed.grantError
        } catch {
            throw AttachmentError.helperFailed(id, error.localizedDescription)
        }
        if let size = response.size, size > maxBytes { throw AttachmentError.tooLarge(id, size, maxBytes) }
        if let error = response.error, !error.isEmpty {
            throw AttachmentError.helperFailed(id, error)
        }
        guard let content = response.content, let path = response.path else {
            throw AttachmentError.fileMissing(id)
        }
        return (content, (path as NSString).lastPathComponent)
    }

    private enum AttachmentError: ClientReadableError {
        case missingID
        case notFound(String)
        case noFile(String)
        case outsideMessagesFolder(String)
        case fileMissing(String)
        case tooLarge(String, Int, Int)
        case invalidMaxBytes(Int, Int)
        case maxBytesNotAnInteger
        case grantMissing
        case grantScopeFailed
        case wrongFolderSelected
        case helperFailed(String, String)

        var isAboutTheGrant: Bool {
            switch self {
            case .grantMissing, .grantScopeFailed: return true
            default: return false
            }
        }

        var errorDescription: String? {
            switch self {
            case .missingID: return "attachment id is required"
            case .notFound(let id): return "no attachment \(id) in the Messages database"
            case .noFile(let id): return "attachment \(id) has no file (not downloaded on this Mac)"
            case .outsideMessagesFolder(let id): return "attachment \(id) is not stored in the Messages folder"
            case .fileMissing(let id): return "the file of attachment \(id) is missing or unreadable"
            case .tooLarge(let id, let size, let max):
                return "attachment \(id) is \(size) bytes, more than the \(max) allowed"
            case .invalidMaxBytes(let maxBytes, let ceiling):
                return "maxBytes \(maxBytes) is out of range; pass between 1 and \(ceiling)"
            case .maxBytesNotAnInteger:
                return "maxBytes must be an integer"
            case .grantMissing:
                return
                    "the Attachments folder (~/Library/Messages/Attachments) has not been granted; switch Messages off and on in the iMCP+ menu and select it when asked"
            case .grantScopeFailed:
                return
                    "could not start reading through the Attachments grant; switch Messages off and on in the iMCP+ menu to grant the Attachments folder again"
            case .wrongFolderSelected:
                return
                    "the selected folder is not the Attachments folder (~/Library/Messages/Attachments)"
            case .helperFailed(let id, let message):
                return "iMCP+ Helper could not read attachment \(id): \(message)"
            }
        }
    }

    /// A second, read-only SQLite connection on the same grant, for the data the iMessage
    /// package does not model (attachments and delivery status).
    /// It uses `immutable=1` whenever the package does:
    /// a `.file` grant, or a default path whose write-ahead log is unreadable.
    private final class RawDatabase {
        private var handle: OpaquePointer?
        private static let transient = SQLiteHelpers.transient

        init(_ access: DatabaseAccess) throws {
            var components = URLComponents()
            components.scheme = "file"
            components.path = access.path
            components.queryItems =
                access.immutable
                ? [URLQueryItem(name: "immutable", value: "1")]
                : [URLQueryItem(name: "mode", value: "ro")]
            guard let uri = components.string else {
                throw DatabaseAccessError.queryFailed("cannot build SQLite URI for the database")
            }
            var h: OpaquePointer?
            let rc = sqlite3_open_v2(uri, &h, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX, nil)
            guard rc == SQLITE_OK, let h else {
                let message = h.map { String(cString: sqlite3_errmsg($0)) } ?? "sqlite error \(rc)"
                if let h { sqlite3_close(h) }
                throw DatabaseAccessError.queryFailed(message)
            }
            sqlite3_busy_timeout(h, 1000)
            handle = h
        }

        deinit { close() }

        func close() {
            if let handle { sqlite3_close(handle) }
            handle = nil
        }

        func query(_ sql: String, bindings: [String], _ row: (OpaquePointer) throws -> Void) throws {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                throw DatabaseAccessError.queryFailed(String(cString: sqlite3_errmsg(handle)))
            }
            defer { sqlite3_finalize(stmt) }
            for (i, value) in bindings.enumerated() {
                sqlite3_bind_text(stmt, Int32(i + 1), value, -1, RawDatabase.transient)
            }
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_ROW {
                    try row(stmt)
                } else if rc == SQLITE_DONE {
                    return
                } else {
                    throw DatabaseAccessError.queryFailed(String(cString: sqlite3_errmsg(handle)))
                }
            }
        }

        static func text(_ stmt: OpaquePointer, _ column: Int32) -> String? {
            sqlite3_column_text(stmt, column).map { String(cString: $0) }
        }
    }

    private var canAccessDatabaseAtDefaultPath: Bool {
        return FileManager.default.isReadableFile(atPath: messagesDatabasePath)
    }

    private enum ArgumentError: ClientReadableError {
        case invalid(String)

        var errorDescription: String? {
            switch self {
            case .invalid(let message):
                return "Invalid argument: \(message)"
            }
        }
    }

    private enum DatabaseAccessError: ClientReadableError, DeclinableError {
        case noBookmarkFound
        case securityScopeAccessFailed
        case invalidParticipants
        case userDeclinedAccess
        /// A tool call found no grant. It can't ask for one, so nobody declined.
        case accessNotGranted
        case invalidFileSelected
        case fileNotReadable
        case queryFailed(String)

        var isDeclined: Bool {
            if case .userDeclinedAccess = self { true } else { false }
        }

        var errorDescription: String? {
            switch self {
            case .noBookmarkFound:
                return "No stored bookmark found for database access"
            case .securityScopeAccessFailed:
                return "Failed to access security-scoped resource"
            case .invalidParticipants:
                return "Invalid participants provided"
            case .accessNotGranted:
                return
                    "iMCP+ has no access to the Messages folder (~/Library/Messages) on this Mac. At the Mac, switch Messages off and on in the iMCP+ menu and select the folder when asked."
            case .userDeclinedAccess:
                return "User declined to grant access to the messages database"
            case .invalidFileSelected:
                return "Messages database access denied or the selection is not the Messages folder"
            case .fileNotReadable:
                return "The selected folder has no readable chat.db"
            case .queryFailed(let message):
                return "Reading the Messages database failed: \(message)"
            }
        }
    }

    private func withSecurityScopedAccess<T>(_ url: URL, _ operation: (URL) throws -> T) throws -> T {
        guard url.startAccessingSecurityScopedResource() else {
            log.error("Failed to start accessing security-scoped resource")
            throw DatabaseAccessError.securityScopeAccessFailed
        }
        defer { url.stopAccessingSecurityScopedResource() }
        return try operation(url)
    }

    private func resolveBookmarkURL() throws -> URL {
        guard let bookmarkData = UserDefaults.standard.data(forKey: messagesDatabaseBookmarkKey)
        else {
            throw DatabaseAccessError.noBookmarkFound
        }

        var isStale = false
        let url = try URL(
            resolvingBookmarkData: bookmarkData,
            options: .withSecurityScope,
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        )
        if isStale {
            // A stale bookmark still resolves, but it must be recreated and stored again.
            // If that fails, this resolution still works, so keep it and retry next time.
            log.debug("Renewing the stale Messages folder bookmark")
            do {
                try withSecurityScopedAccess(url, storeBookmark)
            } catch {
                log.error("Failed to renew the Messages folder bookmark: \(error.localizedDescription)")
            }
        }
        return url
    }

    /// What the stored bookmark grants access to.
    private enum BookmarkedGrant {
        /// The Messages folder: `chat.db` together with its write-ahead log.
        case directory(URL)
        /// `chat.db` alone, as stored by earlier versions: the log next to it is unreadable,
        /// so SQLite has to ignore it and messages since the last checkpoint are missing.
        case file(URL)

        var url: URL {
            switch self {
            case .directory(let url), .file(let url):
                return url
            }
        }

        var databaseURL: URL {
            switch self {
            case .directory(let url):
                return url.appendingPathComponent("chat.db")
            case .file(let url):
                return url
            }
        }
    }

    private func databaseURL(in directory: URL) -> URL {
        return directory.appendingPathComponent("chat.db")
    }

    private func resolveBookmarkedGrant() throws -> BookmarkedGrant {
        let url = try resolveBookmarkURL()
        let isDirectory = try withSecurityScopedAccess(url) { url in
            (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? url.hasDirectoryPath
        }
        return isDirectory ? .directory(url) : .file(url)
    }

    /// An open connection and the security scope it reads through.
    private struct DatabaseAccess {
        let database: iMessage.Database
        /// Where `database` was opened.
        let path: String
        fileprivate let scopedURL: URL?

        /// Whether `database` was opened without its write-ahead log.
        /// Other connections on the same file must open it the same way,
        /// or the sandbox and privacy checks that made Madrid fall back refuse them.
        var immutable: Bool {
            database.accessMode == .immutable
        }

        /// Ends the security scope. Call it after the last read on `database`.
        func stop() {
            scopedURL?.stopAccessingSecurityScopedResource()
        }
    }

    /// Opens the database inside the grant for the bookmarked folder, or at the default path without one.
    ///
    /// The bookmark comes first: while another call holds the grant, the default path is readable too,
    /// but it stops being readable when that call ends, so each call holds a grant of its own.
    private func openDatabase() throws -> DatabaseAccess {
        let resolved = Result { try resolveBookmarkedGrant() }
        var hasFolderGrant = false
        if case .success(.directory) = resolved { hasFolderGrant = true }
        // A grant on chat.db alone doesn't let the folder be listed, so this access is the app's own,
        // and it reaches the write-ahead log that such a grant can't.
        if !hasFolderGrant, FileManager.default.canList(URL(fileURLWithPath: messagesDirectoryPath)),
            canAccessDatabaseAtDefaultPath
        {
            return DatabaseAccess(
                database: try Self.reportingFailure { try iMessage.Database(path: messagesDatabasePath) },
                path: messagesDatabasePath,
                scopedURL: nil
            )
        }

        let grant = try resolved.get()
        guard grant.url.startAccessingSecurityScopedResource() else {
            log.error("Failed to start accessing security-scoped resource")
            throw DatabaseAccessError.securityScopeAccessFailed
        }

        do {
            let database = try Self.reportingFailure {
                switch grant {
                case .directory:
                    try iMessage.Database(path: grant.databaseURL.path, mode: .live)
                case .file:
                    // Warned about once, in activate(offeringUpgrade:).
                    try iMessage.Database(path: grant.databaseURL.path, mode: .immutable)
                }
            }
            return DatabaseAccess(
                database: database,
                path: grant.databaseURL.path,
                scopedURL: grant.url
            )
        } catch {
            grant.url.stopAccessingSecurityScopedResource()
            throw error
        }
    }

    /// Opens Madrid's database, with its error in words that a client may read.
    private static func reportingFailure(_ open: () throws -> iMessage.Database) throws -> iMessage.Database {
        do {
            return try open()
        } catch iMessage.Database.Error.databaseNotFound {
            throw DatabaseAccessError.fileNotReadable
        } catch iMessage.Database.Error.failedToOpen(let message) {
            throw DatabaseAccessError.queryFailed(message)
        } catch iMessage.Database.Error.queryError(let message) {
            throw DatabaseAccessError.queryFailed(message)
        }
    }

    private var canAccessDatabaseUsingBookmark: Bool {
        do {
            let grant = try resolveBookmarkedGrant()
            return try withSecurityScopedAccess(grant.url) { _ in
                FileManager.default.isReadableFile(atPath: grant.databaseURL.path)
            }
        } catch {
            log.error("Error accessing database with bookmark: \(error.localizedDescription)")
            return false
        }
    }

    @MainActor
    private func showDatabaseAccessAlert(upgrading: Bool) async throws -> Bool {
        guard !ToolCallContext.isClientCall else { return false }
        let alert = NSAlert()
        alert.messageText = "Messages Database Access Required"
        if upgrading {
            alert.informativeText = """
                iMCP+ can currently read "chat.db" alone. Messages writes new messages to a log \
                next to it first, so the latest ones stay invisible for hours.

                Next, select the "Messages" folder and click "Grant Access".
                """
        } else {
            alert.informativeText = """
                To read your Messages history, iMCP+ needs access to your Messages folder: the \
                database and the log Messages writes new messages to.

                Next, select the "Messages" folder and click "Grant Access".
                """
        }
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Continue")
        alert.addButton(withTitle: "Cancel")

        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Returns the selected folder, or nil when the user dismisses the panel.
    @MainActor
    private func showFolderPicker() async throws -> URL? {
        guard !ToolCallContext.isClientCall else { return nil }
        let openPanel = NSOpenPanel()
        openPanel.delegate = self
        openPanel.message = "Please select your Messages folder (~/Library/Messages)"
        openPanel.prompt = "Grant Access"
        openPanel.directoryURL = URL(fileURLWithPath: messagesDirectoryPath)
            .deletingLastPathComponent()
        openPanel.allowsMultipleSelection = false
        openPanel.canChooseDirectories = true
        openPanel.canChooseFiles = false
        openPanel.showsHiddenFiles = true

        guard openPanel.runModal() == .OK, let url = openPanel.url else {
            return nil
        }
        guard isMessagesDirectory(url) else {
            throw DatabaseAccessError.invalidFileSelected
        }

        return url
    }

    /// Returns the selected Attachments folder, or nil when the user dismisses
    /// the panel. Selecting any other folder is an error, not a silent no-op.
    @MainActor
    private func showAttachmentsFolderPicker() async throws -> URL? {
        guard !ToolCallContext.isClientCall else { return nil }
        let openPanel = NSOpenPanel()
        openPanel.delegate = self
        openPanel.message =
            "Attachments are stored in a folder the Messages grant cannot reach. Please select the Attachments folder (~/Library/Messages/Attachments) to let iMCP+ read them"
        openPanel.prompt = "Grant Access"
        openPanel.directoryURL = URL(fileURLWithPath: messagesDirectoryPath)
        openPanel.allowsMultipleSelection = false
        openPanel.canChooseDirectories = true
        openPanel.canChooseFiles = false
        openPanel.showsHiddenFiles = true
        activePanelAcceptsAttachments = true
        defer { activePanelAcceptsAttachments = false }

        guard openPanel.runModal() == .OK, let url = openPanel.url else {
            return nil
        }
        guard url.standardizedFileURL.path == messagesDirectoryPath + "/Attachments" else {
            throw AttachmentError.wrongFolderSelected
        }

        return url
    }

    /// Asks for the Attachments folder and stores the grant when it is
    /// granted. Dismissing or selecting the wrong folder keeps the service
    /// running — only attachment reads stay limited — but a wrong selection
    /// is logged rather than passed off as granted.
    private func offerAttachmentsGrant() async {
        do {
            if let attachmentsURL = try await showAttachmentsFolderPicker() {
                storeAttachmentsBookmark(for: attachmentsURL)
            } else {
                log.info("Attachments folder not granted; attachment reads stay unavailable")
            }
        } catch {
            log.error(
                "Attachments folder not granted: \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    private func storeAttachmentsBookmark(for url: URL) {
        do {
            let bookmarkData = try url.bookmarkData(
                options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            UserDefaults.standard.set(bookmarkData, forKey: messagesAttachmentsBookmarkKey)
            log.debug("Successfully created and stored Attachments bookmark")
        } catch {
            log.error("Failed to create Attachments bookmark: \(error.localizedDescription)")
        }
    }

    private func storeBookmark(for url: URL) throws {
        let bookmarkData = try url.bookmarkData(
            options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        UserDefaults.standard.set(bookmarkData, forKey: messagesDatabaseBookmarkKey)
        log.debug("Successfully created and stored bookmark")
    }

    private func isMessagesDirectory(_ url: URL) -> Bool {
        return url.lastPathComponent == "Messages"
    }

    // NSOpenSavePanelDelegate method constraining the selection to the folder
    // the active panel asks for: the Messages folder, or its Attachments
    // subfolder when that is the one being granted.
    func panel(_ sender: Any, shouldEnable url: URL) -> Bool {
        let shouldEnable =
            (!activePanelAcceptsAttachments && isMessagesDirectory(url))
            || (activePanelAcceptsAttachments && url.lastPathComponent == "Attachments")
        log.debug(
            "File selection panel: \(shouldEnable ? "enabling" : "disabling") URL: \(url.path)"
        )
        return shouldEnable
    }
}

// MARK: - Sending

private let messagesBundleIdentifier = "com.apple.MobileSMS"

extension MessageService {
    /// The service for a phone number or email address.
    enum SendService: String, CaseIterable, Codable, Sendable {
        case iMessage
        case SMS
        case RCS

        /// The code of the matching `service type` enumerator
        /// in the Messages scripting dictionary.
        var serviceTypeCode: FourCharCode {
            switch self {
            case .iMessage: return fourCharCode("sims")
            case .SMS: return fourCharCode("ssms")
            case .RCS: return fourCharCode("srcs")
            }
        }
    }

    /// Replaces `service: auto` with the service history suggests for the recipient,
    /// and says why. With `chatId`, `auto` is dropped: a conversation keeps its own service.
    /// History that can't be read leaves iMessage, Messages' own default.
    fileprivate func resolvingAutomaticService(
        _ arguments: [String: Value]
    ) -> (arguments: [String: Value], reason: String?) {
        guard arguments["service"]?.stringValue?.lowercased() == "auto" else { return (arguments, nil) }
        var resolved = arguments
        guard arguments["chatId"] == nil || arguments["chatId"]?.isNull == true else {
            resolved["service"] = nil
            return (resolved, nil)
        }
        let handle = arguments["recipient"]?.stringValue.flatMap(SendRequest.normalizedRecipient)
        let history = handle.flatMap { handle in
            try? self.withStore { store in try store.historyService(for: store.handles(matching: [handle])) }
        }
        let service: SendService
        let reason: String
        switch history?.service {
        case "RCS"?:
            (service, reason) = (.RCS, history!.reason)
        case "SMS"?, "MMS"?:
            (service, reason) = (.SMS, history!.reason)
        case "iMessage"?:
            (service, reason) = (.iMessage, history!.reason)
        default:
            (service, reason) = (.iMessage, "there is no history with them, so iMessage, Messages' default")
        }
        resolved["service"] = .string(service.rawValue)
        return (resolved, "Chose \(service.rawValue) because \(reason).")
    }

    /// The confirmation, with why the service was chosen when iMCP chose it.
    static func explaining(
        _ request: OutboundConfirmationRequest,
        serviceReason: String?
    ) -> OutboundConfirmationRequest {
        guard let serviceReason else { return request }
        return OutboundConfirmationRequest(
            action: request.action,
            clientName: request.clientName,
            details: request.details + [.init(label: "Service choice", value: serviceReason)],
            body: request.body
        )
    }

    /// Adds why the service was chosen to a send's result.
    static func addServiceReason(_ reason: String?, to result: inout [String: Value]) {
        guard let reason else { return }
        var instrument = result["instrument"]?.objectValue ?? [:]
        instrument["description"] = .string(reason)
        result["instrument"] = .object(instrument)
    }

    /// Says in a send's result whether the message went out, from Messages' own error code for it,
    /// or 0 when it has none or the message wasn't found.
    static func addOutcome(error: Int, to result: inout [String: Value]) {
        guard error != 0 else {
            result["outcome"] = "sent"
            result["actionStatus"] = "CompletedActionStatus"
            return
        }
        result["outcome"] = "notSent"
        result["actionStatus"] = "FailedActionStatus"
        result["description"] = .string(
            "Messages took this but couldn't deliver it (error \(error)). Tell the user, and ask before sending it again."
        )
    }

    /// A validated `messages_send` call: where the message goes and what it says.
    struct SendRequest: Equatable, Codable, Sendable {
        enum Destination: Equatable, Codable, Sendable {
            /// A phone number or email address, on the given service.
            case recipient(String, SendService)
            /// An existing conversation, by its chat.db guid.
            /// The conversation keeps the service it already uses.
            case chat(String)
        }

        let destination: Destination
        let text: String

        init(destination: Destination, text: String) {
            self.destination = destination
            self.text = text
        }

        /// Validates supported arguments because the server does not enforce the schema.
        init(arguments: [String: Value]) throws {
            func string(_ name: String) throws -> String? {
                guard let value = arguments[name], !value.isNull else { return nil }
                guard let string = value.stringValue else {
                    throw SendError.invalidArgument("\(name) must be a string")
                }
                return string
            }

            guard let text = try string("text"),
                !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else {
                throw SendError.invalidArgument("text is required and must not be blank")
            }

            self.init(destination: try SendRequest.destination(from: arguments), text: text)
        }

        /// Where a send goes: `recipient` with an optional `service`, or `chatId` without one.
        /// Validates the arguments because the server does not enforce the schema.
        static func destination(from arguments: [String: Value]) throws -> Destination {
            func string(_ name: String) throws -> String? {
                guard let value = arguments[name], !value.isNull else { return nil }
                guard let string = value.stringValue else {
                    throw SendError.invalidArgument("\(name) must be a string")
                }
                return string
            }

            let recipient = try string("recipient")
            let chatID = try string("chatId")
            let service = try string("service")

            switch (recipient, chatID) {
            case (nil, nil):
                throw SendError.invalidArgument("give either recipient or chatId")
            case (.some, .some):
                throw SendError.invalidArgument("give either recipient or chatId, not both")
            case (let recipient?, nil):
                guard let handle = SendRequest.normalizedRecipient(recipient) else {
                    throw SendError.invalidArgument(
                        "recipient must be a phone number or an email address"
                    )
                }
                var sendService = SendService.iMessage
                if let service {
                    guard
                        let match = SendService.allCases.first(where: {
                            $0.rawValue.caseInsensitiveCompare(service) == .orderedSame
                        })
                    else {
                        let expected = SendService.allCases.map(\.rawValue).joined(separator: ", ")
                        throw SendError.invalidArgument("service must be one of: \(expected)")
                    }
                    sendService = match
                }
                return .recipient(handle, sendService)
            case (nil, let chatID?):
                guard service == nil else {
                    throw SendError.invalidArgument(
                        "service applies only to recipient; a conversation keeps its own service"
                    )
                }
                let chatID = chatID.trimmingCharacters(in: .whitespacesAndNewlines)
                // chat.db guids look like `iMessage;-;+15551234567` or `any;+;chat123456`.
                guard chatID.range(of: #"^[^;\s]+;[-+];\S+$"#, options: .regularExpression) != nil
                else {
                    throw SendError.invalidArgument(
                        "chatId must be a conversation @id from messages_fetch, such as iMessage;-;+15551234567"
                    )
                }
                return .chat(chatID)
            }
        }

        /// Returns a Messages handle, or `nil` for an invalid phone number or email.
        /// Trims surrounding whitespace and removes phone number formatting,
        /// keeping a leading plus sign.
        static func normalizedRecipient(_ recipient: String) -> String? {
            let trimmed = recipient.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.contains("@") {
                let isEmail =
                    trimmed.range(of: #"^[^@\s]+@[^@\s]+\.[^@\s]+$"#, options: .regularExpression) != nil
                return isEmail ? trimmed : nil
            }
            guard trimmed.range(of: #"^\+?[0-9 ().-]+$"#, options: .regularExpression) != nil else {
                return nil
            }
            let digits = trimmed.filter(\.isASCII).filter(\.isNumber)
            // Short codes have as few as three digits; E.164 allows fifteen.
            guard (3 ... 15).contains(digits.count) else { return nil }
            return (trimmed.hasPrefix("+") ? "+" : "") + digits
        }

        /// The call to a handler in ``MessageService/sendScriptSource``.
        /// Passes text and recipient as typed descriptors, never as script source.
        var subroutine: NSAppleScript.Subroutine {
            switch destination {
            case .recipient(let handle, let service):
                return NSAppleScript.Subroutine(
                    "sendToParticipant",
                    [.string(text), .string(handle), .enumCode(service.serviceTypeCode)]
                )
            case .chat(let id):
                return NSAppleScript.Subroutine("sendToChat", [.string(text), .string(id)])
            }
        }

        /// Whether a chat in chat.db is where this request sends:
        /// the requested conversation,
        /// or the one-to-one conversation whose guid ends with the recipient's handle.
        /// Handles must match exactly, apart from the case of an email address:
        /// a phone number given without its country code matches no conversation,
        /// so its message gets no @id rather than a guess.
        func isDestination(ofChat chatID: String?) -> Bool {
            guard let chatID else { return false }
            switch destination {
            case .chat(let id):
                return chatID == id
            case .recipient(let handle, _):
                let parts = chatID.split(separator: ";", maxSplits: 2, omittingEmptySubsequences: false)
                guard parts.count == 3, parts[1] == "-" else { return false }
                return String(parts[2]).caseInsensitiveCompare(handle) == .orderedSame
            }
        }

        /// What `messages_send` returns once Messages accepts the message.
        /// The sent message's @id, date, and conversation are included
        /// when it was found in chat.db.
        func result(
            sentMessage: OutgoingMessage?,
            names: MessagesContactNames? = MessagesContactNames.isAuthorized ? .shared : nil
        ) -> [String: Value] {
            var object: [String: Value] = [
                "@type": "Message",
                "text": .string(text),
            ]
            if let sentMessage {
                object["@id"] = .string(sentMessage.id)
                object["createdAt"] = .string(sentMessage.date.formatted(.iso8601))
                if let chatID = sentMessage.chatID {
                    object["isPartOf"] = ["@type": "Conversation", "@id": .string(chatID)]
                }
                // The message's own row, as messages_fetch reports it: the service it went out on
                // and how far it got, at the moment this result was made.
                if let service = sentMessage.service { object["service"] = .string(service) }
                if sentMessage.isDelivered || sentMessage.expectsReceipt {
                    object["isDelivered"] = .bool(sentMessage.isDelivered)
                }
                if sentMessage.error != 0 { object["error"] = .int(sentMessage.error) }
            }
            var result: [String: Value] = [
                "@context": "https://schema.org",
                "@type": "SendAction",
                "object": .object(object),
            ]
            MessageService.addOutcome(error: sentMessage?.error ?? 0, to: &result)
            if sentMessage == nil {
                let seconds = MessageService.sentMessageLookupTimeout.components.seconds
                result["description"] = .string(
                    "Messages accepted the message, but iMCP+ couldn't find it in the Messages database within \(seconds) seconds, so it has no @id."
                )
            }
            switch destination {
            case .recipient(let handle, let service):
                var recipient: [String: Value] = ["@id": .string(handle)]
                if let name = names?.name(for: handle) { recipient["name"] = .string(name) }
                result["recipient"] = .object(recipient)
                result["instrument"] = ["name": .string(service.rawValue)]
            case .chat(let id):
                var recipient: [String: Value] = ["@type": "Conversation", "@id": .string(id)]
                // A one-to-one conversation's id ends with the other person's handle, as in any;-;+15555550123.
                let parts = id.split(separator: ";", maxSplits: 2, omittingEmptySubsequences: false)
                if parts.count == 3, parts[1] == "-", let name = names?.name(for: String(parts[2])) {
                    recipient["name"] = .string(name)
                }
                result["recipient"] = .object(recipient)
            }
            // The service is the one the message went out on when that is known, whatever was asked for.
            if let actual = sentMessage?.service {
                var instrument = result["instrument"]?.objectValue ?? [:]
                if let asked = instrument["name"]?.stringValue, asked.caseInsensitiveCompare(actual) != .orderedSame {
                    instrument["requested"] = .string(asked)
                }
                instrument["name"] = .string(actual)
                result["instrument"] = .object(instrument)
            }
            return result
        }
    }

    /// The handlers that send a message.
    /// The source is fixed; ``SendRequest/subroutine`` supplies the values.
    /// The service type arrives as an enumerator code rather than a term,
    /// so the script compiles on systems whose dictionary lacks `RCS`.
    static let sendScriptSource = """
        on sendToParticipant(messageText, recipientHandle, serviceType)
            tell application id "\(messagesBundleIdentifier)"
                set targetAccount to first account whose service type is serviceType
                send messageText to participant recipientHandle of targetAccount
            end tell
        end sendToParticipant

        on sendToChat(messageText, chatID)
            tell application id "\(messagesBundleIdentifier)"
                send messageText to chat id chatID
            end tell
        end sendToChat

        on sendFileToParticipant(theFile, recipientHandle, serviceType)
            tell application id "\(messagesBundleIdentifier)"
                set targetAccount to first account whose service type is serviceType
                send theFile to participant recipientHandle of targetAccount
            end tell
        end sendFileToParticipant

        on sendFileToChat(theFile, chatID)
            tell application id "\(messagesBundleIdentifier)"
                send theFile to chat id chatID
            end tell
        end sendFileToChat
        """

    /// Sends a message only after the person approves `confirmation`.
    /// A decline, a timeout, or another open confirmation throws, and `deliver` is never called.
    /// The person can turn off "Allow tools that make changes" while the window is open,
    /// so it is checked again after approval.
    /// `deliver` returns the newest message row in chat.db,
    /// read immediately before the Apple event, or `nil` when it can't be read;
    /// after delivery, `locate` looks for the sent message among newer rows.
    /// Not finding it leaves the result without an @id but doesn't fail the send.
    static func send(
        _ request: SendRequest,
        identity: SendIdentity,
        confirmation: OutboundConfirmationRequest,
        tool: String = "messages_send",
        confirmer: any OutboundConfirming,
        areWritesEnabled: () -> Bool,
        deliver: (SendRequest) async throws -> Int64?,
        locate: (SendRequest, Int64) async -> OutgoingMessage?,
        inFlight: InFlightSends = .shared
    ) async throws -> [String: Value] {
        return try await confirmer.approve(confirmation) {
            guard areWritesEnabled() else { throw WritesDisabledError(tool: tool) }
            return try await deliverAndLocate(
                request,
                identity: identity,
                deliver: deliver,
                locate: locate,
                inFlight: inFlight
            )
        }
    }

    /// Messages reported an error that leaves open whether the message went out.
    struct UnconfirmedSend: Error {
        let error: SendError
        /// The newest message row before the send, or `nil` when chat.db couldn't be read.
        let baseline: Int64?
    }

    /// An error from `deliver` that leaves the outcome open is settled by chat.db when it can be:
    /// a message that is there was sent, and without one the error stands.
    private static func deliverAndLocate(
        _ request: SendRequest,
        identity: SendIdentity,
        deliver: (SendRequest) async throws -> Int64?,
        locate: (SendRequest, Int64) async -> OutgoingMessage?,
        inFlight: InFlightSends
    ) async throws -> [String: Value] {
        let token = inFlight.begin(identity)
        // Ends the send when delivery throws; ending it again below returns false.
        defer { _ = inFlight.end(token) }
        let rowID: Int64?
        var unconfirmed: SendError?
        do {
            rowID = try await deliver(request)
            log.notice("Messages accepted a message for sending")
        } catch let error as UnconfirmedSend {
            rowID = error.baseline
            unconfirmed = error.error
            log.notice("Messages reported an error for a send, so its database is checked for the message")
        }
        var sentMessage: OutgoingMessage?
        if let rowID {
            sentMessage = await locate(request, rowID)
        }
        // A send that may be equivalent overlapped this one and could have posted the message found,
        // so neither gets an @id; so does a send whose conversation couldn't be resolved.
        if inFlight.end(token) {
            log.notice("An equivalent send overlapped this one, or its conversation is unresolved, so it has no @id")
            sentMessage = nil
        } else if sentMessage == nil {
            log.notice("The sent message wasn't found in the Messages database")
        }
        if let unconfirmed, sentMessage == nil { throw unconfirmed }
        return request.result(sentMessage: sentMessage)
    }

    /// What makes two sends equivalent for finding their messages in chat.db:
    /// the conversation, the service, and the text.
    struct SendIdentity: Equatable, Sendable {
        /// `handle:` and a normalized handle for a one-to-one conversation,
        /// `chat:` and the ID for a group conversation,
        /// or `nil` when the conversation can't be resolved.
        let conversation: String?
        /// The service, lowercased.
        let service: String
        /// The text without surrounding whitespace.
        let text: String

        init(conversation: String?, service: String, text: String) {
            self.conversation = conversation
            self.service = service.lowercased()
            self.text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        /// Whether the two sends could post messages that chat.db can't tell apart.
        /// An unresolved conversation could be any conversation.
        func mayOverlap(_ other: SendIdentity) -> Bool {
            guard text == other.text, service == other.service else { return false }
            guard let conversation, let otherConversation = other.conversation else { return true }
            return conversation == otherConversation
        }
    }

    /// Returns a handle as chat.db stores it: an email address in lowercase,
    /// a phone number in E.164 form, or a short code of up to six digits.
    /// Returns `nil` for a longer phone number without a country code,
    /// which can't be compared with other forms of the same number.
    static func normalizedHandle(_ handle: String) -> String? {
        if handle.contains("@") {
            return handle.lowercased()
        }
        let digits = handle.filter(\.isNumber)
        if handle.hasPrefix("+"), !digits.isEmpty {
            return "+" + digits
        }
        return (1 ... 6).contains(digits.count) ? digits : nil
    }

    /// The identity of a send, after the conversation and service are resolved.
    /// A conversation with one participant is identified by that participant's handle,
    /// so a send by chatId and a send to the recipient are equivalent.
    static func sendIdentity(for request: SendRequest, target: SendTarget, chat: ChatDetails?) -> SendIdentity {
        let conversation: String?
        switch request.destination {
        case .recipient(let handle, _):
            conversation = normalizedHandle(handle).map { "handle:\($0)" }
        case .chat(let id):
            // A one-to-one chat whose handle can't be normalized is still identified, by its ID.
            if let participants = chat?.participants, participants.count == 1,
                let handle = normalizedHandle(participants[0])
            {
                conversation = "handle:\(handle)"
            } else {
                conversation = "chat:\(id)"
            }
        }
        return SendIdentity(conversation: conversation, service: target.service, text: request.text)
    }

    /// The sends in progress, so that equivalent sends at once get no @id:
    /// chat.db can't tell their messages apart.
    final class InFlightSends: Sendable {
        static let shared = InFlightSends()

        private struct Send {
            let identity: SendIdentity
            var overlapped: Bool
        }

        private let sends = OSAllocatedUnfairLock<[UUID: Send]>(initialState: [:])

        init() {}

        /// Registers a send and marks it and any equivalent send in progress as overlapped.
        /// A send whose conversation is unresolved is marked from the start.
        func begin(_ identity: SendIdentity) -> UUID {
            let token = UUID()
            sends.withLock { sends in
                var overlapped = identity.conversation == nil
                for (id, send) in sends where send.identity.mayOverlap(identity) {
                    sends[id]?.overlapped = true
                    overlapped = true
                }
                sends[token] = Send(identity: identity, overlapped: overlapped)
            }
            return token
        }

        /// Removes a send and returns whether it overlapped an equivalent send
        /// or had an unresolved conversation.
        /// Ending a send twice returns `false` the second time.
        func end(_ token: UUID) -> Bool {
            sends.withLock { $0.removeValue(forKey: token)?.overlapped ?? false }
        }
    }

    // MARK: Finding the sent message

    /// How long `messages_send` waits for the sent message to appear in chat.db.
    /// Messages records it asynchronously, usually within a second.
    static let sentMessageLookupTimeout: Duration = .seconds(5)

    /// A message from chat.db, with what's needed to match it to a send.
    struct OutgoingMessage: Equatable, Sendable {
        /// The message's row in chat.db, which grows with each new message.
        let rowID: Int64
        /// The message's guid, which messages_fetch reports as its @id.
        let id: String
        let chatID: String?
        /// The service that the message went out on, such as `iMessage` or `SMS`.
        let service: String?
        let text: String
        let date: Date
        let isFromMe: Bool
        /// Whether Messages has a delivery receipt for it. See `reportsReceipts(service:chatID:)`.
        var isDelivered = false
        /// Messages' error code for it, or 0 when it has none.
        var error = 0

        var expectsReceipt: Bool { MessageService.reportsReceipts(service: service, chatID: chatID) }

        /// Whether nothing more is expected soon: it failed, it was delivered, or it gets no receipt.
        var isSettled: Bool { error != 0 || isDelivered || !expectsReceipt }
    }

    /// Whether Messages records a delivery receipt for a message sent there: only for a one-to-one iMessage.
    /// Without one, "not delivered" would be a guess, and could get a message sent twice.
    static func reportsReceipts(service: String?, chatID: String?) -> Bool {
        service?.caseInsensitiveCompare("iMessage") == .orderedSame && chatID?.contains(";+;") != true
    }

    /// How a send's message was found among chat.db rows.
    enum SentMessageMatch: Equatable, Sendable {
        case none
        case one(OutgoingMessage)
        /// More than one row could be the message, so none is reported.
        case ambiguous
    }

    /// Finds the message that a send posted:
    /// a message from me, in a row newer than `baseline`,
    /// in the request's conversation, on `service`, with the request's text.
    /// Text is compared without surrounding whitespace, which Messages may trim.
    static func sentMessage(
        for request: SendRequest,
        service: String,
        after baseline: Int64,
        among messages: [OutgoingMessage]
    ) -> SentMessageMatch {
        let text = request.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = messages.filter { message in
            message.isFromMe
                && message.rowID > baseline
                && message.service?.caseInsensitiveCompare(service) == .orderedSame
                && message.text.trimmingCharacters(in: .whitespacesAndNewlines) == text
                && request.isDestination(ofChat: message.chatID)
        }
        switch matches.count {
        case 0: return .none
        case 1: return .one(matches[0])
        default: return .ambiguous
        }
    }

    /// Reads messages with `read` until one matches the send,
    /// `timeout` passes, or the task is cancelled.
    /// `read` returns `nil` when chat.db can't be read, which ends the search,
    /// as does an ambiguous match;
    /// an error from one read is retried with the next.
    static func awaitSentMessage(
        for request: SendRequest,
        service: String,
        after baseline: Int64,
        timeout: Duration,
        interval: Duration,
        read: () throws -> [OutgoingMessage]?
    ) async -> OutgoingMessage? {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while !Task.isCancelled {
            do {
                guard let messages = try read() else { return nil }
                switch sentMessage(for: request, service: service, after: baseline, among: messages) {
                case .one(let message):
                    return message
                case .ambiguous:
                    log.notice("More than one message matches the send, so it has no @id")
                    return nil
                case .none:
                    break
                }
            } catch {
                log.debug("Reading sent messages failed: \(error.localizedDescription, privacy: .public)")
            }
            guard clock.now < deadline else { return nil }
            do {
                try await Task.sleep(for: min(interval, deadline - clock.now))
            } catch {
                return nil
            }
        }
        return nil
    }

    /// The newest message row in chat.db,
    /// or `nil` when chat.db can't be read without asking the user.
    fileprivate func latestMessageRowID() -> Int64? {
        guard let access = try? openDatabase() else { return nil }
        defer { access.stop() }
        var rowID: Int64?
        do {
            let raw = try RawDatabase(access)
            defer { raw.close() }
            try raw.query("SELECT IFNULL(MAX(ROWID), 0) FROM message", bindings: []) { stmt in
                rowID = sqlite3_column_int64(stmt, 0)
            }
        } catch {
            log.error("Could not read the newest message row: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        return rowID
    }

    /// My messages in rows newer than `baseline`,
    /// or `nil` when chat.db can't be read without asking the user.
    fileprivate func outgoingMessages(after baseline: Int64) throws -> [OutgoingMessage]? {
        guard let access = try? openDatabase() else { return nil }
        defer { access.stop() }

        struct Row {
            let rowID: Int64
            let guid: String
            let service: String?
            let chatID: String
            let isDelivered: Bool
            let error: Int
        }
        var rows: [Row] = []
        let raw = try RawDatabase(access)
        defer { raw.close() }
        try raw.query(
            """
            SELECT m.ROWID, m.guid, m.service, c.guid, m.is_delivered, m.error
            FROM message m
            JOIN chat_message_join j ON j.message_id = m.ROWID
            JOIN chat c ON c.ROWID = j.chat_id
            WHERE m.ROWID > CAST(? AS INTEGER) AND m.is_from_me = 1
            ORDER BY m.ROWID
            LIMIT 200
            """,
            bindings: [String(baseline)]
        ) { stmt in
            guard let guid = RawDatabase.text(stmt, 1), let chatID = RawDatabase.text(stmt, 3) else { return }
            rows.append(
                Row(
                    rowID: sqlite3_column_int64(stmt, 0),
                    guid: guid,
                    service: RawDatabase.text(stmt, 2),
                    chatID: chatID,
                    isDelivered: sqlite3_column_int64(stmt, 4) != 0,
                    error: Int(sqlite3_column_int64(stmt, 5))
                )
            )
        }

        // The text comes from the iMessage package,
        // which decodes the attributed body that newer messages store instead of plain text.
        var messages: [String: Message] = [:]
        for chatID in Set(rows.map(\.chatID)) {
            let request = FetchRequest<Message>(predicate: .chatID(Chat.ID(rawValue: chatID)), limit: 50)
            for message in try access.database.fetch(request) {
                messages[message.id.rawValue] = message
            }
        }
        return rows.compactMap { row in
            guard let message = messages[row.guid] else { return nil }
            return OutgoingMessage(
                rowID: row.rowID,
                id: row.guid,
                chatID: row.chatID,
                service: row.service,
                text: message.text,
                date: message.date,
                isFromMe: true,
                isDelivered: row.isDelivered,
                error: row.error
            )
        }
    }

    /// How long a send waits for an iMessage's delivery receipt, so its result can say Delivered.
    static let deliveryReceiptWait: Duration = .milliseconds(1500)

    /// The sent message as it stands once its delivery is known or `timeout` has passed.
    /// `read` gives the message's current row, or `nil` when it can't be read.
    static func settledDelivery(
        of message: OutgoingMessage,
        timeout: Duration,
        interval: Duration,
        read: () -> OutgoingMessage?
    ) async -> OutgoingMessage {
        var latest = message
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while !latest.isSettled, clock.now < deadline, !Task.isCancelled {
            do { try await Task.sleep(for: min(interval, deadline - clock.now)) } catch { break }
            guard let current = read() else { break }
            latest = current
        }
        return latest
    }

    /// Who and what the confirmation shows, and the service the message goes out on.
    struct SendTarget: Equatable, Codable, Sendable {
        /// The phone number or email address,
        /// or the name and participants of a conversation.
        let recipient: String
        let conversationID: String?
        let service: String
    }

    /// A conversation's details from chat.db.
    struct ChatDetails: Equatable, Sendable {
        let displayName: String?
        let participants: [String]
        /// The conversation's service, such as `iMessage` or `SMS`.
        let service: String?
    }

    /// Resolves what the confirmation shows.
    /// A conversation must have readable participants and a service,
    /// so that the user can see who would receive the message;
    /// `chat` is `nil` when chat.db can't be read.
    static func resolvedTarget(for request: SendRequest, chat: ChatDetails?) throws -> SendTarget {
        switch request.destination {
        case .recipient(let handle, let service):
            return SendTarget(recipient: handle, conversationID: nil, service: service.rawValue)
        case .chat(let id):
            guard let chat, !chat.participants.isEmpty,
                let service = chat.service, !service.isEmpty
            else {
                throw SendError.chatUnresolved(id)
            }
            let participants = chat.participants.joined(separator: ", ")
            var recipient = participants
            // Another app or person can name a group chat,
            // so the name is shown on one line and shortened.
            let name = OutboundConfirmationRequest.sanitized(chat.displayName ?? "", maxLength: 80)
            if !name.isEmpty {
                recipient = "\(name) (\(participants))"
            }
            return SendTarget(
                recipient: recipient,
                conversationID: id,
                service: service
            )
        }
    }

    /// Finds a handle's name in Contacts.
    typealias ContactName = (_ handle: String) -> String?

    /// The "To" line: every handle in full, each with its name in Contacts or a note that it has none.
    ///
    /// `contactName` is `nil` when Contacts can't be read, and then the line has the handles alone.
    /// The names stay out of `SendTarget`, which a draft keeps and compares.
    static func recipientLine(
        for destination: SendRequest.Destination,
        target: SendTarget,
        chat: ChatDetails?,
        contactName: ContactName?
    ) -> String {
        guard let contactName else { return target.recipient }
        func named(_ handle: String) -> String {
            let name = OutboundConfirmationRequest.sanitized(contactName(handle) ?? "", maxLength: 80)
            return name.isEmpty ? "\(handle) (not in Contacts)" : "\(name) (\(handle))"
        }
        let line: String
        switch destination {
        case .recipient(let handle, _):
            line = named(handle)
        case .chat:
            let people = (chat?.participants ?? []).map(named).joined(separator: ", ")
            let name = OutboundConfirmationRequest.sanitized(chat?.displayName ?? "", maxLength: 80)
            line = name.isEmpty ? people : "\(name): \(people)"
        }
        // Names must never push a handle off the end of the line.
        return line.isEmpty || line.count > recipientLineLength ? target.recipient : line
    }

    private static let recipientLineLength = 4000

    /// Says how many people a group has, since a long list scrolls.
    private static func recipientLabel(for chat: ChatDetails?) -> String {
        guard let people = chat?.participants.count, people > 1 else { return "To" }
        return "To (\(people) people)"
    }

    /// What the person is asked to approve: the exact recipient handles, the service,
    /// and the full text as it will be sent.
    /// The client name and the group name come from outside iMCP,
    /// so the request shows each on one line.
    static func confirmation(
        for request: SendRequest,
        target: SendTarget,
        chat: ChatDetails? = nil,
        contactName: ContactName? = nil,
        clientName: String?
    ) -> OutboundConfirmationRequest {
        let to = recipientLine(for: request.destination, target: target, chat: chat, contactName: contactName)
        var details: [OutboundConfirmationRequest.Detail] = [
            .init(label: recipientLabel(for: chat), value: to, maxLength: recipientLineLength)
        ]
        if let conversationID = target.conversationID {
            details.append(.init(label: "Conversation", value: conversationID, isIdentifier: true, maxLength: 200))
        }
        details.append(.init(label: "Service", value: target.service))
        return OutboundConfirmationRequest(
            action: "Send Message",
            clientName: clientName,
            details: details,
            body: request.text
        )
    }

    /// Reads a conversation's details from chat.db without asking the user,
    /// or returns `nil` when it can't be read or the request names no conversation.
    /// A conversation that chat.db doesn't have is an error.
    fileprivate func chatDetails(for request: SendRequest) throws -> ChatDetails? {
        guard case .chat(let id) = request.destination else { return nil }
        guard let access = try? openDatabase() else { return nil }
        defer { access.stop() }
        let fetch = FetchRequest<Chat>(predicate: .id(Chat.ID(rawValue: id)), limit: 1)
        guard let chat = try access.database.fetch(fetch).first else {
            throw SendError.unknownChat(id)
        }
        var service: String?
        let raw = try RawDatabase(access)
        defer { raw.close() }
        try raw.query("SELECT service_name FROM chat WHERE guid = ? LIMIT 1", bindings: [id]) { stmt in
            service = RawDatabase.text(stmt, 0)
        }
        return ChatDetails(
            displayName: chat.displayName,
            participants: chat.participants.map(\.rawValue),
            service: service
        )
    }

    /// Rejects a known Automation denial before confirmation.
    /// Other results allow confirmation to proceed;
    /// macOS can ask for permission when the Apple event is sent.
    fileprivate static func checkAutomationPermission() async throws {
        let status = await AutomationPermission.shared.status(of: messagesBundleIdentifier)
        if status == OSStatus(errAEEventNotPermitted) {
            throw SendError.notAuthorized
        }
    }

    /// Hands the message to Messages, off the main thread,
    /// and returns the newest message row read immediately before the Apple event.
    fileprivate func deliver(_ request: SendRequest, approvedChat: ChatDetails?) async throws -> Int64? {
        let baseline = OSAllocatedUnfairLock<Int64?>(initialState: nil)
        do {
            _ = try await NSAppleScript.execute(
                Self.sendScriptSource,
                calling: request.subroutine,
                in: messagesBundleIdentifier
            ) {
                let rowID = try Self.prepareDelivery(
                    for: request,
                    approvedChat: approvedChat,
                    currentChat: { try self.chatDetails(for: request) },
                    baseline: { self.latestMessageRowID() }
                )
                baseline.withLock { $0 = rowID }
            }
        } catch {
            guard let sendError = SendError(scriptError: error, request: request) else { throw error }
            guard sendError.isCertainlyUnsent else {
                throw UnconfirmedSend(error: sendError, baseline: baseline.withLock { $0 })
            }
            throw sendError
        }
        return baseline.withLock { $0 }
    }

    /// Runs immediately before the Apple event that sends a message.
    /// A conversation must still have the participants and service the user approved;
    /// otherwise, or when it can't be read again, the send stops with nothing sent.
    /// Then the newest message row is read from chat.db as it is now.
    static func prepareDelivery(
        for request: SendRequest,
        approvedChat: ChatDetails?,
        currentChat: () throws -> ChatDetails?,
        baseline: () -> Int64?
    ) throws -> Int64? {
        if case .chat(let id) = request.destination {
            guard let approvedChat,
                let current = try? currentChat(),
                Set(current.participants) == Set(approvedChat.participants),
                current.service == approvedChat.service
            else {
                throw SendError.chatChanged(id)
            }
        }
        return baseline()
    }

    enum SendError: ClientReadableError, Equatable {
        case invalidArgument(String)
        case notAuthorized
        case unknownChat(String)
        case chatUnresolved(String)
        case chatChanged(String)
        case noAccountOrRecipient(String, SendService)
        case stagingFailed(String)
        case notStarted(String)
        case appleScript(number: Int?, message: String)

        /// The error for a send whose script threw `error`, or `nil` for one that isn't about running the script.
        init?(scriptError error: any Error, request: SendRequest) {
            switch error {
            case let error as NSAppleScript.ExecutionError:
                self.init(error, request: request)
            // `NSAppleScript.execute` throws these two only when the script never started.
            case is NSAppleScript.QueueBusyError:
                self = .notStarted("a script for another request is still running. Try again in a minute")
            case is CancellationError:
                self = .notStarted("the request was cancelled before Messages got it")
            default:
                return nil
            }
        }

        /// Describes an error that AppleScript reports for a send.
        init(_ error: NSAppleScript.ExecutionError, request: SendRequest) {
            switch (error.number, request.destination) {
            case (Int(errAEEventNotPermitted), _):
                self = .notAuthorized
            case (Int(errAENoSuchObject), .chat(let id)):
                self = .unknownChat(id)
            case (Int(errAENoSuchObject), .recipient(let handle, let service)),
                (Int(errAEIllegalIndex), .recipient(let handle, let service)):
                self = .noAccountOrRecipient(handle, service)
            default:
                self = .appleScript(number: error.number, message: error.message)
            }
        }

        /// Whether nothing can have gone out. An error that Messages reports during the send leaves that open.
        var isCertainlyUnsent: Bool {
            if case .appleScript = self { false } else { true }
        }

        /// Whether Messages stopped answering, so the send can still go through.
        var isTimeout: Bool {
            if case .appleScript(Int(errAETimeout), _) = self { true } else { false }
        }

        var errorDescription: String? {
            switch self {
            case .appleScript where isTimeout:
                return
                    "Messages didn't answer in time, so this may or may not have been sent. \(Self.checkFirst)"
            case .invalidArgument(let message):
                return "Invalid argument: \(message). Nothing was sent."
            case .notAuthorized:
                return
                    "Allow iMCP+ to control Messages in System Settings > Privacy & Security > Automation. Nothing was sent."
            case .unknownChat(let id):
                return "Conversation \(id) wasn't found. Nothing was sent."
            case .chatUnresolved(let id):
                return
                    "iMCP+ couldn't read the participants and service of conversation \(id) from the Messages database, so it can't show who would receive the message. Turn on Messages in iMCP+ and grant the Messages folder, or send to a recipient instead. Nothing was sent."
            case .chatChanged(let id):
                return
                    "Conversation \(id) changed after you confirmed the message, or iMCP+ couldn't read it again: its participants or service no longer match what you approved. Nothing was sent."
            case .noAccountOrRecipient(let handle, let service):
                return
                    "Messages couldn't find a signed-in \(service.rawValue) account or recipient \(handle). Nothing was sent."
            case .stagingFailed(let reason):
                return
                    "iMCP+ couldn't put the file in ~/Library/Messages/Attachments/iMCP, where Messages reads files to send: \(reason). The sandboxed iMCP+ app can't write there, so iMCP+ Helper does; it needs to be running with Full Disk Access. Nothing was sent."
            case .notStarted(let reason):
                return "Nothing was sent: \(reason)\(reason.hasSuffix(".") ? "" : ".")"
            case .appleScript(let number, let message):
                let code = number.map { " (error \($0))" } ?? ""
                let reason = message.trimmingCharacters(in: .whitespacesAndNewlines)
                let reported = reason.isEmpty ? "it gave no reason" : reason
                return
                    "Messages reported a send error: \(reported)\(code). This may or may not have been sent. \(Self.checkFirst)"
            }
        }

        private static let checkFirst = "Look for it with messages_fetch before sending it again."
    }
}

// MARK: - Sending files

extension MessageService {
    /// A validated `messages_send_attachment` call: where the file goes and the file itself.
    /// The file arrives as bytes, never as a path on this Mac.
    struct AttachmentSendRequest: Equatable, Sendable {
        let destination: SendRequest.Destination
        /// A file name without any folder.
        let name: String
        let content: Data

        init(destination: SendRequest.Destination, name: String, content: Data) {
            self.destination = destination
            self.name = name
            self.content = content
        }

        /// Validates the arguments because the server does not enforce the schema.
        init(arguments: [String: Value]) throws {
            func string(_ name: String) throws -> String? {
                guard let value = arguments[name], !value.isNull else { return nil }
                guard let string = value.stringValue else {
                    throw SendError.invalidArgument("\(name) must be a string")
                }
                return string
            }
            guard let rawName = try string("name"), let name = Self.fileName(rawName) else {
                throw SendError.invalidArgument("name is required and must be a file name, such as photo.jpg")
            }
            guard let encoded = try string("base64"),
                let content = Data(base64Encoded: encoded, options: .ignoreUnknownCharacters),
                !content.isEmpty
            else {
                throw SendError.invalidArgument("base64 is required and must be the file's bytes in base64")
            }
            guard content.count <= maxAttachmentMaxBytes else {
                throw SendError.invalidArgument(
                    "the file is \(content.count) bytes, more than the \(maxAttachmentMaxBytes) allowed"
                )
            }
            self.init(destination: try SendRequest.destination(from: arguments), name: name, content: content)
        }

        /// The last path component of `raw`, without characters a file name can't hold,
        /// or `nil` when nothing usable is left.
        static func fileName(_ raw: String) -> String? {
            let last = raw.replacingOccurrences(of: "\\", with: "/").split(separator: "/").last.map(String.init) ?? ""
            let cleaned = last.replacingOccurrences(of: ":", with: "-")
                .filter {
                    !$0.isNewline && $0.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
                }
                .trimmingCharacters(in: .whitespaces)
            guard !cleaned.isEmpty, cleaned != ".", cleaned != "..", !cleaned.hasPrefix("."),
                cleaned.utf8.count <= 255
            else { return nil }
            return cleaned
        }

        /// The file's type, from its extension.
        var mimeType: String? {
            UTType(filenameExtension: (name as NSString).pathExtension)?.preferredMIMEType
        }

        /// The destination as a text send, for the checks that look only at where a message goes.
        var destinationRequest: SendRequest {
            SendRequest(destination: destination, text: name)
        }

        /// The call to a file handler in ``MessageService/sendScriptSource``.
        func subroutine(file: URL) -> NSAppleScript.Subroutine {
            switch destination {
            case .recipient(let handle, let service):
                return NSAppleScript.Subroutine(
                    "sendFileToParticipant",
                    [.file(file), .string(handle), .enumCode(service.serviceTypeCode)]
                )
            case .chat(let id):
                return NSAppleScript.Subroutine("sendFileToChat", [.file(file), .string(id)])
            }
        }
    }

    /// What the person is asked to approve for a file: the recipients, the service,
    /// and the file's name, type, and size.
    static func confirmation(
        for request: AttachmentSendRequest,
        target: SendTarget,
        chat: ChatDetails? = nil,
        contactName: ContactName? = nil,
        clientName: String?
    ) -> OutboundConfirmationRequest {
        let to = recipientLine(for: request.destination, target: target, chat: chat, contactName: contactName)
        var details: [OutboundConfirmationRequest.Detail] = [
            .init(label: recipientLabel(for: chat), value: to, maxLength: recipientLineLength)
        ]
        if let conversationID = target.conversationID {
            details.append(.init(label: "Conversation", value: conversationID, isIdentifier: true, maxLength: 200))
        }
        details.append(.init(label: "Service", value: target.service))
        details.append(.init(label: "File", value: request.name, maxLength: 255))
        if let mime = request.mimeType {
            details.append(.init(label: "Type", value: mime))
        }
        details.append(
            .init(
                label: "Size",
                value: ByteCountFormatter.string(fromByteCount: Int64(request.content.count), countStyle: .file)
            )
        )
        return OutboundConfirmationRequest(action: "Send Attachment", clientName: clientName, details: details)
    }

    /// Where files wait for Messages to send them. Messages reads a file from its own
    /// Attachments folder (BlueBubbles server, Apache-2.0, stages files the same way).
    /// The sandboxed app can't write there, so iMCP Helper does (`AttachmentStager.helper`).
    /// Copies are not removed right after sending, since Messages can still be reading one;
    /// the helper sweeps copies older than an hour whenever it stages another.
    static var attachmentStagingDirectory: URL {
        MessagesFileStaging.directory(home: FileManager.userHomeDirectoryURL)
    }

    /// Writes the file into a new folder of its own under `directory`.
    static func stage(_ request: AttachmentSendRequest, in directory: URL) throws -> URL {
        do {
            return try MessagesFileStaging.stage(name: request.name, content: request.content, in: directory)
        } catch let error as MessagesFileStaging.StagingError {
            throw SendError.stagingFailed(error.message)
        }
    }

    /// How a file gets to the place Messages reads it from.
    struct AttachmentStager: Sendable {
        var stage: @Sendable (_ name: String, _ content: Data) async throws -> URL
        var remove: @Sendable (_ staged: URL) async -> Void

        /// Stages through iMCP Helper, which isn't sandboxed.
        static let helper = AttachmentStager(
            stage: { name, content in
                let response: StageFileResponse
                do {
                    response = try await HomeService.shared.stageFile(
                        StageFileRequest(operation: .stage, name: name, content: content)
                    )
                } catch {
                    throw SendError.stagingFailed(error.localizedDescription)
                }
                guard response.error == nil, let path = response.path else {
                    throw SendError.stagingFailed(response.error ?? "iMCP+ Helper didn't return a path.")
                }
                return URL(fileURLWithPath: path)
            },
            remove: { staged in
                _ = try? await HomeService.shared.stageFile(StageFileRequest(operation: .remove, path: staged.path))
            }
        )
    }

    /// The message that sent the staged file: mine, newer than the baseline, in the request's
    /// conversation, with an attachment from the staged folder (or, failing that, with the
    /// file's name). More than one candidate is ambiguous, so none is reported.
    /// With `byFolderOnly`, the name isn't enough: another file can have the same one.
    static func sentAttachmentMessage(
        for request: AttachmentSendRequest,
        staged: URL,
        byFolderOnly: Bool = false,
        among candidates: [(message: MessagesStore.MessageRow, attachments: [MessagesStore.AttachmentRow])]
    ) -> MessagesStore.MessageRow? {
        let destination = request.destinationRequest
        let inConversation = candidates.filter { destination.isDestination(ofChat: $0.message.chatGUID) }
        let folder = staged.deletingLastPathComponent().lastPathComponent
        let byFolder = inConversation.filter { candidate in
            candidate.attachments.contains { $0.filename?.contains(folder) ?? false }
        }
        if byFolder.count == 1 { return byFolder[0].message }
        if byFolderOnly { return nil }
        let byName = inConversation.filter { candidate in
            candidate.attachments.contains { $0.transferName == request.name }
        }
        return byName.count == 1 ? byName[0].message : nil
    }

    /// Stages the file, hands it to Messages, and looks for the message that sent it.
    fileprivate func deliverAttachment(
        _ request: AttachmentSendRequest,
        approvedChat: ChatDetails?
    ) async throws -> [String: Value] {
        let destination = request.destinationRequest
        let staged = try await stager.stage(request.name, request.content)
        let baseline = OSAllocatedUnfairLock<Int64?>(initialState: nil)
        var unconfirmed: SendError?
        do {
            _ = try await NSAppleScript.execute(
                Self.sendScriptSource,
                calling: request.subroutine(file: staged),
                in: messagesBundleIdentifier
            ) {
                let rowID = try Self.prepareDelivery(
                    for: destination,
                    approvedChat: approvedChat,
                    currentChat: { try self.chatDetails(for: destination) },
                    baseline: { self.latestMessageRowID() }
                )
                baseline.withLock { $0 = rowID }
            }
            log.notice("Messages accepted a file for sending")
        } catch {
            let sendError: any Error = SendError(scriptError: error, request: destination) ?? error
            guard Self.mayHaveSent(after: sendError) else {
                await stager.remove(staged)
                throw sendError
            }
            // The file may have gone out, and Messages may still read it, so it stays.
            unconfirmed = sendError as? SendError
            log.notice("Messages reported an error for a file, so its database is checked for the message")
        }

        var sent: MessagesStore.MessageRow?
        if let rowID = baseline.withLock({ $0 }) {
            let clock = ContinuousClock()
            let deadline = clock.now + Self.sentMessageLookupTimeout
            while sent == nil, clock.now < deadline, !Task.isCancelled {
                let candidates = (try? self.withStore { try $0.outgoingAttachments(after: rowID) }) ?? []
                sent = Self.sentAttachmentMessage(
                    for: request,
                    staged: staged,
                    byFolderOnly: unconfirmed != nil,
                    among: candidates
                )
                if sent == nil { try? await Task.sleep(for: .milliseconds(250)) }
            }
        }
        if let unconfirmed, sent == nil { throw unconfirmed }

        var object: [String: Value] = [
            "@type": "Message",
            "attachment": .object(
                [
                    "@type": "MediaObject",
                    "name": .string(request.name),
                    "contentSize": .int(request.content.count),
                ].merging(request.mimeType.map { ["encodingFormat": Value.string($0)] } ?? [:]) { first, _ in first }
            ),
        ]
        if let sent {
            object["@id"] = .string(sent.guid)
            if let date = sent.date { object["createdAt"] = .string(date.formatted(.iso8601)) }
            if let chatID = sent.chatGUID { object["isPartOf"] = ["@type": "Conversation", "@id": .string(chatID)] }
            if sent.error != 0 { object["error"] = .int(sent.error) }
        }
        var result: [String: Value] = [
            "@context": "https://schema.org",
            "@type": "SendAction",
            "object": .object(object),
        ]
        Self.addOutcome(error: sent?.error ?? 0, to: &result)
        if sent == nil {
            result["description"] = .string(
                "Messages accepted the file, but iMCP+ couldn't find the message in the Messages database within \(Self.sentMessageLookupTimeout.components.seconds) seconds, so it has no @id."
            )
        }
        switch request.destination {
        case .recipient(let handle, let service):
            result["recipient"] = ["@id": .string(handle)]
            result["instrument"] = ["name": .string(service.rawValue)]
        case .chat(let id):
            result["recipient"] = ["@type": "Conversation", "@id": .string(id)]
        }
        return result
    }
}

/// Packs four ASCII characters into an Apple event code.
private func fourCharCode(_ string: StaticString) -> FourCharCode {
    string.withUTF8Buffer { bytes in
        bytes.reduce(0) { $0 << 8 | FourCharCode($1) }
    }
}
