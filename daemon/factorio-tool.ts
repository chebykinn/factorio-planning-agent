// CLI for Factorio world tools — the agent's interface to the game.
//
//   ./factorio-tool <tool> '<json-args>'   args as a JSON literal
//   ./factorio-tool <tool> -               args from stdin (pipe generated layouts)
//   ./factorio-tool <tool>                 no args ({})
//   ./factorio-tool --help
//
// Prints the tool's JSON result to stdout (exit 0), errors to stderr (exit 1).
// Connects to the local dev server over RCON (RCON_HOST/RCON_PORT/RCON_PASS).

import { Rcon, luaString } from "./rcon.ts";

const HOST = process.env.RCON_HOST ?? "127.0.0.1";
const PORT = Number(process.env.RCON_PORT ?? 27015);
const PASS = process.env.RCON_PASS ?? "caludeagent";

const HELP = `factorio-tool — query and modify the running Factorio world (JSON in, JSON out)

usage: ./factorio-tool <tool> ['<json-args>' | -]        ('-' reads args from stdin)

tools:
  get_player      {}                                    player name, position, surface, force
  scan_area       {x,y,radius,types?,limit?,            entities near a position (radius<=128,
                   include_contents?}                   limit default 200 max 1000; result sets
                                                        truncated:true + hint when cut). types
                                                        filters, "!" excludes: ["!resource","!tree"]
                                                        kills the noise on ore patches.
                                                        include_contents:true adds live state:
                                                        "status" (working/no_ingredients/no_power/
                                                        output_full/...), belts "contents"+"lanes"
                                                        ([1]=left,[2]=right of travel) + "from"/"to"
                                                        topology, chests "contents", machines
                                                        "input"/"output"/"recipe", inserters
                                                        "holding" + "pickup"/"drop" positions
  find_entities   {name?,type?,limit?}                  locate entities ANYWHERE on the map by
                                                        name/type (no scanning sweeps), e.g.
                                                        {"name":"electric-mining-drill"}
  get_power       {x,y,radius}                          power health: pole/network counts and
                                                        entities that are unpowered or starved
  get_rates       {entities?:[names],                   throughput numbers: crafting/mining
                   recipes?:[names],                    speed, belt items/s (total + per lane),
                   pairs?:[{machine,recipe}]}           inserter swings/s + hand size, power kW;
                                                        recipe craft_time/ingredients/products;
                                                        pairs give crafts_per_second and exact
                                                        inputs/outputs_per_second for a machine
                                                        running a recipe — use for ratio math
  get_occupancy   {x,y,w,h}                             tile grid (max 100x100): rows of chars,
                                                        one per tile — "." free, "~" water, "#"
                                                        building, "b" belt, "i" inserter, "p"
                                                        pole, "g" ghost, "T" tree, "R" rock.
                                                        THE way to find free space for layouts
  trace_entity    {x,y}                                 a machine/chest/drill's material links:
                                                        which inserters feed it and from where,
                                                        which take from it and to where, drill
                                                        drop target, fluid connections, plus
                                                        its status/recipe/inventories
  trace_belt      {x,y}                                 walk the belt line through this tile:
                                                        ordered path, per-lane contents, and
                                                        what feeds it / what it feeds (empty
                                                        downstream = dead end)
  mark_deconstruction {x,y,radius,names?|types?,        mark real entities for removal (bots or
                   cancel?}                             the player execute; items preserved);
                                                        filter required; cancel:true unmarks
  mark_upgrade    {x,y,radius,map:{"from":"to"},       mark real entities for in-place upgrade/
                   direction?,cancel?}                  replacement (upgrade planner: bots or the
                                                        player execute). Same footprint + research
                                                        required. Same-name map + direction =
                                                        a ROTATION mark, e.g. map {"inserter":
                                                        "inserter"}, direction "east".
                                                        cancel:true unmarks
  annotate        {notes:[{x,y,text?,radius?,scale?,    point at things in the world: highlight
                   map_pin?,ttl_sec?}]}                 ring + floating label (default 5 min;
                                                        scale 0.5-3 sets label size, default 0.9;
                                                        ring radius default 0.8),
                                                        optional map pin. USE THIS whenever the
                                                        player must do something by hand —
                                                        never hand them bare coordinates
  clear_annotations {}                                  remove all agent highlights and pins
  find_resources  {x,y,radius}                          resource patches: tiles, amount, bounding
                                                        box AND density (0-1) — a low density
                                                        means the box is sparse, map before siting
  place_ghosts    {ghosts:[{name,x,y,direction?,        place ghost build plans (max 1000/call);
                           recipe?,type?,                fails per-ghost on collision, bad
                           allow_overlap?}],             direction or unresearched tech (see
                   dry_run?, allow_overlap?}             .failed[].reason). dry_run:true validates
                                                        without placing (cannot catch overlaps
                                                        between ghosts of the same batch). Every
                                                        mining drill reports drills:[{x,y,
                                                        ore_tiles}] — under ~4 is a bad site.
                                                        recipe presets crafting machines; type is
                                                        for underground belts: "input"|"output";
                                                        allow_overlap skips the collision check
                                                        for deliberate rebuild plans.
                                                        direction: belts=travel, inserters=
                                                        PICKUP side (drop is opposite),
                                                        drills=output side
  remove_ghosts   {x,y,radius}                          remove own-force ghosts (radius<=256)
  get_recipes     {names:["iron-gear-wheel",...]}       ingredients, products, energy,
                                                        enabled (= researched)

examples:
  ./factorio-tool get_player
  ./factorio-tool scan_area '{"x":0,"y":0,"radius":40,"types":["entity-ghost"]}'
  ./factorio-tool scan_area '{"x":0,"y":0,"radius":60}' | jq '[.entities[].name] | group_by(.) | map({(.[0]): length}) | add'
  node -e 'const g=[];for(let i=0;i<20;i++)g.push({name:"transport-belt",x:10.5+i,y:5.5,direction:"east"});console.log(JSON.stringify({ghosts:g}))' | ./factorio-tool place_ghosts -
`;

const tool = process.argv[2];
if (!tool || tool === "--help" || tool === "-h") {
  console.log(HELP);
  process.exit(tool ? 0 : 1);
}

let rawArgs = process.argv[3] ?? "{}";
if (rawArgs === "-") rawArgs = await new Response(Bun.stdin.stream()).text();

let args: unknown;
try {
  args = JSON.parse(rawArgs);
} catch (err) {
  console.error(`invalid JSON args: ${err}`);
  process.exit(1);
}

const rcon = new Rcon();
try {
  await rcon.connect(HOST, PORT, PASS);
} catch (err) {
  console.error(`cannot reach the game server over RCON at ${HOST}:${PORT}: ${err}`);
  process.exit(1);
}

const json = JSON.stringify({ name: tool, args });
const res = await rcon.exec(`/silent-command remote.call("claude-agent","tool",${luaString(json)})`);
rcon.close();

const out = res.trim();
if (!out) {
  console.error("empty response from game");
  process.exit(1);
}
console.log(out);
try {
  const parsed = JSON.parse(out) as { error?: string };
  if (parsed.error) process.exit(1);
} catch {
  /* non-JSON output — leave exit code 0, stdout has the payload */
}
