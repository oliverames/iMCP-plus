# Review instructions

Failure in this repo means bypassing user approval or confirmation gates, leaking anything the `AGENTS.md` pre-push grep matches onto an upstream PR: fork-only private APIs and paths (`NotesShared`, `NotesPrivate`, `ReminderKit`, `RemindersPrivate`, `NotesSharedBridge`, `Shared/Terminal`) or personal identifiers (`amesconsulting`, `84M4ZF255G`, `DevBootstrap`, `GeneratedBootstrapSecrets`, `oliverames`, `cloudflared`, `AppIconDev`, `iMCP+`), breaking the release security boundary (`get-task-allow` present or missing `iMCP Helper.app`), or causing memory/bridging crashes across Objective-C or AppleScript boundaries. Those are always Important.

- Every claim about behavior needs a file path and line number as evidence.
- If a bug is part of a pattern, name the pattern so every call site gets fixed.
- When adding or changing tools, verify root input schema `"type": "object"`, Photos staying off by default, and result-card classification in `AppWidget.showsCard(for:)` and `ListedToolsShapeTests`.
- When touching private bridges (`NotesPrivate`, `RemindersPrivate`) or AppleScript returns, check autorelease pool buffer copying and dereferenced repeat-loop values.
- When merging upstream, check that fork-only UI text (`iMCP+`, plain wording) and client pairing behavior were not overwritten.
- Skip lockfiles, generated files, and anything `imcp-serverTests` or `swift format lint --strict` already checks.
- Style and naming are a Nit. Report five of those at most.
