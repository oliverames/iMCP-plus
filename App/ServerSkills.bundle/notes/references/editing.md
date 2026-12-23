# Edit a note in place

`notes_edit` changes parts of a note and leaves the rest alone, attachments included. It takes a list of `edits`, applies all of them or none, and checks the attachments afterwards. Preview every call with `dryRun: true`.

## Point at the right paragraph

- Get the paragraphs from `notes_structure` with `paragraphs: true`. They are numbered from 0.
- Name a paragraph by `index`, or by text it contains. The text must match exactly one paragraph. If it matches more, the call is refused as `ambiguous_paragraph`: use the index.
- In one call, each number counts the note as the edits before it leave it. To delete several paragraphs, go from the last to the first.
- `set_style` and `format_text` run after the text edits of the same call, so their numbers count the edited note. A dry run shows them.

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

An attachment's id is `objects[].identifier` in `notes_structure`. Their dry run shows the table's cells, the attachment, and where it lands, and needs "Allow tools that make changes" too.

- `delete_row` takes `row`, or `key` and `value`, the exact text of both cells. That form needs a table with two columns that is the note's only attachment.
- `insert_drawing` puts the drawing at the end of the note. Before macOS 27 it is Notes' older kind of drawing. To apply an SVG, pass `svg_analysis_digest` from its dry run, and `allow_svg_loss` for each loss in `requiredLosses`.
- `prune_table` removes a table that the note still holds but no longer shows. Pass the ids of both tables, and the `revisionBefore` of its dry run, which also holds the text and both tables as they were. If any of them changed, it is refused.
- Notes makes the preview of a new attachment when it shows the note.

## What text and styles can do

- `insert_paragraphs` takes body, heading, subheading, monospaced, bulleted, dashed, numbered, checklist and quote. The title style is only for the first paragraph.
- Web and mail addresses in new text become links, and `linksAdded` counts them. Pass `linkify: false` to leave them as text.
- `set_style` and `format_text` work in every paragraph, also an empty one or one with a picture, a tag or a link to a note. The empty last paragraph of a note can't take a style.
- `link` takes any address but `about`, `blob`, `data`, `file`, `filesystem` and `javascript`.

## Common jobs

- **Fix a typo:** `replace_text` with enough words around it to match once.
- **Turn bold lines into real headings:** `set_style` with `heading` and `clear_bold: true`.
- **Remove blank lines:** `delete_paragraph` for each, last first. For a long run above one paragraph, pass `operations` instead of `edits`, with `trim_line_breaks_before`. It needs the `revisionBefore` of a dry run.
- **Add a section in the middle:** `insert_paragraphs` after the paragraph before it. At the end, `notes_append_rich` is simpler.
- **Make plain lines a checklist:** `set_style` with `checklist`.
- **Highlight or format the whole note:** `format_text` with `whole_note: true` in place of `paragraph`. With `find`, it looks for the words in the whole note, ignoring case; `occurrence: 1` takes the first.
- **Add an empty table:** `notes_table` with `action: create` and no `rows`.
- **Add a table row:** `notes_table` with `action: append_rows`. Give one cell for each column; a new table fills short rows with empty cells. Never build the note again to add a row.
- **Link to another note:** `notes_link`. `format_text` takes other addresses, such as web, mail and phone.
- **Check an SVG before drawing it:** `insert_drawing` with `svg` and `dryRun: true`. Without a note id it only analyzes the file and lists what would be lost.

## Checklists, tables and tags

- A checklist item is one line. `notes_checklist` with `action: add` puts items at the end. With `replace: true`, it replaces the whole list. `set` with `text` also takes a part of an item's text when only one item contains it.
- Plain text leaves out what is in a table. Read cells with `notes_table` and `action: get`.
- A tag is one word. Removing it from a note doesn't delete the tag.

## Read the result

- `verified: true` means that iMCP+ read the change back. With `verified: false`, read the note yourself. The change can still have landed, above all when the note ends in a list, so don't repeat it.
- Trust `paragraphs` in the result over the before and after pairs, which can be off by one next to an insert.
- To clear bold from part of a paragraph, use one `format_text` with `find` set to those words, alone in its call.
- Bytes or backups of what an edit removed are named in the result, as `attachmentBackup`, `tableBackup` or `fileBackup`. Tell the user where they are if something went wrong.
- With `verified: false`, `verifyDetail` lists up to 5 paragraphs that differ, with their styles, links and attachments.
- `attachmentsVerified` says that the attachments were read again after the write, and `marksCleared` how many deletion marks iMCP+ took off ones the note kept. If one is missing or still marked, tell the user not to quit Notes.
- `planner: native` means that iMCP+ planned the text itself, as it does next to pictures. It needs nothing from you.
- `replicasBefore` and `replicasAfter` count the note's sync identities. Tell the user if the number keeps growing from edit to edit.
- `cloudSync` is the upload state right after the save. "unknown" means that it couldn't be read, and nothing forces a sync.
- An edit reaches the user's other devices when `notes_structure` shows `uploadPending: false`. That can take a minute, and it needs Notes to be open.

## What is refused

With `operations`, plain replacement text for words in more than one formatting is refused as `mixed_formatting`. Give `runs` instead.

A dry run with an old `expectedContentHash` isn't refused: it shows the note as it is now, with `expectedContentHashMatches: false`.

A text edit in a paragraph that starts with a picture is refused when it would move the picture: change the text after it in smaller pieces.

Locked and deleted notes, shared notes that the user can only view, and notes that haven't finished downloading from iCloud. An edit that would touch an attachment is also refused when the attachment isn't on this Mac. Tell the user which one it is.
