# Fork notes

This repository is Oliver Ames's fork of [mattt/iMCP](https://github.com/mattt/iMCP).
`origin` is `oliverames/iMCP-plus`; `upstream` is `mattt/iMCP`.
Open work is tracked in GitHub issues on `oliverames/iMCP-plus`.
Session notes go in this repository's `WORKLOG.md`, newest first.

## Sibling folders outside this repo

| Folder (beside this checkout) | What it is | Public |
|---|---|---|
| `iMCP` (this repository) | Mac and iPhone apps, `imcp-server`, and result-card views | yes |
| `../imcp-hub` | Cloudflare Worker behind `imcp.dev` (Mac hub routing, heartbeats, sealed pairings) | no |
| `../research` | Dated research notes and finished plans | no |
| `../iMCP-worktrees` | Worktrees for upstream PR branches | - |
| `../iMCP-backups` | App backups captured before each local install | - |
| `../libtailscale` | `oliverames/libtailscale` checkout behind the Funnel pin | yes |
| `../iMCP-assets`, `../iMCP-screenshots` | Icon sources (`iMCP+ M.icon`) and screenshots | - |

## Fork vs upstream boundary

- Follow upstream except for the fork-only features below. On merge, take upstream unless the difference is listed here.
- **Private APIs stay on the fork only:** Apple private frameworks (`NotesShared` / NotesKit and `ReminderKit`, plus the home-relative-path entitlement) never go to `mattt/iMCP`. Upstream PRs carry public frameworks only; keep private commits on `oliverames` branches.
- **Permanent on the fork:** NotesShared and ReminderKit private tools, custom menu bar status item/panel (proposed in #382, which was cut down to its folder-access alert wording before it merged), iOS app and dev bootstrap, `Approve automatically` (`Unattended`) switch, Cloudflare Tunnel / OAuth 2.1 / Mac hub (`../imcp-hub`), terminal tools in the unsandboxed helper, client pairing (per-client 0600 credentials in `~/Library/Application Support/imcp-server/clients/` with single-use 6-digit codes; drop upstream's `showNewCredential` window on merge), local dev helpers in `Scripts/`, and **iMCP+** branding/wording.
  - Keep **iMCP+** in user-facing UI text and upright glass `M` icons (`m.svg`, blueprint Dev icon). Bundle IDs stay `com.amesconsulting.imcp.*`, while app/server/Bonjour names stay `iMCP` (`iMCP.app`, `iMCP Helper.app`, `iMCP on <Mac>`). Keep plain UI wording on merge ("AI Apps", "Let AI Apps Connect", "Turn On/Off", "Replace").
- **Replaced by upstream when it ships:** Setup Assistant / Settings redesign / Activity row (#387, #388, #389), bundled XPC Home helper (#317), Safari service, Music playlist writes (#327), Tailnet HTTP (#308), and TopoText write support (if it adds writes).
- **Keep on merge:** `buildForArchiving = "YES"` for `imcp-server` in the `iMCP` scheme (upstream has `NO`). Without it, a Mac archive can't find the C module in Yams, which swift-sdk 1.0.0 brings in, although a normal build works.
- **Left out on merge:** upstream's `--screenshots` mode (merged upstream in #415; fork uses `App/Debug`) and `mattt/pairing-xwing`. Keep fork `messages_fetch` (`threadRootId` + `chatId` on the fork's store).
- **Error text for clients:** like upstream, but `ToolErrorText.frameworkDomains` also lets through Apple frameworks whose messages are fixed sentences (EventKit, MapKit, HealthKit and others). Never add a domain whose text can name a file.
- **One privileged helper, no engines:** All unsandboxed work belongs in the single bundled `iMCP Helper.app` (public downloads omit the HomeKit entitlement and report that gracefully). The old external `../engines` binaries are retired; calls to legacy engine tool names refuse with native replacements.
- **Third-party attribution:** Files ported from `viticci/remctl` (MIT) require a file header and an entry in bundled `App/THIRD-PARTY-NOTICES.md`.

## Invariants

- **Notes IDs:** Keep `NotesIDMapper` exact lookup (upstream matches by title).
- **Tool schemas:** Every tool's root input schema needs `"type": "object"`, because strict clients drop the entire tool list otherwise (#14).
- **Photos service:** Off by default, and dev bootstrap leaves it off.
- **Pinned dependencies:** `TopoText` stays pinned to upstream `0.4.1`; `libtailscale` stays pinned to `oliverames/libtailscale`.
- **Approvals:** Only per-service "Allow tools that make changes" plus the single `Approve automatically` (`Unattended`, default off) switch. No global approval modes.
- **Music playlist writes:** Follow Music's "Allow tools that make changes" switch (off on new installs, preserved on upgrades via `ServiceWrites.keepEarlierDefault`). Add catalog songs by exact catalog ID via the Apple Music API playlist endpoint, never through library membership; refuse order changes on playlists not yet in the cloud library.
- **Home helper:** Keep one concealed window in `HomeHelperXPC` (HomeKit refuses reads/writes without one) and ask for Home access only on Allow (`HomeAccessGate`). Where `SMAppService` refuses the helper (#73), its job must be submitted (`HelperJob`), never loaded from a plist, because macOS refuses a plist's job that window.
- **Private bridge memory safety (`NotesPrivate.perform`, `RemindersPrivate.perform`):** The Swift wrapper autoreleases the alloc-init `NSString` into the queue's pool. Copy bytes (`String(cString:)` on `utf8String`) inside the queue block before the pool drains; bridging directly shares the buffer (use-after-free) and `takeRetainedValue` double-releases.
- **AppleScript list returns:** Append dereferenced values (`(field as text)`), never repeat-loop variables, because loop variables marshal as `obj` object-specifier descriptors whose `stringValue` reads `nil` in Swift.
- **Coordination:** `mattt/iMCP#364` (upstream review order) and `oliverames/iMCP-plus#12` (fork tracking).

## Result cards

A client allocates a card frame from the tool list before a call runs and cannot retract it, so card eligibility cannot depend on runtime outcome (#101). `AppWidget.CardMode` picks which tools show cards (`AppWidget.showsCard(for:)` and `kind(forTool:)`). The default, "Key results", shows only the lookups in `askedToSee` and the new items in `worthConfirming`: a lookup that a model makes for itself on the way to something else stays out, whatever it returns (#146). For the "changes" set:

- **Card:** a change made, a failed change (`<Tool title> Failed` + reason), or a user choice. Unchanged/dry-run calls render under `AppWidget.unchangedPrefix` ("Preview", no check mark).
- **No card:** read/list/search/status tools and routine side-effect actions with nothing to inspect (opening apps, playback/device control, starting sync).
- **Its own page:** `notes_open_workspace` opens `App/Widgets/notes-workspace.html`, where the user works in their notes. The page calls the Notes tools with the client's own permissions, so it can't do more than that client can. It has no network access, and note text goes in as text, never as HTML.
- **One call, one card at most:** Batch tools emit one summary card; bulk work uses guarded batch tools in one call.
- Every new tool must take a side in `ListedToolsShapeTests.testReadsGetNoCardAndChangesGetOneUnlessRoutine`.

## Skills

iMCP+ serves its own guides through the MCP Skills extension, one folder for each area in `App/ServerSkills.bundle`. `ServerSkills.toolPrefixes` says which tools each is about, and a client sees a skill only while it is offered one of them.

- A change to a tool's name, guards or limits goes into its skill in the same commit. `ServerSkillsTests` fails when a skill names a tool that doesn't exist, writes "`tool` with `argument`" for an argument the tool doesn't take, or a tool has no skill.
- Some clients show agents only the skills' names, so the server's instructions (`ServerSkills.instructions`) say that they exist and what the ones not named for an app cover.
- They are public and for every user: no personal rules, no `imcp.dev` setup, no retired engine names. Oliver's own rules are in the `mac:imcp` skill of `personal-plugins`.
- Clients get them only over MCP 2026-07-28, which has no sessions. Remote access answers it in `RemoteAccessServer.answerStateless`. On a local connection, `ApprovalTransport` asks for approval on the first request and holds the rest until the decision, because the SDK looks up a handler before its admission check.
- Keep `skill://` paths. Changing a skill's files makes a client ask the person about it again.

## Lost Mac or iPhone

Settings alone stop an honest device, not someone who reads the keys out of it: every bootstrap build carries the hub key, the Cloudflare credentials and the built-in phone key.

1. **Stop it now.** For a Mac: on a remaining Mac that isn't paused itself, Settings > Remote Access > **Forget**. It stays paused, so the hub sends it nothing. For an iPhone: Settings > iPhone & iPad > **Unpair**. The other Mac follows at its next sync; check there too, since builds before 2026-12-22 kept the built-in phone.
2. **Replace the secrets.** In the Cloudflare dashboard, delete a lost Mac's own tunnel and revoke the API token behind the cert. In the 1Password "iMCP Dev Bootstrap" item, replace `failover_secret`, the Cloudflare tunnel token and cert, and the phone key. For a lost iPhone, the phone key is enough unless its build could have been unpacked.
3. **Rebuild and reinstall.** Run `Scripts/generate-bootstrap-secrets.sh`, then install on both Macs and the iPhone. Each Mac takes the new hub key and the new built-in phone key at launch. An iPhone keeps the key it has saved, so one that still used the old built-in key is refused: pair it with a code. A phone that was paired with a code keeps working. A Mac keeps its saved Cloudflare account, so for a new cert run `defaults write com.amesconsulting.imcp.mac devBootstrap.replaceCloudflareAccount -bool true` while iMCP+ is closed.
4. **Give the Worker the new hub key.** From `../imcp-hub`, set `HUB_TOKEN` to the new `failover_secret` (command in its README). Until the Macs and the Worker agree, the hub refuses them.
5. **End its sign-ins.** For a lost Mac, revoke every app in Settings > AI Apps and connect them again, because the Macs share those grants.

## Build, verify, install, release, and upstream PRs

- **Bootstrap secrets:** Gitignored `Shared/Mobile/GeneratedBootstrapSecrets.swift` is required (`Scripts/generate-bootstrap-secrets.sh` creates it).
- **Verify a change:** Follow `.claude/skills/verify/SKILL.md` (scoped `imcp-serverTests` classes, app build, `swift format lint --strict` on changed files).
- **Signed Mac build:** `xcodebuild -scheme iMCP -configuration Release -destination platform=macOS EMBED_HOME_HELPER=YES -derivedDataPath <scratch> build`, then `Scripts/verify-install.sh <app>` (checks deep strict codesign, hardened runtime, and no `get-task-allow` so nothing can attach a debugger to inherit Helper permissions). If shell `xcodebuild` is blocked, use Xcode MCP in a throwaway worktree with secrets copied, Release + `EMBED_HOME_HELPER=YES`, and verify `Contents/Helpers/iMCP Helper.app` is bundled.
- **Local install (MacBook Pro first, then home-server):** Back up the existing app to `../iMCP-backups/iMCP-before-<change>-<date>.app` (`~/iMCP-backups` on home-server), quit iMCP and wait up to 30 s for exit, replace `/Applications/iMCP.app`, restart `iMCP Helper`, wait 2 s before reopening (macOS drops an open sent during quit), and verify launch. Batch changes to avoid disrupting other sessions. The backups hold the same keys as the app: keep only the newest one, and ask Oliver before older ones go to the Trash.
- **Mac Sparkle release:** `VERSION=<x.y.z> Scripts/release.sh local` strips dev bootstrap and engines, notarizes, signs the appcast with "imcp_plus Sparkle EdDSA" from 1Password, and leaves a draft GitHub release. Run `VERSION=<x.y.z> Scripts/release.sh publish` only when Oliver asks. It also points the `imcp-plus` cask in `oliverames/homebrew-tap` at the release; if only that part fails, fix it and run `VERSION=<x.y.z> Scripts/release.sh tap`. Never install that cask on Oliver's Macs, because the public build would replace the one with the dev bootstrap. Bare `Scripts/release.sh` defaults to `all` and pushes the tag. Debug and dev-bootstrap builds never check `appcast.xml`.
- **iOS TestFlight:** Xcode Cloud builds `iMCP iOS` from this public source, with no keys in it: run `cloud_testflight.py start "iMCP iOS" main` from the `app-release` skill (`testflight/scripts/`), or start the `TestFlight` workflow in App Store Connect. The script also puts the build in the internal group. The workflow starts by hand only and must never get secrets, or a pull request or push start. It numbers its own builds, from 200. `ci_scripts/` writes an empty bootstrap file and refuses to build if it holds a value. An iPhone that has connected before keeps its saved pairing; a new one pairs with the Mac's code.
- **iOS TestFlight from a Mac:** Only when the build must carry dev bootstrap. Archive `iMCP iOS` Release for generic iOS (never `Scripts/release.sh`) with a build number above the newest in TestFlight, export with automatic signing (team `84M4ZF255G`; `destination=upload` uploads directly), or upload via `xcrun altool` using "Ames Consulting App Store Connect API Key" from 1Password Development vault (`credential` = Key ID, `Issuer ID` = issuer; stage key at `~/.private_keys/AuthKey_<KEY_ID>.p8` mode 600 and delete after upload).
  - App Intent descriptions/parameters must avoid "iphone", "ipad", "mac", "apple", and "siri" (ITMS-90626); use "this device" and "the user's computer".
  - Poll `buildUploads` for processing errors, confirm `VALID` on `/v1/builds` (sorted by `-uploadedDate`) with `usesNonExemptEncryption=false`, and check `internalBuildState` instead of assigning the internal group (it auto-distributes builds uploaded from a Mac); read distribution from the group's builds, since `betaBuilds` 404s for this key.
  - If platform build numbers diverge, `Scripts/release.sh bump` normalizes to max. Manual iOS-only bumps touch `iMCP iOS`, `iMCP iOS Widgets`, and `iMCP iOS UITests` only (never Helper or SignatureService).
- **Upstream PRs:** Branch from `upstream/main` (`git switch -c pr/<name> upstream/main`), never fork `main`. Before pushing, confirm this returns nothing:
  `git diff upstream/main --name-only | xargs grep -n -E 'amesconsulting|84M4ZF255G|DevBootstrap|GeneratedBootstrapSecrets|oliverames|cloudflared|AppIconDev|iMCP\+|Assets/m\.svg|blueprint-grid|NotesShared|NotesPrivate|ReminderKit|RemindersPrivate|NotesSharedBridge|Shared/Terminal'`
