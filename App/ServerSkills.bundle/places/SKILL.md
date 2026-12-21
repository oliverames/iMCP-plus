---
name: places
description: Find places, routes, travel times, maps, weather forecasts and the user's current location with iMCP+. Use it for "near me", directions, "how long to get to", an address lookup, or the weather.
---

# Location, maps and weather

| Task | Tool |
|---|---|
| Where the user is | `location_current` |
| A business, landmark or place name | `maps_search` |
| What is near a point | `maps_explore` |
| A postal address to coordinates | `location_geocode` |
| Coordinates to an address | `location_reverse-geocode` |
| Driving or walking directions | `maps_directions` |
| Travel time, transit included | `maps_eta` |
| A picture of a map | `maps_generate` |
| Weather now, by hour, by day, or for the next hour | `weather_current`, `weather_hourly`, `weather_daily`, `weather_minute` |

- Use `maps_search` for names. `location_geocode` is only for postal addresses, and can turn a place name into an unrelated street.
- The weather tools take a latitude and longitude. For a place, call `maps_search` first. For "here", call `location_current`.
- Read the user's location only when the question needs it, and don't pass it on to other services.
- Check that a result is in the town the user means before you give directions to it.
- `maps_eta` and `maps_directions` give estimates. Say when you calculated them if the user plans around them.
