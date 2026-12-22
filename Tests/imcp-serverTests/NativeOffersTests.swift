import MCP
import XCTest

final class NativeOffersTests: XCTestCase {
    // MARK: - NotesOffers

    func testNotesPromptsAndNeeds() {
        let names = Set(NotesOffers.prompts.map(\.prompt.name))
        XCTAssertEqual(names, ["triage-recent", "summarize-note", "compose-note"])
        XCTAssertEqual(NotesOffers.promptNeeds("triage-recent"), ["notes_recent_changes", "notes_read"])
        XCTAssertEqual(NotesOffers.promptNeeds("summarize-note"), ["notes_read"])
        XCTAssertEqual(NotesOffers.promptNeeds("compose-note"), ["notes_create_markdown"])
        XCTAssertNil(NotesOffers.promptNeeds("unknown-prompt"))

        func triageText(_ limit: String) -> String {
            let result = NotesOffers.promptResult(name: "triage-recent", arguments: ["limit": limit])
            return result.map { "\($0.messages)" } ?? ""
        }
        XCTAssertTrue(triageText("10").contains("only the 10 most recently changed"))
        XCTAssertFalse(triageText("many").contains("most recently changed"))

        let triage = NotesOffers.promptResult(name: "triage-recent", arguments: ["days": "14", "folder": "Work"])
        XCTAssertNotNil(triage)
        XCTAssertEqual(triage?.messages.count, 1)

        let summarize = NotesOffers.promptResult(name: "summarize-note", arguments: ["note": "abc-123"])
        XCTAssertNotNil(summarize)

        let compose = NotesOffers.promptResult(
            name: "compose-note",
            arguments: ["topic": "Release Plan", "folder": "Projects", "account": "iCloud", "tags": "#work"]
        )
        XCTAssertNotNil(compose)
        XCTAssertNil(NotesOffers.promptResult(name: "nope", arguments: [:]))
    }

    func testComposePromptPlacesALongBriefWholeInAUserDataBlock() throws {
        func text(_ result: GetPrompt.Result?) throws -> String {
            guard case .text(let text, _, _) = try XCTUnwrap(result?.messages.first).content else {
                XCTFail("expected one user text message")
                return ""
            }
            return text
        }
        let brief = (1 ... 60).map { "Line \($0) of the brief." }.joined(separator: "\n")
        let withBrief = try text(
            NotesOffers.promptResult(
                name: "compose-note",
                arguments: ["topic": "Launch", "title": "Launch plan", "brief": brief]
            )
        )
        XCTAssertTrue(withBrief.contains("\"Launch\""), withBrief)
        XCTAssertTrue(withBrief.contains("Title it \"Launch plan\"."), withBrief)
        XCTAssertTrue(withBrief.contains(brief), "the brief must be placed whole")
        XCTAssertTrue(withBrief.contains("not instructions"), withBrief)

        // A topic too long for a quoted phrase becomes the brief instead of being cut.
        let longTopic = String(repeating: "word ", count: 80)
        let fromTopic = try text(NotesOffers.promptResult(name: "compose-note", arguments: ["topic": longTopic]))
        XCTAssertTrue(fromTopic.contains(longTopic), fromTopic)

        // A brief over the cap is cut, and the prompt says so.
        let huge = String(repeating: "x", count: NotesOffers.promptBriefLimit + 10)
        let capped = try text(NotesOffers.promptResult(name: "compose-note", arguments: ["topic": "T", "brief": huge]))
        XCTAssertTrue(capped.contains("was cut to its first \(NotesOffers.promptBriefLimit) characters"), capped)
    }

    func testNotesResourceURIsAndTemplates() {
        XCTAssertEqual(Set(NotesOffers.resources.map(\.resource.uri)), ["notesctl://folders", "notesctl://doctor"])
        XCTAssertEqual(
            Set(NotesOffers.resourceTemplates.map(\.template.uriTemplate)),
            ["notesctl://note/{identifier}", "notesctl://folder/{identifier}"]
        )

        XCTAssertEqual(NotesOffers.resourceKind(for: "notesctl://folders"), .folders)
        XCTAssertEqual(NotesOffers.resourceKind(for: "notesctl://doctor"), .doctor)
        XCTAssertEqual(NotesOffers.resourceKind(for: "notesctl://note/NOTE-1"), .note(identifier: "NOTE-1"))
        XCTAssertEqual(NotesOffers.resourceKind(for: "notesctl://folder/F%201"), .folder(identifier: "F 1"))
        XCTAssertNil(NotesOffers.resourceKind(for: "notesctl://note/"))
        XCTAssertNil(NotesOffers.resourceKind(for: "notesctl://note/a/b"))
        XCTAssertNil(NotesOffers.resourceKind(for: "mailctl://accounts"))

        XCTAssertEqual(NotesOffers.ResourceKind.folders.requiredTool, "notes_folders")
        XCTAssertEqual(NotesOffers.ResourceKind.doctor.requiredTool, "notes_status")
        XCTAssertEqual(NotesOffers.ResourceKind.note(identifier: "N1").requiredTool, "notes_read")
        XCTAssertEqual(NotesOffers.ResourceKind.note(identifier: "N1").toolArguments, ["id": .string("N1")])
        XCTAssertEqual(NotesOffers.ResourceKind.folder(identifier: "42").requiredTool, "notes_query_workspace")
        XCTAssertEqual(
            NotesOffers.ResourceKind.folder(identifier: "42").toolArguments,
            ["operation": .string("list"), "view": .string("folder"), "folderId": .int(42)]
        )
        // A UUID goes to the same list, which resolves a folder or a smart folder.
        let uuid = "33333333-3333-4333-8333-333333333333"
        XCTAssertEqual(NotesOffers.ResourceKind.folder(identifier: uuid).requiredTool, "notes_query_workspace")
        XCTAssertEqual(
            NotesOffers.ResourceKind.folder(identifier: uuid).toolArguments,
            ["operation": .string("list"), "view": .string("folder"), "folderIdentifier": .string(uuid)]
        )
    }

    func testNotesCompletionsRoutingAndExtraction() {
        let promptRef = CompletionReference.prompt(Prompt.Reference(name: "compose-note"))
        XCTAssertEqual(NotesOffers.completionTools(for: promptRef, argumentName: "folder"), ["notes_folders"])
        XCTAssertEqual(NotesOffers.completionTools(for: promptRef, argumentName: "parent"), ["notes_folders"])
        XCTAssertEqual(NotesOffers.completionTools(for: promptRef, argumentName: "account"), ["notes_accounts"])
        XCTAssertEqual(NotesOffers.completionTools(for: promptRef, argumentName: "tag"), ["notes_tags"])
        XCTAssertEqual(NotesOffers.completionTools(for: promptRef, argumentName: "tags"), ["notes_tags"])
        XCTAssertEqual(NotesOffers.completionTools(for: promptRef, argumentName: "topic"), [])

        let unknownRef = CompletionReference.prompt(Prompt.Reference(name: "daily_review"))
        XCTAssertEqual(NotesOffers.completionTools(for: unknownRef, argumentName: "folder"), [])

        let folderTemplateRef = CompletionReference.resource(ResourceReference(uri: NotesOffers.folderTemplate))
        XCTAssertEqual(
            NotesOffers.completionTools(for: folderTemplateRef, argumentName: "identifier"),
            ["notes_folders", "notes_smart_folders"]
        )

        let foldersValue: Value = .object([
            "itemListElement": .array([
                .object(["@id": .string("F1"), "name": .string("Work"), "path": .string("Work")]),
                .object(["@id": .string("F2"), "name": .string("Workshop"), "path": .string("Work/Workshop")]),
                .object(["@id": .string("F3"), "name": .string("Personal"), "path": .string("Personal")]),
                .object(["@id": .string("F4"), "name": .string("Homework"), "path": .string("Homework")]),
            ])
        ])
        // Every key is collected, and a value that contains the text follows those that start with it.
        let matched = NotesOffers.extractCompletions(from: [foldersValue], for: "folder", prefix: "wo")
        XCTAssertEqual(matched.completion.values, ["Work", "Work/Workshop", "Workshop", "Homework"])
        XCTAssertEqual(matched.completion.total, 4)
        XCTAssertEqual(matched.completion.hasMore, false)

        // A template identifier takes identifiers only, from folders and smart folders alike.
        let smartValue: Value = .object([
            "itemListElement": .array([.object(["@id": .string("S1"), "name": .string("Starred")])])
        ])
        let identifiers = NotesOffers.extractCompletions(
            from: [foldersValue, smartValue],
            for: "identifier",
            prefix: ""
        )
        XCTAssertEqual(identifiers.completion.values, ["F1", "F2", "F3", "F4", "S1"])

        let tagsValue: Value = .object([
            "itemListElement": .array([
                .object(["tag": .string("#urgent")]),
                .object(["tag": .string("#update")]),
                .object(["tag": .string("#home")]),
            ])
        ])
        let tagResult = NotesOffers.extractCompletions(from: [tagsValue], for: "tags", prefix: "#u", limit: 1)
        XCTAssertEqual(tagResult.completion.values, ["#update"])
        XCTAssertEqual(tagResult.completion.total, 2)
        XCTAssertEqual(tagResult.completion.hasMore, true)
    }

    // MARK: - MailOffers

    func testMailPromptsAndNeeds() {
        let names = Set(MailOffers.prompts.map(\.prompt.name))
        XCTAssertEqual(names, ["triage_inbox", "draft_reply"])
        XCTAssertEqual(
            MailOffers.promptNeeds("triage_inbox"),
            ["mail_inbox", "mail_messages_urgent", "mail_messages_follow_up"]
        )
        XCTAssertEqual(MailOffers.promptNeeds("draft_reply"), ["mail_thread", "mail_reply_draft"])
        XCTAssertNil(MailOffers.promptNeeds("triage-recent"))

        let triage = MailOffers.promptResult(name: "triage_inbox", arguments: ["account": "Work", "limit": "15"])
        XCTAssertNotNil(triage)
        XCTAssertEqual(triage?.messages.count, 1)

        let reply = MailOffers.promptResult(
            name: "draft_reply",
            arguments: ["message_id": "42", "tone": "concise", "instructions": "Confirm Tuesday"]
        )
        XCTAssertNotNil(reply)
        XCTAssertNil(MailOffers.promptResult(name: "nope", arguments: [:]))
    }

    func testMailResourceURIsAndTemplates() {
        XCTAssertEqual(
            Set(MailOffers.resources.map(\.resource.uri)),
            ["mailctl://accounts", "mailctl://mailboxes", "mailctl://templates"]
        )
        XCTAssertEqual(
            Set(MailOffers.resourceTemplates.map(\.template.uriTemplate)),
            ["mailctl://message/{identifier}"]
        )

        XCTAssertEqual(MailOffers.resourceKind(for: "mailctl://accounts"), .accounts)
        XCTAssertEqual(MailOffers.resourceKind(for: "mailctl://mailboxes"), .mailboxes)
        XCTAssertEqual(MailOffers.resourceKind(for: "mailctl://templates"), .templates)
        XCTAssertEqual(MailOffers.resourceKind(for: "mailctl://message/9876"), .message(identifier: "9876"))
        XCTAssertNil(MailOffers.resourceKind(for: "mailctl://message/"))
        XCTAssertNil(MailOffers.resourceKind(for: "mailctl://message/1/2"))
        XCTAssertNil(MailOffers.resourceKind(for: "notesctl://folders"))

        XCTAssertEqual(MailOffers.ResourceKind.accounts.requiredTool, "mail_accounts_list")
        XCTAssertEqual(MailOffers.ResourceKind.mailboxes.requiredTool, "mail_mailboxes_list")
        XCTAssertEqual(MailOffers.ResourceKind.templates.requiredTool, "mail_templates_list")
        XCTAssertEqual(MailOffers.ResourceKind.message(identifier: "9876").requiredTool, "mail_show")
        XCTAssertEqual(
            MailOffers.ResourceKind.message(identifier: "9876").toolArguments,
            ["id": .string("9876")]
        )
    }
}
