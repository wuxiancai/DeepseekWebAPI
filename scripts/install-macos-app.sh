#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/dist/DeepseekWebAPI.app"
DEST="$HOME/Applications/DeepseekWebAPI.app"
if [[ ! -d "$APP" ]]; then npm --prefix "$ROOT" run build:macos; fi
mkdir -p "$HOME/Applications"
# Quit the old menu-bar instance before replacing its bundle. Its termination
# handler drains and stops the API child, preventing an orphan from retaining
# the port and continuing to serve an old account's in-memory credentials.
if pgrep -x "FreeDeepseekAPI" >/dev/null 2>&1 || pgrep -x "DeepseekWebAPI" >/dev/null 2>&1; then
  osascript -e 'tell application id "com.freedeepseek.api" to quit' >/dev/null 2>&1 || true
  for _ in $(seq 1 120); do
    if ! pgrep -x "FreeDeepseekAPI" >/dev/null 2>&1 && ! pgrep -x "DeepseekWebAPI" >/dev/null 2>&1; then break; fi
    sleep 0.1
  done
  if pgrep -x "FreeDeepseekAPI" >/dev/null 2>&1 || pgrep -x "DeepseekWebAPI" >/dev/null 2>&1; then
    echo "The existing DeepseekWebAPI app did not quit cleanly; refusing to replace it." >&2
    exit 1
  fi
fi
rm -rf "$DEST"
ditto "$APP" "$DEST"
open "$DEST"
echo "Installed and opened: $DEST"
