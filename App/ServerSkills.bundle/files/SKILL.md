---
name: files
description: List, read, search, write, copy, move, download, tag and trash files in the folders the user shared with iMCP+. Use it for any work with files on the user's Mac.
---

# Files

iMCP+ sees only the folders that the user shared in Files settings. Call `files_roots` first: it lists them and says whether files can be changed. Every path starts with one of those names, such as `Documents/Taxes/2025.pdf`.

## Which tool

| Task | Tool |
|---|---|
| List a folder | `files_list`; pass `nextOffset` as `offset` for more |
| Find files by name or by text inside them | `files_search` |
| Size, dates, and a hash | `files_stat`, with `includeHash` for the hash |
| Read | `files_read` |
| Create or replace | `files_write` |
| Add to the end | `files_append` |
| Copy, whatever the size | `files_copy` |
| Move or rename | `files_move` |
| Make a folder | `files_mkdir` |
| Fetch from an https address | `files_download` |
| Finder tags | `files_tags`, `files_set_tags` |
| Throw away | `files_trash` |

## Replace a file safely

1. Read it, or call `files_stat` with `includeHash`.
2. Call `files_write` with `expectedSha256` or `expectedModified` from that answer. If the file changed since, the write is refused: read it again.

Use `overwrite: true` only when the user wants the file replaced whatever it holds now. The old file goes to the Trash, and the result says where.

## Large files

- Reading: pass `format: "base64"` and a large `maxBytes`, then each `nextOffset` until `truncated` is false.
- Writing: send the first piece with `files_write` and each next one with `files_append` and `expectedSize`, the file's size before that piece. A piece that already arrived is refused, so nothing is written twice. Text goes in with the file's own encoding, and is refused if that is not clear.
- Don't read a file only to copy it. `files_copy` and `files_download` move the bytes without them passing through you.
- A long `files_download` answers with a `jobID`. Call it again with only that to see how it went. To resume one that stopped, repeat the call with the same address and path. A client on another device can't download from this Mac's own network.
- A content search passes over files whose contents are only in the cloud, and counts them in `notDownloaded`.

## Good to know

- `files_move` and `files_copy` never replace anything: the destination must not exist, and the folder that holds it must.
- `files_search` stops at its limit or when its time runs out, and says so. No match then doesn't mean that the file isn't there.
- `files_set_tags` refuses a file that has another hard link, and one whose tags can't be read. A batch that stops early says why in `stopped` and lists the paths it didn't get to in `notAttempted`. A file can have up to 100 tags. `partial: true` means that the new tags were saved but the color label wasn't; `error` says why, and the same call again updates it.
- Nothing is deleted for good. Items from iCloud Drive go to iCloud Drive's own Trash.
- A folder that needs to be added again is for the user to fix in Files settings.
- If the tools that change files aren't listed, "Allow tools that make changes" for Files or this client's access is off. The `access` skill says which one it is.
- Before you move, rename or trash many files, show the list and wait for a yes.
