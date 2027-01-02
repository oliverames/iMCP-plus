import Contacts
import Ontology

/// Helper for working with contact label constants
enum CNContactLabel {
    static func from(string: String) -> String {
        switch string.lowercased() {
        case "mobile": return CNLabelPhoneNumberMobile
        case "work": return CNLabelWork
        case "home": return CNLabelHome
        default: return string
        }
    }

    static var allPhoneLabels: [String] {
        return [CNLabelPhoneNumberMobile, CNLabelWork, CNLabelHome]
    }

    static var allEmailLabels: [String] {
        return [CNLabelWork, CNLabelHome]
    }

    static var allAddressLabels: [String] {
        return [CNLabelWork, CNLabelHome]
    }
}

/// Why a contact can't be changed as asked. Nothing is changed then.
enum ContactLabelError: ClientReadableError, CustomStringConvertible, Equatable {
    /// One value was given for a label that several entries have.
    case shared(label: String, values: [String])
    /// Two of the given names are the same label.
    case repeated(String)

    var errorDescription: String? {
        switch self {
        case .shared(let label, let values):
            "The contact has \(values.count) entries labeled \(label): \(values.joined(separator: "; ")). One value would replace them all, so nothing was changed. Give a list with every value that \(label) should have."
        case .repeated(let label):
            "The label \(label) was given twice, so nothing was changed. Give it once, with a list of its values."
        }
    }

    var description: String { errorDescription! }
}

extension CNMutableContact {
    /// `current` with the entries that `given` names by label replaced, added, or removed.
    /// Entries with other labels stay. Returns nil when `given` changes nothing.
    ///
    /// A list gives a label all of its entries. One value is refused when several entries have the label,
    /// because it would delete the others. An empty value or list removes the label.
    private static func merging<Item: NSCopying & NSSecureCoding>(
        _ given: [String: Value],
        into current: [CNLabeledValue<Item>],
        describe: (Item) -> String,
        isEmpty: (Value) -> Bool,
        item: (_ value: Value, _ label: String) throws -> Item
    ) throws -> [CNLabeledValue<Item>]? {
        var result = current
        var isChanged = false
        var seen: Set<String> = []
        for (name, value) in given.sorted(by: { $0.key < $1.key }) {
            let label = CNContactLabel.from(string: name)
            func hasLabel(_ entry: CNLabeledValue<Item>) -> Bool {
                guard let existing = entry.label else { return false }
                return existing.caseInsensitiveCompare(label) == .orderedSame
                    || CNLabeledValue<Item>.localizedString(forLabel: existing).caseInsensitiveCompare(name)
                        == .orderedSame
            }
            let values = value.arrayValue ?? [value]
            let items = try values.filter { !isEmpty($0) }.map { try item($0, name) }
            guard seen.insert(label.lowercased()).inserted else { throw ContactLabelError.repeated(name) }
            let existing = current.filter(hasLabel)
            if value.arrayValue == nil, !items.isEmpty, existing.count > 1 {
                throw ContactLabelError.shared(label: name, values: existing.map { describe($0.value) })
            }
            let index = result.firstIndex(where: hasLabel)
            let storedLabel = index.flatMap { result[$0].label } ?? label
            result.removeAll(where: hasLabel)
            result.insert(
                contentsOf: items.map { CNLabeledValue(label: storedLabel, value: $0) },
                at: min(index ?? result.count, result.count)
            )
            isChanged = true
        }
        return isChanged ? result : nil
    }

    /// The names of the arguments that ``populate(from:)`` reads.
    private static let argumentNames: Set<String> = [
        "givenName", "familyName", "organizationName", "jobTitle", "phoneNumbers", "emailAddresses",
        "postalAddresses", "birthday",
    ]

    /// Sets the properties that `arguments` gives, and returns their names. A null argument counts as absent.
    /// - Throws: An error that names the first value that can't be used, so that no part of what was asked is left out
    ///   without a word. Don't save the contact then: some of its properties can have changed.
    @discardableResult
    func populate(from arguments: [String: Value]) throws -> Set<String> {
        try arguments.rejectUnknownKeys(allowed: Self.argumentNames.union(["identifier"]))
        var edited: Set<String> = []

        let names: [(String, ReferenceWritableKeyPath<CNMutableContact, String>)] = [
            ("givenName", \.givenName), ("familyName", \.familyName),
            ("organizationName", \.organizationName), ("jobTitle", \.jobTitle),
        ]
        for (name, property) in names {
            guard let text = try arguments.string(name) else { continue }
            self[keyPath: property] = text
            edited.insert(name)
        }

        // Phone numbers, email addresses and postal addresses change by label, so that an update that gives one
        // doesn't delete the others.
        let isEmptyText = { (value: Value) in value.stringValue?.isEmpty == true }
        let phoneForm =
            #"an object with a string or a list of strings for each label, such as {"mobile": "408-555-0100"}"#
        if let phoneNumbers = try Self.object("phoneNumbers", in: arguments, form: phoneForm),
            let merged = try Self.merging(
                phoneNumbers,
                into: self.phoneNumbers,
                describe: \.stringValue,
                isEmpty: isEmptyText,
                item: { value, label in
                    CNPhoneNumber(stringValue: try Self.text(value, at: "phoneNumbers.\(label)", form: phoneForm))
                }
            )
        {
            self.phoneNumbers = merged
            edited.insert("phoneNumbers")
        }

        let emailForm =
            #"an object with a string or a list of strings for each label, such as {"work": "name@example.com"}"#
        if let emailAddresses = try Self.object("emailAddresses", in: arguments, form: emailForm),
            let merged = try Self.merging(
                emailAddresses,
                into: self.emailAddresses,
                describe: { $0 as String },
                isEmpty: isEmptyText,
                item: { value, label in
                    try Self.text(value, at: "emailAddresses.\(label)", form: emailForm) as NSString
                }
            )
        {
            self.emailAddresses = merged
            edited.insert("emailAddresses")
        }

        let addressForm = #"an object with an address for each label, such as {"home": {"street": "1 Main St"}}"#
        if let postalAddresses = try Self.object("postalAddresses", in: arguments, form: addressForm),
            let merged = try Self.merging(
                postalAddresses,
                into: self.postalAddresses,
                describe: {
                    CNPostalAddressFormatter.string(from: $0, style: .mailingAddress)
                        .replacingOccurrences(of: "\n", with: ", ")
                },
                isEmpty: { $0.objectValue?.isEmpty == true },
                item: { try Self.postalAddress(from: $0, label: $1) }
            )
        {
            self.postalAddresses = merged
            edited.insert("postalAddresses")
        }

        let birthdayForm =
            #"an object with integers for day, month, and an optional year, such as {"day": 15, "month": 4}"#
        if let birthday = try Self.object("birthday", in: arguments, form: birthdayForm) {
            var components = DateComponents()
            for (key, property) in [("day", \DateComponents.day), ("month", \.month), ("year", \.year)] {
                let value = birthday[key] ?? .null
                if key == "year", value.isNull { continue }
                guard let number = value.intValue ?? value.doubleValue.flatMap(Int.init(exactly:)) else {
                    throw ArgumentError.invalid("birthday.\(key) must be an integer; birthday is \(birthdayForm)")
                }
                components[keyPath: property] = number
            }
            self.birthday = components
            edited.insert("birthday")
        }

        return edited
    }

    private static func object(
        _ name: String,
        in arguments: [String: Value],
        form: String
    ) throws -> [String: Value]? {
        guard let value = arguments[name], !value.isNull else { return nil }
        guard let object = value.objectValue else { throw ArgumentError.invalid("\(name) must be \(form)") }
        return object
    }

    private static func text(_ value: Value, at path: String, form: String) throws -> String {
        guard let text = value.stringValue else {
            throw ArgumentError.invalid("\(path) must be a string; \(path.prefix { $0 != "." }) is \(form)")
        }
        return text
    }

    /// The fields of an address argument, and the name of each in the contact cards that the tools return.
    private static let addressFields:
        [(name: String, cardName: String, property: ReferenceWritableKeyPath<CNMutablePostalAddress, String>)] = [
            ("street", "streetAddress", \.street),
            ("city", "addressLocality", \.city),
            ("state", "addressRegion", \.state),
            ("postalCode", "postalCode", \.postalCode),
            ("country", "addressCountry", \.country),
        ]

    /// Reads one address, which can have the field names of a contact card,
    /// so that a client can send back an address that it got.
    /// - Throws: An error if the address has a field that would be lost, or has none at all.
    private static func postalAddress(from value: Value, label: String) throws -> CNPostalAddress {
        let path = "postalAddresses.\(label)"
        let accepted =
            "the fields street, city, state, postalCode, and country, or streetAddress, addressLocality, addressRegion, postalCode, and addressCountry as in a contact card"
        guard let fields = value.objectValue else {
            throw ArgumentError.invalid("\(path) must be an object with \(accepted)")
        }

        let address = CNMutablePostalAddress()
        var names: [String: String] = [:]
        for (key, value) in fields.sorted(by: { $0.key < $1.key }) {
            // A card names the type of each of its objects.
            if key == "@type" { continue }
            guard let field = addressFields.first(where: { $0.name == key || $0.cardName == key }) else {
                throw ArgumentError.invalid("\(path) has an unknown field \"\(key)\"; an address has \(accepted)")
            }
            if value.isNull { continue }
            guard let text = value.stringValue else {
                throw ArgumentError.invalid("\(path).\(key) must be a string")
            }
            if let other = names.updateValue(key, forKey: field.name), address[keyPath: field.property] != text {
                throw ArgumentError.invalid(
                    "\(path) has different values for \(other) and \(key), which are the same field"
                )
            }
            address[keyPath: field.property] = text
        }
        guard !names.isEmpty else {
            throw ArgumentError.invalid("\(path) must have at least one of \(accepted)")
        }
        if addressFields.allSatisfy({ address[keyPath: $0.property].allSatisfy(\.isWhitespace) }) {
            throw ArgumentError.invalid("\(path) is empty. To remove a label, send an empty object, {}.")
        }
        return address
    }
}
