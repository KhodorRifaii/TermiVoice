#!/usr/bin/env python3
"""
voice-terminal: Minimal local voice-to-terminal listener & Whisper transcriber.

Captures microphone audio via ffmpeg, displays a clean 1-line ANSI mic indicator
with live waveform bars on stderr, auto-stops after 5 seconds of silence (or
Enter), transcribes locally with whisper-cli, and prints the plain transcript
to stdout so any AI coding agent can read and act on it immediately.
"""

from __future__ import annotations

import argparse
import array
import math
import os
import platform
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import termios
import time
import tty
import wave
from pathlib import Path
from typing import List, Optional, Tuple

SAMPLE_RATE = 16000
CHANNELS = 1
SAMPLE_WIDTH = 2  # 16-bit signed PCM
CHUNK_SECONDS = 0.1
CHUNK_SAMPLES = int(SAMPLE_RATE * CHUNK_SECONDS)
CHUNK_BYTES = CHUNK_SAMPLES * SAMPLE_WIDTH

LOCKFILE = Path(os.environ.get("VOICE_TERMINAL_LOCKFILE", "/tmp/voice-terminal.recording"))
BARS = "▁▂▃▄▅▆▇█"

# ANSI palette (clean dark-terminal accents)
RESET = "\033[0m"
DIM = "\033[2m"
RED_BRIGHT = "\033[38;5;203m"
RED_DIM = "\033[38;5;131m"
CYAN = "\033[38;5;75m"
GREEN = "\033[38;5;78m"
YELLOW = "\033[38;5;221m"
CLEAR_LINE = "\r\033[2K"


def find_whisper_cli() -> Optional[str]:
    for name in ("whisper-cli", "whisper-cpp", "main"):
        path = shutil.which(name)
        if path:
            return path
    return None


def find_model(explicit: Optional[str] = None) -> Optional[Path]:
    if explicit:
        p = Path(explicit).expanduser()
        return p if p.is_file() else None

    env_model = os.environ.get("VOICE_TERMINAL_MODEL")
    if env_model:
        p = Path(env_model).expanduser()
        if p.is_file():
            return p

    search_dirs = [
        Path.home() / ".cache" / "voice-terminal",
        Path.home() / "Documents" / "Jarvis" / "models",
        Path.home() / ".local" / "share" / "whisper",
        Path("/opt/homebrew/share/whisper-cpp/models"),
        Path("/usr/local/share/whisper-cpp/models"),
    ]
    preferred_order = ("large-v3-turbo", "large-v3", "medium", "small", "base", "tiny")

    candidates: List[Path] = []
    for d in search_dirs:
        if d.is_dir():
            candidates.extend(sorted(d.glob("ggml-*.bin")))

    if not candidates:
        return None

    for pref in preferred_order:
        for c in candidates:
            if pref in c.name:
                return c
    return candidates[0]


def compute_rms(pcm_bytes: bytes) -> float:
    """Compute normalized RMS amplitude (0.0 .. 1.0) from 16-bit signed LE PCM."""
    if len(pcm_bytes) < 2:
        return 0.0
    samples = array.array("h")
    usable = len(pcm_bytes) - (len(pcm_bytes) % 2)
    samples.frombytes(pcm_bytes[:usable])
    if sys.byteorder == "big":
        samples.byteswap()
    if not samples:
        return 0.0
    sum_sq = sum(s * s for s in samples)
    return math.sqrt(sum_sq / len(samples)) / 32768.0


def rms_to_bar(rms: float) -> str:
    # Map typical speech RMS (0.003 .. 0.20) perceptually onto 8 bar heights
    if rms <= 0.002:
        return BARS[0]
    level = min(1.0, max(0.0, (math.log10(rms * 500.0) / math.log10(100.0))))
    idx = min(len(BARS) - 1, max(0, int(round(level * (len(BARS) - 1)))))
    return BARS[idx]


def build_ffmpeg_cmd(device: Optional[str], test_file: Optional[str]) -> List[str]:
    base = ["ffmpeg", "-nostdin", "-loglevel", "error"]
    if test_file:
        return base + [
            "-i",
            test_file,
            "-ac",
            str(CHANNELS),
            "-ar",
            str(SAMPLE_RATE),
            "-f",
            "s16le",
            "pipe:1",
        ]

    system = platform.system()
    if system == "Darwin":
        dev = device or ":0"
        return base + [
            "-f",
            "avfoundation",
            "-i",
            dev,
            "-ac",
            str(CHANNELS),
            "-ar",
            str(SAMPLE_RATE),
            "-f",
            "s16le",
            "pipe:1",
        ]
    else:
        # Linux: prefer PulseAudio/PipeWire, fall back to ALSA
        fmt = "pulse" if shutil.which("pactl") or shutil.which("pw-cli") else "alsa"
        dev = device or "default"
        return base + [
            "-f",
            fmt,
            "-i",
            dev,
            "-ac",
            str(CHANNELS),
            "-ar",
            str(SAMPLE_RATE),
            "-f",
            "s16le",
            "pipe:1",
        ]


def refresh_tmux_status() -> None:
    if os.environ.get("TMUX") and shutil.which("tmux"):
        subprocess.run(
            ["tmux", "refresh-client", "-S"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=False,
        )


def set_recording_lock(active: bool) -> None:
    try:
        if active:
            LOCKFILE.write_text(str(os.getpid()), encoding="utf-8")
        else:
            LOCKFILE.unlink(missing_ok=True)
    except OSError:
        pass
    refresh_tmux_status()


def render_ui(text: str, enabled: bool) -> None:
    if enabled:
        sys.stderr.write(f"{CLEAR_LINE}{text}")
        sys.stderr.flush()


def record_audio(
    silence_seconds: float,
    threshold: float,
    max_initial_wait: float,
    max_duration: float,
    device: Optional[str],
    test_file: Optional[str],
    show_ui: bool,
) -> Tuple[bytes, bool]:
    """
    Record 16kHz mono PCM until silence_seconds of silence after speech,
    Enter key (when interactive TTY), EOF (test_file), or max_duration.
    Returns (pcm_bytes, cancelled).
    """
    cmd = build_ffmpeg_cmd(device=device, test_file=test_file)
    proc = subprocess.Popen(
        cmd,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        bufsize=0,
    )
    assert proc.stdout is not None

    fd_audio = proc.stdout.fileno()
    interactive_tty = (not test_file) and sys.stdin.isatty()
    old_tty_attrs = None
    if interactive_tty:
        try:
            old_tty_attrs = termios.tcgetattr(sys.stdin.fileno())
            tty.setcbreak(sys.stdin.fileno())
        except termios.error:
            interactive_tty = False
            old_tty_attrs = None

    chunks: List[bytes] = []
    bars_history: List[str] = [BARS[0]] * 8
    heard_speech = False
    speech_chunks = 0
    silent_chunks = 0
    total_chunks = 0
    cancelled = False
    stop_requested = False

    silence_chunks_limit = max(1, int(round(silence_seconds / CHUNK_SECONDS)))
    initial_wait_chunks_limit = max(1, int(round(max_initial_wait / CHUNK_SECONDS)))
    max_chunks_limit = max(1, int(round(max_duration / CHUNK_SECONDS)))

    prev_sigint = signal.getsignal(signal.SIGINT)
    prev_sigusr1 = signal.getsignal(signal.SIGUSR1) if hasattr(signal, "SIGUSR1") else None

    def handle_sigint(_signum, _frame):
        nonlocal cancelled
        cancelled = True

    def handle_sigusr1(_signum, _frame):
        nonlocal stop_requested
        stop_requested = True

    signal.signal(signal.SIGINT, handle_sigint)
    if hasattr(signal, "SIGUSR1"):
        signal.signal(signal.SIGUSR1, handle_sigusr1)

    set_recording_lock(True)
    buffer = bytearray()

    try:
        while not cancelled and not stop_requested:
            watch_fds = [fd_audio]
            if interactive_tty:
                watch_fds.append(sys.stdin.fileno())

            try:
                ready, _, _ = select.select(watch_fds, [], [], 0.15)
            except InterruptedError:
                continue

            if interactive_tty and sys.stdin.fileno() in ready:
                ch = os.read(sys.stdin.fileno(), 1)
                if ch in (b"\r", b"\n", b" "):
                    stop_requested = True
                    break
                if ch in (b"\x03", b"\x1b"):  # Ctrl+C or Esc
                    cancelled = True
                    break

            if fd_audio in ready:
                data = os.read(fd_audio, CHUNK_BYTES)
                if not data:
                    break
                buffer.extend(data)

                while len(buffer) >= CHUNK_BYTES:
                    chunk = bytes(buffer[:CHUNK_BYTES])
                    del buffer[:CHUNK_BYTES]
                    chunks.append(chunk)
                    total_chunks += 1

                    rms = compute_rms(chunk)
                    bars_history.append(rms_to_bar(rms))
                    bars_history = bars_history[-8:]

                    if rms >= threshold:
                        heard_speech = True
                        speech_chunks += 1
                        silent_chunks = 0
                    elif heard_speech:
                        silent_chunks += 1

                    # Render sleek 1-line UI
                    dot = RED_BRIGHT if (total_chunks // 3) % 2 == 0 else RED_DIM
                    wave_str = "".join(bars_history)
                    if heard_speech and silent_chunks >= 10:
                        rem = max(0.0, silence_seconds - (silent_chunks * CHUNK_SECONDS))
                        hint = f"{DIM}stopping in {rem:.0f}s · Enter/Space to stop{RESET}"
                    else:
                        stop_hint = f"{silence_seconds:g}s silence"
                        if interactive_tty:
                            stop_hint += " · Enter/Space to stop"
                        hint = f"{DIM}Listening… ({stop_hint}){RESET}"

                    render_ui(f" {dot}●{RESET} 🎙  {CYAN}{wave_str}{RESET}  {hint}", show_ui)

                    if heard_speech and silent_chunks >= silence_chunks_limit:
                        stop_requested = True
                        break
                    if not heard_speech and total_chunks >= initial_wait_chunks_limit:
                        stop_requested = True
                        break
                    if total_chunks >= max_chunks_limit:
                        stop_requested = True
                        break
            elif proc.poll() is not None:
                break

        if buffer:
            chunks.append(bytes(buffer))
    finally:
        signal.signal(signal.SIGINT, prev_sigint)
        if hasattr(signal, "SIGUSR1") and prev_sigusr1 is not None:
            signal.signal(signal.SIGUSR1, prev_sigusr1)
        if old_tty_attrs is not None:
            try:
                termios.tcsetattr(sys.stdin.fileno(), termios.TCSADRAIN, old_tty_attrs)
            except termios.error:
                pass
        try:
            proc.terminate()
            proc.wait(timeout=2)
        except Exception:
            try:
                proc.kill()
            except Exception:
                pass
        set_recording_lock(False)

    if not heard_speech and not test_file:
        return b"", cancelled

    # Trim trailing dead silence (keep 0.4s tail so final consonant isn't clipped)
    if heard_speech and silent_chunks > 4:
        trim = silent_chunks - 4
        if trim < len(chunks):
            chunks = chunks[:-trim]

    return b"".join(chunks), cancelled


def transcribe_pcm(
    pcm_bytes: bytes,
    whisper_cli: str,
    model_path: Path,
    lang: str,
    threads: int,
) -> str:
    with tempfile.TemporaryDirectory(prefix="voice-terminal-") as tmp:
        wav_path = Path(tmp) / "input.wav"
        with wave.open(str(wav_path), "wb") as wf:
            wf.setnchannels(CHANNELS)
            wf.setsampwidth(SAMPLE_WIDTH)
            wf.setframerate(SAMPLE_RATE)
            wf.writeframes(pcm_bytes)

        cmd = [
            whisper_cli,
            "-m",
            str(model_path),
            "-f",
            str(wav_path),
            "-l",
            lang,
            "-nt",
            "-np",
            "-t",
            str(threads),
        ]
        res = subprocess.run(cmd, capture_output=True, text=True, check=False)
        if res.returncode != 0:
            err = (res.stderr or "").strip()
            raise RuntimeError(f"whisper-cli failed (exit {res.returncode}): {err}")

        lines = [line.strip() for line in res.stdout.splitlines() if line.strip()]
        # Filter whisper blank-audio markers
        cleaned = [
            ln
            for ln in lines
            if ln.lower() not in ("[blank_audio]", "(blank audio)", "[silence]", "[no speech]")
        ]
        return " ".join(cleaned).strip()


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Minimal local voice-to-terminal listener & Whisper transcriber."
    )
    parser.add_argument(
        "--silence",
        type=float,
        default=float(os.environ.get("VOICE_TERMINAL_SILENCE", "5.0")),
        help="Auto-stop after N seconds of silence (default: 5.0)",
    )
    parser.add_argument(
        "--threshold",
        type=float,
        default=float(os.environ.get("VOICE_TERMINAL_THRESHOLD", "0.012")),
        help="RMS speech detection threshold 0.0-1.0 (default: 0.012)",
    )
    parser.add_argument(
        "--max-wait",
        type=float,
        default=15.0,
        help="Max seconds to wait before any speech starts (default: 15.0)",
    )
    parser.add_argument(
        "--max-duration",
        type=float,
        default=180.0,
        help="Max total recording duration in seconds (default: 180.0)",
    )
    parser.add_argument(
        "--lang",
        default=os.environ.get("VOICE_TERMINAL_LANG", "auto"),
        help="Whisper language code or 'auto' (default: auto)",
    )
    parser.add_argument(
        "--model",
        default=None,
        help="Path to GGML Whisper model (.bin)",
    )
    parser.add_argument(
        "--device",
        default=os.environ.get("VOICE_TERMINAL_DEVICE"),
        help="Audio input device (macOS default ':0', Linux default 'default')",
    )
    parser.add_argument(
        "--threads",
        type=int,
        default=min(8, os.cpu_count() or 4),
        help="CPU threads for whisper-cli (default: up to 8)",
    )
    parser.add_argument(
        "--no-ui",
        action="store_true",
        help="Disable ANSI UI on stderr",
    )
    parser.add_argument(
        "--test-file",
        default=None,
        help="Transcribe a local audio file through the same pipeline (for testing)",
    )
    return parser.parse_args()


def main() -> int:
    args = parse_args()
    show_ui = not args.no_ui

    if not shutil.which("ffmpeg"):
        sys.stderr.write("voice-terminal: ffmpeg not found. Run setup.sh first.\n")
        return 2

    whisper_cli = find_whisper_cli()
    if not whisper_cli:
        sys.stderr.write("voice-terminal: whisper-cli not found. Run setup.sh first.\n")
        return 2

    model_path = find_model(args.model)
    if not model_path:
        sys.stderr.write(
            "voice-terminal: no Whisper GGML model found. Run setup.sh or set VOICE_TERMINAL_MODEL.\n"
        )
        return 2

    pcm_bytes, cancelled = record_audio(
        silence_seconds=args.silence,
        threshold=args.threshold,
        max_initial_wait=args.max_wait,
        max_duration=args.max_duration,
        device=args.device,
        test_file=args.test_file,
        show_ui=show_ui,
    )

    if cancelled:
        render_ui(f"{DIM}✕ Cancelled{RESET}\n", show_ui)
        return 130

    if not pcm_bytes:
        render_ui(f"{YELLOW}◌ No speech detected{RESET}\n", show_ui)
        return 1

    render_ui(f"{CYAN}◌{RESET} ✦  {DIM}Transcribing…{RESET}", show_ui)
    try:
        transcript = transcribe_pcm(
            pcm_bytes=pcm_bytes,
            whisper_cli=whisper_cli,
            model_path=model_path,
            lang=args.lang,
            threads=args.threads,
        )
    except Exception as exc:
        render_ui(f"{RED_BRIGHT}✕ Error:{RESET} {exc}\n", show_ui)
        return 1

    if not transcript:
        render_ui(f"{YELLOW}◌ Could not understand audio{RESET}\n", show_ui)
        return 1

    render_ui(f'{GREEN}✓{RESET} "{transcript}"\n', show_ui)
    sys.stdout.write(transcript + "\n")
    sys.stdout.flush()
    return 0


if __name__ == "__main__":
    sys.exit(main())
