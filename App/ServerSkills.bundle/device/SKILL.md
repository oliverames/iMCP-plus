---
name: device
description: Use alarms, timers, Health data, workouts, clinical records and device status from the user's paired iPhone or iPad through iMCP+. Use it to set an alarm or timer, or for steps, sleep, heart rate and similar questions.
---

# iPhone and iPad

These tools use the iMCP+ app on a paired iPhone or iPad. Call `mobile_status` first: it says whether a device is paired and connected, and when each service last synced.

## What needs the device

- Alarms, timers, and samples such as heart rate need the device to be reachable.
- Other answers come from what the device last sent. They carry `synced_at` and `stale`. Tell the user when an answer is stale.

## Alarms and timers

| Task | Tool |
|---|---|
| Set an alarm | `alarms_create` |
| Start a timer | `timers_create` with `duration_seconds` |
| List or cancel | `alarms_list`, `alarms_cancel` |

- For one alarm at a set moment, pass `fire_at` with a time zone. For the next time a clock shows a time, pass `hour` and `minute`, and `weekdays` to repeat. Don't mix the two.
- They sound even in silent mode and Focus. Create one only when the user asks, with a clear `title`.
- Pass an `id` that you make, a UUID. If the answer is lost, the same call with the same `id` returns the first alarm instead of adding another.
- Only alarms and timers made by iMCP+ are listed. The Clock app's own alarms can't be read or changed.

## Health

| Task | Tool |
|---|---|
| Totals and averages by hour, day, week or month | `health_statistics` |
| Single samples | `health_fetch` |
| Workouts | `workouts_fetch` |
| Clinical records | `clinical_records_fetch` |

- Prefer `health_statistics` for "how many steps" or "how did I sleep". Its daily values work without the device connected.
- An empty answer means no samples or no permission. Health doesn't say which, so don't report zero.
- Health and clinical data is sensitive. Read only what the question needs, and don't copy it into notes, messages or other services unless the user asks.
- Report the numbers. Don't diagnose.
