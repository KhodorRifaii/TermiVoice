import AppKit
import SwiftUI

final class LockedLineBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = ""

    func appendAndPopLines(_ str: String) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        pending += str
        var lines: [String] = []
        while let nl = pending.firstIndex(of: "\n") {
            lines.append(String(pending[..<nl]))
            pending = String(pending[pending.index(after: nl)...])
        }
        return lines
    }
}

enum BarState: Equatable {
    case idle
    case listening
    case transcribing
}

@MainActor
final class VoiceBarModel: ObservableObject {
    @Published var text: String = ""
    @Published var state: BarState = .idle
    @Published var statusNote: String = ""
    @Published var pulse: Bool = false

    private var process: Process?
    private let listenScript: String

    init(listenScript: String) {
        self.listenScript = listenScript
    }

    func toggleMic() {
        switch state {
        case .idle:
            startListening()
        case .listening:
            stopListeningNow()
        case .transcribing:
            break
        }
    }

    private func startListening() {
        statusNote = "Listening live…"
        state = .listening
        pulse = true
        let baseText = self.text.trimmingCharacters(in: .whitespacesAndNewlines)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        proc.arguments = ["python3", "-u", listenScript, "--silence", "5.0", "--stream-partials"]

        var env = ProcessInfo.processInfo.environment
        let extraPath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        env["PATH"] = extraPath + ":" + (env["PATH"] ?? "")
        proc.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        // Stream live partial transcripts into the text field while speaking
        let errHandle = errPipe.fileHandleForReading
        let lineBuffer = LockedLineBuffer()
        errHandle.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty, let str = String(data: chunk, encoding: .utf8) else { return }
            let lines = lineBuffer.appendAndPopLines(str)

            for line in lines {
                if line.hasPrefix("PARTIAL:") {
                    let partial = String(line.dropFirst("PARTIAL:".count))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !partial.isEmpty else { continue }
                    DispatchQueue.main.async {
                        guard let self, self.state == .listening else { return }
                        self.text = baseText.isEmpty ? partial : baseText + " " + partial
                    }
                }
            }
        }

        self.process = proc

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                try proc.run()
                proc.waitUntilExit()
                errHandle.readabilityHandler = nil
                let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                let transcript = String(data: outData, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let code = proc.terminationStatus

                DispatchQueue.main.async {
                    guard let self else { return }
                    self.process = nil
                    self.state = .idle
                    self.pulse = false

                    if code == 0, !transcript.isEmpty {
                        self.text = baseText.isEmpty ? transcript : baseText + " " + transcript
                        self.statusNote = "Ready — press Enter to send"
                    } else if code == 130 {
                        self.text = baseText
                        self.statusNote = "Cancelled"
                    } else {
                        self.text = baseText
                        self.statusNote = "No speech detected"
                    }
                }
            } catch {
                errHandle.readabilityHandler = nil
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.process = nil
                    self.state = .idle
                    self.pulse = false
                    self.statusNote = "Mic error"
                }
            }
        }
    }

    func stopListeningNow() {
        guard let proc = process, proc.isRunning else { return }
        state = .transcribing
        pulse = false
        kill(proc.processIdentifier, SIGUSR1)
    }

    func cancelListening() {
        guard let proc = process, proc.isRunning else { return }
        proc.interrupt()
        process = nil
        state = .idle
        pulse = false
        statusNote = "Cancelled"
    }

    func sendToTerminal() {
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
        // Prefer active visible pane in an attached tmux session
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
        HStack(spacing: 12) {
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
                case .transcribing:
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.75)
                }
            }
            .frame(width: 18)

            // Center text input / auto-scrolling live transcript preview
            VStack(alignment: .leading, spacing: 1) {
                if model.state == .listening || model.state == .transcribing {
                    ScrollViewReader { proxy in
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 0) {
                                Text(
                                    model.text.isEmpty
                                        ? (model.state == .transcribing
                                            ? "Transcribing…"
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
                        .onChange(of: model.text) { _ in
                            withAnimation(.easeOut(duration: 0.15)) {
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

            // Right mic / stop button (matching the clean right-side icon in the reference)
            Button(action: { model.toggleMic() }) {
                Image(systemName: model.state == .listening ? "stop.fill" : "mic.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(
                        model.state == .listening
                            ? Color(red: 1.0, green: 0.37, blue: 0.34)
                            : Color.white.opacity(0.78)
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
            .help(model.state == .listening ? "Stop & transcribe now" : "Start voice dictation (5s silence auto-stop)")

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
        .frame(width: 680, height: 54)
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
    private let listenScript: String

    init(listenScript: String) {
        self.listenScript = listenScript
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let model = VoiceBarModel(listenScript: listenScript)
        let view = VoiceBarView(model: model) {
            NSApp.terminate(nil)
        }

        let panel = FloatingPanel(
            contentRect: NSRect(x: 0, y: 0, width: 680, height: 54),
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
            let x = vf.origin.x + (vf.width - 680) / 2.0
            let y = vf.origin.y + 42.0
            panel.setFrameOrigin(NSPoint(x: x, y: y))
        }

        panel.orderFrontRegardless()
        self.panel = panel
    }
}

// Entry point
MainActor.assumeIsolated {
    let scriptArg = CommandLine.arguments.count > 1
        ? CommandLine.arguments[1]
        : (NSHomeDirectory() + "/.agents/skills/voice-terminal/scripts/listen.py")

    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let delegate = AppDelegate(listenScript: scriptArg)
    app.delegate = delegate
    app.run()
}
