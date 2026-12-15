#!/usr/bin/env bash
# Retakes the README's screenshots: starts an isolated development server,
# fills it with made-up demo data, photographs its pages and writes WebP
# files to docs/screenshots/. Everything it starts is stopped at the end.
#
#   dev/screenshots/run.sh              all of them
#   dev/screenshots/run.sh session      one of them, by name
#
# See dev/screenshots/README.md for the settings it takes.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
OUT=${SCREENSHOTS_OUT:-$ROOT/docs/screenshots}

# A short path, because Unix socket paths are limited to about 100 bytes.
SCREENSHOTS_RUN_DIR=$(mktemp -d "${TMPDIR:-/tmp}/joseph-shots.XXXXXX")
export SCREENSHOTS_RUN_DIR
# shellcheck source=env.sh
. "$HERE/env.sh"

if ss -ltn 2>/dev/null | grep -q ":$PORT "; then
  echo "Port $PORT is in use. Set SCREENSHOTS_PORT to a free one." >&2
  exit 1
fi

server_pid=""

cleanup() {
  # Stop only what this run started: the process listening on our port and
  # our own tmux server. Never pkill by name.
  local pid
  pid=$(ss -ltnpH "sport = :$PORT" 2>/dev/null | grep -o 'pid=[0-9]*' | head -1 | cut -d= -f2 || true)
  [ -n "$pid" ] && kill "$pid" 2>/dev/null || true
  [ -n "$server_pid" ] && kill "$server_pid" 2>/dev/null || true
  tmux -L joseph-dev kill-server 2>/dev/null || true
  if [ -n "${SCREENSHOTS_KEEP:-}" ]; then
    echo "Kept $SCREENSHOTS_RUN_DIR"
  else
    rm -rf "$SCREENSHOTS_RUN_DIR"
  fi
}
trap cleanup EXIT

# The browser driver: playwright-core, installed next to this script once.
if [ ! -d "$HERE/node_modules/playwright-core" ]; then
  echo "Installing playwright-core in $HERE/node_modules"
  npm install --silent --no-audit --no-fund --prefix "$HERE" >/dev/null
fi

# The WebP encoder: cwebp from libwebp, or Nix's copy when it is not on the PATH.
if [ -z "${CWEBP:-}" ]; then
  if command -v cwebp >/dev/null; then
    CWEBP=cwebp
  elif command -v nix >/dev/null; then
    CWEBP="nix shell nixpkgs#libwebp -c cwebp"
  else
    echo "cwebp not found. Install libwebp or set CWEBP." >&2
    exit 1
  fi
fi

cd "$ROOT"

# run.sh charts photographs widgets that only it seeds.
if [ "${1:-}" = charts ]; then export WIDGETS_CHARTS=1; fi
# run.sh images photographs widgets with pictures, which only it seeds.
if [ "${1:-}" = images ]; then export WIDGETS_IMAGES=1; fi
# run.sh bars photographs bars nodes, which only it seeds.
if [ "${1:-}" = bars ]; then export WIDGETS_BARS=1; fi
# run.sh tabs photographs a widget with tabs, which only it seeds.
if [ "${1:-}" = tabs ]; then export WIDGETS_TABS=1; fi
# run.sh paging needs more tasks than one page holds.
if [ "${1:-}" = paging ]; then export SEED_PAGING=1; fi
# run.sh pager photographs the pager on the middle of three pages.
if [ "${1:-}" = pager ]; then export SEED_PAGER=${SEED_PAGER:-blue}; fi

echo "Preparing the database in $SCREENSHOTS_RUN_DIR"
mix ecto.create --quiet >/dev/null
mix ecto.migrate --quiet >/dev/null
mix run "$HERE/seed.exs" >"$SCREENSHOTS_RUN_DIR/seed.log" 2>&1 || {
  tail -40 "$SCREENSHOTS_RUN_DIR/seed.log" >&2
  exit 1
}
# shellcheck disable=SC1091
. "$SCREENSHOTS_RUN_DIR/ids.env"

# The running task's terminal: a tmux session under the name the server
# gives it, showing a mock Claude Code screen. With it alive the server
# keeps the task running when it boots.
tmux -L joseph-dev new-session -d -s "joseph-$PRICING_ID" -x 140 -y 40 "$HERE/mock-agent.sh"
# run.sh topics sends a message to Joseph, whose session fails when its
# agent is not there, so Joseph gets a mock terminal too.
if [ "${1:-}" = topics ] || [ "${1:-}" = motion ] || [ "${1:-}" = scroll-end ]; then
  tmux -L joseph-dev new-session -d -s "joseph-$COORDINATOR_ID" -x 140 -y 40 "$HERE/mock-agent.sh"
fi

# run.sh pager seeds running tasks too, each with a terminal of its own.
if [ -f "$SCREENSHOTS_RUN_DIR/running.txt" ]; then
  while read -r running_id; do
    [ -n "$running_id" ] && tmux -L joseph-dev new-session -d -s "joseph-$running_id" -x 140 -y 40 "$HERE/mock-agent.sh"
  done <"$SCREENSHOTS_RUN_DIR/running.txt"
fi

echo "Starting the server on port $PORT"
if [ "${1:-}" = motion ] || [ "${1:-}" = tabs ] || [ "${1:-}" = scroll-end ]; then
  # run.sh motion changes tasks while it records, and run.sh tabs changes a
  # widget's data while a tab is chosen, so the server is a named node that
  # only this machine can reach, with a cookie made for the run.
  CONTROL_NODE="shots$PORT@localhost"
  CONTROL_COOKIE=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')
  export CONTROL_NODE CONTROL_COOKIE
  elixir --sname "$CONTROL_NODE" --cookie "$CONTROL_COOKIE" \
    --erl "-kernel inet_dist_use_interface {127,0,0,1}" \
    -S mix phx.server >"$SCREENSHOTS_RUN_DIR/server.log" 2>&1 &
else
  mix phx.server >"$SCREENSHOTS_RUN_DIR/server.log" 2>&1 &
fi
server_pid=$!

for _ in $(seq 1 90); do
  curl -sf -o /dev/null "http://localhost:$PORT/health" && break
  sleep 1
done
curl -sf -o /dev/null "http://localhost:$PORT/health" || {
  tail -40 "$SCREENSHOTS_RUN_DIR/server.log" >&2
  exit 1
}

LOGIN_URL=$(bin/joseph login 2>&1 | grep -o "http://localhost:$PORT/[^ ]*" | head -1)
[ -n "$LOGIN_URL" ] || { echo "No login link from bin/joseph login" >&2; exit 1; }

# run.sh motion records videos and frames of the task list's and the
# conversation's motion (MOTION_ONLY=tasks or messages for one of them) into
# MOTION_OUT (by default the run's folder, kept with SCREENSHOTS_KEEP=1),
# and nothing goes to docs/screenshots.
if [ "${1:-}" = motion ]; then
  MOTION_OUT=${MOTION_OUT:-$SCREENSHOTS_RUN_DIR/motion}
  BASE_URL="http://localhost:$PORT" LOGIN_URL="$LOGIN_URL" MOTION_OUT="$MOTION_OUT" \
    node "$HERE/motion.mjs"
  exit 0
fi

# run.sh scroll-end sends messages of several kinds and checks that the
# conversation ends at its very end after each, recording videos into
# MOTION_OUT as run.sh motion does.
if [ "${1:-}" = scroll-end ]; then
  MOTION_OUT=${MOTION_OUT:-$SCREENSHOTS_RUN_DIR/motion}
  BASE_URL="http://localhost:$PORT" LOGIN_URL="$LOGIN_URL" MOTION_OUT="$MOTION_OUT" \
    COORDINATOR_ID="$COORDINATOR_ID" FILES_DIR="$JOSEPH_FILES_DIR" \
    node "$HERE/scroll_end.mjs"
  exit $?
fi

mkdir -p "$SCREENSHOTS_RUN_DIR/raw" "$OUT"
BASE_URL="http://localhost:$PORT" LOGIN_URL="$LOGIN_URL" PRICING_ID="$PRICING_ID" \
  RAW_DIR="$SCREENSHOTS_RUN_DIR/raw" FILES_DIR="$JOSEPH_FILES_DIR" \
  node "$HERE/shots.mjs" "$@"

# Desktop pages at their own size; the phone's 2x pictures at 585 pixels wide.
for png in "$SCREENSHOTS_RUN_DIR"/raw/*.png; do
  name=$(basename "$png" .png)
  case "$name" in
    phone*) $CWEBP -quiet -q 85 -m 6 -resize 585 0 "$png" -o "$OUT/$name.webp" ;;
    *) $CWEBP -quiet -q 88 -m 6 "$png" -o "$OUT/$name.webp" ;;
  esac
  echo "Wrote $OUT/$name.webp"
done
