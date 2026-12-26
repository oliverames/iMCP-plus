# Calendar, Reminders and Mail settings

Part of the [iMCP+ documentation](../README.md).

### Choose which calendars clients can see

By default, iMCP+ shares all of your calendars.
To share only some,
click <img style="display: inline" width="20" height="16" src="/Assets/icon.svg" />
\> "Settings", click Calendar in the sidebar,
and then turn off the calendars to keep private.
Click an account to show its calendars;
each account says how many of its calendars are on.

Clients can't list, search, or create events in a calendar that you turn off,
and they can't change or delete its events.
A request that names such a calendar returns an error that says so.
"Show new calendars automatically", below the list of calendars,
controls what happens to calendars you add later:
when it's off, iMCP+ keeps new calendars private until you turn them on.

### Choose which reminder lists clients can see

By default, iMCP+ shares all of your reminder lists.
To share only some,
click <img style="display: inline" width="20" height="16" src="/Assets/icon.svg" />
\> "Settings", click Reminders in the sidebar,
and then turn off the lists to keep private.
It works like the calendar choice above.

Clients can't list, fetch, or search the reminders in a list that you turn off,
and they can't create, change, move, complete, or delete reminders in it
or rename, change, or delete the list.
A request that names such a list or one of its reminders returns an error that says so.
"Show new lists automatically", below the lists,
controls what happens to lists you add later:
when it's off, iMCP+ keeps new lists private until you turn them on,
except a list that a client creates itself.
The private Reminders tools follow the same choice:
they refuse a reminder or list that you turned off, including a deleted reminder
whose list ReminderKit can't name, a smart list whose filter names such a list,
and a template saved from one, and they leave all of these out of their replies.
The native Reminders prompts and resources follow the same choice:
they are offered only while the client may call the tools they need,
and reading one for a hidden list refuses.

### Reminder lists, groups, pins, and icons (this fork)

These use Apple's unsupported ReminderKit framework, so they work only while
"Private Reminders features" is on in Settings under Reminders
(on by default; turning it off keeps it off). Everything is saved through Reminders, never by editing its database,
and each write is read back and reported as `verified`.

- `reminders_lists` and `reminders_lists_get` add each list's icon (`symbol`) or `emoji`,
  its `group`, `isGroceries` and `grocery` settings, `pinned`, and `sharing` (shared or not,
  shared to me, owned by me, the number of people).
  With the setting off, or if ReminderKit can't answer, each list says `details: "basic"`
  and returns what EventKit knows. `reminders_lists` takes `counts: true` for the number of
  active, completed, and overdue reminders in each list (subtasks included).
- `reminders_lists_create` and `reminders_lists_update` take `symbol`, `emoji`, `group` or `group_id`,
  `groceries`, and `grocery_locale`; update also takes `standard` and `ungroup`.
  They are checked before anything is saved. The title and color are saved through EventKit,
  then the rest in one ReminderKit save. If that second step fails, the error says what was already saved
  and the list's identifier.
- `reminders_list_icons` lists the icon names that Reminders' own picker offers.
  Other names, SF Symbol names included, are refused. It reads nothing and works with the setting off.
- `reminders_list_pin` pins or unpins a list, or a custom smart list (`pinned` is true by default).
- `reminders_sharees` reads who a list is shared with and who owns it.
- `reminders_list_sharing` invites a person to an iCloud list by email address or phone number,
  or removes one (by `sharee_id` from `reminders_sharees`, or by address). It changes the list's
  iCloud share, as Reminders' own Share does. Every invite and removal waits for you to approve it on the Mac,
  in the same window that sending a message uses (Approve automatically applies), and shows the list and the person.
  iMCP+ doesn't message the person: the result has the list's `shareURL` to send them.
  Only the list's owner can do this, the owner can't be removed, and it follows `reminders_lists_update`'s switch.
- `reminders_recently_deleted` lists what is in Recently Deleted (the last 30 days, in pages): each reminder's id,
  title, parent, the list it came from when ReminderKit still knows it, and when it was last changed.
  A reminder deleted through EventKit (such as `reminders_delete`) often has no list. While a list is turned off,
  reminders from it and ones with no list are left out, and `leftOut` says how many.
  `reminders_restore` takes the id and, when the list is known, needs no `list`.
- `reminders_groups` adds `get` (one group, always with counts), `counts: true` on `list`
  (the number of active and completed top-level reminders per list and per group), a `position`
  on each child, and `move_list` (`position` first, last, before, or after, with `sibling` or `sibling_id`).
  The order is the order ReminderKit returns; it hasn't been compared with the order Reminders shows.
- Lists that you turned off in Settings stay out of all of it:
  a request that names one is refused, and group totals count only the lists that are shared.
- Pinning and reordering follow `reminders_lists_update`'s switch, and the new list options follow the
  switch of the tool they are passed to, so switching a tool off stops its options too.

The Calendar pane also has a **Default write access** menu and an override for each shared calendar.
Choose **Read Only** to prevent all changes or **Created by iMCP+** to let clients create events
and change only those that iMCP+ remembers creating on this Mac.
**All Events** keeps the previous behavior.
The service and tool switches and the calendar provider's restrictions still apply.
Moving an event requires permission in both calendars.
`events_create` and `events_update` choose a calendar by title with `calendar`
or by identifier with `calendarIdentifier`.
A title must match exactly one shared calendar,
so when two accounts have calendars with the same title,
clients use the identifier that `calendars_list` returns.

iMCP+ remembers the calendar and item identifiers after a successful creation.
It cannot recognize events from before this feature, from other Macs, or after a sync replaces an identifier.
Recurring events and detached occurrences require **All Events**.
`calendars_list` reports what clients can change in each calendar as `writeAccess`
(`readOnly`, `createdByIMCP`, or `all`).
It combines the calendar's setting with the provider's restrictions
and with "Allow tools that make changes":
while that switch is off, every calendar reports `readOnly`.

### Mail access and search

Mail store access uses [Envelope](https://github.com/mattt/Envelope),
which reads the local index and message files
and selects readable content with its internal MIME reader.
iMCP+ manages folder access, tool arguments, JSON output, and composition.

Mail reading requires access to `~/Library/Mail`.
If folder access is unavailable, `mail_compose` can still open a compose window
in the default email app.
It does not save or send a message.

Mail reads use a read-only SQLite connection and require WAL journal mode.
iMCP+ does not change the index's journal mode or run checkpoints.
It permits one Mail database connection at a time;
concurrent reads wait their turn,
and a read returns an error if SQLite reports a lock conflict.
Each SQL statement has a 100 ms execution budget,
all statements of one read share a 1 s budget,
and statements check task cancellation.
The deadline is cooperative; it cannot interrupt a filesystem operation
while SQLite is waiting for that operation to finish.
Slow searches can fail instead of returning results.
Service status checks do not open SQLite connections,
and message reads close the database before scanning mailbox files.
These limits reduce interference, but active reads can still delay WAL checkpoints.

Use the `@id` string from `mail_mailboxes_list` as the `mailbox` filter
in `mail_messages_search`, for example `{"mailbox": "V10:12"}`.
The identifier includes the Mail store,
so an identifier from before a Mail store upgrade returns an error.
The `url` field describes storage and is not a search identifier.
Each mailbox includes an account identifier when available.
The account's `email` field comes from Mail's local account map;
it is `null` when that map is missing or does not contain an email address.

Search results include `localIndex.indexedMessageCount` for the selected mailbox,
or all mailboxes when no mailbox is selected, before filters and pagination.
This count includes label membership without counting a message twice.
Sync status is reported as `unknown`.
A count of zero can mean an empty mailbox or missing local indexing;
it cannot show whether Mail has ever indexed the account.
Open Mail to check account sync.

Search results are newest first.
When more messages match, the result includes a `nextCursor` value;
pass it as `cursor` with the same filters to get the next page.
A cursor names the last message of a page,
so mail that arrives between requests does not shift later pages.

Without a query, search matches sender and subject metadata.
With a `query`, it uses the Boolean query language over the index columns
(`from:`, `subject:`, `is:`, `has:`, dates, and the rest),
and `body: true` also scans up to 500 candidates' text for the query's words beside the filters.
There is no body index to build or update; body search runs on demand over those candidates.
`mail_messages_read` can read the local content of a returned message.
It lists attachments without their content.
When Mail stores a message's attachments or inline images in separate files,
the message file keeps the text, and each of those attachments has
`isStoredSeparately` set to `true`.
`mail_messages_body` returns the decoded body of one message, one MIME part by the
`partId` that `mail_messages_attachments` lists, or the whole message as base64,
and `mail_attachment_fetch` returns one attachment's bytes.
None of these download a message Mail has not fetched:
a part Mail has not downloaded is reported as not downloaded, never as empty bytes that look complete.

The Mail writes are native, through Mail's own scripting.
With "Allow tools that make changes" on, they archive, move, flag, and mark messages read,
create mailboxes, and save drafts, replies, and forwards in Mail; a saved draft is never sent.
`mail_rule_set_enabled` turns a Mail rule on or off by name through Mail scripting as well,
so the Mail folder grant stays read-only.
