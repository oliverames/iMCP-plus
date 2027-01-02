---
name: home
description: Read and control the user's Apple Home with iMCP+ - accessories, rooms, zones, scenes and automations. Use it to check a sensor, turn something on or off, run a scene, or organize the home.
---

# Apple Home

Start with `homes_list`. It shows the homes, which is primary, and whether macOS lets iMCP+ use them. When there is more than one home, every other list and create tool needs its `home`.

## Which tool

| Task | Tool |
|---|---|
| Find an accessory | `accessories_list`, filtered by room, category or name |
| Its current state | `accessories_get` with `include_values`, or `characteristics_read` |
| Run a scene | `scenes_execute` |
| Change one thing | `characteristics_write` |
| Everything at once | `home_export` |
| Rooms and zones | `rooms_list`, `rooms_create`, `rooms_rename`, `rooms_remove`, `zones_list`, `zones_create`, `zones_update`, `zones_remove` |
| Scenes | `scenes_list`, `scenes_create`, `scenes_update`, `scenes_remove` |
| Automations | `automations_list`, `automations_create`, `automations_update`, `automations_remove` |
| Accessories | `accessories_assign_room`, `accessories_rename`, `accessories_identify`, `accessories_remove`, `services_rename` |

## Control something

1. Look for a scene that does it, with `scenes_list`, and run it.
2. Otherwise call `accessories_get` with `include_values`. It gives each characteristic's identifier, format, limits and current value.
3. Call `characteristics_write` with a value in that format, then read it back.

Unless **Approve automatically** is on, each change, a scene included, opens a window on the Mac that says what will happen, such as "Unlock (0)" for a lock or each action of a scene, and waits for the user. A change that is too long for that window, or that has more than 10 arguments or 500 values, is refused, so split it.

These calls act on real things. Ask before you open a lock, a garage door or anything else that affects safety, unless the user asked for exactly that.

## Good to know

- An accessory that is off or out of reach gives an error for itself only. The rest of the answer is good.
- `isReachable` in `accessories_list` says which accessories HomeKit can't reach. The list itself never waits for a device.
- A Home read ends after 45 seconds with an error that says what it was waiting for. Try it once more after a minute.
- `automations_list` can leave out automations made with Shortcuts and some conditions from the Home app.
- `automations_create` makes the automation active at once.
- `accessories_remove` means that the user has to pair the accessory again. Confirm it, and any other removal, first.
- Before a larger reorganization, keep a `home_export` so that you can compare.
- If every Home call fails, the user checks iMCP+ Helper in iMCP+ Settings and Home access in System Settings.
