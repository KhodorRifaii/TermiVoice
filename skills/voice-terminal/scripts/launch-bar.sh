#!/usr/bin/env bash
# Compiles (once) and launches the native macOS floating voice pill bar.
set -euo pipefail

if [ "$(uname -s)" != "Darwin" ]; then
  echo "voice-terminal: floating pill bar is macOS-only (use Ctrl+G in tmux/zsh on Linux)." >&2
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$SCRIPT_DIR/VoiceBar.swift"
CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/voice-terminal"
BIN="$CACHE_DIR/voice-bar"
mkdir -p "$CACHE_DIR"

# Recompile only if binary doesn't exist or source is newer
if [ ! -x "$BIN" ] || [ "$SRC" -nt "$BIN" ]; then
  if ! command -v swiftc >/dev/null 2>&1; then
    echo "voice-terminal: swiftc not found. Install Xcode Command Line Tools: xcode-select --install" >&2
    exit 2
  fi
  echo "Building native macOS floating voice bar..." >&2
  swiftc -O -framework AppKit -framework SwiftUI "$SRC" -o "$BIN"
fi

# Avoid duplicate instances
pkill -f "$BIN" 2>/dev/null || true
nohup "$BIN" "$SCRIPT_DIR/listen.py" >/dev/null 2>&1 &
echo "✓ Floating voice bar launched."
