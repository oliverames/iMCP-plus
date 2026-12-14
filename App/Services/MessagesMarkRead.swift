import AppKit
import MCP

extension MessageService {
    /// Messages offers no scripting or framework call that marks a conversation read, so this
    /// opens the conversation in Messages, which reads it, and checks the database.
    var markReadTool: Tool {
        Tool(
            name: "messages_mark_read",
            description:
                """
                Mark a conversation (one-to-one or group) as read, such as after replying. \
                iMCP opens the conversation in Messages on the Mac without bringing it to the front, then checks \
                the Messages database. It reports a failure if messages stay unread.
                """,
            inputSchema: .object(
                properties: [
                    "chatId": .string(description: "Conversation @id from messages_chats or messages_fetch")
                ],
                required: ["chatId"],
                additionalProperties: false
            ),
            annotations: .init(
                title: "Mark Conversation Read",
                readOnlyHint: false,
                destructiveHint: false,
                idempotentHint: true,
                openWorldHint: false
            )
        ) { arguments in
            guard let chatID = arguments["chatId"]?.stringValue, !chatID.isEmpty else {
                throw SendError.invalidArgument("chatId is required")
            }
            try await self.activate(offeringUpgrade: false)
            return try await Self.markRead(
                chatID,
                unread: { try self.withStore { try $0.unread(inChat: chatID) } },
                open: { url in
                    // The person is using the Mac, so Messages must not come to the front.
                    let configuration = NSWorkspace.OpenConfiguration()
                    configuration.activates = false
                    return (try? await NSWorkspace.shared.open(url, configuration: configuration)) != nil
                }
            )
        }
    }

    static func markRead(
        _ chatID: String,
        unread: () throws -> (count: Int, newestID: String?),
        timeout: Duration = .seconds(5),
        open: (URL) async -> Bool
    ) async throws -> Value {
        var state = try unread()
        let before = state.count
        if before > 0, let newest = state.newestID,
            let id = newest.addingPercentEncoding(withAllowedCharacters: .alphanumerics),
            let url = URL(string: "imessage://open?message-guid=\(id)"),
            await open(url)
        {
            let deadline = ContinuousClock.now.advanced(by: timeout)
            while state.count > 0, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(250))
                state = try unread()
            }
        }
        var result: [String: Value] = [
            "@context": "https://schema.org",
            "@type": "ReadAction",
            "actionStatus": .string(state.count == 0 ? "CompletedActionStatus" : "FailedActionStatus"),
            "object": ["@type": "Conversation", "@id": .string(chatID)],
            "unreadBefore": .int(before),
            "unreadCount": .int(state.count),
        ]
        if state.count > 0 {
            result["description"] =
                "The conversation still has unread messages. Messages may not mark them read while it's in the background, or its window is closed."
        }
        return .object(result)
    }
}
