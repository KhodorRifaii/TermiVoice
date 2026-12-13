#!/usr/bin/env bash
# Compiles (once) and launches TermiVoice.app — native macOS floating voice pill
# powered by Apple on-device Speech Recognition + AVAudioEngine Voice Processing.
set -euo pipefail

if [ "$(uname -s)" != "Darwin" ]; then
  echo "voice-terminal: floating pill bar is macOS-only (use Ctrl+G in tmux/zsh on Linux)." >&2
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$SCRIPT_DIR/VoiceBar.swift"
CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/voice-terminal"
APP_DIR="$CACHE_DIR/TermiVoice.app"
MACOS_DIR="$APP_DIR/Contents/MacOS"
PLIST="$APP_DIR/Contents/Info.plist"
BIN="$MACOS_DIR/TermiVoice"
mkdir -p "$MACOS_DIR"

# Write Info.plist with macOS TCC microphone + speech recognition usage descriptions
cat > "$PLIST" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key>
  <string>TermiVoice</string>
  <key>CFBundleDisplayName</key>
  <string>TermiVoice</string>
  <key>CFBundleIdentifier</key>
  <string>com.khodorrifaii.termivoice</string>
  <key>CFBundleVersion</key>
  <string>1.0</string>
  <key>CFBundleShortVersionString</key>
  <string>1.0</string>
  <key>CFBundleExecutable</key>
  <string>TermiVoice</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSMicrophoneUsageDescription</key>
  <string>TermiVoice needs microphone access to transcribe your speech into the terminal.</string>
  <key>NSSpeechRecognitionUsageDescription</key>
  <string>TermiVoice uses on-device Apple Speech Recognition for instant local dictation.</string>
</dict>
</plist>
EOF

# Recompile only if binary doesn't exist or source is newer
if [ ! -x "$BIN" ] || [ "$SRC" -nt "$BIN" ]; then
  if ! command -v swiftc >/dev/null 2>&1; then
    echo "voice-terminal: swiftc not found. Install Xcode Command Line Tools: xcode-select --install" >&2
    exit 2
  fi
  echo "Building native TermiVoice.app (Apple Speech + Voice Processing)..." >&2
  swiftc -O -framework AppKit -framework SwiftUI -framework Speech -framework AVFoundation -framework Carbon "$SRC" -o "$BIN"
  codesign --force --sign - "$APP_DIR" >/dev/null 2>&1 || true
fi

# Stop any old voice-bar or TermiVoice instance before launching fresh
pkill -f "voice-terminal/voice-bar" 2>/dev/null || true
pkill -f "TermiVoice.app/Contents/MacOS/TermiVoice" 2>/dev/null || true
sleep 0.2
open -n "$APP_DIR" --args "$SCRIPT_DIR/listen.py"
echo "✓ TermiVoice.app launched (Hybrid: Apple live + Groq/local Whisper mixed-language polish)."
