#!/usr/bin/env bash
# Setup helper for voice-terminal skill.
# Usage:
#   setup.sh [--check] [--model base|small|large-v3-turbo] [--bar]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/voice-terminal"
MODEL_CHOICE="base"
CHECK_ONLY=0
INSTALL_BAR=0

while [ $# -gt 0 ]; do
  case "$1" in
    --check) CHECK_ONLY=1 ;;
    --bar) INSTALL_BAR=1 ;;
    --model)
      shift
      MODEL_CHOICE="${1:-base}"
      ;;
    -h|--help)
      echo "Usage: setup.sh [--check] [--model base|small|large-v3-turbo] [--bar]"
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 2
      ;;
  esac
  shift
done

find_existing_model() {
  if [ -n "${VOICE_TERMINAL_MODEL:-}" ] && [ -f "$VOICE_TERMINAL_MODEL" ]; then
    echo "$VOICE_TERMINAL_MODEL"
    return 0
  fi
  for dir in \
    "$CACHE_DIR" \
    "$HOME/Documents/Jarvis/models" \
    "$HOME/.local/share/whisper" \
    "/opt/homebrew/share/whisper-cpp/models" \
    "/usr/local/share/whisper-cpp/models"; do
    if [ -d "$dir" ]; then
      found="$(find "$dir" -maxdepth 1 -name 'ggml-*.bin' 2>/dev/null | head -n 1 || true)"
      if [ -n "$found" ]; then
        echo "$found"
        return 0
      fi
    fi
  done
  return 1
}

echo "🎙  voice-terminal setup"
echo "────────────────────────"

MISSING=0

if command -v python3 >/dev/null 2>&1; then
  echo "✓ python3:     $(command -v python3)"
else
  echo "✗ python3:     missing"
  MISSING=1
fi

if command -v ffmpeg >/dev/null 2>&1; then
  echo "✓ ffmpeg:      $(command -v ffmpeg)"
else
  echo "✗ ffmpeg:      missing"
  if [ "$CHECK_ONLY" -eq 0 ] && command -v brew >/dev/null 2>&1; then
    echo "  → Installing ffmpeg via Homebrew..."
    brew install ffmpeg
  else
    echo "  → Install with: brew install ffmpeg (macOS) or sudo apt install ffmpeg (Linux)"
    MISSING=1
  fi
fi

WHISPER_BIN=""
for b in whisper-cli whisper-cpp main; do
  if command -v "$b" >/dev/null 2>&1; then
    WHISPER_BIN="$(command -v "$b")"
    break
  fi
done

if [ -n "$WHISPER_BIN" ]; then
  echo "✓ whisper-cli: $WHISPER_BIN"
else
  echo "✗ whisper-cli: missing"
  if [ "$CHECK_ONLY" -eq 0 ] && command -v brew >/dev/null 2>&1; then
    echo "  → Installing whisper-cpp via Homebrew..."
    brew install whisper-cpp
  else
    echo "  → Install with: brew install whisper-cpp (macOS) or build github.com/ggml-org/whisper.cpp"
    MISSING=1
  fi
fi

EXISTING_MODEL="$(find_existing_model || true)"
if [ -n "$EXISTING_MODEL" ]; then
  echo "✓ model:       $EXISTING_MODEL"
else
  echo "✗ model:       no ggml-*.bin found"
  if [ "$CHECK_ONLY" -eq 0 ]; then
    mkdir -p "$CACHE_DIR"
    case "$MODEL_CHOICE" in
      base)           FILE="ggml-base.bin" ;;
      small)          FILE="ggml-small.bin" ;;
      large-v3-turbo) FILE="ggml-large-v3-turbo-q5_0.bin" ;;
      *)              FILE="ggml-base.bin" ;;
    esac
    URL="https://huggingface.co/ggerganov/whisper.cpp/resolve/main/$FILE"
    echo "  → Downloading $FILE to $CACHE_DIR..."
    curl -fL --progress-bar "$URL" -o "$CACHE_DIR/$FILE"
    echo "✓ model:       $CACHE_DIR/$FILE"
  else
    echo "  → Run setup.sh (without --check) to download a local Whisper model."
    MISSING=1
  fi
fi

if [ "$INSTALL_BAR" -eq 1 ]; then
  TMUX_CONF="$HOME/.tmux.conf"
  BAR_SCRIPT="$SCRIPT_DIR/bar-status.sh"
  TMUX_TALK="$SCRIPT_DIR/tmux-talk.sh"
  ZSH_WIDGET="$SCRIPT_DIR/voice-terminal.zsh"
  ZSHRC="$HOME/.zshrc"
  MARKER_START="# >>> voice-terminal >>>"
  MARKER_END="# <<< voice-terminal <<<"

  if [ -f "$TMUX_CONF" ] && grep -qF "$MARKER_START" "$TMUX_CONF"; then
    echo "✓ tmux bar:    already configured in $TMUX_CONF"
  else
    if [ "$(uname -s)" = "Darwin" ]; then
      BIND_CMD="run-shell -b \"bash '$TMUX_TALK' '#{pane_id}'\""
    else
      BIND_CMD="display-popup -E -b rounded -S \"fg=#30363d\" -s \"bg=#161b22\" -x 0 -y S -w 100% -h 3 \"bash '$TMUX_TALK' '#{pane_id}'\""
    fi
    cat >> "$TMUX_CONF" <<EOF

$MARKER_START
set -g mouse on
set -g status-interval 1
set -g status-right-length 40
set -g status-right " #($BAR_SCRIPT) Ctrl+G │ %H:%M "
bind-key -n C-g $BIND_CMD
bind-key -T root MouseDown1StatusRight $BIND_CMD
$MARKER_END
EOF
    echo "✓ tmux bar:    added 🎙 icon + Ctrl+G / click trigger to $TMUX_CONF"
  fi

  if [ -n "${TMUX:-}" ] && command -v tmux >/dev/null 2>&1; then
    tmux source-file "$TMUX_CONF" 2>/dev/null || true
    echo "✓ tmux:        reloaded config"
  fi

  if [ -f "$ZSHRC" ] && grep -qF "$MARKER_START" "$ZSHRC"; then
    echo "✓ zsh prompt:  already configured in $ZSHRC"
  else
    cat >> "$ZSHRC" <<EOF

$MARKER_START
[ -f "$ZSH_WIDGET" ] && source "$ZSH_WIDGET"
$MARKER_END
EOF
    echo "✓ zsh prompt:  added 🎙 prompt icon + Ctrl+G inline dictation to $ZSHRC"
  fi
fi

if [ "$CHECK_ONLY" -eq 1 ] && [ "$MISSING" -ne 0 ]; then
  exit 1
fi

echo "────────────────────────"
echo "Ready! Run: python3 '$SCRIPT_DIR/listen.py'"
