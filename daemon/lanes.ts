// Belt-lane planning analysis over declarative layout entries.
//
// Empirically pinned rules (see project log):
//  - a belt side-loading into a perpendicular belt fills the lane on the side
//    it enters from (west entry into a north-running belt -> left/west lane)
//  - an inserter drops onto the FAR lane (opposite its own side)
//  - lane 1 = left, lane 2 = right, relative to travel direction
//
// Entries may declare intent: "lanes": {"left": "iron-ore", "right": "coal"}.
// The analyzer reports every junction with the lane it fills, plus warnings:
// two sources feeding one lane, fills that contradict declared intents, and
// (via the caller-provided world query) side-loads into lanes that upstream
// flow already occupies.

export interface LayoutEntry {
  name: string;
  x: number;
  y: number;
  direction?: string | number;
  lanes?: { left?: string; right?: string };
}

export interface Junction {
  type: "side_load" | "inserter_drop";
  from: [number, number];
  into: [number, number];
  fills: "left" | "right";
}

const DIR_NAMES: Record<string, number> = {
  north: 0, northeast: 2, east: 4, southeast: 6,
  south: 8, southwest: 10, west: 12, northwest: 14,
};
const DIRV: Record<number, [number, number]> = { 0: [0, -1], 4: [1, 0], 8: [0, 1], 12: [-1, 0] };

function dirNum(d: string | number | undefined): number {
  if (typeof d === "number") return d;
  if (typeof d === "string") return DIR_NAMES[d.toLowerCase()] ?? 0;
  return 0;
}

const tileKey = (x: number, y: number) => `${Math.floor(x)}|${Math.floor(y)}`;

export function analyzeLanes(entries: LayoutEntry[]): { junctions: Junction[]; warnings: string[] } {
  const warnings: string[] = [];
  const belts = entries.filter((e) => typeof e.name === "string" && e.name.endsWith("transport-belt") && !e.name.includes("underground"));
  const beltAt = new Map<string, LayoutEntry>();
  for (const b of belts) beltAt.set(tileKey(b.x, b.y), b);

  const junctions: Junction[] = [];
  for (const b of belts) {
    const d = dirNum(b.direction);
    const v = DIRV[d];
    if (!v) continue;
    const target = beltAt.get(tileKey(b.x + v[0], b.y + v[1]));
    if (!target || target === b) continue;
    const td = dirNum(target.direction);
    const tv = DIRV[td];
    if (!tv) continue;
    if (tv[0] * v[0] + tv[1] * v[1] === 0) {
      // perpendicular entry = side-load; fills the lane on the entering side
      const r = [-tv[1], tv[0]];
      const across = (b.x - target.x) * r[0] + (b.y - target.y) * r[1];
      junctions.push({ type: "side_load", from: [b.x, b.y], into: [target.x, target.y], fills: across < 0 ? "left" : "right" });
    }
  }
  for (const i of entries) {
    if (typeof i.name !== "string" || !i.name.includes("inserter")) continue;
    const d = dirNum(i.direction);
    const v = DIRV[d] ?? [0, -1];
    const target = beltAt.get(tileKey(i.x - v[0], i.y - v[1])); // drop side = opposite pickup
    if (!target) continue;
    const td = dirNum(target.direction);
    const tv = DIRV[td];
    if (!tv) continue;
    const r = [-tv[1], tv[0]];
    const across = (i.x - target.x) * r[0] + (i.y - target.y) * r[1];
    junctions.push({ type: "inserter_drop", from: [i.x, i.y], into: [target.x, target.y], fills: across > 0 ? "left" : "right" });
  }

  // multiple sources feeding the same lane of the same belt CHAIN — walk
  // straight runs to assign chain ids so contention is caught anywhere along
  // the run, not just on one tile
  const chainOf = new Map<LayoutEntry, number>();
  let chainId = 0;
  for (const b of belts) {
    if (chainOf.has(b)) continue;
    chainId++;
    const d = dirNum(b.direction);
    const v = DIRV[d];
    if (!v) { chainOf.set(b, chainId); continue; }
    // walk to the upstream end of this straight run
    let cur = b;
    for (;;) {
      const prev = beltAt.get(tileKey(cur.x - v[0], cur.y - v[1]));
      if (!prev || dirNum(prev.direction) !== d || chainOf.has(prev)) break;
      cur = prev;
    }
    // sweep downstream
    while (cur && dirNum(cur.direction) === d && !chainOf.has(cur)) {
      chainOf.set(cur, chainId);
      cur = beltAt.get(tileKey(cur.x + v[0], cur.y + v[1]))!;
      if (!cur) break;
    }
  }
  const perLane = new Map<string, Junction[]>();
  for (const j of junctions) {
    const target = beltAt.get(tileKey(j.into[0], j.into[1]));
    const chain = target ? chainOf.get(target) : undefined;
    const k = `${chain ?? `${j.into[0]}|${j.into[1]}`}|${j.fills}`;
    perLane.set(k, [...(perLane.get(k) ?? []), j]);
  }
  for (const [, js] of perLane) {
    if (js.length > 1) {
      const spots = js.map((j) => `(${j.into[0]}, ${j.into[1]})`).join(" and ");
      warnings.push(`LANE CONTENTION: ${js.length} sources feed the ${js[0].fills} lane of the same belt run at ${spots} — downstream sources will be blocked by upstream flow`);
    }
  }
  // declared-intent mismatches
  for (const j of junctions) {
    const target = beltAt.get(tileKey(j.into[0], j.into[1]));
    const declared = target?.lanes?.[j.fills];
    if (!declared) continue;
    const source = entries.find((e) => e.x === j.from[0] && e.y === j.from[1]);
    const carrying = source?.lanes ? [source.lanes.left, source.lanes.right].filter(Boolean).join("+") : null;
    if (carrying && !carrying.includes(declared)) {
      warnings.push(`LANE INTENT MISMATCH: ${j.type} at (${j.into[0]}, ${j.into[1]}) fills the ${j.fills} lane declared '${declared}' but the source carries '${carrying}'`);
    }
  }
  return { junctions, warnings };
}

/** World-aware pass: flag junctions whose target lane already carries upstream
 *  flow. laneFetch(x, y) returns the LIVE lane contents of the belt one tile
 *  upstream of the junction, or null when nothing exists there yet. */
export async function worldLaneWarnings(
  junctions: Junction[],
  entries: LayoutEntry[],
  laneFetch: (x: number, y: number) => Promise<{ left?: Record<string, number>; right?: Record<string, number> } | null>,
): Promise<string[]> {
  const warnings: string[] = [];
  const beltAt = new Map<string, LayoutEntry>();
  for (const b of entries) if (typeof b.name === "string" && b.name.endsWith("transport-belt")) beltAt.set(tileKey(b.x, b.y), b);
  for (const j of junctions) {
    const target = beltAt.get(tileKey(j.into[0], j.into[1]));
    if (!target) continue;
    const tv = DIRV[dirNum(target.direction)];
    if (!tv) continue;
    const lanes = await laneFetch(j.into[0] - tv[0], j.into[1] - tv[1]);
    const upstream = lanes?.[j.fills];
    if (upstream && Object.keys(upstream).length > 0) {
      warnings.push(`LANE OCCUPIED UPSTREAM: ${j.type} at (${j.into[0]}, ${j.into[1]}) fills the ${j.fills} lane, but upstream already carries ${Object.keys(upstream).join(",")} on it — the merge will block`);
    }
  }
  return warnings;
}
