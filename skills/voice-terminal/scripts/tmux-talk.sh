#!/usr/bin/env bash
# Launched by tmux Ctrl+G popup: records voice, transcribes, and types the result into the active pane.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TARGET_PANE="${1:-}"
TRANSCRIPT="$(python3 "$SCRIPT_DIR/listen.py")"
if [ -n "$TRANSCRIPT" ] && [ -n "$TARGET_PANE" ] && command -v tmux >/dev/null 2>&1; then
  tmux send-keys -t "$TARGET_PANE" -l -- "$TRANSCRIPT"
fi
