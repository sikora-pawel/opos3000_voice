import SwiftUI
import WebKit

// MARK: - Types

struct TranscriptEntry: Identifiable {
    let id = UUID()
    let speaker: Speaker
    let text: String
    let isFinal: Bool
    enum Speaker { case user, bot }
}

enum BotStatus {
    case stopped, starting, ready, error
    var label: String {
        switch self {
        case .stopped: return "Stopped"
        case .starting: return "Starting bot..."
        case .ready: return "Bot ready"
        case .error: return "Error"
        }
    }
}

// MARK: - Weak Script Message Proxy (breaks WKUserContentController retain cycle)

class WeakScriptMessageProxy: NSObject, WKScriptMessageHandler {
    weak var handler: WKScriptMessageHandler?
    init(_ handler: WKScriptMessageHandler) { self.handler = handler }
    func userContentController(_ c: WKUserContentController, didReceive msg: WKScriptMessage) {
        handler?.userContentController(c, didReceive: msg)
    }
}

// MARK: - WebRTC Coordinator

class WebRTCCoordinator: NSObject, WKScriptMessageHandler, WKUIDelegate {
    weak var appState: AppState?

    func userContentController(_ c: WKUserContentController, didReceive msg: WKScriptMessage) {
        guard let d = msg.body as? [String: Any], let type = d["type"] as? String else { return }
        DispatchQueue.main.async { [weak self] in
            guard let s = self?.appState else { return }
            switch type {
            case "status":
                switch d["status"] as? String {
                case "connected": s.isConnected = true
                case "disconnected": s.isConnected = false
                default: break
                }
            case "user-transcription":
                s.addTranscript(speaker: .user,
                    text: d["text"] as? String ?? "",
                    isFinal: d["final"] as? Bool ?? false)
            case "bot-transcription":
                s.addTranscript(speaker: .bot,
                    text: d["text"] as? String ?? "",
                    isFinal: d["final"] as? Bool ?? false)
            case "error":
                print("[WebRTC] \(d["message"] ?? "unknown error")")
            default: break
            }
        }
    }

    func webView(_ webView: WKWebView,
                 requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo,
                 type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        decisionHandler(.grant)
    }
}

// MARK: - Bot Process Manager

class BotProcessManager {
    static let shared = BotProcessManager()
    private var process: Process?
    private let serverDir = "/Users/opos3000/Projects/macos-local-voice-agents/server"

    func start(onReady: @escaping () -> Void, onError: @escaping (String) -> Void) {
        if let p = process, p.isRunning { return }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "\(serverDir)/venv/bin/python")
        p.arguments = ["bot.py", "--port", "7860"]
        p.currentDirectoryURL = URL(fileURLWithPath: serverDir)

        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "\(serverDir)/venv/bin:\(env["PATH"] ?? "")"
        env["VIRTUAL_ENV"] = "\(serverDir)/venv"
        p.environment = env

        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe

        var readyFired = false
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                // EOF — process exited, stop the handler to avoid busy loop
                handle.readabilityHandler = nil
                return
            }
            guard let text = String(data: data, encoding: .utf8) else { return }
            print("[bot] \(text)", terminator: "")
            if !readyFired && (text.contains("Uvicorn running") || text.contains("startup complete")) {
                readyFired = true
                DispatchQueue.main.async { onReady() }
            }
        }

        p.terminationHandler = { [weak self] proc in
            if !readyFired {
                // Bot exited before ready — maybe port already in use
                self?.healthCheck { up in
                    if up {
                        readyFired = true
                        onReady()
                    } else {
                        onError("Bot exited with code \(proc.terminationStatus)")
                    }
                }
            }
        }

        do {
            try p.run()
            process = p
        } catch {
            onError(error.localizedDescription)
        }
    }

    func stop() {
        if let p = process, p.isRunning {
            p.terminate()
            p.waitUntilExit()
        }
        process = nil
        killPort(7860)
    }

    private func healthCheck(completion: @escaping (Bool) -> Void) {
        var req = URLRequest(url: URL(string: "http://localhost:7860/docs")!)
        req.timeoutInterval = 2
        URLSession.shared.dataTask(with: req) { _, resp, _ in
            DispatchQueue.main.async {
                completion((resp as? HTTPURLResponse) != nil)
            }
        }.resume()
    }

    private func killPort(_ port: Int) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/lsof")
        p.arguments = ["-ti", ":\(port)"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        try? p.run()
        p.waitUntilExit()
        let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        for line in output.split(separator: "\n") {
            if let pid = Int32(line.trimmingCharacters(in: .whitespaces)) {
                kill(pid, SIGTERM)
            }
        }
    }
}

// MARK: - App State

class AppState: ObservableObject {
    @Published var botStatus: BotStatus = .stopped
    @Published var isConnected = false
    @Published var transcript: [TranscriptEntry] = []

    let webView: WKWebView
    let coordinator: WebRTCCoordinator

    init() {
        let coord = WebRTCCoordinator()
        self.coordinator = coord

        let config = WKWebViewConfiguration()
        // Enable getUserMedia for mic access (private API — guard for macOS 26+ removal)
        let prefs = config.preferences
        if prefs.responds(to: NSSelectorFromString("setMediaDevicesEnabled:")) {
            prefs.setValue(true, forKey: "mediaDevicesEnabled")
        }
        if prefs.responds(to: NSSelectorFromString("setGetUserMediaEnabled:")) {
            prefs.setValue(true, forKey: "getUserMediaEnabled")
        }
        // Allow autoplay for remote audio
        config.mediaTypesRequiringUserActionForPlayback = []
        // Script message bridge
        config.userContentController.add(WeakScriptMessageProxy(coord), name: "oposVoice")

        let wv = WKWebView(frame: NSRect(x: 0, y: 0, width: 1, height: 1), configuration: config)
        wv.uiDelegate = coord
        self.webView = wv

        // Back-reference (all stored properties set, self is available)
        coord.appState = self

        // Load WebRTC client HTML
        if let url = Bundle.main.url(forResource: "webrtc-client", withExtension: "html") {
            wv.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        }
    }

    func connect() {
        webView.evaluateJavaScript("window.oposConnect()") { _, error in
            if let error = error { print("[JS] connect error: \(error)") }
        }
    }

    func disconnect() {
        webView.evaluateJavaScript("window.oposDisconnect()") { _, error in
            if let error = error { print("[JS] disconnect error: \(error)") }
        }
    }

    func addTranscript(speaker: TranscriptEntry.Speaker, text: String, isFinal: Bool) {
        // Update last partial entry for same speaker, or append new
        if let i = transcript.indices.last,
           transcript[i].speaker == speaker && !transcript[i].isFinal {
            transcript[i] = TranscriptEntry(speaker: speaker, text: text, isFinal: isFinal)
        } else {
            transcript.append(TranscriptEntry(speaker: speaker, text: text, isFinal: isFinal))
        }
    }
}

// MARK: - Hidden WebView (embeds WKWebView in view hierarchy for media to work)

struct HiddenWebView: NSViewRepresentable {
    let webView: WKWebView
    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ v: WKWebView, context: Context) {}
}

// MARK: - Content View

struct ContentView: View {
    @StateObject private var state = AppState()

    var body: some View {
        VStack(spacing: 0) {
            // Status bar
            HStack(spacing: 8) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 8, height: 8)
                Text(statusText)
                    .font(.system(.caption, design: .monospaced))
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(nsColor: .windowBackgroundColor))

            Divider()

            // Transcript
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(state.transcript) { entry in
                            HStack(alignment: .top, spacing: 8) {
                                Text(entry.speaker == .user ? " You:" : "Opos:")
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundColor(entry.speaker == .user ? .blue : .green)
                                    .frame(width: 44, alignment: .trailing)
                                Text(entry.text)
                                    .font(.system(.body))
                                    .foregroundColor(entry.isFinal ? .primary : .secondary)
                                    .textSelection(.enabled)
                            }
                            .id(entry.id)
                        }
                    }
                    .padding(12)
                }
                .onChange(of: state.transcript.count) { _, _ in
                    if let last = state.transcript.last {
                        withAnimation(.easeOut(duration: 0.2)) {
                            proxy.scrollTo(last.id, anchor: .bottom)
                        }
                    }
                }
            }

            Divider()

            // Connect / Disconnect button
            Button(action: toggleConnection) {
                HStack {
                    Image(systemName: state.isConnected ? "mic.slash.fill" : "mic.fill")
                    Text(state.isConnected ? "Disconnect" : "Connect")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(state.isConnected ? .red : .accentColor)
            .disabled(state.botStatus != .ready && !state.isConnected)
            .controlSize(.large)
            .padding(12)
        }
        .frame(width: 340, height: 500)
        .background {
            HiddenWebView(webView: state.webView)
                .frame(width: 1, height: 1)
                .opacity(0)
        }
        .onAppear { startBot() }
    }

    private var statusColor: Color {
        switch (state.botStatus, state.isConnected) {
        case (_, true): return .green
        case (.ready, _): return .blue
        case (.starting, _): return .orange
        case (.error, _): return .red
        case (.stopped, _): return .gray
        }
    }

    private var statusText: String {
        if state.isConnected { return "Connected" }
        return state.botStatus.label
    }

    private func startBot() {
        state.botStatus = .starting
        BotProcessManager.shared.start(
            onReady: { state.botStatus = .ready },
            onError: { msg in
                print("[Bot] \(msg)")
                state.botStatus = .error
            }
        )
    }

    private func toggleConnection() {
        if state.isConnected {
            state.disconnect()
        } else {
            state.connect()
        }
    }
}

// MARK: - App Delegate

class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillTerminate(_ notification: Notification) {
        BotProcessManager.shared.stop()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

// MARK: - App

@main
struct OposVoiceApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
        .windowResizability(.contentSize)
    }
}
