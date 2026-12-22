import EventKit
import Foundation
import MCP
import XCTest

// The icon names and the Groceries locale cases follow viticci/remctl 2.7.1 (MIT), Copyright (c) 2026 RemCTL
// contributors, commit 7361bbec. See THIRD-PARTY-NOTICES.md. Nothing here reads or changes real reminders:
// every ReminderKit call is a closure that the test supplies.
final class RemindersListsTests: XCTestCase {
    private let id1 = "9BBB98FB-F474-42DA-AAF4-B218529853CB"
    private let id2 = "26B00663-4A16-4CCC-BE92-7FA940B5F67C"
    private let listShared = "33333333-3333-4333-8333-333333333333"
    private let listHidden = "44444444-4444-4444-8444-444444444444"
    private let group1 = "55555555-5555-4555-8555-555555555555"

    private func request(_ tool: String, _ args: [String: Any]) throws -> RemindersPrivate.Request {
        try RemindersPrivate.request(tool: tool, arguments: args)
    }

    private func assertFails(
        _ tool: String,
        _ args: [String: Any],
        code: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(try request(tool, args), file: file, line: line) { error in
            XCTAssertEqual((error as? RemindersInputError)?.code, code, "\(error)", file: file, line: line)
        }
    }

    // MARK: - Icon catalogue

    func testTheIconCatalogueHasEachNameOnce() {
        XCTAssertEqual(RemindersLists.iconNames.count, 71)
        XCTAssertEqual(Set(RemindersLists.iconNames).count, RemindersLists.iconNames.count)
        for name in ["default", "education3", "shopping2", "work5", "symbol7"] {
            XCTAssertTrue(RemindersLists.iconNameSet.contains(name), name)
        }
        // Every name is one that the existing icon tool already accepts as an emblem name.
        for name in RemindersLists.iconNames {
            XCTAssertTrue(RemindersPrivate.isEmblemName(name), name)
        }
    }

    func testIconFamiliesDropTheNumber() {
        XCTAssertEqual(RemindersLists.iconFamily("education3"), "education")
        XCTAssertEqual(RemindersLists.iconFamily("fitness"), "fitness")
        XCTAssertEqual(RemindersLists.iconFamily("default"), "default")
    }

    func testTheCatalogueToolReadsNothingAndIsReadOnly() throws {
        let tool = try XCTUnwrap(RemindersService().tools.first { $0.name == "reminders_list_icons" })
        XCTAssertEqual(tool.annotations.readOnlyHint, true)
        let catalogue = RemindersLists.catalogue()
        XCTAssertEqual(catalogue["count"] as? Int, 71)
        let icons = try XCTUnwrap(catalogue["icons"] as? [[String: String]])
        XCTAssertEqual(icons.first?["name"], "default")
        XCTAssertEqual(icons.first { $0["name"] == "food" }?["family"], "food")
        XCTAssertNoThrow(try Value(jsonObject: catalogue))
    }

    // MARK: - Groceries locale

    func testGroceryLocalesAreNormalized() {
        XCTAssertEqual(RemindersLists.normalizedGroceryLocale("en_us"), "en_US")
        XCTAssertEqual(RemindersLists.normalizedGroceryLocale("it-IT"), "it_IT")
        XCTAssertEqual(RemindersLists.normalizedGroceryLocale(" fr "), "fr")
        XCTAssertEqual(RemindersLists.normalizedGroceryLocale("zh_Hant"), "zh_HANT")
        for bad in ["", "e", "english", "en_", "en_U", "en_US_x", "e1_US", "en US"] {
            XCTAssertNil(RemindersLists.normalizedGroceryLocale(bad), bad)
        }
    }

    // MARK: - List options on create and update

    func testCreateOptionsBecomeABridgeRequest() throws {
        let r = try request(
            "reminders_lists_create",
            ["list_id": id1, "symbol": "education3", "group_id": group1, "groceries": true, "grocery_locale": "it-it"]
        )
        XCTAssertEqual(r.action, "list.configure")
        XCTAssertEqual(r.args["list_id"] as? String, id1)
        XCTAssertEqual(r.args["icon"] as? String, "education3")
        XCTAssertEqual(r.args["group_id"] as? String, group1)
        XCTAssertEqual(r.args["groceries"] as? Bool, true)
        XCTAssertEqual(r.args["grocery_locale"] as? String, "it_IT")
    }

    func testGroceriesAloneUsesTheDefaultLocale() throws {
        let r = try request("reminders_lists_create", ["list_id": id1, "groceries": true])
        XCTAssertEqual(r.args["grocery_locale"] as? String, "en_US")
        let update = try request("reminders_lists_update", ["list_id": id1, "grocery_locale": "de-DE"])
        XCTAssertNil(update.args["groceries"])
        XCTAssertEqual(update.args["grocery_locale"] as? String, "de_DE")
        let standard = try request("reminders_lists_update", ["list_id": id1, "standard": true])
        XCTAssertEqual(standard.args["groceries"] as? Bool, false)
        XCTAssertNil(standard.args["grocery_locale"])
    }

    func testListOptionChecks() throws {
        assertFails("reminders_lists_create", ["list_id": id1, "symbol": "star.fill"], code: "invalid_symbol")
        assertFails("reminders_lists_create", ["list_id": id1, "symbol": "Education3"], code: "invalid_symbol")
        assertFails("reminders_lists_create", ["list_id": id1, "emoji": "ab"], code: "invalid_emoji")
        assertFails(
            "reminders_lists_create",
            ["list_id": id1, "symbol": "food", "emoji": "🎯"],
            code: "invalid_arguments"
        )
        assertFails(
            "reminders_lists_create",
            ["list_id": id1, "grocery_locale": "english"],
            code: "invalid_grocery_locale"
        )
        assertFails("reminders_lists_create", ["list_id": id1, "groceries": false], code: "invalid_arguments")
        assertFails("reminders_lists_create", ["list_id": id1, "standard": true], code: "invalid_arguments")
        assertFails("reminders_lists_create", ["list_id": id1, "ungroup": true], code: "invalid_arguments")
        assertFails(
            "reminders_lists_update",
            ["list_id": id1, "groceries": true, "standard": true],
            code: "invalid_arguments"
        )
        assertFails(
            "reminders_lists_update",
            ["list_id": id1, "standard": true, "grocery_locale": "en_US"],
            code: "invalid_arguments"
        )
        assertFails(
            "reminders_lists_update",
            ["list_id": id1, "group": "G", "group_id": group1],
            code: "conflicting_group"
        )
        assertFails(
            "reminders_lists_update",
            ["list_id": id1, "group": "G", "ungroup": true],
            code: "invalid_arguments"
        )
        assertFails("reminders_lists_update", ["list_id": id1, "group_id": "not-a-uuid"], code: "invalid_group_id")
        assertFails("reminders_lists_update", ["list_id": id1], code: "nothing_to_change")
        assertFails("reminders_lists_update", ["list_id": id1, "color": "red"], code: "unknown_property")
        let ungroup = try request("reminders_lists_update", ["list_id": id1, "ungroup": true])
        XCTAssertEqual(ungroup.args["ungroup"] as? Bool, true)
    }

    func testWhichCallsAskForReminderKit() {
        XCTAssertFalse(RemindersPrivate.usesPrivateListOptions(["title": "T", "color": "red"]))
        XCTAssertFalse(RemindersPrivate.usesPrivateListOptions(["title": "T", "symbol": NSNull()]))
        XCTAssertTrue(RemindersPrivate.usesPrivateListOptions(["title": "T", "emoji": "🎯"]))
        XCTAssertTrue(RemindersPrivate.usesPrivateListOptions(["groceries": true]))
        XCTAssertTrue(RemindersPrivate.usesPrivateListOptions(["ungroup": true]))
    }

    // MARK: - Pin, sharees, and the list reads

    func testPinRequests() throws {
        let pin = try request("reminders_list_pin", ["list_id": id1])
        XCTAssertEqual(pin.action, "list.pin")
        XCTAssertEqual(pin.args["pinned"] as? Bool, true)
        XCTAssertEqual(pin.args["list_id"] as? String, id1)
        let unpin = try request("reminders_list_pin", ["list": "Inbox", "pinned": false])
        XCTAssertEqual(unpin.args["pinned"] as? Bool, false)
        XCTAssertEqual(unpin.args["list"] as? String, "Inbox")
        let smart = try request("reminders_list_pin", ["smart_list": "Work"])
        XCTAssertEqual(smart.args["smart_list"] as? String, "Work")
        XCTAssertNil(smart.args["list"])
        assertFails("reminders_list_pin", [:], code: "invalid_arguments")
        assertFails("reminders_list_pin", ["list": "A", "smart_list": "B"], code: "invalid_arguments")
        assertFails("reminders_list_pin", ["list": "A", "list_id": id1], code: "conflicting_list")
        assertFails("reminders_list_pin", ["list": "A", "pinned": "yes"], code: "invalid_pinned")
        assertFails(
            "reminders_list_pin",
            ["smart_list": "A", "smart_list_id": id1],
            code: "conflicting_smart_list"
        )
    }

    func testShareeAndListReadRequests() throws {
        XCTAssertEqual(try request("reminders_sharees", ["list_id": id1]).action, "sharees")
        assertFails("reminders_sharees", [:], code: "missing_list")
        XCTAssertEqual(try request("reminders_lists", [:]).action, "lists.info")
        let one = try request("reminders_lists_get", ["list_id": id1])
        XCTAssertEqual(one.action, "lists.info")
        XCTAssertEqual(one.args["list_id"] as? String, id1)
        assertFails("reminders_lists_get", [:], code: "missing_list_id")
    }

    func testTheNewReadsAreReadsAndTheNewWritesAreWrites() {
        for tool in ["reminders_sharees", "reminders_lists", "reminders_lists_get"] {
            XCTAssertFalse(RemindersPrivate.isWrite(tool: tool, arguments: [:]), tool)
            XCTAssertFalse(RemindersPrivate.isWrite(tool: tool, arguments: ["action": "purge"]), tool)
        }
        for tool in ["reminders_list_pin", "reminders_lists_create", "reminders_lists_update"] {
            XCTAssertTrue(RemindersPrivate.isWrite(tool: tool, arguments: [:]), tool)
        }
        // A group call with no action, or one that isn't known, is a write.
        XCTAssertFalse(RemindersPrivate.isWrite(tool: "reminders_groups", arguments: ["action": "get"]))
        XCTAssertFalse(RemindersPrivate.isWrite(tool: "reminders_groups", arguments: ["action": " LIST "]))
        XCTAssertTrue(RemindersPrivate.isWrite(tool: "reminders_groups", arguments: ["action": "move_list"]))
        XCTAssertTrue(RemindersPrivate.isWrite(tool: "reminders_groups", arguments: ["action": "purge"]))
        XCTAssertTrue(RemindersPrivate.isWrite(tool: "reminders_groups", arguments: [:]))
    }

    func testToolAnnotationsMatchWhatTheToolsDo() throws {
        let pin = RemindersPrivateTools.listPin
        XCTAssertEqual(pin.annotations.readOnlyHint, false)
        XCTAssertEqual(pin.annotations.destructiveHint, false)
        let sharees = RemindersPrivateTools.sharees
        XCTAssertEqual(sharees.annotations.readOnlyHint, true)
        XCTAssertEqual(sharees.annotations.destructiveHint, false)
        let all = RemindersService().tools
        for name in ["reminders_lists", "reminders_lists_get", "reminders_list_icons"] {
            XCTAssertEqual(try XCTUnwrap(all.first { $0.name == name }).annotations.readOnlyHint, true, name)
        }
        for name in ["reminders_lists_create", "reminders_lists_update"] {
            XCTAssertEqual(try XCTUnwrap(all.first { $0.name == name }).annotations.readOnlyHint, false, name)
        }
    }

    // MARK: - Groups

    func testGroupGetListAndMoveRequests() throws {
        let get = try request("reminders_groups", ["action": "get", "group": "Home"])
        XCTAssertEqual(get.args["mode"] as? String, "get")
        assertFails("reminders_groups", ["action": "get"], code: "missing_group")
        let counted = try request("reminders_groups", ["action": "list", "counts": true])
        XCTAssertEqual(counted.args["counts"] as? Bool, true)
        XCTAssertNil(try request("reminders_groups", ["action": "list"]).args["counts"])
        assertFails("reminders_groups", ["action": "get", "group": "Home", "counts": true], code: "invalid_arguments")

        let first = try request(
            "reminders_groups",
            ["action": "move_list", "group": "Home", "list": "Inbox", "position": "first"]
        )
        XCTAssertEqual(first.args["position"] as? String, "first")
        XCTAssertNil(first.args["sibling"])
        let before = try request(
            "reminders_groups",
            ["action": "move_list", "group_id": group1, "list_id": id1, "position": "before", "sibling_id": id2]
        )
        XCTAssertEqual(before.args["sibling_id"] as? String, id2)
        let after = try request(
            "reminders_groups",
            ["action": "move_list", "group": "Home", "list": "Inbox", "position": "after", "sibling": "Plans"]
        )
        XCTAssertEqual(after.args["sibling"] as? String, "Plans")
    }

    func testGroupMoveChecks() {
        let base: [String: Any] = ["action": "move_list", "group": "Home", "list": "Inbox"]
        func with(_ extra: [String: Any]) -> [String: Any] { base.merging(extra) { $1 } }
        assertFails("reminders_groups", base, code: "missing_position")
        assertFails("reminders_groups", with(["position": "middle"]), code: "invalid_position")
        assertFails("reminders_groups", with(["position": "before"]), code: "missing_sibling")
        assertFails("reminders_groups", with(["position": "first", "sibling": "X"]), code: "invalid_arguments")
        assertFails(
            "reminders_groups",
            with(["position": "after", "sibling": "X", "sibling_id": id1]),
            code: "conflicting_sibling"
        )
        assertFails(
            "reminders_groups",
            ["action": "move_list", "group": "Home", "position": "first"],
            code: "missing_list"
        )
        assertFails(
            "reminders_groups",
            ["action": "rename", "group": "Home", "name": "X", "position": "first"],
            code: "invalid_arguments"
        )
    }

    func testGroupTotalsAreMadeFromTheListsThatAreLeft() {
        let reply: [String: Any] = [
            "groups": [
                [
                    "id": group1, "name": "Mixed",
                    "lists": [
                        ["id": listShared, "name": "A", "counts": ["active": 2, "completed": 3, "total": 5]],
                        ["id": listHidden, "name": "B", "counts": ["active": 10, "completed": 20, "total": 30]],
                    ],
                ]
            ]
        ]
        var selection = CalendarSelection()
        selection.setSelected(false, for: listHidden)
        let gate = ReminderListGate(
            selection: selection,
            canCheck: true,
            lists: { [] },
            listOfReminder: { _ in nil }
        )
        let totals = RemindersLists.addingGroupTotals(gate.filter(reply))
        let group = (totals["groups"] as? [[String: Any]])?.first
        XCTAssertEqual(group?["listCount"] as? Int, 1)
        let counts = group?["counts"] as? [String: Int]
        XCTAssertEqual(counts, ["active": 2, "completed": 3, "total": 5])
        XCTAssertFalse(String(describing: totals).contains("30"))
        // Without counts on the children, a group gets a list count and no total.
        let plain = RemindersLists.addingGroupTotals(
            ["group": ["id": group1, "name": "G", "lists": [["id": listShared, "name": "A"]]]]
        )
        let single = plain["group"] as? [String: Any]
        XCTAssertEqual(single?["listCount"] as? Int, 1)
        XCTAssertNil(single?["counts"])
    }

    // MARK: - Merging into the public rows

    func testAListRowGainsWhatReminderKitKnows() throws {
        let details: [String: Any] = [
            "id": id1, "name": "Groceries",
            "listType": "groceries",
            "badge": ["icon": "food", "emoji": NSNull()],
            "groupId": group1, "groupName": "Home",
            "pinned": true,
            "grocery": ["enabled": true, "locale": "en_US", "suggestConversion": false],
            "sharing": ["isShared": true, "isSharedToMe": false, "shareeCount": 2],
        ]
        let row = try XCTUnwrap(
            RemindersLists.merge(["identifier": .string(id1), "title": "Groceries"], details: details).objectValue
        )
        XCTAssertEqual(row["details"]?.stringValue, "full")
        XCTAssertEqual(row["identifier"]?.stringValue, id1)
        XCTAssertEqual(row["symbol"]?.stringValue, "food")
        XCTAssertEqual(row["emoji"], .null)
        XCTAssertEqual(row["group"]?.objectValue?["name"]?.stringValue, "Home")
        XCTAssertEqual(row["isGroceries"]?.boolValue, true)
        XCTAssertEqual(row["listType"]?.stringValue, "groceries")
        XCTAssertEqual(row["pinned"]?.boolValue, true)
        XCTAssertEqual(row["grocery"]?.objectValue?["locale"]?.stringValue, "en_US")
        XCTAssertEqual(row["sharing"]?.objectValue?["shareeCount"]?.intValue, 2)
    }

    func testAListWithoutDetailsSaysSo() throws {
        let row = try XCTUnwrap(RemindersLists.merge(["identifier": .string(id1)], details: nil).objectValue)
        XCTAssertEqual(row["details"]?.stringValue, "basic")
        XCTAssertEqual(row["detailsNote"]?.stringValue, RemindersLists.basicNote)
        XCTAssertNil(row["pinned"])
        let withReason = try XCTUnwrap(
            RemindersLists.merge(["identifier": .string(id1)], details: nil, note: "bridge_missing").objectValue
        )
        XCTAssertEqual(withReason["detailsNote"]?.stringValue, "bridge_missing")
        let ungrouped = try XCTUnwrap(
            RemindersLists.merge(["identifier": .string(id1)], details: ["id": id1, "groupId": NSNull()]).objectValue
        )
        XCTAssertEqual(ungrouped["group"], .null)
    }

    func testDetailsAreMatchedByLowercasedIdentifier() {
        let found = RemindersLists.detailsByID(["lists": [["id": id1, "name": "A"], ["id": id2, "name": "B"]]])
        XCTAssertEqual(found[id1.lowercased()]?["name"] as? String, "A")
        XCTAssertEqual(found.count, 2)
        XCTAssertTrue(RemindersLists.detailsByID([:]).isEmpty)
    }

    // MARK: - Gates

    /// Every private write call, so that a new one can't be added without the switch that governs it.
    private func writeSamples() -> [(tool: String, args: [String: Any])] {
        [
            ("reminders_tags", ["action": "add", "id": id1, "tags": ["a"]]),
            ("reminders_tags", ["action": "set", "id": id1, "tags": ["a"]]),
            ("reminders_tags", ["action": "remove", "id": id1, "tags": ["a"]]),
            ("reminders_tags", ["action": "clear", "id": id1]),
            ("reminders_add_link", ["id": id1, "url": "https://example.com"]),
            ("reminders_flag", ["id": id1, "flagged": true]),
            ("reminders_sections", ["action": "create", "list": "L", "name": "S"]),
            ("reminders_sections", ["action": "rename", "list": "L", "section": "S", "name": "T"]),
            ("reminders_sections", ["action": "delete", "list": "L", "section": "S"]),
            ("reminders_sections", ["action": "assign", "id": id1, "section": "S"]),
            ("reminders_sections", ["action": "unassign", "id": id1]),
            ("reminders_subtasks", ["action": "create", "parent_id": id1, "title": "t"]),
            ("reminders_subtasks", ["action": "move", "id": id1, "top_level": true]),
            ("reminders_list_appearance", ["list": "L", "emoji": "🎯"]),
            ("reminders_list_pin", ["list": "L"]),
            ("reminders_list_sharing", ["action": "invite", "list": "L", "address": "a@example.com"]),
            ("reminders_list_sharing", ["action": "remove", "list": "L", "address": "a@example.com"]),
            ("reminders_groups", ["action": "create", "name": "G"]),
            ("reminders_groups", ["action": "rename", "group": "G", "name": "H"]),
            ("reminders_groups", ["action": "delete", "group": "G"]),
            ("reminders_groups", ["action": "add_list", "group": "G", "list": "L"]),
            ("reminders_groups", ["action": "remove_list", "group": "G", "list": "L"]),
            ("reminders_groups", ["action": "move_list", "group": "G", "list": "L", "position": "first"]),
            ("reminders_smart_lists", ["action": "create", "name": "S", "tags": ["a"]]),
            ("reminders_smart_lists", ["action": "edit", "smart_list": "S", "filter": ["flagged": true]]),
            ("reminders_smart_lists", ["action": "delete", "smart_list": "S"]),
            ("reminders_templates", ["action": "create", "name": "T", "list": "L"]),
            ("reminders_templates", ["action": "apply", "template": "T"]),
            ("reminders_templates", ["action": "delete", "template": "T"]),
            ("reminders_restore", ["id": id1, "list": "L"]),
            ("reminders_assign", ["action": "set", "id": id1, "sharee_id": id1]),
            ("reminders_assign", ["action": "clear", "id": id1]),
            ("reminders_early_reminder", ["id": id1, "early_reminder": "1h"]),
            ("reminders_messaging_contact", ["action": "set", "id": id1, "phones": ["+1 555 0100"]]),
            ("reminders_messaging_contact", ["action": "clear", "id": id1]),
            ("reminders_attachment_add", ["id": id1, "mimeType": "image/png", "data": "aGVsbG8="]),
            ("reminders_import", ["reminders": [Any]()]),
            ("reminders_move", ["action": "first", "id": id1]),
            ("reminders_move", ["action": "last", "id": id1]),
            ("reminders_move", ["action": "before", "id": id1, "target_id": id1]),
            ("reminders_move", ["action": "after", "id": id1, "target_id": id1]),
            ("reminders_lists_create", ["list_id": id1, "emoji": "🎯"]),
            ("reminders_lists_update", ["list_id": id1, "emoji": "🎯"]),
        ]
    }

    func testEveryPrivateWriteHasASwitchThatGovernsIt() throws {
        for sample in writeSamples() {
            XCTAssertTrue(RemindersPrivate.isWrite(tool: sample.tool, arguments: sample.args), sample.tool)
            XCTAssertNotNil(
                RemindersPrivate.governingSwitch(tool: sample.tool, arguments: sample.args),
                "\(sample.tool) \(sample.args) changes things and names no switch"
            )
        }
    }

    func testTheSamplesCoverEveryActionOfEveryPrivateTool() throws {
        let defaults = try XCTUnwrap(TestDefaults.suite(named: "RemindersListsTests.\(UUID().uuidString)"))
        let tools: [Tool] = [
            RemindersPrivateTools.tagsTool(defaults: defaults), RemindersPrivateTools.addLink,
            RemindersPrivateTools.flag, RemindersPrivateTools.getPrivate,
            RemindersPrivateTools.sectionsTool(defaults: defaults),
            RemindersPrivateTools.subtasksTool(defaults: defaults), RemindersPrivateTools.listAppearance,
            RemindersPrivateTools.listPin, RemindersPrivateTools.sharees,
            RemindersPrivateTools.groupsTool(defaults: defaults),
            RemindersPrivateTools.smartListsTool(defaults: defaults),
            RemindersPrivateTools.templatesTool(defaults: defaults), RemindersPrivateTools.restore,
            RemindersPrivateTools.listSharing, RemindersPrivateTools.recentlyDeleted,
            RemindersPrivateTools.flagged { .null }, RemindersPrivateTools.urgent { .null },
            RemindersPrivateTools.move, RemindersPrivateTools.assign, RemindersPrivateTools.earlyReminder,
            RemindersPrivateTools.messagingContact, RemindersPrivateTools.attachments,
            RemindersPrivateTools.attachmentAdd, RemindersPrivateTools.smartListItems { _ in .null },
            RemindersPrivateTools.smartFilterPreview { _ in .null },
            RemindersPrivateTools.exportReminders { _ in .null },
            RemindersPrivateTools.importReminders { _ in .null },
            RemindersPrivateTools.stats { _ in .null },
        ]
        XCTAssertEqual(Set(tools.map(\.name)), RemindersPrivate.toolNames)
        let samples = writeSamples()
        for tool in tools {
            let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(tool.inputSchema)) as? [String: Any]
            let properties = json?["properties"] as? [String: Any]
            let actions = ((properties?["action"] as? [String: Any])?["enum"] as? [String]) ?? []
            let mine = samples.filter { $0.tool == tool.name }
            if actions.isEmpty {
                // A tool without actions is a read, or it needs a sample of its own.
                XCTAssertTrue(
                    !RemindersPrivate.isWrite(tool: tool.name, arguments: [:]) || !mine.isEmpty,
                    "\(tool.name) writes and has no sample"
                )
                continue
            }
            // A tool that only reads (reminders_attachments) has no write actions to sample.
            if RemindersPrivate.readOnlyTools.contains(tool.name) { continue }
            for action in actions {
                let sampled = mine.contains { ($0.args["action"] as? String) == action }
                let reads = RemindersPrivate.readActions[tool.name] ?? []
                XCTAssertTrue(sampled || reads.contains(action), "\(tool.name) \(action) has no write sample")
            }
        }
    }

    private func defaults(disabling gates: Set<String> = [], private enabled: Bool = true) throws -> UserDefaults {
        let defaults = try XCTUnwrap(TestDefaults.suite(named: "RemindersListsTests.\(UUID().uuidString)"))
        defaults.set(enabled, forKey: RemindersPrivate.settingKey)
        if !gates.isEmpty { defaults.set(try JSONEncoder().encode(gates), forKey: "disabledTools") }
        return defaults
    }

    // MARK: - Two-step list saves

    private struct BridgeFailure: Error {}

    private final class Rollbacks: @unchecked Sendable { var count = 0 }

    func testAFailedPrivateListChangeUndoesTheEventKitStep() async throws {
        let rollbacks = Rollbacks()
        do {
            _ = try await RemindersService.applyPrivateListOptions(
                listID: id1,
                done: "The list \"Trip\" was created",
                run: { throw RemindersInputError(code: "not_found", message: "No group named Travel.") },
                rollback: {
                    rollbacks.count += 1
                    return "The list \"Trip\" that was just created was deleted again"
                }
            )
            XCTFail("expected a failure")
        } catch let error as RemindersInputError {
            XCTAssertEqual(error.code, "list_options_not_applied")
            XCTAssertTrue(error.message.contains("No group named Travel."), error.message)
            XCTAssertTrue(error.message.contains("was deleted again, so nothing was changed."), error.message)
            XCTAssertFalse(error.message.contains("was created ("), error.message)
        }
        XCTAssertEqual(rollbacks.count, 1)
    }

    func testAFailedRollbackSaysWhatWasSaved() async throws {
        do {
            _ = try await RemindersService.applyPrivateListOptions(
                listID: id1,
                done: "The title or color of \"Trip\" was saved",
                run: { throw BridgeFailure() },
                rollback: { throw BridgeFailure() }
            )
            XCTFail("expected a failure")
        } catch let error as RemindersInputError {
            XCTAssertEqual(error.code, "list_options_not_applied")
            XCTAssertTrue(
                error.message.hasPrefix("The title or color of \"Trip\" was saved (identifier \(id1)), but"),
                error.message
            )
            XCTAssertTrue(error.message.contains("Use reminders_lists_update with that identifier"), error.message)
        }
        // With nothing to undo, the message says so the same way.
        do {
            _ = try await RemindersService.applyPrivateListOptions(
                listID: id1,
                done: "Nothing else was changed",
                run: { throw BridgeFailure() },
                rollback: nil
            )
            XCTFail("expected a failure")
        } catch let error as RemindersInputError {
            XCTAssertTrue(error.message.hasPrefix("Nothing else was changed (identifier \(id1))"), error.message)
        }
    }

    func testASuccessfulPrivateListChangeLeavesTheEventKitStep() async throws {
        let rollbacks = Rollbacks()
        let value = try await RemindersService.applyPrivateListOptions(
            listID: id1,
            done: "The list \"Trip\" was created",
            run: { ["verified": true] },
            rollback: {
                rollbacks.count += 1
                return "undone"
            }
        )
        XCTAssertEqual(value.objectValue?["verified"], true)
        XCTAssertEqual(rollbacks.count, 0)
    }

    func testNewWritesStopWhenTheirSwitchIsDisabled() async throws {
        let calls: [(String, [String: Any], String)] = [
            ("reminders_list_pin", ["list_id": id1], "reminders_lists_update"),
            (
                "reminders_groups", ["action": "move_list", "group": "G", "list": "L", "position": "last"],
                "reminders_lists_update"
            ),
            ("reminders_lists_create", ["list_id": id1, "symbol": "food"], "reminders_lists_create"),
            ("reminders_lists_update", ["list_id": id1, "symbol": "food"], "reminders_lists_update"),
        ]
        for (tool, args, gate) in calls {
            var reached = false
            do {
                _ = try await RemindersPrivate.run(
                    tool: tool,
                    arguments: args,
                    defaults: try defaults(disabling: [gate])
                ) {
                    _ in
                    reached = true
                    return [:]
                }
                XCTFail("\(tool) should be refused while \(gate) is off")
            } catch {
                XCTAssertEqual((error as? RemindersInputError)?.code, "tool_disabled", tool)
            }
            XCTAssertFalse(reached, tool)
        }
    }

    func testNewReadsRunWithEveryWriteSwitchOff() async throws {
        let writes: Set<String> = [
            "reminders_update", "reminders_create", "reminders_lists_create", "reminders_lists_update",
            "reminders_lists_rename", "reminders_lists_delete",
        ]
        let reads: [(String, [String: Any])] = [
            ("reminders_sharees", ["list_id": id1]),
            ("reminders_lists", [:]),
            ("reminders_lists_get", ["list_id": id1]),
            ("reminders_groups", ["action": "get", "group": "G"]),
            ("reminders_groups", ["action": "list", "counts": true]),
        ]
        for (tool, args) in reads {
            var action = ""
            _ = try await RemindersPrivate.run(tool: tool, arguments: args, defaults: try defaults(disabling: writes)) {
                request in
                action = request.action
                return [:]
            }
            XCTAssertFalse(action.isEmpty, tool)
        }
    }

    func testPrivateListOptionsNeedThePrivateSetting() throws {
        let off = try defaults(private: false)
        XCTAssertThrowsError(
            try RemindersPrivate.preflight(
                tool: "reminders_lists_create",
                arguments: ["list_id": id1, "symbol": "food"],
                defaults: off
            )
        ) { XCTAssertEqual(($0 as? RemindersInputError)?.code, "private_disabled") }
        // With the setting on, the options are checked before anything else is asked.
        XCTAssertThrowsError(
            try RemindersPrivate.preflight(
                tool: "reminders_lists_update",
                arguments: ["list_id": id1, "symbol": "star.fill"],
                defaults: try defaults()
            )
        ) { XCTAssertEqual(($0 as? RemindersInputError)?.code, "invalid_symbol") }
        XCTAssertEqual(
            try RemindersPrivate.preflight(
                tool: "reminders_lists_update",
                arguments: ["list_id": id1, "symbol": "food"],
                defaults: try defaults()
            ).action,
            "list.configure"
        )
    }

    // MARK: - Lists that aren't shared

    private func gate() -> ReminderListGate {
        var selection = CalendarSelection()
        selection.setSelected(false, for: listHidden)
        let shared = ReminderListGate.List(identifier: listShared, title: "Shared")
        let hidden = ReminderListGate.List(identifier: listHidden, title: "Secret")
        return ReminderListGate(
            selection: selection,
            canCheck: true,
            lists: { [shared, hidden] },
            listOfReminder: { _ in nil }
        )
    }

    private func refused(_ tool: String, _ args: [String: Any], reply: [String: Any] = [:]) async -> Bool {
        do {
            _ = try await RemindersPrivate.run(
                tool: tool,
                arguments: args,
                defaults: try defaults(),
                performer: { _ in reply },
                listGate: gate()
            )
            return false
        } catch {
            return error is CalendarSelectionError
        }
    }

    func testTheNewToolsRefuseAListThatIsNotShared() async {
        let refusals: [(String, [String: Any])] = [
            ("reminders_list_pin", ["list_id": listHidden]),
            ("reminders_list_pin", ["list": "Secret", "pinned": false]),
            ("reminders_sharees", ["list_id": listHidden]),
            ("reminders_sharees", ["list": "secret"]),
            ("reminders_lists_get", ["list_id": listHidden]),
            ("reminders_lists_update", ["list_id": listHidden, "symbol": "food"]),
            ("reminders_groups", ["action": "move_list", "group": "G", "list_id": listHidden, "position": "first"]),
            (
                "reminders_groups",
                ["action": "move_list", "group": "G", "list": "Shared", "position": "after", "sibling_id": listHidden]
            ),
            (
                "reminders_groups",
                ["action": "move_list", "group": "G", "list": "Shared", "position": "before", "sibling": "Secret"]
            ),
        ]
        for (tool, args) in refusals {
            let wasRefused = await refused(tool, args)
            XCTAssertTrue(wasRefused, "\(tool) \(args)")
        }
        let allowed = await refused("reminders_list_pin", ["list_id": listShared])
        XCTAssertFalse(allowed)
    }

    func testListDetailsLeaveOutListsThatAreNotShared() async throws {
        let reply: [String: Any] = [
            "lists": [["id": listShared, "name": "Shared"], ["id": listHidden, "name": "Secret"]]
        ]
        let result = try await RemindersPrivate.run(
            tool: "reminders_lists",
            arguments: [:],
            defaults: try defaults(),
            performer: { _ in reply },
            listGate: gate()
        )
        let names = (result["lists"] as? [[String: Any]])?.compactMap { $0["name"] as? String }
        XCTAssertEqual(names, ["Shared"])
    }

    func testAGroupReadCarriesTotalsOfTheSharedListsOnly() async throws {
        let reply: [String: Any] = [
            "group": [
                "id": group1, "name": "Mixed",
                "lists": [
                    [
                        "id": listShared, "name": "A", "position": 0,
                        "counts": ["active": 1, "completed": 1, "total": 2],
                    ],
                    [
                        "id": listHidden, "name": "Secret", "position": 1,
                        "counts": ["active": 7, "completed": 0, "total": 7],
                    ],
                ],
            ]
        ]
        let result = try await RemindersPrivate.run(
            tool: "reminders_groups",
            arguments: ["action": "get", "group": "Mixed"],
            defaults: try defaults(),
            performer: { _ in reply },
            listGate: gate()
        )
        let group = try XCTUnwrap(result["group"] as? [String: Any])
        XCTAssertEqual(group["counts"] as? [String: Int], ["active": 1, "completed": 1, "total": 2])
        XCTAssertFalse(String(describing: result).contains("Secret"))
    }

    // MARK: - Private fields on create and update (M4)

    private func fields(
        _ arguments: [String: Value],
        isUpdate: Bool = false,
        reminderID: String? = nil,
        listID: String? = nil,
        performer: @escaping (RemindersPrivate.Request) async throws -> [String: Any] = { _ in [:] },
        lookup: RemindersPrivate.MessagingLookup = { _ in [] },
        listGate: ReminderListGate = .open
    ) async throws -> RemindersService.PrivateFields {
        try await RemindersService().parsePrivateFields(
            arguments,
            isUpdate: isUpdate,
            reminderID: reminderID,
            listID: listID,
            performer: performer,
            resolver: { _ in ["93.184.216.34"] },
            messagingLookup: lookup,
            listGate: listGate
        )
    }

    private func assertFieldsFail(
        _ arguments: [String: Value],
        code: String,
        isUpdate: Bool = false,
        reminderID: String? = nil,
        listID: String? = nil,
        performer: @escaping (RemindersPrivate.Request) async throws -> [String: Any] = { _ in [:] },
        listGate: ReminderListGate = .open,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await fields(
                arguments,
                isUpdate: isUpdate,
                reminderID: reminderID,
                listID: listID,
                performer: performer,
                listGate: listGate
            )
            XCTFail("expected \(code)", file: file, line: line)
        } catch {
            XCTAssertEqual((error as? RemindersInputError)?.code, code, "\(error)", file: file, line: line)
        }
    }

    func testABlankTitleIsRefused() throws {
        for blank: Value? in [nil, .null, .string(""), .string(" \n\t"), .int(3)] {
            XCTAssertThrowsError(try RemindersService.requiredTitle(blank, of: "list")) { error in
                XCTAssertEqual((error as? RemindersInputError)?.code, "invalid_title")
            }
        }
        XCTAssertEqual(try RemindersService.requiredTitle(.string(" Milk "), of: "reminder"), " Milk ")
    }

    func testAlarmSugarFoldsIntoAlarms() throws {
        let single = try RemindersService.applyingAlarmSugar(["alarm": .string("15m")], isUpdate: false)
        XCTAssertEqual(single["alarms"], .array([.string("15m")]))
        XCTAssertNil(single["alarm"])
        XCTAssertThrowsError(
            try RemindersService.applyingAlarmSugar(
                ["alarm": .string("15m"), "alarms": .array([])],
                isUpdate: false
            )
        ) { error in
            XCTAssertEqual((error as? RemindersInputError)?.code, "invalid_arguments")
        }
        // An update keeps `alarm` apart from `alarms`, and the clone path has to see it as a change.
        let update = try RemindersService.applyingAlarmSugar(["alarm": .string("15m")], isUpdate: true)
        XCTAssertNil(update["alarms"])
        XCTAssertFalse(RemindersService.eventKitChangeKeys.isDisjoint(with: update.keys))
        let located = try RemindersService.applyingAlarmSugar(
            ["latitude": .double(37.3), "longitude": .double(-122.0)],
            isUpdate: true
        )
        XCTAssertNotNil(located["location_alarm"])
        XCTAssertNil(located["latitude"])
        let created = try RemindersService.applyingAlarmSugar(
            ["location_address": .string("1 Apple Park Way, Cupertino")],
            isUpdate: false
        )
        XCTAssertEqual(
            created["alarms"],
            .array([
                .object([
                    "type": .string("proximity"),
                    "address": .string("1 Apple Park Way, Cupertino"),
                ])
            ])
        )
        XCTAssertThrowsError(
            try RemindersService.applyingAlarmSugar(["latitude": .double(1)], isUpdate: false)
        ) { error in
            XCTAssertEqual((error as? RemindersInputError)?.code, "invalid_arguments")
        }
        XCTAssertThrowsError(
            try RemindersService.applyingAlarmSugar(
                ["location_address": .string("x"), "latitude": .double(1), "longitude": .double(2)],
                isUpdate: false
            )
        ) { error in
            XCTAssertEqual((error as? RemindersInputError)?.code, "invalid_arguments")
        }
    }

    /// A reminder that is never saved, due tomorrow, with a time alarm and an alarm at a place.
    private func reminderWithBothAlarms() -> EKReminder {
        let reminder = EKReminder(eventStore: EKEventStore())
        reminder.title = "Milk"
        reminder.dueDateComponents = DateComponents(year: 2030, month: 5, day: 1, hour: 9, minute: 0)
        let place = EKAlarm()
        place.structuredLocation = EKStructuredLocation(title: "Shop")
        place.proximity = .enter
        reminder.alarms = [EKAlarm(relativeOffset: -3600), place]
        return reminder
    }

    private func change(_ arguments: [String: Value], _ reminder: EKReminder) async throws {
        let change = try await RemindersService().preparedChange(arguments, of: reminder)
        change()
    }

    func testAnAlarmUpdateKeepsLocationAlarms() async throws {
        let replaced = reminderWithBothAlarms()
        try await change(["alarm": .string("15m")], replaced)
        XCTAssertEqual(replaced.alarms?.compactMap { $0.structuredLocation?.title }, ["Shop"])
        XCTAssertEqual(
            replaced.alarms?.filter { $0.structuredLocation == nil }.map(\.relativeOffset),
            [-900]
        )

        for clear: Value in [.string("clear"), .null] {
            let cleared = reminderWithBothAlarms()
            try await change(["alarm": clear], cleared)
            XCTAssertEqual(cleared.alarms?.map { $0.structuredLocation?.title }, ["Shop"])
        }
    }

    func testAnAlarmUpdateThatCannotBeMadeChangesNothing() async {
        let place: Value = .object([
            "type": .string("proximity"), "latitude": .double(37.3), "longitude": .double(-122.0),
            "locationTitle": .string("Shop"),
        ])
        for (arguments, code): ([String: Value], String) in [
            (["alarm": place], "invalid_alarm"),
            (["alarm": .string("15m"), "location_alarm": .null], "alarms_conflict"),
            (["alarm": .string("15m"), "alarms": .array([])], "alarms_conflict"),
            (["alarm": .string("15m"), "due": .null], "relative_alarm_requires_due_date"),
            (
                ["title": .string("Eggs"), "due": .null, "recurrence": .string("daily")],
                "repeating_reminder_requires_due_date"
            ),
        ] {
            let reminder = reminderWithBothAlarms()
            do {
                try await change(arguments, reminder)
                XCTFail("expected \(code)")
            } catch {
                XCTAssertEqual((error as? RemindersInputError)?.code, code)
            }
            XCTAssertEqual(reminder.title, "Milk")
            XCTAssertEqual(reminder.alarms?.count, 2)
        }
    }

    func testPrivateTagModes() async throws {
        let created = try await fields(["tags": .array([.string("#Work"), .string("work"), .string("Home")])])
        XCTAssertEqual(created.tagsSet, ["Work", "Home"])
        let cleared = try await fields(
            ["clear_tags": .bool(true)],
            isUpdate: true,
            reminderID: id1
        )
        XCTAssertEqual(cleared.tagsSet, [])
        let replaced = try await fields(
            ["set_tags": .array([.string("a")])],
            isUpdate: true,
            reminderID: id1
        )
        XCTAssertEqual(replaced.tagsSet, ["a"])
        await assertFieldsFail(
            ["set_tags": .array([])],
            code: "invalid_arguments",
            isUpdate: true,
            reminderID: id1
        )
        await assertFieldsFail(
            ["tags": .array([.string("a")]), "set_tags": .array([.string("b")])],
            code: "invalid_arguments",
            isUpdate: true,
            reminderID: id1
        )
        await assertFieldsFail(
            ["set_tags": .array([.string("a")]), "clear_tags": .bool(true)],
            code: "invalid_arguments",
            isUpdate: true,
            reminderID: id1
        )
        // Add and remove build on the tags the reminder has now (read through the fake bridge).
        let performer: (RemindersPrivate.Request) async throws -> [String: Any] = { _ in
            ["records": [["id": self.id1, "found": true, "tags": ["a", "b"]]]]
        }
        let added = try await fields(
            ["tags": .array([.string("b"), .string("c")])],
            isUpdate: true,
            reminderID: id1,
            performer: performer
        )
        XCTAssertEqual(added.tagsSet, ["a", "b", "c"])
        let removed = try await fields(
            ["remove_tags": .array([.string("A")])],
            isUpdate: true,
            reminderID: id1,
            performer: performer
        )
        XCTAssertEqual(removed.tagsSet, ["b"])
    }

    func testChangingTheURLReplacesItsRichLink() async throws {
        let old = "https://example.com/a", new = "https://example.com/b", other = "https://example.com/x"
        func changed(_ url: Value, links: [String]?) async throws -> RemindersService.PrivateFields {
            try await RemindersService().parsePrivateFields(
                ["url": url],
                isUpdate: true,
                reminderID: id1,
                currentURL: old,
                listID: nil,
                performer: { _ in
                    guard let links else { throw RemindersInputError(code: "read_failed", message: "No answer.") }
                    return ["records": [["id": self.id1, "found": true, "links": links]]]
                },
                resolver: { _ in ["93.184.216.34"] },
                listGate: .open
            )
        }
        let replaced = try await changed(.string(new), links: [old, other])
        XCTAssertEqual(replaced.linksSet, [other, new])
        XCTAssertNil(replaced.linksAdd)
        let cleared = try await changed(.null, links: [old, other])
        XCTAssertEqual(cleared.linksSet, [other])
        // A link that isn't the url's, or links that can't be read, are never removed.
        for links in [[other], nil] {
            let added = try await changed(.string(new), links: links)
            XCTAssertNil(added.linksSet)
            XCTAssertEqual(added.linksAdd, [new])
        }
        let same = try await changed(.string(old), links: [old, other])
        XCTAssertNil(same.linksSet)
    }

    func testPrivateAssignKinds() async throws {
        let byID = try await fields(["assign": .string(id2)])
        XCTAssertEqual(byID.assignSpec?["sharee_id"] as? String, id2)
        let byAddress = try await fields(["assign": .string("ada@example.com")])
        XCTAssertEqual(byAddress.assignSpec?["address"] as? String, "ada@example.com")
        let byName = try await fields(["assign": .string("Ada Lovelace")])
        XCTAssertEqual(byName.assignSpec?["name"] as? String, "Ada Lovelace")
        await assertFieldsFail(
            ["assign": .string("Ada"), "unassign": .bool(true)],
            code: "invalid_arguments",
            isUpdate: true,
            reminderID: id1
        )
    }

    func testPrivateFieldsRefuseWhilePrivateFeaturesAreOff() async throws {
        let defaults = try defaults(private: false)
        do {
            _ = try await RemindersService().privateFieldsForWrite(
                ["tags": .array([.string("a")])],
                isUpdate: false,
                reminderID: nil,
                listID: nil,
                defaults: defaults
            )
            XCTFail("expected private_disabled")
        } catch {
            XCTAssertEqual((error as? RemindersInputError)?.code, "private_disabled")
        }
        // EventKit-only arguments parse to nothing while the setting is off.
        let empty = try await RemindersService().privateFieldsForWrite(
            ["title": .string("x")],
            isUpdate: false,
            reminderID: nil,
            listID: nil,
            defaults: defaults
        )
        XCTAssertFalse(empty.hasAny)
    }

    func testPrivateSectionResolution() async throws {
        let sections: [[String: Any]] = [
            ["id": id1, "name": "Plan"],
            ["id": id2, "name": "Plan"],
        ]
        let performer: (RemindersPrivate.Request) async throws -> [String: Any] = { _ in
            ["sections": sections]
        }
        await assertFieldsFail(
            ["section": .string("Plan")],
            code: "ambiguous_section",
            listID: id1,
            performer: performer
        )
        await assertFieldsFail(
            ["section": .string("Missing")],
            code: "section_not_found",
            listID: id1,
            performer: performer
        )
        await assertFieldsFail(
            ["section_id": .string(group1)],
            code: "section_not_found",
            listID: id1,
            performer: performer
        )
        let one: (RemindersPrivate.Request) async throws -> [String: Any] = { _ in
            ["sections": [["id": self.id1, "name": "Plan"]]]
        }
        let resolved = try await fields(["section": .string("plan")], listID: id1, performer: one)
        XCTAssertEqual(resolved.sectionMode, "assign")
        XCTAssertEqual(resolved.sectionID, id1)
    }

    /// Answers as the bridge does: sections come only from smart_sections.list, beside whether they could be read.
    private func smartListBridge(
        _ sections: [[String: Any]],
        readable: Bool = true,
        filter: [String: Any] = ["flagged": true]
    ) -> (RemindersPrivate.Request) async throws -> [String: Any] {
        { request in
            switch request.action {
            case "smart_lists" where request.args["mode"] as? String == "list":
                return ["smartLists": [["id": self.id1, "name": "Focus", "filter": filter]]]
            case "smart_sections.list":
                XCTAssertEqual(request.args["smart_list_id"] as? String, self.id1)
                return ["smartListId": self.id1, "sections": sections, "sectionsReadable": readable]
            default:
                throw RemindersInputError(code: "unexpected_action", message: request.json)
            }
        }
    }

    func testASmartListSectionIsResolvedByName() async throws {
        let found = try await fields(
            ["smart_list": .string("focus"), "section": .string("plan")],
            performer: smartListBridge([["id": id2, "name": "Plan"]])
        )
        XCTAssertEqual(found.smartListID, id1)
        XCTAssertEqual(found.sectionID, id2)

        let new = try await fields(
            ["smart_list": .string("Focus"), "new_section": .string("Later")],
            performer: smartListBridge([["id": id2, "name": "Plan"]])
        )
        XCTAssertEqual(new.sectionMode, "new")
        XCTAssertEqual(new.smartSectionIDs, [id2])

        let first = try await fields(
            ["smart_list": .string("Focus"), "new_section": .string("Later")],
            performer: smartListBridge([])
        )
        XCTAssertEqual(first.smartSectionIDs, [])
    }

    func testASmartListSectionThatCannotBeUsedIsRefused() async {
        for section in ["section", "new_section"] {
            await assertFieldsFail(
                ["smart_list": .string("Focus"), section: .string("Plan")],
                code: "smart_sections_unavailable",
                performer: smartListBridge([], readable: false)
            )
        }
        await assertFieldsFail(
            ["smart_list": .string("Focus"), "new_section": .string("plan")],
            code: "duplicate",
            performer: smartListBridge([["id": id2, "name": "Plan"]])
        )
        await assertFieldsFail(
            ["smart_list": .string("Focus"), "section": .string("Missing")],
            code: "section_not_found",
            performer: smartListBridge([["id": id2, "name": "Plan"]])
        )
        await assertFieldsFail(
            ["smart_list": .string("Focus")],
            code: "invalid_arguments",
            performer: { _ in
                XCTFail("nothing should be read")
                return [:]
            }
        )
    }

    /// Sections of a smart list that shows a hidden list are refused, however the section is given.
    func testASmartListOfAHiddenListTakesNoReminder() async {
        var selection = CalendarSelection()
        selection.setSelected(false, for: group1)
        let gate = ReminderListGate(
            selection: selection,
            canCheck: true,
            lists: { [.init(identifier: self.group1, title: "Hidden")] },
            listOfReminder: { _ in nil }
        )
        let bridge = smartListBridge(
            [["id": id2, "name": "Plan"]],
            filter: ["lists": ["include": [group1]]]
        )
        for choice: [String: Value] in [
            ["section": .string("Plan")], ["section_id": .string(id2)], ["new_section": .string("Later")],
            ["no_section": .bool(true)],
        ] {
            await assertFieldsFail(
                choice.merging(["smart_list_id": .string(id1)]) { first, _ in first },
                code: "list_not_shared",
                isUpdate: true,
                reminderID: id2,
                performer: bridge,
                listGate: gate
            )
        }
    }

    func testPrivateSubtaskParsing() async throws {
        let parsed = try await fields([
            "subtasks": .array([
                .object([
                    "title": .string("  Buy milk "),
                    "due": .string("tomorrow"),
                    "tags": .array([.string("#home")]),
                    "flagged": .bool(true),
                ])
            ])
        ])
        XCTAssertEqual(parsed.subtasks.count, 1)
        XCTAssertEqual(parsed.subtasks[0].title, "Buy milk")
        XCTAssertEqual(parsed.subtasks[0].tags, ["home"])
        XCTAssertEqual(parsed.subtasks[0].flagged, true)
        XCTAssertEqual(parsed.subtasks[0].ekArguments["due"], .string("tomorrow"))
        await assertFieldsFail(
            ["subtasks": .array([.object(["title": .string("x"), "subtasks": .array([])])])],
            code: "invalid_subtask"
        )
        await assertFieldsFail(
            ["subtasks": .array([.object(["notes": .string("x")])])],
            code: "invalid_subtask"
        )
        await assertFieldsFail(
            [
                "subtasks": .array([
                    .object([
                        "title": .string("x"), "early_reminder": .string("1h"),
                    ])
                ])
            ],
            code: "early_reminder_requires_due_date"
        )
        // What a repeat or an alarm needs is checked before the parent is saved.
        for (subtask, code): ([String: Value], String) in [
            (["recurrence": .string("daily")], "repeating_reminder_requires_due_date"),
            (["alarms": .array([.int(15)])], "relative_alarm_requires_due_date"),
            (["alarms": .array([.object(["minutes": .int(15)])]), "due": .null], "relative_alarm_requires_due_date"),
            (["recurrence": .string("now and then"), "due": .string("tomorrow")], "invalid_recurrence"),
        ] {
            await assertFieldsFail(
                ["subtasks": .array([.object(subtask.merging(["title": .string("x")]) { first, _ in first })])],
                code: code
            )
        }
    }

    func testAnImportedAllDayDueDateKeepsOnlyItsDay() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        func due(_ text: String, _ allDay: Value?) throws -> Value? {
            try RemindersService.importedDue(.string(text), allDay: allDay, calendar: calendar)
        }
        XCTAssertEqual(try due("2026-12-24T00:00:00", .bool(true)), .string("2026-12-24"))
        XCTAssertEqual(try due("2026-12-24T05:00:00Z", .bool(true)), .string("2026-12-24"))
        for allDay: Value? in [nil, .null, .bool(false)] {
            XCTAssertEqual(try due("2026-12-24T00:00:00", allDay), .string("2026-12-24T00:00:00"))
        }
        XCTAssertNil(try RemindersService.importedDue(nil, allDay: .bool(true), calendar: calendar))
    }

    func testAnImportedRowWithoutPrivateValuesNeedsNoPrivateFeatures() async throws {
        let defaults = try defaults(private: false)
        let plain: [String: Value] = [
            "title": .string("Milk"), "flagged": .bool(false), "urgent": .bool(false),
            "tags": .array([]), "links": .array([]), "subtasks": .array([]),
        ]
        func parse(_ row: [String: Value]) async throws -> Bool {
            try await RemindersService().privateFieldsForWrite(
                RemindersService.withoutDefaultPrivateValues(row),
                isUpdate: false,
                reminderID: nil,
                listID: nil,
                defaults: defaults
            ).hasAny
        }
        let hasAny = try await parse(plain)
        XCTAssertFalse(hasAny)
        for kept: [String: Value] in [["flagged": .bool(true)], ["tags": .array([.string("a")])]] {
            do {
                _ = try await parse(plain.merging(kept) { $1 })
                XCTFail("expected private_disabled")
            } catch {
                XCTAssertEqual((error as? RemindersInputError)?.code, "private_disabled")
            }
        }
    }

    /// An exported row for each kind of thing that used to be lost on the way back in.
    func testAnExportsOrderIsTheSameEachTimeAndKeepsSubtasksWithTheirParent() {
        func row(_ id: String, _ title: String, parent: String? = nil) -> [String: Any] {
            var row: [String: Any] = ["id": id, "list": "Home", "listId": "L", "title": title]
            row["parentID"] = parent
            return row
        }
        let rows = [
            row("5", "A step", parent: "2"), row("4", "Same"), row("3", "Same"), row("2", "Trip"),
            row("6", "Lost", parent: "9"), row("1", "A step", parent: "2"),
        ]
        let expected = ["6", "3", "4", "2", "1", "5"]
        XCTAssertEqual(RemindersService.exportOrder(rows).map { $0["id"] as? String }, expected)
        XCTAssertEqual(RemindersService.exportOrder(rows.reversed()).map { $0["id"] as? String }, expected)
    }

    func testExportedRowsImportWithTheirSubtasksStartAndAlarms() async throws {
        let entries: [Value] = [
            .object([
                "id": .string("CHILD"), "parentID": .string("parent"), "isSubtask": .bool(true),
                "title": .string("Pack"), "list": .string("Trip"), "listId": .string("L"),
                "dueDate": .string("2026-12-24T00:00:00"), "allDay": .bool(true),
                "section": .string("Soon"), "completed": .bool(false), "flagged": .bool(false),
                "tags": .array([.string("bag")]),
                "earlyReminder": .object([
                    "unitCode": .int(2), "count": .int(-1), "value": .int(1), "direction": .string("before"),
                ]),
            ]),
            .object([
                "id": .string("PARENT"), "isSubtask": .bool(false), "title": .string("Fly"),
                "dueDate": .string("2026-12-24T09:00:00"), "startDate": .string("2026-12-20"),
                "completed": .bool(true), "assignment": .object(["status": .int(1)]),
                "messagingContact": .object([
                    "phones": .array([.string("1-800-FLOWERS")]), "emails": .array([.string("a@example.com")]),
                ]),
                "alarms": .array([
                    .object(["type": .string("relative"), "minutes": .int(30), "label": .string("30 minutes before")]),
                    .object([
                        "type": .string("location"), "proximity": .string("leave"), "title": .string("Home"),
                        "radius": .double(100), "latitude": .double(44.4), "longitude": .double(-73.2),
                    ]),
                    .object(["type": .string("location"), "title": .string("Nowhere"), "radius": .double(100)]),
                ]),
            ]),
            .object(["id": .string("LOST"), "parentID": .string("gone"), "title": .string("Orphan")]),
        ]
        let rows = RemindersService.importRows(entries, nestsSubtasks: true)
        XCTAssertEqual(rows.map(\.index), [1, 2])
        let parent = try XCTUnwrap(rows[0].item.objectValue)
        XCTAssertEqual(parent["start"], .string("2026-12-20"))
        // A number that isn't plain digits is kept as it is, not looked up as a name.
        let messaging = try await fields(["messaging_contact": try XCTUnwrap(parent["messaging_contact"])]).messaging
        XCTAssertEqual(messaging?.phones, ["1-800-FLOWERS"])
        XCTAssertEqual(messaging?.emails, ["a@example.com"])
        XCTAssertEqual(rows[0].subtaskIndexes, [0])
        XCTAssertEqual(rows[0].ignored.sorted(), ["alarms", "assignment", "completed", "section"])
        XCTAssertEqual(rows[1].ignored, ["parentID"])

        // The same parsers that creating uses take what is left, the subtask's strict ones included.
        let scheduled = EKReminder(eventStore: EKEventStore())
        let change = try await RemindersService().preparedChange(
            ["due": .string("2026-12-24 09:00"), "alarms": try XCTUnwrap(parent["alarms"])],
            of: scheduled
        )
        change()
        XCTAssertEqual(scheduled.alarms?.map(\.relativeOffset).filter { $0 != 0 }, [-1800])
        XCTAssertEqual(scheduled.alarms?.compactMap(\.structuredLocation?.title), ["Home"])
        let parsed = try await fields(["subtasks": try XCTUnwrap(parent["subtasks"])])
        XCTAssertEqual(parsed.subtasks.map(\.title), ["Pack"])
        XCTAssertEqual(parsed.subtasks[0].ekArguments["due"], .string("2026-12-24"))
        XCTAssertEqual(parsed.subtasks[0].tags, ["bag"])
        XCTAssertEqual(parsed.subtasks[0].early, .set(unitCode: 2, count: -1))

        // Without private features nothing can be nested, so the subtask is kept as a reminder.
        let flat = RemindersService.importRows(entries, nestsSubtasks: false)
        XCTAssertEqual(flat.map(\.index), [0, 1, 2])
        XCTAssertTrue(flat[0].ignored.contains("parentID"))
    }

    func testEveryBadSubtaskOfAnImportIsNamedByItsOwnRow() async throws {
        func row(_ fields: [String: Value]) -> Value {
            .object(fields.merging(["parentID": .string("P")]) { $1 })
        }
        let entries: [Value] = [
            .object([
                "id": .string("P"), "title": .string("Trip"),
                "subtasks": .array([.object(["title": .string("Own"), "due": .string("nonsense")])]),
            ]),
            row(["title": .string("Good")]),
            row(["title": .string("Repeats"), "recurrence": .string("daily")]),
            row(["title": .string("Early"), "early_reminder": .string("1h")]),
        ]
        let nested = try XCTUnwrap(RemindersService.importRows(entries, nestsSubtasks: true).first)
        let found = await RemindersService.subtaskErrors(in: nested) { _ in nil }
        XCTAssertEqual(found.errors.map { $0["index"] as? Int }, [0, 2, 3])
        let messages = found.errors.compactMap { $0["message"] as? String }
        XCTAssertTrue(messages[1].hasPrefix("Subtask \"Repeats\": "), messages[1])
        XCTAssertEqual(
            found.readable["subtasks"]?.arrayValue?.map { $0.objectValue?["title"] },
            [.string("Good")]
        )
        let failure = RemindersService.importFailure(found.errors + [["index": 3, "message": "Bad date."]], total: 4)
        XCTAssertTrue(failure.message.hasPrefix("Nothing was imported. 3 of 4 items"), failure.message)
    }

    func testARefusedImportNamesItsBadItems() {
        let errors: [[String: Any]] = (0 ..< 12).map {
            ["index": $0, "message": $0 == 0 ? "Item 0: title must be a non-empty string." : "Bad date."]
        }
        let failure = RemindersService.importFailure(errors, total: 20)
        XCTAssertEqual(failure.code, "invalid_import")
        XCTAssertTrue(
            failure.message.hasPrefix("Nothing was imported. 12 of 20 items have a problem: Item 0: title"),
            failure.message
        )
        XCTAssertTrue(failure.message.hasSuffix("Item 9: Bad date. And 2 more."), failure.message)
    }

    func testCreatedSubtasksAreNamedByIdentifier() throws {
        let result = RemindersService.addingSubtasks(
            [(identifier: id1, title: "Milk"), (identifier: id2, title: "Milk")],
            into: .object(["title": .string("Shop"), "partial": .object([:])])
        ).objectValue
        XCTAssertEqual(
            result?["subtasks"]?.arrayValue?.map { $0.objectValue?["identifier"] },
            [.string(id1), .string(id2)]
        )
        XCTAssertNotNil(result?["partial"])
    }

    func testPrivateMessagingResolution() async throws {
        let lookup: RemindersPrivate.MessagingLookup = { _ in
            [.init(identifier: "c1", name: "Ada Lovelace", phones: ["+1 555 0100"], emails: [])]
        }
        let parsed = try await fields(
            ["messaging_contact": .array([.string("ada@example.com"), .string("Ada Lovelace")])],
            lookup: lookup
        )
        XCTAssertEqual(parsed.messaging?.phones, ["+1 555 0100"])
        XCTAssertEqual(parsed.messaging?.emails, ["ada@example.com"])
        await assertFieldsFail(
            ["messaging_contact": .array([.string("Ada Lovelace")]), "clear_messaging_contact": .bool(true)],
            code: "invalid_arguments",
            isUpdate: true,
            reminderID: id1
        )
    }
}
