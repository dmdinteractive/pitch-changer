#!/bin/bash
# Serves Voice Swap locally and opens it in Google Chrome. Close this window to stop.
cd "$(dirname "$0")"
PORT=8765
if ! curl -s -o /dev/null "http://localhost:$PORT/"; then
  python3 -m http.server $PORT --bind 127.0.0.1 >/dev/null 2>&1 &
  SERVER=$!
  trap 'kill $SERVER 2>/dev/null' EXIT
  sleep 1
fi
open -a "Google Chrome" "http://localhost:$PORT/"
echo "Voice Swap is running at http://localhost:$PORT  (close this window to stop)"
wait
