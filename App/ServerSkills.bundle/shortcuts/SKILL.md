---
name: shortcuts
description: List, open, run and create shortcuts in the Shortcuts app on the user's Mac with iMCP+. Use it to run an existing shortcut or to build a new one.
---

# Shortcuts

| Task | Tool |
|---|---|
| Find a shortcut | `shortcuts_list`, `shortcuts_folders` |
| Run one | `shortcuts_run` |
| Open one in the editor | `shortcuts_view` |
| Build one | `shortcuts_create` |

## Run

A shortcut can do anything: send, delete, buy, unlock. Its name doesn't tell you. Run one only when the user asks for it, by the exact name from `shortcuts_list`. If you don't know what it does, ask, or open it with `shortcuts_view` so that the user can look.

Unless **Approve automatically** is on, each run opens a window on the Mac with the shortcut's name and input, and nothing runs until the user approves it.

A run times out after 5 minutes. What the shortcut started can still be running then. Check its effect before you run it again.

## Create

1. Keep the first version small. Each action gets the output of the one before it.
2. Use the action identifiers in the description of `shortcuts_create`. Apple doesn't document the others.
3. The tool opens the Add Shortcut window. Nothing is added until the user clicks Add Shortcut, so tell them.
4. Open the result with `shortcuts_view`, and ask the user whether it looks right before you run it.

iMCP+ can't change or delete a shortcut. For a new version, the user removes the old one. Creating needs iMCP+ Helper.
