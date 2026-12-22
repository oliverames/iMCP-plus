---
name: system
description: Take screenshots, pictures and audio recordings on the user's Mac, and run the command-line tools the user added to iMCP+. Use it for capture and for terminal work such as git, ffmpeg or brew.
---

# Capture and Terminal

## Capture

| Task | Tool |
|---|---|
| The screen, a window or an app | `capture_take_screenshot` |
| A picture with the camera | `capture_take_picture` |
| A recording with the microphone | `capture_record_audio` |

- Unless **Approve automatically** is on, each picture, recording and screenshot opens a window on the Mac first, and nothing is captured until the user approves it. These tools also need "Allow tools that make changes" in Capture settings.
- Use the camera and the microphone only when the user asks, and say when you record and for how long.
- Capture the one window or app you need, not the whole screen. A screenshot can show things that the user didn't mean to share.

`utilities_beep` plays a sound on the Mac, for when the user wants to hear that something is done.

## Terminal

Each program that the user added is one tool, `terminal_` and its name, such as `terminal_git`. It takes `args`, one argument per item. There is no shell: no pipes, no `&&`, no wildcards, no variables.

- Commands that only read, listed in the tool's description, run without asking when their paths are in a folder shared in Files.
- Anything else needs "Allow tools that make changes" in Terminal settings, and the user approves each run on the Mac unless **Approve automatically** is on. Say what you are about to run and why.
- For a long run, start it in the background as the tool's schema describes, then read it with `terminal_job`. The output comes when the run ends.
- `terminal_discover` shows which programs are on the Mac and which are added. Only the user adds, changes or removes one, in iMCP+'s Terminal settings, so suggest it to them.
- After a timeout, the command may still be running. Call `terminal_job` without an ID to list your recent runs, and read that one before you run the command again.
- Prefer the service's own tool when there is one, such as `files_copy` over a copy command.
