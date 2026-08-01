#!/bin/bash
# Launch the Open Apollo web console.
#
# Starts whatever is not already running -- the mixer daemon and the web
# frontend -- then opens a browser at it. Safe to run repeatedly: each piece is
# started only if its port is free, so a second launch just opens another tab.
#
# Neither service needs root. /dev/ua_apollo0 is world-accessible, and the
# frontend binds to loopback only.
#
#   open-apollo-console.sh              dev server (hot reload), the default
#   open-apollo-console.sh --built      serve the production build instead
#   open-apollo-console.sh --no-browser start the services, open nothing

set -uo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
DAEMON_PORT=4710
WS_PORT=4721
WEB_PORT=5173
URL="http://127.0.0.1:$WEB_PORT"

LOG_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/open-apollo"
mkdir -p "$LOG_DIR"

MODE="dev"
OPEN_BROWSER=1
for arg in "$@"; do
    case "$arg" in
        --built)      MODE="built" ;;
        --no-browser) OPEN_BROWSER=0 ;;
        -h|--help)    sed -n '2,14p' "$0" | sed 's/^# \?//'; exit 0 ;;
    esac
done

port_busy() { ss -ltn 2>/dev/null | grep -q ":$1[[:space:]]"; }

notify() {
    # Desktop notification when launched from the menu, where stderr is unseen.
    command -v notify-send >/dev/null 2>&1 && \
        notify-send -a "Open Apollo" "$1" "${2:-}" 2>/dev/null
    echo "[open-apollo] $1${2:+ — $2}"
}

# ── Mixer daemon ──
if port_busy "$DAEMON_PORT"; then
    echo "[open-apollo] daemon already running on $DAEMON_PORT"
else
    if [ ! -e /dev/ua_apollo0 ]; then
        notify "Apollo not found" "/dev/ua_apollo0 is missing — is the unit powered on and the driver loaded?"
        exit 1
    fi
    echo "[open-apollo] starting mixer daemon..."
    ( cd "$REPO/mixer-engine" && \
      setsid python3 ua_mixer_daemon.py >"$LOG_DIR/daemon.log" 2>&1 < /dev/null & )
    for _ in $(seq 1 20); do
        port_busy "$DAEMON_PORT" && break
        sleep 0.5
    done
    if ! port_busy "$DAEMON_PORT"; then
        notify "Mixer daemon failed to start" "See $LOG_DIR/daemon.log"
        exit 1
    fi
fi

# ── Web frontend ──
if port_busy "$WEB_PORT"; then
    echo "[open-apollo] web console already serving on $WEB_PORT"
else
    cd "$REPO/console-web" || exit 1
    if [ ! -d node_modules ]; then
        notify "Console dependencies missing" "Run: npm install --prefix $REPO/console-web"
        exit 1
    fi
    if [ "$MODE" = "built" ]; then
        echo "[open-apollo] building console..."
        npx vite build >"$LOG_DIR/build.log" 2>&1 || {
            notify "Console build failed" "See $LOG_DIR/build.log"; exit 1; }
        setsid npx vite preview --host 127.0.0.1 --port "$WEB_PORT" \
            >"$LOG_DIR/web.log" 2>&1 < /dev/null &
    else
        setsid npx vite --host 127.0.0.1 --port "$WEB_PORT" \
            >"$LOG_DIR/web.log" 2>&1 < /dev/null &
    fi
    for _ in $(seq 1 40); do
        port_busy "$WEB_PORT" && break
        sleep 0.5
    done
    if ! port_busy "$WEB_PORT"; then
        notify "Web console failed to start" "See $LOG_DIR/web.log"
        exit 1
    fi
fi

# The console does not auto-connect; it reads a saved target from localStorage
# and otherwise defaults to localhost:4721. Nothing to pass on the URL.
[ "$OPEN_BROWSER" -eq 1 ] && xdg-open "$URL" >/dev/null 2>&1

echo "[open-apollo] ready — daemon :$DAEMON_PORT/:$WS_PORT, console $URL"
