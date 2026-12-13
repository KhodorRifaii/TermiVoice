# voice-terminal zsh widget: puts a tiny 🎙 icon on the prompt line
# and binds Ctrl+G to dictate directly into your live command line.

_VOICE_TERMINAL_DIR="${0:A:h}"

_voice_terminal_widget() {
  local transcript
  # Give the 1-line listener full terminal control on /dev/tty
  transcript="$(python3 "$_VOICE_TERMINAL_DIR/listen.py" --silence 5.0 </dev/tty)"
  if [[ -n "$transcript" ]]; then
    if [[ -n "$LBUFFER" && "${LBUFFER[-1]}" != " " ]]; then
      LBUFFER+=" "
    fi
    LBUFFER+="$transcript"
  fi
  zle reset-prompt
}

zle -N _voice_terminal_widget
bindkey '^G' _voice_terminal_widget

# Show a minimal 🎙 icon on the right side of the prompt line (avoid duplicating)
if [[ "${RPROMPT:-}" != *"🎙"* ]]; then
  RPROMPT="${RPROMPT:+${RPROMPT} }%F{244}🎙%f"
fi
