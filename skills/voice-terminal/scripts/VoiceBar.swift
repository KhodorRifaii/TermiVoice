import AppKit
import AVFoundation
import Carbon
import Speech
import SwiftUI

enum BarState: Equatable {
    case idle
    case listening
    case polishing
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

private func debugLog(_ msg: String) {
    let line = "\(ISO8601DateFormatter().string(from: Date())) \(msg)\n"
    let logDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs")
    let url = logDir.appendingPathComponent("termivoice.log")
    if let data = line.data(using: .utf8) {
        if FileManager.default.fileExists(atPath: url.path),
           let fh = try? FileHandle(forWritingTo: url) {
            fh.seekToEndOfFile()
            fh.write(data)
            try? fh.close()
        } else {
            try? data.write(to: url, options: .atomic)
        }
    }
}

/// Thread-safe audio writer that records AVAudioEngine's mic buffers
final class DenoisedWavRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var file: AVAudioFile?
    private var converter: AVAudioConverter?
    private let targetFormat: AVAudioFormat
    let fileURL: URL

    init?(inputFormat: AVAudioFormat) {
        guard let fmt = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: 16000,
            channels: 1,
            interleaved: true
        ) else {
            return nil
        }
        self.targetFormat = fmt
        self.fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("termivoice-\(UUID().uuidString).wav")

        guard let conv = AVAudioConverter(from: inputFormat, to: fmt) else {
            return nil
        }
        self.converter = conv

        do {
            self.file = try AVAudioFile(
                forWriting: fileURL,
                settings: fmt.settings,
                commonFormat: .pcmFormatInt16,
                interleaved: true
            )
        } catch {
            return nil
        }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        defer { lock.unlock() }
        guard let file, let converter else { return }

        let ratio = targetFormat.sampleRate / buffer.format.sampleRate
        let outFrames = AVAudioFrameCount(max(1, Double(buffer.frameLength) * ratio + 64))
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outFrames) else {
            return
        }

        var error: NSError?
        var consumed = false
        let inputBlock: AVAudioConverterInputBlock = { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return buffer
        }

        let status = converter.convert(to: outBuf, error: &error, withInputFrom: inputBlock)
        if status != .error && outBuf.frameLength > 0 {
            try? file.write(from: outBuf)
        }
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        file = nil
        converter = nil
    }
}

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

    private let listenScript: String
    private var audioEngine: AVAudioEngine?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var wavRecorder: DenoisedWavRecorder?
    private var silenceTimer: Timer?
    private var baseText: String = ""
    private var heardSpeech: Bool = false
    private var lastActivityTime: Date = Date()
    private let silenceLimit: TimeInterval = 5.0

    init(listenScript: String) {
        self.listenScript = listenScript
        let saved = UserDefaults.standard.string(forKey: "TermiVoiceLocale") ?? "en-US"
        self.locale = DictationLocale(rawValue: saved) ?? .en
    }

    func toggleLocale() {
        let wasListening = (state == .listening)
        if wasListening {
            stopAndPolish(runPolish: false, reason: nil)
        }
        locale = locale.next
        statusNote = "Live preview: \(locale.shortLabel) · Final: Mixed EN/AR"
        if wasListening {
            startListening()
        }
    }

    func toggleMic() {
        switch state {
        case .idle:
            requestPermissionAndStart()
        case .listening:
            stopAndPolish(runPolish: true, reason: nil)
        case .polishing:
            break
        }
    }

    private func requestPermissionAndStart() {
        let authStatus = SFSpeechRecognizer.authorizationStatus()
        debugLog("requestPermissionAndStart speechAuth=\(authStatus.rawValue)")
        switch authStatus {
        case .authorized:
            checkMicAndStart()
        case .notDetermined:
            NSApp.activate(ignoringOtherApps: true)
            statusNote = "Allow Speech Recognition…"
            SFSpeechRecognizer.requestAuthorization { [weak self] status in
                DispatchQueue.main.async {
                    guard let self else { return }
                    debugLog("speechAuth callback=\(status.rawValue)")
                    if status == .authorized {
                        self.checkMicAndStart()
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

    private func checkMicAndStart() {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            startListening()
        case .notDetermined:
            NSApp.activate(ignoringOtherApps: true)
            statusNote = "Allow Microphone access…"
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self else { return }
                    debugLog("micAuth granted=\(granted)")
                    if granted {
                        self.startListening()
                    } else {
                        self.statusNote = "Enable Microphone in System Settings → Privacy"
                    }
                }
            }
        case .denied, .restricted:
            statusNote = "Enable Microphone in System Settings → Privacy"
        @unknown default:
            startListening()
        }
    }

    private func startListening() {
        stopAndPolish(runPolish: false, reason: nil)

        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: locale.rawValue)),
              recognizer.isAvailable
        else {
            debugLog("recognizer unavailable for \(locale.rawValue)")
            statusNote = "Speech recognizer unavailable for \(locale.shortLabel)"
            return
        }

        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let recordingFormat = inputNode.outputFormat(forBus: 0)
        debugLog("startListening locale=\(locale.rawValue) format=\(recordingFormat.sampleRate)Hz ch=\(recordingFormat.channelCount)")

        guard recordingFormat.sampleRate > 0 && recordingFormat.channelCount > 0 else {
            statusNote = "No active microphone input"
            return
        }

        let recorder = DenoisedWavRecorder(inputFormat: recordingFormat)

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        request.contextualStrings = contextualTechTerms
        request.requiresOnDeviceRecognition = false

        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: recordingFormat) { buffer, _ in
            request.append(buffer)
            recorder?.append(buffer)
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            recorder?.close()
            debugLog("engine.start error: \(error)")
            statusNote = "Mic error: \(error.localizedDescription)"
            return
        }

        self.audioEngine = engine
        self.recognitionRequest = request
        self.wavRecorder = recorder
        self.baseText = self.text.trimmingCharacters(in: .whitespacesAndNewlines)
        self.heardSpeech = false
        self.lastActivityTime = Date()
        self.state = .listening
        self.pulse = true
        self.statusNote = "Listening (\(locale.shortLabel))…"

        self.recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let bestText = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let errDesc = error?.localizedDescription

            DispatchQueue.main.async {
                guard let self, self.state == .listening else { return }

                if let spoken = bestText, !spoken.isEmpty {
                    let combined = self.baseText.isEmpty ? spoken : self.baseText + " " + spoken
                    if combined != self.text {
                        self.text = combined
                        self.heardSpeech = true
                        self.lastActivityTime = Date()
                    }
                }

                if let errDesc {
                    debugLog("recognitionTask error: \(errDesc)")
                }

                if isFinal {
                    self.stopAndPolish(runPolish: true, reason: nil)
                } else if let errDesc, !self.heardSpeech {
                    self.stopAndPolish(runPolish: false, reason: "Speech: \(errDesc)")
                } else if errDesc != nil {
                    self.stopAndPolish(runPolish: true, reason: nil)
                }
            }
        }

        // Auto-stop after 5 seconds of silence once speech begins (or 15s initial wait)
        silenceTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.state == .listening else { return }
                let elapsed = Date().timeIntervalSince(self.lastActivityTime)
                if self.heardSpeech && elapsed >= self.silenceLimit {
                    self.stopAndPolish(runPolish: true, reason: nil)
                } else if !self.heardSpeech && elapsed >= 15.0 {
                    self.stopAndPolish(runPolish: false, reason: "No speech detected")
                }
            }
        }
    }

    func stopAndPolish(runPolish: Bool, reason: String?) {
        silenceTimer?.invalidate()
        silenceTimer = nil

        if let engine = audioEngine {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
        }
        recognitionRequest?.endAudio()
        recognitionTask?.cancel()

        let recordedURL = wavRecorder?.fileURL
        wavRecorder?.close()

        audioEngine = nil
        recognitionRequest = nil
        recognitionTask = nil
        wavRecorder = nil
        pulse = false

        guard runPolish, let wavURL = recordedURL, FileManager.default.fileExists(atPath: wavURL.path) else {
            if let wavURL = recordedURL {
                try? FileManager.default.removeItem(at: wavURL)
            }
            state = .idle
            if let reason { statusNote = reason }
            return
        }

        // Run multilingual/dialect polish pass (Groq whisper-large-v3 if key set -> local Whisper fallback)
        state = .polishing
        statusNote = "Polishing mixed languages & dialects…"
        let scriptPath = self.listenScript
        let savedBase = self.baseText
        let fallbackLive = self.text

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let polished = Self.runHybridTranscribe(scriptPath: scriptPath, wavPath: wavURL.path)
            try? FileManager.default.removeItem(at: wavURL)

            DispatchQueue.main.async {
                guard let self else { return }
                self.state = .idle
                if let finalSpoken = polished, !finalSpoken.isEmpty {
                    self.text = savedBase.isEmpty ? finalSpoken : savedBase + " " + finalSpoken
                    self.statusNote = "Ready — press Enter to send"
                } else if !fallbackLive.isEmpty {
                    self.text = fallbackLive
                    self.statusNote = "Ready — press Enter to send"
                } else {
                    self.statusNote = "No speech detected"
                }
            }
        }
    }

    func sendToTerminal() {
        if state == .listening {
            stopAndPolish(runPolish: false, reason: nil)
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

    private nonisolated static func runHybridTranscribe(scriptPath: String, wavPath: String) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["python3", scriptPath, "--transcribe-wav", wavPath, "--lang", "auto"]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:" + (env["PATH"] ?? "")
        p.environment = env
        let outPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            p.waitUntilExit()
            guard p.terminationStatus == 0 else { return nil }
            let data = outPipe.fileHandleForReading.readDataToEndOfFile()
            return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            return nil
        }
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
                switch model.state {
                case .idle:
                    Image(systemName: "sparkles")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(Color(red: 0.48, green: 0.68, blue: 1.0))
                case .listening:
                    Circle()
                        .fill(Color(red: 1.0, green: 0.37, blue: 0.34))
                        .frame(width: 9, height: 9)
                        .scaleEffect(model.pulse ? 1.25 : 0.85)
                        .animation(.easeInOut(duration: 0.6).repeatForever(autoreverses: true), value: model.pulse)
                case .polishing:
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.75)
                }
            }
            .frame(width: 18)

            // Center text input / instant auto-scrolling live transcript
            VStack(alignment: .leading, spacing: 1) {
                if model.state == .listening || model.state == .polishing {
                    ScrollViewReader { proxy in
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 0) {
                                Text(
                                    model.text.isEmpty
                                        ? (model.state == .polishing
                                            ? "Polishing mixed languages…"
                                            : "Listening… click stop or pause 5s")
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
                        "Speak (EN / AR / mixed) or type for your terminal…",
                        text: $model.text
                    )
                    .textFieldStyle(.plain)
                    .font(.system(size: 14, weight: .regular))
                    .foregroundColor(.white)
                    .onSubmit {
                        model.sendToTerminal()
                    }
                }

                if !model.statusNote.isEmpty && model.state != .listening {
                    Text(model.statusNote)
                        .font(.system(size: 10.5, weight: .regular))
                        .foregroundColor(Color.white.opacity(0.45))
                }
            }

            // Compact live-preview language toggle (EN / AR) — final pass is always auto mixed!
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
            .help("Live preview language (final pass auto-detects mixed EN/AR & dialects)")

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
            .disabled(model.state == .polishing)
            .help(model.state == .listening ? "Stop & polish now" : "Start live voice dictation")

            // Send button
            Button(action: { model.sendToTerminal() }) {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 24))
                    .foregroundColor(
                        model.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.state == .polishing
                            ? Color.white.opacity(0.22)
                            : Color.white.opacity(0.92)
                    )
            }
            .buttonStyle(.plain)
            .disabled(model.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.state == .polishing)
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
    private var model: VoiceBarModel?
    private var hotKeyRef: EventHotKeyRef?
    private var hotKeyHandlerRef: EventHandlerRef?
    private var toggleSignalSource: DispatchSourceSignal?
    private let listenScript: String

    init(listenScript: String) {
        self.listenScript = listenScript
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let model = VoiceBarModel(listenScript: listenScript)
        self.model = model

        let panel = FloatingPanel(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 54),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        let view = VoiceBarView(model: model) { [weak panel] in
            if NSEvent.modifierFlags.contains(.option) {
                NSApp.terminate(nil)
            } else {
                panel?.orderOut(nil)
            }
        }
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
        registerGlobalCmdTHotKey()

        // Instant toggle via SIGUSR2 (used by tmux Ctrl+G and clicking 🎙 in status bar)
        signal(SIGUSR2, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: SIGUSR2, queue: .main)
        src.setEventHandler { [weak self] in
            self?.handleGlobalHotKey()
        }
        src.resume()
        self.toggleSignalSource = src
    }

    private func registerGlobalCmdTHotKey() {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, _, userData in
                guard let userData else { return noErr }
                let delegate = Unmanaged<AppDelegate>.fromOpaque(userData).takeUnretainedValue()
                DispatchQueue.main.async {
                    delegate.handleGlobalHotKey()
                }
                return noErr
            },
            1,
            &eventType,
            selfPtr,
            &hotKeyHandlerRef
        )

        let hotKeyID = EventHotKeyID(signature: OSType(0x54564F43), id: 1) // 'TVOC'
        // kVK_ANSI_T = 17, cmdKey = Cmd+T
        RegisterEventHotKey(
            UInt32(kVK_ANSI_T),
            UInt32(cmdKey),
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
    }

    private func handleGlobalHotKey() {
        guard let panel else { return }
        if panel.isVisible {
            panel.orderOut(nil)
        } else {
            panel.orderFrontRegardless()
            panel.makeKey()
        }
    }
}

MainActor.assumeIsolated {
    let defaultScript = NSHomeDirectory() + "/.agents/skills/voice-terminal/scripts/listen.py"
    let scriptArg = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : defaultScript
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate = AppDelegate(listenScript: scriptArg)
    app.delegate = delegate
    app.run()
}
