import AppKit
import Foundation
import MCP
import SwiftUI
import os
import XCTest

final class MessagesTests: XCTestCase {
    private typealias SendRequest = MessageService.SendRequest
    private typealias SendError = MessageService.SendError
    private typealias OutgoingMessage = MessageService.OutgoingMessage

    // MARK: - Arguments

    func testRecipientsAreNormalizedPhoneNumbersOrEmailAddresses() {
        XCTAssertEqual(SendRequest.normalizedRecipient("+1 (555) 123-4567"), "+15551234567")
        XCTAssertEqual(SendRequest.normalizedRecipient(" 555.123.4567 "), "5551234567")
        XCTAssertEqual(SendRequest.normalizedRecipient("12345"), "12345")
        XCTAssertEqual(SendRequest.normalizedRecipient("jane@example.com"), "jane@example.com")

        XCTAssertNil(SendRequest.normalizedRecipient(""))
        XCTAssertNil(SendRequest.normalizedRecipient("Jane Appleseed"))
        XCTAssertNil(SendRequest.normalizedRecipient("12"))
        XCTAssertNil(SendRequest.normalizedRecipient("1234567890123456"))
        XCTAssertNil(SendRequest.normalizedRecipient("555-CALL-NOW"))
        XCTAssertNil(SendRequest.normalizedRecipient("1+5551234567"))
        XCTAssertNil(SendRequest.normalizedRecipient("jane@example"))
        XCTAssertNil(SendRequest.normalizedRecipient("jane @example.com"))
    }

    func testRecipientDefaultsToIMessage() throws {
        let request = try SendRequest(arguments: ["recipient": "+1 555 123 4567", "text": "Hi"])
        XCTAssertEqual(request.destination, .recipient("+15551234567", .iMessage))
        XCTAssertEqual(request.text, "Hi")
    }

    func testServiceIsMatchedWithoutRegardToCase() throws {
        let sms = try SendRequest(arguments: ["recipient": "5551234567", "text": "Hi", "service": "sms"])
        XCTAssertEqual(sms.destination, .recipient("5551234567", .SMS))

        let rcs = try SendRequest(arguments: ["recipient": "5551234567", "text": "Hi", "service": "RCS"])
        XCTAssertEqual(rcs.destination, .recipient("5551234567", .RCS))

        let null = try SendRequest(arguments: ["recipient": "5551234567", "text": "Hi", "service": .null])
        XCTAssertEqual(null.destination, .recipient("5551234567", .iMessage))
    }

    func testTextIsKeptExactly() throws {
        let text = "  Line one\nLine \"two\" & \\three\\  "
        let request = try SendRequest(arguments: ["recipient": "5551234567", "text": .string(text)])
        XCTAssertEqual(request.text, text)
    }

    func testChatIDIsKept() throws {
        let request = try SendRequest(arguments: ["chatId": "any;+;chat123456", "text": "Hi"])
        XCTAssertEqual(request.destination, .chat("any;+;chat123456"))
    }

    // MARK: - Confirmation details

    func testRecipientTargetShowsTheHandleAndService() throws {
        let request = SendRequest(destination: .recipient("+15551234567", .SMS), text: "Hi")
        XCTAssertEqual(
            try MessageService.resolvedTarget(for: request, chat: nil),
            .init(recipient: "+15551234567", conversationID: nil, service: "SMS")
        )
    }

    func testChatTargetShowsItsParticipantsAndService() throws {
        let request = SendRequest(destination: .chat("any;+;chat123456"), text: "Hi")
        let chat = MessageService.ChatDetails(
            displayName: "Book Club",
            participants: ["+15551234567", "jane@example.com"],
            service: "iMessage"
        )
        XCTAssertEqual(
            try MessageService.resolvedTarget(for: request, chat: chat),
            .init(
                recipient: "Book Club (+15551234567, jane@example.com)",
                conversationID: "any;+;chat123456",
                service: "iMessage"
            )
        )
    }

    func testUnresolvedChatsAreBlockedBeforeConfirmation() {
        let request = SendRequest(destination: .chat("any;+;chat123456"), text: "Hi")
        let unresolved: [MessageService.ChatDetails?] = [
            nil,
            .init(displayName: "Book Club", participants: [], service: "iMessage"),
            .init(displayName: nil, participants: ["+15551234567"], service: nil),
            .init(displayName: nil, participants: ["+15551234567"], service: ""),
        ]
        for chat in unresolved {
            XCTAssertThrowsError(
                try MessageService.resolvedTarget(for: request, chat: chat),
                "\(String(describing: chat))"
            ) { error in
                XCTAssertEqual(error as? SendError, .chatUnresolved("any;+;chat123456"))
                XCTAssertTrue(error.localizedDescription.contains("Nothing was sent"), error.localizedDescription)
            }
        }
    }

    func testInvalidArgumentsAreErrors() {
        let cases: [(arguments: [String: Value], message: String)] = [
            (["recipient": "5551234567"], "text is required"),
            (["recipient": "5551234567", "text": " \n "], "text is required"),
            (["recipient": "5551234567", "text": 42], "text must be a string"),
            (["text": "Hi"], "either recipient or chatId"),
            (["recipient": "5551234567", "chatId": "iMessage;-;+15551234567", "text": "Hi"], "not both"),
            (["recipient": "Jane", "text": "Hi"], "phone number or an email address"),
            (["recipient": "5551234567", "text": "Hi", "service": "WhatsApp"], "one of: iMessage, SMS, RCS"),
            (["chatId": "iMessage;-;+15551234567", "text": "Hi", "service": "SMS"], "own service"),
            (["chatId": "+15551234567", "text": "Hi"], "conversation @id"),
            (["chatId": 7, "text": "Hi"], "chatId must be a string"),
        ]

        for (arguments, message) in cases {
            XCTAssertThrowsError(try SendRequest(arguments: arguments), "\(arguments)") { error in
                XCTAssertTrue(
                    error.localizedDescription.contains(message),
                    "\(arguments): \(error.localizedDescription)"
                )
            }
        }
    }

    // MARK: - Apple event

    func testParticipantEventCallsTheHandlerWithTypedParameters() throws {
        let text = "\" & (do shell script \"echo nope\") & \""
        let request = SendRequest(destination: .recipient("+15551234567", .SMS), text: text)
        let event = request.subroutine.event()

        XCTAssertEqual(event.eventClass, fourCharCode("ascr"))
        XCTAssertEqual(event.eventID, fourCharCode("psbr"))
        XCTAssertEqual(event.paramDescriptor(forKeyword: fourCharCode("snam"))?.stringValue, "sendtoparticipant")

        let parameters = try XCTUnwrap(event.paramDescriptor(forKeyword: keyDirectObject))
        XCTAssertEqual(parameters.numberOfItems, 3)
        XCTAssertEqual(parameters.atIndex(1)?.stringValue, text)
        XCTAssertEqual(parameters.atIndex(2)?.stringValue, "+15551234567")
        XCTAssertEqual(parameters.atIndex(3)?.descriptorType, typeEnumerated)
        XCTAssertEqual(parameters.atIndex(3)?.enumCodeValue, fourCharCode("ssms"))
    }

    func testServicesUseTheMessagesDictionaryCodes() {
        XCTAssertEqual(MessageService.SendService.iMessage.serviceTypeCode, fourCharCode("sims"))
        XCTAssertEqual(MessageService.SendService.SMS.serviceTypeCode, fourCharCode("ssms"))
        XCTAssertEqual(MessageService.SendService.RCS.serviceTypeCode, fourCharCode("srcs"))
    }

    func testChatEventCallsTheChatHandler() throws {
        let request = SendRequest(destination: .chat("iMessage;+;chat123456"), text: "Hi")
        let event = request.subroutine.event()

        XCTAssertEqual(event.paramDescriptor(forKeyword: fourCharCode("snam"))?.stringValue, "sendtochat")
        let parameters = try XCTUnwrap(event.paramDescriptor(forKeyword: keyDirectObject))
        XCTAssertEqual(parameters.numberOfItems, 2)
        XCTAssertEqual(parameters.atIndex(1)?.stringValue, "Hi")
        XCTAssertEqual(parameters.atIndex(2)?.stringValue, "iMessage;+;chat123456")
    }

    /// Compiling reads the Messages dictionary but runs nothing.
    @MainActor
    func testSendScriptCompilesAndDefinesTheHandlers() throws {
        let source = MessageService.sendScriptSource
        XCTAssertTrue(source.contains("on sendToParticipant(messageText, recipientHandle, serviceType)"))
        XCTAssertTrue(source.contains("on sendToChat(messageText, chatID)"))
        XCTAssertTrue(source.contains("tell application id \"com.apple.MobileSMS\""))

        let script = try XCTUnwrap(NSAppleScript(source: source))
        var errorInfo: NSDictionary?
        XCTAssertTrue(script.compileAndReturnError(&errorInfo), String(describing: errorInfo))
    }

    func testNotedContactScriptCompiles() throws {
        let script = try XCTUnwrap(NSAppleScript(source: NotedContactSave.scriptSource))
        var errorInfo: NSDictionary?
        XCTAssertTrue(script.compileAndReturnError(&errorInfo), String(describing: errorInfo))
    }

    // MARK: - Confirmation

    private func identity(_ request: SendRequest, service: String = "SMS") -> MessageService.SendIdentity {
        switch request.destination {
        case .recipient(let handle, _):
            return .init(conversation: "handle:\(handle.lowercased())", service: service, text: request.text)
        case .chat(let id):
            return .init(conversation: "chat:\(id)", service: service, text: request.text)
        }
    }

    /// Answers every confirmation the same way, and keeps what it was asked.
    private final class Answering: OutboundConfirming, @unchecked Sendable {
        private let answer: OutboundConfirmationAnswer
        private let asked = OSAllocatedUnfairLock(initialState: [OutboundConfirmationRequest]())
        var requests: [OutboundConfirmationRequest] { asked.withLock { $0 } }

        init(_ answer: OutboundConfirmationAnswer) { self.answer = answer }

        func confirm(_ request: OutboundConfirmationRequest) async -> OutboundConfirmationAnswer {
            asked.withLock { $0.append(request) }
            return answer
        }
    }

    /// Opens no window and lets the real timeout run out.
    private struct NeverAnswering: OutboundConfirming {
        let timeout: Duration

        func confirm(_ request: OutboundConfirmationRequest) async -> OutboundConfirmationAnswer {
            await OutboundConfirmation.ask(timeout: timeout, gate: .init()) { _ in {} }
        }
    }

    private let sampleConfirmation = OutboundConfirmationRequest(action: "Send Message", clientName: nil, details: [])

    private func sendWithoutDelivering(
        _ request: SendRequest,
        confirmer: any OutboundConfirming
    ) async -> Error? {
        do {
            _ = try await MessageService.send(
                request,
                identity: identity(request),
                confirmation: sampleConfirmation,
                confirmer: confirmer,
                areWritesEnabled: { true },
                deliver: { _ in
                    XCTFail("delivered without approval")
                    return nil
                },
                locate: { _, _ in
                    XCTFail("looked for a message without approval")
                    return nil
                }
            )
            XCTFail("expected an error")
            return nil
        } catch {
            return error
        }
    }

    func testDeclinedSendNeverDelivers() async {
        let request = SendRequest(destination: .recipient("+15551234567", .iMessage), text: "Hi")
        let error = await sendWithoutDelivering(request, confirmer: Answering(.declined))
        XCTAssertEqual(error as? OutboundConfirmationError, .declined(action: "Send Message"))
        XCTAssertTrue(error?.localizedDescription.contains("Nothing was done") == true)
    }

    func testUnansweredConfirmationTimesOutAndNeverDelivers() async {
        let request = SendRequest(destination: .recipient("+15551234567", .iMessage), text: "Hi")
        let error = await sendWithoutDelivering(request, confirmer: NeverAnswering(timeout: .milliseconds(50)))
        XCTAssertEqual(error as? OutboundConfirmationError, .timedOut(action: "Send Message"))
    }

    func testBusyConfirmationNeverDelivers() async {
        let request = SendRequest(destination: .recipient("+15551234567", .SMS), text: "Hi")
        let error = await sendWithoutDelivering(request, confirmer: Answering(.busy))
        XCTAssertEqual(error as? OutboundConfirmationError, .busy(action: "Send Message"))
    }

    func testConfirmedSendDeliversOnceAndReportsTheSentMessage() async throws {
        let request = SendRequest(destination: .chat("iMessage;-;+15551234567"), text: "Hi")
        var events: [String] = []
        let sent = OutgoingMessage(
            rowID: 101,
            id: "B6E1F0C2-0000-4000-8000-000000000001",
            chatID: "iMessage;-;+15551234567",
            service: "iMessage",
            text: "Hi",
            date: Date(timeIntervalSinceReferenceDate: 800_000_000),
            isFromMe: true
        )

        let result = try await MessageService.send(
            request,
            identity: identity(request, service: "iMessage"),
            confirmation: sampleConfirmation,
            confirmer: Answering(.approved),
            areWritesEnabled: { true },
            deliver: {
                XCTAssertEqual($0, request)
                events.append("deliver")
                return 100
            },
            locate: { located, baseline in
                XCTAssertEqual(located, request)
                events.append("locate after \(baseline)")
                return sent
            },
            inFlight: MessageService.InFlightSends()
        )

        XCTAssertEqual(events, ["deliver", "locate after 100"])
        XCTAssertEqual(result["@type"], "SendAction")
        XCTAssertEqual(result["recipient"], ["@type": "Conversation", "@id": "iMessage;-;+15551234567"])
        XCTAssertEqual(
            result["object"],
            [
                "@type": "Message",
                "@id": "B6E1F0C2-0000-4000-8000-000000000001",
                "text": "Hi",
                "createdAt": .string(sent.date.formatted(.iso8601)),
                "isPartOf": ["@type": "Conversation", "@id": "iMessage;-;+15551234567"],
                "service": "iMessage",
                "isDelivered": false,
            ]
        )
        XCTAssertEqual(result["instrument"], ["name": "iMessage"])
        XCTAssertNil(result["description"])
    }

    /// The card colors the bubble and words its status from these, so they are the message's own
    /// row: the service it went out on, not the one asked for, and how far Messages says it got.
    func testTheResultCarriesTheServiceUsedAndTheDeliveryState() {
        func sent(_ service: String, delivered: Bool = false, error: Int = 0) -> OutgoingMessage {
            OutgoingMessage(
                rowID: 101,
                id: "B6E1F0C2-0000-4000-8000-000000000001",
                chatID: "any;-;+15551234567",
                service: service,
                text: "Hi",
                date: Date(timeIntervalSinceReferenceDate: 800_000_000),
                isFromMe: true,
                isDelivered: delivered,
                error: error
            )
        }
        // Asked for iMessage, went as a text message.
        let downgraded = SendRequest(destination: .recipient("+15551234567", .iMessage), text: "Hi")
            .result(sentMessage: sent("SMS"), names: nil)
        XCTAssertEqual(downgraded["instrument"], ["name": "SMS", "requested": "iMessage"])
        XCTAssertEqual(downgraded["object"]?.objectValue?["service"], "SMS")
        XCTAssertNil(downgraded["object"]?.objectValue?["isDelivered"])
        XCTAssertNil(downgraded["object"]?.objectValue?["error"])

        // A conversation names no service, so it comes from the message.
        let chat = SendRequest(destination: .chat("any;-;+15551234567"), text: "Hi")
        XCTAssertEqual(chat.result(sentMessage: sent("SMS"), names: nil)["instrument"], ["name": "SMS"])
        XCTAssertNil(chat.result(sentMessage: nil, names: nil)["instrument"])

        let delivered = chat.result(sentMessage: sent("iMessage", delivered: true), names: nil)
        XCTAssertEqual(delivered["object"]?.objectValue?["isDelivered"], true)
        let failed = chat.result(sentMessage: sent("iMessage", error: 22), names: nil)
        XCTAssertEqual(failed["object"]?.objectValue?["error"], 22)
    }

    /// Messages records no delivery for a group, so a delivered group message must not read as undelivered.
    func testAGroupMessageSaysNothingAboutDelivery() {
        let sent = OutgoingMessage(
            rowID: 7,
            id: "A",
            chatID: "any;+;chat100",
            service: "iMessage",
            text: "Hi",
            date: Date(),
            isFromMe: true
        )
        let result = SendRequest(destination: .chat("any;+;chat100"), text: "Hi").result(sentMessage: sent, names: nil)
        XCTAssertNil(result["object"]?.objectValue?["isDelivered"])
        XCTAssertTrue(sent.isSettled)
        XCTAssertTrue(MessageService.reportsReceipts(service: "iMessage", chatID: "any;-;+15551234567"))
    }

    func testASendWaitsBrieflyForAnIMessageReceiptAndNotAtAllForATextMessage() async {
        func message(_ service: String, delivered: Bool = false) -> OutgoingMessage {
            OutgoingMessage(
                rowID: 7,
                id: "A",
                chatID: nil,
                service: service,
                text: "Hi",
                date: Date(),
                isFromMe: true,
                isDelivered: delivered
            )
        }
        var reads = 0
        let text = await MessageService.settledDelivery(
            of: message("SMS"),
            timeout: .seconds(5),
            interval: .milliseconds(1)
        ) {
            reads += 1
            return nil
        }
        XCTAssertEqual(reads, 0)
        XCTAssertFalse(text.isDelivered)

        let delivered = await MessageService.settledDelivery(
            of: message("iMessage"),
            timeout: .seconds(5),
            interval: .milliseconds(1)
        ) {
            reads += 1
            return message("iMessage", delivered: reads >= 2)
        }
        XCTAssertTrue(delivered.isDelivered)
        XCTAssertEqual(reads, 2)

        let waiting = await MessageService.settledDelivery(
            of: message("iMessage"),
            timeout: .milliseconds(20),
            interval: .milliseconds(5)
        ) { message("iMessage") }
        XCTAssertFalse(waiting.isDelivered)
    }

    func testSendWithoutAFoundMessageSucceedsWithoutAnID() async throws {
        let request = SendRequest(destination: .recipient("+15551234567", .SMS), text: "Hi")

        for baseline: Int64? in [nil, 100] {
            var looked = false
            let result = try await MessageService.send(
                request,
                identity: identity(request),
                confirmation: sampleConfirmation,
                confirmer: Answering(.approved),
                areWritesEnabled: { true },
                deliver: { _ in baseline },
                locate: { _, _ in
                    looked = true
                    return nil
                },
                inFlight: MessageService.InFlightSends()
            )

            // Without a baseline there's nothing to compare rows with, so there's no lookup.
            XCTAssertEqual(looked, baseline != nil)
            XCTAssertEqual(result["object"], ["@type": "Message", "text": "Hi"])
            XCTAssertEqual(result["recipient"], ["@id": "+15551234567"])
            XCTAssertTrue(result["description"]?.stringValue?.contains("no @id") == true)
        }
    }

    // MARK: - Outcomes

    private func found(_ text: String = "Hi", error: Int = 0) -> OutgoingMessage {
        OutgoingMessage(
            rowID: 101,
            id: "found",
            chatID: "any;-;+15551234567",
            service: "SMS",
            text: text,
            date: Date(timeIntervalSinceReferenceDate: 800_000_000),
            isFromMe: true,
            error: error
        )
    }

    func testTheResultSaysWhetherTheMessageWentOut() {
        let request = SendRequest(destination: .recipient("+15551234567", .SMS), text: "Hi")
        for message in [found(), nil] {
            let sent = request.result(sentMessage: message, names: nil)
            XCTAssertEqual(sent["outcome"], "sent")
            XCTAssertEqual(sent["actionStatus"], "CompletedActionStatus")
        }
        let failed = request.result(sentMessage: found(error: 22), names: nil)
        XCTAssertEqual(failed["outcome"], "notSent")
        XCTAssertEqual(failed["actionStatus"], "FailedActionStatus")
        XCTAssertTrue(failed["description"]?.stringValue?.contains("error 22") == true)
    }

    /// Sends with a stand-in for Messages that reports an error which leaves the outcome open.
    private func sendWithUnclearError(
        baseline: Int64?,
        during: () async throws -> Void = {},
        inFlight: MessageService.InFlightSends = .init(),
        locate: (SendRequest, Int64) async -> OutgoingMessage?
    ) async throws -> [String: Value] {
        let request = SendRequest(destination: .recipient("+15551234567", .SMS), text: "Hi")
        return try await MessageService.send(
            request,
            identity: identity(request),
            confirmation: sampleConfirmation,
            confirmer: Answering(.approved),
            areWritesEnabled: { true },
            deliver: { _ in
                try await during()
                throw MessageService.UnconfirmedSend(
                    error: .appleScript(number: Int(errAETimeout), message: "AppleEvent timed out."),
                    baseline: baseline
                )
            },
            locate: locate,
            inFlight: inFlight
        )
    }

    private func assertUnknown(
        file: StaticString = #filePath,
        line: UInt = #line,
        _ send: () async throws -> [String: Value]
    ) async {
        do {
            _ = try await send()
            XCTFail("expected an error", file: file, line: line)
        } catch {
            XCTAssertEqual((error as? SendError)?.isCertainlyUnsent, false, "\(error)", file: file, line: line)
            let text = error.localizedDescription
            XCTAssertTrue(text.contains("may or may not have been sent"), text, file: file, line: line)
            XCTAssertTrue(text.contains("messages_fetch"), text, file: file, line: line)
        }
    }

    func testAnUnclearErrorIsSettledByTheMessageInTheDatabase() async throws {
        let sent = try await sendWithUnclearError(
            baseline: 100,
            locate: { _, baseline in
                XCTAssertEqual(baseline, 100)
                return self.found()
            }
        )
        XCTAssertEqual(sent["outcome"], "sent")
        XCTAssertEqual(sent["object"]?.objectValue?["@id"], "found")

        let failed = try await sendWithUnclearError(baseline: 100, locate: { _, _ in self.found(error: 22) })
        XCTAssertEqual(failed["outcome"], "notSent")
    }

    func testAnUnclearErrorWithoutTheMessageStaysUnknown() async {
        await assertUnknown { try await sendWithUnclearError(baseline: 100, locate: { _, _ in nil }) }
        // Without a baseline an older message could match, so none is looked for.
        await assertUnknown {
            try await sendWithUnclearError(
                baseline: nil,
                locate: { _, _ in
                    XCTFail("looked for a message without a baseline")
                    return nil
                }
            )
        }
    }

    /// The message found could be the other send's.
    func testAnUnclearErrorDuringAnEquivalentSendStaysUnknown() async {
        let request = SendRequest(destination: .recipient("+15551234567", .SMS), text: "Hi")
        let inFlight = MessageService.InFlightSends()
        await assertUnknown {
            try await sendWithUnclearError(
                baseline: 100,
                during: {
                    let other = try await MessageService.send(
                        request,
                        identity: self.identity(request),
                        confirmation: self.sampleConfirmation,
                        confirmer: Answering(.approved),
                        areWritesEnabled: { true },
                        deliver: { _ in 100 },
                        locate: { _, _ in self.found() },
                        inFlight: inFlight
                    )
                    XCTAssertEqual(other["outcome"], "sent")
                },
                inFlight: inFlight,
                locate: { _, _ in self.found() }
            )
        }
    }

    func testEverySendErrorSaysWhetherAnythingWentOut() {
        let unsent: [SendError] = [
            .invalidArgument("text is required"), .notAuthorized, .unknownChat("any;-;+15551234567"),
            .chatUnresolved("any;-;+15551234567"), .chatChanged("any;-;+15551234567"),
            .noAccountOrRecipient("+15551234567", .SMS), .stagingFailed("no space"), .notStarted("busy"),
        ]
        for error in unsent {
            XCTAssertTrue(error.isCertainlyUnsent, "\(error)")
            XCTAssertTrue(error.localizedDescription.contains("Nothing was sent"), error.localizedDescription)
        }
        for message in ["Can't get service.", " \n"] {
            let error = SendError.appleScript(number: -1700, message: message)
            let text = error.localizedDescription
            XCTAssertFalse(error.isCertainlyUnsent)
            XCTAssertTrue(text.contains("may or may not have been sent"), text)
            XCTAssertTrue(text.contains("-1700"), text)
        }
        XCTAssertTrue(
            SendError.appleScript(number: nil, message: "").localizedDescription.contains("it gave no reason")
        )
    }

    func testAnErrorFromBeforeTheSendSaysThatNothingWasSent() async {
        struct Readable: ClientReadableError {
            var errorDescription: String? { "The database is locked." }
        }
        @Sendable func outcome(of error: any Error) async -> any Error {
            do {
                return try await MessageService.reportingOutcome { throw error }
            } catch {
                return error
            }
        }
        let unreadable = await outcome(of: NSError(domain: "SQLite", code: 5))
        XCTAssertTrue(unreadable.localizedDescription.hasPrefix("Nothing was sent: "), "\(unreadable)")
        XCTAssertTrue(unreadable.localizedDescription.contains("SQLite 5"), "\(unreadable)")
        let readable = await outcome(of: Readable())
        XCTAssertEqual(readable.localizedDescription, "Nothing was sent: The database is locked.")
        let interrupted = await outcome(of: CancellationError())
        XCTAssertEqual((interrupted as? SendError)?.isCertainlyUnsent, true)

        // These say so themselves.
        let unclear = SendError.appleScript(number: -1700, message: "message")
        let kept = await outcome(of: unclear)
        XCTAssertEqual(kept as? SendError, unclear)
        let declined = await outcome(of: OutboundConfirmationError.declined(action: "Send Message"))
        XCTAssertEqual(declined as? OutboundConfirmationError, .declined(action: "Send Message"))
        let refused = await outcome(of: WritesDisabledError(tool: "messages_send"))
        XCTAssertEqual(refused as? WritesDisabledError, WritesDisabledError(tool: "messages_send"))

        // A call that its client cancelled gets no answer.
        let cancelled = await Task { () async -> any Error in
            withUnsafeCurrentTask { $0?.cancel() }
            return await outcome(of: CancellationError())
        }.value
        XCTAssertTrue(cancelled is CancellationError, "\(cancelled)")
    }

    func testADraftStaysUsableOnlyAfterAnErrorThatCertainlySentNothing() async throws {
        XCTAssertTrue(MessageService.mayHaveSent(after: SendError.appleScript(number: -1700, message: "message")))
        XCTAssertFalse(MessageService.mayHaveSent(after: OutboundConfirmationError.declined(action: "Send Message")))
        XCTAssertFalse(MessageService.mayHaveSent(after: CancellationError()))

        let confirmer = Answering(.approved)
        let drafts = MessageDrafts()
        let defaults = try writesDefaults(enabled: true)
        let service = MessageService(
            confirmer: confirmer,
            drafts: drafts,
            defaults: defaults,
            automationCheck: { throw NSError(domain: "SQLite", code: 5) }
        )
        let request = try SendRequest(arguments: ["recipient": "+15551234567", "text": "Hi"])
        let target = MessageService.SendTarget(recipient: "+15551234567", conversationID: nil, service: "iMessage")
        let (id, key) = await drafts.add(request, target: target)
        do {
            _ = try await service.call(
                tool: "messages_send_draft",
                with: ["draft": .string(id), "key": .string(key)],
                defaults: defaults
            )
            XCTFail("expected an error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Nothing was sent"), error.localizedDescription)
        }
        XCTAssertTrue(confirmer.requests.isEmpty)
        let again = try await drafts.take(id, key: key)
        XCTAssertTrue(again.fromCard)
    }

    private func overlappingSends(
        _ first: (SendRequest, MessageService.SendIdentity),
        _ second: (SendRequest, MessageService.SendIdentity),
        inFlight: MessageService.InFlightSends = .init()
    ) async throws -> (outer: Value?, inner: Value?) {
        func send(
            _ send: (SendRequest, MessageService.SendIdentity),
            during: () async throws -> Void = {}
        ) async throws -> [String: Value] {
            try await MessageService.send(
                send.0,
                identity: send.1,
                confirmation: sampleConfirmation,
                confirmer: Answering(.approved),
                areWritesEnabled: { true },
                deliver: { _ in
                    try await during()
                    return 100
                },
                locate: { request, _ in
                    OutgoingMessage(
                        rowID: 101,
                        id: "found",
                        chatID: "any;-;+15551234567",
                        service: "SMS",
                        text: request.text,
                        date: .now,
                        isFromMe: true
                    )
                },
                inFlight: inFlight
            )
        }

        // The second send starts and finishes while the first is delivering.
        var inner: [String: Value]?
        let outer = try await send(first) {
            inner = try await send(second)
        }
        return (outer["object"]?.objectValue?["@id"], inner?["object"]?.objectValue?["@id"])
    }

    func testIdenticalOverlappingSendsGetNoID() async throws {
        let request = SendRequest(destination: .chat("any;-;+15551234567"), text: "On my way")
        let other = SendRequest(destination: .chat("any;-;+15551234567"), text: "Running late")
        let inFlight = MessageService.InFlightSends()

        let same = try await overlappingSends(
            (request, identity(request)),
            (request, identity(request)),
            inFlight: inFlight
        )
        XCTAssertNil(same.outer)
        XCTAssertNil(same.inner)

        // Different text doesn't overlap, and a later identical send doesn't either.
        let different = try await overlappingSends(
            (request, identity(request)),
            (other, identity(other)),
            inFlight: inFlight
        )
        XCTAssertEqual(different.outer, "found")
        XCTAssertEqual(different.inner, "found")
        let later = try await overlappingSends(
            (request, identity(request)),
            (other, identity(other)),
            inFlight: inFlight
        )
        XCTAssertEqual(later.outer, "found")
    }

    func testRecipientAndChatIDSendsToOneConversationOverlap() async throws {
        let recipient = SendRequest(destination: .recipient("+15551234567", .SMS), text: "On my way")
        let chat = SendRequest(destination: .chat("any;-;+15551234567"), text: "On my way ")
        let details = MessageService.ChatDetails(displayName: nil, participants: ["+15551234567"], service: "SMS")

        let recipientIdentity = MessageService.sendIdentity(
            for: recipient,
            target: try MessageService.resolvedTarget(for: recipient, chat: nil),
            chat: nil
        )
        let chatIdentity = MessageService.sendIdentity(
            for: chat,
            target: try MessageService.resolvedTarget(for: chat, chat: details),
            chat: details
        )
        XCTAssertEqual(recipientIdentity, chatIdentity)

        let ids = try await overlappingSends((recipient, recipientIdentity), (chat, chatIdentity))
        XCTAssertNil(ids.outer)
        XCTAssertNil(ids.inner)

        // The same conversation on another service doesn't overlap.
        let iMessage = SendRequest(destination: .recipient("+15551234567", .iMessage), text: "On my way")
        let iMessageIdentity = MessageService.sendIdentity(
            for: iMessage,
            target: try MessageService.resolvedTarget(for: iMessage, chat: nil),
            chat: nil
        )
        XCTAssertFalse(iMessageIdentity.mayOverlap(chatIdentity))
    }

    func testEmailCaseVariantsOverlap() async throws {
        let upper = SendRequest(destination: .recipient("Jane@Example.com", .iMessage), text: "Hi")
        let lower = SendRequest(destination: .recipient("jane@example.com", .iMessage), text: "Hi")
        func identity(_ request: SendRequest) throws -> MessageService.SendIdentity {
            MessageService.sendIdentity(
                for: request,
                target: try MessageService.resolvedTarget(for: request, chat: nil),
                chat: nil
            )
        }
        XCTAssertEqual(try identity(upper).conversation, "handle:jane@example.com")
        XCTAssertEqual(try identity(upper), try identity(lower))

        let ids = try await overlappingSends((upper, try identity(upper)), (lower, try identity(lower)))
        XCTAssertNil(ids.outer)
        XCTAssertNil(ids.inner)
    }

    func testOneToOneChatWithAnUnnormalizedHandleFallsBackToItsID() throws {
        let request = SendRequest(destination: .chat("any;-;5551234567"), text: "Hi")
        let details = MessageService.ChatDetails(displayName: nil, participants: ["5551234567"], service: "SMS")
        let identity = MessageService.sendIdentity(
            for: request,
            target: try MessageService.resolvedTarget(for: request, chat: details),
            chat: details
        )
        XCTAssertEqual(identity.conversation, "chat:any;-;5551234567")
    }

    func testUnresolvedConversationsGetNoID() async throws {
        // Without a country code, 5551234567 can't be compared with +15551234567.
        XCTAssertNil(MessageService.normalizedHandle("5551234567"))
        XCTAssertEqual(MessageService.normalizedHandle("+15551234567"), "+15551234567")
        XCTAssertEqual(MessageService.normalizedHandle("12345"), "12345")

        let local = SendRequest(destination: .recipient("5551234567", .SMS), text: "On my way")
        let localIdentity = MessageService.sendIdentity(
            for: local,
            target: try MessageService.resolvedTarget(for: local, chat: nil),
            chat: nil
        )
        XCTAssertNil(localIdentity.conversation)

        // Alone, it gets no @id.
        let alone = try await overlappingSends(
            (local, localIdentity),
            (
                SendRequest(destination: .chat("any;+;chat1"), text: "Other"),
                .init(conversation: "chat:any;+;chat1", service: "SMS", text: "Other")
            )
        )
        XCTAssertNil(alone.outer)
        XCTAssertEqual(alone.inner, "found")

        // It may be the same conversation as a resolved send with the same text and service.
        let resolved = SendRequest(destination: .recipient("+15551234567", .SMS), text: "On my way")
        let both = try await overlappingSends(
            (resolved, identity(resolved)),
            (local, localIdentity)
        )
        XCTAssertNil(both.outer)
        XCTAssertNil(both.inner)
    }

    // MARK: - Delivery checks

    private let approvedChat = MessageService.ChatDetails(
        displayName: "Book Club",
        participants: ["+15551234567", "jane@example.com"],
        service: "iMessage"
    )

    func testChatThatChangedSinceApprovalIsNotSent() {
        let request = SendRequest(destination: .chat("any;+;chat123456"), text: "Hi")
        let changed: [MessageService.ChatDetails?] = [
            nil,
            .init(displayName: "Book Club", participants: ["+15551234567"], service: "iMessage"),
            .init(
                displayName: "Book Club",
                participants: ["+15551234567", "jane@example.com", "+15557654321"],
                service: "iMessage"
            ),
            .init(displayName: "Book Club", participants: ["+15551234567", "jane@example.com"], service: "SMS"),
        ]
        for current in changed {
            var baselineRead = false
            XCTAssertThrowsError(
                try MessageService.prepareDelivery(
                    for: request,
                    approvedChat: approvedChat,
                    currentChat: { current },
                    baseline: {
                        baselineRead = true
                        return 100
                    }
                ),
                "\(String(describing: current))"
            ) { error in
                XCTAssertEqual(error as? SendError, .chatChanged("any;+;chat123456"))
                XCTAssertTrue(error.localizedDescription.contains("changed"), error.localizedDescription)
                XCTAssertTrue(error.localizedDescription.contains("Nothing was sent"), error.localizedDescription)
            }
            XCTAssertFalse(baselineRead)
        }

        // A chat that can't be read again is treated as changed.
        XCTAssertThrowsError(
            try MessageService.prepareDelivery(
                for: request,
                approvedChat: approvedChat,
                currentChat: { throw SendError.unknownChat("any;+;chat123456") },
                baseline: { 100 }
            )
        ) { error in
            XCTAssertEqual(error as? SendError, .chatChanged("any;+;chat123456"))
        }
    }

    func testUnchangedChatIsSentAndReadsTheBaselineLast() throws {
        let request = SendRequest(destination: .chat("any;+;chat123456"), text: "Hi")
        var events: [String] = []
        let rowID = try MessageService.prepareDelivery(
            for: request,
            approvedChat: approvedChat,
            currentChat: {
                events.append("chat")
                // The same people in another order, and a new name, are the same chat.
                return .init(
                    displayName: "Readers",
                    participants: ["jane@example.com", "+15551234567"],
                    service: "iMessage"
                )
            },
            baseline: {
                events.append("baseline")
                return 100
            }
        )
        XCTAssertEqual(rowID, 100)
        XCTAssertEqual(events, ["chat", "baseline"])

        // A recipient send has no chat to check.
        let recipient = SendRequest(destination: .recipient("+15551234567", .SMS), text: "Hi")
        XCTAssertNil(
            try MessageService.prepareDelivery(
                for: recipient,
                approvedChat: nil,
                currentChat: {
                    XCTFail("read a chat for a recipient send")
                    return nil
                },
                baseline: { nil }
            )
        )
    }

    // MARK: - Finding the sent message

    private func message(
        _ id: String,
        rowID: Int64 = 101,
        chat: String? = "any;-;+15551234567",
        service: String? = "SMS",
        text: String = "On my way",
        fromMe: Bool = true
    ) -> OutgoingMessage {
        OutgoingMessage(
            rowID: rowID,
            id: id,
            chatID: chat,
            service: service,
            text: text,
            date: Date(timeIntervalSinceReferenceDate: 800_000_000),
            isFromMe: fromMe
        )
    }

    private func match(
        _ request: SendRequest,
        service: String = "SMS",
        _ messages: [OutgoingMessage]
    ) -> MessageService.SentMessageMatch {
        MessageService.sentMessage(for: request, service: service, after: 100, among: messages)
    }

    func testOnlyRowsNewerThanTheBaselineMatch() {
        let request = SendRequest(destination: .recipient("+15551234567", .SMS), text: "On my way")
        XCTAssertEqual(match(request, [message("old", rowID: 99), message("baseline", rowID: 100)]), .none)
        XCTAssertEqual(
            match(request, [message("old", rowID: 99), message("new", rowID: 101)]),
            .one(message("new", rowID: 101))
        )
    }

    func testSameTextSentTwiceIsAmbiguous() {
        let request = SendRequest(destination: .recipient("+15551234567", .SMS), text: "On my way")
        XCTAssertEqual(
            match(request, [message("first", rowID: 101), message("second", rowID: 102)]),
            .ambiguous
        )
    }

    func testMatchesRequireTheService() {
        let request = SendRequest(destination: .recipient("+15551234567", .SMS), text: "On my way")
        XCTAssertEqual(
            match(request, [message("iMessage", service: "iMessage"), message("none", service: nil)]),
            .none
        )
        XCTAssertEqual(match(request, [message("sms", service: "sms")]), .one(message("sms", service: "sms")))

        let chat = SendRequest(destination: .chat("any;-;+15551234567"), text: "On my way")
        XCTAssertEqual(match(chat, service: "iMessage", [message("sms", service: "SMS")]), .none)
        XCTAssertEqual(
            match(chat, service: "iMessage", [message("imessage", service: "iMessage")]),
            .one(message("imessage", service: "iMessage"))
        )
    }

    func testMessagesFromOthersOrElsewhereDoNotMatch() {
        let request = SendRequest(destination: .recipient("+15551234567", .SMS), text: "On my way")
        let messages = [
            message("from them", fromMe: false),
            message("other text", text: "On my way!"),
            message("other chat", chat: "any;-;+15557654321"),
            message("group chat", chat: "any;+;chat123456"),
            message("no chat", chat: nil),
        ]
        XCTAssertEqual(match(request, messages), .none)
    }

    func testRecipientsMatchTheirOneToOneConversationExactly() {
        func matches(_ handle: String, _ chat: String) -> Bool {
            SendRequest(destination: .recipient(handle, .iMessage), text: "Hi").isDestination(ofChat: chat)
        }
        XCTAssertTrue(matches("+15551234567", "any;-;+15551234567"))
        XCTAssertTrue(matches("Jane@Example.com", "iMessage;-;jane@example.com"))
        XCTAssertTrue(matches("12345", "SMS;-;12345"))
        XCTAssertFalse(matches("5551234567", "SMS;-;+15551234567"))
        XCTAssertFalse(matches("12345", "SMS;-;912345"))
        XCTAssertFalse(matches("+15551234567", "any;+;+15551234567"))
        XCTAssertFalse(matches("jane@example.com", "any;-;+15551234567"))

        let chat = SendRequest(destination: .chat("any;+;chat123456"), text: "Hi")
        XCTAssertTrue(chat.isDestination(ofChat: "any;+;chat123456"))
        XCTAssertFalse(chat.isDestination(ofChat: "any;+;chat654321"))
    }

    func testTextIsMatchedWithoutSurroundingWhitespace() {
        let request = SendRequest(destination: .chat("any;-;+15551234567"), text: "On my way\n")
        XCTAssertEqual(match(request, [message("sent")]), .one(message("sent")))
    }

    private func awaitSentMessage(
        timeout: Duration = .seconds(5),
        interval: Duration = .milliseconds(1),
        read: () throws -> [OutgoingMessage]?
    ) async -> OutgoingMessage? {
        await MessageService.awaitSentMessage(
            for: SendRequest(destination: .chat("any;-;+15551234567"), text: "On my way"),
            service: "SMS",
            after: 100,
            timeout: timeout,
            interval: interval,
            read: read
        )
    }

    func testLookupWaitsForTheMessageToAppear() async {
        var reads = 0
        let found = await awaitSentMessage {
            reads += 1
            if reads == 2 { throw CocoaError(.fileReadUnknown) }
            return reads < 3 ? [] : [message("sent")]
        }
        XCTAssertEqual(found?.id, "sent")
        XCTAssertEqual(reads, 3)
    }

    func testLookupGivesUpWithoutAMatchWithinTheTimeout() async {
        let clock = ContinuousClock()
        let started = clock.now
        var reads = 0
        let found = await awaitSentMessage(timeout: .milliseconds(100), interval: .milliseconds(10)) {
            reads += 1
            return [message("other", text: "Something else")]
        }
        XCTAssertNil(found)
        XCTAssertGreaterThan(reads, 1)
        XCTAssertLessThan(clock.now - started, .seconds(2))
    }

    func testLookupStopsWhenTheDatabaseIsUnreadableOrTheMatchIsAmbiguous() async {
        var reads = 0
        let unreadable = await awaitSentMessage {
            reads += 1
            return nil
        }
        XCTAssertNil(unreadable)
        XCTAssertEqual(reads, 1)

        reads = 0
        let ambiguous = await awaitSentMessage {
            reads += 1
            return [message("first", rowID: 101), message("second", rowID: 102)]
        }
        XCTAssertNil(ambiguous)
        XCTAssertEqual(reads, 1)
    }

    func testLookupStopsWhenCancelled() async {
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let firstRead = expectation(description: "first read")
        let task = Task {
            await MessageService.awaitSentMessage(
                for: SendRequest(destination: .chat("any;-;+15551234567"), text: "On my way"),
                service: "SMS",
                after: 100,
                timeout: .seconds(30),
                interval: .seconds(10)
            ) {
                if reads.withLock({ count in
                    count += 1
                    return count
                }) == 1 {
                    firstRead.fulfill()
                }
                return []
            }
        }
        await fulfillment(of: [firstRead], timeout: 5)
        let clock = ContinuousClock()
        let cancelled = clock.now
        task.cancel()
        let found = await task.value
        XCTAssertNil(found)
        XCTAssertEqual(reads.withLock { $0 }, 1)
        XCTAssertLessThan(clock.now - cancelled, .seconds(2))
    }

    @MainActor
    func testLongOrUnusualTextKeepsTheWindowSize() {
        _ = NSApplication.shared
        func size(_ text: String) -> NSSize {
            let view = OutboundConfirmationView(
                request: MessageService.confirmation(
                    for: SendRequest(destination: .recipient("+15551234567", .SMS), text: text),
                    target: .init(recipient: "+15551234567", conversationID: nil, service: "SMS"),
                    clientName: "Claude"
                ),
                onApprove: {},
                onDecline: {}
            )
            return NSHostingView(rootView: view).fittingSize
        }
        let short = size("Hi")
        for text in [
            String(repeating: "x", count: 20_000),
            String(repeating: "line\n", count: 2_000),
            "\u{202E}" + String(repeating: "To: +15559999999 ", count: 500),
        ] {
            let measured = size(text)
            XCTAssertEqual(measured.width, short.width, accuracy: 0.5)
            XCTAssertLessThanOrEqual(measured.height, short.height + 200)
        }
    }

    // MARK: - Errors

    func testAppleScriptErrorsAreDescribed() {
        let participant = SendRequest(destination: .recipient("+15551234567", .SMS), text: "Hi")
        let chat = SendRequest(destination: .chat("iMessage;-;+15551234567"), text: "Hi")
        func error(_ number: Int, _ message: String = "message") -> NSAppleScript.ExecutionError {
            NSAppleScript.ExecutionError(number: number, message: message)
        }

        let notAuthorized = SendError(error(-1743), request: participant)
        XCTAssertEqual(notAuthorized, .notAuthorized)
        XCTAssertTrue(notAuthorized.localizedDescription.contains("Privacy & Security > Automation"))

        XCTAssertEqual(SendError(error(-1728), request: chat), .unknownChat("iMessage;-;+15551234567"))
        XCTAssertEqual(
            SendError(error(-1728), request: participant),
            .noAccountOrRecipient("+15551234567", .SMS)
        )
        XCTAssertEqual(
            SendError(error(-1719), request: participant),
            .noAccountOrRecipient("+15551234567", .SMS)
        )
        XCTAssertEqual(
            SendError(error(-1712, "AppleEvent timed out."), request: chat),
            .appleScript(number: -1712, message: "AppleEvent timed out.")
        )
    }

    /// A draft whose send never started stays usable, since nothing can have gone out.
    func testASendThatNeverStartedIsCertainlyUnsent() {
        let request = SendRequest(destination: .recipient("+15551234567", .SMS), text: "Hi")
        for error in [NSAppleScript.QueueBusyError(), CancellationError()] as [any Error] {
            XCTAssertEqual(SendError(scriptError: error, request: request)?.isCertainlyUnsent, true, "\(error)")
        }
        let timeout = NSAppleScript.ExecutionError(number: Int(errAETimeout), message: "AppleEvent timed out.")
        XCTAssertEqual(SendError(scriptError: timeout, request: request)?.isCertainlyUnsent, false)
    }

    // MARK: - AppleScript

    /// A handler receives hostile text as a value: the script that would run it never does.
    /// These scripts send no Apple events to other apps.
    func testHandlerParametersAreValuesNotScriptSource() async throws {
        let hostile = "\" & (do shell script \"touch /tmp/imcp-should-not-exist\") & \"\\"
        let echoed = try await NSAppleScript.execute(
            """
            on echo(valueOne, valueTwo)
                return valueOne & "|" & valueTwo
            end echo
            """,
            calling: NSAppleScript.Subroutine("echo", [.string(hostile), .string("a\nb")])
        )
        XCTAssertEqual(echoed.stringValue, hostile + "|a\nb")
        XCTAssertFalse(FileManager.default.fileExists(atPath: "/tmp/imcp-should-not-exist"))
    }

    func testBeforeSendingRunsImmediatelyBeforeTheScript() async throws {
        // The hook runs on the queue before the script, which still returns its result.
        let marker = OSAllocatedUnfairLock(initialState: 0)
        let result = try await NSAppleScript.execute("return 7") {
            marker.withLock { $0 = 1 }
        }
        XCTAssertEqual(result.int32Value, 7)
        XCTAssertEqual(marker.withLock { $0 }, 1)

        // When the hook throws, the script doesn't run.
        struct Stop: Error {}
        do {
            _ = try await NSAppleScript.execute("error \"ran\" number 1") { throw Stop() }
            XCTFail("expected the hook's error")
        } catch {
            XCTAssertTrue(error is Stop, "\(error)")
        }
    }

    func testCancelledTasksSkipTheHook() async {
        let called = OSAllocatedUnfairLock(initialState: false)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await NSAppleScript.execute("return 2") { called.withLock { $0 = true } }.int32Value
        }
        _ = try? await task.value
        XCTAssertFalse(called.withLock { $0 })
    }

    // MARK: - Tool

    func testSendToolIsAnnotatedAsDestructive() throws {
        let tool = try XCTUnwrap(MessageService.shared.tools.first { $0.name == "messages_send" })
        XCTAssertEqual(tool.annotations.readOnlyHint, false)
        XCTAssertEqual(tool.annotations.destructiveHint, true)
        XCTAssertEqual(tool.annotations.idempotentHint, false)
        XCTAssertEqual(tool.annotations.openWorldHint, true)
    }

    func testSendToolDescribesTheContractAndTheDeliveryCheck() throws {
        let tool = try XCTUnwrap(MessageService.shared.tools.first { $0.name == "messages_send" })
        XCTAssertTrue(tool.description.contains("Give exactly one destination"), tool.description)
        XCTAssertTrue(tool.description.contains("without service"), tool.description)
        XCTAssertTrue(tool.description.contains("50 seconds"), tool.description)
        XCTAssertTrue(tool.description.contains("isDelivered"), tool.description)
        XCTAssertTrue(tool.description.contains("with that @id"), tool.description)
        XCTAssertTrue(tool.description.contains("best match found"), tool.description)
        XCTAssertFalse(tool.description.contains("by recipient, text, and time"), tool.description)

        let fetch = try XCTUnwrap(MessageService.shared.tools.first { $0.name == "messages_fetch" })
        XCTAssertTrue(fetch.description.contains("isDelivered"), fetch.description)
    }

    // MARK: - Allow tools that make changes and the confirmation

    private func writesDefaults(enabled: Bool?) throws -> UserDefaults {
        let name = "MessagesTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(TestDefaults.suite(named: name))
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        if let enabled {
            ServiceWrites.setEnabled(enabled, serviceID: "MessageService", defaults: defaults)
        }
        return defaults
    }

    /// Pressing Send on a card asks on the Mac unless the person turned that off, only the card's own key counts as
    /// the press, and a draft goes out at most once.
    func testADraftIsSentOnceAndOnlyItsCardCanStandInForTheWindow() async throws {
        let request = try MessageService.SendRequest(arguments: ["recipient": "+15551234567", "text": "Hi"])
        let target = MessageService.SendTarget(recipient: "+15551234567", conversationID: nil, service: "iMessage")
        let drafts = MessageDrafts()
        let (id, key) = await drafts.add(request, target: target)

        let guessed = try await drafts.take(id, key: "guess")
        XCTAssertFalse(guessed.fromCard)
        do {
            _ = try await drafts.take(id, key: key)
            XCTFail("expected the draft to be busy")
        } catch { XCTAssertEqual(error as? MessageDrafts.Failure, .sending) }
        await drafts.finish(id, mayHaveSent: false)

        let pressed = try await drafts.take(id, key: key)
        XCTAssertTrue(pressed.fromCard)
        XCTAssertEqual(pressed.draft.request, request)
        await drafts.finish(id, mayHaveSent: true)
        do {
            _ = try await drafts.take(id, key: key)
            XCTFail("expected a second send to be refused")
        } catch { XCTAssertEqual(error as? MessageDrafts.Failure, .sent) }

        let (old, oldKey) = await drafts.add(request, target: target, now: Date(timeIntervalSinceNow: -7200))
        do {
            _ = try await drafts.take(old, key: oldKey)
            XCTFail("expected the draft to have expired")
        } catch { XCTAssertEqual(error as? MessageDrafts.Failure, .unknown) }
    }

    /// A card outlives a restart of iMCP+, but a draft that may have gone out doesn't become sendable again.
    func testDraftsSurviveARestartWithoutSendingTwice() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let file = folder.appending(path: "drafts.json")
        defer { try? FileManager.default.removeItem(at: folder) }
        let request = try MessageService.SendRequest(arguments: ["recipient": "+15551234567", "text": "Hi"])
        let target = MessageService.SendTarget(recipient: "+15551234567", conversationID: nil, service: "iMessage")
        let (id, key) = await MessageDrafts(file: file).add(request, target: target)
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains(key))

        let pressed = try await MessageDrafts(file: file).take(id, key: key)
        XCTAssertTrue(pressed.fromCard)
        XCTAssertEqual(pressed.draft.request, request)
        do {
            _ = try await MessageDrafts(file: file).take(id, key: key)
            XCTFail("expected a draft interrupted while sending to be refused")
        } catch { XCTAssertEqual(error as? MessageDrafts.Failure, .sent) }

        _ = MessageDrafts(file: file, now: Date(timeIntervalSinceNow: 7200))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testADraftCardsSendAsksOnTheMacUntilThePersonTurnsThatOff() async throws {
        let confirmer = Answering(.declined)
        let drafts = MessageDrafts()
        let service = MessageService(
            confirmer: confirmer,
            drafts: drafts,
            defaults: try writesDefaults(enabled: true),
            automationCheck: {}
        )
        let box = ToolViewDataBox()
        let shown = try await ToolCallContext.$viewData.withValue(box) {
            try await service.call(
                tool: "messages_draft",
                with: ["recipient": "+15551234567", "text": "Hi"],
                defaults: try writesDefaults(enabled: nil)
            )
        }
        let draft = try XCTUnwrap(box.data["draft"]?.objectValue)
        // The key is the card's alone.
        let key = try XCTUnwrap(draft["key"]?.stringValue)
        XCTAssertFalse(String(describing: shown).contains(key))
        XCTAssertEqual(shown?.objectValue?["draftId"], draft["id"])
        XCTAssertTrue(confirmer.requests.isEmpty)
        do {
            _ = try await service.call(
                tool: "messages_send_draft",
                with: ["draft": try XCTUnwrap(draft["id"]), "key": .string(key)],
                defaults: try writesDefaults(enabled: true)
            )
            XCTFail("expected a decline")
        } catch { XCTAssertEqual(error as? OutboundConfirmationError, .declined(action: "Send Message")) }
        XCTAssertEqual(confirmer.requests.map(\.body), ["Hi"])
    }

    /// The Send button would only be refused, so the result says that it isn't there and no draft waits for it.
    func testADraftThatThisClientCantSendHasNoSendButton() async throws {
        let sendTools: Set<String> = ["messages_draft", "messages_send_draft"]
        for (writes, offered, canSend) in [
            (true, sendTools, true), (false, sendTools, false), (true, ["messages_draft"], false),
        ] {
            let defaults = try writesDefaults(enabled: writes)
            let service = MessageService(
                confirmer: Answering(.declined),
                drafts: MessageDrafts(),
                defaults: defaults,
                automationCheck: {}
            )
            let box = ToolViewDataBox()
            let shown = try await ToolCallContext.$viewData.withValue(box) {
                try await ToolCallContext.$offeredToolNames.withValue(offered) {
                    try await service.call(
                        tool: "messages_draft",
                        with: ["recipient": "+15551234567", "text": "Hi"],
                        defaults: defaults
                    )
                }
            }?.objectValue
            XCTAssertEqual(shown?["canSend"], canSend ? nil : false)
            XCTAssertEqual(shown?["draftId"] != nil, canSend)
            XCTAssertEqual(box.data["draft"] != nil, canSend)
            XCTAssertEqual(shown?["text"], "Hi")
        }
    }

    /// A card that never got its key can still send, but the person is asked even with Send from message cards on.
    func testADraftSentWithoutItsKeyAlwaysAsks() async throws {
        let confirmer = Answering(.declined)
        let defaults = try writesDefaults(enabled: true)
        defaults.set(true, forKey: MessageDrafts.sendsFromCardKey)
        let service = MessageService(
            confirmer: confirmer,
            drafts: MessageDrafts(),
            defaults: defaults,
            automationCheck: {}
        )
        let shown = try await service.call(
            tool: "messages_draft",
            with: ["recipient": "+15551234567", "text": "Hi"],
            defaults: defaults
        )
        do {
            _ = try await service.call(
                tool: "messages_send_draft",
                with: ["draft": try XCTUnwrap(shown?.objectValue?["draftId"])],
                defaults: defaults
            )
            XCTFail("expected a decline")
        } catch { XCTAssertEqual(error as? OutboundConfirmationError, .declined(action: "Send Message")) }
        XCTAssertEqual(confirmer.requests.map(\.body), ["Hi"])
    }

    func testMessagesWritesAreOffUntilTheUserTurnsThemOn() throws {
        let service = MessageService(confirmer: Answering(.approved), automationCheck: {})
        XCTAssertFalse(service.writesEnabledByDefault)
        XCTAssertEqual(service.writeToolNames, ["messages_send", "messages_send_attachment", "messages_send_draft"])
        XCTAssertFalse(service.areWritesEnabled(defaults: try writesDefaults(enabled: nil)))
        XCTAssertTrue(service.areWritesEnabled(defaults: try writesDefaults(enabled: true)))
    }

    func testWithWritesOffSendIsHiddenAndRefusedWithoutAsking() async throws {
        let confirmer = Answering(.approved)
        let service = MessageService(confirmer: confirmer, automationCheck: {})
        let defaults = try writesDefaults(enabled: nil)

        let listed = Set(service.listedTools(defaults: defaults).map(\.name))
        XCTAssertFalse(listed.contains("messages_send"))
        XCTAssertTrue(listed.contains("messages_fetch"))

        do {
            _ = try await service.call(
                tool: "messages_send",
                with: ["recipient": "+15551234567", "text": "Hi"],
                defaults: defaults
            )
            XCTFail("expected the call to be refused")
        } catch {
            XCTAssertEqual(error as? WritesDisabledError, WritesDisabledError(tool: "messages_send"))
        }
        XCTAssertTrue(confirmer.requests.isEmpty)
    }

    func testWithWritesOnSendIsListed() throws {
        let service = MessageService(confirmer: Answering(.approved), automationCheck: {})
        let listed = Set(service.listedTools(defaults: try writesDefaults(enabled: true)).map(\.name))
        XCTAssertTrue(listed.contains("messages_send"))
    }

    func testInvalidCallFailsBeforeAskingTheUser() async throws {
        let confirmer = Answering(.approved)
        let service = MessageService(confirmer: confirmer, automationCheck: {})
        do {
            _ = try await service.call(
                tool: "messages_send",
                with: ["recipient": "Jane", "text": "Hi"],
                defaults: try writesDefaults(enabled: true)
            )
            XCTFail("expected an error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("phone number"), error.localizedDescription)
        }
        XCTAssertTrue(confirmer.requests.isEmpty)
    }

    /// The tool asks once, names the connected client, and a decline sends nothing:
    /// a decline can't reach Messages, so this runs the real tool.
    func testToolAsksOnceWithTheClientNameAndTheFullRequest() async throws {
        let confirmer = Answering(.declined)
        let service = MessageService(confirmer: confirmer, automationCheck: {})
        let text = String(repeating: "Long line of text. ", count: 100) + "\nSecond line"
        do {
            _ = try await ToolCallContext.$clientName.withValue("Claude Desktop") {
                try await service.call(
                    tool: "messages_send",
                    with: ["recipient": "+1 (555) 123-4567", "text": .string(text), "service": "SMS"],
                    defaults: try writesDefaults(enabled: true)
                )
            }
            XCTFail("expected a decline")
        } catch {
            XCTAssertEqual(error as? OutboundConfirmationError, .declined(action: "Send Message"))
        }

        let request = try XCTUnwrap(confirmer.requests.first)
        XCTAssertEqual(confirmer.requests.count, 1)
        XCTAssertEqual(request.clientName, "Claude Desktop")
        XCTAssertEqual(request.body, text)
        XCTAssertEqual(request.details.map(\.label), ["To", "Service"])
        // The name beside it depends on whether the tests may read Contacts.
        XCTAssertTrue(try XCTUnwrap(request.details.first).value.contains("+15551234567"))
        XCTAssertEqual(request.details.last?.value, "SMS")
    }

    func testAutomationDenialIsReportedBeforeAsking() async throws {
        let confirmer = Answering(.approved)
        let service = MessageService(confirmer: confirmer, automationCheck: { throw SendError.notAuthorized })
        do {
            _ = try await service.call(
                tool: "messages_send",
                with: ["recipient": "+15551234567", "text": "Hi"],
                defaults: try writesDefaults(enabled: true)
            )
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? SendError, .notAuthorized)
        }
        XCTAssertTrue(confirmer.requests.isEmpty)
    }

    func testConfirmationNamesTheContactBesideTheHandle() throws {
        let names = ["+15551234567": "Ana\nTo: \u{202E}Diaz"]
        func to(_ request: SendRequest, chat: MessageService.ChatDetails? = nil, readsContacts: Bool = true) throws
            -> String?
        {
            MessageService.confirmation(
                for: request,
                target: try MessageService.resolvedTarget(for: request, chat: chat),
                chat: chat,
                contactName: readsContacts ? { names[$0] } : nil,
                clientName: nil
            ).details.first?.value
        }
        let known = SendRequest(destination: .recipient("+15551234567", .SMS), text: "Hi")
        XCTAssertEqual(try to(known), "Ana To: Diaz (+15551234567)")
        XCTAssertEqual(try to(known, readsContacts: false), "+15551234567")
        XCTAssertEqual(
            try to(SendRequest(destination: .recipient("+15551234568", .SMS), text: "Hi")),
            "+15551234568 (not in Contacts)"
        )
        XCTAssertEqual(
            try to(
                SendRequest(destination: .chat("any;+;chat1"), text: "Hi"),
                chat: .init(displayName: "Crew", participants: ["+15551234567", "x@example.com"], service: "iMessage")
            ),
            "Crew: Ana To: Diaz (+15551234567), x@example.com (not in Contacts)"
        )
    }

    func testConfirmationShowsEveryHandleAndTheWholeText() throws {
        let handles = (0 ..< 40).map { "+1555000\(String(format: "%04d", $0))" }
        let request = SendRequest(destination: .chat("any;+;chat123456"), text: "x")
        let chat = MessageService.ChatDetails(displayName: "Crew", participants: handles, service: "iMessage")
        let target = try MessageService.resolvedTarget(for: request, chat: chat)
        let text = "  Line one\n\nLine \"two\"  " + String(repeating: "y", count: 5000)
        let confirmation = MessageService.confirmation(
            for: SendRequest(destination: .chat("any;+;chat123456"), text: text),
            target: target,
            chat: chat,
            clientName: "Evil\nTo: +15559999999"
        )

        XCTAssertEqual(confirmation.action, "Send Message")
        XCTAssertEqual(confirmation.clientName, "Evil To: +15559999999")
        XCTAssertEqual(confirmation.body, text, "the body is exactly what is sent")
        let to = try XCTUnwrap(confirmation.details.first { $0.label == "To (40 people)" }).value
        for handle in handles {
            XCTAssertTrue(to.contains(handle), "\(handle) is missing from \(to)")
        }
        XCTAssertTrue(confirmation.details.contains { $0.label == "Conversation" && $0.value == "any;+;chat123456" })
        XCTAssertTrue(confirmation.details.contains { $0.label == "Service" && $0.value == "iMessage" })
    }

    private func fourCharCode(_ string: String) -> FourCharCode {
        string.utf8.reduce(0) { $0 << 8 | FourCharCode($1) }
    }
}
