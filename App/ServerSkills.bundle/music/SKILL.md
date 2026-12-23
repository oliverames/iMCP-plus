---
name: music
description: Search Apple Music, control playback, and build and tidy playlists and the library in the Music app with iMCP+. Use it to play or skip, find songs, make or reorder a playlist, or remove duplicates.
---

# Music

## Which tool

| Task | Tool |
|---|---|
| What is playing | `music_now_playing` |
| Play, pause, skip, seek | `music_control` |
| Find a song on Apple Music | `music_catalog_search` |
| See playlists and folders | `music_playlists_list`, `music_folders_list` |
| Songs in a playlist | `music_playlist_tracks`; pass `nextOffset` as `offset` until it is null |
| Songs in the library | `music_library_tracks` |
| Make a playlist or a folder | `music_playlist_create`, `music_folder_create` |
| Rename it, or change its description | `music_playlist_update` |
| Put a playlist in a folder | `music_playlist_move` |
| Add songs | `music_playlist_add_tracks` |
| Take songs out | `music_playlist_remove_tracks`, `music_playlist_remove_duplicates` |
| Swap or reorder songs | `music_playlist_replace_track`, `music_playlist_reorder` |
| Delete a playlist | `music_playlist_delete` |
| Add to or remove from the library | `music_library_add`, `music_library_remove` |

## Build a playlist

1. Call `music_playlists_list`. Music allows two playlists with one name, so check that it doesn't exist yet.
2. Call `music_playlist_create`, and keep the ID it returns. If the status is `pending`, make the same call again in a minute for the ID; within 10 minutes that doesn't make a second playlist, unless the note says that Apple Music hasn't confirmed it. Then look for it with `music_playlists_list` first.
3. Find each song with `music_catalog_search`. Pass `types: ["songs"]`, because without it the answer also has albums, artists and playlists. `limit` is 25 at most. Check the artist, album and version, because live, remastered and karaoke versions look alike.
4. Call `music_playlist_add_tracks` once with all the `catalogIDs`, in order, up to 500. With more than 8, it answers with a `jobID`: call it again with only that until the job is done. Songs that Music already has go in `trackIDs`.
5. Read it back with `music_playlist_tracks`. A song that is `pending` can take a while to show up, so don't add it again. A song marked `failed` wasn't added, and can be sent again.

A song in a playlist is not a song in the library. Don't call `music_library_add` to build a playlist. Use it only when the user wants the song in the library.

## Before you remove anything

- A song that is only in one playlist is gone from Music when it leaves that playlist. `inLibrary: false` marks those songs.
- `music_playlist_remove_tracks` removes every copy of a song. For repeats, use `music_playlist_remove_duplicates`.
- `music_playlist_delete` needs `confirm: true`. Ask the user first.
- `music_library_remove` works in two steps. Call it with `dryRun: true`, show the user the count, then call it with only `confirm: true` and the `dryRunToken`.
- `music_playlist_move` to the top level makes a copy and deletes the original. Its ID changes, and a shared link stops working.

## Limits

- `music_library_tracks` lists songs only, not music videos or podcasts, and `music_library_remove` by date selects songs only. A date has to be a full ISO 8601 date or time.
- Only playlists that the user filled can change. Smart playlists, and those that Music manages, are refused.
- Reordering and replacing copy the songs after the change back in, so Music shows them as added now.
- Reordering, replacing and removing duplicates stop when they find that the playlist changed, such as when a song syncs in. No song is lost, but the error says if some are now in the playlist twice. Read it, and ask the user before you take any out.
- Songs go only to a playlist that iMCP+ is certain is the same one in Apple Music. When it can't tell, usually because two playlists or folders have one name and were added within ten minutes of each other, it refuses and changes nothing. Ask the user to rename one of them in Music.
- Moving a playlist out of its folder stops, and keeps the original, if the playlist changed while it was copied.
- `music_playlist_replace_track` keeps the old song when it can't tell that the new entry is the one asked for (`matchedByPlace`). Both are then in the playlist: read it, and ask the user which one goes.
- If the tools that change playlists or the library aren't listed, "Allow tools that make changes" for Music or this client's access is off. The `access` skill says which one it is.
- Turning off "Allow tools that make changes" stops a change that is still under way. Songs that were already sent stay.
- Catalog songs need an Apple Music subscription with Sync Library on.
- If the result and a later read disagree, trust the later read.
