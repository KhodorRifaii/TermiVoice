#!/usr/bin/env bash
# Triggered by Ctrl+G or clicking 🎙 in the tmux status bar.
# On macOS: toggles the native TermiVoice.app floating pill bar (same as Cmd+T).
# On Linux: runs listen.py inside tmux and types the transcript into the active pane.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TARGET_PANE="${1:-}"

if [ "$(uname -s)" = "Darwin" ]; then
  if pgrep -f "TermiVoice.app/Contents/MacOS/TermiVoice" >/dev/null 2>&1; then
    pkill -USR2 -f "TermiVoice.app/Contents/MacOS/TermiVoice" 2>/dev/null || true
  else
    bash "$SCRIPT_DIR/launch-bar.sh" >/dev/null 2>&1
  fi
  exit 0
fi

TRANSCRIPT="$(python3 "$SCRIPT_DIR/listen.py")"
if [ -n "$TRANSCRIPT" ] && [ -n "$TARGET_PANE" ] && command -v tmux >/dev/null 2>&1; then
  tmux send-keys -t "$TARGET_PANE" -l -- "$TRANSCRIPT"
fi
