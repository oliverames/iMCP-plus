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

extension CNMutableContact {
    private enum LabeledChange<Item> {
        case set(Item)
        case removed
        /// A value of the wrong type.
        case ignored
    }

    /// `current` with the entries that `given` names by label replaced, added, or removed.
    /// Entries with other labels stay. Returns nil when `given` changes nothing.
    private static func merging<Item: NSCopying & NSSecureCoding>(
        _ given: [String: Value],
        into current: [CNLabeledValue<Item>],
        _ change: (Value) -> LabeledChange<Item>
    ) -> [CNLabeledValue<Item>]? {
        var result = current
        var isChanged = false
        for (name, value) in given.sorted(by: { $0.key < $1.key }) {
            let label = CNContactLabel.from(string: name)
            func hasLabel(_ entry: CNLabeledValue<Item>) -> Bool {
                guard let existing = entry.label else { return false }
                return existing.caseInsensitiveCompare(label) == .orderedSame
                    || CNLabeledValue<Item>.localizedString(forLabel: existing).caseInsensitiveCompare(name)
                        == .orderedSame
            }
            switch change(value) {
            case .ignored: continue
            case .removed: result.removeAll(where: hasLabel)
            case .set(let item):
                let index = result.firstIndex(where: hasLabel)
                let entry = CNLabeledValue(label: index.flatMap { result[$0].label } ?? label, value: item)
                result.removeAll(where: hasLabel)
                result.insert(entry, at: min(index ?? result.count, result.count))
            }
            isChanged = true
        }
        return isChanged ? result : nil
    }

    /// Populate a contact from provided arguments dictionary
    /// Sets the properties that `arguments` gives a usable value for, and returns their names.
    /// A value of the wrong type changes nothing.
    @discardableResult
    func populate(from arguments: [String: Value]) -> Set<String> {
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
        if case let .object(phoneNumbers) = arguments["phoneNumbers"],
            let merged = Self.merging(
                phoneNumbers,
                into: self.phoneNumbers,
                { value in
                    guard case let .string(text) = value else { return .ignored }
                    return text.isEmpty ? .removed : .set(CNPhoneNumber(stringValue: text))
                }
            )
        {
            self.phoneNumbers = merged
            edited.insert("phoneNumbers")
        }

        if case let .object(emailAddresses) = arguments["emailAddresses"],
            let merged = Self.merging(
                emailAddresses,
                into: self.emailAddresses,
                { value in
                    guard case let .string(text) = value else { return .ignored }
                    return text.isEmpty ? .removed : .set(text as NSString)
                }
            )
        {
            self.emailAddresses = merged
            edited.insert("emailAddresses")
        }

        if case let .object(postalAddresses) = arguments["postalAddresses"],
            let merged = Self.merging(
                postalAddresses,
                into: self.postalAddresses,
                { value in
                    guard case let .object(parts) = value else { return .ignored }
                    guard !parts.isEmpty else { return .removed }
                    let address = CNMutablePostalAddress()
                    if case let .string(street) = parts["street"] { address.street = street }
                    if case let .string(city) = parts["city"] { address.city = city }
                    if case let .string(state) = parts["state"] { address.state = state }
                    if case let .string(postalCode) = parts["postalCode"] { address.postalCode = postalCode }
                    if case let .string(country) = parts["country"] { address.country = country }
                    return .set(address)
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
