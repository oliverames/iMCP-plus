---
name: calendar
description: Read, create, change and delete events in Apple Calendar with iMCP+. Use it for questions about the user's schedule, for adding or moving an event, and for changing one occurrence of a repeating event.
---

# Calendar

## Which tool

| Task | Tool |
|---|---|
| See the calendars, and which can be changed | `calendars_list` |
| Read events | `events_fetch` |
| Add an event | `events_create` |
| Change or move an event | `events_update` |
| Delete an event | `events_delete` |

## Read

- Pass `start` and `end`. Without them, `events_fetch` starts now and covers one week, or one day when `start` is a date without a time.
- Times without a time zone are in the Mac's time zone.
- `query` searches titles and locations.
- iMCP+ shows only the calendars that the user chose. If one is missing, say so rather than concluding that there are no events.

## Create and change

- Look for the event first, so that you don't add it twice.
- Two calendars can have the same title. Pass `calendarIdentifier` from `calendars_list` to choose one.
- `writeAccess` in `calendars_list` says what can change: every event, only events that iMCP+ created, or nothing.
- `events_update` keeps what you leave out. To move an event and keep its length, pass both `start` and `end`. Null clears the title, location, notes, URL or alarms.
- An alarm with an `emailAddress` can send the event to that address, so the user approves it in a window on the Mac. Add one only when they ask for it.
- Read the same dates again with `events_fetch` to confirm.

## Repeating events

Every occurrence has the same identifier, so say which one you mean. Pass `occurrence` to `events_update`, or `start` to `events_delete`, with that occurrence's start date. `span` is `thisEvent`, the default, or `futureEvents`. Ask the user which they want if it isn't clear.

## Limits

- There are no tools to answer invitations, invite people, or create calendars. Don't promise an invitation.
- Delete only when the user asks. For a repeating event, say how many occurrences it affects.
