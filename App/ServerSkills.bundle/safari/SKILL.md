---
name: safari
description: Search the user's Safari bookmarks, history, Reading List and open tabs, tabs on their other devices included, and open or close pages with iMCP+. Use it to find a page they saw or saved.
---

# Safari

| Task | Tool |
|---|---|
| Find a page the user visited | `safari_history_search` |
| Bookmarks | `safari_bookmarks_search`, `safari_bookmark_folders` |
| Reading List | `safari_reading_list`, `safari_reading_list_add` |
| Tabs open on this Mac | `safari_tabs_list` |
| Tabs open on other devices | `safari_cloud_tabs` |
| Open a page | `safari_open_url` |
| Open tabs from another device here | `safari_cloud_tabs_open` |
| Close a tab | `safari_close_tab` |

- History, the Reading List and tabs from other devices need Full Disk Access for iMCP+. Without it, tell the user to turn it on in System Settings.
- The tools for tabs, and for adding to the Reading List, need Safari to be open. iMCP+ doesn't open it.
- Search history with a few words from the title or address, and with dates if the user remembers them.
- `safari_close_tab` takes the window, the position and the address from `safari_tabs_list`. List the tabs right before, because positions change. If the tab shows another page now, nothing closes.
- Private windows can't be told apart from others in the list. Don't repeat what you see there without a reason.
- If the tools that open, close or save pages aren't listed, "Allow tools that make changes" for Safari or this client's access is off. The `access` skill says which one it is.
- Bookmarks can be read but not changed.
- These tools don't read or click inside a page.
