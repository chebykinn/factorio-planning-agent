// CLI for Factorio world tools — the agent's interface to the game.
//
//   ./factorio-tool <tool> '<json-args>'   args as a JSON literal
//   ./factorio-tool <tool> -f <file> [--dry]  args from a (state) file — the
//                                           canonical way to place layouts
//   ./factorio-tool <tool> -               args from stdin
//   ./factorio-tool <tool>                 no args ({})
//   ./factorio-tool --help
//
// Prints the tool's JSON result to stdout (exit 0), errors to stderr (exit 1).
// Connects to the local dev server over RCON (RCON_HOST/RCON_PORT/RCON_PASS).

import { readFileSync, writeFileSync } from "node:fs";
import { analyzeLanes } from "./lanes.ts";
import { Rcon, luaString } from "./rcon.ts";

const HOST = process.env.RCON_HOST ?? "127.0.0.1";
const PORT = Number(process.env.RCON_PORT ?? 27015);
const PASS = process.env.RCON_PASS ?? "caludeagent";

const HELP = `factorio-tool — query and modify the running Factorio world (JSON in, JSON out)

usage: ./factorio-tool <tool> ['<json-args>' | -f <file> [--dry] | -] [-o <file>]
       -f reads args from a JSON file (extra keys are ignored, so a state/
       file with metadata + a "ghosts" array is directly placeable);
       --dry with -f forces dry_run:true; '-' reads args from stdin.
       -o writes the FULL result to a file (relative or /tmp) and prints only
       a one-line summary — use it to extract big scans into state/ without
       flooding your context

tools:
  lint [file]                                           validate state files WITHOUT applying:
                                                        JSON, schema, and a full game dry-run
                                                        for construction files (collisions,
                                                        research, staleness, would_remove).
                                                        No arg = lint all of state/.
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
  trace_entity    {x,y}                                 a machine/chest/drill's material links
                                                        AND its fluid_ports: per port the fluid
                                                        (from contents or recipe filter), flow
                                                        ("input"/"output"), exact connection
                                                        tiles, and fluid segment id.
                                                        which inserters feed it and from where,
                                                        which take from it and to where, drill
                                                        drop target, fluid connections, plus
                                                        its status/recipe/inventories
  trace_belt      {x,y}                                 walk the belt line through this tile:
                                                        ordered path, per-lane contents, and
                                                        what feeds it / what it feeds (empty
                                                        downstream = dead end)
  mark_deconstruction {x,y,radius,names?|types?,        mark NATURAL CLUTTER for removal: trees,
                   cancel?}                             rocks, dropped items ONLY — factory
                                                        entities are refused (marking disables
                                                        them; their removal is the player's
                                                        call — annotate instead, or mark_upgrade
                                                        for swaps). cancel:true unmarks anything
  check_train_stop {x,y,stock?}                         will a train actually work at this stop
                                                        (or stop ghost)? Projects the parked
                                                        train (stock = total cars, default 4)
                                                        and reports per slot: rails_ok (does the
                                                        track fit the train), load/unload
                                                        inserters that can reach the wagon, and
                                                        pumps with connected=false + problem when
                                                        not flush against the track. RUN THIS
                                                        after planning any station
  mark_upgrade    {x,y,radius,map:{"from":"to"},       mark real entities for in-place TIER
                   cancel?}                             upgrade (bots/player execute). Same
                                                        footprint + research required. CANNOT
                                                        rotate — to rotate real entities,
                                                        annotate them for the player; ghosts:
                                                        edit direction in the file + re-apply.
                                                        cancel:true unmarks
  annotate        -f state/annotations/<name>.json      FILE-BASED (preferred): the file is the
                                                        declarative source of its marker group —
                                                        applying it REPLACES the group (edit the
                                                        file + re-apply to add/remove/move
                                                        markers; empty notes array = clear).
                                                        Group name = file basename.
  annotate        {notes:[{x,y,text?,radius?,scale?,    inline (additive, scoped to your chat):
                   map_pin?,ttl_sec?}]}                 ring + floating label (default 5 min;
                                                        scale 0.5-3 sets label size, default 0.9;
                                                        ring radius default 0.8),
                                                        optional map pin. USE THIS whenever the
                                                        player must do something by hand —
                                                        never hand them bare coordinates
  list_annotations {}                                   audit live marker groups: owner ->
                                                        {objects, pins}. Rings/labels expire by
                                                        ttl; PINS NEVER EXPIRE — clean finished
                                                        groups explicitly
  clear_annotations {owner?|all?}                       remove YOUR chat's highlights and pins
                                                        (scoped automatically); {"all":true}
                                                        wipes every chat's — only when the
                                                        player asks for it
  find_resources  {x?,y?,radius?}                       WITHOUT x/y: map-wide overview of every
                                                        charted resource patch (center, tiles,
                                                        amount, bounds; largest first) — use to
                                                        discover distant fields. WITH x/y/radius:
                                                        local detail incl. density (0-1; low =
                                                        sparse box, map before siting drills)
  place_ghosts    -f state/<construction>.json          FILE REQUIRED and DECLARATIVE: applying
                   [--dry]                              converges world ghosts to the file —
                                                        deleted entries are REMOVED (listed in
                                                        result; --dry shows would_remove first;
                                                        empty ghosts = undeploy). File =
                                                        {"as_of_tick":N, metadata..., "ghosts":
                                                        [{name,x,y,direction?,               (max 1000/call);
                           recipe?,type?,                fails per-ghost on collision, bad
                           allow_overlap?}],             direction or unresearched tech (see
                   dry_run?, allow_overlap?}             .failed[].reason). dry_run:true validates
                                                        without placing (cannot catch overlaps
                                                        between ghosts of the same batch). Every
                                                        mining drill reports drills:[{x,y,
                                                        ore_tiles}] — under ~4 is a bad site.
                                                        locomotives accept "schedule":[{station,
                                                        wait?}] — applied to the train when the
                                                        ghost is built (see skill for wait forms);
                                                        recipe presets crafting machines; type is
                                                        for underground belts: "input"|"output";
                                                        allow_overlap skips the collision check
                                                        for deliberate rebuild plans.
                                                        direction: belts=travel, inserters=
                                                        PICKUP side (drop is opposite),
                                                        drills=output side
  remove_ghosts   -f <layout file>  OR                  UNDEPLOY: with -f (or ghosts:[...]) it
                  {x,y,radius,names?|types?}            removes exactly the listed ghosts — the
                                                        inverse of place_ghosts, same file.
                                                        Area mode REQUIRES names/types (ghost
                                                        prototypes); unfiltered wipes are
                                                        disabled (they ate unrelated plans)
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

// lint: validate state files WITHOUT applying — JSON, schema, and a full
// game-side dry-run for construction files. No args = lint everything.
if (tool === "lint") {
  const { readdirSync, statSync } = await import("node:fs");
  const targets: string[] = [];
  if (process.argv[3]) {
    targets.push(process.argv[3]);
  } else {
    const walk = (dir: string) => {
      for (const f of readdirSync(dir)) {
        const p = dir + "/" + f;
        if (statSync(p).isDirectory()) {
          if (f !== "scans" && f !== "world" && !f.startsWith("_")) walk(p);
        } else if (f.endsWith(".json")) targets.push(p);
      }
    };
    try { walk("state"); } catch { /* no state dir */ }
  }
  let failures = 0;
  const rc = new Rcon();
  let gameOk = true;
  try { await rc.connect(HOST, PORT, PASS); } catch { gameOk = false; }
  for (const t of targets) {
    let data: any;
    try {
      data = JSON.parse(readFileSync(t, "utf8"));
    } catch (err) {
      console.log(`FAIL ${t}: invalid JSON — ${String(err).slice(0, 100)}`);
      failures++;
      continue;
    }
    if (Array.isArray(data.ghosts)) {
      const shapeErrs = data.ghosts
        .map((g: any, i: number) => (!g || typeof g.name !== "string" || typeof g.x !== "number" || typeof g.y !== "number") ? i : -1)
        .filter((i: number) => i >= 0);
      if (shapeErrs.length) {
        console.log(`FAIL ${t}: entries missing name/x/y at indices [${shapeErrs.join(",")}]`);
        failures++;
        continue;
      }
      if (gameOk) {
        const args = { ...data, dry_run: true, construction: undefined, verify: undefined };
        const res = await rc.exec(`/silent-command remote.call("planning-agent","tool",${luaString(JSON.stringify({ name: "place_ghosts", args }))})`);
        let parsed: any = null;
        try { parsed = JSON.parse(res.trim()); } catch { /* ignore */ }
        if (parsed?.error) {
          console.log(`FAIL ${t}: ${parsed.error.slice(0, 160)}`);
          failures++;
        } else if (Array.isArray(parsed?.failed) && parsed.failed.length) {
          console.log(`FAIL ${t}: ${parsed.failed.length} entries would fail — first: ${JSON.stringify(parsed.failed[0]).slice(0, 140)}`);
          failures++;
        } else {
          const wr = Array.isArray(parsed?.would_remove) ? ` would_remove=${parsed.would_remove.length}` : "";
          const lanes = analyzeLanes(data.ghosts);
          if (lanes.warnings.length) {
            console.log(`WARN ${t}: ${lanes.warnings.join(" | ").slice(0, 300)}`);
          } else {
            console.log(`OK   ${t} (${data.ghosts.length} entries${wr})`);
          }
        }
      } else {
        console.log(`OK?  ${t} (schema ok; game offline, dry-run skipped)`);
      }
    } else if (Array.isArray(data.notes)) {
      const bad = data.notes.filter((n: any) => !n || typeof n.x !== "number" || typeof n.y !== "number").length;
      if (bad) { console.log(`FAIL ${t}: ${bad} notes missing x/y`); failures++; }
      else console.log(`OK   ${t} (${data.notes.length} notes)`);
    } else {
      console.log(`OK   ${t} (json valid)`);
    }
  }
  rc.close();
  console.log(failures ? `${failures} file(s) failed lint` : "all clean");
  process.exit(failures ? 1 : 0);
}

// -o <file>: divert the full result to a file, print a summary line
let outFile: string | null = null;
const oIdx = process.argv.indexOf("-o");
if (oIdx !== -1) {
  outFile = process.argv[oIdx + 1] ?? null;
  if (!outFile) {
    console.error("-o requires a file path");
    process.exit(1);
  }
  if ((outFile.startsWith("/") && !outFile.startsWith("/tmp/")) || outFile.includes("..") || outFile.startsWith("~")) {
    console.error("-o only writes to relative (workspace) paths or /tmp");
    process.exit(1);
  }
  process.argv.splice(oIdx, 2);
}

let rawArgs = process.argv[3] ?? "{}";
let forceDry = false;
let annotateFile: string | null = null;
if (rawArgs === "-f" || rawArgs === "--file") {
  const file = process.argv[4];
  if (!file) {
    console.error("-f requires a file path");
    process.exit(1);
  }
  try {
    rawArgs = readFileSync(file, "utf8");
  } catch (err) {
    console.error(`cannot read ${file}: ${err}`);
    process.exit(1);
  }
  annotateFile = file;
  forceDry = process.argv.includes("--dry");
} else if (rawArgs === "-") {
  rawArgs = await new Response(Bun.stdin.stream()).text();
}

let args: unknown;
try {
  args = JSON.parse(rawArgs);
} catch (err) {
  console.error(`invalid JSON args: ${err}`);
  process.exit(1);
}
// Layouts are code: they live in files, get iterated with --dry, and are
// submitted from the file — never inlined. Keeps the file the source of truth.
if (tool === "place_ghosts" && !annotateFile) {
  console.error(
    "place_ghosts takes a file, not inline JSON. Iterate on state/<construction>.json " +
    "(edit -> validate with --dry -> edit) and submit it: ./factorio-tool place_ghosts -f state/<x>.json " +
    "Re-submission is idempotent: already-placed ghosts count as already_placed, not failures.");
  process.exit(1);
}
if (forceDry && args && typeof args === "object") (args as Record<string, unknown>).dry_run = true;

const rcon = new Rcon();
try {
  await rcon.connect(HOST, PORT, PASS);
} catch (err) {
  console.error(`cannot reach the game server over RCON at ${HOST}:${PORT}: ${err}`);
  process.exit(1);
}

// annotation ownership: markers are grouped by owner. File-based annotate is
// DECLARATIVE — the file names the group (its basename) and applying it
// replaces that group's markers wholesale, so files stay the source of truth.
// Inline annotate is additive and scoped to the calling chat (CHAT_ID env,
// exported per session by the daemon); clear_annotations clears own-chat only.
const CHAT = process.env.CHAT_ID ?? null;
if (args && typeof args === "object") {
  const a = args as Record<string, unknown>;
  if (tool === "annotate" && annotateFile) {
    if (a.owner == null) a.owner = annotateFile.replace(/^.*\//, "").replace(/\.[^.]*$/, "");
    a.replace = true;
  } else if (tool === "place_ghosts" && annotateFile && a.construction == null) {
    a.construction = annotateFile.replace(/^.*\//, "").replace(/\.[^.]*$/, "");
  } else if ((tool === "annotate" || tool === "clear_annotations") && CHAT && a.owner == null && !a.all) {
    a.owner = `chat-${CHAT}`;
  }
}

const json = JSON.stringify({ name: tool, args });
const res = await rcon.exec(`/silent-command remote.call("planning-agent","tool",${luaString(json)})`);
rcon.close();

const out = res.trim();
if (!out) {
  console.error("empty response from game");
  process.exit(1);
}
let parsed: Record<string, unknown> | null = null;
try {
  parsed = JSON.parse(out) as Record<string, unknown>;
} catch {
  /* non-JSON output */
}
if (outFile) {
  writeFileSync(outFile, out);
  const bits: string[] = [];
  for (const [k, v] of Object.entries(parsed ?? {})) {
    if (Array.isArray(v)) bits.push(`${k}=[${v.length}]`);
    else if (v !== null && typeof v === "object") bits.push(`${k}={…}`);
    else bits.push(`${k}=${String(v).slice(0, 40)}`);
  }
  console.log(`wrote ${outFile} (${(out.length / 1024).toFixed(1)} KB) ${bits.join(" ").slice(0, 250)}`);
} else {
  console.log(out);
}
if (parsed?.error) process.exit(1);
