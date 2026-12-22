---
name: photos
description: Find, look at and save pictures and videos in the user's Photos library with iMCP+. Use it only when the user asks about their own photos.
---

# Photos

The library is personal. Use these tools only when the user asks about their photos, and look at no more than the question needs.

| Task | Tool |
|---|---|
| Albums and folders | `photos_albums_list` |
| Find by date, album, type, favorite or place | `photos_fetch` |
| Look at several at once | `photos_contact_sheet` |
| Look at one | `photo_image_fetch` |
| Let the user choose | `photos_pick` |
| Save a picture or video | `photos_save` |

- `photos_fetch` returns details, not pictures, and it can't search what a photo shows or who is in it. When the question is about that, call `photos_pick`: its picker can search that way, and the user chooses.
- To look for something by eye, narrow by date or album, call `photos_contact_sheet`, then `photo_image_fetch` for the ones that matter. The numbers on the sheet follow the order of the `ids` that you passed.
- "Not available" on a sheet means that the photo is in iCloud and couldn't be loaded.
- `photos_save` adds a new item on every call, even for the same file. Don't repeat it when the result has no `@id`: the photo was saved.
- If `photos_save` isn't listed, "Allow tools that make changes" for Photos or this client's access is off. The `access` skill says which one it is.
- There are no tools to edit or delete photos.
