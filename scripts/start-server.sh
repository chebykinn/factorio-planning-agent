#!/usr/bin/env bash
# Start the dev server in the background (writing server-data/server.pid) and
# wait until RCON is up. Used by run.sh and reload-mod.sh.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRV="$ROOT/server-data"
# --- locate the Factorio binary (override with FACTORIO_BIN)
if [ -z "${FACTORIO_BIN:-}" ]; then
  for c in \
    "/Applications/factorio.app/Contents/MacOS/factorio" \
    "$HOME/factorio/bin/x64/factorio" \
    "$HOME/.steam/steam/steamapps/common/Factorio/bin/x64/factorio" \
    "$HOME/.local/share/Steam/steamapps/common/Factorio/bin/x64/factorio"; do
    if [ -x "$c" ]; then FACTORIO_BIN="$c"; break; fi
  done
  FACTORIO_BIN="${FACTORIO_BIN:-$(command -v factorio || true)}"
fi
# game data dir relative to the binary differs per platform layout
case "$FACTORIO_BIN" in
  *"Contents/MacOS/factorio") READ_DATA='__PATH__executable__/../data' ;;
  *) READ_DATA='__PATH__executable__/../../data' ;;
esac

GAME_PORT="${GAME_PORT:-34197}"
RCON_PORT="${RCON_PORT:-27015}"
RCON_PASS="${RCON_PASS:-caludeagent}"

mkdir -p "$SRV/mods" "$SRV/saves"

cat > "$SRV/config.ini" <<EOF
[path]
read-data=$READ_DATA
write-data=$SRV
EOF

cat > "$SRV/server-settings.json" <<'EOF'
{
  "name": "planning-agent dev",
  "description": "Local dev server for the Claude agent mod",
  "visibility": { "public": false, "lan": true },
  "require_user_verification": false,
  "max_players": 8,
  "game_password": "",
  "auto_pause": false
}
EOF

# The live world seeds from saves/starter.zip when present (a copy of the
# user's starter map); otherwise a fresh world is generated.
if [ ! -f "$SRV/saves/world.zip" ]; then
  if [ -f "$SRV/saves/starter.zip" ]; then
    echo "seeding world from starter map…"
    cp "$SRV/saves/starter.zip" "$SRV/saves/world.zip"
  else
    echo "creating world…"
    "$FACTORIO_BIN" --config "$SRV/config.ini" --mod-directory "$SRV/mods" \
      --create "$SRV/saves/world.zip" > "$SRV/create.log" 2>&1
  fi
fi

"$FACTORIO_BIN" --config "$SRV/config.ini" --mod-directory "$SRV/mods" \
  --start-server "$SRV/saves/world.zip" \
  --server-settings "$SRV/server-settings.json" \
  --port "$GAME_PORT" --rcon-port "$RCON_PORT" --rcon-password "$RCON_PASS" \
  > "$SRV/server.log" 2>&1 &
SERVER_PID=$!
echo "$SERVER_PID" > "$SRV/server.pid"

for i in $(seq 1 120); do
  if grep -q "Starting RCON interface" "$SRV/server.log" 2>/dev/null; then break; fi
  if ! kill -0 "$SERVER_PID" 2>/dev/null; then
    echo "server failed to start:" >&2
    tail -30 "$SRV/server.log" >&2
    exit 1
  fi
  sleep 0.5
done
grep -q "Starting RCON interface" "$SRV/server.log" || { echo "RCON never came up" >&2; exit 1; }
echo "server up (pid $SERVER_PID, game :$GAME_PORT, rcon :$RCON_PORT)."
