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
| `mark_deconstruction` | `{x,y,radius,names?\|types?,cancel?}` | mark NATURAL CLUTTER (trees, rocks, dropped items) for removal — factory entities are refused by the tool: marking disables them instantly and ripping out live machinery is the player's decision, never yours. For factory removals: annotate the entity and say why in chat. For swaps: `mark_upgrade`. `cancel:true` unmarks anything (always safe) |
| `mark_upgrade` | `{x,y,radius,map:{"from":"to"},cancel?}` | mark real entities for in-place TIER upgrade (belt tiers, machine tiers); bots or the player execute. It CANNOT rotate — same-name+direction marks execute as no-ops. Rotating a real entity is a player action: annotate it with the target facing. Rotating a ghost: change `direction` in the layout file and re-apply |
| `annotate` | `-f state/annotations/<name>.json` or inline `{notes:[...]}` | PREFER FILES: keep `state/annotations/<construction>.json` (`{notes:[{x,y,text?,radius?,w?,h?,scale?,map_pin?,ttl_sec?}]}`) and apply with `-f` — the file declaratively OWNS its marker group: re-applying replaces the group, so add/remove/move = edit file + re-apply, and an empty `notes` clears it. Inline annotate is additive, for quick one-off pointers, scoped to your chat. Notes placed ON an entity ATTACH to it by default — the ring and label vanish automatically when that entity is mined/replaced, so done-markers clean themselves (`attach:false` for a pure position note). Boundary boxes (`w`/`h`, x,y = left-top) and MAP PINS stay positional — pins persist until the group is cleared. Labels auto-stack; `scale` 0.5–3 (default 0.9) |
| `list_annotations` | `{}` | audit of live marker groups (owner → objects/pins). Rings/labels expire by TTL but MAP PINS NEVER DO — when a construction is done, clean its group |
| `clear_annotations` | `{owner?\|all?}` | no args = your chat's markers; `{"owner":"<group>"}` = a file-group by name (same as applying its file with empty notes); `{"all":true}` only when the player explicitly asks |

Annotation hygiene: files in `state/annotations/` are the declarative state; world markers are a projection. When you finish a construction or its manual steps are done, apply the annotation file with empty `notes` (or `clear_annotations {owner}`) so stale pins don't litter the map — run `list_annotations` periodically to audit.
| `find_resources` | `{x?,y?,radius?}` | without `x/y`: MAP-WIDE overview of every charted resource patch — name, center, tiles, amount, bounds, largest first. This is how you discover distant fields the player can see on their map. With `x/y/radius`: local summary incl. `density` (0–1; low = sparse box, map with `scan_area types:["resource"]` before siting drills) |
| `place_ghosts` | `{ghosts:[{name,x,y,direction?,recipe?,type?,allow_overlap?}],dry_run?,allow_overlap?}` | `.placed` count + `.failed[]` with per-ghost reasons; max 1000/call; `recipe` presets a crafting machine's recipe (must be researched and valid for that machine); `type` is for underground belts: `"input"` / `"output"`; `allow_overlap` skips the collision check; `dry_run:true` validates the whole batch without placing (won't catch intra-batch overlaps); every mining drill reports `drills:[{x,y,ore_tiles}]` — treat under ~4 ore tiles as a mis-sited drill and move it |
| `remove_ghosts` | `-f <layout file>` or `{x,y,radius,names?\|types?}` | UNDEPLOY: `-f` with the same file you placed removes exactly that construction's ghosts (reports `not_found` for already-gone ones). Area mode requires `names`/`types` ghost filters — unfiltered radius wipes are disabled because they destroy other plans |
| `get_recipes` | `{names:[...]}` | ingredients, products, energy, category, `enabled` (= researched) |

`scan_area` entities include `ghost_name` for ghosts and `amount` for resources.

## The world syncs itself into your files — read them, trust them, organize them

Every in-game change (builds, removals, rotations — by the player, bots, or other chats) is automatically filed within seconds:
- If the changed entity matches an entry in ANY state file, THAT file is updated in place: a removal drops the entry (+ `sync_log`), a rotation updates `direction`, and a BUILD stamps the entry `built: true` and refreshes the file-level `progress` counter ("17/24 built") — read progress from the file, never by re-applying.
- Unclaimed changes accumulate in `state/world/region_X_Y.json` mirrors (64-tile regions). Adopt them: move entries into your construction files, rename, reorganize — the sync follows entries wherever they live.
Consequences: you rarely need to re-scan to refresh a file (scan for NEW detail, not for drift); check your file's `sync_log` at turn start to see what changed under you; files can change between your reads — re-read before large edits, and if two chats keep colliding on one file, split it into modules or ask the player to untangle ownership.

## Persistent state files — don't reconstruct the factory every turn

Your working directory persists across turns and sessions. Keep `state/<construction>.json` (or `.md`) for everything you build: entity list with names/coordinates/directions, the throughput math, design decisions, TODOs. The layout JSON you pipe into `place_ghosts` is exactly this record — save it instead of discarding it.

- Start-of-turn ritual for existing work: `cat` your state file, run ONE `scan_area` over its bounding box, diff (jq) against the file — only the differences need thought. Update the file when you or the player change things.
- `state/` is shared across all chats — `ls state/` before allocating space; other agents' constructions live there too.
- Files in the workspace and /tmp need no permissions; grep/jq them freely.

## Plan incrementally — never in one giant turn

Split builds into phases and send a short chat message after each: (1) rates via `get_rates`, (2) space via `get_occupancy` + an `annotate` boundary box, (3) dependencies via `trace_entity`/`trace_belt`, (4) placement in batches of ≤40 ghosts (dry_run → place → verify), (5) connections last. One phase per response. Long silent mega-turns are slower in wall-clock time than five short turns, get killed by the stall watchdog, and leave the player staring at "thinking…" — interim text is how you stay fast and visible.

## Fog of war

All tools see only what the players have explored (charted). `scan_area` reports `hidden_in_unexplored` when part of the area is dark; `find_entities`/`find_resources` silently omit unexplored matches, and `place_ghosts`/`annotate` fail there with "unexplored". If you need to know what's beyond the frontier, say so — the player has to scout or build radar; you cannot peek.

## You cannot edit existing entities — mark and point instead

You can only ADD ghosts and MARKS. When a plan changes existing builds, express every step as a mark:
1. `mark_upgrade` for tier swaps AND rotations (same-name map + `direction`) — bots or the player execute them in place.
2. `mark_deconstruction` only clears natural obstacles (trees/rocks) from your build site. Factory-entity removal is ALWAYS the player's move: annotate the entity with a numbered label, explain in chat, and let them mine it. In-place replacements go through `mark_upgrade`.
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

## Keep large outputs out of context — extract to files

Scans on a built-up base are big. EXTRACT them instead of reading them: `-o` writes the full result to a file and prints only a one-line summary (size + top-level shape):

```sh
./factorio-tool scan_area '{"x":-40,"y":-60,"radius":80,"limit":1000}' -o state/scans/base-west.json
# -> wrote state/scans/base-west.json (41.2 KB) total=812 returned=812 entities=[812]
jq '[.entities[]|select(.type=="furnace")]|length' state/scans/base-west.json
```

Persistent extracts live in state/scans/ (re-diff them next turn); throwaways go to /tmp. Aggregate or slice with jq; never dump raw results into the conversation:

```sh
# what's here, by count
./factorio-tool scan_area '{"x":0,"y":0,"radius":60}' | jq '[.entities[].name] | group_by(.) | map({(.[0]): length}) | add'
# just the positions you need
./factorio-tool scan_area '{"x":0,"y":0,"radius":40,"types":["entity-ghost"]}' | jq '[.entities[] | {n:.ghost_name,x,y}]'
# repeated inspection: fetch once, query the file
./factorio-tool scan_area '{"x":0,"y":0,"radius":100,"limit":500}' > /tmp/scan.json
jq '[.entities[] | select(.type=="resource")] | length' /tmp/scan.json
```

## Layouts are FILES FIRST

Never place a layout from an inline argument or a throwaway pipe. The flow is:
1. Generate the layout INTO its state file: `node gen.js > state/<construction>.json` — the file is `{"purpose": "...", "as_of_tick": <tick from the scan you planned against>, "rates": {...}, "ghosts": [...]}` (extra keys are ignored). Every tool result includes the current `tick` — copy it into `as_of_tick` when you generate. If ANYTHING changes in a target area after that tick — real builds, removals, or ghosts placed by the player or another chat — `place_ghosts` refuses the whole batch with a STALE LAYOUT error: re-scan and regenerate, someone touched your area. When placing one pre-planned layout in multiple batches, chain the tick: each successful place result returns the current `tick` — use it as `as_of_tick` for the next batch (your own ghosts would otherwise trip the gate).
2. Validate: `./factorio-tool place_ghosts -f state/<construction>.json --dry`
3. Place: `./factorio-tool place_ghosts -f state/<construction>.json`
4. The file stays behind as the permanent record — update it whenever the build changes.

For more than ~10 ghosts, compute the layout with a script:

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

## Belt lanes are part of the plan — declare them, the verifier checks them

Belt entries in construction files take a lane intent: `"lanes": {"left": "iron-ore", "right": "coal"}` (left/right relative to travel). Physics, verified in-game: a SIDE-LOAD fills the lane on the side it enters from (west entry into a north belt -> left lane); an INSERTER drops on the FAR lane (opposite its own side). Every auto-apply/lint runs the lane analyzer and reports in `verify.lane_warnings`:
- LANE CONTENTION: two sources feeding one lane of the same belt run — downstream merges get blocked by upstream flow (the mistake you keep making).
- LANE INTENT MISMATCH: a junction fills a lane whose declared item differs from what the source carries.
- LANE OCCUPIED UPSTREAM: the live world already flows items on the lane your junction fills.
Plan lanes explicitly BEFORE routing: decide which lane carries what, declare it on the entries, and treat any lane warning as a design error to fix in the file.

## Fluids — observe, don't guess

- Every scanned entity with a fluidbox reports `fluids` (actual contents) and `fluid_segment` — equal segment ids = one connected network; a pipe run that changes segment id mid-way is BROKEN there. `include_contents:true` on a pipe run shows exactly where fluid stops flowing.
- `trace_entity` on any machine returns `fluid_ports`: per port the fluid (from contents or the recipe's filter — this is how you know which port is water), `flow` (input/output), the exact tiles it connects at, and its segment. NEVER assume port roles from typical layouts.
- Long pipe runs decay flow: past ~50 tiles add pumps. Diagnose starvation from contents along the run, not topology.

## Rails (2.0 geometry — use lib/rails.js, don't guess)

`lib/rails.js` in your workspace contains the engine-derived rail connection graph and an A* router:
```js
const { route } = require("./lib/rails.js");
const ghosts = route({piece:"straight-rail",dir:0,x:601,y:601}, {piece:"straight-rail",dir:4,x:625,y:577});
```
`route` returns a fully connected ghost chain (every link verified against the engine's own connectivity) or null — write it into a state file and place it. Rails snap to a 2-tile grid: place the FIRST piece alone, scan back its snapped center, and route from there. Never hand-compose curved-rail-a/b chains.

STATIONS — always verify with `check_train_stop {x,y,stock}` after planning: it projects where each car of the parked train will stand (loco front aligns with the stop; 7-tile pitch) and reports per slot whether the track actually fits the train (`rails_ok`), which inserters can load/unload that wagon (planned ghosts included), and whether pumps are `connected` — a pump even one tile off the rail does NOT connect to fluid wagons. Zero inserters/pumps on a slot you meant to service = a nonsensical stop; fix the file before applying. Stop ghosts accept `"station":"Name"` (REQUIRED whenever a schedule references the stop — otherwise the stop gets a random name) and `"trains_limit":N`.

TRAINS: a locomotive ghost can carry its schedule — add to the ghost entry:
```json
{"name":"locomotive","x":601,"y":590,"direction":0,
 "schedule":[{"station":"Iron Pickup","wait":"full"},{"station":"Smelter Drop","wait":"empty"}]}
```
`wait`: `"full"`, `"empty"`, `"inactivity"`, `{"seconds":N}`, or omitted (30s). The schedule applies when the ghost is BUILT; the train flips to automatic unless the ghost sets `"automatic":false`. Caveats: the train only moves once fueled (plan a fuel inserter+chest, or tell the player); wagons are separate ghosts that auto-couple when built adjacent on the same rail; station names must match train stops that exist by then — place stop ghosts in the same file.

Rail SIGNALS are fully validated by the engine — placement fails unless the spot AND facing are right. Rules: signals sit on `.5` coordinates directly beside the track, on the RIGHT side of travel, with `direction` = the travel direction they govern (N-S line at x=601: west side x=599.5 dir 0 for northbound, east side x=602.5 dir 8 for southbound). When unsure, probe candidates with a dry-run file — the failures tell you which spots are wrong.

## Placement rules (enforced by the game)

- Coordinates are entity CENTERS: odd footprints (1x1, 3x3) end in `.5`; even footprints (2x2) are integers. x grows east, y grows south.
- `place_ghosts` fails per-ghost on collision (entities, other ghosts, water, cliffs) and on unresearched entities. Read `.failed[].reason`, fix the plan, retry the fixes — never ignore failures.
- Overlapping existing builds is opt-in, never the default: ALWAYS scan the area first, and only pass `allow_overlap: true` (per call or per ghost) when the plan is deliberately drawn over existing structures (rebuild/upgrade). Say so to the player when you do.
- Check research first when in doubt: `./factorio-tool get_recipes '{"names":["electric-furnace"]}' | jq '.recipes[0].enabled'`.
- Verify after placing: scan the area for `entity-ghost` and confirm counts match the plan.
