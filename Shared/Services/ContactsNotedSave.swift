import Contacts
import Foundation

#if os(macOS)
    import AddressBook
#endif

/// Saves a card that Contacts refuses to save.
///
/// A card with a note fails `CNSaveRequest` with Cocoa error 134092 in an app without Apple's
/// `com.apple.developer.contacts.notes` entitlement, even when the note isn't read or changed.
/// The older AddressBook framework saves the same card under the same Contacts permission.
enum NotedContactSave {
    static func isNeeded(for error: NSError) -> Bool {
        #if os(macOS)
            return error.domain == NSCocoaErrorDomain && error.code == 134092
        #else
            return false
        #endif
    }

    /// Writes the properties named in `fields` from `contact` to the card with its identifier.
    static func save(_ contact: CNContact, fields: Set<String>) throws {
        #if os(macOS)
            guard let book = ABAddressBook.shared(),
                let person = book.record(forUniqueId: contact.identifier) as? ABPerson
            else {
                throw failure("the card wasn't found in AddressBook")
            }

            func set(_ value: Any, _ property: String) throws {
                guard person.setValue(value, forProperty: property) else {
                    throw failure("AddressBook refused \(property)")
                }
            }
            func multiValue<T>(_ values: [CNLabeledValue<T>], _ convert: (T) -> Any) -> ABMutableMultiValue {
                let result = ABMutableMultiValue()
                for value in values {
                    _ = result.add(convert(value.value), withLabel: value.label ?? kABOtherLabel)
                }
                return result
            }

            if fields.contains("givenName") { try set(contact.givenName, kABFirstNameProperty) }
            if fields.contains("familyName") { try set(contact.familyName, kABLastNameProperty) }
            if fields.contains("organizationName") { try set(contact.organizationName, kABOrganizationProperty) }
            if fields.contains("jobTitle") { try set(contact.jobTitle, kABJobTitleProperty) }
            if fields.contains("phoneNumbers") {
                try set(multiValue(contact.phoneNumbers) { $0.stringValue }, kABPhoneProperty)
            }
            if fields.contains("emailAddresses") {
                try set(multiValue(contact.emailAddresses) { $0 as String }, kABEmailProperty)
            }
            if fields.contains("postalAddresses") {
                let addresses = multiValue(contact.postalAddresses) { address in
                    [
                        kABAddressStreetKey: address.street,
                        kABAddressCityKey: address.city,
                        kABAddressStateKey: address.state,
                        kABAddressZIPKey: address.postalCode,
                        kABAddressCountryKey: address.country,
                    ].filter { !$0.value.isEmpty }
                }
                try set(addresses, kABAddressProperty)
            }
            if fields.contains("birthday"), let birthday = contact.birthday {
                try set(birthday, kABBirthdayComponentsProperty)
            }
            try book.saveAndReturnError()
        #endif
    }

    private static func failure(_ reason: String) -> NSError {
        NSError(
            domain: "ContactsService",
            code: 3,
            userInfo: [
                NSLocalizedDescriptionKey:
                    "Contacts couldn't save this card, which has a note: \(reason). Nothing was changed."
            ]
        )
    }
}
