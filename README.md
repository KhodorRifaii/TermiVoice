# TermiVoice (`voice-terminal`)

Talk directly to your AI coding agent inside the terminal — fast, multilingual (English, Arabic, mixed dialects & accents), and works with **Claude Code**, **Antigravity**, **Codex**, **Cursor**, and any [Agent Skills](https://skills.sh)-compatible CLI.

## Platform Support

| OS | Engine | UI |
|---|---|---|
| **macOS** | Hybrid: Apple native `SFSpeechRecognizer` live preview + **Groq `whisper-large-v3`** (free tier) or local `whisper.cpp` offline fallback | Floating clickable pill bar (`TermiVoice.app`, **`Cmd+T`**) + clickable tmux **`🎙`** bar / **`Ctrl+G`** + `zsh` prompt icon |
| **Linux** | Local `whisper.cpp` (`whisper-server` / `whisper-cli`) or optional Groq `whisper-large-v3` | Sleek 1-line terminal waveform + rounded **`Ctrl+G`** tmux bar + `zsh` prompt icon |
| **Windows** | **Groq `whisper-large-v3`** (free tier, zero local C++ build required) | Sleek 1-line terminal waveform (`Enter`/`Space` to stop, 5s silence auto-stop) |

## Install

```bash
npx skills add KhodorRifaii/TermiVoice
```

### macOS

```bash
# 1. Check/install dependencies (ffmpeg + whisper-cpp + local model)
bash ~/.agents/skills/voice-terminal/scripts/setup.sh

# 2. Optional: enable tmux clickable 🎙 bar + Ctrl+G + zsh prompt icon
bash ~/.agents/skills/voice-terminal/scripts/setup.sh --bar

# 3. Launch the native macOS floating clickable pill bar (Cmd+T to open/hide)
bash ~/.agents/skills/voice-terminal/scripts/launch-bar.sh
```

*(Optional — for fastest mixed Arabic/English & dialect accuracy, save a free key from [console.groq.com/keys](https://console.groq.com/keys):)*
```bash
mkdir -p ~/.config/termivoice && printf 'YOUR_GROQ_KEY' > ~/.config/termivoice/groq_key && chmod 600 ~/.config/termivoice/groq_key
```

### Linux

```bash
bash ~/.agents/skills/voice-terminal/scripts/setup.sh
bash ~/.agents/skills/voice-terminal/scripts/setup.sh --bar
```

### Windows (PowerShell — Groq only)

```powershell
powershell -ExecutionPolicy Bypass -File "$env:USERPROFILE\.agents\skills\voice-terminal\scripts\setup.ps1"
```

1. Installs `ffmpeg` via `winget` if missing.
2. Prompts for your free `GROQ_API_KEY` from [console.groq.com/keys](https://console.groq.com/keys) and saves it to `%USERPROFILE%\.config\termivoice\groq_key`.
3. Run `python "$env:USERPROFILE\.agents\skills\voice-terminal\scripts\listen.py"` (or invoke `/talk` inside your AI agent).

## Usage

Inside Claude Code, Antigravity, Codex, or any skills-compatible agent:
- Say `/talk`, `"listen to me"`, or `"voice input"`
- On **macOS**, press **`Cmd+T`**, **`Ctrl+G`**, or click **`🎙`** in your tmux status bar to open the floating pill bar.
- Press **`Enter`** or **`Space`** anytime to stop immediately (or pause **5 seconds** for auto-stop; **`Esc`** cancels).

### `listen.py` Options

| Flag | Default | Description |
|---|---|---|
| `--silence <sec>` | `5.0` | Auto-stop after N seconds of silence |
| `--lang <code>` | `auto` | Language code (`auto`, `en`, `ar`, etc.) |
| `--model <path>` | auto-detected | Path to a local `ggml-*.bin` Whisper model (macOS/Linux) |
| `--threshold <rms>` | auto-calibrated | Manual speech detection sensitivity (`0.0`–`1.0`) |
| `--device <id>` | auto (`:0` macOS, `dshow` Windows, `pulse`/`alsa` Linux) | Audio input device |
| `--local-only` | off | Skip Groq API even if `GROQ_API_KEY` is set (macOS/Linux) |
| `--no-ui` | off | Suppress ANSI UI on stderr (stdout still gets transcript) |

## Feedback, Bugs & Community

- **Found a bug or setup issue?** [Open an Issue](https://github.com/KhodorRifaii/TermiVoice/issues/new/choose) (pick your OS & backend so we can fix it fast).
- **Questions, ideas, or sharing your setup?** [Post in GitHub Discussions](https://github.com/KhodorRifaii/TermiVoice/discussions).

## License

MIT
