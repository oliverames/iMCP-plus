# Edit a note in place

`notes_edit` changes parts of a note and leaves the rest alone, attachments included. It takes a list of `edits`, applies all of them or none, and checks the attachments afterwards. Preview every call with `dryRun: true`.

## Point at the right paragraph

- Get the paragraphs from `notes_structure` with `paragraphs: true`. They are numbered from 0.
- Name a paragraph by `index`, or by text it contains. The text must match exactly one paragraph. If it matches more, the call is refused as `ambiguous_paragraph`: use the index.
- In one call, each number counts the note as the edits before it leave it. To delete several paragraphs, go from the last to the first.

## The edits

| To do | `op` |
|---|---|
| Change words | `replace_text`, `insert_text`, `delete_text` |
| Change or remove a paragraph | `replace_paragraph`, `delete_paragraph` |
| Remove from one paragraph to another | `delete_range` |
| Add paragraphs in a style | `insert_paragraphs` |
| Make it a title, heading, subheading, body or list | `set_style` |
| Bold, italic, underline, strikethrough, highlight, link | `format_text` |
| Tick a checklist item | `set_checked` |

These work on one object, and each goes alone in its call:

| To do | `op` |
|---|---|
| Change a cell, or add or delete a row | `set_cell`, `insert_rows`, `delete_row` |
| Add, move or delete an attachment | `insert_attachment`, `move_attachment`, `delete_attachment` |
| Add a drawing | `insert_drawing` |

An attachment's id is `objects[].identifier` in `notes_structure`.

## Common jobs

- **Fix a typo:** `replace_text` with enough words around it to match once.
- **Turn bold lines into real headings:** `set_style` with `heading` and `clear_bold: true`.
- **Remove blank lines:** `delete_paragraph` for each, last first. For a long run above one paragraph, pass `operations` instead of `edits`, with `trim_line_breaks_before`. It needs the `revisionBefore` of a dry run.
- **Add a section in the middle:** `insert_paragraphs` after the paragraph before it. At the end, `notes_append_rich` is simpler.
- **Make plain lines a checklist:** `set_style` with `checklist`.
- **Highlight or format the whole note:** `format_text` with `whole_note: true` in place of `paragraph`. With `find`, it looks for the words in the whole note, ignoring case; `occurrence: 1` takes the first.
- **Add an empty table:** `notes_table` with `create` and no `rows`.
- **Add a table row:** `notes_table` with `append_rows`. Give one cell for each column; a new table fills short rows with empty cells. Never build the note again to add a row.
- **Link to another note:** `notes_link`. `format_text` takes other addresses, such as web, mail and phone.
- **Check an SVG before drawing it:** `insert_drawing` with `svg` and `dryRun: true`. Without a note id it only analyzes the file and lists what would be lost.

## Checklists, tables and tags

- A checklist item is one line. `notes_checklist` with `add` puts items at the end. With `replace: true`, it replaces the whole list. `set` with `text` also takes a part of an item's text when only one item contains it.
- Plain text leaves out what is in a table. Read cells with `notes_table` and `get`.
- A tag is one word. Removing it from a note doesn't delete the tag.

## Read the result

- `verified: true` means that iMCP+ read the change back. With `verified: false`, read the note yourself. The change can still have landed, above all when the note ends in a list, so don't repeat it.
- Trust `paragraphs` in the result over the before and after pairs, which can be off by one next to an insert.
- To clear bold from part of a paragraph, use one `format_text` with `find` set to those words, alone in its call.
- Bytes or backups of what an edit removed are named in the result, as `attachmentBackup`, `tableBackup` or `fileBackup`. Tell the user where they are if something went wrong.
- An edit reaches the user's other devices when `notes_structure` shows `uploadPending: false`. That can take a minute, and it needs Notes to be open.

## What is refused

With `operations`, plain replacement text for words in more than one formatting is refused as `mixed_formatting`. Give `runs` instead.

A dry run with an old `expectedContentHash` is refused too, so leave the hash out of a dry run. So is a text edit in a paragraph that starts with a picture, when it would move the picture: change the text after it in smaller pieces.

Locked and deleted notes, shared notes that the user can only view, and notes that haven't finished downloading from iCloud. An edit that would touch an attachment is also refused when the attachment isn't on this Mac. Tell the user which one it is.
