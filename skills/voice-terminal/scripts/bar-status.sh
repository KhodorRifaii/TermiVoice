#!/usr/bin/env bash
# Outputs a tiny mic icon for tmux / terminal status bars.
# Idle: 🎙  |  Recording: 🔴 🎙
LOCKFILE="${VOICE_TERMINAL_LOCKFILE:-${XDG_CACHE_HOME:-$HOME/.cache}/voice-terminal/recording.pid}"
if [ -f "$LOCKFILE" ]; then
  PID="$(cat "$LOCKFILE" 2>/dev/null || true)"
  if [ -n "$PID" ] && kill -0 "$PID" 2>/dev/null; then
    printf '🔴 🎙'
    exit 0
  fi
  rm -f "$LOCKFILE" 2>/dev/null || true
fi
printf '🎙'
