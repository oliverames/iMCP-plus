# Organize notes

## Folders

- `notes_folders` lists every folder with its path, such as `Work/Projects`. When two folders have the same name, use the path, the account, or the folder's `identifier`.
- `notes_create_folder` and `notes_rename_folder` do what they say. A rename with `verified: false` shows in Notes but may not be saved yet. Smart folders have `notes_smart_folders`, `notes_create_smart_folder` and `notes_delete_smart_folder`.
- `notes_delete_folder` deletes one empty, ordinary folder, in two steps. Move the notes out first, because it refuses a folder that holds anything.
  1. Read the folder with `notes_folders`, right before. Call `notes_delete_folder` with `dryRun: true` and what you read: `identifier`, `ifTitle`, `ifAccountIdentifier` from `notes_accounts`, and `ifParentIdentifier`, or `ifRoot: true` for a folder at the top.
  2. Repeat the call without `dryRun`, with `ifRevision` set to the `revisionBefore` it returned. If the folder was renamed or moved since, start again at 1.

## Move

- `notes_move` moves one note, and `notes_batch_move` up to 50. The folder must exist.
- A batch isn't all or nothing. Each note has its own result, so report the ones that didn't move.
- To guard a batch, pass `expectedFolders` or `expectedContentHashes`.
- A shared note, or one in a shared folder, is refused, and so is a move into a shared folder, a smart folder or Recently Deleted. The user can do it in Notes.
- `verified: false`, or an error, doesn't prove that the note didn't move. Read the note's folder before you try again. When an outcome is unclear, a batch stops and marks the rest as skipped.
- `scopeGuard` works on every tool that creates, changes, moves or deletes a note, creates or renames a folder, or attaches a file. It names where notes and folders must be, and the folders to stay out of. With it, a batch checks the whole guard before its first change. If it doesn't hold, nothing in the batch is changed.
- If a nested folder isn't found by name, pass its `identifier` from `notes_folders`, or write it as `Parent/Child`.
- For a note with attachments, compare `notes_attachments` before and after.

## Delete and recover

- Deleting moves a note to Recently Deleted, where it stays about 30 days. iMCP+ never erases one for good.
- Confirm with the user first, by title. `notes_delete` and `notes_batch_delete` need each note's current `contentHash`, which `notes_delete` takes as `expectedContentHash`.
- For a few minutes after a delete, `notes_fetch` can still list the note in its old folder, and the result can say `verified: false`. Look in Recently Deleted before you delete again.
- A note already in Recently Deleted is refused, and so is a shared one. The `revisionBefore` of a dry run, which the real delete takes in place of the hash, holds the note, its folder and its attachments. Start again with a new dry run if any of them changed.
- When a note may go only if another one is still there, such as after a merge, name that other note in `guardIdentifier`, first in a dry run and then with the `guardRevisionBefore` it returned as `ifGuardRevision`. If that other note has attachments, pass `activeGuardIdentifier` instead: it only checks that the note is still there.
- Bring a note back with `notes_recover`. Don't write it again from its text: it would lose its attachments, dates and links. Never restore one with AppleScript: Notes then deletes its attachments.

## Attachments

| Task | Tool |
|---|---|
| List | `notes_attachments`, and `notes_list_attachments` as a second look |
| Look at a picture | `notes_attachment_image` |
| Get the file's bytes | `notes_attachment_bytes` |
| Add a file at the end | `notes_add_attachment` |
| Add one somewhere else | `notes_edit` with `insert_attachment` |
| Save to the Mac | `notes_save_attachment`, with `inDownloads: true` for the Downloads folder |
| Remove | `notes_edit` with `delete_attachment` |

Send a file as `base64` with its name. A path works inside iMCP+'s own attachments folder and, for an app on this Mac, inside a folder that the user gave iMCP+: Downloads, or one of the Files folders.

## Merge or tidy notes

1. List the notes, with the attachments of each.
2. Show the user the plan: what goes where, and which notes are left over.
3. Add the text to the note that stays, with `notes_append_rich` or `notes_edit`.
4. Copy each attachment, and check that it arrived, by count and by size.
5. Delete the leftovers only after the user agrees and the check is clean.

## Export

`notes_export` returns up to 50 notes as Markdown, HTML or JSON. `notes_export_to_downloads` writes a new file and replaces nothing. It needs a folder that the user grants once, with **Grant Downloads Access** in iMCP+'s Notes settings. Its HTML holds the pictures and files inside the page, or beside it with `embedAssets: false`. An export is a copy for reading, not a backup to restore from.

A template changes how a Markdown export is written. The user can make one in iMCP+ under Settings > Notes > Edit Export Templates, or you can with `notes_save_template` after `notes_validate_template`.

## Show something in Notes

`notes_show`, `notes_show_folder` and `notes_show_attachment` open it on the Mac. Use them when the user wants to see it. `notes_deep_link` gives a link to a note.

`notes_paragraph_link` with `action: create` gives a link to one paragraph:

- `link` opens on this Mac only, and still finds the paragraph after edits.
- `webLink` does the same on the user's other devices, while a Mac is on. It is there only on a Mac in a hub.
- `noteLink` opens on any device with no Mac, until Notes replaces the paragraph's identifier.

Creating one can give the paragraph a hidden identifier. Its text stays the same.
