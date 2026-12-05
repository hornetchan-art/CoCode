#!/usr/bin/env bash
# Lets CoCode tasks on your VPS drive Chrome on this Mac.
#
#   ./cocode-mac-bridge.sh user@your-vps            (add -p 2222 etc. after it if needed)
#
# 1. Opens Chrome with a separate "CoCode" profile and the DevTools port on
#    127.0.0.1:9333. Chrome doesn't allow DevTools on your everyday profile,
#    so log in to the sites you need once in this window; it remembers them.
# 2. Forwards that port to 127.0.0.1:9333 on the VPS over SSH. Only processes
#    on the VPS can reach it; nothing is opened to the internet.
#
# Keep this running while a task uses "My Mac's Chrome". Ctrl-C stops it.
# Anything that can reach this port controls the CoCode Chrome window, so
# don't run it against a VPS you share with other people.
set -euo pipefail

PORT=9333
PROFILE="$HOME/Library/Application Support/CoCode/Chrome"
CHROME="/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"

if [[ $# -lt 1 ]]; then
  echo "usage: $0 user@vps [extra ssh options]" >&2
  exit 2
fi
[[ -x "$CHROME" ]] || { echo "Google Chrome not found in /Applications." >&2; exit 1; }

mkdir -p "$PROFILE"
if ! curl -fs "http://127.0.0.1:$PORT/json/version" >/dev/null; then
  echo "Starting Chrome (CoCode profile)..."
  "$CHROME" --user-data-dir="$PROFILE" --remote-debugging-port=$PORT \
    --remote-debugging-address=127.0.0.1 --no-first-run --no-default-browser-check \
    >/dev/null 2>&1 &
  for _ in $(seq 1 40); do
    curl -fs "http://127.0.0.1:$PORT/json/version" >/dev/null && break
    sleep 0.5
  done
fi
curl -fs "http://127.0.0.1:$PORT/json/version" >/dev/null || { echo "Chrome's DevTools port didn't open." >&2; exit 1; }

echo "Forwarding Chrome to $1 (127.0.0.1:$PORT). Keep this window open."
while true; do
  ssh -N -o ExitOnForwardFailure=yes -o ServerAliveInterval=30 -o ServerAliveCountMax=3 \
    -R 127.0.0.1:$PORT:127.0.0.1:$PORT "$@" || true
  echo "Connection dropped; reconnecting in 5 seconds (Ctrl-C to stop)."
  sleep 5
done
