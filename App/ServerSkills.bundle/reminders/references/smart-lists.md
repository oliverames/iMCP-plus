# Smart lists

To make or edit a smart list, pass `rules` to `reminders_smart_lists`, for example flagged true with one list, and try the same `rules` in `reminders_smart_filter_preview` first. `match` says whether all rules or any must match, and `tag_match` does so for the tags. Use `filter` only for a place or a car. `symbol` or `emoji` sets the icon, and `color` the color, by name or as #RRGGBB.

A custom smart list can be saved with flagged, priorities, tags, a date or date range, a time of day, one list, or a place. Reminders shows no rule for the rest (no tags, no date, a relative date range, no time, several or excluded lists, completed, urgent, sections, parent, subtasks, text), so saving them is refused; `reminders_smart_filter_preview` can still match them once.
