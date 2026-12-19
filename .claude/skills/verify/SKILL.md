---
name: verify
description: Targeted verification for iMCP changes (Mac app, imcp-server, iOS app). Use before committing, when asked to verify or check a change, or before handoff in iMCP, and before pushing an upstream PR branch.
---

# Verify iMCP

Run only the checks that cover what changed, and show the exact commands and their output in the report.

`Scripts/check.sh` is the pre-PR gate: run it before opening a PR (cloud sessions run it from the Stop hook).

`SLOT` below is the `apple-development:apple-dev` skill's build-slot wrapper. Wrap every `xcodebuild` in it so parallel sessions share the Mac's build slots:

```bash
SLOT=~/Developer/Projects/personal-plugins/plugins/apple-development/skills/apple-dev/build-slots/scripts/slot-run.sh
DD=$(mktemp -d)/DerivedData
```

## Steps

1. Confirm the gitignored `Shared/Mobile/GeneratedBootstrapSecrets.swift` exists (copy it into fresh worktrees, or run `Scripts/generate-bootstrap-secrets.sh`). Without it every scheme fails to compile.
2. Lint changed Swift files against the repo's `.swift-format`:
   ```bash
   git diff --name-only --diff-filter=d HEAD -- '*.swift' | xargs swift format lint --strict
   ```
3. Run the server tests for the area you touched (scheme `imcp-serverTests`, XCTest classes in `Tests/imcp-serverTests/`):
   ```bash
   "$SLOT" imcp xcodebuild test -project iMCP.xcodeproj -scheme imcp-serverTests \
     -destination platform=macOS -derivedDataPath "$DD" \
     -only-testing:imcp-serverTests/NotesTests
   ```
   Pick the `-only-testing:imcp-serverTests/<Class>` values by area:
   - Any added, renamed, or reclassified tool: `ListedToolsShapeTests`, `ToolDefinitionTests`, `ResultCardsTests`, `CardModeTests`, `ServiceWritesTests`
   - Approvals and confirmation gates: `ConnectionApprovalGateTests`, `ConnectionApprovalsTests`, `UnattendedTests`, `OutboundConfirmationTests`, `RemoteApprovalTests`
   - Notes: `NotesTests`, `NotesWriteTests`, `NotesEditTests`, `NotesIDMapperTests`, `NotesPrivateTests` (private bridge)
   - Reminders: `RemindersQueryTests`, `RemindersListsTests`, `RemindersRecordTests`, `RemindersPrivateTests` (private bridge)
   - Mail and Messages: `MailTests`, `MailReadsTests`, `MessagesTests`, `MessagesStoreTests`
   - Home and the helper: `HomeToolsTests`, `HomeAccessGateTests`, `HomeXPCProtocolTests`, `HelperAccessModelTests`
   - Terminal tools: `TerminalServiceTests`, `TerminalRunnerTests`, `TerminalPathScopeTests`
   - Mobile pairing and transport: `MobileToolsTests`, `MobileLinkTests`, `MobilePairingReviewTests`, `MobileOutboxTests`
   - Remote access, OAuth, hub: `RemoteAccessAuthorizationTests`, `OAuthTests`, `HubControllerTests`, `CloudflareTunnelTests`

   Run the whole scheme (drop `-only-testing`) only for cross-cutting changes such as `Shared/Services` plumbing or an upstream merge.
4. Build the Mac app when app, helper, or UI code changed:
   ```bash
   "$SLOT" imcp xcodebuild build -project iMCP.xcodeproj -scheme iMCP \
     -destination platform=macOS -derivedDataPath "$DD"
   ```
   For a release-shaped build, follow the signed Mac build in `AGENTS.md` (Release, `EMBED_HOME_HELPER=YES`, then `Scripts/verify-install.sh <app>`).
5. Build the iOS app when `iOS/`, `iOSWidgets/`, or shared mobile code changed:
   ```bash
   "$SLOT" imcp xcodebuild build -project iMCP.xcodeproj -scheme "iMCP iOS" \
     -destination 'generic/platform=iOS Simulator' -derivedDataPath "$DD"
   ```
6. Negative check: exercise one refusal path for the change (a write with the service's "Allow tools that make changes" off, a missing required argument, or an unknown ID) and confirm the tool returns an error result instead of acting. A test in the matching class above counts if it asserts the refusal.
7. On an upstream PR branch, the `AGENTS.md` pre-push grep must print nothing:
   ```bash
   git diff upstream/main --name-only | xargs grep -n -E 'amesconsulting|84M4ZF255G|DevBootstrap|GeneratedBootstrapSecrets|oliverames|cloudflared|AppIconDev|iMCP\+|Assets/m\.svg|blueprint-grid|NotesShared|NotesPrivate|ReminderKit|RemindersPrivate|NotesSharedBridge|Shared/Terminal'
   ```

Report each command with its pass/fail result and test counts. A test that was skipped or did not run is not a pass.
