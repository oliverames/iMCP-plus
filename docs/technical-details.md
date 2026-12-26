# Technical details

Part of the [iMCP+ documentation](../README.md).

### App & CLI

iMCP+ is a macOS app that bundles a command-line executable, `imcp-server`.

- [`iMCP.app`](/App/) provides UI for configuring services and, most importantly,
  a means of interacting with macOS system permissions,
  so that it can access Contacts, Calendar, and other information.
- [`imcp-server`](/CLI/) provides an MCP server that
  uses standard input/output for communication
  ([stdio transport][mcp-transports]).

The app and CLI communicate over a Unix domain socket
in the app's sandbox container, at
`~/Library/Containers/com.amesconsulting.imcp.mac/Data/Library/Caches/imcp.sock`.
The CLI derives that path from the app's bundle identifier,
so it needs no network access or service discovery.
Before either side sends anything,
it reads the other's audit token from the socket
and checks the other's code signature.
The CLI accepts only an app signed by team `84M4ZF255G`
with the identifier `com.amesconsulting.imcp.mac`,
and the app accepts only a CLI signed by the same team
with the identifier `imcp-server`.
Requests from MCP clients are read by the CLI from `stdin`
and relayed to the app;
responses from the app are received by the CLI and written to `stdout`.
See [`LocalSocket`](/CLI/LocalSocket.swift)
and [`StdioProxy`](/CLI/StdioProxy.swift)
for implementation details.

Before it sends its hello,
`imcp-server` looks for the client in its process tree.
The client must be the only process of the user
that holds the other ends of `stdin` and `stdout`,
which must be pipes or Unix domain sockets.
It must be the parent of `imcp-server`,
or its grandparent through one known helper of the same team,
such as Claude's `disclaimer`.
`imcp-server` sends the audit tokens of the client and the helper,
with the facts that the sandboxed app can't read itself:
entitlements, a static validation of the bundle on disk,
and the fuses of an Electron app.
The app checks the client's token against a requirement
through its signature service (see below),
which pins Apple's certificate, the identifier, and the team,
and the publisher when the certificate names one
that iMCP+ can put in a requirement.
It checks the helper's token against a requirement
that pins the helper's identifier and team under Apple's certificate.
It checks the parent process IDs,
and then checks the rules in
[`ClientSignaturePolicy`](/CLI/ClientSignature.swift):
hardened runtime, no `get-task-allow`,
no `allow-dyld-environment-variables`, no platform binary,
no interpreter or shell,
and, for Electron, `RunAsNode` off with asar integrity and
`OnlyLoadAppFromAsar` on.
A process that runs as the same user outside App Sandbox can still
start a trusted client with commands of its choice,
so this check identifies the client but doesn't stop such a process.

The app bundle contains an XPC service,
`Contents/XPCServices/SignatureService.xpc`,
that runs outside App Sandbox
and checks each client's audit token against a requirement for the app.
It also reads the client's code-signing status,
and returns the results without making any decision.
Inside App Sandbox, the same check failed with `EPERM`
for a process whose code signature was larger than about 1 MB,
such as Codex:
in tests on macOS 27.0, a code directory of 819,688 bytes passed
and one of 1,229,288 bytes failed.
That limit is observed behavior, not documented behavior.
Every client goes through the service.
It accepts connections only from code that satisfies the app's requirement,
and the app accepts only a service signed by the same team
with the identifier `com.amesconsulting.imcp.mac.SignatureService`.
If the app can't reach the service or gets no answer in 3 seconds,
the client is unverified and gets the approval dialog,
unless it presents a trusted credential,
which approves it without the service.
See [`SignatureService`](/App/Controllers/SignatureService.swift).

Debug builds made with `CODE_SIGNING_ALLOWED=NO` are signed ad hoc,
so they have no team to check and no App Sandbox entitlement.
In Debug builds only,
each side also accepts a peer that has the expected identifier
(`imcp-server`, `iMCP` or `com.amesconsulting.imcp.mac` for the app,
or `SignatureService` or `com.amesconsulting.imcp.mac.SignatureService` for the service),
and an unsandboxed app listens at
`~/Library/Caches/com.amesconsulting.imcp.mac/imcp.sock`,
which the Debug CLI tries after the container path.
Any process can claim an identifier,
so don't use Debug builds with your own data.
Release builds don't contain this code.

For this project, we created what became
[the official Swift SDK][swift-sdk]
for Model Context Protocol servers and clients.
The app uses this package to handle proxied requests from MCP clients.

### iMessage Database Access

Apple doesn't provide public APIs for accessing your messages.
However, the Messages app on macOS stores data in a SQLite database located at
`~/Library/Messages/chat.db`.

iMCP+ runs in [App Sandbox][app-sandbox],
which limits its access to user data and system resources.
When you go to enable the Messages service,
you'll be prompted to select your `~/Library/Messages` folder through the standard file picker.
When you do, macOS adds that folder to the app's sandbox.
[`NSOpenPanel`][nsopenpanel] is magic like that.
The folder matters: `chat.db` is a WAL-mode database,
and Messages writes every new message to `chat.db-wal` next to it first,
only folding the log into `chat.db` at a checkpoint every few MB,
often hours later.
A grant on `chat.db` alone (what earlier versions asked for)
leaves that log unreadable, so the newest messages were missing until then.
If you granted `chat.db` with an earlier version, Messages keeps working from the last checkpoint;
switch Messages off and on in the iMCP+ menu to grant the folder instead.

For native iMessage threads, pass a message UUID as `threadRootId` alongside
`chatId` to `messages_fetch`. The result is the subset of matching replies
whose stored thread root belongs to that conversation. Each result includes
`threadRoot.@id`. The root is the original thread message and can differ from
the immediate parent. Tapbacks, edited and retracted rows, unresolved roots,
and unsupported database formats are omitted. Usual time, participant, count
and attachment options still apply.

Attachment files are a separate matter.
The sandbox walls off `~/Library/Messages/Attachments` from a grant on its parent folder,
so reading message attachments (`messages_attachment_read`)
asks for that subfolder through the same picker,
a second, read-only grant of its own.
Granting it is optional:
declining leaves `messages_attachment_read` unable to read files,
while everything else keeps working.
If you granted the Messages folder before attachments were supported,
switch Messages off and on in the iMCP+ menu to be asked for it.

`messages_send_attachment` takes the file's bytes, never a path on your Mac,
and writes them to `~/Library/Messages/Attachments/iMCP/` before asking Messages to send them,
because Messages sends files from its own folder.
Those copies stay there, since Messages keeps referring to them.
Messages' scripting dictionary has one `send` command, for text or a file, and nothing else.
iMCP+ therefore can't send a tapback, a threaded reply, an edit, an Undo Send, a read receipt,
or a group change (rename, members, leaving):
Messages offers no scripting or programmatic way to do them.
The private route that BlueBubbles uses injects code into Messages and needs System Integrity Protection off,
and the only other way is driving the Messages window with Accessibility clicks and keystrokes.
iMCP+ does neither, because the Mac running it is usually in use by a person at the same time:
it never takes over the screen, the keyboard, or the mouse.
iMCP+ reads all of these.
`messages_fetch` takes `messageId` to read one message with its reactions, edit history, and unsent state,
and `threadRootId` with `chatId` to list the replies in a message's thread.
`messages_tapback_types` lists what each service supports and says that iMCP+ sends only text and files.
With `service` set to `auto`, a send picks iMessage, RCS, or SMS from your history with the recipient
and says why in the confirmation.

But opening the iMessage database is just half the battle.
Over the past few years,
Apple has moved away from storing messages in plain text
and instead toward a proprietary `typedstream` format.

For this project, we created [Madrid][madrid]:
a Swift package for reading your iMessage database.
It includes a Swift implementation for decoding Apple's `typedstream` format,
adapted from Christopher Sardegna's [imessage-exporter] project
and [blog post about reverse-engineering `typedstream`][typedstream-blog-post].

### Call History Database Access

Call history synced from your iPhone lives in a SQLite database at
`~/Library/Application Support/CallHistoryDB/CallHistory.storedata`.
Recent calls sit in its write-ahead log next to the store file,
so the Phone service asks you to open the `CallHistoryDB` folder
rather than the file alone.

### Visual Voicemail Database Access

Voicemails synced from your iPhone by the Phone app (on macOS 26 and later)
live in a SQLite database at
`~/Library/Group Containers/group.com.apple.FaceTime/com.apple.facetimemessagestored/Data Store/FaceTimeMessageStore-local.sqlitedb`.
The store is a write-ahead log database, and the message audio sits in an `Assets`
tree beside it, so the Voicemail service asks you to open the `Data Store` folder
rather than the file alone.

### Voice Memos Library Access

Voice Memos keeps its library in a SQLite database at
`~/Library/Group Containers/group.com.apple.VoiceMemos.shared/Recordings/CloudRecordings.db`.
The audio files sit beside the database,
so the Voice Memos service asks you to open the `Recordings` folder
rather than the file alone.
Voice Memos writes each transcript into the audio file of its recording,
so a recording has a transcript only when its audio is on your Mac.

For this project, we created [TSRP][tsrp]:
a Swift package for reading your Voice Memos library.
It reads transcripts from both `.m4a` and `.qta` files,
which keep them in different places.

### Shared Folders

The Files service reaches only the folders that you add.
Click <img style="display: inline" width="20" height="16" src="/Assets/icon.svg" />
\> "Settings", click Files in the sidebar,
and then click "Add Folder…" to choose a folder.
Click "Remove" beside a folder to stop sharing it.
Your home folder, `~/Library` or a folder in it, a folder that contains your home folder,
or the top of a volume can be shared,
but iMCP+ first says what that exposes (such as LaunchAgents and `~/.ssh`)
and shares it only if you click "Share Anyway".
iMCP+ keeps each folder as a security-scoped bookmark,
which macOS ties to iMCP+ and which iMCP+ opens only while a tool runs.
If a folder moves or stops working,
Settings marks it, and you remove it and add it again.

A path is the name of a shared folder followed by a path inside it,
such as `Documents/Taxes/2025.pdf`,
and `files_roots` lists the names.
iMCP+ resolves symbolic links before it checks a path,
so a link that points out of a shared folder is refused,
and so are `..` and absolute paths.
iMCP+ never opens a Photos library:
it refuses to share one, or a folder inside one,
and it refuses any path that goes through one.

Reading, listing, and searching are always allowed:

- `files_roots` lists the shared folders.
- `files_list` lists a folder, 100 entries at a time by default,
  with `nextOffset` for the next page.
  It leaves out hidden files unless `includeHidden` is true.
- `files_stat` describes a file or folder, and can include its SHA-256.
  The hash is read in pieces, so it works for files of any size.
- `files_read` returns text, decoded from UTF-8, UTF-16, or Windows text,
  up to 256 KiB at a time by default and 4 MiB at most,
  and says when it was cut short.
  A binary file comes back as base64 up to 256 KiB, and is refused beyond that
  unless you ask for it with `format: "base64"`, which returns up to 4 MiB
  per call with `nextOffset`, so a file of any size can be read in pieces.
  Local clients, the tailnet, and a signed-in client through Cloudflare Tunnel or Funnel
  carry the full 4 MiB of a read or write. Through Cloudflare Tunnel or Funnel, a request
  without a valid token can't be larger than 1 MB.
  Claude Desktop and claude.ai may refuse a result over about 1 MB.
- `files_search` finds files by name, and text inside them,
  and stops at a limit or after a time budget of 10 seconds by default,
  and says when it did.
  It reads text files of any size line by line, so memory stays small,
  and never follows a link out of a folder.

Changing files needs the service's **Allow tools that make changes** setting
in the Files settings, where it is off by default.
While it is off, clients aren't offered these tools,
and one that calls them anyway is refused.
Each of them opens the folder that holds the file one step at a time without following links,
and does its work relative to that folder,
so a folder or file that is swapped for a link after iMCP+ checked the path
is refused and not written through.

- `files_write` writes up to 4 MiB per call, as UTF-8 text or,
  with `format: "base64"`, as raw bytes.
  It creates a new file, and replaces an existing one
  only if you pass the `expectedModified` or `expectedSha256`
  that `files_stat` or `files_read` returned and the file still matches,
  or pass `overwrite`.
  The replaced file goes to the Trash as "<name> (replaced <time>)",
  and the result gives its place there in `replacedItemInTrash`.
  If the Trash refuses it, it stays next to the file under that name
  (`replacedItemKeptAt`). iMCP+ never deletes it.
- `files_append` adds text or base64 bytes to the end of a file, up to 4 MiB per call.
  To write a big file in pieces, write the first piece and append the rest
  with `expectedSize` set to the file's size before the piece.
  A piece that was already added is refused, so a retry can't write it twice.
- `files_download` downloads an https URL into a shared folder, up to 1 GB,
  without the bytes passing through the client.
  It streams to a hidden `.part` file next to the destination,
  hashing as it goes, and moves it into place only when it matches
  `expectedSHA256` and `expectedSize`, if given; a mismatch is discarded.
  Redirects to anything but https are refused.
  A download that stops keeps what arrived, and the next call with the same url and path
  resumes it with a Range request.
  A call waits up to 20 seconds; a longer download answers with a `jobID`
  that a later call reports on. An existing file is replaced only with `overwrite`,
  and goes to the Trash like `files_write`'s.
- `files_mkdir` creates a folder, and the folders above it.
- `files_move` moves or renames a file or folder
  between shared folders, and never replaces one that is there.
- `files_copy` copies a file or a folder inside the shared folders without its bytes
  passing through the client, so it works for any size.
  On APFS the copy is an instant clone.
  A full copy is refused if it would leave less than 1 GB free
  (or 5 percent of the volume, if that is smaller).
  It never replaces anything: the destination must not exist.
  A folder is copied with everything in it, up to 100,000 items,
  opening each folder and file without following links,
  and the result counts the files, folders, links and bytes.
  A symbolic link inside it is copied as a link only if it points into a shared folder
  from its new place; other links, and pipes, sockets or devices, are skipped and listed.
  A folder that holds a Photos library is refused,
  and a copy that fails partway removes what it created.
- `files_trash` moves a file or folder to the Trash.
  iMCP+ never deletes anything for good.

The Photos tool `photos_save` saves an image or a video
that a client sends as base64 `data`,
or that it reads from a shared folder as `path`,
with the same rules for paths.
`data` can be up to 7 MiB after decoding,
because `imcp-server` takes messages of up to 10 MiB
and base64 makes data about a third larger,
so a larger file must come from a shared folder.
Both need the Photos service's **Allow tools that make changes** setting,
which is off by default.
Only `path` needs the Files service on,
and it doesn't need the Files service's **Allow tools that make changes** setting,
because it doesn't change the file.

### Notes Database Access

Apple doesn't provide public APIs for accessing your notes, either.
The Notes app keeps them in a SQLite database at
`~/Library/Group Containers/group.com.apple.notes/NoteStore.sqlite`.
Recent edits sit in its write-ahead log,
so the Notes service asks you to open the `group.com.apple.notes` folder
rather than the file alone.
iMCP+ reads notes from the database through a read-only connection and never changes the file with SQL.
Its changes go through the Notes app's scripting interface or,
with **Private Notes features** on, through Notes' own Core Data code in the NotesShared framework,
which saves to the same database as the Notes app does.

Each note's contents are stored as a gzip-compressed protocol buffer:
the text, followed by runs that give the formatting of each part of it.
Tables are stored separately, as the state of a CRDT
that lists the rows, the columns, and the cell at each intersection.
Notes locked with a password are encrypted,
so iMCP+ can find them by title but can't read their contents.

For this project, we created [TopoText][topotext]:
a Swift package for reading the Notes database,
named after Apple's internal name for the note text format.
It builds on the reverse engineering in Jon Baumann's
[apple_cloud_notes_parser][apple-cloud-notes-parser]
and Steve Dunham's [notesutils][notesutils].
The Notes service reads notes with TopoText and returns them as Markdown.

Besides `notes_fetch` and `notes_read`,
the service lists accounts, folders (with their paths), tags, attachments, and note counts.
Each note has a `notes://showNote?identifier=` link that opens it in the Notes app.
A note or folder has two ids: the UUID in the Notes database and the id that the Notes app's
scripting interface uses, `x-coredata://…/ICNote/p12`.
Every Notes tool takes either one, and a result that names a note or folder gives both,
as `identifier` (the UUID, which the read tools also call `@id`) and `scriptIdentifier`.
iMCP+ joins them by reading the Notes database's own rows, with no guessing from titles or dates,
and a result leaves out `identifier` when the database can't be read.
Filters on word counts and on what a note contains
need to read each candidate note's contents,
so a call reads the contents of at most 500 notes.
The `shared` filter keeps the notes that are shared themselves or sit in a shared folder, or leaves them out.
Every `notes_fetch` call, whatever its filters, examines at most 2,000 notes,
and returns a `nextCursor` to continue when it stops before filling the page.

The Notes service can also change notes and folders,
but only after you turn on **Allow tools that make changes**
in iMCP+'s Notes settings, where it is off by default.
These tools ask the Notes app to do the work with its own scripting interface,
so Notes stores the result as it stores anything else that it makes.
They need Automation permission for Notes,
which macOS asks you for the first time.
They create notes and folders (`notes_create`, `notes_create_folder`),
edit notes (`notes_update`, `notes_append`),
and move, rename, and delete them
(`notes_move`, `notes_delete`, `notes_batch_move`, `notes_batch_delete`,
`notes_rename_folder`).
A deleted note goes to Recently Deleted and is never erased for good,
and a folder that holds anything is deleted only when the client says so.
`notes_update` replaces a note's text, and scripting rewrites the whole body,
so it takes the `contentHash` that `notes_get` returned
and refuses the write if the note changed since.
Scripting would drop links, checklists, tables, tags, inline objects, and attachments,
so a note that has any of them, or is shared, goes through `notes_edit`'s native path instead
while **Private Notes features** are on:
`notes_update` puts the new title and body in as new paragraphs and deletes the old text,
keeping attachments and tables, and `notes_append` adds paragraphs at the end.
The same hash and revision checks apply, and Markdown headings, lists, checklists, and code become Notes' own styles;
links, bold, italic, and strikethrough become Notes' own links and formatting (`format_text` edits on the new text).
With Private Notes features off, such a note is refused and the refusal names the setting.
A note with a password is refused either way.
`notes_delete` and `notes_batch_delete` need the same hash, as `expectedContentHash`
or, for a batch, `expectedContentHashes` keyed by note id,
and the script compares the text again in the run that deletes.
A note locked with a password has no hash, so it is deleted without one.
A note that is shared, or that sits in a shared folder, is not moved or deleted; do that in Notes.
A note already in Recently Deleted is not deleted again,
and nothing is moved to or created in Recently Deleted or a smart folder.
After a move or a delete iMCP+ checks where the note is, and `verified: false` says it wasn't seen there yet.
`notes_batch_move` and `notes_batch_delete` are guarded in one call:
`expectedFolders`, keyed by note id, names the folder each note must still be in
(its `folderIdentifier` from `notes_get`, such as `DefaultFolder-CloudKit` for an account's Notes folder),
and `notes_batch_move` also takes `expectedContentHashes`.
A note that no longer matches is refused and the rest go ahead,
but when it isn't clear whether a note changed, the batch stops and lists the rest as skipped.
A dry run is optional, for showing the plan first; its `items` can be passed back to apply it.
A batch move names the folder it went to in `destinationFolder`, with its identifier and path.
`notes_append` takes the hash too, but doesn't require it.
Notes marks a note's attachments for deletion, and removes them when it quits, if another program moves
the note out of Recently Deleted with scripting. So `notes_move` and `notes_batch_move` take a note in
Recently Deleted that has attachments out through Notes' own recover code instead
(`notes_recover`, below), which needs **Private Notes features**; without them the move says so and changes nothing.
Every move or delete of a note with attachments saves their details first
(`~/Library/Application Support/iMCP/NotesAttachmentBackups`) and reads them again afterwards.
Notes' scripting can't delete an iCloud folder (it reports success and leaves the folder),
so `notes_delete_folder` deletes one empty ordinary folder through Notes' own Core Data tombstone
instead (needs **Private Notes features**): copy the exact title, account, and parent guards from
`notes_folders` and `notes_accounts`, dry-run for `revisionBefore`, then apply with `ifRevision`.
Recently Deleted, smart folders, system and default folders, shared folders, and folders holding
notes or child folders are refused, and the tombstone is verified in a fresh context. A folder
that is not empty has to have its notes and child folders moved or deleted first; smart folders
use `notes_delete_smart_folder`.
If iMCP+ can't read the Notes database (it needs Full Disk Access), a note that scripting says has attachments,
or whose attachments can't be counted, is not moved or deleted, and a check that can't read the rows back
says the change is unverified.
Notes' own delete has marked a trashed note's attachments about 45 seconds later,
so after a delete iMCP+ watches the note's attachments for about 90 seconds in the background
and clears any mark, which needs Private Notes features; `notes_recover` clears marks again when the note comes back.
`notes_attachments` leaves out an attachment that Notes has marked for deletion, and says how many.
The hash covers a note's plain text, so a change that leaves the text alone,
such as new bold type, doesn't change it.
Without the setting, `notes_get`, `notes_list_recent`, `notes_selected`,
`notes_folder_tree`, `notes_default_location`, `notes_show`, `notes_show_folder`,
`notes_show_account`, `notes_show_attachment`, `notes_list_attachments`, `notes_markdown`, and `notes_export`
read through the Notes app, and export to JSON, Markdown, or HTML.
Even a new note keeps less than you might write,
because Notes drops what it can't store:

- A link keeps its text but not its address,
  so iMCP+ writes Markdown links as the text followed by the address.
- Notes has no checklists to create through scripting,
  so a Markdown task becomes a bullet that starts with ☐ or ☑.
- A numbered list would merge into the bullet list before it,
  so iMCP+ writes numbered items as lines that start with their numbers.
- Block quotes and code blocks become plain and monospaced text,
  and headings become bold text in a larger size,
  not the Heading styles.

iMCP+ passes a note's title, text, and folder to a fixed script as parameters
and never builds a script from them,
so nothing in a title or a note can change what the script does.

**Private Notes features** is a second switch in iMCP+'s Notes settings,
on by default (turning it off stays off), for what scripting can't do.
It adds tools that go through Apple's unsupported NotesShared framework
(the code Notes itself uses),
so they can store what scripting drops:
`notes_native_tags` (native tags: list, add, remove, replace),
`notes_checklist` (real checklist items: get, add, mark done),
`notes_table` (native tables: get, create),
`notes_link` (the `notes://` link of a note, links between notes),
`notes_pin`, `notes_append_rich` (append without rewriting the note,
so tags, tables, links, and checklists stay; its `blocks` keep styles, formatting, dividers, tables, and link cards),
`notes_edit` (change part of a note in place, so its links, checklists, tables, tags, and attachments stay:
TopoText plans and checks the edits, and Notes' own editor applies them; `dryRun` previews them and
works while changes are off; `requireNonSystemPaper` refuses to edit a Quick Note
(a system Paper note), checked when the edit is planned and again when it is written;
`operations` takes edit operations instead of edits, with exact match counts, selectors by style, runs
(with a text color), quotes, and dividers, tables, files, and link cards, which can also take the place of an
attachment or table; `scopeGuard` refuses the edit when a named note or folder has moved or is inside a forbidden folder;
`format_text` also sets or removes a link on text; `set_cell`,
`delete_attachment`, `move_attachment`, and `insert_attachment` change a table cell or an attachment through
Notes' own code, one per call, after backing up the attachment details, the table's cells, and a deleted
attachment's file, and they need changes on even for a dry run),
`notes_create_markdown` (Notes' own Markdown importer, or `blocks` built with Notes' own styles),
`notes_recover` (take a note out of Recently Deleted into a folder of its account with its attachments:
it sets the folder as Notes does, clears any mark for deletion on the attachments, then reads them for about
half a minute and clears a mark that comes back, reporting an error if one is missing or still marked),
`notes_structure` (pinned state, paragraph styles, checklist state, tables, links),
`notes_status` (how the private Notes tools stand, without reading any note),
`notes_stored_transcript` (the transcript Notes already stored for a voice recording, with no speech recognition run),
`notes_list_drawings` (drawing and Paper attachments as vector strokes, with SVG),
`notes_sync_nudge` (ask Notes to upload the notes that wait to upload, then verify none is left pending),
`notes_sync_push` (quit and relaunch Notes hidden so its launch-time sync picks up these changes, verifying folders it names),
and `notes_create_smart_folder`, `notes_delete_smart_folder`, and `notes_delete_folder` (smart folders and
empty ordinary folders, through Notes' own code).
Changing a note also needs **Allow tools that make changes**.
The changes to an existing note take the `contentHash` that `notes_get` returned
as `expectedContentHash` and refuse a note that changed since it was read.
`notes_append_rich` and `notes_edit` require it; checklist add and set, table create, tag add, remove, and replace,
and link insert accept it (`expectedContentHashes` for a tag replace on several notes),
and `notes_pin` has `expected_pinned`.
Checking the hash reads the note through the Notes app, so it needs the same Automation permission,
and iMCP+ then makes the change only while the saved note is still as it was when the hash was checked.
Every change is read back through a second Core Data context
and the result says `verified: true` or `false`.

**Links in written text.** Notes links a web address only while someone types it, so an address that a tool
writes would stay plain text. The Notes write tools mark them instead: `notes_create`, `notes_update`,
and `notes_append` (and the Markdown they convert) write `<a href>` links, and `notes_append_rich`,
`notes_create_markdown`, `notes_checklist` add, `notes_table` create, and the text that `notes_edit` adds
(`replace_text`, `insert_text`, `replace_paragraph`, `insert_paragraphs`) carry the link attribute Notes stores
(`NSLinkAttributeName`, an `NSURL`). An address is linked when it starts with `http://`, `https://`, `mailto:`,
or `www.`, or is a bare mail address; a bare domain such as `example.com` stays text.
`notes_edit` only links text that the edit adds, not addresses already in the note, and an address cut by the
edit's boundary is not found. Every one of these tools takes `linkify: false` to keep plain text.
`notes_link` with `action: insert_url` appends a web address on its own line. It makes a link card
(title, picture, and the page's address, as when a link is pasted into Notes) from a preview that iMCP+ fetches
with LinkPresentation, waiting about 10 seconds; if the page can't be fetched in time, or `card` is false, it adds a
tappable link line instead and says so in `cardNote`. A card goes at the end of the note, and a card's summary is not set.
They use the Notes folder access that the Notes service already asks for,
and the writes need a Group Containers exception in `App.entitlements`
(`com.apple.security.temporary-exception.files.home-relative-path.read-write`
for `/Library/Group Containers/group.com.apple.notes/`).
Apple can change NotesShared in any macOS update,
so every private call is checked before it is made,
and a change names the part that moved instead of crashing iMCP+.
A private framework and a temporary exception can't ship through the Mac App Store,
so this is for builds of this fork, not upstream.
Removing a tag leaves the empty line Notes put it on.

#### Paragraph links

With **Private Notes features** on,
`notes_paragraph_link` makes a link to one paragraph that keeps working after the note is edited:
`imcp-notes://link/<UUID>`.
Click it anywhere on this Mac, or use the tool's `open` action,
and iMCP+ shows the paragraph in Notes.

Notes opens a paragraph by a hidden identifier,
which it can replace or leave on two paragraphs.
iMCP+ keeps a record of each link with the paragraph's text and neighbours,
looks for the paragraph by identifier, then by its text,
then by similar text between both neighbours,
and gives it a new identifier when it needs one.
It never chooses between two paragraphs that fit equally well.
`notes_paragraph_links` lists links and says where one points without changing anything.

Making, repairing, and opening a link through the tools needs **Allow tools that make changes**.
A link that you click needs Notes and Private Notes features,
and while changes are off it opens only if the paragraph still has its identifier.
The records, which hold the linked paragraphs' text, stay in iMCP+'s own folder on this Mac,
so an `imcp-notes` link opens only on this Mac.

On a Mac that joined a hub, the tools also give a `webLink`, `https://<hub>/p/<record>#<note>/<paragraph>`,
which opens the paragraph on your other devices.
The hub's page asks the Macs where the paragraph is now, repairing the link as a click does, and opens Notes there.
Browsers don't send the part after `#`, which is the paragraph's last known place;
the page offers it when no Mac answers.
Following a web link takes no sign-in, so treat it like the paragraph's address:
whoever has it learns the identifiers that Notes uses, never the note's title or text.
The way a paragraph is found again follows
[apple-notes-mcp](https://github.com/sweetrb/apple-notes-mcp) (MIT); none of its code is used.

### JSON-LD for Tool Results

The tools provided by iMCP+ return results as
[JSON-LD][json-ld] documents.
For example,
`contacts_search` uses the [Contacts framework][contacts-framework],
which represents people and organizations with the [`CNContact`][cncontact] type.
The `contacts_search`, `contacts_list`, `contacts_update`, and `contacts_me` tools
return company cards without a given or family name as `Organization`.
Company cards with a given or family name return as `Person`, like other person cards.
Use the card's `@id` as the `identifier` argument for `contacts_update`.
For example, `contacts_me` can return this `Person` card.

```json
{
  "@context": "https://schema.org",
  "@type": "Person",
  "@id": "12345678-1234-1234-1234-123456789ABC:ABPerson",
  "givenName": "Mattt",
  "url": ["https://mat.tt"]
}
```

A tool that returns a list, such as `contacts_search` or `contacts_list`,
returns a JSON-LD document that holds the list in `@graph`
under a single `@context`.
To keep results short,
nested values usually omit `@type`.
When a contact graph includes an organization,
each card in the graph includes its `@type`.

[Schema.org][schema.org] provides standard vocabularies for
people, postal addresses, events, and many other objects we want to represent.
And JSON-LD is a convenient encoding format for
humans, AI, and conventional software alike.

For this project, we created [Ontology][ontology]:
a Swift package for working with structured data.
It includes convenience initializers for types from Apple frameworks,
such as those returned by iMCP+ tools.

[app-sandbox]: https://developer.apple.com/documentation/security/app-sandbox
[apple-cloud-notes-parser]: https://github.com/threeplanetssoftware/apple_cloud_notes_parser
[contacts-framework]: https://developer.apple.com/documentation/contacts
[cncontact]: https://developer.apple.com/documentation/contacts/cncontact
[imessage-exporter]: https://github.com/ReagentX/imessage-exporter
[json-ld]: https://json-ld.org
[madrid]: https://github.com/mattt/Madrid
[mcp-transports]: https://modelcontextprotocol.io/docs/concepts/architecture#transport-layer
[notesutils]: https://github.com/dunhamsteve/notesutils
[nsopenpanel]: https://developer.apple.com/documentation/appkit/nsopenpanel
[ontology]: https://github.com/mattt/Ontology
[schema.org]: https://schema.org
[swift-sdk]: https://github.com/modelcontextprotocol/swift-sdk
[topotext]: https://github.com/mattt/TopoText
[tsrp]: https://github.com/mattt/TSRP
[typedstream-blog-post]: https://chrissardegna.com/blog/reverse-engineering-apples-typedstream-format/
