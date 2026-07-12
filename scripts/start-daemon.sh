#!/usr/bin/env bash
# (Re)start the agent daemon against the local dev server — safe while the
# game and server keep running. Kills any previous daemon (pidfile first,
# then any stray `bun daemon.ts`), starts a fresh one detached, and writes
# server-data/daemon.pid. The in-game chat history persists (it lives in the
# game save); only the agent's conversation context resets.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRV="$ROOT/server-data"
RCON_PORT="${RCON_PORT:-27015}"
RCON_PASS="${RCON_PASS:-caludeagent}"

if [ -f "$SRV/daemon.pid" ] && kill -0 "$(cat "$SRV/daemon.pid")" 2>/dev/null; then
  kill "$(cat "$SRV/daemon.pid")" 2>/dev/null || true
fi
pkill -f "bun daemon.ts" 2>/dev/null || true
sleep 1

( cd "$ROOT/daemon" && bun install --silent )
# -u CLAUDE_EFFORT: shells that launch this script may carry the harness's own
# effort env var, which would override the daemon's --effort setting
# API_TIMEOUT_MS: make a hung streaming request error out (and get retried by
# the SDK) instead of dangling forever with no output
( cd "$ROOT/daemon" && exec env -u CLAUDE_EFFORT API_TIMEOUT_MS="${API_TIMEOUT_MS:-180000}" \
    RCON_HOST=127.0.0.1 RCON_PORT="$RCON_PORT" RCON_PASS="$RCON_PASS" \
    bun daemon.ts ) > "$SRV/daemon.log" 2>&1 &
echo "$!" > "$SRV/daemon.pid"
echo "daemon started (pid $(cat "$SRV/daemon.pid"), log: $SRV/daemon.log)."
