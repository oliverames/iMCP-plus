---
name: imcp-notes
description: Read, search, create, and edit Apple Notes on the Mac. Use when the user asks about notes, a note by title, folders, tags, checklists, or to write or change a note on the Mac.
---

# Mac Notes

- A note the user names by title is a Note you can find yourself. Read it with Read Note; add to it with Append to Note, which confirms on the device.
- To find notes by their text, folder, dates, or tag, use Run Tool `notes_fetch`; read one with `notes_read`.
- Create with `notes_create`; create a folder with `notes_create_folder`.
- Edit text in place with `notes_edit` (give 1 to 20 edits). Call it with dryRun first, then apply with the revisionBefore that the dry run returned.
- Pass `expectedContentHash` from a read to the tools that change or delete a note. Never retry a create; read back after a timeout.
- Move to Recently Deleted with `notes_delete`; confirm before any delete.
