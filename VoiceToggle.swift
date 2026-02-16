import AppKit

class VoiceDelegate: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem!
    var process: Process?
    var toggleItem: NSMenuItem!

    var isRunning: Bool { process?.isRunning == true }

    func applicationDidFinishLaunching(_ n: Notification) {
        NSApp.setActivationPolicy(.accessory)

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        let menu = NSMenu()
        toggleItem = NSMenuItem(title: "Start", action: #selector(toggle), keyEquivalent: "")
        toggleItem.target = self
        menu.addItem(toggleItem)
        menu.addItem(.separator())
        let quitItem = NSMenuItem(title: "Quit", action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
        statusItem.menu = menu

        updateUI()
    }

    @objc func toggle() {
        if isRunning { stop() } else { start() }
    }

    func start() {
        let logPath = "/tmp/voice-assistant.log"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/Users/opos3000/Projects/macos-local-voice-agents/server/venv/bin/python")
        p.arguments = ["-u", "/Users/opos3000/Projects/macos-local-voice-agents/voice.py"]
        p.currentDirectoryURL = URL(fileURLWithPath: "/Users/opos3000/Projects/macos-local-voice-agents")
        FileManager.default.createFile(atPath: logPath, contents: nil)
        let logHandle = FileHandle(forWritingAtPath: logPath)!
        logHandle.seekToEndOfFile()
        p.standardOutput = logHandle
        p.standardError = logHandle
        p.terminationHandler = { [weak self] proc in
            logHandle.closeFile()
            DispatchQueue.main.async { self?.updateUI() }
        }
        do {
            try p.run()
            process = p
        } catch {
            print("Failed to start: \(error)")
        }
        updateUI()
    }

    func stop() {
        process?.terminate()
        process?.waitUntilExit()
        process = nil
        updateUI()
    }

    func updateUI() {
        let img: NSImage?
        if isRunning {
            img = NSImage(systemSymbolName: "waveform", accessibilityDescription: "Voice active")
            toggleItem.title = "Stop"
        } else {
            img = NSImage(systemSymbolName: "mic.slash", accessibilityDescription: "Voice off")
            toggleItem.title = "Start"
        }
        statusItem.button?.image = img
    }

    @objc func quit() {
        stop()
        NSApp.terminate(nil)
    }
}

let app = NSApplication.shared
let delegate = VoiceDelegate()
app.delegate = delegate
app.run()
