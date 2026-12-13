# TermiVoice (`voice-terminal`)

Talk directly to your AI coding agent inside the terminal — 100% local, free, private, and multilingual (English, Arabic, and 90+ languages via `whisper.cpp`).

Works with **Claude Code**, **Antigravity**, **Codex**, **Cursor**, and any agent that supports the [Agent Skills](https://skills.sh) standard.

## What it looks like

```
❯ /talk
● 🎙  ▁▃▆█▄▂  Listening… (5s silence · Enter to stop)
◌ ✦  Transcribing…
✓ "Refactor the auth middleware and add unit tests"
```

- **Minimal 1-line terminal UI** — no raw `ffmpeg` or `whisper` log spam.
- **Live audio level meter** — smooth pulsing dot and real-time waveform bars.
- **Auto-stops after 5 seconds of silence** (or press `Enter` to finish immediately, `Ctrl+C` to cancel).
- **Optional persistent `🎙` bar icon & hotkey** — tiny mic badge in your `tmux` status bar (`🎙` idle → `🔴 🎙` recording) + `Ctrl+G` shortcut.
- **100% local & offline** — uses `ffmpeg` + `whisper-cli` (`whisper.cpp`). No API keys or cloud upload.

## Install

```bash
npx skills add KhodorRifaii/TermiVoice
```

Then run the one-time local setup:

```bash
bash ~/.agents/skills/voice-terminal/scripts/setup.sh
```

Want the persistent `🎙` icon in your `tmux`/`zsh` bar + `Ctrl+G` rounded bottom overlay?

```bash
bash ~/.agents/skills/voice-terminal/scripts/setup.sh --bar
```

On **macOS**, want the **clickable floating rounded pill bar** (with live text preview, clickable mic/stop, and send button)?

```bash
bash ~/.agents/skills/voice-terminal/scripts/launch-bar.sh
```

## Usage

Inside Claude Code, Antigravity, or any skills-compatible agent, just say:
- `/talk`
- "listen to me"
- "voice input"

Or run the listener directly in any terminal:

```bash
python3 ~/.agents/skills/voice-terminal/scripts/listen.py
```

### Options

| Flag | Default | Description |
|---|---|---|
| `--silence <sec>` | `5.0` | Stop automatically after N seconds of silence |
| `--lang <code>` | `auto` | Language code (`auto`, `en`, `ar`, etc.) |
| `--model <path>` | auto-detected | Path to a `ggml-*.bin` Whisper model |
| `--threshold <rms>` | `0.012` | Speech detection sensitivity (`0.0`–`1.0`) |
| `--device <id>` | auto (`:0` macOS / `default` Linux) | Audio input device |
| `--no-ui` | off | Suppress ANSI UI on stderr (stdout still gets transcript) |

## Requirements

- **macOS** or **Linux**
- `python3` (3.8+, stdlib only — zero pip packages required)
- `ffmpeg`
- `whisper-cli` (`brew install whisper-cpp` on macOS) + a GGML Whisper model (`setup.sh` handles this automatically)

## License

MIT
