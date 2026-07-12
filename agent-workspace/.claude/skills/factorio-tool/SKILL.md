---
name: factorio-tool
description: Interact with the running Factorio world — scan entities and resources, place or remove ghost build plans, look up recipes and research state — via the ./factorio-tool CLI. Use for any request about inspecting the map or planning/placing builds.
---

# factorio-tool

`./factorio-tool <tool> ['<json-args>' | -]` (in your working directory). JSON result on stdout; `-` reads args from stdin. Exit 1 + `.error` on failure.

## Tools

| tool | args | returns |
|---|---|---|
| `get_player` | `{}` | name, position, surface, force |
| `scan_area` | `{x,y,radius,types?,limit?,include_contents?}` | entities near position; radius ≤ 128, limit default 200 / max 1000 — the result sets `truncated:true` + `hint` when cut, and ore tiles count as entities, so exclude noise with `"!"` prefixes: `["!resource","!tree"]`. With `include_contents:true`, entities report what they carry: belts get `contents` + `lanes` (`lanes[1]`=left, `lanes[2]`=right relative to travel), chests `contents`, crafting machines `input`/`output`/`recipe`, inserters `holding` — use lanes to see exactly which side coal vs ore rides on |
| `find_entities` | `{name?,type?,limit?}` | locate entities anywhere on the map by name/type — use this FIRST to find builds (drills, furnaces) instead of sweeping with scans |
| `get_rates` | `{entities?:[...],recipes?:[...],pairs?:[{machine,recipe}]}` | throughput numbers instead of memorized constants: entity speeds (belt items/s per lane, inserter swings/s with current hand-size research, drill mining_speed, power kW), recipe craft times, and — most useful — `pairs` returns `crafts_per_second` + exact `inputs_per_second`/`outputs_per_second` for a machine running a recipe. Ratio questions ("how many gear assemblers per belt lane?") are one call + one division |
| `get_occupancy` | `{x,y,w,h}` | tile grid (≤100×100) as strings — `.` free, `~` water, `#` building, `b` belt, `i` inserter, `p` pole, `g` ghost, `T` tree, `R` rock, and `d` = RESERVED: an inserter's pickup/drop tile or a drill's output tile (ghosts included). `d` tiles look empty but building on one blocks the machine that uses it — treat them as occupied when routing belts or tapping a bus. Resources not shown (they don't block). Use this FIRST when designing a layout |
| `trace_entity` | `{x,y}` | one machine/chest/drill's material graph: `inputs` (inserters dropping in, each with its source), `outputs` (inserters taking out, each with its destination), `drops_to` for drills, `fluid_connections`, plus status/recipe/inventories — "what feeds this and what does it feed" in one call |
| `trace_belt` | `{x,y}` | walks the whole belt line through that tile: ordered `path` (with `ug`/`splitter` markers), aggregated `lane_contents`, and `upstream`/`downstream` connections — empty `downstream` means a dead-ending line. One call replaces a dozen scans when reading a bus |
| `get_power` | `{x,y,radius}` | pole/network counts plus entities that are `not connected` or `connected but no energy` — check after moving poles |
| `mark_deconstruction` | `{x,y,radius,names?\|types?,cancel?}` | mark real entities for removal (requires names/types filter); bots or the player execute, items are preserved; `cancel:true` unmarks. WARNING: a marked entity STOPS WORKING immediately — a marked drill/inserter/assembler is offline until removed or unmarked |
| `mark_upgrade` | `{x,y,radius,map:{"from":"to"},direction?,cancel?}` | mark real entities for in-place upgrade (bots/player execute): belt tiers, machine tiers — and ROTATION: same-name map + `direction` marks re-facing, e.g. `map {"electric-mining-drill":"electric-mining-drill"}, direction "east"` |
| `annotate` | `{notes:[{x,y,text?,radius?,w?,h?,scale?,map_pin?,ttl_sec?}]}` | highlight ring + floating label at world positions; give a note `w`/`h` to draw a boundary BOX instead (x,y = left-top corner) — use boxes to show the player where you plan to build before placing (default TTL 5 min); `scale` 0.5–3 sets label size (default 0.9; ring `radius` default 0.8 — bump both only for far-away/zoomed-out pointing); `map_pin:true` also pins the map |
| `clear_annotations` | `{}` | remove every agent highlight and map pin |
| `find_resources` | `{x,y,radius}` | per-resource summary: tiles, total amount, bounding box and `density` (0–1); low density = sparse box, so map the patch with `scan_area types:["resource"]` before siting drills |
| `place_ghosts` | `{ghosts:[{name,x,y,direction?,recipe?,type?,allow_overlap?}],dry_run?,allow_overlap?}` | `.placed` count + `.failed[]` with per-ghost reasons; max 1000/call; `recipe` presets a crafting machine's recipe (must be researched and valid for that machine); `type` is for underground belts: `"input"` / `"output"`; `allow_overlap` skips the collision check; `dry_run:true` validates the whole batch without placing (won't catch intra-batch overlaps); every mining drill reports `drills:[{x,y,ore_tiles}]` — treat under ~4 ore tiles as a mis-sited drill and move it |
| `remove_ghosts` | `{x,y,radius}` | removes own-force ghosts only; radius ≤ 256 |
| `get_recipes` | `{names:[...]}` | ingredients, products, energy, category, `enabled` (= researched) |

`scan_area` entities include `ghost_name` for ghosts and `amount` for resources.

## Plan incrementally — never in one giant turn

Split builds into phases and send a short chat message after each: (1) rates via `get_rates`, (2) space via `get_occupancy` + an `annotate` boundary box, (3) dependencies via `trace_entity`/`trace_belt`, (4) placement in batches of ≤40 ghosts (dry_run → place → verify), (5) connections last. One phase per response. Long silent mega-turns are slower in wall-clock time than five short turns, get killed by the stall watchdog, and leave the player staring at "thinking…" — interim text is how you stay fast and visible.

## Fog of war

All tools see only what the players have explored (charted). `scan_area` reports `hidden_in_unexplored` when part of the area is dark; `find_entities`/`find_resources` silently omit unexplored matches, and `place_ghosts`/`annotate` fail there with "unexplored". If you need to know what's beyond the frontier, say so — the player has to scout or build radar; you cannot peek.

## You cannot edit existing entities — mark and point instead

You can only ADD ghosts and MARKS. When a plan changes existing builds, express every step as a mark:
1. `mark_upgrade` for tier swaps AND rotations (same-name map + `direction`) — bots or the player execute them in place.
2. `mark_deconstruction` for removals (never leave removals as prose) — but mark LAST and only when the removal should happen NOW: marking disables the entity immediately, so pre-marking a working machine mid-plan silently halts production. Build the replacement first, then mark the old one; if the plan is waiting on the player, annotate the removal instead of pre-marking it.
3. Place ghosts for new/replacement entities (`allow_overlap:true` over entities you marked for deconstruction).
4. `annotate` anything that still needs the player's hands, with a numbered label at the exact entity — e.g. `{"x":-28.5,"y":-52.5,"text":"1) mine this","map_pin":true}` — and keep the chat list numbered to match. Players don't know coordinates; rings and pins are how they find things.

## Direction semantics (verified in-game)

`direction`: `north` (up, −y), `east` (+x), `south`, `west`, diagonals, or 0–15. Invalid values fail the ghost. What "direction" means per entity:

- **Belts / splitters**: travel direction.
- **Underground belts**: direction = flow direction for BOTH ends; `type: "input"` where the belt goes down, `type: "output"` where it surfaces.
- **Inserters**: direction = the **pickup** side; the drop is on the opposite side. An inserter at (x, y) with direction `north` takes from (x, y−1) and drops to (x, y+1). Rule of thumb: point the direction at the SOURCE, and the item lands on the far side. Example: chest at (10.5, 9.5), belt at (10.5, 11.5) → inserter at (10.5, 10.5) with direction `north` moves chest→belt.
- **Mining drills**: direction = output side (where ore is dropped).
- **Lateral connections**: before side-loading, tapping, or running a belt NEXT to machines, check `get_occupancy` for `d` marks — the tiles beside drills/inserters are often reserved as their drop targets even though they scan as free. Placing anything there jams the existing line.
- **Pipe-to-ground**: direction = the side with the above-ground pipe connection.

Sanity-check inserter/drill orientation after placing: scan the ghosts and confirm `direction` values match the intended flow (0=N, 4=E, 8=S, 12=W).

## Keep large outputs out of context

Scans on a built-up base are big. Aggregate or slice with jq; don't dump raw results:

```sh
# what's here, by count
./factorio-tool scan_area '{"x":0,"y":0,"radius":60}' | jq '[.entities[].name] | group_by(.) | map({(.[0]): length}) | add'
# just the positions you need
./factorio-tool scan_area '{"x":0,"y":0,"radius":40,"types":["entity-ghost"]}' | jq '[.entities[] | {n:.ghost_name,x,y}]'
# repeated inspection: fetch once, query the file
./factorio-tool scan_area '{"x":0,"y":0,"radius":100,"limit":500}' > /tmp/scan.json
jq '[.entities[] | select(.type=="resource")] | length' /tmp/scan.json
```

## Generate layouts, don't hand-write them

For more than ~10 ghosts, compute the layout with a script and pipe it in:

```sh
node -e '
const g = [];
for (let i = 0; i < 12; i++) {
  g.push({ name: "stone-furnace", x: 10 + i * 3, y: 20 });          // 2x2 → integer coords
  g.push({ name: "inserter", x: 10.5 + i * 3, y: 22.5, direction: "north" }); // 1x1 → .5 coords
}
g.push({ name: "assembling-machine-1", x: 10.5, y: 26.5, recipe: "iron-gear-wheel" }); // preset recipe
console.log(JSON.stringify({ ghosts: g }));
' | ./factorio-tool place_ghosts -
```

## Placement rules (enforced by the game)

- Coordinates are entity CENTERS: odd footprints (1x1, 3x3) end in `.5`; even footprints (2x2) are integers. x grows east, y grows south.
- `place_ghosts` fails per-ghost on collision (entities, other ghosts, water, cliffs) and on unresearched entities. Read `.failed[].reason`, fix the plan, retry the fixes — never ignore failures.
- Overlapping existing builds is opt-in, never the default: ALWAYS scan the area first, and only pass `allow_overlap: true` (per call or per ghost) when the plan is deliberately drawn over existing structures (rebuild/upgrade). Say so to the player when you do.
- Check research first when in doubt: `./factorio-tool get_recipes '{"names":["electric-furnace"]}' | jq '.recipes[0].enabled'`.
- Verify after placing: scan the area for `entity-ghost` and confirm counts match the plan.
