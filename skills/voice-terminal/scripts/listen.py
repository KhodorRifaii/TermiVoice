#!/usr/bin/env python3
"""
TermiVoice (voice-terminal): Minimal local voice-to-terminal listener & live Whisper transcriber.

Captures microphone audio via ffmpeg, applies far-field audio boost (highpass +
dynaudnorm), streams live partial transcriptions while you speak, auto-stops
after 5 seconds of silence (or Enter/Space/SIGUSR1), and prints the final plain
transcript to stdout so any AI coding agent can read and act on it immediately.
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
import threading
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
DEFAULT_PROMPT = os.environ.get(
    "VOICE_TERMINAL_PROMPT",
    "GitHub, Claude, Codex, ChatGPT, Antigravity, Jarvis, TermiVoice, tmux, React, Python, TypeScript.",
)
BARS = "▁▂▃▄▅▆▇█"

# ANSI palette (clean dark-terminal accents)
RESET = "\033[0m"
DIM = "\033[2m"
RED_BRIGHT = "\033[38;5;203m"
RED_DIM = "\033[38;5;131m"
CYAN = "\033[38;5;75m"
GREEN = "\033[38;5;78m"
YELLOW = "\033[38;5;221m"
WHITE = "\033[97m"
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
        Path.home() / ".local" / "share/whisper",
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
    if rms <= 0.0015:
        return BARS[0]
    level = min(1.0, max(0.0, (math.log10(rms * 650.0) / math.log10(110.0))))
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


def transcribe_pcm(
    pcm_bytes: bytes,
    whisper_cli: str,
    model_path: Path,
    lang: str,
    threads: int,
    prompt: str = "",
    boost_audio: bool = True,
) -> str:
    with tempfile.TemporaryDirectory(prefix="voice-terminal-") as tmp:
        raw_wav = Path(tmp) / "raw.wav"
        wav_path = Path(tmp) / "input.wav"
        with wave.open(str(raw_wav), "wb") as wf:
            wf.setnchannels(CHANNELS)
            wf.setsampwidth(SAMPLE_WIDTH)
            wf.setframerate(SAMPLE_RATE)
            wf.writeframes(pcm_bytes)

        if boost_audio:
            # Far-field cleanup: remove low rumble + dynamic volume boost so standing away works clearly
            ff = subprocess.run(
                [
                    "ffmpeg",
                    "-nostdin",
                    "-loglevel",
                    "error",
                    "-y",
                    "-i",
                    str(raw_wav),
                    "-af",
                    "highpass=f=80,dynaudnorm=f=150:g=15:p=0.9",
                    "-ar",
                    str(SAMPLE_RATE),
                    "-ac",
                    str(CHANNELS),
                    "-c:a",
                    "pcm_s16le",
                    str(wav_path),
                ],
                capture_output=True,
                check=False,
            )
            if ff.returncode != 0 or not wav_path.is_file():
                wav_path = raw_wav
        else:
            wav_path = raw_wav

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
        if prompt:
            cmd.extend(["--prompt", prompt])

        res = subprocess.run(cmd, capture_output=True, text=True, check=False)
        if res.returncode != 0:
            err = (res.stderr or "").strip()
            raise RuntimeError(f"whisper-cli failed (exit {res.returncode}): {err}")

        lines = [line.strip() for line in res.stdout.splitlines() if line.strip()]
        cleaned = [
            ln
            for ln in lines
            if ln.lower() not in ("[blank_audio]", "(blank audio)", "[silence]", "[no speech]")
        ]
        return " ".join(cleaned).strip()


def record_audio(
    silence_seconds: float,
    threshold: float,
    explicit_threshold: bool,
    max_initial_wait: float,
    max_duration: float,
    device: Optional[str],
    test_file: Optional[str],
    show_ui: bool,
    live: bool,
    stream_partials: bool,
    whisper_cli: str,
    model_path: Path,
    lang: str,
    threads: int,
    prompt: str,
) -> Tuple[bytes, bool]:
    """
    Record 16kHz mono PCM until silence_seconds of silence after speech,
    Enter/Space (interactive TTY), SIGUSR1 (external stop button), EOF (test_file),
    or max_duration. Optionally streams live partial transcripts while speaking.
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
    bars_history: List[str] = [BARS[0]] * 6
    ambient_samples: List[float] = []
    effective_threshold = threshold
    heard_speech = False
    silent_chunks = 0
    total_chunks = 0
    cancelled = False
    stop_requested = False

    # Live streaming transcription state
    partial_lock = threading.Lock()
    live_text = ""
    partial_running = False
    last_partial_time = 0.0
    last_partial_chunk_count = 0
    partial_thread: Optional[threading.Thread] = None

    def run_partial(snapshot: bytes) -> None:
        nonlocal live_text, partial_running
        try:
            txt = transcribe_pcm(
                pcm_bytes=snapshot,
                whisper_cli=whisper_cli,
                model_path=model_path,
                lang=lang,
                threads=max(2, threads // 2),
                prompt=prompt,
                boost_audio=True,
            )
            if txt:
                with partial_lock:
                    live_text = txt
                if stream_partials:
                    sys.stderr.write(f"PARTIAL:{txt}\n")
                    sys.stderr.flush()
        except Exception:
            pass
        finally:
            with partial_lock:
                partial_running = False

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
                if ch in (b"\x03", b"\x1b"):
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
                    bars_history = bars_history[-6:]

                    # Calibrate ambient noise floor on first 0.4s for better far-field detection
                    if not explicit_threshold and not test_file and len(ambient_samples) < 4:
                        ambient_samples.append(rms)
                        if len(ambient_samples) == 4:
                            ambient = sum(ambient_samples) / len(ambient_samples)
                            # Sensitive enough for standing across the room, but above room noise
                            effective_threshold = max(0.0045, min(threshold, ambient * 2.2))

                    if rms >= effective_threshold:
                        heard_speech = True
                        silent_chunks = 0
                    elif heard_speech:
                        silent_chunks += 1

                    # Kick off live partial transcription every ~1.2s while speaking
                    now = time.monotonic()
                    if (
                        live
                        and not test_file
                        and heard_speech
                        and total_chunks >= 8
                        and (now - last_partial_time) >= 1.2
                        and (total_chunks - last_partial_chunk_count) >= 6
                    ):
                        with partial_lock:
                            can_run = not partial_running
                            if can_run:
                                partial_running = True
                        if can_run:
                            last_partial_time = now
                            last_partial_chunk_count = total_chunks
                            snapshot = b"".join(chunks)
                            partial_thread = threading.Thread(
                                target=run_partial, args=(snapshot,), daemon=True
                            )
                            partial_thread.start()

                    # Render sleek 1-line UI (including live partial words if available)
                    dot = RED_BRIGHT if (total_chunks // 3) % 2 == 0 else RED_DIM
                    wave_str = "".join(bars_history)
                    with partial_lock:
                        cur_text = live_text

                    if cur_text:
                        cols = shutil.get_terminal_size((80, 24)).columns
                        max_chars = max(16, cols - 34)
                        preview = cur_text if len(cur_text) <= max_chars else "…" + cur_text[-(max_chars - 1):]
                        if heard_speech and silent_chunks >= 10:
                            rem = max(0.0, silence_seconds - (silent_chunks * CHUNK_SECONDS))
                            tail = f"{DIM}({rem:.0f}s){RESET}"
                        else:
                            tail = f"{DIM}(Enter/Space){RESET}" if interactive_tty else ""
                        render_ui(f" {dot}●{RESET} 🎙 {CYAN}{wave_str}{RESET} {WHITE}{preview}{RESET} {tail}", show_ui)
                    else:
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

    if partial_thread is not None and partial_thread.is_alive():
        partial_thread.join(timeout=1.5)

    if not heard_speech and not test_file:
        return b"", cancelled

    # Trim trailing dead silence (keep 0.4s tail so final consonant isn't clipped)
    if heard_speech and silent_chunks > 4:
        trim = silent_chunks - 4
        if trim < len(chunks):
            chunks = chunks[:-trim]

    return b"".join(chunks), cancelled


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Minimal local voice-to-terminal listener & live Whisper transcriber."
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
        default=None,
        help="Manual RMS speech threshold 0.0-1.0 (default: auto-calibrated for far-field)",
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
        "--prompt",
        default=DEFAULT_PROMPT,
        help="Initial vocabulary hint for Whisper (coding/AI terms)",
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
        "--no-live",
        action="store_true",
        help="Disable live partial transcription while speaking",
    )
    parser.add_argument(
        "--stream-partials",
        action="store_true",
        help="Emit 'PARTIAL:<text>' lines on stderr for GUI/bar integrations",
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
    show_ui = (not args.no_ui) and (not args.stream_partials)
    explicit_threshold = args.threshold is not None
    base_threshold = args.threshold if explicit_threshold else float(os.environ.get("VOICE_TERMINAL_THRESHOLD", "0.010"))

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
        threshold=base_threshold,
        explicit_threshold=explicit_threshold,
        max_initial_wait=args.max_wait,
        max_duration=args.max_duration,
        device=args.device,
        test_file=args.test_file,
        show_ui=show_ui,
        live=not args.no_live,
        stream_partials=args.stream_partials,
        whisper_cli=whisper_cli,
        model_path=model_path,
        lang=args.lang,
        threads=args.threads,
        prompt=args.prompt,
    )

    if cancelled:
        render_ui(f" {DIM}✕ Cancelled{RESET}\n", show_ui)
        return 130

    if not pcm_bytes:
        render_ui(f" {YELLOW}◌ No speech detected{RESET}\n", show_ui)
        return 1

    render_ui(f" {CYAN}◌{RESET} ✦  {DIM}Transcribing…{RESET}", show_ui)
    try:
        transcript = transcribe_pcm(
            pcm_bytes=pcm_bytes,
            whisper_cli=whisper_cli,
            model_path=model_path,
            lang=args.lang,
            threads=args.threads,
            prompt=args.prompt,
            boost_audio=True,
        )
    except Exception as exc:
        render_ui(f" {RED_BRIGHT}✕ Error:{RESET} {exc}\n", show_ui)
        return 1

    if not transcript:
        render_ui(f" {YELLOW}◌ Could not understand audio{RESET}\n", show_ui)
        return 1

    render_ui(f' {GREEN}✓{RESET} "{transcript}"\n', show_ui)
    sys.stdout.write(transcript + "\n")
    sys.stdout.flush()
    return 0


if __name__ == "__main__":
    sys.exit(main())
