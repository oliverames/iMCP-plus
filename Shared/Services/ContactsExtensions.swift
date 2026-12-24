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
        item: (Value) -> Item?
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
            let items = values.filter { !isEmpty($0) }.compactMap(item)
            // A value of the wrong type changes nothing.
            guard items.count == values.count(where: { !isEmpty($0) }) else { continue }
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

    /// Populate a contact from provided arguments dictionary
    /// Sets the properties that `arguments` gives a usable value for, and returns their names.
    /// A value of the wrong type changes nothing.
    @discardableResult
    func populate(from arguments: [String: Value]) throws -> Set<String> {
        var edited: Set<String> = []

        // Set given name
        if case let .string(givenName) = arguments["givenName"] {
            self.givenName = givenName
            edited.insert("givenName")
        }

        // Set family name
        if case let .string(familyName) = arguments["familyName"] {
            self.familyName = familyName
            edited.insert("familyName")
        }

        // Set organization name
        if case let .string(organizationName) = arguments["organizationName"] {
            self.organizationName = organizationName
            edited.insert("organizationName")
        }

        // Set job title
        if case let .string(jobTitle) = arguments["jobTitle"] {
            self.jobTitle = jobTitle
            edited.insert("jobTitle")
        }

        // Phone numbers, email addresses and postal addresses change by label, so that an update that gives one
        // doesn't delete the others.
        let isEmptyText = { (value: Value) in value.stringValue?.isEmpty == true }
        if case let .object(phoneNumbers) = arguments["phoneNumbers"],
            let merged = try Self.merging(
                phoneNumbers,
                into: self.phoneNumbers,
                describe: \.stringValue,
                isEmpty: isEmptyText,
                item: { $0.stringValue.map(CNPhoneNumber.init(stringValue:)) }
            )
        {
            self.phoneNumbers = merged
            edited.insert("phoneNumbers")
        }

        if case let .object(emailAddresses) = arguments["emailAddresses"],
            let merged = try Self.merging(
                emailAddresses,
                into: self.emailAddresses,
                describe: { $0 as String },
                isEmpty: isEmptyText,
                item: { $0.stringValue.map { $0 as NSString } }
            )
        {
            self.emailAddresses = merged
            edited.insert("emailAddresses")
        }

        if case let .object(postalAddresses) = arguments["postalAddresses"],
            let merged = try Self.merging(
                postalAddresses,
                into: self.postalAddresses,
                describe: {
                    CNPostalAddressFormatter.string(from: $0, style: .mailingAddress)
                        .replacingOccurrences(of: "\n", with: ", ")
                },
                isEmpty: { $0.objectValue?.isEmpty == true },
                item: { value in
                    guard case let .object(parts) = value else { return nil }
                    let address = CNMutablePostalAddress()
                    if case let .string(street) = parts["street"] { address.street = street }
                    if case let .string(city) = parts["city"] { address.city = city }
                    if case let .string(state) = parts["state"] { address.state = state }
                    if case let .string(postalCode) = parts["postalCode"] { address.postalCode = postalCode }
                    if case let .string(country) = parts["country"] { address.country = country }
                    return address
                }
            )
        {
            self.postalAddresses = merged
            edited.insert("postalAddresses")
        }

        // Set birthday
        if case let .object(birthdayData) = arguments["birthday"],
            case let .int(day) = birthdayData["day"],
            case let .int(month) = birthdayData["month"]
        {
            var dateComponents = DateComponents()
            dateComponents.day = day
            dateComponents.month = month

            if case let .int(year) = birthdayData["year"] {
                dateComponents.year = year
            }

            self.birthday = dateComponents
            edited.insert("birthday")
        }

        return edited
    }
}
