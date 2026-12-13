#!/usr/bin/env python3
"""
TermiVoice (voice-terminal): Fast, local voice-to-terminal listener & live Whisper transcriber.

Uses a warm local whisper-server (Metal/GPU resident in RAM, ~0.2s latency) with
automatic fallback to whisper-cli, uniform peak normalization (no silence hiss
pumping), live partial streaming while you speak, and 5-second silence auto-stop.
"""

from __future__ import annotations

import argparse
import array
import io
import json
import math
import os
import platform
import select
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
import uuid
import wave
from pathlib import Path
from typing import List, Optional, Tuple

IS_WINDOWS = platform.system() == "Windows"
if IS_WINDOWS:
    import msvcrt  # type: ignore[import-not-found]
    termios = None  # type: ignore[assignment]
    tty = None  # type: ignore[assignment]
else:
    import termios  # type: ignore[import-not-found]
    import tty  # type: ignore[import-not-found]
    msvcrt = None  # type: ignore[assignment]

SAMPLE_RATE = 16000
CHANNELS = 1
SAMPLE_WIDTH = 2  # 16-bit signed PCM
CHUNK_SECONDS = 0.1
CHUNK_SAMPLES = int(SAMPLE_RATE * CHUNK_SECONDS)
CHUNK_BYTES = CHUNK_SAMPLES * SAMPLE_WIDTH

CACHE_DIR = Path(os.environ.get("XDG_CACHE_HOME", str(Path.home() / ".cache"))) / "voice-terminal"
LOCKFILE = Path(os.environ.get("VOICE_TERMINAL_LOCKFILE", str(CACHE_DIR / "recording.pid")))
GROQ_KEY_FILE = Path.home() / ".config" / "termivoice" / "groq_key"
GROQ_API_URL = "https://api.groq.com/openai/v1/audio/transcriptions"
GROQ_MODEL = os.environ.get("VOICE_TERMINAL_GROQ_MODEL", "whisper-large-v3")
SERVER_HOST = "127.0.0.1"
SERVER_PORT = int(os.environ.get("VOICE_TERMINAL_PORT", "8178"))
DEFAULT_PROMPT = os.environ.get(
    "VOICE_TERMINAL_PROMPT",
    "GitHub, Claude, Codex, ChatGPT, Antigravity, Jarvis, TermiVoice, tmux, React, Python, TypeScript. Mixed English and Arabic (Lebanese, Levantine, Gulf dialects).",
)
BARS = "▁▂▃▄▅▆▇█"

# ANSI palette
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


def find_whisper_server() -> Optional[str]:
    return shutil.which("whisper-server")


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


def server_is_up(host: str = SERVER_HOST, port: int = SERVER_PORT) -> bool:
    try:
        with socket.create_connection((host, port), timeout=0.2):
            return True
    except OSError:
        return False


def ensure_whisper_server(model_path: Path, threads: int) -> bool:
    """Keep a warm local whisper-server running so transcription takes ~0.2s instead of ~1.1s."""
    if server_is_up():
        return True
    server_bin = find_whisper_server()
    if not server_bin:
        return False
    try:
        subprocess.Popen(
            [
                server_bin,
                "-m",
                str(model_path),
                "--host",
                SERVER_HOST,
                "--port",
                str(SERVER_PORT),
                "-t",
                str(threads),
                "-l",
                "auto",
                "-fa",
                "-sns",
                "-nth",
                "0.65",
            ],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
        )
        # Wait up to 4s for model load into Metal/RAM
        deadline = time.monotonic() + 4.0
        while time.monotonic() < deadline:
            if server_is_up():
                return True
            time.sleep(0.1)
    except OSError:
        return False
    return server_is_up()


def compute_rms(pcm_bytes: bytes) -> float:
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


def normalize_pcm(pcm_bytes: bytes, target_peak: float = 0.72, max_gain: float = 4.0) -> bytes:
    """
    Uniform peak-only gain boost for quiet far-field speech.
    Unlike dynaudnorm, this NEVER pumps up background room noise during pauses.
    """
    if len(pcm_bytes) < 2:
        return pcm_bytes
    samples = array.array("h")
    usable = len(pcm_bytes) - (len(pcm_bytes) % 2)
    samples.frombytes(pcm_bytes[:usable])
    if sys.byteorder == "big":
        samples.byteswap()
    if not samples:
        return pcm_bytes

    peak = max(abs(min(samples)), abs(max(samples))) / 32768.0
    if peak < 0.005 or peak >= target_peak:
        return pcm_bytes

    gain = min(max_gain, target_peak / peak)
    if gain <= 1.15:
        return pcm_bytes

    scaled = array.array(
        "h",
        (max(-32768, min(32767, int(s * gain))) for s in samples),
    )
    if sys.byteorder == "big":
        scaled.byteswap()
    return scaled.tobytes()


def pcm_to_wav_bytes(pcm_bytes: bytes) -> bytes:
    buf = io.BytesIO()
    with wave.open(buf, "wb") as wf:
        wf.setnchannels(CHANNELS)
        wf.setsampwidth(SAMPLE_WIDTH)
        wf.setframerate(SAMPLE_RATE)
        wf.writeframes(pcm_bytes)
    return buf.getvalue()


def clean_transcript(raw: str) -> str:
    lines = [ln.strip() for ln in raw.splitlines() if ln.strip()]
    filtered = [
        ln
        for ln in lines
        if ln.lower()
        not in (
            "[blank_audio]",
            "(blank audio)",
            "[silence]",
            "[no speech]",
            "thank you.",
            "thanks for watching.",
        )
    ]
    text = " ".join(filtered).strip()
    # Collapse accidental Whisper trailing duplicate sentences (e.g. "X. X.")
    parts = [p.strip() for p in text.split(". ") if p.strip()]
    if len(parts) >= 2:
        deduped: List[str] = []
        for p in parts:
            norm = p.rstrip(".").lower()
            if not deduped or deduped[-1].rstrip(".").lower() != norm:
                deduped.append(p)
        text = ". ".join(deduped)
    return text.strip()


def get_groq_api_key() -> Optional[str]:
    key = os.environ.get("GROQ_API_KEY", "").strip()
    if key:
        return key
    if GROQ_KEY_FILE.is_file():
        try:
            key = GROQ_KEY_FILE.read_text(encoding="utf-8").strip()
            if key:
                return key
        except OSError:
            pass
    return None


def transcribe_via_groq(wav_bytes: bytes, lang: str, prompt: str) -> Optional[str]:
    api_key = get_groq_api_key()
    if not api_key:
        return None

    boundary = f"----TermiVoiceGroq{uuid.uuid4().hex}"
    body = bytearray()

    def add_field(name: str, value: str) -> None:
        body.extend(f"--{boundary}\r\n".encode())
        body.extend(f'Content-Disposition: form-data; name="{name}"\r\n\r\n'.encode())
        body.extend(value.encode("utf-8"))
        body.extend(b"\r\n")

    add_field("model", GROQ_MODEL)
    add_field("response_format", "json")
    add_field("temperature", "0")
    if lang and lang != "auto":
        add_field("language", lang)
    if prompt:
        add_field("prompt", prompt)

    body.extend(f"--{boundary}\r\n".encode())
    body.extend(
        b'Content-Disposition: form-data; name="file"; filename="audio.wav"\r\n'
        b"Content-Type: audio/wav\r\n\r\n"
    )
    body.extend(wav_bytes)
    body.extend(f"\r\n--{boundary}--\r\n".encode())

    req = urllib.request.Request(
        GROQ_API_URL,
        data=bytes(body),
        headers={
            "Authorization": f"Bearer {api_key}",
            "Content-Type": f"multipart/form-data; boundary={boundary}",
            "User-Agent": "TermiVoice/1.0",
        },
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=15) as resp:
            payload = json.loads(resp.read().decode("utf-8"))
            return clean_transcript(payload.get("text", ""))
    except Exception:
        return None


def transcribe_via_server(wav_bytes: bytes, lang: str, prompt: str) -> Optional[str]:
    boundary = f"----TermiVoice{uuid.uuid4().hex}"
    body = bytearray()

    def add_field(name: str, value: str) -> None:
        body.extend(f"--{boundary}\r\n".encode())
        body.extend(f'Content-Disposition: form-data; name="{name}"\r\n\r\n'.encode())
        body.extend(value.encode("utf-8"))
        body.extend(b"\r\n")

    add_field("response_format", "json")
    add_field("temperature", "0.0")
    add_field("temperature_inc", "0.0")
    add_field("no_context", "true")
    add_field("language", lang)
    if prompt:
        add_field("prompt", prompt)

    body.extend(f"--{boundary}\r\n".encode())
    body.extend(
        b'Content-Disposition: form-data; name="file"; filename="audio.wav"\r\n'
        b"Content-Type: audio/wav\r\n\r\n"
    )
    body.extend(wav_bytes)
    body.extend(f"\r\n--{boundary}--\r\n".encode())

    req = urllib.request.Request(
        f"http://{SERVER_HOST}:{SERVER_PORT}/inference",
        data=bytes(body),
        headers={"Content-Type": f"multipart/form-data; boundary={boundary}"},
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=15) as resp:
            payload = json.loads(resp.read().decode("utf-8"))
            return clean_transcript(payload.get("text", ""))
    except Exception:
        return None


def transcribe_pcm(
    pcm_bytes: bytes,
    whisper_cli: Optional[str],
    model_path: Optional[Path],
    lang: str,
    threads: int,
    prompt: str = "",
    use_server: bool = True,
    use_groq: bool = True,
) -> str:
    norm_pcm = normalize_pcm(pcm_bytes)
    wav_bytes = pcm_to_wav_bytes(norm_pcm)
    return transcribe_wav_bytes(
        wav_bytes=wav_bytes,
        whisper_cli=whisper_cli,
        model_path=model_path,
        lang=lang,
        threads=threads,
        prompt=prompt,
        use_server=use_server,
        use_groq=use_groq,
    )


def transcribe_wav_bytes(
    wav_bytes: bytes,
    whisper_cli: Optional[str],
    model_path: Optional[Path],
    lang: str,
    threads: int,
    prompt: str = "",
    use_server: bool = True,
    use_groq: bool = True,
) -> str:
    # 1. Groq full whisper-large-v3 (fastest & best for mixed languages/dialects when key is set)
    if use_groq:
        txt = transcribe_via_groq(wav_bytes=wav_bytes, lang=lang, prompt=prompt)
        if txt is not None:
            return txt

    # 2. Warm local whisper-server (resident in RAM)
    if use_server and server_is_up():
        txt = transcribe_via_server(wav_bytes=wav_bytes, lang=lang, prompt=prompt)
        if txt is not None:
            return txt

    # 3. Local whisper-cli fallback
    if not whisper_cli or not model_path:
        raise RuntimeError("No transcription backend available (Groq key or local whisper-server/whisper-cli).")

    with tempfile.TemporaryDirectory(prefix="voice-terminal-") as tmp:
        wav_path = Path(tmp) / "input.wav"
        wav_path.write_bytes(wav_bytes)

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
            "-sns",
            "-nth",
            "0.65",
            "-mc",
            "0",
            "-t",
            str(threads),
        ]
        if prompt:
            cmd.extend(["--prompt", prompt])

        res = subprocess.run(cmd, capture_output=True, text=True, check=False)
        if res.returncode != 0:
            err = (res.stderr or "").strip()
            raise RuntimeError(f"whisper-cli failed (exit {res.returncode}): {err}")

        return clean_transcript(res.stdout)


def rms_to_bar(rms: float) -> str:
    if rms <= 0.0015:
        return BARS[0]
    level = min(1.0, max(0.0, (math.log10(rms * 650.0) / math.log10(110.0))))
    idx = min(len(BARS) - 1, max(0, int(round(level * (len(BARS) - 1)))))
    return BARS[idx]


def detect_windows_mic() -> Optional[str]:
    """Auto-detect the first DirectShow audio input device on Windows."""
    res = subprocess.run(
        ["ffmpeg", "-hide_banner", "-list_devices", "true", "-f", "dshow", "-i", "dummy"],
        capture_output=True,
        text=True,
        check=False,
    )
    output = (res.stderr or "") + "\n" + (res.stdout or "")
    for line in output.splitlines():
        if "(audio)" in line and '"' in line:
            parts = line.split('"')
            if len(parts) >= 2 and parts[1].strip():
                return parts[1].strip()
    return None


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
    elif system == "Windows":
        dev = device or detect_windows_mic()
        if not dev:
            raise RuntimeError(
                "No Windows microphone detected via DirectShow. Pass --device \"<Mic Name>\"."
            )
        return base + [
            "-f",
            "dshow",
            "-i",
            f"audio={dev}",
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
            LOCKFILE.parent.mkdir(parents=True, exist_ok=True)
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
    explicit_threshold: bool,
    max_initial_wait: float,
    max_duration: float,
    device: Optional[str],
    test_file: Optional[str],
    show_ui: bool,
    live: bool,
    stream_partials: bool,
    whisper_cli: Optional[str],
    model_path: Optional[Path],
    lang: str,
    threads: int,
    prompt: str,
    use_server: bool,
) -> Tuple[bytes, bool]:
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
    if interactive_tty and not IS_WINDOWS and termios is not None and tty is not None:
        try:
            old_tty_attrs = termios.tcgetattr(sys.stdin.fileno())
            tty.setcbreak(sys.stdin.fileno())
        except Exception:
            interactive_tty = False
            old_tty_attrs = None

    chunks: List[bytes] = []
    bars_history: List[str] = [BARS[0]] * 6
    ambient_samples: List[float] = []
    effective_threshold = threshold
    heard_speech = False
    first_speech_idx: Optional[int] = None
    last_speech_idx: int = 0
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
    partial_interval = 0.65 if use_server else 1.4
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
                use_server=use_server,
                use_groq=False,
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
            if IS_WINDOWS:
                if interactive_tty and msvcrt is not None and msvcrt.kbhit():
                    ch = msvcrt.getwch()
                    if ch in ("\r", "\n", " "):
                        stop_requested = True
                        break
                    if ch in ("\x03", "\x1b"):
                        cancelled = True
                        break
                data = proc.stdout.read(CHUNK_BYTES)
                if not data:
                    break
                ready_audio = True
            else:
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
                    ready_audio = True
                elif proc.poll() is not None:
                    break
                else:
                    ready_audio = False

            if ready_audio:
                buffer.extend(data)

                while len(buffer) >= CHUNK_BYTES:
                    chunk = bytes(buffer[:CHUNK_BYTES])
                    del buffer[:CHUNK_BYTES]
                    chunks.append(chunk)
                    total_chunks += 1

                    rms = compute_rms(chunk)
                    bars_history.append(rms_to_bar(rms))
                    bars_history = bars_history[-6:]

                    if not explicit_threshold and not test_file and len(ambient_samples) < 4:
                        ambient_samples.append(rms)
                        if len(ambient_samples) == 4:
                            ambient = sum(ambient_samples) / len(ambient_samples)
                            effective_threshold = max(0.0045, min(threshold, ambient * 2.2))

                    if rms >= effective_threshold:
                        if not heard_speech:
                            first_speech_idx = max(0, len(chunks) - 4)
                        heard_speech = True
                        last_speech_idx = len(chunks)
                        silent_chunks = 0
                    elif heard_speech:
                        silent_chunks += 1

                    # Trigger fast live partial transcription while speaking (speech slice only!)
                    now = time.monotonic()
                    if (
                        live
                        and not test_file
                        and heard_speech
                        and total_chunks >= 6
                        and (now - last_partial_time) >= partial_interval
                        and (total_chunks - last_partial_chunk_count) >= 4
                    ):
                        with partial_lock:
                            can_run = not partial_running
                            if can_run:
                                partial_running = True
                        if can_run:
                            last_partial_time = now
                            last_partial_chunk_count = total_chunks
                            start_i = first_speech_idx or 0
                            end_i = min(len(chunks), last_speech_idx + 4)
                            snapshot = b"".join(chunks[start_i:end_i])
                            partial_thread = threading.Thread(
                                target=run_partial, args=(snapshot,), daemon=True
                            )
                            partial_thread.start()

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

        if buffer:
            chunks.append(bytes(buffer))
    finally:
        signal.signal(signal.SIGINT, prev_sigint)
        if hasattr(signal, "SIGUSR1") and prev_sigusr1 is not None:
            signal.signal(signal.SIGUSR1, prev_sigusr1)
        if old_tty_attrs is not None and termios is not None:
            try:
                termios.tcsetattr(sys.stdin.fileno(), termios.TCSADRAIN, old_tty_attrs)
            except Exception:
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

    # Trim both leading AND trailing dead room silence (huge accuracy + speed win!)
    if heard_speech and first_speech_idx is not None:
        end_i = min(len(chunks), last_speech_idx + 5)
        chunks = chunks[first_speech_idx:end_i]

    return b"".join(chunks), cancelled


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Fast local voice-to-terminal listener & live Whisper transcriber."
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
        help="Manual RMS speech threshold 0.0-1.0 (default: auto-calibrated)",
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
        help="Initial vocabulary hint for Whisper",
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
        help="CPU threads for Whisper (default: up to 8)",
    )
    parser.add_argument(
        "--no-live",
        action="store_true",
        help="Disable live partial transcription while speaking",
    )
    parser.add_argument(
        "--no-server",
        action="store_true",
        help="Force one-shot whisper-cli instead of warm whisper-server",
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
        help="Transcribe a local audio file through the same pipeline",
    )
    parser.add_argument(
        "--transcribe-wav",
        default=None,
        help="Directly transcribe an existing WAV file (Groq whisper-large-v3 -> local Whisper fallback)",
    )
    parser.add_argument(
        "--local-only",
        action="store_true",
        help="Disable Groq cloud API even if GROQ_API_KEY is set",
    )
    return parser.parse_args()


def main() -> int:
    args = parse_args()
    show_ui = (not args.no_ui) and (not args.stream_partials)
    use_groq = not args.local_only
    explicit_threshold = args.threshold is not None
    base_threshold = args.threshold if explicit_threshold else float(os.environ.get("VOICE_TERMINAL_THRESHOLD", "0.010"))

    whisper_cli = find_whisper_cli()
    model_path = find_model(args.model)

    # Fast path for VoiceBar.swift hybrid polish: directly transcribe Apple-denoised WAV
    if args.transcribe_wav:
        wav_file = Path(args.transcribe_wav)
        if not wav_file.is_file():
            sys.stderr.write(f"voice-terminal: WAV file not found: {wav_file}\n")
            return 2
        use_server = False
        if not args.no_server and model_path and not (use_groq and get_groq_api_key()):
            use_server = ensure_whisper_server(model_path=model_path, threads=args.threads)
        try:
            transcript = transcribe_wav_bytes(
                wav_bytes=wav_file.read_bytes(),
                whisper_cli=whisper_cli,
                model_path=model_path,
                lang=args.lang,
                threads=args.threads,
                prompt=args.prompt,
                use_server=use_server,
                use_groq=use_groq,
            )
        except Exception as exc:
            sys.stderr.write(f"voice-terminal: {exc}\n")
            return 1
        if transcript:
            sys.stdout.write(transcript + "\n")
            sys.stdout.flush()
            return 0
        return 1

    if not shutil.which("ffmpeg"):
        hint = "Run setup.ps1 (Windows) or setup.sh (macOS/Linux) first."
        sys.stderr.write(f"voice-terminal: ffmpeg not found. {hint}\n")
        return 2

    # Windows uses Groq whisper-large-v3 only (no local whisper.cpp build needed)
    if IS_WINDOWS:
        if not get_groq_api_key():
            sys.stderr.write(
                "voice-terminal (Windows): GROQ_API_KEY is required.\n"
                "Get a free key at https://console.groq.com/keys and run setup.ps1 (or set GROQ_API_KEY).\n"
            )
            return 2
        use_groq = True
        use_server = False
        whisper_cli = None
        model_path = None
        args.no_live = True
    else:
        if not model_path and not (use_groq and get_groq_api_key()):
            sys.stderr.write(
                "voice-terminal: no Whisper GGML model found and no GROQ_API_KEY set. Run setup.sh first.\n"
            )
            return 2

        use_server = False
        if not args.no_server and model_path:
            use_server = ensure_whisper_server(model_path=model_path, threads=args.threads)

        if not use_server and not whisper_cli and not (use_groq and get_groq_api_key()):
            sys.stderr.write("voice-terminal: neither Groq API nor local Whisper is available.\n")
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
        use_server=use_server,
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
            use_server=use_server,
            use_groq=use_groq,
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
