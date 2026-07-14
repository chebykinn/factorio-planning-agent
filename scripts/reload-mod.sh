#!/usr/bin/env bash
# Apply mod changes to a RUNNING dev session without restarting the game client:
# sync mod/planning-agent into the server + client mod dirs, then bounce the
# server (SIGTERM makes it save first, so world + chat log persist). The agent
# daemon reconnects on its own; in the game client just hit "Reconnect" /
# rejoin 127.0.0.1 when the connection-lost dialog appears.
#
# Note: `game.reload_mods()` would be nicer but is a documented no-op in
# multiplayer, and a dedicated server is always multiplayer.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MODNAME="planning-agent"
SRV="$ROOT/server-data"

# NOTE: the version must stay stable across reloads — clients load mod versions
# at game launch, so a bump would force a full game restart instead of a simple
# reconnect. New storage fields are covered by init_storage() running at every
# mod entrypoint (GUI + remote), not by version-triggered migrations.
VER="$(node -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).version)' "$ROOT/mod/$MODNAME/info.json")"
for M in "$SRV/mods" "$ROOT/client-data/mods"; do
  if [ -d "$M" ]; then
    rm -rf "$M/${MODNAME}" "$M/${MODNAME}_"*
    mkdir -p "$M/${MODNAME}_${VER}"
    cp -R "$ROOT/mod/$MODNAME/." "$M/${MODNAME}_${VER}/"
    node "$ROOT/scripts/enable-mod.mjs" "$M/mod-list.json" "$MODNAME"
    echo "synced $M/${MODNAME}_${VER}"
  fi
done

if [ -f "$SRV/server.pid" ] && kill -0 "$(cat "$SRV/server.pid")" 2>/dev/null; then
  PID="$(cat "$SRV/server.pid")"
  echo "stopping server $PID (saves on shutdown)…"
  kill "$PID"
  for i in $(seq 1 60); do kill -0 "$PID" 2>/dev/null || break; sleep 0.5; done
  if kill -0 "$PID" 2>/dev/null; then echo "server did not exit" >&2; exit 1; fi
else
  echo "no running server found — starting fresh."
fi

"$ROOT/scripts/start-server.sh"
echo "reload done. Reconnect from the game client (Multiplayer → 127.0.0.1)."
