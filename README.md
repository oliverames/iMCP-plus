<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="Assets/hero-plus-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="Assets/hero-plus-light.png">
    <img src="Assets/hero-plus-light.png" width="506" alt="iMCP+: an arc of the Mac app icons it connects, with the iMCP+ logo in its center, above the iMCP+ name">
  </picture>
</p>

<p align="center">
  <strong>Connect Claude and other AI apps to the apps on your Mac: Notes, Reminders, Mail, Messages, Calendar and 18 more.</strong>
</p>

<p align="center">
  <code>23 services</code> &bull;
  <code>macOS 15.1+</code> &bull;
  <code>iPhone and iPad app</code> &bull;
  <code>Tailscale or Cloudflare for remote access</code>
</p>

<p align="center">
  <a href="LICENSE.md">
    <img src="https://img.shields.io/badge/license-MIT-f5a542?style=flat-square" alt="License">
  </a>
  <a href="https://github.com/mattt/iMCP">
    <img src="https://img.shields.io/badge/fork_of-iMCP-f5a542?style=flat-square" alt="Fork of iMCP">
  </a>
  <a href="https://www.buymeacoffee.com/oliverames">
    <img src="https://img.shields.io/badge/Buy_Me_a_Coffee-support-f5a542?style=flat-square&logo=buy-me-a-coffee&logoColor=white" alt="Buy Me a Coffee">
  </a>
</p>

---

iMCP+ is a Mac app for connecting your Mac with AI apps,
so they can check your calendar, find a note, read a message thread or add a reminder.
It works with [Claude Desktop][claude-app],
the [ChatGPT desktop app][chatgpt-app],
local models served by [llama.cpp][llama-cpp],
and a [growing list of clients][mcp-clients] that support the
[Model Context Protocol (MCP)][mcp].

[Ames Consulting](https://ames.consulting) makes iMCP+, and it's actively maintained.
It's built on [iMCP](https://github.com/mattt/iMCP), which Mattt created, and it adds the things iMCP leaves out on purpose: deeper control of Notes and Reminders through Apple's private frameworks, Safari, Terminal tools, an iPhone app, and a way to reach your Mac from anywhere.

## Why this exists

iMCP is careful about what it ships, and that's right for an app meant for everyone. Some of what I wanted from it can't meet that bar. Editing a note's checklist or a reminder's subtasks takes private Apple frameworks, and reaching your Mac from Claude on the web takes a public address. Those trade-offs make sense for people who want the extra reach, and they'd be the wrong ones for iMCP.

So iMCP+ carries them. It follows iMCP closely, keeps every iMCP feature, and offers changes that belong in iMCP back to Mattt as pull requests. If you want only what Mattt ships and supports, use [iMCP](https://github.com/mattt/iMCP).

## iMCP+ and iMCP

| | iMCP | iMCP+ |
| --- | --- | --- |
| **Calendar, Contacts, Location, Maps, Messages, Phone, Photos, Shortcuts, Weather, Files** | Yes | Yes, following iMCP |
| **Notes** | Read, search and create notes | Also edit, move, delete and export notes, and work with tags, checklists, tables, pins and links through Apple's private NotesShared framework |
| **Reminders** | Lists and reminders through EventKit | Also tags, sections, subtasks, smart lists, list groups and icons through the private ReminderKit framework, with tools ported from [RemCTL](https://github.com/viticci/remctl) |
| **Mail** | Search and read messages, and open a new message in your email app | Also read message bodies and attachment bytes, organize messages, and save drafts |
| **Safari** | Not yet | Tabs on this Mac and in iCloud Tabs, bookmarks, History and the Reading List |
| **Music** | Playback, the catalog and your playlists | Also create playlists and add or remove their tracks |
| **Terminal** | No | Offer your own command-line tools to AI apps, each with typed arguments and no shell |
| **Helper** | A Home helper | One helper outside the sandbox that runs Terminal tools; the public download's copy has no HomeKit entitlement, so its Home tools explain that and change nothing |
| **Reaching your Mac** | AI apps on this Mac | Also from anywhere: sign in with Tailscale and Funnel gives your Mac a public address for cloud apps like Claude on the web, or use your own Cloudflare domain |
| **iPhone and iPad** | In progress | An app that shares Health, Alarms and Device data, and when you turn them on there, Contacts, Location, Calendar, Reminders and Home as a serving source alongside your Macs; it shows every tool call and answers approvals from your phone |
| **Approvals** | Allow tools that make changes, per service, and trust by code signature | Also single-use six-digit pairing codes for clients that can't be verified by their signature, and an Approve automatically switch for unattended use |
| **Result cards** | Offered in [mattt/iMCP#419](https://github.com/mattt/iMCP/pull/419) | Results drawn like the Apple apps they came from, in clients that support MCP Apps. By default a card appears for a result you asked to see, such as today's reminders, events or the weather, and routine changes come back as text. Settings can also show a card for every change, every result or nothing |
| **Updates** | From imcp.app | From this repository's GitHub Releases |

## Quick start

[Download the app](#download-and-open-the-app). It's signed with Developer ID, notarized, and updates itself through Sparkle.

To build it yourself instead, clone the repository and build it with your own Apple Developer team:

```bash
git clone https://github.com/oliverames/iMCP-plus.git
cd iMCP-plus
IMCP_SKIP_1PASSWORD=1 Scripts/generate-bootstrap-secrets.sh
open iMCP.xcodeproj
```

Choose your team under Signing & Capabilities, then run the **iMCP** scheme and [connect an AI app](#getting-started).

## Capabilities

<table>
  <tr>
    <th width="48">
      <img src="Assets/alarms.svg" width="48" height="48" alt="" role="presentation"/>
    </th>
    <td><strong>Alarms</strong></td>
    <td>Set one-time and weekly alarms and countdown timers on your iPhone or iPad, list them, and cancel them. They sound even in silent mode and Focus. Needs iMCP+ for iOS, which you <a href="docs/iphone-and-ipad.md#imcp-for-iphone-and-ipad">build with your own Apple Developer account</a>.</td>
  </tr>
  <tr>
    <th width="48">
      <img src="Assets/calendar.svg" width="48" height="48" alt="" role="presentation"/>
    </th>
    <td><strong>Calendar</strong></td>
    <td>View and manage calendar events, including creating new events with customizable settings like recurrence, alarms, and availability status.</td>
  </tr>
  <tr>
    <th width="48"></th>
    <td><strong>Capture</strong></td>
    <td>Take a picture with the camera, record audio with the microphone, and take a screenshot of the screen, a window, or an application. iMCP+ asks you to confirm each capture. Needs Camera, Microphone, or Screen Recording permission, depending on the tool.</td>
  </tr>
  <tr>
    <th width="48">
      <img src="Assets/contacts.svg" width="48" height="48" alt="" role="presentation"/>
    </th>
    <td><strong>Contacts</strong></td>
    <td>Access contact information about yourself and search your contacts by name, phone number, or email address.</td>
  </tr>
  <tr>
    <th width="48"></th>
    <td><strong>Device</strong></td>
    <td>Read battery, Focus, motion activity, and location from your iPhone or iPad. Needs iMCP+ for iOS, which you <a href="docs/iphone-and-ipad.md#imcp-for-iphone-and-ipad">build with your own Apple Developer account</a>.</td>
  </tr>
  <tr>
    <th width="48">
      <img src="Assets/files.svg" width="48" height="48" alt="" role="presentation"/>
    </th>
    <td><strong>Files</strong></td>
    <td>List, read, and search the folders that you share, and, with the setting turned on, write, move, and trash files in them. Needs <a href="docs/technical-details.md#shared-folders">folders that you add</a>.</td>
  </tr>
  <tr>
    <th width="48">
      <img src="Assets/health.svg" width="48" height="48" alt="" role="presentation"/>
    </th>
    <td><strong>Health</strong></td>
    <td>Read Health data from your iPhone or iPad: samples, daily statistics, workouts, and health records. Needs iMCP+ for iOS, which you <a href="docs/iphone-and-ipad.md#imcp-for-iphone-and-ipad">build with your own Apple Developer account</a>.</td>
  </tr>
  <tr>
    <th width="48">
      <img src="Assets/home.svg" width="48" height="48" alt="" role="presentation"/>
    </th>
    <td><strong>Home</strong></td>
    <td>Find homes, rooms, accessories, scenes, and automations, read and control accessories, and organize rooms and zones. iMCP+ asks you before each change. The public download includes <a href="docs/helper-and-terminal.md#imcp-helper">iMCP+ Helper</a> without the HomeKit entitlement Apple doesn't allow there, so its Home tools explain that and change nothing; Home works in a build signed with a team that has the HomeKit capability.</td>
  </tr>
  <tr>
    <th width="48">
      <img src="Assets/location.svg" width="48" height="48" alt="" role="presentation"/>
    </th>
    <td><strong>Location</strong></td>
    <td>Access current location data and convert between addresses and geographic coordinates.</td>
  </tr>
  <tr>
    <th width="48">
      <img src="Assets/mail.svg" width="48" height="48" alt="" role="presentation"/>
    </th>
    <td><strong>Mail</strong></td>
    <td>List mailboxes and accounts, search messages by sender, subject, mailbox, date, or read status (or with a Boolean query, bodies included on request), and read messages stored on your Mac in full: body, headers, links, and attachments with their bytes. With "Allow tools that make changes" on, organize messages, create mailboxes, and save drafts, replies, and forwards that are never sent. Reading mail needs <a href="docs/calendar-reminders-mail.md#mail-access-and-search">access to your Mail folder</a>.</td>
  </tr>
  <tr>
    <th width="48">
      <img src="Assets/maps.svg" width="48" height="48" alt="" role="presentation"/>
    </th>
    <td><strong>Maps</strong></td>
    <td>Provides location services including place search, directions, points of interest lookup, travel time estimation, and static map image generation.</td>
  </tr>
  <tr>
    <th width="48">
      <img src="Assets/messages.svg" width="48" height="48" alt="" role="presentation"/>
    </th>
    <td><strong>Messages</strong></td>
    <td>List and export conversations, and read and search messages with their reactions, threaded replies,
    edits, unsent messages, effects, link previews, polls, Check Ins, stickers, group events, and attachments.
    Send messages and files to people or group chats, confirming each send in iMCP+.
    Sending requires Automation permission for Messages.</td>
  </tr>
  <tr>
    <th width="48">
      <img src="Assets/music.svg" width="48" height="48" alt="" role="presentation"/>
    </th>
    <td><strong>Music</strong></td>
    <td>See what's playing in the Music app, control playback, list your playlists, folders, and their tracks, list and filter the songs in your library, search the Apple Music catalog, and add songs, albums, playlists, and music videos from the catalog to your library. With "Allow tools that make changes" on in the service's settings, create, move, and delete playlists, create folders, and add, reorder, replace, or remove tracks in your playlists. Playback and playlist tools need Automation permission for Music; the catalog tools and the library's song and folder lists need Apple Music access, and adding to your library or playlists needs an Apple Music subscription with Sync Library on.</td>
  </tr>
  <tr>
    <th width="48">
      <img src="Assets/notes.svg" width="48" height="48" alt="" role="presentation"/>
    </th>
    <td><strong>Notes</strong></td>
    <td>Search notes by text, tag, folder, date, pinned state, or what they contain (checklists, tables, links, attachments), and read them as Markdown. List accounts, folders, tags, attachments, and counts. With the setting turned on, create, edit, move, rename, and delete notes and folders, and export notes.</td>
  </tr>
  <tr>
    <th width="48">
      <img src="Assets/phone.svg" width="48" height="48" alt="" role="presentation"/>
    </th>
    <td><strong>Phone</strong></td>
    <td>View call history synced from your iPhone, filter calls by participant, date, or call type, and start calls with system confirmation.</td>
  </tr>
  <tr>
    <th width="48">
      <img src="Assets/photos.svg" width="48" height="48" alt="" role="presentation"/>
    </th>
    <td><strong>Photos</strong></td>
    <td>Give photos and their details to the connected client: list albums, find photos and videos by album, date, type, favorite status, or place, view a photo or a contact sheet of several photos as images, find the objects, text, cats, and dogs in photos, and open the system photo picker with a search so that you choose which photos to share. Hidden photos are left out. The analysis of what photos show runs on your Mac and is not saved; it does not name people, and the text it returns can include private information that a photo shows. With "Allow tools that make changes" on, save an image or a video to the library.</td>
  </tr>
  <tr>
    <th width="48">
      <img src="Assets/reminders.svg" width="48" height="48" alt="" role="presentation"/>
    </th>
    <td><strong>Reminders</strong></td>
    <td>View, create, edit, and delete reminders with customizable due dates, recurrence, priorities, and alerts across different reminder lists, and manage the lists themselves. With Private Reminders features on, also tags, sections, subtasks, smart lists, list groups, icons, and sharing.</td>
  </tr>
  <tr>
    <th width="48">
      <img src="Assets/safari.png" width="48" height="48" alt="" role="presentation"/>
    </th>
    <td><strong>Safari</strong></td>
    <td>List the tabs open in Safari on this Mac, and the tabs on your other devices from iCloud Tabs. Search Safari's bookmarks, Reading List, and History. Bookmarks, the Reading List, History, and iCloud Tabs are read from Safari's own files, which needs Full Disk Access for iMCP+; without it, the bookmark tools read a file that you export with File &gt; Export &gt; Bookmarks. Bookmarks can't be changed or removed. With "Allow tools that make changes" on, open pages, close a tab, open another device's tabs on this Mac, and add pages to the Reading List. Tabs and the Reading List need Automation permission for Safari.</td>
  </tr>
  <tr>
    <th width="48">
      <img src="Assets/shortcuts.svg" width="48" height="48" alt="" role="presentation"/>
    </th>
    <td><strong>Shortcuts</strong></td>
    <td>List, run, and view shortcuts on your Mac, and start creating one that you confirm in Shortcuts. iMCP+ asks you before each run.</td>
  </tr>
  <tr>
    <th width="48">
      <img src="Assets/terminal.png" width="48" height="48" alt="" role="presentation"/>
    </th>
    <td><strong>Terminal</strong></td>
    <td>This fork only. Offer <a href="docs/helper-and-terminal.md#terminal-tools-this-fork">your own command-line tools</a> to AI apps, each with typed arguments, without a shell.</td>
  </tr>
  <tr>
    <th width="48">
      <img src="Assets/voice-memos.svg" width="48" height="48" alt="" role="presentation"/>
    </th>
    <td><strong>Voice Memos</strong></td>
    <td>Fetch recordings from Voice Memos, with transcripts and audio, filtering by title, folder, or date, or reading Recently Deleted, and rename a recording (a tool that makes changes, which needs iMCP+ Helper and backs up the library first). Needs <a href="docs/technical-details.md#voice-memos-library-access">access to your Voice Memos folder</a>.</td>
  </tr>
  <tr>
    <th width="48">
      <img src="Assets/voicemail.svg" width="48" height="48" alt="" role="presentation"/>
    </th>
    <td><strong>Voicemail</strong></td>
    <td>Fetch voicemails synced from your iPhone, with transcripts and audio, filtering by sender, date, message type, or mailbox (inbox, blocked, or deleted).</td>
  </tr>
  <tr>
    <th width="48">
      <img src="Assets/weather.svg" width="48" height="48" alt="" role="presentation"/>
    </th>
    <td><strong>Weather</strong></td>
    <td>Access current weather conditions including temperature, wind speed, and weather conditions for any location.</td>
  </tr>
</table>

## Getting Started

To use iMCP+, you need two apps:
iMCP+, which gives access to the services you turn on,
and an AI app that can connect to MCP servers.
Install iMCP+ and turn on services first.
Then follow the instructions for your AI app:

- [Claude Desktop](#connect-to-claude-desktop)
- [ChatGPT desktop app](docs/other-clients.md#connect-to-the-chatgpt-desktop-app)
- [Claude Code, llama.cpp, and other clients](docs/other-clients.md#connect-to-other-clients)

You can also use iMCP without an AI app,
from the [command line](#command-line).

### Download and open the app

With [Homebrew](https://brew.sh):

```console
brew install --cask oliverames/tap/imcp-plus
```

Or download `iMCP.zip` from [GitHub Releases](https://github.com/oliverames/iMCP-plus/releases/latest), unzip it, and move `iMCP.app` to Applications (requires macOS 15.1 or later).
To verify the ZIP, download `iMCP.zip.sha256` from the same
[GitHub release](https://github.com/oliverames/iMCP-plus/releases)
and run `shasum -a 256 -c iMCP.zip.sha256` in the directory with both files.
The app file is still named `iMCP.app`, so the paths in the client settings below don't change.
The public download includes iMCP+ Helper in the app, without the HomeKit entitlement (see [iMCP+ Helper](docs/helper-and-terminal.md#imcp-helper)). The Notes and Mail tools are native in every build.
On first launch, a setup assistant walks you through turning on services, connecting an AI app, remote access, and pairing an iPhone or iPad.
You can also [build it from source](#quick-start) with your own Apple Developer team.

<img align="right" width="344" src="/Assets/imcp-screenshot-first-launch.png" alt="Screenshot of the iMCP+ menu, with the Let AI Apps Connect switch at the top and a list of services below it" />

When you open the app,
you'll see a
<img style="display: inline" width="20" height="16" src="/Assets/icon.svg" />
icon in your menu bar.

Click this icon to open the iMCP+ menu.
The blue "Let AI Apps Connect" switch at the top indicates that
the MCP server is running and ready to connect with AI apps.
iMCP+ must be open for AI apps to use it.

Below the switch, the menu lists the available services.
Maps is on when you first open iMCP+;
the other services are off and appear in gray.
iMCP+ also includes a tool that plays a system sound.
That tool is always available, even with every service off,
so you can test a connection without granting any permissions.

<br clear="all">

<img align="right" width="372" src="/Assets/imcp-screenshot-grant-permission.png" alt="Screenshot of macOS permission dialog" />

### Turn on services

To turn on a service, click its icon.
macOS asks you for permission.
For example, when you turn on Calendar,
a dialog asks "'iMCP+' Would Like Full Access to Your Calendar".
Click "Allow Full Access" to continue.

> [!IMPORTANT]
> iMCP+ **does not** collect your data.
> The only data it stores is a copy of what a paired iPhone or iPad sends
> for the Health, Alarms, Device, Contacts, Location, Calendar, Reminders, and Home services, and its last location fix,
> as described in [iMCP+ for iPhone and iPad](docs/iphone-and-ipad.md#imcp-for-iphone-and-ipad).
> AI apps like Claude and ChatGPT _do_ send
> your data off device as part of tool calls.
> Turn on only the services you want your AI app to use.
> To keep your data on your Mac,
> [use a local model with llama.cpp](docs/other-clients.md#llamacpp).

<br clear="all">

<img align="right" width="344" src="/Assets/imcp-screenshot-all-services-active.png" alt="Screenshot of the iMCP+ menu with all services turned on" />

When a service is on,
its icon changes from gray to the service's color:
red for Calendar, green for Messages, blue for Location, and so on.

Repeat these steps for each service that you want to use.
macOS asks for each permission separately,
so iMCP+ can access only the data that you allow.
To turn off a service, click its icon again.
To turn off individual tools in a service,
click <img style="display: inline" width="20" height="16" src="/Assets/icon.svg" />
\> "Settings", and then click the service in the sidebar.

<br clear="all">

### Allow tools that make changes

Each service that has tools that make changes
has an **Allow tools that make changes** switch on its Settings page.
While it is off, clients don't see that service's tools that make changes
and a call to one is refused, so nothing changes.
Tools that only read are never affected.
Deleting counts as a change,
so the same switch covers it.
The switch is in the header of the section that lists these tools,
after the section of tools that only read.
While the switch is off, their rows are dimmed and show no switch.
While it is on, a tool's own switch still turns that one tool off.

| Service                                                   | **Allow tools that make changes** starts |
| --------------------------------------------------------- | ----------------------- |
| Alarms, Calendar, Capture, Contacts, Home, Mail, Phone, Reminders, Shortcuts | On                      |
| Files, Messages (sending), Music, Notes, Photos, Safari, Voice Memos | Off                     |
| Terminal (your tools that can change things)              | Off                     |

Services that already had tools that make changes,
the ones in the first row,
start with **Allow tools that make changes** on,
so their tools stay available after an update.
Home and Shortcuts also ask you in a window
before each change to your home and each run of a shortcut.
A service that gets such tools later
can start with the switch off until you turn it on.
Music starts with it off since it got tools that change playlists,
except where Music was already on.

Sending something to another person needs one more step.
Even with **Allow tools that make changes** on,
a tool that sends a message
(`messages_send` and `messages_send_attachment` today)
shows a window with the client's name, the recipient's exact handles, the service, and the full text,
and sends only after you click its button.
When a verified code signature admitted the connection,
through a trusted signature or the approval dialog for a verified client,
the window names the signing identifier that the approval dialog showed.
When a credential that iMCP+ created admitted it, even for a signed client,
the window gives the name that iMCP+ keeps with the credential,
which the "Client Connected" notification also shows.
Otherwise, the window gives the name that the client reports.
The window waits 50 seconds and then cancels,
shows one request at a time,
and has no "always allow",
so each send needs its own click.
Starting a call is the same:
the Phone app asks you to confirm before dialing.
Capture asks in the same window before each picture, recording, or screenshot,
and names the camera and delay, the microphone and length,
or the screen, window, or app that it will capture.
A recording uses the Mac's sound input when it starts,
so the window names the current input only as the current one:
if the input changes while the window is open,
such as when a headset disconnects,
the recording comes from the new input.
Capture's tools count as tools that make changes,
and its switch starts on, so they stay available after an update.

### Approve connections

The first time an AI app connects, iMCP+ asks whether to allow it and names the services that the app can use. iMCP+ doesn't trust a client by its name. It checks the code signature of the app that started it, and clients that don't pass that check pair with a six-digit code. You can remove trusted clients under Settings > AI Apps.

Read [approving connections](docs/approvals.md) before you trust a command-line client, because it explains what trusting one lets other software on your Mac do.

### Calendars, reminder lists and Mail

iMCP+ shares all of your calendars and reminder lists by default, and you can keep any of them private in Settings. Reading mail needs access to your Mail folder. [Calendar, Reminders and Mail settings](docs/calendar-reminders-mail.md) covers these choices, write access per calendar, the fork's list tools and how mail search works.

### Connect to Claude Desktop

If you don't have Claude Desktop installed,
you can [download it here](https://claude.ai/download).

Open Claude Desktop and choose Claude > "Settings" (<kbd>⌘</kbd><kbd>,</kbd>).
Click "Developer" in the sidebar,
and then click "Edit Config".
This creates a configuration file at
`~/Library/Application Support/Claude/claude_desktop_config.json`.

<br/>

To connect iMCP+ to Claude Desktop,
click <img style="display: inline" width="20" height="16" src="/Assets/icon.svg" />
\> "Configure Claude Desktop",
and then click "Set Up".

iMCP+ adds or updates its entry in the configuration file
so that Claude Desktop starts the `imcp-server` executable in the app.
iMCP+ keeps the other MCP servers in the file,
and keeps a credential that an earlier version of iMCP+ wrote there.
The first time Claude Desktop connects, iMCP+ still asks you to approve it;
select "Always allow this app" to trust it by its code signature.

<details>
<summary>Configure Claude Desktop manually</summary>

Click <img style="display: inline" width="20" height="16" src="/Assets/icon.svg" />
\> "Copy server command to clipboard".
Then open `claude_desktop_config.json` in your editor
and enter the following:

```json
{
  "mcpServers": {
    "iMCP": {
      "command": "{paste iMCP server command}"
    }
  }
}
```

</details>

### Call iMCP+ tools from Claude Desktop

Quit and reopen the Claude Desktop app.
iMCP+ asks you to [approve the connection](#approve-connections).

After you approve the connection,
a 🔨 icon with the number of available tools
appears in the lower-right corner of the chat box.
Click it to see the iMCP+ tools that Claude can use.

<p align="center">
  <img width="694" src="/Assets/claude-desktop-screenshot-tools-enabled.png" alt="Screenshot of Claude Desktop with tools enabled" />
</p>

Now you can ask Claude questions that require access to your personal data,
such as:

> "How's the weather where I am?"

Claude uses iMCP+ tools to get this information,
so you don't have to share it in the conversation yourself.

<p align="center">
  <img width="738" src="/Assets/claude-desktop-screenshot-message.png" alt="Screenshot of Claude response to user message 'How's the weather where I am?'" />
</p>

### Connect to ChatGPT, Claude Code, Codex, llama.cpp and other clients

Most MCP clients can start iMCP+ as a local server: click "Copy server command to clipboard" in the iMCP+ menu and add it as a STDIO server. [Connecting other clients](docs/other-clients.md) has the steps for each app, and running a local model with llama.cpp keeps your conversations on your Mac.

### Connect from your other devices

iMCP+ can serve clients on your other devices over your Tailscale network, with an access token for each one, and you can give your Mac a public address with Tailscale Funnel or your own Cloudflare domain. [Connecting from your other devices](docs/remote-access.md) has the steps.

### Command line

> [!NOTE]
> The `imcp` command is a beta.
> Its commands, flags, and text output can change in any release.

You can also use iMCP+ from Terminal and from scripts, without an AI app.
Your copy of iMCP+ has the `imcp` command inside it, at
`/Applications/iMCP.app/Contents/Helpers/imcp`.
To run it by name, link to it from a folder on your `PATH`:

```console
sudo mkdir -p /usr/local/bin
sudo ln -s /Applications/iMCP.app/Contents/Helpers/imcp /usr/local/bin/imcp
```

Before you use the other commands, open iMCP+ and log in with `imcp auth login`, then run `imcp --help` for the list of services or `imcp api <tool>` to call any tool by name.

## More documentation

| Page | What's in it |
| --- | --- |
| [Approving connections](docs/approvals.md) | How iMCP+ decides which apps to trust |
| [Calendar, Reminders and Mail settings](docs/calendar-reminders-mail.md) | Private calendars and lists, list groups and icons, Mail search |
| [Connecting other clients](docs/other-clients.md) | ChatGPT, Claude Code, Codex, llama.cpp |
| [Connecting from your other devices](docs/remote-access.md) | Tailscale, access tokens, Funnel |
| [iMCP+ for iPhone and iPad](docs/iphone-and-ipad.md) | Health, Alarms, Device and the other services your phone can answer |
| [iMCP+ Helper and Terminal tools](docs/helper-and-terminal.md) | HomeKit, engines, and your own command-line tools |
| [Technical details](docs/technical-details.md) | The app and CLI, database access, shared folders, Notes internals |
| [Debugging](docs/debugging.md) | Connection problems, MCP Inspector, Companion |

## Acknowledgments

- [Mattt](https://mat.tt) ([@mattt](https://github.com/mattt)),
  who created [iMCP](https://github.com/mattt/iMCP): the idea, the design, and the app iMCP+ is built on.
- [Justin Spahr-Summers](https://jspahrsummers.com/)
  ([@jspahrsummers](https://github.com/jspahrsummers)),
  David Soria Parra
  ([@dsp-ant](https://github.com/dsp-ant)), and
  Ashwin Bhat
  ([@ashwin-ant](https://github.com/ashwin-ant))
  for their work on MCP.
- [Christopher Sardegna](https://chrissardegna.com)
  ([@ReagentX](https://github.com/ReagentX))
  for reverse-engineering the `typedstream` format
  used by the Messages app.
- [Federico Viticci](https://github.com/viticci)
  and the contributors to [RemCTL](https://github.com/viticci/remctl) (MIT),
  whose Reminders tool this fork's Reminders tools follow and, in places, port.
  The notice and license are in [`App/THIRD-PARTY-NOTICES.md`](/App/THIRD-PARTY-NOTICES.md),
  which ships inside the app.
- The plus in the iMCP+ banner is the "+" from [EB Garamond](https://github.com/octaviopardo/EBGaramond12)
  by Georg Duffner and Octavio Pardo, under the SIL Open Font License 1.1.

## License

iMCP+ is available under the MIT license, like iMCP.
iMCP+ is made by [Ames Consulting](https://ames.consulting).
The LICENSE file covers Mattt's original iMCP and Ames Consulting's changes.
The packages and projects iMCP+ uses keep their own licenses,
listed in full in [`App/THIRD-PARTY-NOTICES.md`](/App/THIRD-PARTY-NOTICES.md), which ships inside the app.

## Legal

iMessage® is a registered trademark of Apple Inc.
This project is not affiliated with, endorsed, or sponsored by Apple Inc.

---

<p align="center">
  <a href="https://www.buymeacoffee.com/oliverames">
    <img src="https://img.shields.io/badge/Buy_Me_a_Coffee-support-f5a542?style=for-the-badge&logo=buy-me-a-coffee&logoColor=white" alt="Buy Me a Coffee">
  </a>
</p>

<p align="center">
  <sub>
    Built by <a href="https://ames.consulting">Oliver Ames</a> in Vermont, on <a href="https://github.com/mattt/iMCP">iMCP</a> by <a href="https://mat.tt">Mattt</a>
    &bull; <a href="https://github.com/oliverames">GitHub</a>
    &bull; <a href="https://linkedin.com/in/oliverames">LinkedIn</a>
    &bull; <a href="https://bsky.app/profile/oliverames.bsky.social">Bluesky</a>
  </sub>
</p>

---

<p align="center">
  <a href="https://www.buymeacoffee.com/oliverames">
    <img src="https://img.shields.io/badge/Buy_Me_a_Coffee-support-f5a542?style=for-the-badge&logo=buy-me-a-coffee&logoColor=white" alt="Buy Me a Coffee">
  </a>
</p>

<p align="center">
  <sub>
    Built by <a href="https://ames.consulting">Oliver Ames</a> in Vermont
    &bull; <a href="https://github.com/oliverames">GitHub</a>
    &bull; <a href="https://linkedin.com/in/oliverames">LinkedIn</a>
    &bull; <a href="https://bsky.app/profile/oliverames.bsky.social">Bluesky</a>
  </sub>
</p>

[chatgpt-app]: https://chatgpt.com/download
[claude-app]: https://claude.ai/download
[llama-cpp]: https://github.com/ggml-org/llama.cpp
[mcp]: https://modelcontextprotocol.io/introduction
[mcp-clients]: https://modelcontextprotocol.io/clients
