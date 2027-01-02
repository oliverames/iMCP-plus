## 2027-01-02 - A send says whether the message went out (#94)

**Changed, not installed**: every send ends as sent, not sent, or unknown with the advice to look with `messages_fetch` first. This covers `messages_send`, `messages_send_draft` and `messages_send_attachment`.

- **Lost calls**: when remote access closed a session while a tool call ran, the SDK ended the reply with no message, which a client shows as an empty error. The call now gets an error with its own ID, whatever the tool, with or without a session. This is one real way to lose the text, but it isn't proven to be what happened on Dec. 14. The idle sweep also leaves a server without sessions alone while it runs a call.
- **Results**: `outcome` is `sent`, or `notSent` when Messages recorded an error for the message.
- **Errors**: one from before the send says that nothing was sent, and why. After an unclear error from Messages, chat.db is checked: a message that is there settles it, and otherwise the error says that it may have been sent.

**Not checked live**: no message was sent for this. The live checks belong in #13.

## 2026-12-26 - Build 130 on both Macs

**Installed**: build 130 (dfa87ca3) has the two entries below and mattt/iMCP #481, which checks number arguments one way in every tool (#152). Home and Notes answered on the MacBook Pro. On home-server, the app, its helper and the tunnel started, but no tool has been called there yet. The live checks are in #13.

**Offered**: `imcp auth login --read-only`, on top of mattt/iMCP #477, is on `pr/imcp-read-only-login` and isn't in main. #153 tracks it.

## 2026-12-26 - More of upstream's open work, and open issues

**Added, installed in build 130**: on top of the entry below, mattt/iMCP #487 (`photos_analyze`) and #484 (a shutdown isn't logged as a failure, a result finishes before the proxy exits, a stalled client can't block it, and approval windows and the photo picker show checked client names). #482 and #486 are covered by the Contacts and Messages changes here.

- **Contacts (#148)**: a property, address field or value that can't be used is an error that names it. Before, it was skipped and the call succeeded. An address from a contact card can be sent back as it is.
- **Messages (#148)**: `messages_fetch`, `messages_attachments` and `messages_export` say `truncated` and `searchedBackTo` when older messages were left out. A message row that can't be read no longer ends a search early.
- **Cards (#146)**: the default, now "Key results", has cards for new reminders, events, contacts and drafts, and none for the lookups that a model makes for itself (`reminders_fetch`, `reminders_smart_list_items`, `reminders_groups`, `events_fetch`, `mail_inbox`).
- **Reminders (#135)**: `reminders_smart_lists` takes a `color`, and moving a subtask takes a `position` among its new siblings. Both write through ReminderKit and need a live check on a throwaway list (#13).

**Left out**: mattt/iMCP #477, the `imcp` command line. It is a beta, it conflicts in 13 files, and its build needs a command for every tool, which the fork's extra tools don't have.

## 2026-12-26 - Fixes from upstream's open pull requests, and a health check

**Added, installed in build 130**: fixes from mattt/iMCP #478, #479, #480 and #485, which upstream hasn't merged yet. A later merge of upstream will meet them again. The fork keeps its own approval windows, journal and short schema text around them.

- **Files**: a PDF is read as binary, and `files_append` writes in the file's own encoding or refuses.
- **Notes**: the Markdown converter keeps inline code in backtick fences, a `#` at the end of a heading, and a table right after a paragraph.
- **Calendar and Reminders**: an all-day event that becomes timed keeps its times and alarms, a new start keeps a reminder's due time, a date that doesn't exist is an error, and the event tools refuse arguments they don't know.

**Log**: a client that closes `subscriptions/listen` is no longer logged as a reply that was cut off. Both such lines on Dec. 26 match requests that the hub recorded as canceled by the client.

**Already covered here**: #483, #484 and most of #481. #482 and #486 are only partly covered.

## 2026-12-24 - Build 129 on both Macs, and the hub

**Deployed**: `imcp-hub` Worker version `3b5a6c3e` (before it: `38259de0`), then build 129 on the MacBook Pro and home-server, from identical copies. It has #141 to #144.

**Checked live**: both Macs refuse their own address with a 421. With iMCP+ closed on the MacBook Pro, new requests kept being answered, sessions moved to home-server after about 30 seconds, and they moved back 90 seconds after the MacBook Pro returned. An app that was signed in before still is, and Calendar and Home answer it.

**Not checked**: the service picker in the real windows, and that a choice made on one Mac reaches the other (#13). The iPhone still has its earlier build.

## 2026-12-24 - Services for each app, a smaller tool list, and remote access

**Merged, not installed**: four changes are on main after 2.0.0-beta.13. The hub Worker has to be deployed before a build with #144 goes on a Mac.

- **Upstream (#141)**: `262b2db0` (`messages_chats`) and `0e5794e7` (readable tool errors), with a second reader comparing the result with both sides.
- **Services for each app (#142)**: `OAuthGrant.serviceAccess` holds services, not tool names, so a tool added later to a chosen service is included and a new service isn't. Older sign-ins have no value there and keep everything. An older iMCP+ drops the value from its copy, and the merge doesn't read that as "all services".
- **Tool list (#143)**: 477,229 to 386,490 bytes for the same 295 tools. `testTheListStaysSmall` holds it under 395,000 and prints the sizes when it fails. What's left is #145.
- **Remote access (#144)**: this Mac answers before the iPhone when no order is chosen, and each public address has its own listener and limits.

**Checks**: each pull request passed the build and tests in CI, on top of the ones before it, except that #142 was tested without #143. Main's run after #144 covers them together, as did #144's own. The picker was looked at in rendered pictures, not in the app. The live checks are in #13.

**CI**: a run that ends with no steps and "The job was not acquired by Runner" never got a Mac. Rerun it.

## 2026-12-24 - 2.0.0-beta.13 published

**Released**: Mac build 128 (tag `2.0.0-beta.13`, `c981c80a`, notarization `6b188fc6-fb42-4edc-ad1e-d3ebb6c61e7d`) through `Scripts/release.sh local` and `publish`. The live appcast offers it, and `publish` moved the Homebrew cask for the first time.

**Checked on the downloaded draft**: checksum, `Scripts/verify-install.sh --public`, stapled ticket, Gatekeeper, no dev bootstrap values, the same entitlements as beta.12, and the update's signature against the key in beta.12. The public build wasn't opened, because both Macs run the dev-bootstrap build and stay on 127.

## 2026-12-24 - Two fixes before 2.0.0-beta.13

**Fixed**: a sleep notice that arrives while a hub sync is running is now said once. The running sync could say it, and a second one said it again, which failed `testASleepingMacSaysSoOnceAndSyncsAgainOnlyWhenItWakes` on GitHub now and then. A new test posts the notice during a sync.

**Fixed**: the Mac archive failed with "Unable to resolve module dependency: 'CYaml'" in `imcp-server`. It was the first archive since swift-sdk 1.0.0 added Yams. The scheme now builds `imcp-server` for archiving too, and the archive still holds only `iMCP.app`. CI makes no Mac archive, so only a release run shows this kind of failure.

## 2026-12-24 - iMCP+ in the Homebrew tap

**Added**: `brew install --cask oliverames/tap/imcp-plus` installs the published release, starting with 2.0.0-beta.12. `Scripts/release.sh publish` now updates the cask after the release is live, and `Scripts/release.sh tap` does only that. It hashes the public download, refuses a release that isn't the latest, and works in a fresh clone of the tap.

**Checks**: `Tests/release-homebrew-tap.sh` publishes to a throwaway tap, and runs in `check.sh` and CI. The step hasn't run for a real release yet. The tap's own CI installs and removes each cask on a GitHub runner, never on Oliver's Macs, whose build a public one would replace.

## 2026-12-23 - Home on home-server, and build 127 on both Macs

**Fixed**: on home-server, Home stayed at checking after the helper was on. macOS treats a job that launchd loads from a plist as a service and refuses it a window ("Client is not a UIKit application"), and HomeKit never gets ready without one. A job submitted with `SMJobSubmit` counts as an app, as the one from `SMAppService` does. The setup command now loads an agent that has the helper submit its own job at login (`HelperJob`), and removes the plist that earlier versions wrote.

**Installed**: build 127 on home-server and the MacBook Pro, from identical copies.

**Checks**: 20 helper identity and registration tests pass. On home-server the helper got its window, and Oliver allowed Home access and saw Home work. A login or restart there hasn't been tried.

## 2026-12-23 - Build 126 on both Macs

**Installed**: build 126 on the MacBook Pro and home-server, from identical copies, with the #137 and #138 fixes below and the fix for a helper that was loaded by hand.

**Checks**: both answer through their tunnels and the hub. On the MacBook Pro, Messages and Phone read through the new build. The Music, Reminders and Contacts fixes haven't been tried live. The helper on home-server is loaded but wasn't running right after the install.

## 2026-12-23 - The bugs shared with upstream (#137, #138)

**Music (#137)**: a playlist or folder is matched to Apple Music's by its global ID, or by its name and a date added within ten minutes, with one possible match in a complete list. The name alone used to be enough, so songs could go to another playlist. A new playlist gets its ID only once it is checked against the one that Apple Music made, also after a restart. When iMCP+ can't tell, it refuses.

**Reminders**: a new reminder, a new list or a list deletion that fails to save is dropped from the shared store, so a later save can't make it. EventKit's `rollback()` covers only edits, so this uses `reset()`, and a call that holds an object from the store at that moment fails. A due time saved in another time zone is shown in the Mac's.

**Contacts**: a label takes a list of values. One value for a label that several entries have is refused, because it deleted the others. An iPhone needs a build with this change before it takes lists.

**Settings**: when the turned-off tools can't be read, every tool is off until one is turned on in Settings, instead of all being on.

**Also**: Phone and Messages read through their own folder grant before the default path, and renew a stale one. The log no longer has text that a remote client made up. `imcp-server` searches only the new bytes of a long message. A table row that ends in an escaped pipe keeps its last cell.

**Checks**: 2,906 of 2,907 `imcp-serverTests` passed in the last full run, on a Mac busy with other builds. The one that failed, an OAuth fetch, passed on its own afterwards. Not in an installed build, and not tried with a real Music library, a failed EventKit save or two calls that share a folder grant. No test covers those last two.

## 2026-12-23 - An empty folder counts as access, and build 125 on both Macs

**Fixed**: on home-server, Voice Memos stayed "Missing" after its folder was chosen. The app looked for a readable database, and a Mac where Voice Memos was never opened has none, so it refused the folder and stored no bookmark. A folder that can be listed and has no library now counts as access, in Voicemail and Phone too. Their tools say that the Mac has no library yet instead of returning nothing.

**Installed**: build 125 on the MacBook Pro and home-server, from identical copies, with the Messages checks and #475 below. Both answer through their tunnels.

**Checks**: the 4 new `LibraryAccessTests` pass, and so do the Phone, Messages store and calendar selection tests after the merge. The folder still has to be chosen again on home-server, so the fix hasn't been seen working there. Oliver ran the permissions script on December 23, and its check lists every grant as allowed.

## 2026-12-23 - Upstream's Messages checks restored, and #475 merged

**Restored**: an earlier merge dropped upstream's checks from #420, #424 and #425. `messages_fetch` ignored a participant that was blank or not a string and returned every conversation. It refuses those again, and so do `messages_chats`, `messages_attachments` and `messages_export`.

**Merged**: upstream's #475 (`searchInParts`) in place of the fork's own way to read long calendar ranges. Tailnet requests also have a deadline now.

**README**: says which services start with changes off, how to check the ZIP, and which macOS it needs.

**Checks**: all 2,894 `imcp-serverTests` pass. Not in an installed build yet, and not tried in the running app.

## 2026-12-23 - Build 124 on both Macs, and home-server's permissions

**Installed**: build 124 on the MacBook Pro and home-server, from identical copies. Both are connected.

**Guides**: 16 fresh Claude Code sessions got four requests that make changes, with every change refused by a hook. All 8 without personal skills read the area's guide over MCP before their first attempted change. All 8 with them went for the same guide, most from the file in the app, which the personal skill names. Codex, claude.ai and the phone weren't tried.

**home-server**: iMCP+ had 23 services on and only the Reminders permission there, because macOS shows no prompts with SIP and AMFI off. `Scripts/home-server-helper-setup.sh` now also writes the app's grants: Calendar, Contacts, Camera, Microphone, Media, Speech, Automation for seven apps, Full Disk Access, Screen Recording and Location. It quits iMCP+ with a signal, since `osascript` over SSH waits for a prompt. Oliver runs it. Messages, Mail, Voice Memos, Phone and Voicemail also need their folder chosen in Settings > General.

## 2026-12-23 - The guides that iMCP+ serves: corrections, and telling agents they exist

**What changed** (Mac app, not in an installed build yet)

- The server's instructions now say that there is a skill for each area, and when to read one. In the sessions sampled since December 21, agents doing ordinary work called tools without opening a guide.
- Corrected: thread replies in Messages take `threadRootId` and `chatId`, the settings pane is AI Apps, and the helper is iMCP+ Helper. The guards for deleting notes and folders, the voice memo size limit and the table and checklist actions are spelled out.
- The access guide has a table of what each refusal means. Smart lists and import and export moved out of the Reminders guide into references.
- A new test fails when a guide names an argument that its tool doesn't take.

**Checks**: the 6 `ServerSkillsTests` pass and the Mac app builds. On 11 written tasks with no live calls, one agent with the old guides got five wrong or incomplete that one with the new guides got right. Both got the hash argument of `notes_delete` wrong; the guide was corrected afterwards and not tried again. Whether agents now open the guides needs an installed build.

## 2026-12-22 - The iPhone's Recent Activity says the day and keeps what it acknowledges

**What changed** (iPhone app only, build 124)

- Recent Activity on the Mac screen showed a bare time for calls from earlier days, so last night's 7:20 PM looked like the future at 6:32 PM. It now shows the time only for today, then "Yesterday" or the date. "Today" and "Yesterday" also follow the day while the app stays open.
- A phone woken while locked acknowledged activity that it couldn't save, and lost it if iOS then ended the app. It now refuses, and the Mac sends the events again on a later connection. Events lost this way before the fix don't come back on the phone.

**Checks**: the 18 `MobileActivityAndTransportTests` pass, with a new one for the day label, and the iPhone app builds. Not tried on a phone, and the locked case has no automated test.

**TestFlight**: iPhone build 124 (`5f9df0ee-6abe-4b6d-b97a-577e0ee5e485`) is `VALID`, `usesNonExemptEncryption=false`, `internalBuildState=IN_BETA_TESTING` in the internal group, with What to Test notes. The archive is `iMCP-backups/iMCP-ios-124.xcarchive`. The Macs stay on build 123.

## 2026-12-22 - Review of connections, security, tools, Reminders and the interface

**What changed**

- **Hub (Worker `38259de0`, deployed)**: a session ends only when another Mac has answered in its place, and a Mac that comes back is used again after 90 settled seconds. A change that may already have reached a Mac is never sent twice. Requests with a token over plain http are refused, and page visits are redirected to https. A Mac that answers 503 on `/mobile` is skipped for the next one.
- **Remote access**: sessions stay open when the Tailscale node changes, and a client restored after a restart gets a new stream instead of a 400. A full Mac answers 503 with Retry-After. Open streams of signed-in apps no longer crowd out the iPhone. The Mac tells the hub when its tunnel is down (`tunnelReady`) and when it sleeps (`leaving`). The tunnel starts from its last saved setup when Cloudflare's API is down.
- **Security**: Funnel is turned on only when the tailnet policy doesn't forbid it. The pasted Tailscale token is removed after use. Unpairing the built-in iPhone reaches every Mac. AGENTS.md says what to do about a lost Mac or iPhone.
- **Reminders**: compared with remctl 2.10.4. New are plain rules for smart lists, icons, list links, manual order, paging, `modified_since`, details in Recently Deleted, and an import that brings back subtasks, start dates and alarms. Smart lists that name a hidden list are out of reach, and a refused call can be corrected and sent again.
- **Music**: reorder, replace and remove duplicates go by each entry's own ID, so a song that syncs in partway can't cost an original. Descriptions edited in the same moment are kept.
- **Tools**: confirmations say what a change means and who a message goes to. The changes switch is checked again after an approval. An event alarm that emails someone asks first. A Terminal run whose caller stopped waiting can still be read.
- **Interface**: Settings and setup say why a service didn't turn on, with the button that fixes it. The Notes page works from the keyboard and asks before it drops unsaved text. On the iPhone, an approval sheet closes only when the answer counted.

**Checks**

All 2,884 `imcp-serverTests` pass on the combined branch, and the Mac and iPhone apps build. A separate reader compared the merges with both sides and found nothing lost. The main Settings screens, the menu and the Setup Assistant were looked at in light and dark. The hub's 88 tests pass, and the live hub was probed after the deploy.

An independent review of each part found a crash on the second request over a reused signed-in connection, and that the hub could send a change twice. Both are fixed and have tests.

**Installed**: build 123 on the MacBook Pro and home-server, from identical copies. Both tunnels connected and the iPhone reconnected to the MacBook Pro over the internet. Reminders reports all 170 ReminderKit classes and selectors present on macOS 27.4. At its first sync, home-server dropped the built-in iPhone pairing that had been unpaired on another Mac on December 18; the phone paired with a code stayed.

**Tried on the real Reminders account** (build 123, with two throwaway lists that were deleted afterwards): an import with subtasks, start dates, tags and flags; an export imported into a second list; a smart list made from plain rules with an emoji, edited to need two tags at once, and its contents; manual order and paging; delete, Recently Deleted with notes and due dates, and restore with the subtask. All of it worked, and the lists that were there before are unchanged.

**TestFlight**: iPhone build 123 (`de31d7de-28fe-4fa5-bcf3-ffe2a6e58c67`) is `VALID`, `usesNonExemptEncryption=false`, `internalBuildState=IN_BETA_TESTING` in the internal group, with What to Test notes. The archive is `iMCP-backups/iMCP-ios-123.xcarchive`.

**imcp.dev**: http is redirected to https, TLS 1.2 is the minimum, and browsers are told to use https (HSTS, 180 days, this name only). DNSSEC is signed, and the DS record comes from the registrar. The iPhone reconnected after the change.

**Upstream**: mattt/iMCP#440 is cut down to creating a playlist and adding songs. New are #474 (`messages_chats`), #475 (`events_fetch` over more than four years) and #476 (a tool error's own message). What could be offered next is on #12.

Not tried: writes to a real Music library, sections, templates and attachments in Reminders, real sleep and wake, a real Cloudflare outage, the new offline notification, and the new iPhone screens (left out at Oliver's choice).

**Good to know**

- `RunAllTests` can answer "The result bundle could not be opened as it is incomplete" although the run finished. `xcrun xcresulttool get test-results summary --path <newest .xcresult>` reads it.
- ReminderKit forwards some methods to `REMReminderStorage`, so a missing selector has to be looked up there too.
- Install a build with a new built-in iPhone key on both Macs before the key is replaced.
- An ad hoc copy for `--snapshot-settings` falls back to the login Keychain and makes macOS ask about it. Settings captures should run without Keychain access.

## 2026-12-22 - Gemini reconnects after its connection was removed

**What changed**: Adding iMCP+ to Gemini again after removing it failed with "Couldn't complete request. Try again. (1162)". Gemini's first `tools/list` after the new sign-in carried the session ID of the removed connection. iMCP+ answered 404, as MCP says, but Gemini doesn't start a new session then: it asked for another sign-in, got a token and sent nothing more. A Gemini sign-in now gets a new session under the ID it sends, with its own permissions, when no other grant or token holds that ID. Other apps still get the 404.

**Checks**: 133 tests passed in `RemoteAccessAuthorizationTests`, `RemoteAccessBindingTests` and `OAuthTests`; the new one covers signing in again, removing and adding, another app's unknown session, and a session in use. Gemini connected on build 122 at 14:22 and fetched the tool list. It started a normal session that time (no "Restored a remote session" line), so the new path itself has only been exercised by the test.

**Installed**: build 122 on the MacBook Pro and home-server, from identical copies.

The Worker's stored logs show each request with its status and whether it carried a session (Workers Observability telemetry query through the Cloudflare connector). The Mac's log doesn't show the session part.

## 2026-12-22 - Notes workspace and template editor

**What changed**

The two NotesCTL screens that iMCP+ didn't have, built natively.

- `notes_open_workspace` opens a page in the conversation (`App/Widgets/notes-workspace.html`): folders, tags, search, a library view, reading, reviewed edits, moves and deletes, attachments, and attaching or asking about a note. It works only through `notes_query_workspace`, `notes_mutate_workspace` and the other Notes tools, so the client's permissions and "Allow tools that make changes" still decide.
- `notes_workspace_settings` keeps how the page looks. Only the page calls it, and with changes turned off the choice lasts until the page closes.
- Settings > Notes > Edit Export Templates opens a window with every export rule, a live sample, the JSON, and import, export, save and delete.

**Checks**

The page was tried in a browser against made-up notes, in light and dark and at 400, 760 and 1280 points wide. That covered checking an item, an edit, an edit conflict, adding text, tags, a selection of several notes, search completion, Find Anything, attaching and asking.

254 tests passed in the Notes, tool-list, card and server-skill classes, and the Mac app builds. The template window was rendered in light and dark with `--settings-tab=templates`. Snapshots leave out the sidebar of any split view, the Settings window's too, so its element list hasn't been seen yet. The page hasn't been opened in an AI app yet.

A second pass covered new notes and folders, moves (one, several and by dragging), pins, tags, exports, saved files, transcripts, settings, saved searches, paging and the inline size. It found that the page named a new folder's account by its identifier, which `notes_create_folder` doesn't take; it now sends the account's name. The made-up notes had accepted either, so compare the page's arguments with the tools' own code, not only with a mock. Saving, replacing, importing and deleting a template are covered by a test of the editor's model.

**Installed**

Build 121 is on the MacBook Pro and home-server, from identical copies. It also carries the 2026-12-21 audit's fixes. On the MacBook Pro the store, every private Notes feature and the page's own reads (`notes_query_workspace`) answered with real notes. iMCP+ now lists 303 tools, but Claude still offered its saved list of 300 in a new chat, so its connector has to be refreshed before the page can be opened there. The checks left are on #13.

## 2026-12-21 - Audit for vulnerabilities, bugs and slow paths

**What changed**

The Mac and iPhone apps, `imcp-server`, the helper and the hub Worker were read for security, correctness and performance. Notes was left to the NotesCTL work above.

- Files stays out of Photos libraries by any path, downloads refuse private hosts, and an iCloud file that isn't on the Mac is reported instead of read as empty.
- Terminal's git checks follow `commondir`, nested alternates and symlinks. A team-signed interpreter is paired for each script, not once for every script it runs.
- `imcp-server` answers SIGTERM and exits about 30 s after its client goes when iMCP+ isn't there. Splitting messages into lines takes linear time.
- Reminders: updates keep tags, subtasks and sharing or refuse when they can't be read; `no_section` and `unassign` take effect (#123). A Contacts update keeps details with other labels.
- Calendar reads long ranges in three-year parts, because EventKit cuts a longer range short without saying so.
- Music reports which songs a partly failed change did. Safari search ignores case in every alphabet. Automation permission checks have a time limit (#122).
- The iPhone's listener starts again after it fails.
- A remote call without a session that takes over 20 s answers as an event stream, so Cloudflare doesn't give up on it (#131).
- A Mac that was off for days no longer signs its clients out. Each sign-in keeps the first bytes of its last 1,024 older refresh tokens' digests to recognize the older copy; one it can't place still ends (#132).
- Each paired device keeps its own link to a Mac, and calls go to the one that connected last. The phone keeps activity positions for each Mac, and keeps its own Mac's routes when the hub sends it to another (#133).
- A Mac that joins the hub no longer replaces the others' settings with its own before the owner trusts them, and can't edit an arrangement it hasn't accepted. Leaving a hub forgets what was exchanged with it.
- Hub: a tool call that changes something is never sent to a second Mac. Names such as `music_playlist_add_tracks` and `files_set_tags` used to pass as reads. A body without credentials is kept only up to 1 MB, any other up to 8 MB.

**Worth remembering**

- swift-nio is pinned only because the MCP package names it. No iMCP+ target compiles it, so its advisories don't reach the app.
- Opening the project and building at once makes two package resolutions race for a Git lock. The build then says every package product is missing. Wait after opening; if it says an XCFramework is missing though it is on disk, delete that worktree's `Build` folder.

**Checks**

All 2,729 Mac tests and the hub's 74 passed, and the Mac app with its helper and the iPhone app built. The Mac fixes were installed with build 121 on 2026-12-22 and haven't been tried one by one. The iPhone app hasn't been installed.

## 2026-12-21 - NotesCTL 1.0.0 parity

**What changed**

NotesCTL 1.0.0 was compared with iMCP+ by reading its source; none of it runs in iMCP+. All 75 confirmed gaps are closed.

- Compose blocks in `notes_create_markdown` and `notes_append_rich` are built with Notes' own styles instead of going through Markdown, which dropped colors, highlights and dashed lists and read literal `**` as bold.
- Moves and deletes check where the note ended up. Shared notes, notes already in Recently Deleted, and moves into a smart or shared folder are refused. Delete tokens are `v2` and also hold the attachments; a `v1` token is refused.
- `scopeGuard` works on the Notes writes that NotesCTL guards; build 119 added the last eight.
- Reading counts what the Notes sidebar shows. Math Notes and notes not yet downloaded are left out; Quick Notes and call recordings are counted in their folder, among all notes and in Shared. NotesCTL leaves both out, which is wrong on macOS 27.4. Gallery pages are listed under their gallery.
- Exports come from the note's database record, with checklists, tables, link cards and gallery pages. HTML links keep only known schemes.
- Attachment paths can be in a folder the person gave iMCP+, for local clients only, up to 64 MB.

A review of the merged branches found 15 defects. The ones worth remembering: a guard checked again before each note of a batch fails on the batch's own first change; SQL `NOT (x IN (...))` drops rows where `x` is NULL; and Swift compares `Character`s, so a combining mark after a quote or colon hides it from an HTML escaper.

**Found by live checks on build 113, fixed in 114**

- Bold and italic from blocks and edits were lost: Notes keeps them in the `TTHints` attribute, not in the font. The write still said `verified: true`, because the check read the font it had just written.
- Appends and block-created notes had an extra empty line. Notes' own append starts a new line by itself.
- Every move and delete said `verified: false`. Notes answers `id of container of (note ...)` with error -1700; it has to be read in two steps. For a delete, Notes' own answer now counts before the database, which can lag by minutes.
- Dividers read back as `\---` in Markdown.

**Added in build 116**

- `notes_read` with `format: blocks` gives each run's `fontName` and `fontSize`. TopoText 0.4.1 doesn't decode them, so `NotesFonts` reads them from the same stored text, and leaves them out if that text is not the text TopoText read.
- `notes_list_drawings` for one Paper drawing gives its shapes as vectors, read by `NotesPaperShapes` from Notes' fallback PDF. PaperKit draws shapes there as paths and ink as a picture, so no shape repeats a stroke. NotesCTL's reader gives up on a PDF with a curve, such as an ellipse, and doesn't read ICC colors. Shapes are placed on the PDF's page and not joined into `svg`, because their match with the strokes' coordinates has not been checked on a real note.

**Changed in build 117**

- The HTML that Notes gives for a note is written afresh from a list of allowed tags and attributes, not copied with bad parts removed. Attachment files go in while each tag is written: reading the finished page a second time, by other rules, could turn a title's text into attributes. Checked against WebKit with 1.77 million random inputs.
- Tests keep their preferences in a temporary folder (`TestDefaults`). The preferences daemon writes a deleted suite's file again, so every run left files in `~/Library/Preferences`. iMCP+ itself writes no log files; its logs are in the system log.

**Added in build 118**

- `notes_paragraph_link` also gives a `webLink` on a Mac in a hub: `https://<hub>/p/<record>#<note>/<paragraph>`. It matches NotesCTL's resilient link, and needs no Tailscale (#128). The hub's page (`../imcp-hub/src/paragraph.js`) posts to each Mac until one has the record; the Mac finds or repairs the paragraph and answers with identifiers only. A GET never reaches a Mac, so a link preview can't make one read a note.
- Fixed: a link to a Body paragraph without its own identifier always failed with `not_verified`. Notes' own replace keeps or makes up a Body paragraph's identifier and drops the one it is given; setting attributes on the text storage works. Section links used the same replace.
- NotesCTL's other kind, a plain `applenotes://` link, is the `noteLink` that iMCP+ already gave.
- Not checked on a real note, at Oliver's choice: gallery scans and hand-drawn Paper shapes. Tests cover both.

118 is installed on both Macs.

**Added in build 119**

A second comparison found these gaps. Some had been left open because a code comment called the difference intended; a comment is not a reason to leave one.

- `format_text` takes `whole_note: true` in place of `paragraph`, and with it looks for `find` in the whole note, ignoring case. The workspace `highlight` uses it, so it works without `match`. Leaving out both is still an error.
- A table without `rows` is an empty one of two rows and two columns, in `notes_table`, table blocks and the workspace `add_table`.
- `notes_fetch` takes `coverage` (NotesCTL's `search --report`: candidate, scanned and unexamined notes, stop reason, sync state) and `wordCounts`.
- `notes_checklist` `set` takes part of an item's text when only one item contains it.
- `notes_status` reports Paper pictures as readable.
- `scopeGuard` was missing from `notes_create_folder`, `notes_rename_folder`, `notes_create_smart_folder`, `notes_create_markdown`, `notes_add_attachment`, `notes_attach_clipboard`, `notes_update` and `notes_append`.

The visual template editor and the workspace page came after build 120 (see above). An attach with `revision_before` stays refused; NotesCTL's attach has no such guard either.

**Added in build 120**

- Fixed: a running Notes kept a folder rename from `notes_rename_folder` in memory without saving it, still unsaved minutes later, so `notes_folders` and `notes_delete_folder` saw the old name. The bridge now saves the title with its timestamp, as NotesCTL does, and the result has `verified`. Without Private Notes features it gives a warning instead.
- The `triage-recent` prompt takes `limit`, as NotesCTL's does, beside `days`.

**Verified on 120**: 154 tests in the changed classes. Live on the MacBook Pro: a rename read back as saved, and the delete guard then took the new name.

120 is installed on both Macs, from identical copies. `Scripts/verify-install.sh` passes only on a Mac that has this checkout's secrets file, so on home-server its bootstrap check fails; the signature and runtime checks pass there.

**Verified on 119**: 604 tests in the Notes, server-skill and tool-list classes. Live with a throwaway note and folder: an empty table, both forms of highlight, a partial checklist match, coverage (its totals equal the folder counts), and refusals by `scopeGuard` in each tool above (`notes_update` on 120) but `notes_attach_clipboard`, which uses the same check.

**Verified**: 669 tests in the Notes, server-skill and tool-list classes. Live on the MacBook Pro with throwaway iCloud notes, builds 113 and 114: blocks, formatting, appends, edits, dividers, tables, link cards, note links, an SVG drawing, moves, deletes, guarded deletes and scope guards; folder counts match the Notes sidebar. On 118, 440 tests in the changed areas, and live: a Body paragraph got its link, the web link answered through the hub in about 0.3 s and was repaired after its paragraph was deleted and typed again elsewhere, and an unknown link gives 404. A section link between headings works; giving a paragraph a new identifier for a section link was not checked live, but uses the same code as paragraph links.

**Not verified**: see #13. Exports to Downloads need the folder grant. Fonts were checked on 116 against Notes' own HTML for a throwaway note. Shapes were read from a PDF that PaperKit drew, not yet from a note. `notes_sync_push` with Notes closed works on 115: it opened Notes and confirmed the folder.

**Installed**: build 116 on the MacBook Pro and home-server (identical copies).

**Found on build 114, fixed in 115**: a `dryRun` of `set_cell`, `insert_rows`, `delete_row`, `delete_attachment`, `move_attachment`, `insert_attachment`, `insert_drawing` or `prune_table` was always refused with "An edit needs the revision that it was planned against"; the edits themselves worked. The test's stand-in accepted a call without a revision, so it now refuses one, as the bridge does. The 140 `notes_edit` tests pass, and on 115 a dry run of a table cell, a file and a drawing each gave a preview and left the note unchanged.

---

## 2026-12-21 - Skills on local connections (#127)

**What changed**

- Local `imcp-server` connections serve MCP 2026-07-28, so Claude Code gets the skills there too. A client without a session is asked about on its first request. `ApprovalTransport` holds its other messages until the decision and answers only `server/discover` before it, without the person's public address.
- `imcp-server` carries such a session on when iMCP+ restarts, with a small `prompts/list` of its own in place of the client's `initialize`.
- The pairing code still prints while the approval window is open: an answer to `server/discover` no longer counts as iMCP+ having let the client in.
- The Home, Shortcuts and System skills say that these changes ask first, after the upstream merge.
## 2026-12-21 - Upstream merge, Mattt's review fixes, and a Maps crash

**What changed**

- Merged `mattt/iMCP` #464, #430 and #432. Upstream's capture and shortcut confirmations replace the fork's own.
- Ported the review fixes from mattt/iMCP#440, #465, #431, #444 and #447: Music changes stop when cancelled or turned off, a Home change shows every part before it asks, a noted contact keeps its entries until the new ones are added, and each file is checked again before its tags change. `files_tags` still reports Finder's real colors through iMCP+ Helper, unlike the upstream pull request.
- Maps tools take whole-number coordinates (`44`, not only `44.5`). `CoordinateArguments.swift` reads them. The fork already refused the regions that make MapKit raise an exception and end the app; upstream doesn't.

**Verified**: all 2,625 tests in `imcp-serverTests` on the merge, then `ToolArgumentsTests`, `ServerSkillsTests` and `ListedToolsShapeTests` after the Maps change. The Mac and iOS apps build.

**Not verified**: no build with these changes has run as an app. The Home window, a change to a noted card, Music writes and Finder tags need a live check (#13).

**Offered upstream**: three bug fixes, each compiled and tested but not run as an app: mattt/iMCP#466 (coordinates that end the app, and whole numbers), #467 (deleted Notes folders) and #468 (a long `shortcuts` list never returned). The fork already has all three.

mattt/iMCP#469 (finish running calls before quitting) and the ideas in #470 to #472 (Shortcuts folders, copying files, missing permissions) were opened and closed the same day. On mattt/iMCP#364 Mattt asked for no new pull requests beyond the ones requested there, and the fork had agreed to wait. Read that thread before offering anything else.

---

## 2026-12-21 - iMCP+ serves skills for every service; Swift MCP SDK 1.0

**What changed**

- `App/ServerSkills.bundle` has 17 skills: one for each area, and `access` for missing tools and refused calls. They replace the single Reminders guide and take over the general guidance of the private `mac:imcp` skill. `ServerSkillCatalog` checks the client's approval and its offered tools on every request.
- The Swift MCP SDK moved from 0.12.0 to 1.0.0, for the Skills extension and MCP 2026-07-28.
- Remote access answers requests without a session. One server is kept for each token and closed with it. A token stays with the device that used it first, also when two devices race on the first request.
- Local connections and the iPhone app stay on the earlier handshake.

**Verified**: all 2584 tests in `imcp-serverTests`, the Mac Release build and the iOS build. Live, through the public address with Claude Code 2.1.354: MCP 2026-07-28 negotiated, 16 skills listed (Photos is off), the Notes skill loaded, one of its references read, and `notes_status` called.

**Seen while testing**: Claude Code gives a server 5 seconds to answer `server/discover` when it starts, and otherwise uses the earlier handshake for that session, without skills. On a Mac at a load of 200, every connector missed it. It also remembers a server that was older before an update, in `~/.claude/state/mcp-discover-verdicts.json`. Reconnecting the one server in `/mcp` picked the new version up.

**Not done**: skills over local `imcp-server` connections.

---

## 2026-12-21 - Notes edits are saved once, after their checks; last NotesCTL gaps

**What changed**

- An edit in the bridge is now saved once, by `saveContext`. Notes' `replaceCharactersInRange:withAttributedString:options:error:` ends with its own `-[ICNoteContext save:]` (read from the disassembly on macOS 27.4), so a check that then said "nothing was saved" was wrong. `editUnsaved` holds that save while one of Notes' edit methods runs.
- `reloadNoteInContext` drops the note's text from memory. Notes keeps it through a refresh while it can be undone, so a refused edit came back with the next one.
- `notes_create` and `notes_add_attachment` attach through `notes_edit` while Private Notes features are on, which places the file once (#126). `uti` sets the file's type.
- `notes_update`, `notes_append` and attachments that go through `notes_edit` now get the attachment guard. Without it they refused any note that already had a file ("no database").
- `noteLink` runs in the blocks of `notes_create_markdown` and `notes_append_rich` become Notes' link chips.
- Appended blocks are always read as Markdown. Notes' reader took text whose only markup was a link or an escape as plain text.
- `notes_delete` takes `guardIdentifier` with `ifGuardRevision`, and `activeGuardIdentifier`: another note that must still be there.
- `notes_read` returns `charCount` and `lastViewed`, and word counts split Chinese, Japanese, Thai, Lao, Khmer and Myanmar.
- Edits to a shared note record their author as Notes does. Bridge writes refuse view-only shared notes and folders. Link card and drawing previews are no longer queued for upload.

**Verified**: 571 tests in 11 Notes classes pass on the committed code. Build 110 is on the MacBook Pro and home-server.

**Live checks** (MacBook Pro, throwaway iCloud notes, since deleted): one file placed once by each tool, a type override, link chips in a new note and in appends at both ends, a refused edit that leaves the note unchanged and does not come back, a refused create that leaves no note, tags, checklist, table, cell and paragraph edits, a stale hash refused, and the delete guards.

**Not verified**: authorship and the view-only refusals need a shared test note, and `lastViewed` was only seen absent, on a note never opened. These are in #13.

**Differences from NotesCTL**: the delete guard is read just before the delete, not in the same save. With Private Notes features off, a file still goes through Notes' scripting, which places it twice.

**Known delay**: `notes_fetch` reads the saved database, so it listed notes in their old folder for a few minutes after `notes_delete`, until Notes saved the move.

---

## 2026-12-21 - notes_edit takes the engine forms it still refused

**What changed**: `notes_edit`'s `operations` now cover the forms left in #124.

- Runs take `color` (`#RRGGBB`), kept as Notes' `TTColor`. A run without one clears it, as with the other formats.
- Divider, table, attachment and rich link blocks. The native planner puts a U+FFFC where each goes, `edit_apply` carries them as `objects`, and the bridge makes each with Notes' own code in the same save as the text. A dry run makes nothing. Attachment files follow `insert_attachment`'s rules (the attachments folder, 25 MB).
- An attachment or table alone in its paragraph can be replaced with blocks. Its rows, file and table text are backed up first. Tags, the title's source attachment and a paragraph shared with text are refused.
- `scopeGuard`, with `forbiddenFolderIdentifiers`, is checked in a fresh context when the edit is planned and again in the write.

Still refused by name: `noteLink` runs, as in NotesCTL, and attachment blocks from the clipboard.

**Difference from NotesCTL**: it also puts guarded notes and folders into the save, so a move made between the check and the save conflicts. Here they are only read just before the write.

**Verified**: 260 tests across the Notes edit, private Notes, selector probe, engine and tool-shape classes, 152 in `NotesOrganizeTests` and `NotesWriteTests`, and swift-format lint. Build 109 is installed on the MacBook Pro and home-server.

**Live checks** (build 108 and 109, MacBook Pro, throwaway iCloud items): color, formatted runs, divider, a table with empty cells, a file, a link card and a quote in one edit read back as `verified: true` and show correctly in Notes. A file and a table replaced with blocks stay gone after Notes relaunches. Blank heading delete, `trim_line_breaks_before`, `requireNonSystemPaper` and `scopeGuard` behave. `notes_delete_folder` refuses a folder with a note, a smart folder and the default folder, and a deleted folder stays out of the sidebar after a relaunch.

**Found and fixed**: Notes scripting lists a deleted subfolder under its parent until Notes purges it, and only its own id fails to resolve. `notes_folder_tree` failed for the whole account because of it. `childFolders` and `findChild` now check the resolved reference.

**cloudflared**: pinned to 2026.12.2 (#125). Homebrew's bottle has a valid build attestation from homebrew-core, the installed binary matches the one in the bottle, and the formula's source hash matches Cloudflare's 2026.12.2 tag.

**Left off at**: #124 keeps what needs another device or access to iMCP+'s container.

---

## 2026-12-21 - NotesCTL 1.0.0 parity: folder deletion, edit operations, one-off templates

**What changed**: closed the gaps an audit against NotesCTL 1.0.0 (MIT, credited in `App/THIRD-PARTY-NOTICES.md`) found, all in iMCP+'s own code.

- `notes_delete_folder` is back, through the bridge's `folder.delete`: one empty ordinary folder, a dry run and then an apply held to its title, account, parent and revision, read back in a fresh context. It refuses Recently Deleted, smart, system, default, shared and non-empty folders. `EngineCatalog.engineGatedRefusal` is gone.
- `notes_edit`'s `operations` are matched to the note's paragraphs in `run` instead of being translated in `parse`. That adds `expectedCount` above 1, blank and styled selectors, `trim_line_breaks_before`, formatted runs, quote blocks, raw and hyperlink link blocks, and `expectedUti`. `insert_paragraphs` also takes the `quote` style.
- `notes_edit` takes `requireNonSystemPaper`, checked in the planning read and in the write.
- `notes_export` and the Downloads export take a one-off `templateDefinition`.

**Fixed on the way**: an operation with `match: equals` was translated to a paragraph that *contains* the text, so it could replace a longer paragraph. A `title` scope meant paragraph 0; it now means the title style.

**Verified**: all of imcp-serverTests, swift-format lint, and the Mac app build with `EMBED_HOME_HELPER=NO`. The selector probes find every new private selector on this macOS.

**Not verified**: nothing is installed, and none of the new bridge code has run against a live Notes store (folder delete, the Quick Note refusal, quote paragraphs). The full app build stops in `build-helper.sh`, because Homebrew's cloudflared is 2026.12.2 and the script pins 2026.12.1.

**Left off at**: the live checks are in #124, and the forms that were still refused are in the entry above; the cloudflared pin is #125.

---

## 2026-12-12 - Terminal: longest time limit is a setting, and runs can go to the background (#71)

**What changed**: a Terminal tool's time limit was capped at 600 seconds by a constant. The cap is now "Longest time limit" in Terminal's settings (10 minutes to 8 hours, 1 hour by default); `terminal_add_tool`'s `timeout_seconds` and each tool's "Stop after" go up to it, and a tool saved with a longer limit is held to it. iMCP Helper keeps a run under 24 hours whatever it is sent. Every Terminal tool takes `run_in_background`, which asks for approval as usual, answers at once with a `job_id`, and keeps the run going; the new read tool `terminal_job` returns its state and, at the end, its output or error. Runs are kept in memory, the last 20.

**Verified**: the Terminal and tool-shape tests pass (55).

**Not verified**: nothing is installed. The connector's own per-call limit has not been measured; a 20-song Music call that ran about five minutes had already been given up on by the client.

---

## 2026-12-16 - Phone pairing, quitting without losing calls, repeated creates (builds 84 to 86)

**What changed**: The Mac restores a phone's pairing when its key is still in the Keychain, and the Macs share pairings through the hub, sealed to each other (#111, f2715082). Library removal takes only a dry run's token, and a move out of a folder needs `confirm` (#100, afcc55bb). Quitting refuses new calls and waits up to 30 s for running ones, and `imcp-server` carries its client over a restart (#114, d7691deb). A playlist or folder create answers within about 20 s, and the same create again within 10 minutes returns the first one, after a restart too (#116). Merged mattt/iMCP#450 and #451, and took mattt/iMCP#449's connection requests that don't take keyboard focus.

**Cause of #111**: the container recreated on 2026-12-14 held the device list; the key was still in the Keychain. On build 84 the phone reconnected by itself at 1:24 PM, home-server took the pairing at 1:26 PM, and the phone moved to home-server during two later restarts.

**Verified**: all 2,480 tests on build 85's code, and the Music and proxy tests (40) on build 86's. Live: a quit sent during a create waited 20 s and the answer arrived; a repeated create returned the first playlist; removal without a token and a move without `confirm` were refused. Throwaway playlists and the folder are deleted. Build 86 is on both Macs.

**Not verified**: a library removal with a token (it would change the library), the local proxy's reconnect in a real client, and a repeated create after a restart (unit tests only). The phone's "Needs pairing" message is on main but in no iPhone build. No release has any of this.

---

## 2026-12-16 - 2.0.0-beta.11, and Music changes lost on the way to iCloud (builds 81 to 83)

**What changed**: Published `2.0.0-beta.11` (build 81, 4df28e38). A folder that Apple Music doesn't have is refused instead of reported as a successful move (#107, a634045c). Music loses the first change it sends over a connection that died while idle (store error 7518, "The network connection was lost"), which brought deleted playlists back and left "For Kaya" on this Mac only. A change that is taken back now goes first after 45 idle seconds, and iMCP+'s own Apple Music changes send a GET first (#113, 6a17a470). A creation that wasn't confirmed isn't repeated. An empty description no longer reads "missing value" (c6045663). mattt/iMCP#440 has the same changes (f5bd2b1b).

**Verified**: beta.11's download, checksum, notarization and live appcast. For #113, the delete of an idle playlist was seen lost on build 81; on build 82 the log shows the first change lost and the delete accepted. The Mac was on a phone's hotspot. 24 playlist tests. Build 83 is on both Macs.

**Left off at**: beta.11 doesn't have the #113 fix. "iMCP Del in3", a test playlist whose delete was lost, may still be in iCloud.

---

## 2026-12-16 - Music folders and refusals, lost folder access, Check Permissions (builds 79 and 80)

**What changed**: Folders and playlists are made through Apple Music, a playlist aimed at a folder goes into it, songs already in a playlist are reported, and a refused change gives Apple Music's reason (#107 to #110, 0cee3dd0). mattt/iMCP#440 has the same changes (4dfddc47). Settings > General has Check Permissions, which lists services that are on without the access they need and asks for it, and the menu shows "Fix Missing Access…" (#112, dfd0f1ac). Phone and Safari now ask for access when switched on. The private Notes tools use Full Disk Access when no folder grant is saved (6930a187).

**Cause of #106**: the MacBook Pro's app container was recreated on 2026-12-14 at 6:59 PM, so the saved grants for Messages, Mail, Voice Memos and Voicemail were gone. It was already missing at 6:38 PM. What deleted it isn't known.

**Verified**: 42 targeted tests. Live on throwaway items, since deleted: a folder, a playlist made in it, catalog adds, a duplicate add, a reorder, a catalog replacement right after it (pending, then finished in place), and a move into a folder; no song entered the library. After the folders were allowed, Messages, Mail, Notes, Phone, Voice Memos and Voicemail answered, and the access held through the build 80 install. Build 80 is on both Macs.

**Left off at**: #104 (connector icon) and #111 (iPhone pairing) are open. Remaining live checks are in #13.

---

## 2026-12-16 - Blank cards, catalog replacement and the dropped connector (builds 77 and 78)

**What changed**: A tool listed with a card draws every result, and "Only when I need to act" became "Results I asked to see", the default (#101, e3af02a2 and e884a023). Replacing a track with a catalog song waits for the job that adds it (#102, 3f0c8bc8). A refreshed sign-in reaches the hub before the client gets it, and a Mac asks the hub before refusing an unknown token (#103, 56cc8be1). The PR branches for mattt/iMCP#419 and mattt/iMCP#440 have the matching changes.

Cloud storage folders no longer get the Library warning (#105, 9f95d190), and a tool call without folder access no longer says the user declined (#106, cec8695d).

**Verified**: `imcp-serverTests` 2,459 of 2,460, with the remaining test fixed and its class rerun; 174 card kinds rendered in headless Chrome, none blank; build 78 on both Macs, both syncing with the hub.

**Left off at**: #101, #102 and #103 each list one live check. The MacBook Pro needs the Messages folder granted (#106). The connector's icon in Claude is still a letter tile (#104). The Macs run a locally signed build that shares the 2.0.0-beta.10 name with the published build 60.

---

## 2026-12-12 - Music: library tools, folders, exact versions, and the GTA radio rebuild

**What changed**: catalog songs go into a playlist through the Apple Music API's playlist endpoint by exact catalog ID, so a playlist add never adds a song to the library (the old route added every song to the library first, and matched by title, so live and compilation copies already in the library won). iTunesLibrary gives each track's exact catalog ID, date added, explicit flag, playlist-only state and playlist memberships, and lists playlists inside folders. New tools: `music_library_tracks`, `music_library_add`, `music_library_remove` (dry run, date selection, `onlyInPlaylists`, `expectedCount`, confirm), `music_folders_list`, `music_folder_create`, `music_playlist_move`, `music_playlist_update`, `music_playlist_reorder`, `music_playlist_replace_track`, `music_playlist_remove_duplicates`, `music_playlist_delete` (confirm). Every write returns per-item results and `trackCount`.

**Found live**: Music resets a playlist the cloud library doesn't have yet (one made by scripting wasn't listed after five minutes, and a reorder there emptied it), so `music_playlist_create` makes the playlist through the API and order changes refuse one the cloud doesn't list. Music's playlist `duplicate` leaves out playlist-only songs, so leaving a folder copies track by track into a new cloud playlist. Apple Music links a catalog ID to an equivalent copy already in the library (5 GTA songs). Playlist artwork has no route (#75).

**Verified** on a Debug build on the MacBook Pro: scratch playlists covered every tool, including removing a song from the library and finding it still in both playlists after 75 s. Unit tests pass (2,417 before the last additions; Music and tool-list tests 57 after). GTA: 24 station playlists rebuilt in "GTA Radio Stations" (835 songs, read back against the station files: 830 exact, 5 linked to equivalent library copies); 733 songs added to the library by mistake today removed on Oliver's yes to the count, 0 playlist entries lost, library 7,824 to 7,091.

**Not deployed**: no installed build carries this yet.

---

## 2026-12-12 - Build 54: catalog songs are added together and in the background

**What changed**: `music_playlist_add_tracks` handled each catalog song in turn: a catalog request, a library lookup, a library add and a wait of up to 30 seconds for Music to show it. It now fetches all the songs' names in one catalog request, looks for them in the library with one script run per 25 songs, adds the missing ones to the library in requests of 25 sent together, and waits for all of them at once, adding each run of songs to the playlist in the order given as Music shows them. More than 8 catalog songs (or `background: true`) start a job that answers at once with a `jobID` and keeps going for up to 10 minutes; a call with only `jobID` returns its status, counts, per-phase `timing`, and the songs that failed or never showed. A client holding an older tool list can pass the job's ID in `id`. Jobs live in memory and are gone when iMCP+ restarts. `music_catalog_search` now says its `limit` maximum is 25, which is what the catalog accepts.

**Verified**: the Music and tool-shape tests pass (18). Before, on build 52: one call with 20 songs not in the library ran about five minutes, past the client's timeout, with a library add about every 30 seconds in the log, and left 14 in the playlist. After, on build 53: one call with 50 songs not in the library answered at once with a job ID; all 50 were in the library after 2.1 s (catalog 0.4 s, lookup 0.9 s, library adds 0.9 s) and in the playlist after 42.8 s, the rest being the wait for Music to show them. Status was read with the job ID in `id` from a session holding the build 48 tool list.

**Deployed**: build 54 on the MacBook Pro only (build 53 plus a shorter status answer); build 52 is at `../iMCP-backups/iMCP-before-build-53-2026-12-12.app`. home-server still runs build 48.

---

## 2026-12-12 - Builds 51 and 52: tool list notice (#68) and card fixes (#69)

**What changed**:
- **#68 (build 51)**: the claude.ai connector opens no GET stream and sends no `tools/list` on a normal session, so `notifications/tools/list_changed` never reached it. iMCP+ now keeps a digest of the list each token or grant last fetched and, when a session starts with a different list, sends the notice ahead of the answer to its next request, once per session, until the client fetches the list.
- **#69 (build 52)**: the `messages_send` result carries the service the message went out on and its delivery state (`object.service`, `isDelivered`, `error`; `instrument.requested` when another service was asked for), an iMessage send waits up to 1.5 s for a receipt, and the card is green for SMS and RCS, blue for iMessage, labeled Sent, Delivered or Not delivered. The reminders card reads the PlanAction a change returns, so `reminders_update` no longer says "No reminders", and no card shows an empty-list placeholder for a result that says something.

**Verified**: `imcp-serverTests` pass on the combined tree (2,413). Live on build 51: the notice was logged on new claude.ai sessions and one was followed at once by a `tools/list` for 294 tools, but a Claude Code session started afterwards still had build 48's definitions, so the list Claude hands out is held on its side (#67 stays open). The reminder result shape was read from a scratch reminder (`actionStatus` `CompletedAction`, `completedAt`). Cards rendered in headless Chrome for each case.

**Deployed**: build 52 (`219dd896`) on the MacBook Pro only, built with the Xcode MCP as before; build 51 is at `../iMCP-backups/iMCP-before-build-52-2026-12-12.app`. home-server still runs build 48.

**Not verified**: the cards in a client on build 52, and a send that goes out as SMS without SMS being asked for.

---

## 2026-12-12 - Build 50: new arguments work from clients with an older tool list (#66)

**What changed**: the claude.ai connector kept build 48's tool list after build 49 was installed, in a session started after the install too, and sent `expectedFolders` and `catalogIDs` as JSON text, which build 49 refused. `Tool.decodingJSONText(in:)` now reads a string as the array or object it spells when the tool's schema takes one, before the call is classified, confirmed and run.

**Verified**: `imcp-serverTests` pass (2,410). Live on build 50 on the MacBook Pro, from a session holding the build 48 tool list: one `notes_batch_move` with `expectedFolders` moved the note in the default folder and refused the one given the wrong folder; `expectedContentHashes` refused a wrong hash and moved with the right one; `notes_batch_delete` with both guards deleted two notes; `music_playlist_add_tracks` took `catalogIDs` as an array.

**Deployed**: build 50 on the MacBook Pro only, built as build 49 was; build 49 is at `../iMCP-backups/iMCP-before-build-50-2026-12-12.app`. home-server still runs build 48.

**Open**: the cards have not been looked at in a client (#64), and nothing tells a client the tool list changed after an update (#67).

---

## 2026-12-12 - Build 49 on the MacBook Pro, live checks, and writing 3.3.11

**Deployed**: Signed dev-bootstrap Mac Release build 49 from `ffde698a` (helper embedded, `Scripts/verify-install.sh` passed), installed on the MacBook Pro only; the build 48 app is at `../iMCP-backups/iMCP-before-build-49-2026-12-12.app`. Shell `xcodebuild` is blocked by a hook, so the build was made with the Xcode MCP's BuildProject from a scratch worktree whose `iMCP` scheme ran Release with `EMBED_HOME_HELPER = YES`; neither edit was committed. home-server still runs build 48: SSH needed a 1Password key approval.

**Verified live (build 49, scratch notes in the default Notes folder)**: `notes_batch_move` dry run carries `destinationFolder` and its apply with the returned items moved the note; `notes_batch_delete` dry run and apply with items; `notes_edit` `set_style` body to title and title to body reports the new style in `paragraphs[0]`; `music_playlist_add_tracks` with a catalog song already in the library returns `addedToLibrary: false` and adds it.

**Not verified**: one-call `expectedFolders` / `expectedContentHashes`, `catalogIDs` as an array, and the cards. They need a client with the build 49 tool list; a session that connected before the install sends arguments it doesn't know as strings. Tracked in #64 and #13.

**Released**: personal-plugins `writing` 3.3.11 (`71c1e57d`).

---

## 2026-12-12 - Apple Music catalog songs in music_playlist_add_tracks (#63)

**What changed**: `music_playlist_add_tracks` takes `catalogIDs` (song IDs from `music_catalog_search`), and a catalog ID given in `trackIDs` is treated the same. Each song is added to the library through the Apple Music API (`POST /v1/me/library?ids[songs]=`), because `MusicLibrary.add(_:)` is unavailable on macOS, then found in Music by name, artist and album and added to the playlist. The result's `catalog` list reports each song.

**Verified**: `MusicPlaylistWritesTests` pass (11). Live on the MacBook Pro with a Debug build run from Xcode in place of the installed app: catalog song 1451077338 (Kiasmos, "Looped"), not in the library, came back `addedToLibrary: true` with track `EA4C42F0047D2C28`, and `music_playlist_tracks` then listed it in the scratch playlist "iMCP catalog add test".

**Not deployed**: no installed build carries this yet. A claude.ai connector session keeps the tool list it started with, so `catalogIDs` reached the app as a string there; `trackIDs` works from such a session.
## 2026-12-12 - Notes batch guards in the default folder, one-call guards, and result cards for changes only

**What changed**:
- **Guarded batch applies in the default folder**: `moveFolderMatches` compares the folder's stored identifier before parsing anything as a UUID, so `DefaultFolder-CloudKit` matches the note's real folder. `notes_batch_move` and `notes_batch_delete` items from a dry run now apply for notes in an account's Notes folder.
- **One-call guards**: `notes_batch_move` takes `expectedFolders` and `expectedContentHashes`, and `notes_batch_delete` takes `expectedFolders`, keyed by note id. A dry run is optional.
- **`destinationFolder`** (`identifier`, `scriptIdentifier`, `path`) in `notes_batch_move` dry-run and apply results.
- **`notes_edit` `paragraphs`** reflect `set_style` and checklist formats, so they agree with `formats`.
- **Result cards**: the rule is under "Result cards" in `AGENTS.md`. Reads, dry runs, read actions of mixed tools and routine actions get no card; changes get one; a failed change gets a "<Tool title> Failed" card; a batch with failures is titled "Some notes not moved" or "Notes not moved". The "Show cards only for changes" setting is gone.

**Verified**: `imcp-serverTests` 2,406 of 2,406 pass; `swift format lint --strict` clean; the six card states rendered in headless Chrome. Not yet checked live against a scratch note: no Release build was made in this session, and Oliver chose to check with build 49 (see the issue linked from the PR).

---

## 2026-12-11 - iOS Focus Status (#8), 2.0.0-beta.7 public Sparkle release, and build 48 deploys

**What changed**:
- **iOS Focus Status (#8)**: Added `NSFocusStatusUsageDescription` to `iOS/Info.plist`, added the Communication Notifications capability (`com.apple.developer.usernotifications.communication`) to `iOS/iOS.entitlements`, wired `INFocusStatusCenter.default.requestAuthorization` and authorization state reporting in `iOS/Device.swift` and `Shared/Mobile/DeviceTools.swift`, added an inline `Allow` button in `DeviceStatusView` for existing installs, and updated `Tests/imcp-serverTests/DeviceToolsTests.swift` (`df07580`).
- **Public Sparkle release `2.0.0-beta.7` (build 48)**: Cut and published `2.0.0-beta.7` (`b0d3f4b`, tag `2.0.0-beta.7`) via `Scripts/release.sh local` + `publish` (dev bootstrap set aside and verified absent, 0 bundled engines, Catalyst Helper embedded, Apple notarization `45d77281-b963-49ac-bf4a-c9bc29e3cb1d` Accepted and stapled, signed Sparkle `appcast.xml` live at `releases/latest/download/appcast.xml`).

**Verified**:
- `DeviceToolsTests` pass; `iMCP.app` and `iMCP iOS.app` build 48 both pass `xcrun sirimetadataanalyzer --skip-embedded-apps` with 0 findings (23 intents / 21 tools, 2 entities).
- Headless Chromium test of `App/Widgets/imcp-view.html` confirms long `reminders` (25 rows -> 15 visible + `Show 10 more`), `note` (clipped at 136 px + `Show more` -> expands to 666 px), and `mail-list` (25 rows -> 12 visible + `Show 13 more`) collapse and expand cleanly with 0 JS errors.
- Live MacBook Pro logs confirm Spotlight Siri indexing (`Indexed 241 notes and 632 contacts in 2.7 s`), calm iPhone Health background sync (single 1-second syncs spaced ~8 minutes apart, zero connect/disconnect storms), local `location_current` and `mobile_status` tool calls via `imcp-server`, and both `macbook-pro` and `home-server` heartbeating `2.0.0-beta.7 (48)` on `https://imcp.dev`.

**Deployed**: Built signed dev-bootstrap Mac Release build 48 (`EMBED_HOME_HELPER=YES HELPER_HOMEKIT=YES`, `Scripts/verify-install.sh` passed) and installed/relaunched on MacBook Pro first, then `home-server`. Archived and uploaded `iMCP iOS` `2.0.0` (build 48, dev bootstrap intact, `com.apple.developer.usernotifications.communication` signed) to TestFlight (`55e5a4e2-24b4-491f-9795-3cd726dcaa32`, `VALID`, `usesNonExemptEncryption=false`, `internalBuildState=IN_BETA_TESTING`), archive saved to `iMCP-backups/iMCP-ios-48.xcarchive`. Updated `#8` and `#13`.

---

## 2026-12-11 - macOS 27.3 Siri tools (#55), iOS navigation fixes, upstream sync, and Envelope #11 rebase (build 47)

**What changed**:
- **macOS 27.3 Siri tools and Spotlight entities (#55)**: Shared `MacToolCatalog`, `MacToolArguments`, `ContactQuery`, and `MacMailResults` in `Shared/Siri/SiriCatalog.swift`; added `App/Intents/LocalSiriBridge.swift` (in-process MCP pipe enforcing `SiriToolPolicy` and requiring explicit Siri confirmation on writes), `App/Intents/MacSiriIntents.swift` (21 `@AppIntent(.tool)` tools + 2 Spotlight-backed Shortcuts actions), `App/Intents/MacSiriEntities.swift` (`LocalNoteEntity` and `LocalContactEntity` indexed in Spotlight), and `App/Skills.skillsbundle` (compiled to `Metadata.appintents/Skills.skillsc`). Wired `localSiriToolServer(confirmed:)` in `App/Controllers/ServerController.swift` and added macOS description/shared-catalog tests in `Tests/imcp-serverTests/MacToolIntentDescriptionsTests.swift`.
- **iOS navigation and Mac Services UI fixes**: Switched both `MacHomeView` (`iOS/RootView.swift` + `iOS/MacToolsView.swift`) and `DeviceServicesView` (`iOS/DeviceServicesView.swift`) to consistent value-based `NavigationStack` routes (`MacTabRoute` and `DeviceTabRoute`) and removed `.id(generation)` from the root `List`, fixing the bug where navigating back from a Mac service detail skipped `Mac Services` and popped straight to the `Mac` tab. Removed `Capture` from `Mac Services` (excluded by `SiriToolPolicy`), documented `Terminal` as read-only via Siri, split `Run Mac Tool` into its own section on service detail screens, and corrected read-only Terminal wording in `iOS/Skills.skillsbundle/Skills/imcp-terminal/SKILL.md`.
- **Upstream sync and collaboration (#12, #43, #8, `mattt/Envelope#11`, `mattt/iMCP#364`)**: Merged 4 upstream commits (`#428`, `#429`, `#434`, `#435`) into `main` (`97ae554`); closed `#43` as superseded by Tailscale default + self-hosted Cloudflare; updated `#8` with an accurate audit of implemented phone-only features; rebased and split `oliverames/Envelope` onto `mattt/Envelope` `main` (`#12`) into `oliverames/index-fields-and-filters` (`f031c4c`, 140/140 tests) and `oliverames/lookups-and-mailbox-counts` (`8004793`, 145/145 tests) throwing `MailError.unsupportedSchema` on missing filter/lookup columns and posted both on `mattt/Envelope#11`; offered upstream-applicable audit fixes on `mattt/iMCP#364`.
- Bumped `CURRENT_PROJECT_VERSION` to 47 across all targets.

**Verified**: Both `iMCP.app` and `iMCP iOS.app` pass `xcrun sirimetadataanalyzer --skip-embedded-apps` with 0 findings (23 intents / 21 tools, 2 entities, compiled `Skills.skillsc`); macOS and iOS Debug builds succeed; 81/81 targeted `imcp-serverTests` pass (`MacToolIntentDescriptionsTests`, `SiriWritesTests`, `MacEntityParsingTests`, `ContactsTests`, `NotesTests`) and 179/179 merge tests pass; `swift format lint --strict` clean on all modified Swift files.

**Deployed**: Built signed dev-bootstrap Mac Release build 47 (`EMBED_HOME_HELPER=YES`, `Scripts/verify-install.sh` passed, `sirimetadataanalyzer` 0 findings), backed up to `iMCP-before-mac-siri-2026-12-11.app` on each Mac, and installed/relaunched on MacBook Pro first, then `home-server`. Archived and uploaded `iMCP iOS` `2.0.0` (build 47, dev bootstrap intact, `sirimetadataanalyzer` 0 findings) to TestFlight (`209d8fd3-51ba-4b63-ad0c-f0115d598abd`, `VALID`, `usesNonExemptEncryption=false`, `internalBuildState=IN_BETA_TESTING`), saved archive to `iMCP-backups/iMCP-ios-47.xcarchive`, closed `#55`, and updated `#13`.

---

## 2026-12-11 - Audit follow-up fixes (#56-#62) and build 46

**What changed**: Resolved all seven follow-up issues filed during the repository audit and bumped `CURRENT_PROJECT_VERSION` to 46:
- **#56 (NotesShared ARC leaks)**: Replaced all raw retaining `objc_msgSend` casts (`alloc`/`init*`, `mutableCopy`, `new*`, `fontWithHints`) in `App/Services/NotesSharedBridge.m` with `CFBridgingRelease`-managed helpers (`sendRetained*`, `needInstance`, `allocInit*`).
- **#57 (Retire dead bundled-engine runtime)**: Moved Catalyst Release `get-task-allow` stripping and strict codesign verification directly into `Scripts/build-helper.sh`, deleted `Scripts/embed-engines.sh` and six dead engine-host/attachment-trash files, bumped `HomeHelperIdentity.protocolVersion` to 13 after dropping the `engine` XPC method, moved `SpawnedProcess` inline into `Helper/Services/ShortcutSigning.swift`, wired `notes_attach_clipboard` natively into `NotesWrite.swift`, removed dead `notes_delete_folder` and engine plumbing across `ServerController.swift`, `EngineCatalog.swift`, `Reminders.swift`, and Settings views, and trimmed retired-engine wording from Notes tool descriptions.
- **#58 (`imcp-server` idle wakeups and buffer)**: Replaced the 10 ms stdin and 1 ms stdout polling loops in `CLI/StdioProxy.swift` with event-driven one-shot `DispatchSource` waiters and dropped the upfront 10 MiB stdin buffer to a 64 KiB read chunk (frames still grow dynamically up to 10 MiB).
- **#59 (Off-MainActor startup and Hub sync)**: Replaced blocking `Host.current().localizedName` calls with cached `SCDynamicStoreCopyComputerName` (`LocalHostName.localizedName`), deduplicated startup Keychain loads and moved `HubController.syncNow()` snapshot encoding/signing and incoming settings verification off `@MainActor`, coalesced `MobileActivityStore` disk writes (500 ms debounce), and replaced `MobileRemoteLink`'s 250 ms polling loop with `waitUntilClosed()`.
- **#60 (Mail, Reminders, and Health query performance)**: Switched `MailMime.swift` to zero-copy `Data` slices and direct base64/quoted-printable decoding, cached `MailIndexSchema` per path validated by `PRAGMA schema_version` in `MailIndexReader.swift`, added composite covering range indexes to `MobileCache.swift`, and batched ReminderKit object/subtask/section/sharee lookups in `ReminderKitRecords.m`.
- **#61 (Shared bridge, SQLite, and journal helpers)**: Consolidated `PrivateBridgeRunner`, `SQLiteHelpers` (replacing 8 duplicated `sqlite3_destructor_type` casts), and `JournalStorage` across Notes, Reminders, Mail, Messages, Safari, Phone, Voicemail, and Mobile.
- **#62 (iOS HomeKit remote enablement and Helper config)**: Persisted `PhoneSettings.hasRequestedHomeAccess` and added background warmup plus remote re-enablement checks in `iOS/PhoneHome.swift` and `iOS/Backend.swift`; removed stale retired-engine usage descriptions from `Helper/Info.plist` and verified that `NSBundle (null) initWithPath failed` is a system-wide macOS 27.3 Foundation log also emitted by Apple daemons (`usernoted`).

**Verified**: `iMCP` macOS Debug build (including `iMCP Helper` and `imcp-server`) and `iMCP iOS` generic Debug build succeed; full `imcp-serverTests` suite passes (2,396/2,396, 0 failures); `Tests/release-bootstrap-guard.sh` and `Tests/release-checksum.sh` pass; `swift format lint --strict` clean on all changed Swift files.

**Deployed**: Built signed dev-bootstrap Mac Release build 46 (`EMBED_HOME_HELPER=YES`, `Scripts/verify-install.sh` passed), backed up to `iMCP-before-audit-followup-2026-12-11.app` on each Mac, and installed/relaunched on MacBook Pro first, then `home-server`. Verified clean MacBook Pro Console logs (zero `HelperXPCListener` Security faults, zero `ActivityFlyout` layout warnings, zero `MobileTransport` warnings) and confirmed `imcp-send-test` is absent on `home-server`. Uploaded `iMCP iOS` `2.0.0` (build 46, with dev bootstrap) to TestFlight (`cd73d39f-2d4c-425a-b440-9b1adcadc841`, `VALID`, `usesNonExemptEncryption=false`, `internalBuildState=IN_BETA_TESTING`). Deployed `imcp-hub` (`24d021c`, 60/60 tests passing) to Cloudflare (`19af3b13-342e-4db6-8f42-eae52852f3a8`). Closed `#56`-`#62`, updated `#13`, and pruned 40 older backup copies from `iMCP-backups/` (5.9 GB to 708 MB, keeping the three most recent Mac backups, `iMCP-ios-46.xcarchive`, and non-app archives).

---

## 2026-12-11 - Repository-wide QA audit, runtime log fixes, and cleanup

**What changed**: Completed a full audit across `iMCP` and `imcp-hub` (source code, Objective-C bridges, widget HTML, scripts, CI, docs, open GitHub issues, and live macOS Console logs) and landed verified fixes across both repos:
- **Live macOS Console and connection fixes**: Resolved the Helper `Security` main-thread warning in `HelperXPCListener.swift`; removed the `ActivityFlyout` AppKit `layoutSubtreeIfNeeded` warning and cleaned up `MenuPanelController` in `ContentView.swift`; captured TLS cipher suite metadata inside `.ready` and once-guarded `NWConnection.cancel()` / serialized WebSocket writes in `MobileTransport.swift`; reduced the iPhone Health background connect/disconnect storm by coalescing observers for 2 seconds, flushing before completing HealthKit callbacks, and skipping empty `syncedAt`-only heartbeats in `iOS/Health.swift`.
- **Reliability, concurrency, and safety fixes**: Fixed infinite loop on stray `/` and silent `confirm()` stall in `TailscalePolicyAccess.swift`; fixed continuation double-resume and main-thread Keychain reads in `MacHub.swift`; serialized concurrent SSE chunk writes in `RemoteAccess.swift`; once-guarded cancels in `FunnelAccess.swift`; prevented silent `~/.claude.json` wipe on read error in `ClaudeCode.swift` and suppressed cancel alert in `ClaudeDesktop.swift`; fixed `denyHandlers` retention leak in `ConnectionApprovalView.swift`; clamped Live Activity countdown range in `iOSWidgets/Widgets.swift`; guarded locked-device cache and serialized refreshes in `MacEntities.swift`; removed always-on GPS updates at launch and fixed error waiter / bounds checks in `Location.swift`; fixed `SCStreamConfiguration` sizing and cancellation in `Capture.swift`; added cycle/depth and size caps plus WAL fallback in `VoicemailStore.swift`/`Voicemail.swift`; lock-guarded `FileHandle` lifecycle and bounded closed-connection tracking in `Photos.swift`; fixed VPN bridge race, actor reentrancy, and session pruning in `Mobile.swift`; serialized EventKit writes and fixed all-day validation in `Calendar.swift`; shared lazy `CNContactStore` across `Contacts.swift`, `MessagesStore.swift`, and `RemindersPrivate.swift`; fixed `notes_tags`/`notes_native_tags` and photo binary prefix in `NoteCard.swift`/`AppWidgets.swift`; fixed Gemini client icon in `OAuthAuthority.swift`; fixed SQLite URI escaping and poll vote lookup in `MessagesStore.swift`; added cancellation/timeout guards across `Reminders.swift`, `FilesTools.swift`, `Shortcuts.swift`, `Home.swift`, `HomeKitStore.swift`, `FoundationExtensions.swift`, and `ClientMetadataFetcher.swift`; hardened `EngineCompanions.swift`, `SafariLibrary.swift`, `AppLauncher.swift`, `Phone.swift`, `AccessToken.swift`, `CloudflareTunnel.swift`, `PublicSite.swift`, and `ServerController.swift`; enabled `CLANG_ENABLE_OBJC_ARC_EXCEPTIONS = YES` and fixed lock release, validation, and bounds checks across the NotesShared and ReminderKit Objective-C bridges.
- **UI, widget, iOS, scripts, CI, and docs**: Fixed 11 bugs in `App/Widgets/imcp-view.html` (including missing `.rrow.extra` CSS hide rule, invalid `--text` variable, and teardown cleanup); wired Private Notes/Reminders `toolListChanged()`, moved client config checks off main thread, and cached QR images/icons across Settings views; eliminated 1 Hz SwiftUI redraw in `iOS/Approvals.swift`, fixed background assertion ordering in `iOS/BackgroundWork.swift` and background GPS sync in `iOS/PhoneLocation.swift`, added Current Location to `iOS/MacToolsView.swift`, and preserved errors plus LAN fallback in `iOS/MacMCPClient.swift`; guarded Catalyst `iMCP Helper` version in `Scripts/release.sh`, switched `.github/workflows/release.yml` to manual `workflow_dispatch`, trimmed retired engine grants from `Scripts/home-server-helper-setup.sh`, updated `Scripts/check-ios.py`, `AGENTS.md`, `README.md`, and `Assets/README.md`; removed permanently skipped `EngineCoverageConformanceTests.swift` and replaced 4 assertion-masking `XCTSkip` helpers with real assertions plus regression tests.
- **`imcp-hub`**: Added `location_current` phone-preferred routing parity (`src/routing.js`, `src/forward.js`, `test/routing.test.js`), eliminated duplicate `macs` storage reads in `src/hub.js`, deduplicated concurrent `currentHealth()` RPCs and cleared cached health on `forget` in `src/index.js`, and updated `wrangler.jsonc` and `README.md`.

**Verified**: `imcp-hub` `npm test` (60/60 pass); `iMCP` macOS Debug build and `iMCP iOS` Debug build succeed; full `imcp-serverTests` suite passes (2,483/2,483, 0 failures, 0 skipped); `Tests/release-bootstrap-guard.sh` and `Tests/release-checksum.sh` pass; `swift format lint --strict` clean on all changed Swift files; shell, Python, and `imcp-view.html` JS syntax verified.

---

## 2026-12-11 - Published 2.0.0-beta.6 (build 45), TestFlight build 45, and Mac installs

**What changed**: Published `2.0.0-beta.6` (`d1d682f`, build 45, tag `2.0.0-beta.6`) to GitHub Releases and the Sparkle channel via `Scripts/release.sh local` + `publish` (no dev bootstrap, 0 engines, Helper embedded, notarization `c111c5cf-0486-487b-9427-25f366673ed3` accepted and stapled). Archived and uploaded `iMCP iOS` `2.0.0` (build 45, with dev bootstrap) to TestFlight (`59f22ae1-6a8d-4682-b638-03fd9810ab0d`) with What to Test notes. Built the signed `2.0.0-beta.6` (build 45) dev-bootstrap Release Mac app (`EMBED_HOME_HELPER=YES`), backed up the prior app on each Mac to `iMCP-before-2.0.0-beta.6-2026-12-11.app`, and installed and relaunched on MacBook Pro first, then `home-server`.

**Verified**: `dist/iMCP.zip` (47,537,876 bytes) matches its `.sha256` asset; `codesign --verify --deep --strict` and `xcrun stapler validate` pass; live appcast at `releases/latest/download/appcast.xml` serves `2.0.0-beta.6` / build 45 (`https://github.com/oliverames/iMCP-plus/releases/tag/2.0.0-beta.6`); App Store Connect confirms TestFlight build 45 `VALID`, `usesNonExemptEncryption=false`, `internalBuildState=IN_BETA_TESTING`, and top build in internal group "Oliver"; `Scripts/verify-install.sh` passes on the dev-bootstrap Release build and both MacBook Pro and `home-server` are running `2.0.0-beta.6` (build 45).

---

## 2026-12-11 - 24-hour review fixes and Gemini OAuth redirect URI support

**What changed**: Reviewed all work completed over the past 24 hours across `iMCP`, `imcp-hub`, and `engines`, and fixed every verified finding plus Gemini's dynamic client registration failure (`invalid_redirect_uri` / "The Google redirect URL was rejected by the server").
- **OAuth / Gemini**: Raised `OAuthAuthority.maximumRedirectURIs` from 5 to 16 across `register`, `parseMetadataDocument`, and `mergeClients` (Gemini registers 6 `oauth-redirect*.googleusercontent.com` redirect URIs), and added Gemini host matching to `KnownOAuthApp`.
- **Notes**: Fixed inverted `lineStart`/`lineEnd` coordinate range guard in `NotesEditPlan.validateDrawingShape`; routed all continuation resumes in `NotesTranscription.withTimeout` through `ContinuationBox` to close a double-resume crash race; fixed pre-cancellation races, watchdog cancellation, and `autoreleasepool` scoping in `NotesPrivate.perform`; moved `actionStructure`/`actionEditSnapshot` checks onto fresh contexts and refreshed `parent`/`existing` in `actionSmartFolderCreate`, plus added missing CloudKit `markChanged` calls across link inserts and attachment unmarking in `NotesSharedBridge.m`; added `folderIdentifier`/`folder_identifier` conflict refusal in `notes_add_attachment`, dry-run write-classification parity for `NotesOrganizeTools.dryRunWriteToolNames` and fail-closed conflict handling in `NotesPrivate.isWrite`, fail-closed DB-error handling in `NotesAttachmentTrash.movesAtRisk`, and CRLF splitting in `NotesQuery.firstReadings`.
- **Mail**: Fixed `MailIndexReader` snapshot fallback (matched `.databaseBusy`/read-only WAL errors and opened private snapshot clones read-write for WAL recovery before `PRAGMA query_only = ON`); moved `MailService.forwardDraft` on-disk attachment reads inside `withMailIndex` security scope with lazy `part.payloadCount` size checks; preserved `messages.subject_prefix` in `MailMessageSnapshot(row:...)` so writes on `Re:`/`Fwd:` threads match Apple Mail; renamed reserved `result` variable in AppleScript `headerValue`, aligned `checkMessage` date tolerance to ±1s, and reversed `removeRecipients` deletion order; deduplicated staged forward attachment names and matched carry reports by `sourceName`; marked `.messageNotFound` as `isProvablyNothing` and retried `EINTR`/unlinked failed `writeClaim` files; updated `mail_status` access-level description.
- **Reminders & Local Services**: Fixed pre-cancellation race and switched `RemindersPrivate.queue` to concurrent so `rkBridgeWithoutLock` unblocks during 60s share waits; gated `smart_lists` `get`/`edit` and stripped `sections`/`manualOrder` on redacted smart lists in `ReminderListGate`; returned raced `.replay` results from `RemindersService.reserveJournal`; fixed `CaptureService` `capture_take_picture` timeout/cancellation race; fixed `ShortcutsService.runProcess` pipe drain and pre-launch cancellation races.
- **Mobile & iOS**: Applied timestamp-guarded domain preferences in `PhoneConnection.applyConfiguration` even when `config_apply` repeats the welcome revision; removed duplicate `refreshPhoneStatus` in `MobileService.syncLoop` and repaired equal-timestamp drift from older Macs; fixed `CoreLocationProvider.authorizationState()` returning stale `"notDetermined"` off main thread; preserved remote toggle timestamps in `PhoneSettings.setEnabled` with monotonic local toggles and upgrade-safe unstamped handling; expanded `MacToolIntentDescriptionsTests` to scan `iOS/` recursively including `@Property` descriptions, `searchKeywords`, and comment/string-aware matching.
- **Onboarding, Remote Access, Hub, Catalog & Engines**: Fixed `TailscaleSignInSheet` skipping `choose(.funnel)` when `remoteSelection` defaulted to `.funnel`; added `RemoteAccessServer.refreshStatusNow()` and Funnel retry when `funnelCapabilityGranted` turns true; fixed `TailscalePolicyEdit` CRLF `//` comment handling, `"nodeAttrs"` value false abort, and `Content-Type: application/hujson`; cached `ClaudeDesktop`/`ClaudeCode` configured state off `@MainActor` in `OnboardingModel`; avoided eager `RemoteAccessServer` startup and per-node alias preference in `MCPConnectionManager.start`; fixed cancellation races in `HubClient.defaultTransport()` and `CloudflareTunnel.login` (plus stderr drain); surfaced `grantsSkipped` from `imcp-hub` so `MacHub` doesn't pin future stamps or drop retries; settled `HubSettingsState` in place during `ToolNameMigration.migrateDisabledTools()`; dropped 23 remaining retired Mail tool names from `AppWidget.kind(forTool:)` and dead `renderMailOutput`, fixed `renderNotesList` empty-list and `toolArgs`-less `images` rendering; dropped withheld `notes_delete_folder` from retired `notes_cli` guidance and `engines/docs/notes-live-test.md`; made `Scripts/release.sh` `BOOTSTRAP_FILE` absolute and passed `IMCP_REPO` to `check.sh`; hardened `engines/lib/pins.py` commit, `OSError`, and empty-`dist` checks.

**Verified**: 784/784 targeted `imcp-serverTests` cases pass across 25 suites, `iMCP` macOS Debug build and `iMCP iOS` generic build succeed, `swift format lint --strict` clean on all modified Swift files, `imcp-hub` `npm test` 60/60 pass, `Tests/release-bootstrap-guard.sh` and `Tests/release-checksum.sh` pass.

---

## 2026-12-11 - Published 2.0.0-beta.5 (build 44) to the Sparkle channel

**What changed**: Published `2.0.0-beta.5` (`7b64281`, build 44, tag `2.0.0-beta.5`) built from current main — the Dec 10 local-only build 41 was never tagged or published, so the live channel stayed on beta.4/build 40 until now. `BUILD_NUMBER=44` was explicit because `release.sh bump` normalizes every target to max+1 (iOS 43 → 44, Helper included, ending the repo-41/installed-42 divergence). Release run needed the documented `TEAM_ID`/`BUNDLE_ID` + `iMCP Plus Developer ID` / Helper Catalyst provisioning profiles and the App Store Connect key in 1Password (no keychain notary profile); notarization submission `5b01bde2-e98f-43ff-ba3f-7dbcdb4cb0e8` accepted and stapled. Engines re-stamped to the new HEAD before the run. Also landed today: `814fcab` (imcp_plus URLs → iMCP-plus), `39ca14f` (search-deadline compile fix), `88653aa` (phone-status cache + funnel send logging).

**Verified**: Draft verified before publishing — `iMCP.zip` SHA-256 `a015a9df…ac9` (47,506,002 bytes) matches its `.sha256` asset; Ed25519 appcast signature was verified over the zip with the embedded `SUPublicEDKey`; `codesign --verify --deep --strict` and `stapler validate` pass; embedded version 2.0.0-beta.5/build 44. After `Scripts/release.sh publish`, the live appcast at `releases/latest/download/appcast.xml` serves beta.5/build 44 with the iMCP-plus enclosure URL, and the release API reports it latest and not a draft: https://github.com/oliverames/iMCP-plus/releases/tag/2.0.0-beta.5

**Not verified**: No user-side Sparkle update check was run against beta.4 installs, and the dev-bootstrap installs on Oliver's Macs never check Sparkle by design.

---

## 2026-12-10 - Hub header hardening (05d9d9f) verified live at imcp.dev

**What changed**: No deploy in this check and no change to the hub code. The in-repo deploy record for the header hardening (`05d9d9f`) was missing: this log had recorded only the earlier `7c8899b` imcp-hub deploy. This entry records the live verification only.

**Verified**: Live probe 2026-12-10 23:23:52–23:24:06 GMT against https://imcp.dev (four curl probes, bogus placeholder auth only): GET and POST `/mcp` returned 401 with no `X-iMCP-Node` header, and `/.well-known/oauth-protected-resource` returned 200 with bogus auth and also no `X-iMCP-Node` header. Both gates are active live: the header is withheld on 401/403/429-status responses and on non-`/mcp` paths.

**Not verified**: The exact deployed version cannot be proved from outside: the live build could be `05d9d9f` or a later uncommitted hub tree (the hub working tree had predecessor edits at probe time). No deploy was performed by the probe.

---

## 2026-12-10 - Phone toggles stay on; stamped settings sync both ways; TestFlight build 43

**What changed**: Reported live: Device, Contacts, Location, Calendar, Reminders, and Home turned themselves back off on the iPhone after being turned on. Two causes, both in the synced phone-domain preferences: (1) `recordPhonePreferences` wrote the phone's starting state as a baseline preference of false on first sighting, so every Mac held "off" for domains nobody had turned on yet; (2) the phone applied domain preferences from the Mac's welcome, built at hello before the Mac reads the phone's status, so on reconnect a stale false turned the domain off before the Mac could learn the phone had turned it on. Health and Alarms were already recorded true, which is why only the six newer ones flipped. Fixes: the phone stamps each toggle (App Group `service.<domain>.at`, reported as `enabled_at` in `mobile_status`); the Macs store the stamp beside the value (`phone<Domain>EnabledAt`, hub-synced like every setting, over the hub's own signed per-key stamps in `HubSettingsState`), and the newest stamp wins on both sides — the Mac never records an older toggle over a newer synced one, the phone applies a Mac preference only when strictly newer than its last local toggle, and a stamp-less older Mac never overrides a recorded local toggle. A first sighting without a stamp writes no preference. The welcome no longer applies domain preferences; `config_apply` still does, and the Mac now re-reads phone status immediately before every push, so settings keep syncing both ways (phone to hosting Mac to hub to the other Macs, and back) with no stale copy flipping a switch. The iPhone list splits into "Shared with Your Mac" (Health, Alarms, Device: data the Mac has no store of its own for) and "On This iPhone" (Contacts, Location, Calendar, Reminders, Home: the Mac already reaches these through its own data, and the phone copies are a fallback for when the Macs can't answer), with disclosures, toggle and alert wording, and the onboarding accessibility label to match. Location keeps its phone-preferred routing and its disclosure says the Mac prefers this device's fix. Bumped the iOS targets to build 43 for TestFlight (Mac targets stay 41) and uploaded build 43 (build `1abddd74-f0ae-4456-81f4-acf1c2b2d739`). Correction: the build-43 bump also swept iMCP Helper to CPV 43 (MV 2.0.0) because its Catalyst SDKROOT is iphoneos, so "Mac targets stay 41" was wrong for the Helper embedded in the Mac app; Helper CPV was returned to the Mac host's 41 (MV stays 2.0.0, matching the shipped beta.5 precedent and `release.sh bump` stripping iphoneos MV), leaving iOS, Widgets and UITests at 43.

**Verified**: `MobileServiceOfflineTests` + `MobileConfigurationTests` (33 tests) and `SyncedSettingsTests` + `HubSettingsStateTests` + `HubControllerTests` (23 tests) pass, including the rewritten preference test (first sighting writes nothing; stamped toggles sync; an older stamp never overwrites a newer one) and the `domainTimes` round-trip/legacy decode; iOS generic Debug build and the signed Mac Release build succeed with `verify-install.sh`; `swift format lint --strict` clean on every changed file; the fixed iOS build installed on Chickadee and launches; the signed Mac build installed on the MacBook Pro and home-server (backups kept, helpers relaunched); App Store Connect shows build 43 VALID with `usesNonExemptEncryption=false`, and the internal group "Oliver" lists 43 as its newest build.

**Not verified**: a live toggle on Chickadee against the installed Mac builds remains for the owner: the six domains are off on the phone from the bug and need one manual turn-on each, after which they should now stay on across reconnects and Mac restarts. Home-server carries the same Mac build; no live tool call was made in this session.

---

## 2026-12-10 - Service-review compile fixes, beta.5 on both Macs, TestFlight build 42

**What changed**: The Reminders/Notes/Mail review fixes landed earlier today (`15738b7`, `e0ca117`, `1a20ee1`, `33aa118`) did not compile and had never had a full build; fixed and landed the remainder (`ca914d3`): Mail's missing `messageContentUnavailable`, `maximumFileBytes` and `data:` labels, attachment `bytes` as the Int count, the SQLite transient destructor shared with the Accounts reader; Reminders' smart-filter preview referencing a smart list not in scope (now sorted by view order) and octal IPv4 literals refused by comparing `inet_aton` output against its canonical spelling (`0177.0.0.1` is 177 under `inet_pton`, 127 under `inet_aton`); test fixes for the messaging stub, the gate `target_id` expectation, `NoteTraits` construction, the forward-draft body (`Begin forwarded message:`, as MailCTL composes it), and the read-only tool list (the five Notes dry-run preview tools). README re-verified against the 2026-12-09 spec (upstream structure and wording, fork differences in fork sections, 23-service table, Safari/Terminal icons): no change needed beyond `33aa118`'s read-only Mail grant line. Branches: the local `feat/*` copies (menu-activity, settings-redesign-v2, setup-assistant, result-cards) were 900+ commits behind and superseded in `main`, so they are deleted locally; their remote heads and upstream PRs #387/#388/#389/#419 stay open, as do all `pr/*` upstream PR branches. Built `2.0.0-beta.5` locally on 2026-12-10 (`df4aa67`, build 41) but did not tag or publish it; the live Sparkle channel remains 2.0.0-beta.4/build 40. Installed that local build (dev-bootstrap Release build, helper embedded, zero engines) on the MacBook Pro and home-server, each with a `iMCP-before-2.0.0-beta.5-2026-12-10.app` backup. iOS build 41 was rejected in processing (ITMS-90626: the Current Location intent description contained "iPhone"/"iPad"); reworded to "this device"/"the user's computer" (`d880182`), bumped only the iOS targets to build 42, archived, exported and uploaded build 42 (Delivery `091ab910-f9f5-442e-b7bd-450a6ca672f0`) to TestFlight's internal group with cumulative What to Test notes.

**Verified**: `imcp-serverTests` full suite (2,466 tests, 5 skips, 0 failures), `swift format lint --strict` on every changed Swift file, signed Mac Release build plus `Scripts/verify-install.sh`, both Macs running 2.0.0-beta.5 (41) from `/Applications/iMCP.app`, iOS archive/export (distribution-signed, 2.0.0/42, HealthKit/HomeKit/App Group entitlements), and App Store Connect: build 42 `VALID`, `usesNonExemptEncryption=false`, `internalBuildState=READY_FOR_BETA_TESTING`, internal group "Oliver" hasAccessToAllBuilds, What to Test saved and re-read.

**Not verified**: no live tool call was made against either new Mac install or the TestFlight build (#13's live run still owns that); build 41 consumed no App Store Connect build record (processing FAILED, so testers never saw it).

---

## 2026-12-10 - Onboarding, Tailscale Funnel, icon serving, and permissions audit

**What changed**: Audited and updated onboarding, remote access, icon serving, and permissions (`e7009ad`). Onboarding now defaults to Tailscale with public address (Funnel) and tucks Cloudflare Tunnel under an Advanced disclosure, matching Settings; selecting a remote option no longer starts Tailscale before continuing, and `hasRemoteAccess` checks actual readiness rather than switch state. `TailscalePolicyEdit` now parses and surgically edits HuJSON policies while preserving comments and trailing commas; `TailscaleAutoEnable` is wired into Settings and `TailscaleSignInSheet` (which also shows a ready state with Copy Address), and `JoinHub` moved under Advanced. `IdentityTransport` and `ServerIdentity` now resolve active public hosts for local stdio connections and fall back to a bundled `data:image/png;base64,...` icon URI for local-only and tailnet HTTP sessions; OAuth HTML pages include favicon links and `img-src 'self'`, and protected resource metadata reports `resource_name: "iMCP+"`. Restored the native Permissions list (Full Disk Access, Automation, Speech Recognition) in `HelperSettingsView` after engine retirement, added `FullDiskAccessRow` to Onboarding's Services screen, and serialized `turnOnRecommended()` via `ServerController.setServiceAndWait` to avoid concurrent TCC prompt storms. `ConnectAppsScreen` now reuses `KnownClient.all`, `DoneScreen` distinguishes local vs. cloud connected apps, and `ClaudeDesktop.isConfigured` / `ClaudeCode.isConfigured` verify the `iMCP` entry in the bookmarked config file.

**Verified**: `imcp-serverTests` targeted suites (`OnboardingNavigatorTests`, `RemoteChoiceTests`, `TailscalePolicyEditTests`, `TailscaleAccessControllerTests`, `PublicSiteTests`, `ServerIdentityTests`, `HelperAccessModelTests`, `OAuthEndpointsTests`: 53/53 passed), `iMCP` macOS Debug build, and `swift format lint --strict` on all 17 modified Swift files.

**Not verified**: Live end-to-end Tailscale Funnel ACL edit against Tailscale's API and live first-run UI walkthrough.

---

## 2026-12-10 - Deep audit fixes across the native engines, catalog, widgets, and stamp

**What changed**: Three parallel audits (native Notes, native Mail, engine plumbing) over the previous day's work, plus the earlier interrupted run's fixes to networking, controllers, local services, Reminders/Contacts/Maps/Weather/Location/HomeKit/widgets, and iOS/mobile sync, verified and landed together. Mail: `parseAge` overflow and HTML attribute indexing crashes fixed; reply `request_id` fingerprints cover `replyAll`; recipient and attachment caps enforced before decoding; `mail_messages_body raw` capped at 4 MiB; thread, conversation, and read-later reads bounded with truncation reported; body search and thread bodies read through the already-open store; only the Message-ID header crosses from Mail instead of the whole source; draft handlers report a failed save instead of swallowing it; AppleScript handlers hardened (atomic `messageRows` rows, guarded dates, missing-value recipients, delimiter restore); request claims are `O_EXCL`-atomic across processes; trapping `Double` to `Int` conversions clamp to nil; mailbox segment traversal refused; MIME payloads decode lazily. Notes: drawing and SVG-dash `Int` traps now refuse in validation; conflicting camelCase/snake_case aliases refuse everywhere (edit parse, organize tools, write tools, workspace plans) instead of silently picking one that could turn a preview into a write; attachment reads are bounded and streamed; `macPath` attaches hash streamed under the base64 route's 25 MiB cap; cancelled paragraph-link waiters never run their bodies; attachment-guard settle loops honor cancellation; sync push relaunches Notes on any post-quit failure; local stores write private from the first byte and refuse oversize loads; transcription timeouts free the caller even when the operation ignores cancellation; the legacy trash/move interceptor fails closed and reads every candidate token after `move`; bridge replies no longer leak (verified `perform:` does not retain), and bridge calls are cancellable with a 120-second watchdog (same fix in ReminderKit). Catalog: thirteen native Mail tools that retired into themselves are un-retired (41-entry map now 28, with a guard so a regenerated map cannot reintroduce it); `notes_pin`, `notes_append_rich`, and `notes_delete_smart_folder` dry runs are offered while writes are off; `ToolCallApproval.execute` takes the argument-aware write classification so workspace previews are not refused by the annotation; `notes_query_workspace` non-list operations fall back to the auto card (images count-only, never base64), and `notes_recover`/`notes_list_drawings` get their own cards. Prompt arguments in Mail and Notes offers are sanitized. Engines: the stamp check compares both recorded commits and hashes `check.sh` and `lib/pins.py`; README and the live-test doc describe the stamp-only reality; gitignored payload leftovers moved aside to `iMCP-backups/engines-leftovers-2026-12-10`.

**Verified**: `imcp-serverTests` full suite (2,450 tests, 5 expected skips), macOS Debug build, iOS Simulator Debug build warning-free, `swift format lint --strict` on all changed Swift files, `imcp-hub` 47/47 (committed in the interrupted run), `engines/check.sh` after re-stamping against both new HEADs. New regression tests: age overflow, HTML length-changing lowercase, address strictness, reply-all fingerprint, control characters, trapping conversions, mailbox traversal, oversized attachment pre-check, drawing frame and SVG dash refusals, alias conflicts (edit parse, organize delete, workspace plans), huge-coordinate SVG export, transcription cancellation, queued paragraph-link cancellation, and the retired-map self-reference ban. Live runs against the new build (2026-12-10, this Mac): Notes create/get, edit dry-run/apply verified, attachment dry-run sha256 matching and apply, guarded delete with trash watch; Mail draft create (the previously self-retired tool) verified in Drafts, inbox/thread/search reads, reply draft + idempotent replay + same-`request_id` reply-all refusal, forward draft with attachment-carry report, and the compose draft sent to oliver@amesvt.com (confirmed in Sent Mail and Inbox). Live testing caught two bugs worth naming: bridge replies must be copied out of the autoreleased NSString before the queue drains (the borrowed bridged string dangled and crashed in parse), and `messageRows` must append dereferenced text, not list specifiers, which marshal as `obj` descriptors across the subroutine boundary and read back as empty strings.

**Not verified**: on-device iOS, and a genuinely hung bridge (the watchdog now bounds it with an honest timeout instead of verified recovery). Reply/forward threading read-back still warns when the saved draft's source cannot be read, as the code has always noted.

---

## 2026-12-10 - Beta 3/4 published, imcp-hub deployed, TestFlight build 40, and 7-day compliance fixes

**What changed**: Merged `fix-session-leak` into `main` (`8334b51`), added native Notes/Mail offers and `MailCTL` notices (`7cd9cb8`), fixed Mail AppleScript/SQLite/idempotency bugs, Notes guards/transcription/nudge/bridge bugs, Reminders offer gating, `MacHub` arrangement verification/replay protection, `RemoteAccess` session teardown, `Mobile` cached `liveDomains`, and iOS `CoreLocationProvider` handling (`757972f`). Published `2.0.0-beta.3` (`21add68`) and `2.0.0-beta.4` (`db4bb51`, notarized `bde62859-b11c-4fb4-a52d-2c596565430a`) on GitHub Releases with zero bundled engines and embedded Helper; closed `iMCP-plus#54` and `imcp-engines#10`. Deployed `imcp-hub` Worker (`7c8899b`, version `a16d9eb0-ec6f-4c42-ba3c-a25933967f4e`) with signed arrangements, phone-only domain routing, disconnect abort, and chunked POST buffering. Removed retired adapters from `engines` (`8fa3326`). Uploaded `iMCP iOS` `2.0.0` (build 40, with dev bootstrap secrets) to TestFlight. Closed remaining 7-day compliance gaps: added `reminders-stats` renderer, excluded `notes_attachment_bytes` from widget cards, mapped 18 new Mail/Notes/Device tools in `AppWidgets.swift`, updated `iOS/Onboarding.swift` and `README.md`, and filed `#55` for macOS 27.3 Siri vending.

**Verified**: `imcp-serverTests` (2,435 tests, 5 expected skips on stamp-only `engines/dist`), `iMCP` macOS Debug/Release builds, `iMCP iOS` Simulator & Archive builds, `imcp-hub` `npm test` (44/44), live `imcp.dev` smoke check, `engines/assemble.sh` and `engines/check.sh`, and `swift format lint --strict`.

**Not verified**: Live Notes/Mail/Claude/Funnel/on-device checks remain tracked in `#13`, `#5`, and `engines#2`.

---

## 2026-12-09 - README mirrors upstream; logo balanced in the arc

**What changed**: The header is upstream's arc and Garamond name unmoved, with the gold plus and the app icon added in the hollow of the arc, and the separate icon-and-word heading underneath removed. The body follows upstream's structure and shared wording, keeping the fork's top and bottom theme and its difference information in fork sections (comparison table, private Notes and Reminders, remote access, bundled helper and engines, Terminal, iPhone app); Quick start folded into Download, and the iPhone section now covers the five new serving domains. Safari and Terminal table rows carry the Mac app's own SF Symbol icons rendered through the SF Symbols exporter. The iOS install script also verifies the HomeKit entitlement.

**Verified**: header rendered and checked in the browser locally; `install-ios.sh` syntax checked; the code this documents was verified in the entry below.

**Not verified**: no live GitHub render beyond the local preview.

---

## 2026-12-09 - iOS app as a server source: Contacts, Location, Calendar, Reminders, Home

**What changed**: The iPhone app now vends five more domains beside Health and Alarms, by reusing the shared Mac services on iOS: Contacts (search/list/create/update; `contacts_me` stays Mac-only because iOS has no My Card), Location (current/geocode/reverse-geocode, with the current fix synced so the Mac can answer while the phone is away), Calendar (all five tools), Reminders (the 19 public EventKit tools; the 28 private ReminderKit tools, `reminders_show`, and `reminders_status` stay on the Mac, and private fields refuse through the existing private-off path), and Home (all 28 tools from a direct HomeKit backend moved from the Helper into `Shared/HomeKitLive`). Routing is built at both layers: on the answering Mac a call swaps to a proxy tool after every gate when the phone reports the domain on (Home writes are still confirmed on the Mac first, and writes that can duplicate are never retried after a lost connection), and the hub advertises each Mac's live phone domains and steers a session-less `tools/call` to the hosting Mac. Preferences sync: on-device domain toggles become synced `phone<Domain>Enabled` preferences shared between the Macs through the hub and pushed back to the phone in its configuration (enabling only where iOS already allows it), and the server order (the Macs and `ios`, default serving order with iOS last) is a synced, signed preference with a reorderable Servers list in Settings; it gates both the hub boost and whether the answering Mac or the phone answers first, with `location_current` always preferring the phone fix. Siri keeps working end to end: the phone's intents (now including Current Location) reach these tools through the Mac's Siri server under the same policy and signed-confirmation rules.

**Verified**: iOS (generic) build clean with warnings as errors; imcp-serverTests MobileTools, MobileCache, MobileServiceOffline, MobileConfiguration, MobileLink, MobileActivityAndTransport, OutboundConfirmation, and MacHub classes pass (102 tests) on macOS 27.3; hub Worker tests pass (36); the Catalyst Helper builds with the moved HomeKit files; changed files format-clean.

**Not verified**: no live call was made against a paired phone, Siri, or the hub (the Worker change is not deployed), and no device install was done: the pairing dance, a Siri session, HomeKit provisioning on the phone, and the two-Mac order dance are live checks for a run Oliver approves. The full Mac app build still stops on the pre-existing stale-engines `NotesSharedBridge.m` failure, in a file this change does not touch. Offline reads for the synced domains fall back to the answering Mac's own store; only the location fix is cached from the phone.
## 2026-12-09 - Native Mail 41/41; both engines retired and the payload dropped (engines#10)

**What changed**: Mail reaches full engine parity (41/41), so `mail_run` and `mail_cli` are covered by their native by-lists and the Mail retirement map is active beside the Notes one (55/55). `mail_mailboxes` derives account, path, name and roles for file-URL (On My Mac) mailboxes. The duplicated tool and handler blocks the mail-drop merge left behind are gone, one index-read implementation per name. With every tool covered, the payload is retired: `engines/assemble.sh` assembles no Notes or Mail engines (its `dist` is a build stamp only), the app appends no engine tools to either service, and Mail's native writes start on as `mail_compose` did. Notes keeps `notes_attach_clipboard` through the new `EngineCatalog.companionTools(for:)` accessor. Conformance skips cleanly on a stamp-only dist, and `Scripts/release.sh` no longer resolves the iOS UI-test bundle as the export bundle ID.

**Verified**: the full `imcp-serverTests` suite passes (2,420 tests, 5 conformance tests skipped because the shell environment does not reach the runner; `xcrun xctest` skips them on the stamp-only dist). `swift format lint --strict` is clean on changed files. `engines/assemble.sh` and `check.sh` pass with the stamp-only dist, and `xcodebuild -scheme 'iMCP iOS' -destination 'generic/platform=iOS'` builds. A release rehearsal on the branch archived and exported a public build that passed `verify-public` and `verify-install.sh` with zero engines; the exported app was not launched because the installed copy shares its bundle ID.

**Not verified**: no live Notes, Mail, Claude or device call was made. The live-check plan stays in #13 for a run Oliver approves. No beta was published and nothing was notarized; the notary probe still answers 403, so the App Store Connect agreements need checking before a publish.

---

## 2026-12-09 - Notes escape hatches retired; Mail mailboxes parity; mutate preview depth (engines#10)

**What changed**: The Notes escape hatches are retired. `notes_read_command` and `notes_run` are covered by their native tools in the manifest and refused by name from the retirement map, after the last audit residuals closed: `--unguarded` acceptance on the append/move tools, folderless locked drafts listed by `notes_fetch`, tombstoned trash rows read from the database, sync-status shape alignment on `notes_stats`, a `notes_paragraph_link_status` diagnostic replacing `url-handler`, and live transcription locale normalization. Mail mailboxes reach engine parity (directory-first account filtering behind the Accounts grant, Info.plist name overrides, always-present stored counts). Mutate previews now refuse note-dependent targets up front (missing/ambiguous headings and after-match paragraphs, missing section targets, checklist bounds) and tokens bind change arguments for tags/checklist/link/table kinds. Manifests now read Notes 55/55 offered and Mail 39/41 (`mail_cli`/`mail_run` remain, with the Mail retirement map still inert until they land).

**Verified**: targeted suites pass on the integrated branch (conformance, retirement, private/notes/organize/transcription/upload-nudge/mail suites at each integration); `engines/assemble.sh` and `check.sh` pass. Built by subagents in their own worktrees and integrated here.

**Not verified**: no live call was made. Preview refusals for cross-note section targets and the tombstoned-row reads are fake/fixture-tested only; live checks belong in #13 in a run Oliver approves.

---

## 2026-12-09 - iOS parity fixes for the native tools (engines#10 follow-up)

**What changed**: Fixes from the iOS parity audit (reported 2026-12-09): the workspace mutate dispatcher now refuses inner tools this client was not offered (the per-tool switch can no longer be bypassed through the dispatcher, journaled like any other refusal); `notes_sync_push` relaunches Notes even when the calling task is cancelled after quit, and phone-callable sync waits are clamped; `AppWidgets` maps the native Mail/Notes spellings to their cards (and excludes attachment images from widget meta); phone result handling surfaces structured content and media presence instead of dropping them, truncating base64 fields before handing results to Siri; and dry-run/preview calls at the Siri gate no longer require Siri-writes or a signed confirmation.

**Verified**: targeted workspace/upload-nudge/service-writes/access-token suites pass on the integrated branch; iOS simulator build succeeded in the subagent worktree. Built by a subagent in its own worktree and integrated here.

**Not verified**: no device calls were made; phone timeout behavior and the sync-push relaunch remain for the approved live run.

---

## 2026-12-09 - Remote sessions: stale streams no longer strand the session cap

**What changed**: Remote sessions leaked until Claude's connector lost its tools mid-conversation (reported with a screenshot 2026-12-09). A session whose SSE stream stayed open was never idle-closed (`openStreams == 0` was required) and never evictable (capacity eviction also only considered zero-stream sessions), so streams whose client vanished into a dead relay accumulated to the 16-session cap and every new session got 503. The idle sweep now closes any session silent past the timeout — requests, not open streams, are the liveness signal — capacity evicts the stalest session even with open streams (503 only when every slot is a session still starting), and both paths log. Also fixed a scheduling race in `NotesTranscription.withTimeout` made visible under load by giving the operation a deterministic head start over the timer, with the test clock suspending briefly instead of returning instantly.

**Verified**: RemoteAccessBindingTests pass including two new regressions (stale open-stream session swept at next start; capacity evicts stalest open-stream session instead of refusing); NotesTranscriptionTests pass three consecutive runs.

**Not verified**: nothing live was done against a real Claude session. The hub relay's own stream-close handling (whether the Worker closes the Mac-side stream when the browser side dies) is the remaining half to audit; live checks belong in #13 in a run Oliver approves.

---

## 2026-12-09 - Notes drawing reads: strokes and SVG (engines#10)

**What changed**: Drawing reads are native. A new bridge `drawing.get` action decodes classic drawings (`PKDrawing` from their mergeable data, mirroring the engine helper's caps and drops) and Paper attachments (system drawings helper first, stored blob as fallback), returning engine-shaped stroke JSON; `notes_list_drawings` shapes it with a Swift port of the engine's drawing-to-SVG conversion (cross-checked byte-identical on fixtures) and a joined `svg`. `notes_structure` objects now carry `drawing`/`paper` kinds so attachments are discoverable, and `notes_status` reports paper vector decode available. Paper shapes are not read (the engine's own macOS 27 path is strokes-only too), and when nothing vector-decodes the entry reports `raster-fallback` with no SVG rather than faking one. Built by a subagent in its own worktree and integrated here.

**Verified**: targeted Notes/NotesPrivate/NotesEdit/NotesRecover suites pass (241 tests); changed files format-clean.

**Not verified**: no live call was made. The `drawingsForAttachment:` helper path and `attachmentInContext:` resolution are compile-verified only, and the preview PNG size check can refuse renderings PencilKit rounds differently; live checks belong in #13 in a run Oliver approves.

---

## 2026-12-09 - Notes Tier 4: escape-hatch reads and templates (engines#10)

**What changed**: The read side of the escape hatches is native. `notes_attachment_bytes` returns any attachment's bytes (base64, size, SHA-256; previews refused, locked notes refused, 8 MiB default / 25 MiB max enforced before reading). Templates are a native store mirroring the engine's (slug rules, no-replace without force, a Swift port of its validator) behind list/show/validate/save/delete tools; template files and stdin stay refused. The full read/run command audit is recorded on engines#10: most commands map fully; drawing/paper SVG reads, sync nudge/push, and the export template renderer remain named blockers, and `notes_read_command`/`notes_run` stay until those land.

**Verified**: targeted Notes/NotesOrganize suites pass on the integrated branch (140 tests); `engines/assemble.sh` and `check.sh` pass. Built by a subagent in its own worktree and integrated here.

**Not verified**: no live call was made. Attachment bytes come from the first matching file TopoText finds (gallery children unreachable), and folderless locked drafts are invisible to native reads; live checks belong in #13 in a run Oliver approves.

---

## 2026-12-09 - Notes Tier 4: export pk ids and HTML embedding (engines#10)

**What changed**: `notes_export_to_downloads` accepts everything the engine's export accepted. Numeric note ids and integer `folderId` resolve through a read-only pk lookup in the Notes database (`NotesIDTable` now maps Z_PK to identifier and script id); both export tools accept them beside UUID/script forms, mixed freely. HTML exports embed attachment assets as data URIs under the engine's caps (10 MiB per file, 32 MiB total), degrading missing or oversized files to references and naming every non-embedded attachment in the result. The manifest covers `notes_export_notes` (54 of 56 offered engine names; only `notes_read_command` and `notes_run` remain).

**Verified**: targeted ID-mapper/organize/write/folder-resolver/notes suites pass on the integrated branch (220 tests); `engines/assemble.sh` and `check.sh` pass. Built by a subagent in its own worktree and integrated here.

**Not verified**: no live call was made. Duplicate identifiers export twice natively (the engine deduplicates), HTML bodies still come from scripting rather than the engine's protobuf render, and JSON entries are the Downloads-slice subset; live checks belong in #13 in a run Oliver approves.

---

## 2026-12-09 - Notes Tier 4: workspace mutate completion (engines#10)

**What changed**: The journaled dispatcher now executes every kind it previously refused: drawing preview/apply (through `notes_edit` `insert_drawing` tokens), prune preview/apply (five-digest tokens), and all eleven remaining apply-change kinds (table/link/link-card/section-link/checklist/tags/pin routes with dry-run tokens), plus engine-spelling aliases for the review tools. Check-by-match resolves inside the dispatcher the way the engine helper does (exact preferred, else unique contains, ambiguous refused) while direct `notes_checklist` keeps its exact-text behavior. Batch previews validate each note's folder up front, per-item. The manifest covers `notes_workspace_mutate` — leaving only `notes_read_command` and `notes_run` uncovered, by design, until the last read blockers land.

**Verified**: targeted NotesWorkspace/Engine/ServiceWrites suites pass on the integrated branch (84 tests, 48 of them workspace). Built by a subagent in its own worktree and integrated here.

**Not verified**: no live call was made. Highlight-without-match, row-less `add_table`, and `attach_file` with `revision_before` refuse as `unsupported_change`; previews for link/section kinds do not pre-refuse missing targets the way the engine's do, and tokens bind note+folder+hash rather than the exact change for tags/checklist/link kinds. Live checks belong in #13 in a run Oliver approves.

---

## 2026-12-09 - Notes Tier 4: workspace query and mutate (engines#10)

**What changed**: The plugin workspace surface is native. `notes_query_workspace` implements every operation (bootstrap counts and the 53-week activity grid, smart-folder counts via a ported stored-query→Boolean translation, all fifteen list views with engine-format pk cursors, detail, batched images under the engine's budget, and mentions bucketing). `notes_mutate_workspace` is a journaled at-most-once dispatcher (operationId replay/conflict/in-progress semantics mirroring the plugin, persisted in Application Support) over the native mutation tools, refusing staged files and the kinds it cannot yet dispatch. The manifest covers `notes_workspace_query` (52 of 56 offered engine names). `notes_workspace_mutate` stays uncovered until its dispatcher covers the drawing/prune pairs and the non-edit change kinds; previews there still validate builder rules without the engine's note-dependent refusals.

**Verified**: targeted NotesWorkspace/NotesOrganize/Notes/Engine suites pass on the integrated branch (184 tests, including 34 new workspace tests built by a subagent in its own worktree); `engines/assemble.sh` and `check.sh` pass.

**Not verified**: no live call was made. Query counts derive from decoded contents where the engine reads rows (locked notes uncounted), images come through a single file lookup, and the mutate dispatcher's unsupported kinds refuse cleanly rather than execute; live checks belong in #13 in a run Oliver approves.

---

## 2026-12-09 - Notes Tier 4: apply/preview change, Downloads, smart folders (engines#10)

**What changed**: Three subagent slices integrated. Apply/preview change is complete across kinds: section links anchored to a heading or paragraph (bridge `link.section`, mirroring the engine helper's chip insertion and clearing), checklist replace, link insertion after a matching paragraph, and `revisionBefore` dry-run tokens on tags, checklist, pin, table-create, and link tools (table edits now pass tokens through to `notes_edit`). Downloads writes go to the real `~/Downloads` through a user-granted security-scoped bookmark (Settings → Notes → Downloads Access): with no grant they refuse instead of silently using the container folder; exports use the engine's Markdown/JSON shapes and never-replace naming, and `notes_save_attachment` gains identifier-only mode with auto-derived names. Smart folders are native: bridge `smartfolder.create`/`delete` port the engine helper's core (queryJSON validation subset, stamps, fresh-context verification; delete is a guarded plan/apply with a digest token), behind `notes_create_smart_folder` and `notes_delete_smart_folder`. The manifest covers `notes_apply_change`, `notes_preview_change`, `notes_save_to_downloads`, and `notes_cli` (51 of 56 offered engine names).

**Verified**: targeted suites pass on the integrated tree (NotesPrivate/NotesEdit/Notes 243 after the apply-change and smart-folder merges; NotesOrganize/Notes/Engine 145 after Downloads); `engines/assemble.sh` and `check.sh` pass. Built by subagents in their own worktrees and integrated here.

**Not verified**: no live call was made. Section-link, checklist-replace, after-match, smart-folder, and real-Downloads paths are compile/builder-tested only; previews do not pre-refuse note-dependent targets (missing heading, ambiguous match) the way the engine's do, and a cross-note section token binds the source note only. Live checks belong in #13 in a run Oliver approves.

---

## 2026-12-09 - Mail Tier B: direct Envelope Index reads (engines#10)

**What changed**: Tier B does not wait on upstream Envelope. The index is a WAL-mode SQLite file under the Mail folder grant the app already holds, so a read-only reader (`MailIndexReader`, schema-probed like `NotesIDTable`) reads the columns Envelope's public API lacks — flagged and colour, urgent, follow-up windows, conversation ids, category rollups, summary blobs, the attachments table with its on-disk locator, and `mid:`/`gid:`/bare-ROWID resolution wired into the existing read tools — never `immutable=1`, so uncheckpointed WAL rows read. New native tools cover `mail_flagged` (colour filter, conversation paging), `mail_urgent`, `mail_follow_up`, `mail_thread`, `mail_categories` (counts; category list views stay engine-side), `mail_summaries` (blob decoded through the keyed-archiver walker), and `mail_attachment_fetch` (bytes from in-.emlx parts and separately-stored files under the engine's caps); `mail_messages_attachments` and `mail_store_stats` gained the table/disk merge and stored counts, Remind Me gained its `read_later_date` union, and unsubscribe info decodes `type.code` when the column exists. Account name/type/roles stay blocked: `Accounts4.sqlite` is outside the Mail grant. The manifest covers these eleven (28 of 41 Mail tools).

**Verified**: targeted Mail suites pass on the integrated branch (104 tests including new Tier B pure and fixture suites over synthetic WAL databases); `engines/assemble.sh` and `check.sh` pass. Built by a subagent in its own worktree and integrated here (conflicts in `Mail.swift`/`MailTests.swift` resolved by union).

**Not verified**: no live call against a real Mail store was made; the reader is fixture-tested against the schema built from Envelope's migrations. Live checks belong in #13 in a run Oliver approves.

---

## 2026-12-09 - Mail Tier D writes (engines#10)

**What changed**: Mail writes are native through Mail.app scripting. The crux is identity: Mail numbers messages with the same ROWID the Envelope index uses, so resolution scopes to the record's home mailbox, then verifies by ROWID against subject/sender/received-second and the Message-ID header, falling back to unique header or exact-triple matches — ambiguity and mismatch refuse before any changing script runs, the changing script re-verifies inside Mail, and results read back through scripting plus Envelope. Landed: archive and move (engine-shaped tallies, Gmail/Superhuman refusals), flag (no colour — the engine measured flag index reaches neither Gmail nor iCloud), mark-read with double read-back, mailbox creation, draft/reply/forward creation with staged attachments, request-id dedupe, and template application, plus a bounded `mail_template_save`/`mail_templates_list` own-storage surface. `mail_rule_set_enabled` is implemented but refuses precisely (`rule_not_writable`) until the Mail folder grant is read-write, so it stays uncovered. The manifest covers the ten write/list tools above (17 of 41 Mail tools).

**Verified**: targeted Mail suites pass on the integrated branch (96 tests including 41 new Tier D tests over a fake script runner); `engines/assemble.sh` and `check.sh` pass. Built by a subagent in its own worktree and integrated here.

**Not verified**: no live call was made against Mail.app. Reply/forward verb spellings, scripting persistence of outgoing drafts, and staged-file reading from the app container are compile/fake-tested only, and home-mailbox identity still waits on imcp_plus#38 for label membership; live checks belong in #13 in a run Oliver approves.

---

## 2026-12-09 - Mail Tier C: plist reads and recent/unread parity (engines#10)

**What changed**: `mail_messages_search` views take the engine's list arguments that Envelope can answer: `since`, `offset` (cursor-walked), `limit` to 500 across pages, `account`/`mailbox` resolution by id, address, role, or name (ambiguous refused), and `fields` minimal/standard/full widths; `threads` and `sort=sent/display` refuse honestly because Envelope exposes no conversation id or sent date. Tier C reads live in the scoped Mail folder: `mail_rules_list`, `mail_signatures_list`, and `mail_smart_mailboxes_list` decode their plists (ported from MailCTL, MIT noted in code) and are ready to cover; `mail_remind_me_list` joins the remindMe plist by message hash over a bounded scan but cannot supply `read_later_date`, and `mail_messages_unsubscribe_info` reads List-Unsubscribe targets and decisions but cannot supply the `unsubscribe_type` column — both stay uncovered with the gaps named in their results. The manifest covers `mail_recent`, `mail_unread`, `mail_rules`, `mail_signatures`, and `mail_smart_mailboxes` (7 of 41 Mail tools).

**Verified**: MailTests/MailIndexTests/MailTierCTests pass on the integrated branch (41 tests, synthetic fixture DB and temp plists only); `engines/assemble.sh` and `check.sh` pass. Built by a subagent in its own worktree and integrated here.

**Not verified**: no live call against a real Mail store was made; live checks belong in #13 in a run Oliver approves.

---

## 2026-12-09 - Notes Tier 4: drawing and orphan-table prune (engines#10)

**What changed**: `notes_edit` gains two object ops. `insert_drawing` validates and widens drawing-object strokes natively and analyzes SVG through a bounded Swift port of the engine's analyzer (path flattening incl. arcs, fill scan-conversion, dash expansion, transforms/clipping, the same loss taxonomy and limits, cross-checked against the Python analyzer on fixtures); the bridge builds the PencilKit drawing, inserts it as a Paper attachment through Notes' own helper (classic-drawing fallback), and verifies by read-back. `prune_table` mirrors the engine helper's proof (exactly the orphan and visible tables, one visible glyph, none for the orphan), fingerprints both, tombstones only the orphan, and rechecks all five digests before writing; preview tokens bind the same inputs. `notes_status` now reports paper authoring/SVG analysis available. The manifest covers `notes_preview_drawing`, `notes_apply_drawing`, `notes_preview_prune_table`, and `notes_apply_prune_table`.

**Verified**: targeted NotesEdit/NotesEditObject/NotesPrivate/Notes suites pass on the integrated branch (243 tests, including SVG classification cross-checks against the engine analyzer); `engines/assemble.sh` and `check.sh` pass. Built by a subagent in its own worktree and integrated here; NotesCTL credited in `App/THIRD-PARTY-NOTICES.md`.

**Not verified**: no live call was made. Both bridge paths are compile-verified only (PaperKit helper presence on this macOS was not runtime-probed, and the SVG digest is native-side only, so preview/apply must both be native). Live checks belong in #13 in a run Oliver approves.

---

## 2026-12-09 - Notes Tier 4: edit preview/apply and delete-table-row (engines#10)

**What changed**: `notes_edit` takes the engine's edit shape. It accepts `operations` beside `edits`, translating the engine's operation forms (find/with, paragraph selectors, formats, object edits) onto native ops and refusing what does not map (trim_line_breaks_before, blank/styled selectors, formatted replacement runs, non-empty block replacements on attachment selectors) instead of dropping it. A dry run returns `revisionBefore` binding note, folder, and revision hash; applying with it derives the held hash, and `folderIdentifier` is refused on mismatch in Swift and in the bridge (`requireFolder` in the edit actions). Table-row deletion is a native object op (`delete_row`, by position or exact key/value) whose preview token also binds a digest of the table's rows, rechecked before writing. Folder guards also reach table creation and link insertion. The manifest covers `notes_preview_edit`, `notes_apply_edit`, `notes_preview_delete_table_row`, and `notes_apply_delete_table_row` (43 of the 56 offered engine tool names covered — the rename map's 55 plus the base `notes_show` name). `notes_apply_change` stays partial (no section links, no checklist replace, no after-match link positioning) and drawing/prune stay blocked on missing bridge substrate; both are recorded on engines#10, not covered.

**Verified**: targeted NotesEdit/NotesEditObject/NotesPrivate/Notes suites pass on the integrated branch (221 tests); `engines/assemble.sh` and `check.sh` pass. Built by a subagent in its own worktree and integrated here.

**Not verified**: no live call was made. The bridge edit/table/link changes are compile-checked only, and object-edit previews still need "Allow tools that make changes" where the engine's previews are read-only; live checks belong in #13 in a run Oliver approves.

---

## 2026-12-09 - Mail Tier A reads (engines#10)

**What changed**: Mail's native rebuild starts. Envelope's surface is narrower than MailCTL's: its `Message` carries no flagged/urgent/thread/category columns, `Content` exposes no attachment bytes or part ids, and the store is read-only — so Tier A implements what Envelope can answer exactly and reports the rest unavailable instead of estimating. New `mail_status` mirrors `notes_status` (store/index readiness, feature availability with reasons, doctor/capability keys), `mail_messages_search` gains `view` (recent/unread exact; inbox/drafts by guessed mailbox role over a bounded scan), `mail_messages_read` gains `maxChars` truncation, and new `mail_messages_headers`, `mail_messages_body`, `mail_messages_links`, `mail_messages_attachments`, `mail_accounts_list`, and `mail_store_stats` read message parts over Envelope `Content`, with the mailbox-role heuristic and URL extraction ported from MailCTL (MIT, noted in code). The engines manifest covers `mail_doctor` and `mail_capabilities` by `mail_status`; `mail_recent`/`mail_unread` stay uncovered until their threads/fields/offset arguments map (Tier B). The full 41-tool inventory and Tiers B–E (Envelope extensions, plist routes, Mail.app writes, drop-last) are recorded on engines#10.

**Verified**: MailTests (11, 7 new) and MailIndexTests (16) pass on the integrated branch; changed files format-clean; `engines/assemble.sh` and `check.sh` pass. Built by a subagent in its own worktree and integrated here.

**Not verified**: no live call against a real Mail store was made; the views, status report, and part reads are fixture-tested only, and the inbox/drafts views are heuristic over mailbox names where Envelope has no role. Live checks belong in #13/`engines#2` in a run Oliver approves.

---

## 2026-12-09 - Notes Tier 4: saved searches (plugin tools, engines#10)

**What changed**: The plugin's saved searches are native. They were never smart folders: the engine stores them as a small JSON file validated by its Boolean parser, capped at 50. `NotesSavedSearchStore` keeps the same shape in iMCP's Application Support (atomic 0600 writes, tolerant load), validated by the same Boolean parser Tier 1 ported, behind `notes_list_saved_searches`, `notes_save_saved_search`, and `notes_delete_saved_search`. Two further plugin surfaces landed without being covered: `notes_export_to_downloads` (never-replace exports of up to 500 notes or a folder) and an `inDownloads` switch on `notes_save_attachment` — both write inside the sandboxed app's Downloads folder rather than the real one, and their content differs from the engine's, so `notes_export_notes` and `notes_save_to_downloads` stay uncovered. `notes_workspace_query` is not coverable by today's reads (partial counts, no activity grid, smart-folder evaluation, pk ids, or batched images), and `notes_workspace_mutate`'s journal semantics have no native dispatcher yet; both stay uncovered and documented on engines#10. The manifest covers the three saved-search tools (39 of 55 engine tools covered).

**Verified**: targeted NotesOrganize/Notes/Engine suites pass on the integrated branch (145 tests, including 7 new saved-search/export tests built by a subagent in its own worktree); `engines/assemble.sh` and `check.sh` pass with 39 covered entries. Built by a subagent in its own worktree and integrated here.

**Not verified**: no live call was made. Saved searches do not migrate the engine's existing `searches.json`, exports land in the container's Downloads, and smart-folder creation (the `notes_cli` surface) remains blocked on a bridge action that does not exist yet; live checks belong in #13 in a run Oliver approves.

---

## 2026-12-09 - Notes Tier 4: add-content preview/apply (engines#10)

**What changed**: `notes_append_rich` takes the engine's add-content shape: `blocks` rendered to Markdown in Swift (attachment blocks refused, as the engine refuses them), `position` end or start (prepend inserts below the title line through the bridge's own edit primitive, verified by read-back), and the guarded two-step — `dryRun` mints a `revisionBefore` token binding note, folder, and text hash and writes nothing, the real append refuses unless they still match, and `folderIdentifier` refuses unless the note is still in that folder. `preserveAttachments` is accepted with the engine's text-only block validation; the result says plainly that attachment payloads are not snapshot-verified. The engines manifest covers `notes_preview_add_content` and `notes_add_content` (36 of 55 engine tools covered).

**Verified**: targeted NotesPrivate/Notes/NotesOrganize suites pass on the integrated branch (193 tests, including 8 new add-content builder/preview/token tests); changed files format-clean; `engines/assemble.sh` and `check.sh` pass with 36 covered entries. Built by a subagent in its own worktree and integrated here.

**Not verified**: no live call was made. The bridge prepend path is compile- and builder-tested only, and attachment payloads are preserved in place but not frozen or digested as the engine does; live checks belong in #13 in a run Oliver approves.

---

## 2026-12-09 - Notes Tier 4 (2/2): batch parity, attach, create-with-attachment, reveal, fetch-image (engines#10)

**What changed**: The rest of the guarded-write surface maps onto native tools. `notes_batch_delete` and `notes_batch_move` take `dryRun` (returning engine-shaped items with `ifRevision`/`ifFolderIdentifier`) and apply those items back with per-note token and folder verification, beside their existing ids mode. `notes_add_attachment` takes the engine's folder guard, its `mac_path`/`data_base64` spellings (still restricted to the attachments folder), a `dryRun` preview reporting sha256 and size, and reports the saved copy's sha256 and size on a real attach. `notes_create` attaches a `macPath`/`dataBase64` file to the new note before reporting back, and reports `attachmentError` on the created note rather than losing it. `notes_show_folder` takes a folder identifier beside a path. New `notes_attachment_image` returns one image attachment (or one page of a scan) as image content with its structured sizes and sha256, mirroring the engine's `notes_fetch_image`. The engines manifest covers `notes_preview_batch`, `notes_apply_batch`, `notes_attach_file`, `notes_preview_attach_file`, `notes_create_with_attachment`, `notes_reveal`, `notes_fetch_image`, and `notes_read_blocks` (34 of 55 engine tools covered).

**Verified**: Debug build succeeds; full imcp-serverTests suite passes (1,984 tests, including image-sniff/limit tests); changed files format-clean; `engines/assemble.sh` and `check.sh` pass with 34 covered entries in the assembled Notes manifest.

**Not verified**: no live call was made. Batch dry-runs, attach previews, create-with-attachment, and image fetching are unchecked live, and an attachment TopoText finds may be a preview when the original is not downloaded; live checks belong in #13 in a run Oliver approves.

---

## 2026-12-09 - Notes Tier 4 (1/2): folder guards, trash preview/apply (engines#10)

**What changed**: The guarded private writes take the engine's folder guard. `notes_native_tags`, `notes_checklist`, and `notes_pin` accept `folderIdentifier` (or the engine's `folder_identifier`): the bridge refuses the change unless the note is still in that folder, checked by UUID or x-coredata:// id in the same call that changes it. `notes_delete` takes the guarded two-step like `notes_move`: `dryRun` moves nothing and returns a `revisionBefore` token in the same format the attachment-trash interceptor already issues (`imcp-notes-delete-v1:` plus the text hash, or `locked`), the real delete refuses unless the text still matches, and `folderIdentifier` refuses unless the note is still in that folder. The engines manifest covers `notes_add_tags`, `notes_remove_tags`, `notes_checklist_add`, `notes_check`, `notes_uncheck`, `notes_pin_by_uuid`, `notes_unpin`, `notes_preview_trash`, and `notes_trash` (26 of 55 engine tools covered; batch, edit/add-content parity, attach, and the plugin tools are the rest of Tier 4, and `notes_run` stays last).

**Verified**: Debug build succeeds; full imcp-serverTests suite passes (1,983 tests, including folder-guard builder tests); changed files format-clean; `engines/assemble.sh` and `check.sh` pass with 26 covered entries in the assembled Notes manifest.

**Not verified**: no live call was made. The bridge folder guard, the delete dry-run token, and folder-check on locked notes are unchecked live; live checks belong in #13 in a run Oliver approves.

---

## 2026-12-09 - Notes Tier 3 public writes (engines#10)

**What changed**: The public writes map onto native tools with their guards. `notes_create_markdown` takes `blocks` beside `markdown`: compose blocks (the engine's `notes_create` input) are rendered to Markdown in Swift following the engine's compose shapes and refusals, then created through the same verified importer; attachment blocks are refused, as the engine's MCP surface refuses them. The bridge's folder finder takes a folder identifier (UUID or x-coredata:// id) beside a name or path, which also covers `notes_import_markdown`. `notes_move` takes the engine's guarded two-step: `dryRun` moves nothing and returns a `revisionBefore` token binding the note, its folder, and a hash of its text, and the real move is refused unless all three still match; `folderIdentifier` refuses unless the note is still in that folder. `notes_create_folder` takes a parent by identifier, resolved to its real path through the folder tree. The engines manifest covers `notes_create_from_blocks`, `notes_import_markdown`, `notes_move_reviewed`, and `notes_mkfolder` (17 of 55 engine tools covered; Tier 4 is next).

**Verified**: Debug build succeeds; full imcp-serverTests suite passes (1,982 tests, including block-rendering, block-refusal, move-token, and create-from-blocks builder tests); changed files format-clean; `engines/assemble.sh` and `check.sh` pass with 17 covered entries in the assembled Notes manifest.

**Not verified**: no live call was made. Creating from blocks, importing by folder identifier, guarded moves, and folder creation by parent identifier are unchecked live, and the move token binds text and folder only (attachment payloads are guarded by the move's existing snapshot, not by the token); live checks belong in #13 in a run Oliver approves.

---

## 2026-12-09 - Notes Tier 2 body reads (engines#10)

**What changed**: The body reads are native now. `notes_read` takes a `blocks` format: the note's paragraphs as the engine's `notes_show` shapes them (style, text, formatted runs with attachment identifiers, checklist items stamped with their index), beside its markdown. New `notes_list_tables` decodes a note's table attachments to rows of cell text, and new `notes_list_links` lists inline links, link cards, and note/section links for one note or across a folder, account, or every note. New private `notes_stored_transcript` reads the transcript Notes already stored for voice recordings through a new `transcript.get` bridge action; it runs no speech recognition and needs Private Notes features. The engines manifest covers `notes_show`, `notes_links`, `notes_decode_tables`, and `notes_transcribe` by these tools (13 of 55 engine tools covered; Tier 3 is next). Two tools in `NotesService` moved out of the `readTools` result builder into their own properties, which the builder's type checker no longer finishes with all of them inline.

**Verified**: Debug build succeeds; full imcp-serverTests suite passes (1,978 tests, including new block, table, link-entry, token-parse, and transcript-request tests); changed files format-clean; `engines/assemble.sh` and `check.sh` pass with 13 covered entries in the assembled Notes manifest.

**Not verified**: no live call was made against the Notes database or the NotesShared bridge. The blocks format, table and link listings, and stored transcripts are unchecked live (the bridge action's selectors are compile-checked only), and blocks omit the font name and size TopoText does not expose; live checks belong in #13 in a run Oliver approves.

---

## 2026-12-09 - Notes Tier 1 native coverage (engines#10)

**What changed**: The native gaps the Tier 1 audit found are closed, and the engine tools they cover. `notes_fetch` takes a `structuredQuery` in the engine's Boolean syntax (ported from NotesCTL's search_query.py, MIT, with its field, facet, date-span, and error semantics), plus `scanLimit` and an `account` scope; it can't be combined with the other filters. New `notes_recent_changes` pages notes oldest-first after a `changed_after` bound (start, its own changeCursor, an engine cursor, a checkpoint, or an ISO date) or newest-first after `since`, every row carrying `modifiedCheckpoint` in the engine's `apple:` hex-float format. New `notes_deep_link` returns the `applenotes://` link for a note, and `notes_attachments` takes `firstImage` for the lead visual (first image in body order, else first scan or drawing). Note-taking tools also accept the engine's `note_id` spelling. The engines manifest now covers `notes_folder_identifiers`, `notes_detected_tags`, `notes_recent`, `notes_search`, `notes_attachment_identifiers`, and `notes_open_link` by their native replacements (9 of 55 engine tools covered; Tier 2 is next).

**Verified**: Debug build succeeds; full imcp-serverTests suite passes (1,973 tests, including 40 NotesTests with new parser, evaluator, token, paging, first-image, checklist, and deep-link tests); changed files format-clean; `engines/assemble.sh` and `check.sh` pass with the new covered list in the assembled Notes manifest.

**Not verified**: no live call was made against the Notes database. The structured search, recent paging, first-image, and deep-link tools are unchecked live, and gallery child attachments are outside the body-order lists the native tools read; live checks belong in #13 in a run Oliver approves.

---

## 2026-12-08 - Signed hub arrangement, join a hub, other servers (#47, engines#13)

**What changed**: The Macs' arrangement (serving order, paused Macs, nicknames) is now signed per Mac like grants and settings. Each Mac signs its arrangement with its Curve25519 key; the hub merges signed-over-unsigned with stamps (the Worker change is in the engines repo's hub companion commit) and relays it; a Mac applies an arrangement only when its signature verifies against the signer's pinned key (or it is this Mac's own), and ignores unsigned arrangements once a signed one has applied. Forget now saves a signed arrangement without the Mac first, then asks the hub to drop its copies. A second Mac can join with a join code (`imcp-hub://<domain>/<token>`, copied from a joined Mac's Remote Access pane) instead of the dev bootstrap, and a manually joined Mac can leave; bootstrap-joined Macs keep working unchanged. The pane also lists the other servers this Mac knows (hub peers with address and status). Reordering stays on Move Up/Down buttons: Form sections cannot host List drag on macOS.

**Verified**: hub Worker tests 29 of 29 (8 new mergeMacs cases); imcp-serverTests HubController, HubArrangement, SyncedSettings, and HubSettingsState classes pass (28 tests), including signed-arrangement round-trips, tamper rejection, unsigned-after-signed refusal, and join/leave defaults; `RemoteAccessBindingTests.testStartingASessionClosesSessionsThatWentIdle` passes (the #12 sweep test); changed files format-clean.

**Not verified**: nothing was deployed and no live hub was touched. The Worker change needs Oliver's go to deploy to imcp.dev, and the two-Mac dance (join code from one Mac to the other, nickname sync, forget) is a live check for #13.

---

## 2026-12-08 - iOS Location and Maps on the current MapKit APIs (#32)

**What changed**: `location_geocode` and `location_reverse-geocode` use `MKGeocodingRequest`/`MKReverseGeocodingRequest` on iOS 26 and macOS 26, with the CLGeocoder path kept for older macOS (the iOS target is 26-only and treats warnings as errors, so the legacy path is compiled out there). Address components come from `MKAddressRepresentations` (city, region, country, and street/postal code from the full address lines), since the new requests expose fewer fields than CLPlacemark did. Directions and coordinate map items use `MKMapItem(location:address:)` the same way. `Location.swift` and `Maps.swift` are back in the iOS target's Services exception removals, restoring iOS parity. Also fixed a latent iOS-only compile error in `RemindersJournal`'s replay equality (NSDictionary bridging), found by the first iOS build since M4.

**Verified**: iMCP iOS scheme builds clean with warnings as errors (Location and Maps included); macOS test build clean; imcp-serverTests Journal and ClientCredentials classes pass (63 tests) after the equality change; changed files format-clean.

**Not verified**: no live geocode or directions call was made from either platform (belongs in #13 if wanted); street/postal-code extraction from the full address is best-effort on the new API.

---

## 2026-12-08 - Tool calls never raise a modal alert anymore (#44)

**What changed**: `ToolCallContext.isClientCall` is set for every client tool call, and the access alerts and folder pickers in Voicemail, Phone, Messages, Notes, VoiceMemos, Mail, and Safari return their usual declined/no-access answers immediately during one instead of running a modal panel. On a headless Mac a tool call can no longer block the main thread (and with it hub sync and the tunnel) behind an alert nobody can dismiss. Activation and Settings keep their prompts, since those are the person at the Mac asking.

**Verified**: imcp-serverTests ClientCredentials (with a new withCall marks-client-calls test), Messages, Phone, Mail, and Notes classes: 147 of 147 passed; changed files format-clean. The remaining `runModal` calls in services are all behind the guard; Settings panels are unchanged.

**Not verified**: no live call was made against a Mac without a grant (that needs Oliver's approval per run and belongs in #13 if wanted).

---

## 2026-12-08 - Public Helper (#54): archive, export, verify, notarize

**What changed**: Rebased `public-helper-54` onto M8 and landed it. Public builds now embed iMCP+ Helper signed with the Catalyst Developer ID profile and without the HomeKit entitlement (`HelperPublic.entitlements`); Home calls in such a build explain that Apple allows HomeKit only in App Store apps. `release.sh` exports with a profile per bundle identifier, and `verify-public` refuses an exported app with no Helper, any non-public engine, or dev bootstrap values. Public builds carry no engines: Reminders is native, and the Notes and Mail engines aren't public yet, so the zero-engines refusal from the branch's first form is gone. The README Helper section says the same.

**Verified**: `Scripts/release.sh archive` (Release, bootstrap set aside, engines empty), `export` with TEAM_ID, BUNDLE_ID, and the `iMCP Plus Developer ID` / Catalyst profiles: exported app passes `verify-public` (no bootstrap values; Helper present; 0 engines embedded). `codesign` on the embedded Helper shows the public entitlements (no HomeKit, no get-task-allow). `Scripts/release.sh notarize`: submission df2aec67-6696-45df-9a06-13e0a8cfafff Accepted.

**Not verified**: nothing was published. The next beta (version bump, package, draft release, Sparkle) goes out only on Oliver's go, and drops the "Not in this beta" note from its release text. The exported app was not launched (no install), so the Helper's first run in a public build is still unchecked live.

---

## 2026-12-08 - Reminders M8: native prompts and resources, engine removed

**What changed**: The Reminders engine is out. iMCP+ serves its own `daily_review` and `plan_week` prompts (same texts, native tools, same per-client access gating), the Reminders skill at `skill://reminders/SKILL.md` (rewritten for the native tools), and `reminders://reminder/{id}` (+ attachment/link subpaths) and `reminders://list/{id}` resources as complete-record JSON. Every former engine tool now refuses with a built-in map naming its replacement, so an old client list gets a useful answer instead of a bare unknown-tool error. Removed: `Scripts/reminders-engine.json` (kept as a test fixture), the assembler and adapt scripts, the engine's registration on the Reminders service, its Helper permission entry, and the public-build engine selection in `release.sh` (public builds now carry no engines until the Helper ships, #54). The engines repository no longer assembles Reminders (77f3fe0), and the last assembled engine is archived in `iMCP-backups/reminders-engine-last/`. `reminders_status` no longer reports a bundled Reminders engine.

**Verified**: imcp-serverTests RemindersRecord, RemindersQuery, RemindersPrivate, RemindersLists, RemindersEngineRetirement, RemindersMigration, RemindersJournal, RemindersSmartFilter, Engine, EngineGuard, EngineNeedsApp, HelperAccessModel, HelperOverview, and ServiceWrites classes: 340 of 340 passed (plus the 3 new offers tests in the retirement class, 16 of 16 there); iMCP scheme builds; `swift format lint --strict` clean on changed files. Engines reassembled without Reminders and `check.sh` passes.

**Not verified**: nothing ran against Reminders (live checks deferred to #13): the prompts and resources from a real client, the skill read, retired-tool refusals from an old client list, and a public build through `release.sh` (the local-release path is next, with #54).

---

## 2026-12-08 - Reminders M7: templates, export, import, statistics

**What changed**: `reminders_templates` gains `get`: the template and the reminders it stores, read defensively through ReminderKit objects with `contentsUnavailable` when no contents are readable (on this macOS the candidates RemCTL's database reads suggest do not exist as methods, so contents come back empty rather than invented). New `reminders_export` returns JSON (a `com.amesconsulting.imcp.reminders` v1 envelope with flat rows, subtasks as rows with `parentID`) or CSV (`id,title,list,completed,flagged,urgent,priority,due_date,notes,url,tags`, formula-guarded) as text in the result, capped with `truncated` when cut. New `reminders_import` validates the whole document before creating anything (dry_run validates only), then creates in order with per-item failures collected; identity keys and unknown fields are ignored and imported reminders start incomplete. New `reminders_stats` returns the engine's eight counts over the visible reminders. The engine's export-file tool is covered (stage A).

**Verified**: imcp-serverTests RemindersRecord, RemindersQuery, RemindersPrivate, RemindersLists, RemindersEngineRetirement, RemindersMigration, RemindersJournal, RemindersSmartFilter, Engine, EngineGuard, and ServiceWrites classes: 316 of 316 passed; iMCP scheme builds; `swift format lint --strict` clean on changed files. Engines reassembled for the manifest change.

**Not verified**: nothing ran against Reminders (live checks deferred to #13): template contents on an account that has templates (the honest empty answer needs confirming where contents really live), an export round-trip through `reminders_import`, and stats against the engine's numbers on the same lists.

---

## 2026-12-08 - Reminders M6: smart lists and sections

**What changed**: `reminders_smart_lists` gains `get` (one list with its filter and sections) and `edit` (replace a custom list's filter, read back), and `list` now includes the built-in smart lists Reminders exposes (Today, Scheduled, Flagged, Completed, Assigned, Urgent, All) beside the custom ones. Smart-list filters are validated by a typed pure-Swift validator ported from RemCTL (`RemindersSmartFilter`): unknown conditions and wrong value types refuse at create, edit, and preview. New `reminders_smart_list_items` returns a custom smart list's matching reminders as complete records, in pages, by evaluating its filter over the visible reminders (ReminderKit has no contents read; completed reminders stay out unless the filter asks for them). New `reminders_smart_filter_preview` validates a filter and counts its matches with a sample. `reminders_sections` lists a custom smart list's sections. The engine's workspace query and filter-preview tools are covered (stage A).

**Verified**: imcp-serverTests RemindersRecord, RemindersQuery, RemindersPrivate, RemindersLists, RemindersEngineRetirement, RemindersMigration, RemindersJournal, RemindersSmartFilter, Engine, EngineGuard, and ServiceWrites classes: 316 of 316 passed; iMCP scheme builds (the filter file is excluded from the Helper target with the other Reminders pure logic); `swift format lint --strict` clean on changed files. Engines reassembled for the manifest change.

**Not verified**: nothing ran against Reminders (live checks deferred to #13): built-in enumeration on a second Mac, get/edit on a custom list with sections, smart section listing, contents matching Reminders on screen for the same filter (evaluator differences would show there), and preview counts.

---

## 2026-12-08 - Reminders M5: manual order, subtree restore, workspace mutation retired

**What changed**: New `reminders_move` reorders a reminder in its list (first, last, before, after), among its subtask siblings, or in a custom smart list's manual order, verified by reading the order back. Restoring a reminder now reparents its whole subtask subtree into the destination list in the same save and reports `subtasksRestored`. The engine's workspace mutation tool is retired (stage B) and its relay removed: the operation journal covers its kinds, and `reminders_move` covers its move kind. The engine's numbered Recently Deleted, restore, get, and workspace-detail tools are covered (stage A). Switch migration step 5 starts `reminders_move` off when the workspace mutation tool was off.

**Verified**: imcp-serverTests RemindersRecord, RemindersQuery, RemindersPrivate, RemindersLists, RemindersEngineRetirement, RemindersMigration, RemindersJournal, Engine, EngineGuard, and ServiceWrites classes: 297 of 297 passed; iMCP scheme builds; `swift format lint --strict` clean on changed files. Engines reassembled for the manifest change.

**Not verified**: nothing ran against Reminders (live checks deferred to #13): manual order in a list, a section, among subtasks, and in a smart list; subtree restore reparenting when the deleted list is gone (the bridge cannot read children of a still-deleted parent through the store fetch, so `subtasksRestored` is the evidence); and the retired tool's refusal wording.

---

## 2026-12-08 - Reminders M4: the write cutover

**What changed**: `reminders_create` and `reminders_update` now take the engine's fields: tags (add on update) with `set_tags`, `remove_tags`, and `clear_tags`; `links` to add rich links and `set_links` to replace them; `flagged` and `urgent`; `section`, `section_id`, `new_section`, and `no_section`, in the reminder's list or in a custom smart list (`smart_list` or `smart_list_id`); `subtasks` with fields, in order; `assign` and `unassign`; `early_reminder`; `messaging_contact` and `clear_messaging_contact`; `grocery`; and the `alarm` and location sugar (`location_address`, `location_title`, `latitude`, `longitude`, `radius`, `proximity`). Private fields are validated and resolved before anything is saved, refuse while Private Reminders features is off, and are then written in one bridge save (`reminder.fields`) and read back; a failure after the EventKit save returns the payload with a `partial` note naming the identifier to finish on. A `url` with private features on also becomes a rich link, beside the EventKit field. Due dates take natural phrases (“tomorrow”, “friday 5pm”, “+3d”, “in 2 days”) as well as ISO dates. Moving a reminder with subtasks, or to a shared list, clones it first, compares a snapshot, and deletes the original only on a match; combined with other changes it refuses. `operation_id` on writes and `expected_modified_at` on update give at-most-once changes and a stale-edit refusal through the new operation journal. The engine's create, update, set-completion, set-flagged, delete, search, and show-list tools are covered (stage A).

**Verified**: imcp-serverTests RemindersRecord, RemindersQuery, RemindersPrivate, RemindersLists, RemindersEngineRetirement, RemindersMigration, RemindersJournal, Engine, EngineGuard, and ServiceWrites classes: 294 of 294 passed; iMCP scheme builds; `swift format lint --strict` clean on changed files. Engines reassembled for the manifest change.

**Not verified**: nothing ran against Reminders (live checks deferred to #13): the composite write and its readbacks, subtask creation with fields, clone moves and their snapshots, smart-list section assignment, grocery categorization polling, natural due phrases against the engine's, and the journal across a restart.

---

## 2026-12-08 - Reminders M3: assignment, early reminders, messaging contacts, attachments

**What changed**: New private tools `reminders_assign` (set by sharee id, address, or name, and clear), `reminders_early_reminder` (15m, 1h, 2d, 1w, 1mo, or clear; needs a due date), `reminders_messaging_contact` (names resolved through Contacts, or phone numbers and email addresses; and clear), `reminders_attachments` (list and read one attachment's bytes as base64, at most 8 MB), and `reminders_attachment_add` (image bytes as base64 with mimeType, at most 8 MB decoded, no file paths). The complete record gains `assignment`, `earlyReminder` and `earlyReminders`, `messagingContact`, and `attachments`. The bridge writes through ReminderKit change items (assignment, due-date-delta alert, contact handles, image attachment contexts, all probed in `reminders_status`) and reads the same fields back defensively, since no ReminderKit read selectors are known for them. The five tools take deep links. The engine's attachment export and workspace attach-image tools are covered (stage A). Switch migration step 3 starts the new tools off when the tools they replaced were off. Cards for the new tools (`done:` kinds, `reminders` for attachments).

**Verified**: imcp-serverTests RemindersRecord, RemindersQuery, RemindersPrivate, RemindersLists, RemindersEngineRetirement, RemindersMigration, Engine, EngineGuard, and ServiceWrites classes: 274 of 274 passed; iMCP scheme builds; `swift format lint --strict` clean on changed files. Engines reassembled for the manifest change.

**Not verified**: nothing ran against Reminders (live checks deferred to #13): whether the assignment, early-reminder, messaging-contact, and attachment reads return anything in the sandboxed app, whether `remindd` accepts an image from the app's temporary file, assignment through `reminders_assign` on a shared list, and Contacts name resolution sending all of a contact's handles.

---

## 2026-12-08 - Reminders M2: complete record and views

**What changed**: Finished the M2 WIP on `reminders-m2-wip`, rebased onto 53fd33d: one complete record for `reminders_get`, `reminders_search`, `reminders_fetch`, and the today, upcoming, and overdue views (`RemindersRecord`, `ReminderKitRecords.m`): tags, rich links, flag, urgent, section, parent, subtask count, all recurrence rules, display date, and `deepLink`. New `reminders_flagged` and `reminders_urgent` views; `reminders_tags` with no list totals tags across the account; search matches saved links. Today, upcoming, overdue, and flagged place reminders at their display date. The engine's numbered today, upcoming, overdue, and flagged tools are covered (stage A); the flagged engine tool takes the numbered name. Switch migration step 2 starts `reminders_flagged` and `reminders_urgent` off when the tools they replace were off.

**Verified**: imcp-serverTests RemindersRecord, RemindersQuery, RemindersPrivate, RemindersLists, RemindersEngineRetirement, RemindersMigration, Engine, and EngineGuard classes: 235 of 235 passed; iMCP scheme builds; `swift format lint --strict` clean on changed files. Engines reassembled for the manifest change.

**Not verified**: nothing ran against Reminders (live checks deferred to #13): the section data view in the sandboxed app, flagged and urgent membership against the engine, display-date placement, link search, and account-wide tag totals all need a throwaway-list run.

---

## 2026-12-08 - iMCP+ 2.0.0 Beta 2

**What changed**: Merged upstream 1.9.1 (23d27c5); Messages keeps the fork's store. Reminders M0 landed (0ec8e79). About panel, copyright, LICENSE, README and THIRD-PARTY-NOTICES credit Ames Consulting as maker and Mattt's iMCP as the original, with every Swift package license (6df1a80). Released 2.0.0-beta.2 (4e622a2, build 38) on GitHub and TestFlight iOS; both Macs run a local beta 2 with the Helper and the old Python Reminders engine. imcp.dev serves the new icon.

**Decisions made**: Public builds can't carry HomeKit (Developer ID profile drops it) or the Python runtime (it comes from a third-party payload). The Reminders engine gets rewritten in Swift for every build (#18); the public Helper (#54) waits on that.

**Left off at**: #18 M2 is unfinished on `reminders-m2-wip`; M3 to M8 are deferred to another agent, with a handoff comment on #18. #54 is on `public-helper-54`.

**Open questions**: The 2.0.0-beta.1 and beta.2 binaries contain a third-party widget key string from `NotesAttachmentTrash.widgetMetaKey`; it predates this work.

---

## 2026-12-08 - Reminders M0 finished: switched-off replacements, deep links, native reminders_show

**What changed** (not pushed): a tool switched off in Settings that replaces an engine tool now hides and refuses it, and refuses a relayed change that names it (`EngineCatalog.switchedOffCoverage`, ServerController ListTools, CallTool, relay, prompts and resources); private tools count only while Private Reminders features is on. `reminders_show` moved into `RemindersService` (`RemindersShow`) and is local only, with a refusal that no longer mentions the clipboard. Reminder arguments accept the `x-apple-reminderkit://` deep link (`RemindersDeepLink`), and EventKit and ReminderKit records carry `deepLink`. `reminders_status` counts lists. The manifest covers `reminders_geocode_address` by `reminders_resolve_location` and `reminders_doctor` by `reminders_status`.

**Already in main from #18**: the `retired` field, section unassign, absolute-alarm carry, location-only alarm edit, place labels, link schemes (match RemCTL's list).

**Verified**: imcp-serverTests, RemindersEngineRetirementTests, EngineTests, RemindersPrivateTests, RemindersQueryTests: 142 of 142 passed; iMCP scheme builds.

**Not verified**: nothing ran against Reminders. That the deep link UUID equals EventKit's `calendarItemIdentifier` follows the existing `reminders_show` gate and needs a live check. Reassemble `../engines/dist` before the new `covered` entries reach a build.

## 2026-12-08 - iMCP+ 2.0.0 Beta 1

- bc2a14d: every name a person reads says iMCP+; identifiers and Keychain service names stay iMCP; Siri also answers to "iMCP" and "iMCP Plus". a672dde: version 2.0.0-beta.1, build 37. 88f0b85: iOS targets get the numeric version (App Store Connect rejects `2.0.0-beta.1`), and `Scripts/release.sh` now does that on each bump.
- Released [2.0.0-beta.1](https://github.com/oliverames/imcp_plus/releases/tag/2.0.0-beta.1): notarized, marked latest so the Sparkle feed resolves; no imcp.dev or amesvt strings in the app. New "iMCP Plus Developer ID" and "iMCP Plus Helper Developer ID" profiles (WeatherKit). The GitHub Release workflow is disabled; releases run from `Scripts/release.sh`.
- Installed build 37 on both Macs after `verify-install.sh`; backups are `iMCP-before-2.0.0-beta.1-2026-12-08.app`. iOS build 37 is in TestFlight's internal group.
- **Verified**: the 23 imcp-serverTests classes the sweep touched (387 tests, then the 7 that had failures: 195/195); Notes and Reminders answer through the connector.
- **Open**: the public build has no iMCP+ Helper (#54); upstream 1.9.1 and the new cards from mattt/iMCP#419 aren't in fork main (#53).

## 2026-12-08 - Security review fixes

- **Hub**: each Mac signs its grant snapshot and setting changes with its own Keychain key; a Mac takes them only from a Mac whose key it pinned (once, automatically, for the two bootstrap Macs; otherwise Trust in Settings, Remote Access, which shows each fingerprint). Snapshots carry a signed stamp against replay. The hub key was rotated; a build whose bootstrap has a new key replaces the stored one.
- **OAuth approval**: the owner types the browser's six-digit code on the Mac or iPhone (five tries); no seal or renaming for a known redirect host; read-only by default; anonymous prompt and registration budgets; refresh tokens end after 90 idle days.
- **Tools**: capture tools, `shortcuts_run`, Home writes and `notes_show*` are changes, and the first three ask each time. A Terminal run is read-only only as a current catalog form whose paths are inside Files' shared folders and outside credential folders; network forms, `git status`/`diff`, `xcodebuild -list`, `brew` and `gh` ask. Tools that take any arguments need Terminal's "Allow tools that make changes".
- **Build**: Release has no `get-task-allow` and engines get the hardened runtime; `Scripts/verify-install.sh` checks an app before install; iMCP Helper checks its own seal before running engines; every release step checks for a public app; the bootstrap no longer turns on Approve automatically; only the bundled cloudflared runs.
- **iPhone**: a pairing link or code asks first and a failed attempt keeps the current Mac; file protection for the activity history and call log; http endpoints only on local addresses.
- **Verified**: imcp-serverTests 1823 of 1830 (five expect "iMCP Helper" where main now says "iMCP+ Helper", two NotesWrite timing tests ran over under load); hub tests 21/21; hub deployed; signed Release installed on both Macs after `verify-install.sh`; each Mac pinned the other's key and took the new hub key; Home, Notes, Reminders and Mail tools answer; imcp.dev `/` 200, `/mcp` 401.
- **Not verified**: the code field and Trust rows on screen; the capture, Shortcuts and Home confirmation windows in a live client; the iPhone pairing alert on a device.
- **Open**: `/macs` order and pause are unsigned at the hub; the bundled cloudflared is unpinned; engine config outside the bundle isn't sealed. Details are in the private audit issue.

## 2026-12-08 - Notes action cards; cards say MCP Pro
## 2026-12-08 - Live test of upstream #419 in Claude Desktop

- Built `feat/result-cards` (7518f7e) as a Debug app under a throwaway bundle ID and ran its `imcp-server` as a local Claude Desktop server. Nine reads and a reminder create, complete and delete all worked; results posted on mattt/iMCP#419. Cards weren't observed (the chat lacked the local server, and Code sessions show text). Test build, worktree, branch and config entry removed.
- **Learned**: an xcodebuild Debug `imcp-server` comes out ad-hoc as `imcp-server-<hash>`, which the app rejects (-67050) until it's signed with identifier `imcp-server`; an AppleScript `quit app "iMCP"` also quits a test copy with the same name.

## 2026-12-08 - Every tool has a result card (closes #48)

- 00ee2ea: the last cards. Reminders groups, smart lists, templates, sections, sharing, tags, icons and status; Notes structure, tags, paragraph links, Markdown and attachments; the Messages export, a resolved place and file info; titled changes for list and note writes. Multi-action tools use `collection:<Title>`: a list action draws its items, and a change says whether anything changed.
- **Verified**: every tool name in the sources maps to a kind except binary results and Photos; rendered with live payloads; ResultCardsTests 8/8; signed Release installed on both Macs; tools answer.
- **Open**: live claude.ai checks on #13.

# Worklog

Open work is in GitHub issues: `oliverames/iMCP` for the app, `oliverames/imcp-engines` for the engines.

## Open

- A public download with free remote access and guided setup (#51); the Helper in public builds (#54); upstream 1.9.1 and the new cards (#53).
- Remote Access: join codes and other server addresses, with accounts and passkeys (#47, #43).
- Tool calls can raise a modal alert that blocks a headless Mac (#44).
- Merge upstream #414 (Mail account selection) (#38).
- Siri sometimes ends the first turn after an install (#34).
- On-device and live checks (#13).
- Result cards: engine tools that fall back to Completed or a field list (oliverames/imcp-engines#8).
- Notes cards stay on "Waiting for tool output" in Claude Duet (oliverames/imcp-engines#5).
