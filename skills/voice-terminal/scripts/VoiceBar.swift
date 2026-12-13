import AppKit
import AVFoundation
import Speech
import SwiftUI

enum BarState: Equatable {
    case idle
    case listening
}

enum DictationLocale: String, CaseIterable {
    case en = "en-US"
    case ar = "ar-SA"

    var shortLabel: String {
        switch self {
        case .en: return "EN"
        case .ar: return "AR"
        }
    }

    var next: DictationLocale {
        self == .en ? .ar : .en
    }
}

private let contextualTechTerms: [String] = [
    "GitHub", "Claude", "Codex", "ChatGPT", "Antigravity", "Jarvis",
    "TermiVoice", "tmux", "React", "Next.js", "Python", "TypeScript",
    "Swift", "API", "PR", "commit", "push", "pull", "branch", "merge",
]

@MainActor
final class VoiceBarModel: ObservableObject {
    @Published var text: String = ""
    @Published var state: BarState = .idle
    @Published var statusNote: String = ""
    @Published var pulse: Bool = false
    @Published var locale: DictationLocale {
        didSet {
            UserDefaults.standard.set(locale.rawValue, forKey: "TermiVoiceLocale")
        }
    }

    private var audioEngine: AVAudioEngine?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var silenceTimer: Timer?
    private var baseText: String = ""
    private var heardSpeech: Bool = false
    private var lastActivityTime: Date = Date()
    private let silenceLimit: TimeInterval = 5.0

    init() {
        let saved = UserDefaults.standard.string(forKey: "TermiVoiceLocale") ?? "en-US"
        self.locale = DictationLocale(rawValue: saved) ?? .en
    }

    func toggleLocale() {
        let wasListening = (state == .listening)
        if wasListening {
            stopListening(reason: nil)
        }
        locale = locale.next
        statusNote = "Language: \(locale.shortLabel)"
        if wasListening {
            startListening()
        }
    }

    func toggleMic() {
        switch state {
        case .idle:
            requestPermissionAndStart()
        case .listening:
            stopListening(reason: "Ready — press Enter to send")
        }
    }

    private func requestPermissionAndStart() {
        let authStatus = SFSpeechRecognizer.authorizationStatus()
        switch authStatus {
        case .authorized:
            startListening()
        case .notDetermined:
            statusNote = "Allow Speech Recognition…"
            SFSpeechRecognizer.requestAuthorization { status in
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    if status == .authorized {
                        self.startListening()
                    } else {
                        self.statusNote = "Enable Speech in System Settings → Privacy"
                    }
                }
            }
        case .denied, .restricted:
            statusNote = "Enable Speech in System Settings → Privacy"
        @unknown default:
            statusNote = "Speech permission unavailable"
        }
    }

    private func startListening() {
        stopListening(reason: nil)

        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: locale.rawValue)),
              recognizer.isAvailable
        else {
            statusNote = "Speech recognizer unavailable for \(locale.shortLabel)"
            return
        }

        let engine = AVAudioEngine()
        let inputNode = engine.inputNode

        // Activate MacBook hardware Voice Processing (beamforming + noise cancellation + AGC)
        try? inputNode.setVoiceProcessingEnabled(true)

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        request.contextualStrings = contextualTechTerms
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }

        let recordingFormat = inputNode.outputFormat(forBus: 0)
        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: recordingFormat) { buffer, _ in
            request.append(buffer)
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            statusNote = "Mic error: \(error.localizedDescription)"
            return
        }

        self.audioEngine = engine
        self.recognitionRequest = request
        self.baseText = self.text.trimmingCharacters(in: .whitespacesAndNewlines)
        self.heardSpeech = false
        self.lastActivityTime = Date()
        self.state = .listening
        self.pulse = true
        self.statusNote = "Listening (\(locale.shortLabel))…"

        self.recognitionTask = recognizer.recognitionTask(with: request) { result, error in
            let bestText = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let hasError = (error != nil)

            DispatchQueue.main.async { [weak self] in
                guard let self, self.state == .listening else { return }

                if let spoken = bestText, !spoken.isEmpty {
                    let combined = self.baseText.isEmpty ? spoken : self.baseText + " " + spoken
                    if combined != self.text {
                        self.text = combined
                        self.heardSpeech = true
                        self.lastActivityTime = Date()
                    }
                }

                if isFinal {
                    self.stopListening(reason: "Ready — press Enter to send")
                } else if hasError && !self.heardSpeech {
                    self.stopListening(reason: "No speech detected")
                } else if hasError {
                    self.stopListening(reason: "Ready — press Enter to send")
                }
            }
        }

        // Auto-stop after 5 seconds of silence once speech begins (or 15s initial wait)
        silenceTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.state == .listening else { return }
                let elapsed = Date().timeIntervalSince(self.lastActivityTime)
                if self.heardSpeech && elapsed >= self.silenceLimit {
                    self.stopListening(reason: "Ready — press Enter to send")
                } else if !self.heardSpeech && elapsed >= 15.0 {
                    self.stopListening(reason: "No speech detected")
                }
            }
        }
    }

    func stopListening(reason: String?) {
        silenceTimer?.invalidate()
        silenceTimer = nil

        if let engine = audioEngine {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
        }
        recognitionRequest?.endAudio()
        recognitionTask?.cancel()

        audioEngine = nil
        recognitionRequest = nil
        recognitionTask = nil
        state = .idle
        pulse = false
        if let reason {
            statusNote = reason
        }
    }

    func sendToTerminal() {
        if state == .listening {
            stopListening(reason: nil)
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if let tmux = findTmux(), let target = findTargetPane(tmux: tmux) {
            text = ""
            statusNote = "Sending…"
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self else { return }
                let rc1 = Self.runCommandSync(tmux, args: ["send-keys", "-t", target, "-l", "--", trimmed])
                Thread.sleep(forTimeInterval: 0.45)
                let rc2 = Self.runCommandSync(tmux, args: ["send-keys", "-t", target, "Enter"])
                DispatchQueue.main.async {
                    self.statusNote = (rc1 == 0 && rc2 == 0) ? "Sent to terminal ✓" : "Send failed (tmux)"
                }
            }
        } else {
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(trimmed, forType: .string)
            text = ""
            statusNote = "Copied to clipboard ✓"
        }
    }

    private func findTmux() -> String? {
        for candidate in ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"] {
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    private func findTargetPane(tmux: String) -> String? {
        if let out = Self.runCommandOutputSync(
            tmux,
            args: ["list-panes", "-a", "-F", "#{session_attached} #{window_active} #{pane_active} #{pane_id}"]
        ) {
            for line in out.split(separator: "\n") {
                let parts = line.split(separator: " ")
                if parts.count == 4, parts[0] == "1", parts[1] == "1", parts[2] == "1" {
                    return String(parts[3])
                }
            }
        }
        for fallback in ["jarvis-agy:0", "jarvis:0"] {
            let sess = fallback.split(separator: ":").first.map(String.init) ?? fallback
            if Self.runCommandSync(tmux, args: ["has-session", "-t", sess]) == 0 {
                return fallback
            }
        }
        return nil
    }

    @discardableResult
    private nonisolated static func runCommandSync(_ path: String, args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            p.waitUntilExit()
            return p.terminationStatus
        } catch {
            return -1
        }
    }

    private nonisolated static func runCommandOutputSync(_ path: String, args: [String]) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            p.waitUntilExit()
            guard p.terminationStatus == 0 else { return nil }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            return String(data: data, encoding: .utf8)
        } catch {
            return nil
        }
    }
}

struct VoiceBarView: View {
    @ObservedObject var model: VoiceBarModel
    let onClose: () -> Void

    var body: some View {
        HStack(spacing: 11) {
            // Left status badge
            Group {
                if model.state == .listening {
                    Circle()
                        .fill(Color(red: 1.0, green: 0.37, blue: 0.34))
                        .frame(width: 9, height: 9)
                        .scaleEffect(model.pulse ? 1.25 : 0.85)
                        .animation(.easeInOut(duration: 0.6).repeatForever(autoreverses: true), value: model.pulse)
                } else {
                    Image(systemName: "sparkles")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(Color(red: 0.48, green: 0.68, blue: 1.0))
                }
            }
            .frame(width: 18)

            // Center text input / instant auto-scrolling live transcript
            VStack(alignment: .leading, spacing: 1) {
                if model.state == .listening {
                    ScrollViewReader { proxy in
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 0) {
                                Text(
                                    model.text.isEmpty
                                        ? "Listening… click stop or pause 5s"
                                        : model.text
                                )
                                .font(.system(size: 14, weight: .regular))
                                .foregroundColor(model.text.isEmpty ? Color.white.opacity(0.45) : .white)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)

                                Color.clear
                                    .frame(width: 8, height: 1)
                                    .id("liveEnd")
                            }
                        }
                        .onChange(of: model.text) { _, _ in
                            withAnimation(.easeOut(duration: 0.12)) {
                                proxy.scrollTo("liveEnd", anchor: .trailing)
                            }
                        }
                        .onAppear {
                            proxy.scrollTo("liveEnd", anchor: .trailing)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    TextField(
                        "Speak or type anything for your terminal…",
                        text: $model.text
                    )
                    .textFieldStyle(.plain)
                    .font(.system(size: 14, weight: .regular))
                    .foregroundColor(.white)
                    .onSubmit {
                        model.sendToTerminal()
                    }
                }

                if !model.statusNote.isEmpty && model.state == .idle {
                    Text(model.statusNote)
                        .font(.system(size: 10.5, weight: .regular))
                        .foregroundColor(Color.white.opacity(0.45))
                }
            }

            // Compact language switcher (EN / AR)
            Button(action: { model.toggleLocale() }) {
                Text(model.locale.shortLabel)
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundColor(Color.white.opacity(0.70))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.white.opacity(0.08))
                    )
            }
            .buttonStyle(.plain)
            .help("Switch dictation language (EN / AR)")

            // Right mic / stop button
            Button(action: { model.toggleMic() }) {
                Image(systemName: model.state == .listening ? "stop.fill" : "mic.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(
                        model.state == .listening
                            ? Color(red: 1.0, green: 0.37, blue: 0.34)
                            : Color.white.opacity(0.82)
                    )
                    .frame(width: 30, height: 30)
                    .background(
                        Circle()
                            .fill(
                                model.state == .listening
                                    ? Color(red: 1.0, green: 0.37, blue: 0.34).opacity(0.18)
                                    : Color.white.opacity(0.08)
                            )
                    )
            }
            .buttonStyle(.plain)
            .help(model.state == .listening ? "Stop dictating" : "Start live voice dictation")

            // Send button
            Button(action: { model.sendToTerminal() }) {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 24))
                    .foregroundColor(
                        model.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            ? Color.white.opacity(0.22)
                            : Color.white.opacity(0.92)
                    )
            }
            .buttonStyle(.plain)
            .disabled(model.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .help("Send to active terminal")

            // Subtle close button
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(Color.white.opacity(0.35))
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
            .help("Close floating bar")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .frame(width: 700, height: 54)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(red: 0.10, green: 0.12, blue: 0.16).opacity(0.95))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color.white.opacity(0.18), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.45), radius: 18, x: 0, y: 8)
    }
}

final class FloatingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var panel: FloatingPanel?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let model = VoiceBarModel()
        let view = VoiceBarView(model: model) {
            NSApp.terminate(nil)
        }

        let panel = FloatingPanel(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 54),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = NSHostingView(rootView: view)

        if let screen = NSScreen.main {
            let vf = screen.visibleFrame
            let x = vf.origin.x + (vf.width - 700) / 2.0
            let y = vf.origin.y + 42.0
            panel.setFrameOrigin(NSPoint(x: x, y: y))
        }

        panel.orderFrontRegardless()
        self.panel = panel
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
