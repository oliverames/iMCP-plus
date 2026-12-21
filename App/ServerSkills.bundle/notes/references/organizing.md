# Organize notes

## Folders

- `notes_folders` lists every folder with its path, such as `Work/Projects`. When two folders have the same name, use the path, the account, or the folder's `identifier`.
- `notes_create_folder` and `notes_rename_folder` do what they say. Smart folders have `notes_smart_folders`, `notes_create_smart_folder` and `notes_delete_smart_folder`.
- `notes_delete_folder` deletes one empty, ordinary folder, in two steps: a dry run, then the same call with `ifRevision` set to the `revisionBefore` it returned. Move the notes out first. It refuses a folder that holds anything.

## Move

- `notes_move` moves one note, and `notes_batch_move` up to 50. The folder must exist.
- A batch isn't all or nothing. Each note has its own result, so report the ones that didn't move.
- To guard a batch, pass `expectedFolders` or `expectedContentHashes`.
- An error doesn't prove that the note didn't move. Read the note's folder before you try again.
- If a nested folder isn't found by name, pass its `identifier` from `notes_folders`, or write it as `Parent/Child`.
- For a note with attachments, compare `notes_attachments` before and after.

## Delete and recover

- Deleting moves a note to Recently Deleted, where it stays about 30 days. iMCP+ never erases one for good.
- Confirm with the user first, by title. `notes_delete` and `notes_batch_delete` need each note's current `contentHash`.
- For a few minutes after a delete, `notes_fetch` can still list the note in its old folder. Look in Recently Deleted before you delete again.
- When a note may go only if another one is still there, such as after a merge, name that other note in `guardIdentifier`, first in a dry run and then with the `guardRevisionBefore` it returned as `ifGuardRevision`.
- Deleting a note that someone else shared can take it away from the user without putting it in Recently Deleted.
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

Send a file as `base64` with its name. A path works only inside iMCP+'s own attachments folder.

## Merge or tidy notes

1. List the notes, with the attachments of each.
2. Show the user the plan: what goes where, and which notes are left over.
3. Add the text to the note that stays, with `notes_append_rich` or `notes_edit`.
4. Copy each attachment, and check that it arrived, by count and by size.
5. Delete the leftovers only after the user agrees and the check is clean.

## Export

`notes_export` returns up to 50 notes as Markdown, HTML or JSON. `notes_export_to_downloads` writes a new file and replaces nothing. An export is a copy for reading, not a backup to restore from.

## Show something in Notes

`notes_show`, `notes_show_folder` and `notes_show_attachment` open it on the Mac. Use them when the user wants to see it. `notes_deep_link` gives a link to a note.
