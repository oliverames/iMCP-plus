# Import and export

## Export

A long export comes in parts: while `truncated` is true, call again with `offset` set to `nextOffset`, and join the parts before an import so subtasks stay with their reminders.

An export in JSON imports back with its dates, repeat, alarms, and subtasks. What can't come back is in the `note` of both results and in `ignoredFields` of the import: assignments, attachments, completion, a place alarm without coordinates, and the order in the list. Tell the user before you import.

## Import

`reminders_import` reports a partial import as `status` `partial`, with the failed items in `errors` and what was made in `createdIds`. Import only the items that are missing, never the whole file again. An import with an item that can't be read is refused before anything is created; `dry_run` lists every such item, and names a bad subtask by its title and its own row. `count`, `total`, and `created` include subtasks, and `subtasks` says how many of them there are.
