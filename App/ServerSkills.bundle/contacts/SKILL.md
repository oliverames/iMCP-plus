---
name: contacts
description: Look up, add and update cards in Apple Contacts with iMCP+. Use it to find a phone number, email or address, to get the user's own details, or to add or correct a contact.
---

# Contacts

| Task | Tool |
|---|---|
| The user's own card | `contacts_me` |
| Find someone by name, phone or email | `contacts_search` |
| Go through the address book | `contacts_list` with `limit` and `offset` |
| Add a card | `contacts_create` |
| Change a card | `contacts_update` |

- Call `contacts_me` for any question that needs the user's own name, address, phone number or email.
- Search before you create, so that a person doesn't get two cards. Try the phone number or email as well as the name.
- When several cards match, show them and ask. Don't guess which person the user means, above all before a message or a call.
- `contacts_list` returns every card unless you pass `limit`.
- `contacts_update` changes only the properties that you pass. Pass the `identifier` from a fresh search.
- Phone numbers, emails and postal addresses change by label. A new `work` number replaces every number labeled work and leaves the rest alone. An empty string, or an empty object for a postal address, removes that label. When a card has two entries with the same label, tell the user before you replace them.
- A card with a note is saved through Contacts, one update at a time. If that stops partway, the error says so: read the card before you try again.
- A new card goes to the account that Contacts uses by default. The tool can't choose another.
- iMCP+ can't read or change contact notes, set photos, or delete a card. The user does those in Contacts.
