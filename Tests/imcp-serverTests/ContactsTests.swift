import Contacts
import Foundation
import MCP
import Ontology
import XCTest
import os

final class ContactsTests: XCTestCase {
    func testNotedContactScriptCompiles() throws {
        let script = try XCTUnwrap(NSAppleScript(source: NotedContactSave.scriptSource))
        var errorInfo: NSDictionary?
        XCTAssertTrue(script.compileAndReturnError(&errorInfo), String(describing: errorInfo))
    }

    /// Removing entries first would lose them if a new one couldn't be added.
    func testNotedContactScriptAddsBeforeItRemoves() throws {
        let source = NotedContactSave.scriptSource
        let lastAdded = try XCTUnwrap(source.range(of: "make new", options: .backwards))
        let firstRemoved = try XCTUnwrap(source.range(of: "then delete"))
        XCTAssertLessThan(lastAdded.lowerBound, firstRemoved.lowerBound)
    }

    /// Contacts.app rewrites only what the call really changed, so a value that is null leaves the card alone.
    func testOnlyEditedPropertiesAreSaved() throws {
        let contact = CNMutableContact()
        let address = CNMutablePostalAddress()
        address.city = "Montpelier"
        address.subLocality = "Downtown"
        contact.postalAddresses = [CNLabeledValue(label: CNLabelHome, value: address)]

        let edited = try contact.populate(from: [
            "identifier": "id",
            "jobTitle": "Editor",
            "phoneNumbers": ["mobile": "+1-202-555-0100"],
            "postalAddresses": .null,
        ])
        XCTAssertEqual(edited, ["jobTitle", "phoneNumbers"])
        XCTAssertEqual(contact.postalAddresses.first?.value.subLocality, "Downtown")

        // Each list has its flag before its labels and values.
        let parameters = NotedContactSave.Request(contact, fields: edited).subroutine.parameters
        let flags = parameters.compactMap { if case .boolean(let flag) = $0 { flag } else { nil } }
        XCTAssertEqual(flags, [false, false, false, true, true, false, false, false])
    }

    func testUpdatingOneLabelKeepsTheOthers() throws {
        let contact = CNMutableContact()
        contact.phoneNumbers = [
            CNLabeledValue(label: CNLabelPhoneNumberiPhone, value: CNPhoneNumber(stringValue: "+1-202-555-0100")),
            CNLabeledValue(label: CNLabelWork, value: CNPhoneNumber(stringValue: "+1-202-555-0101")),
        ]
        contact.emailAddresses = [CNLabeledValue(label: CNLabelHome, value: "a@example.com")]

        let edited = try contact.populate(from: [
            "phoneNumbers": ["work": "+1-202-555-0199", "mobile": "+1-202-555-0102"]
        ])
        XCTAssertEqual(edited, ["phoneNumbers"])
        XCTAssertEqual(
            contact.phoneNumbers.map(\.label),
            [CNLabelPhoneNumberiPhone, CNLabelWork, CNLabelPhoneNumberMobile]
        )
        XCTAssertEqual(contact.phoneNumbers[1].value.stringValue, "+1-202-555-0199")

        _ = try contact.populate(from: ["phoneNumbers": ["iPhone": ""], "emailAddresses": ["home": "b@example.com"]])
        XCTAssertEqual(contact.phoneNumbers.map(\.label), [CNLabelWork, CNLabelPhoneNumberMobile])
        XCTAssertEqual(contact.emailAddresses.map { $0.value as String }, ["b@example.com"])
    }

    /// One value for a label that two entries have would delete one of them unasked (#138).
    func testSeveralEntriesWithOneLabelAreKept() throws {
        let contact = CNMutableContact()
        func numbers() -> [String] { contact.phoneNumbers.map(\.value.stringValue) }
        try contact.populate(from: ["phoneNumbers": ["work": ["+1-202-555-0100", "+1-202-555-0101"], "home": "1"]])
        XCTAssertEqual(contact.phoneNumbers.map(\.label), [CNLabelHome, CNLabelWork, CNLabelWork])

        XCTAssertThrowsError(try contact.populate(from: ["phoneNumbers": ["work": "+1-202-555-0199"]])) { error in
            XCTAssertEqual(
                error as? ContactLabelError,
                .shared(label: "work", values: ["+1-202-555-0100", "+1-202-555-0101"])
            )
        }
        XCTAssertEqual(numbers(), ["1", "+1-202-555-0100", "+1-202-555-0101"])

        try contact.populate(from: ["phoneNumbers": ["work": ["+1-202-555-0101", "+1-202-555-0199"]]])
        XCTAssertEqual(numbers(), ["1", "+1-202-555-0101", "+1-202-555-0199"])
        // A list with a value of the wrong type is refused, and an empty value removes the label.
        XCTAssertThrowsError(try contact.populate(from: ["phoneNumbers": ["work": ["2", 3]]]))
        XCTAssertEqual(numbers().count, 3)
        try contact.populate(from: ["phoneNumbers": ["work": ""]])
        XCTAssertEqual(numbers(), ["1"])
        XCTAssertThrowsError(try contact.populate(from: ["phoneNumbers": ["Work": "2", "work": "3"]]))
    }

    /// A value that was skipped would leave out part of what was asked without a word (#148).
    func testAValueThatCannotBeUsedIsAnError() throws {
        let cases: [(name: String, value: Value, message: String)] = [
            ("givenName", 5, "givenName has the wrong type"),
            ("note", "Met in May", "unknown property \"note\""),
            ("phoneNumbers", "408-555-0100", "phoneNumbers must be an object"),
            ("phoneNumbers", ["mobile": 4_085_550_100], "phoneNumbers.mobile must be a string"),
            ("phoneNumbers", ["mobile": .null], "phoneNumbers.mobile must be a string"),
            ("emailAddresses", ["home": ["a@example.com", true]], "emailAddresses.home must be a string"),
            ("postalAddresses", ["home": "1 Main St"], "postalAddresses.home must be an object"),
            ("postalAddresses", ["home": ["postalCode": 97201]], "postalAddresses.home.postalCode must be a string"),
            ("postalAddresses", ["home": ["street": "2 Main St", "zip": "97201"]], "unknown field \"zip\""),
            ("postalAddresses", ["home": ["street": .null]], "at least one of"),
            (
                "postalAddresses", ["home": ["street": "2 Main St", "streetAddress": "3 Main St"]],
                "different values for street and streetAddress"
            ),
            ("birthday", "1990-04-15", "birthday must be an object"),
            ("birthday", ["day": 15], "birthday.month must be an integer"),
            ("birthday", ["day": 15, "month": 4, "year": "1990"], "birthday.year must be an integer"),
        ]
        for (name, value, message) in cases {
            XCTAssertThrowsError(try CNMutableContact().populate(from: [name: value]), message) {
                XCTAssertTrue($0.localizedDescription.contains(message), $0.localizedDescription)
            }
        }
        let contact = CNMutableContact()
        XCTAssertEqual(try contact.populate(from: ["birthday": ["day": 15, "month": 4, "year": .null]]), ["birthday"])
        XCTAssertEqual(contact.birthday?.month, 4)
        XCTAssertNil(contact.birthday?.year)
    }

    func testSearchKeepsTheContactsThatEveryFilterFinds() {
        let (a, b, c) = (CNMutableContact(), CNMutableContact(), CNMutableContact())
        XCTAssertEqual(ContactsService.contactsInEveryResult([[a, b, c], [c, a]]), [a, c])
        XCTAssertEqual(ContactsService.contactsInEveryResult([[a, b, c], [c, a], [c]]), [c])
        XCTAssertEqual(ContactsService.contactsInEveryResult([[b, a]]), [b, a])
        XCTAssertEqual(ContactsService.contactsInEveryResult([[a], []]), [])
    }

    func testACardsAddressCanBeSentBackUnchanged() throws {
        let address = CNMutablePostalAddress()
        address.street = "1 Main St"
        address.city = "Portland"
        address.state = "OR"
        address.postalCode = "97201"
        address.country = "United States"
        let contact = CNMutableContact()
        contact.givenName = "Avery"
        contact.postalAddresses = [CNLabeledValue(label: CNLabelHome, value: address)]
        let card = try JSONDecoder().decode(Value.self, from: JSONEncoder().encode(ContactCard(contact)))
        let sent = try XCTUnwrap(card.objectValue?["address"]?.arrayValue?.first)
        XCTAssertEqual(sent.objectValue?["addressLocality"], "Portland")

        try contact.populate(from: ["postalAddresses": ["home": sent]])
        XCTAssertEqual(contact.postalAddresses.map(\.label), [CNLabelHome])
        XCTAssertEqual(contact.postalAddresses.first?.value, address)
    }

    /// An update waits for the one before it, including the part that Contacts.app saves.
    func testUpdatesRunOneAtATime() async {
        let updates = SerialOperations()
        let log = OSAllocatedUnfairLock(initialState: [String]())
        await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0 ..< 5 {
                group.addTask {
                    try await updates.run {
                        log.withLock { $0.append("start \(index)") }
                        try await Task.sleep(for: .milliseconds(5))
                        log.withLock { $0.append("end \(index)") }
                        if index == 2 { throw CocoaError(.fileNoSuchFile) }
                    }
                }
            }
            while await group.nextResult() != nil {}
        }
        let entries = log.withLock { $0 }
        XCTAssertEqual(entries.count, 10)
        for pair in stride(from: 0, to: entries.count, by: 2) {
            XCTAssertEqual(
                entries[pair].replacingOccurrences(of: "start", with: "end"),
                entries[pair + 1]
            )
        }
    }

    // MARK: - Cards
    func testPersonKeepsItsExistingJSON() throws {
        let contact = CNMutableContact()
        contact.givenName = "Avery"
        contact.familyName = "Chen"
        contact.organizationName = "Oak Clinic"

        let person = try XCTUnwrap(Person(contact))
        XCTAssertEqual(try json(ContactCard(contact)) as NSDictionary, try json(person) as NSDictionary)
        XCTAssertEqual(
            try json(ContactCard.graph(from: [contact], limit: 1)) as NSDictionary,
            try json(JSONLDGraph([person])) as NSDictionary
        )
    }

    func testCompanyCardWithFamilyNameIsAPerson() throws {
        let contact = CNMutableContact()
        contact.contactType = .organization
        contact.familyName = "Chen"
        contact.organizationName = "Oak Clinic"

        let card = try json(ContactCard(contact))
        XCTAssertEqual(card["@type"] as? String, "Person")
        XCTAssertEqual(card["@id"] as? String, contact.identifier)
        XCTAssertEqual(card["familyName"] as? String, "Chen")
        XCTAssertEqual((card["worksFor"] as? [String: String])?["name"], "Oak Clinic")
        XCTAssertEqual(contact.contactType, .organization)
    }

    func testCompanyOnlyCardIsAnOrganization() throws {
        let contact = CNMutableContact()
        contact.contactType = .organization
        contact.organizationName = "Oak Clinic"
        contact.phoneNumbers = [
            CNLabeledValue(label: CNLabelWork, value: CNPhoneNumber(stringValue: "+1-202-555-0100"))
        ]
        contact.emailAddresses = [
            CNLabeledValue(label: CNLabelWork, value: "desk@example.com" as NSString)
        ]

        let card = try json(ContactCard(contact))
        XCTAssertEqual(card["@context"] as? String, "https://schema.org")
        XCTAssertEqual(card["@type"] as? String, "Organization")
        XCTAssertEqual(card["@id"] as? String, contact.identifier)
        XCTAssertEqual(card["name"] as? String, "Oak Clinic")
        XCTAssertEqual(card["telephone"] as? [String], ["+1-202-555-0100"])
        XCTAssertEqual(card["email"] as? [String], ["desk@example.com"])
    }

    func testMixedGraphKeepsCardOrderAndTypesWhenPaged() throws {
        let person = CNMutableContact()
        person.givenName = "Avery"
        let organization = CNMutableContact()
        organization.contactType = .organization
        organization.organizationName = "Oak Clinic"
        let namedCompany = CNMutableContact()
        namedCompany.contactType = .organization
        namedCompany.givenName = "Robin"
        namedCompany.organizationName = "Pine Clinic"
        let contacts = [person, organization, namedCompany]

        let graph = try json(ContactCard.graph(from: contacts, limit: contacts.count))
        let cards = try XCTUnwrap(graph["@graph"] as? [[String: Any]])
        XCTAssertEqual(graph["@context"] as? String, "https://schema.org")
        XCTAssertEqual(cards.map { $0["@id"] as? String }, contacts.map(\.identifier))
        XCTAssertEqual(cards.map { $0["@type"] as? String }, ["Person", "Organization", "Person"])
        XCTAssertTrue(cards.allSatisfy { $0["@context"] == nil })
        XCTAssertEqual(cards.last?["worksFor"] as? [String: String], ["name": "Pine Clinic"])

        let page = try json(ContactCard.graph(from: contacts, offset: 1, limit: 1))
        let pageCards = try XCTUnwrap(page["@graph"] as? [[String: Any]])
        XCTAssertEqual(pageCards.map { $0["@id"] as? String }, [organization.identifier])
        XCTAssertEqual(pageCards.map { $0["@type"] as? String }, ["Organization"])
    }

    private func json(_ value: some Encodable) throws -> [String: Any] {
        let encoder = JSONEncoder()
        encoder.userInfo[JSONLD.omitsNestedTypesKey] = true
        let data = try encoder.encode(value)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}
