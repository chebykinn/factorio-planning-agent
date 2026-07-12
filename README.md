# factorio-claude-agent

Chat with a Claude agent from inside Factorio. The agent plans builds by
placing **ghost entities** (blueprint outlines you or your bots build later).
Full agent-SDK feature support in the in-game UI: streamed responses, tool
activity, interactive AskUserQuestion forms, and per-tool permission prompts
(Allow / Always / Deny).

```
┌────────────┐  RCON (poll/push/tool)  ┌───────────────┐  claude-agent-sdk  ┌────────┐
│  Factorio   │◄───────────────────────►│  agent daemon │◄──────────────────►│ Claude │
│  server+mod │                         │  (bun)        │                    └────────┘
└─────▲──────┘                          └───────────────┘
      │ multiplayer
┌─────┴──────┐
│   client   │  ← you, chatting via the mod GUI
└────────────┘
```

## Run

```sh
scripts/run.sh            # server + daemon + game client; everything stops when you quit the game
scripts/run.sh --headless # server + daemon only (Ctrl-C to stop)
scripts/run.sh --fresh    # regenerate the world
scripts/reload-mod.sh     # apply mod changes to a running session (see below)
```

Requirements: Factorio 2.0 at `/Applications/factorio.app` (override with
`FACTORIO_BIN`), `bun`, `node`, and a logged-in Claude Code CLI (the SDK uses
its credentials).

In game: click the **Claude** button (top-left) to open the chat. Type a
request like *"plan a smelting column for iron near me"*. The agent inspects
the world, asks clarifying questions, requests permission before placing or
removing ghosts, and streams its replies into the chat window.

## Pieces

- `mod/claude-agent/` — Factorio mod. Owns the chat GUI and a
  `remote.call("claude-agent", ...)` interface: `poll` (drain user events),
  `push` (apply agent events), `tool` (world queries/mutations), plus
  `say`/`enqueue`/`dump_log`/`log_size` debug entrypoints.
- `daemon/` — bun daemon. One SDK session (streaming input mode); polls the
  game every 250 ms, batches agent frames back every 150 ms. The session runs
  in `agent-workspace/` (isolated from the daemon sources) and drives the game
  through `./factorio-tool`, a CLI (`get_player`, `scan_area`,
  `find_resources`, `place_ghosts` incl. machine recipes, `remove_ghosts`,
  `get_recipes`) — so the agent can filter big scans with jq and generate
  large ghost layouts with scripts instead of pushing everything through
  context. Usage patterns live in the
  `agent-workspace/.claude/skills/factorio-tool` skill. `./factorio-tool`
  pipelines are auto-approved; any other side-effecting tool prompts in-game
  (Allow / Always / Deny). AskUserQuestion is rendered as an in-game form
  (boxfs-style deny-with-answer trick).
- `scripts/run.sh` — creates an isolated server data dir (`server-data/`, own
  `config.ini` so the server and client don't fight over the user-data lock),
  syncs the mod into both the server's and client's mod folders, generates the
  world once, starts server + daemon, launches the client, and tears everything
  down when the client exits.
- `scripts/rcon-cli.ts` — ad-hoc RCON commands:
  `bun scripts/rcon-cli.ts '/silent-command rcon.print(game.tick)'`.

## Iterating on the mod

True hot-reload (`game.reload_mods()`) is a documented no-op in multiplayer,
and a dedicated server is always multiplayer. Instead, `scripts/reload-mod.sh`
syncs `mod/claude-agent/` into both mod dirs and bounces the **server only**
(SIGTERM saves first, so the world and chat log persist). The daemon reconnects
automatically; in the game client just reconnect (Multiplayer → 127.0.0.1) —
the client re-reads control.lua on join, so it picks up the change without
restarting the game (no sprite atlas rebuild). Round trip is a few seconds.

Only control-stage changes work this way. If you add `data.lua` /prototypes or
touch `info.json`, restart the client too (`scripts/run.sh`). For pure GUI
iteration, the mod is also reload-safe in single-player, where
`game.reload_mods()` does work.

Daemon changes are independent of the game: just restart the daemon — on
connect it pushes a `reset` that clears any stale forms in the chat window.

## Notes

- Factorio replies with exactly one RCON response packet per command (verified
  up to 100 KB), so the RCON client resolves on the matching packet id.
- `/silent-command` runs in the level context — mod state is only reachable via
  `remote.call`.
- Factorio's Lua is 5.2: no `\u{...}` escapes in mod code.
- Logs land in `server-data/{server,daemon,client,create}.log`.
- Clients must have the mod (exact name+version) — Factorio MP is lockstep, so
  every peer runs the mod script; `run.sh` installs it into `client-data/mods`.
- Possible future alternative (verified 2026-07-11): a scenario soft-mod needs
  no client install (the script is embedded in the save and ships with the map
  download) and can use RCON/`remote` identically. Trade-off: updating code in
  a persistent world means patching `control.lua` inside the save zip — saves
  embed the scenario script, and `game.reload_script()`, like
  `game.reload_mods()`, is a silent no-op on a dedicated (multiplayer) server.
