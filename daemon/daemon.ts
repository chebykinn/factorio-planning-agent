// Factorio Claude agent daemon.
//
// Bridges a running Factorio server (over RCON) and Claude Agent SDK sessions
// (one per in-game chat, created lazily on first input; every protocol event
// carries a `chat` id). The in-game mod owns the chat UI; this daemon:
//   - polls `remote.call("planning-agent", "poll")` for user events
//     (chat input, question/permission answers, interrupts)
//   - pushes agent events back via `remote.call("planning-agent", "push", json)`
//     (streamed text deltas, tool activity, questions, permission requests)
// The agent reaches the world itself through the ./factorio-tool CLI in
// agent-workspace/ (each call round-trips through RCON).
//
// Env: RCON_HOST, RCON_PORT, RCON_PASS (required), POLL_MS, FLUSH_MS.

import { mkdirSync, readFileSync, writeFileSync, existsSync, realpathSync, readdirSync, watch, appendFileSync, statSync } from "node:fs";
import { homedir } from "node:os";
import path from "node:path";
import {
  query,
  type CanUseTool,
  type PermissionResult,
  type Query,
  type SDKMessage,
  type UserDialogRequest,
  type UserDialogResult,
} from "@anthropic-ai/claude-agent-sdk";
import { Rcon, luaString } from "./rcon.ts";
import { analyzeLanes, worldLaneWarnings, type LayoutEntry } from "./lanes.ts";

const HOST = process.env.RCON_HOST ?? "127.0.0.1";
const PORT = Number(process.env.RCON_PORT ?? 27015);
const PASS = process.env.RCON_PASS ?? "";
const POLL_MS = Number(process.env.POLL_MS ?? 250);
const FLUSH_MS = Number(process.env.FLUSH_MS ?? 150);
// Latency knobs: reasoning effort (the modern control — bounds how long turns
// disappear into thinking), optional raw thinking-token cap for older models,
// and an optional (faster) model pin for the game agent.
const EFFORT = (process.env.AGENT_EFFORT ?? "medium") as "low" | "medium" | "high" | "xhigh" | "max";
const MAX_THINKING = process.env.MAX_THINKING_TOKENS ? Number(process.env.MAX_THINKING_TOKENS) : undefined;
const MODEL = process.env.AGENT_MODEL; // e.g. claude-sonnet-4-6; unset = session default
const MAX_PUSH_BYTES = 3000;

if (!PASS) {
  console.error("RCON_PASS is required");
  process.exit(1);
}
// The harness that starts this daemon may export its own CLAUDE_EFFORT, which
// would override our per-session --effort flag in the SDK's CLI children.
delete process.env.CLAUDE_EFFORT;

// The agent session runs in its own workspace next to the server data — not in
// the daemon source dir. It holds the factorio-tool wrapper and the
// .claude/skills the SDK loads via settingSources: ["project"]. Resolved to the
// real path because the SDK keys transcripts by the real cwd.
let WORKSPACE = path.join(import.meta.dirname, "..", "agent-workspace");
mkdirSync(WORKSPACE, { recursive: true });
try {
  WORKSPACE = realpathSync(WORKSPACE);
} catch {
  /* keep as-is */
}

// Conversation persistence: each chat keeps a stable SDK session id, stored in
// server-data/agent-sessions.json, and resumes its transcript (kept by the SDK
// under ~/.claude/projects/<workspace-slug>/) across daemon restarts — so a
// restart or server bounce no longer loses the agent's memory.
const SESSIONS_FILE = path.join(import.meta.dirname, "..", "server-data", "agent-sessions.json");
const TRANSCRIPTS_DIR = path.join(homedir(), ".claude", "projects", WORKSPACE.replace(/\//g, "-"));
let sessionIds: Record<string, string> = {};
try {
  sessionIds = JSON.parse(readFileSync(SESSIONS_FILE, "utf8")) as Record<string, string>;
} catch {
  /* first run */
}
function saveSessionIds(): void {
  try {
    writeFileSync(SESSIONS_FILE, JSON.stringify(sessionIds, null, 2) + "\n");
  } catch (err) {
    console.error("[daemon] could not persist session ids:", err);
  }
}
function sessionIdFor(chatId: string): string {
  let sid = sessionIds[chatId];
  if (!sid) {
    sid = crypto.randomUUID();
    sessionIds[chatId] = sid;
    saveSessionIds();
  }
  return sid;
}
function transcriptExists(sid: string): boolean {
  return existsSync(path.join(TRANSCRIPTS_DIR, `${sid}.jsonl`));
}

// "Always" permission grants, persisted across daemon restarts (shared by all chats)
const PERMISSIONS_FILE = path.join(import.meta.dirname, "..", "server-data", "agent-permissions.json");
const alwaysAllowed = new Set<string>();
try {
  for (const t of JSON.parse(readFileSync(PERMISSIONS_FILE, "utf8")) as string[]) alwaysAllowed.add(t);
} catch {
  /* none yet */
}
function grantAlways(toolName: string): void {
  alwaysAllowed.add(toolName);
  try {
    writeFileSync(PERMISSIONS_FILE, JSON.stringify([...alwaysAllowed], null, 2) + "\n");
  } catch (err) {
    console.error("[daemon] could not persist permissions:", err);
  }
}

// Bash pipelines that only filter/compute and write nowhere outside /tmp are
// pre-approved: jq/node/python analysis over scan dumps is the agent's bread
// and butter and shouldn't prompt. Anything with command substitution, unknown
// programs, or redirects elsewhere still asks in-game.
const SAFE_CMDS = new Set([
  "jq", "node", "python3", "bun", "cat", "head", "tail", "grep", "sort", "uniq",
  "wc", "awk", "sed", "cut", "tr", "paste", "comm", "seq", "echo", "printf",
  "ls", "tee", "xargs", "mkdir", "true", ":",
]);
function isSafePipeline(cmd: string): boolean {
  let s = cmd.replace(/'[^']*'/g, "Q"); // single-quoted spans are inert text
  if (/[`]|\$\(/.test(s)) return false; // active substitution anywhere else
  s = s.replace(/"(?:\\.|[^"\\])*"/g, "Q"); // double-quoted spans (now known substitution-free)
  const heredoc = s.search(/<<-?\s*\w+/); // heredoc body is stdin data, not commands
  if (heredoc !== -1) s = s.slice(0, heredoc);
  for (const m of s.matchAll(/>{1,2}\s*([^\s;|&]*)/g)) {
    const target = m[1] ?? "";
    if (target === "" || target === "/dev/null" || target.startsWith("/tmp/")) continue;
    // relative path = inside the agent workspace (bash cwd); forbid escapes
    if (!target.startsWith("/") && !target.startsWith("~") && !target.includes("..")) continue;
    return false;
  }
  const segs = s.split(/\||;|&&|\n/).map((x) => x.trim()).filter((x) => x !== "");
  return segs.length > 0 && segs.every((seg) => {
    const first = seg.split(/\s+/)[0] ?? "";
    return SAFE_CMDS.has(first) || first === "./factorio-tool";
  });
}

// Rebuild displayable chat items from an SDK transcript. The transcript is the
// single source of truth for history — the mod's copy is replaced on every
// daemon connect, so the game save's text never diverges from agent memory.
type HistItem = Record<string, unknown> & { kind: string };
function historyItems(sid: string): HistItem[] {
  let raw: string;
  try {
    raw = readFileSync(path.join(TRANSCRIPTS_DIR, `${sid}.jsonl`), "utf8");
  } catch {
    return [];
  }
  const items: HistItem[] = [];
  const toolIdx = new Map<string, number>(); // tool_use_id -> index in items
  const questions = new Set<string>(); // AskUserQuestion tool_use ids
  const pushText = (text: string) => {
    for (let i = 0; i < text.length; i += 1500) {
      items.push({ kind: "assistant", text: text.slice(i, i + 1500) });
    }
  };
  for (const line of raw.split("\n")) {
    let d: any;
    try {
      d = JSON.parse(line);
    } catch {
      continue;
    }
    if (d.type === "user") {
      const c = d.message?.content;
      if (typeof c === "string") {
        const m = /^\[([^\]]+)\] /.exec(c);
        items.push({ kind: "user", text: m ? c.slice(m[0].length) : c, player: m?.[1] });
      } else if (Array.isArray(c)) {
        for (const b of c) {
          if (b.type !== "tool_result" || b.tool_use_id == null) continue;
          if (questions.has(b.tool_use_id)) {
            const text = typeof b.content === "string"
              ? b.content
              : Array.isArray(b.content) ? b.content.map((x: any) => x?.text ?? "").join("") : "";
            const m = /—\s*(.+?)\.?\s*Treat this/.exec(text);
            items.push({ kind: "status", text: `✓ ${m ? m[1] : "question answered"}` });
          } else if (toolIdx.has(b.tool_use_id)) {
            items[toolIdx.get(b.tool_use_id)!].result = b.is_error ? "error" : "ok";
          }
        }
      }
    } else if (d.type === "assistant") {
      const c = d.message?.content;
      if (!Array.isArray(c)) continue;
      let text = "";
      for (const b of c) {
        if (b.type === "text") text += b.text;
        else if (b.type === "tool_use") {
          if (text.trim()) {
            pushText(text);
            text = "";
          }
          if (b.name === "AskUserQuestion") {
            questions.add(b.id);
            continue;
          }
          const display = String(b.name).replace(/^mcp__factorio__/, "");
          toolIdx.set(b.id, items.length);
          items.push({ kind: "tool", name: display, detail: toolDetail(String(b.name), b.input) });
        }
      }
      if (text.trim()) pushText(text);
    }
  }
  return items;
}

/** Replace every known chat's displayed history with its transcript. */
function replayHistories(): void {
  for (const [chatId, sid] of Object.entries(sessionIds)) {
    const items = historyItems(sid);
    if (!items.length) continue;
    push({ type: "history_start", chat: chatId });
    for (const item of items) push({ type: "hist_item", chat: chatId, item });
    console.log(`[daemon] replayed ${items.length} history items into chat ${chatId}`);
  }
}

const SYSTEM_PROMPT = `You are a Factorio build-planning agent embedded in a running multiplayer game. Players chat with you through an in-game window; your replies stream into that window, so keep them short and conversational — a few sentences, no markdown headers or code blocks.

You cannot build real entities. You plan builds by placing GHOST entities (blueprint outlines the player or construction bots build later).

You interact with the world through a CLI in your working directory (run via Bash):
  ./factorio-tool <tool> '<json-args>'     JSON result on stdout; ./factorio-tool --help for details
Tools: get_player {}, scan_area {x,y,radius,types?,limit?,include_contents?}, find_entities {name?,type?}, find_resources {x,y,radius}, get_power {x,y,radius}, get_occupancy {x,y,w,h} (tile grid: free/blocked per tile — USE THIS to find space instead of scan+footprint math), trace_belt {x,y} (walk a belt line end-to-end: path, lane contents, what feeds it and what it feeds), trace_entity {x,y} (a machine's inputs/outputs: feeding inserters with sources, taking inserters with destinations, drill drop target, fluid connections), place_ghosts {ghosts:[{name,x,y,direction?,recipe?}]}, remove_ghosts {x,y,radius}, mark_deconstruction {x,y,radius,names?|types?}, mark_upgrade {x,y,radius,map:{"from":"to"}} (tier-upgrade marks; CANNOT rotate — annotate rotations for the player, or edit ghost directions in the file), annotate {notes:[{x,y,text?,map_pin?}]}, clear_annotations {}, get_recipes {names:[...]}, get_rates {entities?,recipes?,pairs?:[{machine,recipe}]} (throughput numbers — belt/inserter/drill speeds, crafts_per_second and exact input/output rates per machine+recipe; never compute ratios from memory). Run ./factorio-tool --help and read the factorio-tool skill for details.

Key habits:
- find_entities locates builds anywhere by name/type — use it FIRST instead of sweeping scans. scan_area results tell you when they are truncated; exclude noise with types ["!resource","!tree"]. include_contents:true shows belt lanes (lanes[1]=left, lanes[2]=right of travel), machine input/output/recipe — read actual flow instead of guessing.
- You cannot edit existing entities. For changes to the real world: mark_upgrade for in-place tier swaps (never rotations — those are annotate-for-player), mark_deconstruction for clearing trees/rocks from build sites (factory entities are refused — their removal is the player's call: annotate and explain instead), mark_upgrade for in-place swaps, ghosts for new construction, and annotate for every step the player must do by hand — a numbered ring+label at the exact entity, optionally map_pin. Never hand the player bare coordinates.

PERSISTENT FACTORY NOTES — your working directory survives across turns and sessions; use it as your model of the factory instead of re-scanning the world every turn:
- Keep one file per construction in state/ (e.g. state/iron-smelting-west.json, state/main-bus.md): what it is, every entity with name/x/y/direction, throughput numbers, design decisions, open TODOs. Save the layout JSON you generate for place_ghosts — it IS the record.
- The world auto-syncs into the files within seconds: player/bot changes update matching entries in place (see the file's sync_log) and unclaimed changes land in state/world/region files you can adopt. Read your file at turn start and trust it; re-scan only for new detail. Files may change between reads — re-read before big edits; split contended files or escalate to the player.
- state/ is shared by all chats: check it (ls state/) before claiming space another agent already used. Keep files grep-friendly plain text/JSON.

Keep large outputs out of the conversation:
- Filter scans with jq instead of dumping them, e.g. ./factorio-tool scan_area '{"x":0,"y":0,"radius":60}' | jq '[.entities[] | {n:.name,x,y}] | .[:30]' — or count/group first, then look at the slice you need. For repeated inspection, redirect to a file once and query it with jq.
- Generate large ghost layouts with a script and pipe them in (args '-' = stdin):
  node -e 'const g=[];for(let i=0;i<30;i++)g.push({name:"transport-belt",x:10.5+i,y:5.5,direction:"east"});console.log(JSON.stringify({ghosts:g}))' | ./factorio-tool place_ghosts -

Work INCREMENTALLY — one phase at a time, with a short chat message between phases. Do NOT plan a whole build inside one reasoning block: huge single turns are slow, get interrupted as stalls, and hide your progress from the player.
Phases for a build request:
1. RATES: get_rates for the production chain; state machine/belt counts in one or two sentences.
2. SPACE: get_occupancy to find a free rectangle; annotate its boundary (a note with w/h draws a box) so the player sees where you intend to build; ask via AskUserQuestion only if placement is genuinely ambiguous.
3. DEPENDENCIES: trace_entity / trace_belt / find_entities to pin down where inputs come from and where outputs go. Say what you found in a sentence.
4. PLACE by EDITING THE FILE: saving state/<construction>.json auto-applies it within ~1s and writes the result into its verify field — read verify after every edit and fix what it reports (as_of_tick refreshes automatically on success). Lint without applying: ./factorio-tool lint [file] (full dry-run). Drafts: auto_apply:false. STALE LAYOUT in verify = world changed under you: re-read the area, update the file, save again.
5. CONNECT last (belts, inserters, poles), then a final verification scan and a short summary.
Emitting text between steps is mandatory — it flushes your reasoning, keeps each turn small, and streams progress into the chat.

Hard constraints enforced by place_ghosts — plan around them, don't fight them:
- RESEARCH: only entities the player has actually researched can be placed; locked ones fail with "not researched yet". get_recipes returns enabled=true/false per recipe. If a request needs locked tech (e.g. electric furnaces before researching them), say so and plan with the researched alternative instead.
- COLLISION: by default placement fails on any overlap with existing entities, ghosts, water or terrain obstacles, exactly like hand-placing a ghost. Always scan_area first and plan into clear space; never assume an area is empty. Overlapping IS allowed when it's the point — a rebuild/upgrade plan drawn over existing structures — by passing allow_overlap:true (per call or per ghost). Only use it deliberately: check the area first, and tell the player their plan overlaps existing builds.

factorio-tool pipelines run without prompts; other side-effecting actions (writing files outside your workspace, network, installs) surface a permission prompt in the game — use them only when the request actually calls for it.

Coordinate rules: x grows east, y grows south. A position is the entity's CENTER: entities with odd tile footprints (1x1 like transport-belt/inserter/small-electric-pole, 3x3 like assembling machines) sit on coordinates ending in .5; even footprints (2x2 like stone-furnace) sit on integers.

Direction semantics (verified in-game; north = -y, east = +x):
- Belts/splitters: direction = travel direction. Underground belts also take "type": "input" (flow goes underground) or "output" (comes back up); direction = flow for both ends.
- Inserters: direction = the PICKUP side; they drop on the OPPOSITE side. An inserter at (x, y) with direction north takes from (x, y-1) and drops at (x, y+1). To move items north (e.g. from a furnace into a belt north of it), the inserter needs direction SOUTH.
- Mining drills: direction = output side (where ore drops).
- Pipe-to-ground: direction = the side with the above-ground pipe connection.
Leave a tile of walking space in dense layouts and add power poles for electric machines.

Common prototype names: transport-belt, fast-transport-belt, underground-belt, splitter, burner-inserter, inserter, long-handed-inserter, fast-inserter, small-electric-pole, medium-electric-pole, big-electric-pole, substation, stone-furnace, steel-furnace, electric-furnace, assembling-machine-1/2/3, electric-mining-drill, burner-mining-drill, boiler, steam-engine, offshore-pump, pipe, pipe-to-ground, lab, radar, wooden-chest, iron-chest, steel-chest.`;

// ---------------------------------------------------------------------------
// game transport
// ---------------------------------------------------------------------------

type Frame = Record<string, unknown> & { type: string };

let rcon = new Rcon();
let connected = false;

async function connectWithRetry(): Promise<void> {
  for (let i = 0; i < 120; i++) {
    try {
      await rcon.connect(HOST, PORT, PASS);
      return;
    } catch (err) {
      if (String(err).includes("auth failed")) throw err;
      await new Promise((r) => setTimeout(r, 1000));
    }
  }
  throw new Error(`could not reach RCON at ${HOST}:${PORT}`);
}

const outFrames: Frame[] = [];
function push(frame: Frame): void {
  outFrames.push(frame);
}

/** Merge consecutive same-chat deltas, then ship frames in size-bounded push() calls. */
async function flushFrames(): Promise<void> {
  if (!outFrames.length) return;
  const taken = outFrames.splice(0, outFrames.length);
  const merged: Frame[] = [];
  for (const f of taken) {
    const prev = merged[merged.length - 1];
    if (f.type === "delta" && prev?.type === "delta" && f.chat === prev.chat) {
      prev.text = String(prev.text) + String(f.text);
    } else merged.push({ ...f });
  }
  let batch: Frame[] = [];
  let size = 0;
  const send = async () => {
    if (!batch.length) return;
    const json = JSON.stringify({ events: batch });
    await rcon.exec(`/silent-command remote.call("planning-agent","push",${luaString(json)})`);
    batch = [];
    size = 0;
  };
  for (const f of merged) {
    // split oversized deltas so a single frame always fits a push
    if (f.type === "delta" && String(f.text).length > 1500) {
      const text = String(f.text);
      for (let i = 0; i < text.length; i += 1500) {
        const piece = { type: "delta", chat: f.chat, text: text.slice(i, i + 1500) };
        if (size + 1600 > MAX_PUSH_BYTES) await send();
        batch.push(piece);
        size += piece.text.length + 60;
      }
      continue;
    }
    const len = JSON.stringify(f).length;
    if (size + len > MAX_PUSH_BYTES) await send();
    batch.push(f);
    size += len;
  }
  await send();
}

// ---------------------------------------------------------------------------
// agent session (adapted from the boxfs agent-daemon)
// ---------------------------------------------------------------------------

interface Answer {
  selected?: string[] | Record<string, never>;
  custom?: string;
}
interface AnswerEntry {
  id?: string;
  answers?: Answer[];
  decision?: "allow" | "allow_always" | "deny";
  cancel?: boolean;
}
interface QuestionOption {
  label: string;
  description?: string;
}
interface Question {
  question: string;
  header: string;
  multiSelect?: boolean;
  options: QuestionOption[];
}

function selectedOf(a: Answer | undefined): string[] {
  return Array.isArray(a?.selected) ? a.selected : [];
}

function compactJson(v: unknown, max = 160): string {
  let s: string;
  try {
    s = JSON.stringify(v) ?? "";
  } catch {
    s = String(v);
  }
  return s.length > max ? s.slice(0, max) + "…" : s;
}

function toolDetail(name: string, input: unknown): string {
  const args = input as Record<string, unknown> | null;
  if (name === "Bash" && typeof args?.command === "string") {
    const cmd = args.command.replace(/\s+/g, " ").trim();
    return cmd.length > 160 ? cmd.slice(0, 160) + "…" : cmd;
  }
  if (name.endsWith("place_ghosts") && Array.isArray(args?.ghosts)) {
    const names = [...new Set(args.ghosts.map((g: { name?: string }) => g.name ?? "?"))];
    return `${args.ghosts.length} ghosts (${names.slice(0, 4).join(", ")}${names.length > 4 ? ", …" : ""})`;
  }
  return compactJson(input);
}

// One agent session per in-game chat; every frame it emits carries its chat id.
class Session {
  private readonly abort = new AbortController();
  private q: Query | null = null;
  private interrupted = false;
  private turnInFlight = false;
  private turnWaiters: Array<() => void> = [];
  private readonly inputs: string[] = [];
  private inputWaiter: (() => void) | null = null;
  private readonly answerWaiters = new Map<string, (e: AnswerEntry) => void>();
  private readonly questioned = new Set<string>();
  private readonly tools = new Map<string, { name: string; at: number }>(); // tool_use_id -> display name + start time
  private turnHasText = false;
  private dialogSeq = 0;
  private lastPhase = "";
  private state = "idle"; // idle | running | ended — shown in the chat status bar
  private lastMessageAt = 0; // last SDK activity — the stall watchdog reads this
  private lastProgressAt = 0; // last NON-thinking activity (text/tools/results)
  private idleSince = Date.now(); // when the last turn ended — the idle reaper reads this
  private waitingOnUser = false; // question/permission pending (not a stall)
  running = false;

  constructor(readonly chatId: string) {}

  private pushC(frame: Frame): void {
    push({ ...frame, chat: this.chatId });
  }

  private phase(text: string): void {
    if (text === this.lastPhase) return;
    this.lastPhase = text;
    this.pushC({ type: "phase", text });
  }

  private setState(state: string): void {
    if (state === this.state) return;
    this.state = state;
    this.pushC({ type: "state", state });
  }

  /** Re-announce the current state (after a server bounce reset all chats to idle). */
  resyncState(): void {
    this.pushC({ type: "state", state: this.state });
  }

  enqueueInput(text: string): void {
    const t = text.trim();
    if (!t) return;
    this.inputs.push(t);
    const w = this.inputWaiter;
    this.inputWaiter = null;
    w?.();
    this.start();
  }

  answer(entry: AnswerEntry): void {
    if (!entry.id) return;
    const w = this.answerWaiters.get(entry.id);
    if (w) {
      this.answerWaiters.delete(entry.id);
      w(entry);
    }
  }

  interrupt(): void {
    if (!this.turnInFlight) return;
    this.interrupted = true;
    this.q?.interrupt().catch(() => {});
  }

  /** Idle reaper hook: a live session with no turn in flight and nothing
   *  queued for idleMs can be stopped — its subprocess is pure memory cost,
   *  and the next message resumes the same conversation from its transcript. */
  isIdleFor(idleMs: number): boolean {
    return this.running && !this.turnInFlight && this.inputs.length === 0
      && Date.now() - this.idleSince >= idleMs;
  }

  /** Watchdog hook: a turn is stalled if it's in flight, not waiting on the
   *  player, and the SDK has produced nothing for stallMs. */
  checkStall(stallMs: number): void {
    if (!this.turnInFlight || this.waitingOnUser || this.lastMessageAt === 0) return;
    const quiet = Date.now() - this.lastMessageAt;
    const noProgress = Date.now() - (this.lastProgressAt || this.lastMessageAt);
    // total silence (hung connection), or a thinking-delta trickle that never
    // produces text/tools (runaway or wedged reasoning) — both are stalls
    const silent = quiet >= stallMs;
    const spinning = noProgress >= Number(process.env.SPIN_MS ?? 300000);
    if (!silent && !spinning) return;
    const what = silent ? `no model activity for ${Math.round(quiet / 1000)}s` : `thinking without progress for ${Math.round(noProgress / 1000)}s`;
    console.error(`[watchdog] chat ${this.chatId}: ${what} — interrupting stalled turn`);
    this.pushC({ type: "status", text: "⚠ turn stalled (" + what + ") — interrupted, send your message again" });
    this.lastMessageAt = Date.now();
    this.lastProgressAt = Date.now();
    this.interrupt();
  }

  stop(): void {
    this.abort.abort();
    this.q?.interrupt().catch(() => {});
    this.cancelPending();
  }

  /** Cancel open question/permission waits (e.g. the server restarted and the
   *  forms they belonged to are gone). The tools resolve as denied/dismissed. */
  cancelPending(): void {
    for (const [id, w] of this.answerWaiters) w({ id, cancel: true });
    this.answerWaiters.clear();
  }

  private async *inputMessages() {
    for (;;) {
      while (this.turnInFlight) {
        if (this.abort.signal.aborted) return;
        await new Promise<void>((res) => this.turnWaiters.push(res));
      }
      if (!this.inputs.length) {
        if (this.abort.signal.aborted) return;
        await new Promise<void>((res) => {
          this.inputWaiter = res;
        });
        continue;
      }
      const text = this.inputs.shift()!;
      this.turnInFlight = true;
      this.lastMessageAt = Date.now();
      this.setState("running");
      yield { type: "user" as const, message: { role: "user" as const, content: text }, parent_tool_use_id: null };
    }
  }

  private endTurn(status: string): void {
    this.pushC({ type: "turn_end", status });
    this.phase("");
    this.setState("idle");
    this.idleSince = Date.now();
    this.turnInFlight = false;
    const ws = this.turnWaiters;
    this.turnWaiters = [];
    for (const r of ws) r();
  }

  private async waitForAnswer(id: string): Promise<AnswerEntry> {
    if (this.abort.signal.aborted) return { id, cancel: true };
    this.waitingOnUser = true;
    try {
      return await new Promise<AnswerEntry>((res) => this.answerWaiters.set(id, res));
    } finally {
      this.waitingOnUser = false;
      this.lastMessageAt = Date.now();
    }
  }

  private async askQuestion(reqId: string, questions: Question[]): Promise<Answer[] | null> {
    if (!this.questioned.has(reqId)) {
      this.questioned.add(reqId);
      this.pushC({ type: "question", id: reqId, questions });
      this.phase("waiting for your answer");
    }
    const ans = await this.waitForAnswer(reqId);
    this.pushC({ type: "resolved", id: reqId });
    this.phase("");
    if (!ans || ans.cancel || !ans.answers) return null;
    return ans.answers;
  }

  private answerSummary(questions: Question[], answers: Answer[]): string {
    return questions
      .map((q, i) => {
        const a = answers[i];
        const sel = a?.custom?.trim() || selectedOf(a).join(", ") || "(no selection)";
        return `${q.header || q.question} → ${sel}`;
      })
      .join("; ");
  }

  private canUseTool: CanUseTool = async (toolName, input, opts) => {
    if (toolName === "AskUserQuestion") {
      const questions = ((input as { questions?: Question[] }).questions ?? []) as Question[];
      const answers = await this.askQuestion(opts.toolUseID, questions);
      if (!answers) return { behavior: "deny", message: "The user dismissed the question without answering." };
      return {
        behavior: "deny",
        message: `The user answered your question via the in-game form — ${this.answerSummary(questions, answers)}. Treat this as their decision and continue; do not ask again.`,
      };
    }
    // Pre-approved without prompting: factorio-tool calls (placements are
    // ghost-only plans), safe /tmp-bounded analysis pipelines, and file writes
    // inside /tmp or the agent workspace. Everything else prompts in-game.
    if (toolName === "Bash") {
      const cmd = String((input as { command?: string }).command ?? "");
      if (cmd.includes("./factorio-tool") || isSafePipeline(cmd)) {
        return { behavior: "allow", updatedInput: input };
      }
    }
    if (toolName === "Write" || toolName === "Edit" || toolName === "NotebookEdit") {
      const p = String((input as { file_path?: string }).file_path ?? "");
      if (p.startsWith("/tmp/") || p.startsWith(WORKSPACE + "/")) {
        return { behavior: "allow", updatedInput: input };
      }
    }
    if (alwaysAllowed.has(toolName)) {
      return { behavior: "allow", updatedInput: input };
    }
    const reqId = opts.toolUseID;
    const display = toolName.replace(/^mcp__factorio__/, "");
    this.pushC({ type: "permission", id: reqId, tool: display, detail: toolDetail(toolName, input) });
    this.phase("waiting for permission");
    const ans = await this.waitForAnswer(reqId);
    this.pushC({ type: "resolved", id: reqId });
    this.phase("");
    if (!ans || ans.cancel || ans.decision === "deny") {
      return { behavior: "deny", message: "Denied by the user." };
    }
    if (ans.decision === "allow_always") {
      grantAlways(toolName); // persisted — survives daemon restarts
      if (opts.suggestions?.length) {
        const res: PermissionResult = { behavior: "allow", updatedInput: input, updatedPermissions: opts.suggestions };
        return res;
      }
    }
    return { behavior: "allow", updatedInput: input };
  };

  private onUserDialog = async (request: UserDialogRequest): Promise<UserDialogResult> => {
    const questions = request.payload?.questions as Question[] | undefined;
    if (!Array.isArray(questions) || !questions.length) return { behavior: "cancelled" };
    const id = request.toolUseID ?? `q${this.dialogSeq++}`;
    const answers = await this.askQuestion(id, questions);
    if (!answers) return { behavior: "cancelled" };
    const narrowed = questions.map((q, i) => {
      const a = answers[i] ?? { selected: [] };
      const sel = selectedOf(a);
      const opts = q.options.filter((o) => sel.includes(o.label));
      if (a.custom) opts.push({ label: a.custom });
      return { ...q, options: opts.length ? opts : q.options };
    });
    return { behavior: "completed", result: { behavior: "allow", updatedInput: { questions: narrowed } } };
  };

  private translate(msg: SDKMessage): void {
    this.lastMessageAt = Date.now();
    const isThinkingDelta =
      msg.type === "stream_event" &&
      msg.event.type === "content_block_delta" &&
      msg.event.delta.type === "thinking_delta";
    if (!isThinkingDelta) this.lastProgressAt = this.lastMessageAt;
    if (msg.type === "system" && msg.subtype === "init") {
      return; // model/session info isn't worth a chat line
    }
    if (msg.type === "stream_event") {
      const ev = msg.event;
      if (ev.type === "content_block_delta" && ev.delta.type === "text_delta") {
        this.turnHasText = true;
        this.phase("");
        this.pushC({ type: "delta", text: ev.delta.text });
      } else if (ev.type === "content_block_delta" && ev.delta.type === "thinking_delta") {
        this.phase("thinking…");
      }
      return;
    }
    if (msg.type === "assistant") {
      for (const block of msg.message.content) {
        if (block.type === "tool_use" && block.name !== "AskUserQuestion") {
          const display = block.name.replace(/^mcp__factorio__/, "");
          if (block.id) this.tools.set(block.id, { name: display, at: Date.now() });
          this.pushC({ type: "tool", id: block.id, name: display, detail: toolDetail(block.name, block.input) });
          this.phase(display + "…");
        }
      }
      return;
    }
    if (msg.type === "user") {
      const content = (msg.message as { content?: unknown } | null)?.content;
      if (Array.isArray(content)) {
        for (const b of content as Array<{ type?: string; tool_use_id?: string; is_error?: boolean }>) {
          if (b.type === "tool_result" && b.tool_use_id && this.tools.has(b.tool_use_id)) {
            const ref = this.tools.get(b.tool_use_id)!;
            this.tools.delete(b.tool_use_id);
            const secs = Number(((Date.now() - ref.at) / 1000).toFixed(1));
            this.pushC({ type: "tool_result", id: b.tool_use_id, ok: !b.is_error, secs });
          }
        }
      }
      return;
    }
    if (msg.type === "result") {
      const text = msg.subtype === "success" ? msg.result : null;
      if (text && !this.turnHasText) this.pushC({ type: "delta", text });
      this.turnHasText = false;
      const status = this.interrupted ? "interrupted" : msg.is_error ? "error" : "done";
      this.interrupted = false;
      this.endTurn(status);
    }
  }

  private start(): void {
    if (this.running) return;
    this.running = true;
    void this.loop();
  }

  private async loop(): Promise<void> {
    try {
      this.phase("starting agent…");
      // stable per-chat session: resume the transcript when one exists so the
      // agent keeps its conversation memory across daemon/server restarts
      const sid = sessionIdFor(this.chatId);
      const resume = transcriptExists(sid);
      console.log(`[session] chat ${this.chatId}: ${resume ? "resuming" : "starting"} ${sid}`);
      const conv = query({
        prompt: this.inputMessages(),
        options: {
          ...(resume ? { resume: sid } : { sessionId: sid }),
          ...(MODEL ? { model: MODEL } : {}),
          effort: EFFORT,
          ...(MAX_THINKING ? { maxThinkingTokens: MAX_THINKING } : {}),
          cwd: WORKSPACE,
          systemPrompt: SYSTEM_PROMPT,
          includePartialMessages: true,
          permissionMode: "default",
          canUseTool: this.canUseTool,
          onUserDialog: this.onUserDialog,
          supportedDialogKinds: ["permission_ask_user_question", "ask_user_question", "user_question"],
          env: { ...process.env, CHAT_ID: this.chatId } as Record<string, string>, // scopes annotations per chat
          settingSources: ["project"], // loads agent-workspace/.claude (the factorio-tool skill)
          abortController: this.abort,
          stderr: (d: string) => process.stderr.write(d),
        },
      });
      this.q = conv;
      for await (const msg of conv) this.translate(msg);
    } catch (err) {
      if (!this.abort.signal.aborted) {
        console.error("[session] error:", err);
        this.pushC({ type: "status", text: `Agent error: ${String(err).slice(0, 300)}` });
        this.phase("");
        if (this.turnInFlight) this.endTurn("error");
      }
    } finally {
      this.running = false;
      this.q = null;
      this.phase("");
      this.setState("ended"); // flips back to running when the next input starts a fresh session
    }
  }
}

// ---------------------------------------------------------------------------
// main
// ---------------------------------------------------------------------------

// one agent session per in-game chat, created lazily on first input
const sessions = new Map<string, Session>();
function ensureSession(chatId: string): Session {
  let s = sessions.get(chatId);
  if (!s) {
    s = new Session(chatId);
    sessions.set(chatId, s);
  }
  return s;
}

interface GameEvent {
  type: string;
  chat?: string;
  text?: string;
  player?: string;
  id?: string;
  answers?: Answer[];
  decision?: "allow" | "allow_always" | "deny";
}

function handleGameEvent(ev: GameEvent): void {
  const chatId = String(ev.chat ?? "1");
  if (ev.type === "input" && ev.text) {
    const text = ev.player ? `[${ev.player}] ${ev.text}` : ev.text;
    console.log(`[game] input(chat ${chatId}):`, text);
    ensureSession(chatId).enqueueInput(text);
  } else if (ev.type === "answer") {
    console.log(`[game] answer(chat ${chatId}):`, JSON.stringify(ev));
    sessions.get(chatId)?.answer(ev);
  } else if (ev.type === "interrupt") {
    console.log(`[game] interrupt(chat ${chatId})`);
    sessions.get(chatId)?.interrupt();
  } else if (ev.type === "delete_chat") {
    console.log(`[game] delete chat ${chatId}`);
    sessions.get(chatId)?.stop();
    sessions.delete(chatId);
    // forget the transcript mapping so replay doesn't resurrect the chat;
    // the transcript file itself stays on disk (recoverable by hand)
    delete sessionIds[chatId];
    saveSessionIds();
  }
}

let polling = false;
async function pollOnce(): Promise<void> {
  if (polling || !connected) return;
  polling = true;
  try {
    const res = await rcon.exec('/silent-command remote.call("planning-agent","poll")');
    const data = JSON.parse(res.trim() || "{}") as { events?: GameEvent[] };
    if (Array.isArray(data.events)) for (const ev of data.events) handleGameEvent(ev);
  } catch (err) {
    console.error("[poll] error:", String(err).slice(0, 200));
  } finally {
    polling = false;
  }
}

let flushing = false;
async function flushOnce(): Promise<void> {
  if (flushing || !connected) return;
  flushing = true;
  try {
    await flushFrames();
  } catch (err) {
    console.error("[flush] error:", String(err).slice(0, 200));
  } finally {
    flushing = false;
  }
}

// Survive server restarts (mod reloads bounce the server): on RCON close,
// cancel any in-game waits and re-attach to the new server process. The chat
// log lives in the game save, and the SDK session keeps its conversation.
async function attach(first: boolean): Promise<void> {
  rcon = new Rcon();
  console.log(`[daemon] connecting to RCON ${HOST}:${PORT}…`);
  await connectWithRetry();
  connected = true;
  console.log("[daemon] RCON connected");
  rcon.onClose = () => {
    if (!connected) return;
    connected = false;
    console.error("[daemon] RCON closed — server restarting? reconnecting…");
    for (const s of sessions.values()) s.cancelPending();
    attach(false).catch((err) => {
      console.error("[daemon] reconnect failed:", err);
      for (const s of sessions.values()) s.stop();
      process.exit(1);
    });
  };
  push({ type: "reset" }); // the mod marks every chat idle and expires stale forms
  for (const s of sessions.values()) s.resyncState(); // live sessions re-announce themselves
  replayHistories(); // transcripts are the source of truth for displayed history
  await flushOnce();
}

await attach(true);

setInterval(() => void pollOnce(), POLL_MS);
setInterval(() => void flushOnce(), FLUSH_MS);

// ---------------------------------------------------------------------------
// continuous world -> file sync: every in-game change (journaled by the mod)
// is filed into the state file that claims that entity, or into a
// coordinate-keyed region file under state/world/ for unclaimed territory.
// Reality wins: a player removing an entity drops the matching entry from its
// construction file. Agents rename/adopt region files as they see fit.
// ---------------------------------------------------------------------------

interface WorldChange {
  a: "add" | "remove" | "rotate";
  n: string;
  x: number;
  y: number;
  d?: number;
  t: number;
  by: string;
  g?: boolean;
}

const STATE_DIR = path.join(WORKSPACE, "state");
const WORLD_DIR = path.join(STATE_DIR, "world");
mkdirSync(WORLD_DIR, { recursive: true });

function listStateFiles(): string[] {
  const out: string[] = [];
  const walk = (dir: string) => {
    for (const f of readdirSync(dir, { withFileTypes: true })) {
      const p = path.join(dir, f.name);
      if (f.isDirectory()) {
        if (f.name !== "annotations" && f.name !== "scans") walk(p);
      } else if (f.name.endsWith(".json")) out.push(p);
    }
  };
  try {
    walk(STATE_DIR);
  } catch {
    /* no state dir yet */
  }
  return out;
}

type Entry = { name: string; x: number; y: number; direction?: number };
function entryMatches(e: Entry, ch: WorldChange): boolean {
  return e.name === ch.n && Math.abs(e.x - ch.x) <= 0.5 && Math.abs(e.y - ch.y) <= 0.5;
}

function regionFile(ch: WorldChange): string {
  return path.join(WORLD_DIR, `region_${Math.floor(ch.x / 64)}_${Math.floor(ch.y / 64)}.json`);
}

function syncChangesToFiles(changes: WorldChange[]): void {
  if (!changes.length) return;
  const touched = new Map<string, any>();
  const load = (p: string): any => {
    if (touched.has(p)) return touched.get(p);
    let data: any = null;
    try {
      data = JSON.parse(readFileSync(p, "utf8"));
    } catch {
      data = null;
    }
    touched.set(p, data);
    return data;
  };
  const files = listStateFiles();
  for (const ch of changes) {
    if (ch.g && ch.by === "script") continue; // the agent's own ghost churn — construction files already cover it
    // find the state file whose entries claim this entity
    let ownerPath: string | null = null;
    let ownerData: any = null;
    for (const p of files) {
      const data = load(p);
      const list: Entry[] = data?.ghosts ?? data?.entities;
      if (Array.isArray(list) && list.some((e) => entryMatches(e, ch))) {
        ownerPath = p;
        ownerData = data;
        break;
      }
    }
    if (ownerPath && ownerData) {
      const key = ownerData.ghosts ? "ghosts" : "entities";
      if (ch.a === "remove") {
        ownerData[key] = ownerData[key].filter((e: Entry) => !entryMatches(e, ch));
        ownerData.sync_log = [...(ownerData.sync_log ?? []), `removed ${ch.n} at (${ch.x},${ch.y}) by ${ch.by} tick ${ch.t}`].slice(-20);
      } else if (ch.a === "rotate") {
        for (const e of ownerData[key]) if (entryMatches(e, ch)) e.direction = ch.d;
        ownerData.sync_log = [...(ownerData.sync_log ?? []), `rotated ${ch.n} at (${ch.x},${ch.y}) to ${ch.d} by ${ch.by} tick ${ch.t}`].slice(-20);
      } else if (ch.a === "add" && !ch.g) {
        // a planned entry materialized as a real entity: record build progress
        for (const e of ownerData[key]) if (entryMatches(e, ch)) (e as any).built = true;
      }
      if (key === "ghosts") {
        const total = ownerData.ghosts.length;
        const done = ownerData.ghosts.filter((e: any) => e.built).length;
        ownerData.progress = `${done}/${total} built`;
      }
    } else if (!ch.g) {
      // unclaimed real entity: mirror into its region file
      const p = regionFile(ch);
      let data = load(p) ?? { note: "auto-synced world mirror for this 64-tile region — rename/adopt entries into your construction files freely", entities: [] };
      touched.set(p, data);
      if (!Array.isArray(data.entities)) data.entities = [];
      if (ch.a === "remove") {
        data.entities = data.entities.filter((e: Entry) => !entryMatches(e, ch));
      } else {
        data.entities = data.entities.filter((e: Entry) => !entryMatches(e, ch));
        data.entities.push({ name: ch.n, x: ch.x, y: ch.y, direction: ch.d });
      }
    } else if (ch.by === "player") {
      // player-sketched ghost outside any plan: mirror as a ghost entry
      const p = regionFile(ch);
      let data = load(p) ?? { note: "auto-synced world mirror for this 64-tile region — rename/adopt entries into your construction files freely", entities: [] };
      touched.set(p, data);
      if (!Array.isArray(data.entities)) data.entities = [];
      data.entities = data.entities.filter((e: Entry) => !entryMatches(e, ch));
      if (ch.a !== "remove") data.entities.push({ name: ch.n, x: ch.x, y: ch.y, direction: ch.d, ghost: true } as any);
    }
  }
  for (const [p, data] of touched) {
    if (data == null) continue;
    try {
      selfWrite(p, data);
    } catch (err) {
      console.error("[sync] write failed:", p, err);
    }
  }
}

// writes made by the daemon itself — the watcher must not re-apply them
const selfWrites = new Map<string, string>();
function selfWrite(p: string, data: any): void {
  const body = JSON.stringify(data, null, 1) + "\n";
  selfWrites.set(p, body);
  writeFileSync(p, body);
}

async function gameTool(name: string, args: unknown): Promise<any> {
  const json = JSON.stringify({ name, args });
  const res = await rcon.exec(`/silent-command remote.call("planning-agent","tool",${luaString(json)})`);
  try {
    return JSON.parse(res.trim());
  } catch {
    return { error: "unparseable game response: " + res.slice(0, 120) };
  }
}

// -----------------------------------------------------------------------
// auto-apply: editing a state file IS deployment. The watcher applies the
// file within ~1s and writes the full result back into it as `verify` —
// the immediate feedback loop: edit -> read verify -> fix. Opt out per
// file with "auto_apply": false (drafts).
// -----------------------------------------------------------------------
const pendingApply = new Map<string, ReturnType<typeof setTimeout>>();

function watchStateFiles(): void {
  try {
    watch(STATE_DIR, { recursive: true }, (_ev, fname) => {
      if (!fname || !fname.toString().endsWith(".json")) return;
      const rel = fname.toString();
      if (rel.startsWith("world/") || rel.startsWith("scans/") || rel.startsWith("_")) return;
      const p = path.join(STATE_DIR, rel);
      clearTimeout(pendingApply.get(p));
      pendingApply.set(p, setTimeout(() => void autoApply(p, rel), 800));
    });
    console.log("[verify] watching state/ — file edits auto-apply");
  } catch (err) {
    console.error("[verify] watch unavailable:", err);
  }
}

async function autoApply(p: string, rel: string): Promise<void> {
  if (!connected) return;
  let raw: string;
  try {
    raw = readFileSync(p, "utf8");
  } catch {
    return; // deleted — deletions are not auto-applied; undeploy explicitly
  }
  if (selfWrites.get(p) === raw) return; // our own write echoing back
  let data: any;
  try {
    data = JSON.parse(raw);
  } catch (err) {
    appendFileSync(path.join(STATE_DIR, "_verify.log"), `${new Date().toISOString()} ${rel}: INVALID JSON — ${String(err).slice(0, 120)}\n`);
    return;
  }
  if (data && data.auto_apply === false) return;
  const base = path.basename(rel, ".json");
  try {
    if (rel.startsWith("annotations/")) {
      if (!Array.isArray(data.notes)) return;
      const res = await gameTool("annotate", { ...data, owner: base, replace: true });
      data.verify = { ...res, verified_at: new Date().toISOString() };
      selfWrite(p, data);
    } else if (Array.isArray(data.ghosts)) {
      const args = { ...data, construction: base };
      delete args.verify;
      const res = await gameTool("place_ghosts", args);
      // lane analysis: junction fills + declared-intent + live upstream flow
      try {
        const la = analyzeLanes(data.ghosts as LayoutEntry[]);
        const ww = await worldLaneWarnings(la.junctions, data.ghosts, async (x, y) => {
          const scan = await gameTool("scan_area", { x, y, radius: 0.6, types: ["transport-belt"], include_contents: true, limit: 1 });
          const ent = scan?.entities?.[0];
          if (!ent?.lanes) return null;
          return { left: ent.lanes[1], right: ent.lanes[2] };
        });
        const all = [...la.warnings, ...ww];
        if (all.length) (res as any).lane_warnings = all;
      } catch (err) {
        console.error("[verify] lane analysis failed:", String(err).slice(0, 120));
      }
      data.verify = { ...res, verified_at: new Date().toISOString() };
      if (res && !res.error && typeof res.tick === "number") data.as_of_tick = res.tick;
      selfWrite(p, data);
      const bad = res?.error || (Array.isArray(res?.failed) && res.failed.length > 0);
      console.log(`[verify] ${rel}: ${res?.error ? "REFUSED" : `placed=${res?.placed ?? 0} failed=${Array.isArray(res?.failed) ? res.failed.length : 0}`}`);
    }
  } catch (err) {
    appendFileSync(path.join(STATE_DIR, "_verify.log"), `${new Date().toISOString()} ${rel}: apply error — ${String(err).slice(0, 120)}\n`);
  }
}


let draining = false;
async function drainWorldChanges(): Promise<void> {
  if (draining || !connected) return;
  draining = true;
  try {
    const res = await rcon.exec('/silent-command remote.call("planning-agent","drain_changes")');
    const data = JSON.parse(res.trim() || "{}") as { changes?: WorldChange[] };
    if (Array.isArray(data.changes) && data.changes.length) {
      syncChangesToFiles(data.changes);
    }
  } catch (err) {
    console.error("[sync] drain error:", String(err).slice(0, 150));
  } finally {
    draining = false;
  }
}

setInterval(() => void drainWorldChanges(), 2500);
watchStateFiles();
// reconciliation sweep: fs.watch can drop events (notably right after arming
// on macOS) — every 30s, auto-apply any state file whose mtime moved since we
// last processed it
const seenMtimes = new Map<string, number>();
setInterval(() => {
  for (const p of listStateFiles()) {
    const rel = path.relative(STATE_DIR, p);
    if (rel.startsWith("world/") || rel.startsWith("scans/") || rel.startsWith("_") || rel.includes("/_")) continue;
    let mt = 0;
    try {
      mt = statSync(p).mtimeMs;
    } catch {
      continue;
    }
    const prev = seenMtimes.get(p);
    seenMtimes.set(p, mt);
    if (prev !== undefined && mt > prev) void autoApply(p, rel);
  }
}, 5000);

// stall watchdog: hung streaming connections produce no error and no output —
// interrupt a turn that has been silent too long so the chat recovers itself
const STALL_MS = Number(process.env.STALL_MS ?? 240000);
setInterval(() => {
  for (const s of sessions.values()) s.checkStall(STALL_MS);
}, 5000);
// idle reaper: stop sessions with nothing to do — each one is a live CLI
// subprocess. Conversations resume from their transcripts on the next message.
const IDLE_STOP_MS = Number(process.env.IDLE_STOP_MS ?? 300000);
setInterval(() => {
  for (const [id, s] of sessions) {
    if (s.isIdleFor(IDLE_STOP_MS)) {
      console.log(`[daemon] chat ${id}: idle for ${Math.round(IDLE_STOP_MS / 1000)}s — stopping session (resumes on next message)`);
      s.stop();
      sessions.delete(id);
    }
  }
}, 60000);

for (const sig of ["SIGINT", "SIGTERM"] as const) {
  process.on(sig, () => {
    for (const s of sessions.values()) s.stop();
    rcon.close();
    process.exit(0);
  });
}
