#!/usr/bin/env bash
# Start a local Factorio server with the claude-agent mod, the agent daemon,
# and the game client. Tears the server + daemon down when the client exits.
#
#   scripts/run.sh              normal run
#   scripts/run.sh --headless   server + daemon only (for testing; Ctrl-C to stop)
#   scripts/run.sh --fresh      reset the world (reseeds from saves/starter.zip if present)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
FACTORIO_BIN="${FACTORIO_BIN:-/Applications/factorio.app/Contents/MacOS/factorio}"
# Both server and client get their own isolated data dirs so they never fight
# each other (or an already-running game) over the user-data instance lock.
CLIENT_DATA="$ROOT/client-data"
SRV="$ROOT/server-data"
GAME_PORT="${GAME_PORT:-34197}"
RCON_PORT="${RCON_PORT:-27015}"
RCON_PASS="${RCON_PASS:-caludeagent}"
MODNAME="claude-agent"

HEADLESS=0
FRESH=0
for arg in "$@"; do
  case "$arg" in
    --headless) HEADLESS=1 ;;
    --fresh) FRESH=1 ;;
  esac
done

[ -x "$FACTORIO_BIN" ] || { echo "factorio binary not found at $FACTORIO_BIN"; exit 1; }

mkdir -p "$SRV/mods" "$SRV/saves" "$CLIENT_DATA/mods"

# --- isolated client data dir (own config.ini; the server's is written by
# --- start-server.sh). Seed the config only ONCE: the game persists all its
# --- options (graphics, controls, UI) into this same file on exit, so
# --- rewriting it every launch would wipe the player's settings.
if [ ! -f "$CLIENT_DATA/config.ini" ]; then
  cat > "$CLIENT_DATA/config.ini" <<EOF
[path]
read-data=__PATH__executable__/../data
write-data=$CLIENT_DATA
EOF
fi

# --- sync the mod into the server and client mod dirs
VER="$(node -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).version)' "$ROOT/mod/$MODNAME/info.json")"
for M in "$SRV/mods" "$CLIENT_DATA/mods"; do
  rm -rf "$M/${MODNAME}" "$M/${MODNAME}_"*
  mkdir -p "$M/${MODNAME}_${VER}"
  cp -R "$ROOT/mod/$MODNAME/." "$M/${MODNAME}_${VER}/"
  node "$ROOT/scripts/enable-mod.mjs" "$M/mod-list.json" "$MODNAME"
done

# --- client username (needed to join even unverified servers)
PD="$CLIENT_DATA/player-data.json"
if [ ! -f "$PD" ]; then
  printf '{ "service-username": "%s" }\n' "${FACTORIO_USERNAME:-${USER:-player}}" > "$PD"
fi

# --- start server (writes $SRV/server.pid; may be bounced later by
# --- scripts/reload-mod.sh, so cleanup re-reads the pidfile)
if [ "$FRESH" = 1 ]; then rm -f "$SRV/saves/world.zip"; fi
echo "starting server…"
GAME_PORT="$GAME_PORT" RCON_PORT="$RCON_PORT" RCON_PASS="$RCON_PASS" \
  "$ROOT/scripts/start-server.sh"

cleanup() {
  trap - EXIT INT TERM
  echo "shutting down…"
  if [ -f "$SRV/daemon.pid" ]; then
    kill "$(cat "$SRV/daemon.pid")" 2>/dev/null || true
    rm -f "$SRV/daemon.pid"
  fi
  if [ -f "$SRV/server.pid" ]; then
    SERVER_PID="$(cat "$SRV/server.pid")"
    kill "$SERVER_PID" 2>/dev/null || true
    for i in $(seq 1 60); do kill -0 "$SERVER_PID" 2>/dev/null || break; sleep 0.5; done
    rm -f "$SRV/server.pid"
  fi
  echo "done."
}
trap cleanup EXIT INT TERM

# --- start the agent daemon (writes $SRV/daemon.pid; restartable any time
# --- via scripts/start-daemon.sh without touching the game)
RCON_PORT="$RCON_PORT" RCON_PASS="$RCON_PASS" "$ROOT/scripts/start-daemon.sh"

if [ "$HEADLESS" = 1 ]; then
  echo "headless mode — server + daemon running. Ctrl-C to stop."
  while [ -f "$SRV/server.pid" ] && kill -0 "$(cat "$SRV/server.pid")" 2>/dev/null; do
    sleep 2
  done
  exit 0
fi

# --- run the client in the foreground; teardown happens when it exits
echo "launching client…"
"$FACTORIO_BIN" --config "$CLIENT_DATA/config.ini" --mod-directory "$CLIENT_DATA/mods" \
  --mp-connect "127.0.0.1:$GAME_PORT" > "$SRV/client.log" 2>&1 || true
echo "client exited."
