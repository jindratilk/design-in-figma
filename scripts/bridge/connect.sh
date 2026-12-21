#!/bin/bash
# Connect the bridge to a Figma file in the bridge's own Chrome window.
#
#   connect.sh <figma file url | new>
#
# The bridge keeps a Chrome of its own: a separate profile, started behind the window the
# user is working in and driven over the DevTools protocol. It never touches the user's
# browser, takes no keyboard focus and needs no Accessibility permission. The user logs in
# to Figma in that window once; the login stays in the profile for every project.
# It starts the local server, opens the file in a background window and starts
# scripts/bridge/agent.js in it. "new" opens a new draft. Without Chrome or Node 22+ the script
# prints the loader line for a person to paste into their own browser console.
#
# Environment: FIGMA_BRIDGE_DIR, FIGMA_BRIDGE_PORT, FIGMA_BRIDGE_CH (see run.sh),
#              FIGMA_BRIDGE_PROFILE (Chrome profile directory, default ~/.figma-bridge/chrome),
#              FIGMA_BRIDGE_CDP_PORT (DevTools port of that Chrome, default 48799),
#              FIGMA_BRIDGE_CHROME (macOS app name or a binary, default Google Chrome),
#              FIGMA_BRIDGE_LOAD_WAIT (seconds to let the file load, default 60).
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
DIR="${FIGMA_BRIDGE_DIR:-$PWD/.figma-bridge}"
PORT="${FIGMA_BRIDGE_PORT:-48765}"
CH="${FIGMA_BRIDGE_CH:-main}"
PROFILE="${FIGMA_BRIDGE_PROFILE:-$HOME/.figma-bridge/chrome}"
CDP="${FIGMA_BRIDGE_CDP_PORT:-48799}"
URL="${1:-}"
[ -n "$URL" ] || { sed -n 2,18p "$0"; exit 2; }
[ "$URL" = new ] && URL="https://www.figma.com/design/new"
mkdir -p "$DIR/out"
if ! curl -s -o /dev/null --max-time 2 "http://127.0.0.1:$PORT/agent.js"; then
  nohup python3 "$HERE/server.py" --port "$PORT" --dir "$DIR" >"$DIR/server.log" 2>&1 &
  sleep 1
fi
LOADER="window.__fb={port:$PORT,ch:'$CH'};fetch('http://127.0.0.1:$PORT/agent.js').then(r=>r.text()).then(t=>(0,eval)(t))"
rm -f "$DIR/out/hello-$CH.json"

wait_hello() {
  for _ in $(seq 1 $(( $1 * 2 ))); do
    [ -f "$DIR/out/hello-$CH.json" ] && { cat "$DIR/out/hello-$CH.json"; echo; return 0; }
    sleep 0.5
  done
  return 1
}

chrome_up() { curl -s -o /dev/null --max-time 2 "http://127.0.0.1:$CDP/json/version"; }
start_chrome() {
  # Hyprland focuses every new window. A rule for the bridge's own window class stops that;
  # a config reload drops it, so it is added on every run.
  [ -z "${HYPRLAND_INSTANCE_SIGNATURE:-}" ] ||
    hyprctl eval 'hl.window_rule({ name = "figma-bridge", match = { class = "^figma-bridge$" }, no_initial_focus = true })' >/dev/null 2>&1
  chrome_up && return 0
  mkdir -p "$PROFILE"
  # Memory Saver puts a background tab to sleep, and the agent with it.
  [ -f "$PROFILE/Local State" ] || echo '{"performance_tuning":{"high_efficiency_mode":{"state":0}}}' >"$PROFILE/Local State"
  set -- --user-data-dir="$PROFILE" --remote-debugging-port="$CDP" --no-first-run --no-default-browser-check \
    --disable-search-engine-choice-screen --disable-background-timer-throttling --disable-renderer-backgrounding \
    --disable-backgrounding-occluded-windows --no-startup-window
  if [ "$(uname)" = Darwin ]; then
    # -g: do not bring it to the front. -n: a second instance beside the user's own Chrome.
    # --no-startup-window: a window Chrome opens at launch takes the focus for a moment
    # even with -g; cdp.mjs opens the window instead, in the background.
    open -g -n -a "${FIGMA_BRIDGE_CHROME:-Google Chrome}" --args "$@" 2>/dev/null || return 1
  else
    BIN="${FIGMA_BRIDGE_CHROME:-$(command -v google-chrome chromium chromium-browser 2>/dev/null | head -1)}"
    [ -n "$BIN" ] || return 1
    nohup "$BIN" --class=figma-bridge "$@" >/dev/null 2>&1 &
  fi
  for _ in $(seq 1 40); do chrome_up && return 0; sleep 0.5; done
  return 1
}

# cdp.mjs needs the WebSocket built into Node 22 and newer.
if node -e 'process.exit(typeof WebSocket === "function" ? 0 : 1)' 2>/dev/null && start_chrome; then
  node "$HERE/cdp.mjs" "$CDP" "$URL" "$LOADER" || exit $?
  wait_hello 20 && exit 0
  echo "connect.sh: the agent started in the tab but did not reach the local server (see $DIR/server.log)." >&2
  exit 1
fi

echo "Open $URL in a browser that is logged in to Figma, open the JavaScript console and run:"
echo
echo "  $LOADER"
echo
echo "Waiting for the tab to answer (5 minutes)..."
wait_hello 300 && exit 0
echo "connect.sh: the tab did not answer." >&2; exit 1
