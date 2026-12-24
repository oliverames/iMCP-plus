---
name: verify
description: Verify iMCP changes (Mac app, imcp-server, iOS app) with the builds and tests on GitHub's macOS runners. Use before committing, when asked to verify or check a change, or before handoff in iMCP, and before pushing an upstream PR branch.
---

# Verify iMCP

Tests and builds run on GitHub's macOS runners, not on Oliver's Macs. Don't run `swift test`, `xcodebuild test`, `make test` or the check script on a local Mac.

## Steps

1. Commit on a branch, push it and open a pull request. `ci.yml` runs the checks on macOS 27 with the newest Xcode GitHub offers:
   ```bash
   gh pr create --repo oliverames/iMCP-plus --fill
   gh pr checks --repo oliverames/iMCP-plus --watch
   ```
   For a branch without a pull request, use `gh workflow run ci.yml --repo oliverames/iMCP-plus --ref <branch>`.
2. When a check fails, read it with `gh run view <run-id> --repo oliverames/iMCP-plus --log-failed`, fix it and push again.
   The workflow lints, builds the Mac and iOS apps without signing, and runs the whole `imcp-serverTests` scheme with an empty `GeneratedBootstrapSecrets.swift`.
3. Lint changed Swift files before pushing. It doesn't build anything:
   ```bash
   git diff --name-only --diff-filter=d HEAD -- '*.swift' | xargs swift format lint --strict
   ```
4. Add or update tests in the class for the area you touched (`Tests/imcp-serverTests/`):
   - Any added, renamed, or reclassified tool: `ListedToolsShapeTests`, `ToolDefinitionTests`, `ResultCardsTests`, `CardModeTests`, `ServiceWritesTests`
   - Approvals and confirmation gates: `ConnectionApprovalGateTests`, `ConnectionApprovalsTests`, `UnattendedTests`, `OutboundConfirmationTests`, `RemoteApprovalTests`
   - Notes: `NotesTests`, `NotesWriteTests`, `NotesEditTests`, `NotesIDMapperTests`, `NotesPrivateTests` (private bridge)
   - Reminders: `RemindersQueryTests`, `RemindersListsTests`, `RemindersRecordTests`, `RemindersPrivateTests` (private bridge)
   - Mail and Messages: `MailTests`, `MailReadsTests`, `MessagesTests`, `MessagesStoreTests`
   - Home and the helper: `HomeToolsTests`, `HomeAccessGateTests`, `HomeXPCProtocolTests`, `HelperAccessModelTests`
   - Terminal tools: `TerminalServiceTests`, `TerminalRunnerTests`, `TerminalPathScopeTests`
   - Mobile pairing and transport: `MobileToolsTests`, `MobileLinkTests`, `MobilePairingReviewTests`, `MobileOutboxTests`
   - Remote access, OAuth, hub: `RemoteAccessAuthorizationTests`, `OAuthTests`, `HubControllerTests`, `CloudflareTunnelTests`

5. A signed release build stays on the Mac: follow the signed Mac build in `AGENTS.md`, then `Scripts/verify-install.sh <app>`.
6. Negative check: exercise one refusal path for the change (a write with the service's "Allow tools that make changes" off, a missing required argument, or an unknown ID) and confirm the tool returns an error result instead of acting. A test in the matching class above counts if it asserts the refusal.
7. On an upstream PR branch, the `AGENTS.md` pre-push grep must print nothing:
   ```bash
   git diff upstream/main --name-only | xargs grep -n -E 'amesconsulting|84M4ZF255G|DevBootstrap|GeneratedBootstrapSecrets|oliverames|cloudflared|AppIconDev|iMCP\+|Assets/m\.svg|blueprint-grid|NotesShared|NotesPrivate|ReminderKit|RemindersPrivate|NotesSharedBridge|Shared/Terminal'
   ```

Report the run link with its result and test counts. A test that was skipped or did not run is not a pass.
