---
name: imcp-calendar-contacts
description: Read and change Calendar events and Contacts on the Mac. Use when the user asks what is on the calendar, to add or move an event, or to look up a contact on the Mac.
---

# Mac Calendar and Contacts

- Read events with Calendar Events, giving the start and end of the days asked about. List calendars with Run Tool `calendars_list`.
- Add an event with Create iMCP+ Event. Change one with Run Tool `events_update` (pass occurrence and span for a recurring event); delete with `events_delete` after confirming.
- A person the user names is a Contact you can find yourself, with their phone numbers and email addresses. To text them from the Mac, use Message Contact. The user's own card is Run Tool `contacts_me`.
- Confirm before deleting or moving an event.
