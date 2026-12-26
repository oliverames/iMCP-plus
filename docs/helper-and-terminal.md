# iMCP+ Helper and Terminal tools

Part of the [iMCP+ documentation](../README.md).

### iMCP+ Helper

Apple doesn't make the HomeKit framework available to native macOS apps,
only to Mac Catalyst apps.
So the Home service runs in a separate Catalyst app,
[`iMCP Helper`](/Helper/).
Apple doesn't allow HomeKit in Developer ID apps,
so a public download carries the helper without the HomeKit entitlement:
its Home tools explain that and change nothing.
A build signed with a team that has the HomeKit capability carries the helper with HomeKit (`EMBED_HOME_HELPER = YES`).
The helper lives inside iMCP+ at `Contents/Helpers/iMCP Helper.app`,
next to a launch agent plist at `Contents/Library/LaunchAgents`.
It is a background app (`LSUIElement`),
so it stays out of the Dock and the app switcher.
It has nothing to look at and no settings.
It keeps one window for HomeKit's sake
(see [HomeKit refusals](#homekit-refusals)),
which is fully transparent, ignores clicks,
and is set to stay out of Mission Control and window cycling.
The helper does this through the Objective-C runtime
with AppKit window classes, which a macOS update can break.
It runs until launchd ends it, and answers iMCP+ over XPC.

macOS is asked for Home access only when you press **Allow**,
in iMCP+'s Home settings or in the setup window.
Until then the helper doesn't create HomeKit's home manager,
which is what shows the prompt,
so Terminal tools and Voice Memos renames can start the helper without one.
The helper remembers that you asked and loads HomeKit at later starts.
The Home settings show whether access is allowed or denied.
Turning Home on without access opens those settings.
If Home was already on before this version, iMCP+ passes that on once at launch,
so you don't have to press **Allow** again.

When you turn on Home, iMCP+ registers that agent with `SMAppService`.
macOS can ask you to allow iMCP+ in System Settings > General > Login Items & Extensions;
iMCP+ opens that pane and turns Home off until you do.
Once the agent is registered, launchd starts the helper in your login session
the first time iMCP+ connects to its Mach service,
and the helper serves HomeKit calls from there.
If macOS refuses to register the agent,
Settings > iMCP+ Helper offers **Copy Setup Command**.
Run it in Terminal, and the helper starts from then on whenever you log in.
The prompt names iMCP+, not the helper:
macOS attributes the helper's HomeKit request to the app that contains it,
which is why iMCP+'s own Info.plist carries `NSHomeKitUsageDescription`.
The Mac's iCloud account must have access to the home,
and writes can require the owner or administrator role.

There is no pairing code and no stored key.
iMCP+ and the helper talk over XPC,
and each requires the other's code signature:
iMCP+ requires the helper's signing identifier and iMCP+'s own team,
and the helper requires iMCP+'s signing identifier and the helper's own team.
A build that isn't signed with a team can't verify the helper and says so.
In Settings > Home, Unregister… stops the helper and removes the agent
(this replaces Unpair); Register, or turning Home on, starts over.
If you remove iMCP+, remove the agent too, or macOS lists it under Login Items.

The helper's development certificate and provisioning profile expire.
Each is usually valid for one year,
but the certificate can expire first.
After the earlier of the two dates, the helper may stop launching;
rebuild iMCP+ to renew them.
On the first run, provisioning can fail with "PLA Update available".
The team's Account Holder must accept the latest Program License Agreement
in the Apple Developer account.

Both apps compile the same tool definitions from
[`Shared/Home/HomeTools.swift`](/Shared/Home/HomeTools.swift).
The helper implements them with HomeKit;
the app forwards each call as JSON over the XPC interface in
[`Shared/Home/HomeHelperXPC.swift`](/Shared/Home/HomeHelperXPC.swift),
so the usual service and per-tool switches apply.
Object IDs are HomeKit UUID strings.
Inventory tools return live characteristic values only when `include_values` is true,
with a five-second timeout and at most four outstanding HomeKit reads.
After a lost connection, read-only calls retry once.
Writes are not repeated, because HomeKit may have applied them already;
the error asks the caller to inspect the home before retrying.
With Home turned on in iMCP+,
`uv run Scripts/check-home.py <path-to-imcp-server>` runs a read-only
integration check through iMCP+.
It reads the inventory and one live temperature, humidity, or light value
from an accessory that is only a sensor or thermostat,
and never reads a lock, door, camera, or security device.
It fails if HomeKit refuses that read or no accessory qualifies.

#### HomeKit refusals

HomeKit can refuse a request with "Missing entitlement for API"
(`HMErrorDomain` 80) or "Request not handled" (`HMFErrorDomain` 14).
The error keeps HomeKit's description, domain, and code.

What is known:

- On 2026-11-30, on macOS 27.3, a helper that had no window
  listed homes and accessories,
  but HomeKit refused every item of a thermostat value read with code 80,
  and refused accessory identification with "Request not handled".
- A likely cause, from reading macOS 27.3's HomeKit daemon, is that HomeKit
  counts a process without a visible window scene as running in the background,
  and refuses those requests from it.
  Apple doesn't document this.
- The helper now keeps the concealed window described above.
  On 2026-11-30, on macOS 27.3 with the display awake and unlocked,
  HomeKit accepted a thermostat value read and a bridge identification from it.
  Refusals were also reported earlier with a helper window open,
  which hasn't been checked.
- With this window, no characteristic write or scene change has been tried,
  and neither has a sleeping display or a locked screen.

#### Building the helper

Building the `iMCP` scheme runs
[`Scripts/build-helper.sh`](/Scripts/build-helper.sh),
which builds the `iMCP Helper` scheme for Mac Catalyst in its own
derived-data directory and copies the product into the app.
A direct target dependency selects the iOS variant of the helper,
so the nested build is required.
The script also writes the launch agent plist from
[`Scripts/home-helper.launchd.plist.in`](/Scripts/home-helper.launchd.plist.in),
naming the agent and its Mach service after iMCP+'s bundle identifier,
and the app's entitlements let its sandbox look that Mach service up.
Release builds set `EMBED_HOME_HELPER = NO` by default and leave the helper out.
`Scripts/release.sh` archives public builds with `EMBED_HOME_HELPER=YES HELPER_HOMEKIT=NO`,
so the public download carries the helper without the HomeKit entitlement.

The HomeKit entitlement requires a development certificate and a
provisioning profile with the HomeKit capability.
So the helper uses automatic signing with team `84M4ZF255G`
in both Debug and Release, even though the native Debug app is unsigned.
To build with another team, change it in the helper target's
Signing & Capabilities tab.
The first Mac Catalyst build for a new bundle ID can fail with
"Entitlement com.apple.developer.homekit not found and could not be included in profile",
because automatic provisioning registers the capability only for the iOS destination.
To work around it, build the helper once for iOS to register it,
then build for Mac Catalyst:

```console
xcodebuild -scheme "iMCP Helper" -destination "generic/platform=iOS" \
  -allowProvisioningUpdates build
xcodebuild -scheme "iMCP Helper" -destination "platform=macOS,variant=Mac Catalyst" \
  -allowProvisioningUpdates build
```

An unsigned build of both apps
checks compilation and packaging but can't access HomeKit:

```console
xcodebuild -scheme iMCP -configuration Debug -destination "platform=macOS" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
  HELPER_CODE_SIGNING_ALLOWED=NO build
```

#### Engines (this fork)

In this fork, iMCP+ Helper is the one privileged process.
It isn't sandboxed.
A build signed with a team that has the HomeKit capability carries Home in it;
the public download's helper has no HomeKit entitlement, so its Home tools explain that and change nothing.
The Notes and Mail tools are native in every build, and no engines are bundled.
Reminders has no engine: the app does that work itself with EventKit and ReminderKit,
ported from [RemCTL](https://github.com/viticci/remctl) (MIT, see `App/THIRD-PARTY-NOTICES.md`).

A call to one of the retired engine tool names is refused with the native tools that replace it.
In the public download the helper still runs Terminal tools and the Voice Memos rename,
and its Home tools explain the missing entitlement.

`reminders_status` reports how the Reminders tools stand without reading a reminder.
`reminders_show` is part of the Reminders service and is for clients on this Mac only.
Every Reminders tool that names a reminder takes its identifier or its `deepLink`, and its records carry both.

Features that read protected databases (such as Notes, Mail, Messages, Safari, Voicemail, and Voice Memos) need Full Disk Access in System Settings > Privacy & Security, plus Automation when macOS asks.
macOS credits the helper's requests to the app that contains it,
so add and allow iMCP+, not the helper.
Settings > iMCP+ Helper shows the helper's status and permissions, and restarts the helper after you turn on Full Disk Access.

### Terminal tools (this fork)

Settings > Terminal turns command-line programs on your Mac into MCP tools.
Each program is one tool, such as `terminal_xcodebuild`, that takes any arguments,
and each program is listed once.
**Found on this Mac** offers common programs, such as `xcodebuild`, `ffmpeg`, `git`, and `rg`,
with their common uses in the tool's description;
**Add Tool…** adds any other program.

Terminal tools follow iMCP+'s usual controls, with no read or write settings of their own:

- **Read-only commands always run**, without asking. For a program iMCP+ knows,
  these are commands such as `xcodebuild -list` or `git status`;
  the tool's edit sheet lists them. A run counts as one only if its arguments are exactly
  what that command could make, so an added option or a value that would be read as an option
  doesn't count.
- **Anything else** needs Terminal's **Allow tools that make changes**, at the top of the Tools list,
  and you approve each run in a window that shows the program and every argument,
  with invisible characters written out. **Approve automatically** in General approves these
  like iMCP+'s other confirmations. While the setting is off, a tool is offered only for its
  read-only commands, and a program with none isn't offered.

The edit sheet's **Advanced** section has the rest:

- **Use iMCP+'s permissions**: off at first. macOS then treats the program as
  responsible for its own protected requests. On, the program gets Full Disk
  Access and whatever else you allowed iMCP+.
- **Folder** and **Stop after**: where the program starts, and how long it may run
  (60 seconds at first, 10 minutes at most). Many clients stop waiting sooner.

No shell reads the arguments. Each one is passed whole,
so wildcards, pipes, `$`, and `~` have no effect.
Shells, `env`, `sudo`, `su`, and `doas` are refused as programs.
A program given by name is looked for in
`/opt/homebrew/bin`, `/opt/homebrew/sbin`, `/usr/local/bin`, `~/.local/bin`,
and the system folders, which are also the program's `PATH`.
The path found when you add the tool is the one that runs;
add the tool again if the program moves.
On first launch, saved tools of one program are folded into the one that takes any arguments,
and a tool made from a command template runs only its command.

Output past 100 KB is cut, nothing can be typed into the program,
and a program that exits with an error returns its output as a tool error.

Think about what a tool lets a client do before you add it.
Interpreters such as `python3`, and many programs' own options,
can run any command, so such a tool is as good as a shell
once Allow tools that make changes is on,
and an AI app, including one that connects over the internet, can call it.

The programs run in [iMCP+ Helper](#imcp-helper), because anything that the
sandboxed app starts would be sandboxed too. A build without the helper
can't add or run Terminal tools.
Turning off **Use iMCP+'s permissions** relies on a private macOS function;
if a macOS update removes it, those tools refuse to run.
