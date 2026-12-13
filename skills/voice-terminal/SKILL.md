---
name: voice-terminal
description: Use when the user wants to talk to the terminal by voice, dictate a prompt using their microphone, invoke /talk, or set up local voice-to-terminal transcription and the terminal mic bar icon.
---

# Voice Terminal

Local, offline speech-to-text for terminal AI agents using `ffmpeg` and `whisper-cli` (`whisper.cpp`). Supports English, Arabic, and 90+ languages with automatic language detection, a minimal 1-line terminal mic indicator, and 5-second silence auto-stop.

## When Invoked

1. **Locate the skill scripts directory** (`scripts/` next to this `SKILL.md`, typically `~/.agents/skills/voice-terminal/scripts` or `~/.claude/skills/voice-terminal/scripts`).
2. **If dependencies or credentials are missing** (first run or user asks to set up):
   - **macOS / Linux:** Run `bash <scripts>/setup.sh --check` first. If anything is missing, ask the user before installing packages or downloading a model, then run `bash <scripts>/setup.sh` (add `--bar` for tmux/zsh `🎙` bar + `Ctrl+G`, and `bash <scripts>/launch-bar.sh` on macOS for the native `Cmd+T` floating pill bar).
   - **Windows (Groq-only):** Run `powershell -ExecutionPolicy Bypass -File <scripts>\setup.ps1 -Check`. Windows uses Groq's free `whisper-large-v3` API (`GROQ_API_KEY` or `%USERPROFILE%\.config\termivoice\groq_key`) + `ffmpeg` (DirectShow) with no local `whisper.cpp` build required.
3. **To listen for a spoken prompt:**
   - Run:
     ```bash
     python3 <scripts>/listen.py --silence 5.0
     ```
     *(On Windows, use `python <scripts>\listen.py --silence 5.0`.)*
   - `stderr` renders the clean 1-line mic UI (`● 🎙` + live waveform bars → `◌ ✦ Transcribing…` → `✓ "<transcript>"`).
   - `stdout` returns **only** the plain transcribed text.
4. **Act on the transcript immediately:**
   - Treat the captured `stdout` text as the user's direct request — understand it and execute or answer it right away without asking "did you mean..." unless the transcript is clearly empty or garbled.
   - If `listen.py` exits with code `130` (cancelled) or `1` (no speech detected), inform the user briefly and wait.

## Options

- `--silence <seconds>`: auto-stop after silence (default `5.0`).
- `--lang <code>`: force language (e.g. `en`, `ar`); default `auto`.
- `--model <path>`: override GGML Whisper model path (otherwise auto-detected from `$VOICE_TERMINAL_MODEL`, `~/.cache/voice-terminal/`, or local Whisper model folders).
- `--threshold <rms>`: adjust mic sensitivity if background noise prevents auto-stop (default `0.012`; raise to `0.025` in noisy rooms).
- `--device <id>`: select audio input device (macOS default `:0`, Linux default `default`).

## Persistent Terminal Icon (`--bar`) & Floating macOS Pill Bar

When the user asks for the small `🎙` icon in their terminal bar or `Ctrl+G` inline voice hotkey:
- Run `bash <scripts>/setup.sh --bar`.
- In **tmux** (`~/.tmux.conf`): adds `bar-status.sh` (`🎙` idle / `🔴 🎙` recording) and binds `Ctrl+G` to a sleek **rounded dark bottom bar** (`tmux-talk.sh`) that stops on `Enter`/`Space` (or 5s silence) and types the transcript straight onto the active input line without sending.
- In **zsh** (`~/.zshrc`): sources `voice-terminal.zsh` to show `🎙` on the prompt line (`RPROMPT`) and bind `Ctrl+G` to dictate directly into the live command buffer.
- On **macOS**, when the user wants a **clickable floating pill bar** (rounded dark glass input bar with clickable `🎙` mic / `⏹` stop / `↑` send buttons): run `bash <scripts>/launch-bar.sh`. It compiles `VoiceBar.swift` once locally and floats over any terminal, sending confirmed prompts straight into the active tmux pane (or clipboard).
