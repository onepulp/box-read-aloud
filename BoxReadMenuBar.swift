import Cocoa
import Carbon.HIToolbox
import AVFoundation

enum PlaybackState {
    case idle
    case playing
    case paused
}

class ShortcutRecorderWindow: NSWindow {
    var onRecord: ((UInt32, UInt32) -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == UInt16(kVK_Escape) {
            close()
            return
        }

        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if flags.intersection([.command, .option, .control]).isEmpty {
            NSSound.beep()
            return
        }

        var carbonMods: UInt32 = 0
        if flags.contains(.command) { carbonMods |= UInt32(cmdKey) }
        if flags.contains(.option) { carbonMods |= UInt32(optionKey) }
        if flags.contains(.control) { carbonMods |= UInt32(controlKey) }
        if flags.contains(.shift) { carbonMods |= UInt32(shiftKey) }

        onRecord?(UInt32(event.keyCode), carbonMods)
        close()
    }
}

class AppDelegate: NSObject, NSApplicationDelegate, AVAudioPlayerDelegate {
    private var statusItem: NSStatusItem!
    private var timer: Timer?
    private var playbackState: PlaybackState = .idle
    private var hotKeyRef: EventHotKeyRef?
    private var handlerInstalled = false
    private var recorderWindow: ShortcutRecorderWindow?

    private var audioPlayer: AVAudioPlayer?
    private var currentFileURL: URL?

    private let ttsRunner = "\(NSHomeDirectory())/.local/bin/box-read-aloud"
    private let queueDir = "/tmp/box_read_queue"
    private let keychainService = "box-read-aloud-gcloud-tts"
    private let keyCodePref = "hotKeyCode"
    private let modsPref = "hotKeyModifiers"
    private let speedPref = "speakingRate"
    private let voicePref = "gcloudVoice"

    private let availableSpeeds: [(String, Double)] = [
        ("0.75x (Slow)", 0.75),
        ("1.0x (Normal)", 1.0),
        ("1.25x", 1.25),
        ("1.5x", 1.5),
        ("1.75x", 1.75),
        ("2.0x (Fast)", 2.0),
    ]

    private let availableVoices: [(String, String)] = [
        ("Aoede (Female)", "en-US-Chirp3-HD-Aoede"),
        ("Kore (Female)", "en-US-Chirp3-HD-Kore"),
        ("Leda (Female)", "en-US-Chirp3-HD-Leda"),
        ("Zephyr (Female)", "en-US-Chirp3-HD-Zephyr"),
        ("Puck (Male)", "en-US-Chirp3-HD-Puck"),
        ("Charon (Male)", "en-US-Chirp3-HD-Charon"),
        ("Fenrir (Male)", "en-US-Chirp3-HD-Fenrir"),
        ("Orus (Male)", "en-US-Chirp3-HD-Orus"),
    ]

    private var currentKeyCode: UInt32 {
        let val = UserDefaults.standard.object(forKey: keyCodePref) as? UInt32
        return val ?? UInt32(kVK_ANSI_R)
    }

    private var currentMods: UInt32 {
        let val = UserDefaults.standard.object(forKey: modsPref) as? UInt32
        return val ?? UInt32(optionKey | shiftKey)
    }

    private var currentSpeed: Double {
        let val = UserDefaults.standard.object(forKey: speedPref) as? Double
        return val ?? 1.0
    }

    private var currentVoice: String {
        return UserDefaults.standard.string(forKey: voicePref) ?? "en-US-Chirp3-HD-Aoede"
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.autosaveName = "BoxReadAloud"
        statusItem.isVisible = true

        if let button = statusItem.button {
            button.target = self
            button.action = #selector(handleClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            let img = NSImage(systemSymbolName: "book.fill", accessibilityDescription: "Box Read Aloud")
            img?.isTemplate = true
            button.image = img
            button.title = ""
        }

        registerGlobalHotKey(keyCode: currentKeyCode, modifiers: currentMods)
        updateStatus()
        timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            self?.pollQueueAndStatus()
        }
    }

    private func pollQueueAndStatus() {
        if audioPlayer == nil {
            playNextQueuedFile()
        }
        updateStatus()
    }

    private func playNextQueuedFile() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(atPath: queueDir) else { return }
        let wavs = files.filter { $0.hasSuffix(".wav") }.sorted()
        guard let nextName = wavs.first else { return }

        let url = URL(fileURLWithPath: queueDir).appendingPathComponent(nextName)
        do {
            let player = try AVAudioPlayer(contentsOf: url)
            player.delegate = self
            player.enableRate = true
            player.rate = Float(currentSpeed)
            player.prepareToPlay()
            audioPlayer = player
            currentFileURL = url
            player.play()
        } catch {
            try? fm.removeItem(at: url)
        }
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        if let url = currentFileURL {
            try? FileManager.default.removeItem(at: url)
        }
        audioPlayer = nil
        currentFileURL = nil
        playNextQueuedFile()
        updateStatus()
    }

    private func registerGlobalHotKey(keyCode: UInt32, modifiers: UInt32) {
        if let existing = hotKeyRef {
            UnregisterEventHotKey(existing)
            hotKeyRef = nil
        }

        if !handlerInstalled {
            var eventSpec = EventTypeSpec(
                eventClass: OSType(kEventClassKeyboard),
                eventKind: UInt32(kEventHotKeyPressed)
            )
            let selfPtr = Unmanaged.passUnretained(self).toOpaque()
            InstallEventHandler(
                GetApplicationEventTarget(),
                { _, _, userData in
                    guard let userData = userData else { return noErr }
                    let delegate = Unmanaged<AppDelegate>.fromOpaque(userData).takeUnretainedValue()
                    DispatchQueue.main.async {
                        delegate.togglePrimaryAction()
                    }
                    return noErr
                },
                1,
                &eventSpec,
                selfPtr,
                nil
            )
            handlerInstalled = true
        }

        let hotKeyID = EventHotKeyID(signature: OSType(0x42524144), id: 1) // 'BRAD'
        RegisterEventHotKey(
            keyCode,
            modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
    }

    private func togglePrimaryAction() {
        switch currentPlaybackState() {
        case .playing:
            pauseSpeaking()
        case .paused:
            resumeSpeaking()
        case .idle:
            startReading()
        }
    }

    @objc private func handleClick(_ sender: NSStatusBarButton) {
        guard let event = NSApp.currentEvent else { return }

        if event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
            showContextMenu()
        } else {
            togglePrimaryAction()
        }
    }

    private func showContextMenu() {
        let menu = NSMenu()
        let shortcutStr = formatHotKey(keyCode: currentKeyCode, modifiers: currentMods)
        let stateNow = currentPlaybackState()

        switch stateNow {
        case .playing:
            let pauseItem = NSMenuItem(title: "Pause (\(shortcutStr))", action: #selector(pauseSpeakingAction), keyEquivalent: "")
            pauseItem.target = self
            menu.addItem(pauseItem)

            let stopItem = NSMenuItem(title: "Stop Audio", action: #selector(stopSpeakingAction), keyEquivalent: "")
            stopItem.target = self
            menu.addItem(stopItem)

        case .paused:
            let resumeItem = NSMenuItem(title: "Resume (\(shortcutStr))", action: #selector(resumeSpeakingAction), keyEquivalent: "")
            resumeItem.target = self
            menu.addItem(resumeItem)

            let stopItem = NSMenuItem(title: "Stop Audio", action: #selector(stopSpeakingAction), keyEquivalent: "")
            stopItem.target = self
            menu.addItem(stopItem)

        case .idle:
            let readItem = NSMenuItem(title: "Read Box Aloud (\(shortcutStr))", action: #selector(startReadingAction), keyEquivalent: "")
            readItem.target = self
            menu.addItem(readItem)

            let clipItem = NSMenuItem(title: "Read Clipboard", action: #selector(readClipboardAction), keyEquivalent: "")
            clipItem.target = self
            menu.addItem(clipItem)
        }

        menu.addItem(NSMenuItem.separator())

        // Speed submenu (applies live while playing!)
        let speedMenu = NSMenu()
        let activeSpeed = currentSpeed
        for (label, val) in availableSpeeds {
            let item = NSMenuItem(title: label, action: #selector(selectSpeed(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = val
            if abs(val - activeSpeed) < 0.01 {
                item.state = .on
            }
            speedMenu.addItem(item)
        }
        let speedRoot = NSMenuItem(title: String(format: "Speed: %.2gx", activeSpeed), action: nil, keyEquivalent: "")
        speedRoot.submenu = speedMenu
        menu.addItem(speedRoot)

        // Voice submenu
        let voiceMenu = NSMenu()
        let activeVoice = currentVoice
        for (label, voiceId) in availableVoices {
            let item = NSMenuItem(title: label, action: #selector(selectVoice(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = voiceId
            if voiceId == activeVoice {
                item.state = .on
            }
            voiceMenu.addItem(item)
        }
        let shortVoice = activeVoice.replacingOccurrences(of: "en-US-Chirp3-HD-", with: "")
        let voiceRoot = NSMenuItem(title: "Voice: \(shortVoice)", action: nil, keyEquivalent: "")
        voiceRoot.submenu = voiceMenu
        menu.addItem(voiceRoot)

        let changeShortcutItem = NSMenuItem(title: "Change Shortcut…", action: #selector(openShortcutRecorder), keyEquivalent: "")
        changeShortcutItem.target = self
        menu.addItem(changeShortcutItem)

        menu.addItem(NSMenuItem.separator())

        let cloudActive = hasGCloudKey()
        let cloudLabel = cloudActive ? "🟢 Cloud: Chirp 3 HD (\(shortVoice))" : "⚪️ Cloud: Keychain not set"
        let cloudItem = NSMenuItem(title: cloudLabel, action: #selector(noopAction), keyEquivalent: "")
        cloudItem.target = self
        menu.addItem(cloudItem)

        let offlineActive = isOutLoudRunning()
        let offlineLabel = offlineActive ? "🟢 Offline: Out Loud (af_heart)" : "⚪️ Offline: Out Loud (Click to open)"
        let offlineItem = NSMenuItem(title: offlineLabel, action: #selector(openOutLoudAction), keyEquivalent: "")
        offlineItem.target = self
        menu.addItem(offlineItem)

        menu.addItem(NSMenuItem.separator())

        let quitItem = NSMenuItem(title: "Quit BoxReadAloud", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func selectSpeed(_ sender: NSMenuItem) {
        guard let rate = sender.representedObject as? Double else { return }
        UserDefaults.standard.set(rate, forKey: speedPref)
        if let player = audioPlayer {
            player.rate = Float(rate)
        }
    }

    @objc private func selectVoice(_ sender: NSMenuItem) {
        guard let voiceId = sender.representedObject as? String else { return }
        UserDefaults.standard.set(voiceId, forKey: voicePref)
    }

    @objc private func openShortcutRecorder() {
        let currentStr = formatHotKey(keyCode: currentKeyCode, modifiers: currentMods)
        let win = ShortcutRecorderWindow(
            contentRect: NSRect(x: 0, y: 0, width: 340, height: 120),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        win.title = "BoxReadAloud Shortcut"
        win.isReleasedWhenClosed = false
        win.level = .floating
        win.center()

        let label = NSTextField(labelWithString: "Press your new shortcut now\n(current: \(currentStr)  •  Esc to cancel)")
        label.alignment = .center
        label.font = NSFont.systemFont(ofSize: 14, weight: .medium)
        label.frame = NSRect(x: 20, y: 35, width: 300, height: 50)
        win.contentView?.addSubview(label)

        win.onRecord = { [weak self] keyCode, mods in
            guard let self = self else { return }
            UserDefaults.standard.set(keyCode, forKey: self.keyCodePref)
            UserDefaults.standard.set(mods, forKey: self.modsPref)
            self.registerGlobalHotKey(keyCode: keyCode, modifiers: mods)
        }

        recorderWindow = win
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
        win.makeFirstResponder(win)
    }

    @objc private func noopAction() {}
    @objc private func openOutLoudAction() {
        let homeApp = URL(fileURLWithPath: "\(NSHomeDirectory())/Applications/Out Loud.app")
        let sysApp = URL(fileURLWithPath: "/Applications/Out Loud.app")
        let url = FileManager.default.fileExists(atPath: homeApp.path) ? homeApp : sysApp
        NSWorkspace.shared.open(url)
    }
    @objc private func startReadingAction() { startReading() }
    @objc private func readClipboardAction() { readClipboard() }
    @objc private func pauseSpeakingAction() { pauseSpeaking() }
    @objc private func resumeSpeakingAction() { resumeSpeaking() }
    @objc private func stopSpeakingAction() { stopSpeaking() }
    @objc private func quitApp() { NSApp.terminate(nil) }

    private func startReading() {
        stopSpeaking()
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/zsh")
        task.arguments = ["-c", "\(ttsRunner) >/dev/null 2>&1 &"]
        try? task.run()
    }

    private func readClipboard() {
        stopSpeaking()
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/zsh")
        task.arguments = ["-c", "\"\(NSHomeDirectory())/.local/bin/box-read-tts\" \"$(/usr/bin/pbpaste)\" >/dev/null 2>&1 &"]
        try? task.run()
    }

    private func pauseSpeaking() {
        audioPlayer?.pause()
        updateStatus()
    }

    private func resumeSpeaking() {
        audioPlayer?.play()
        updateStatus()
    }

    private func stopSpeaking() {
        audioPlayer?.stop()
        audioPlayer = nil
        if let url = currentFileURL {
            try? FileManager.default.removeItem(at: url)
            currentFileURL = nil
        }
        let fm = FileManager.default
        if let files = try? fm.contentsOfDirectory(atPath: queueDir) {
            for file in files where file.hasSuffix(".wav") {
                try? fm.removeItem(atPath: "\(queueDir)/\(file)")
            }
        }
        updateStatus()
    }

    private func updateStatus() {
        let stateNow = currentPlaybackState()
        if stateNow != playbackState {
            playbackState = stateNow
            guard let button = statusItem.button else { return }

            switch playbackState {
            case .playing:
                let img = NSImage(systemSymbolName: "speaker.wave.2.fill", accessibilityDescription: "Speaking")
                img?.isTemplate = true
                button.image = img
                button.title = " Speaking"
            case .paused:
                let img = NSImage(systemSymbolName: "pause.circle.fill", accessibilityDescription: "Paused")
                img?.isTemplate = true
                button.image = img
                button.title = " Paused"
            case .idle:
                let img = NSImage(systemSymbolName: "book.fill", accessibilityDescription: "Box Read Aloud")
                img?.isTemplate = true
                button.image = img
                button.title = ""
            }
        }
    }

    private func currentPlaybackState() -> PlaybackState {
        guard let player = audioPlayer else { return .idle }
        return player.isPlaying ? .playing : .paused
    }

    private func formatHotKey(keyCode: UInt32, modifiers: UInt32) -> String {
        var str = ""
        if (modifiers & UInt32(controlKey)) != 0 { str += "⌃" }
        if (modifiers & UInt32(optionKey)) != 0 { str += "⌥" }
        if (modifiers & UInt32(shiftKey)) != 0 { str += "⇧" }
        if (modifiers & UInt32(cmdKey)) != 0 { str += "⌘" }
        str += keyName(for: keyCode)
        return str
    }

    private func keyName(for keyCode: UInt32) -> String {
        let map: [UInt32: String] = [
            UInt32(kVK_ANSI_A): "A", UInt32(kVK_ANSI_B): "B", UInt32(kVK_ANSI_C): "C",
            UInt32(kVK_ANSI_D): "D", UInt32(kVK_ANSI_E): "E", UInt32(kVK_ANSI_F): "F",
            UInt32(kVK_ANSI_G): "G", UInt32(kVK_ANSI_H): "H", UInt32(kVK_ANSI_I): "I",
            UInt32(kVK_ANSI_J): "J", UInt32(kVK_ANSI_K): "K", UInt32(kVK_ANSI_L): "L",
            UInt32(kVK_ANSI_M): "M", UInt32(kVK_ANSI_N): "N", UInt32(kVK_ANSI_O): "O",
            UInt32(kVK_ANSI_P): "P", UInt32(kVK_ANSI_Q): "Q", UInt32(kVK_ANSI_R): "R",
            UInt32(kVK_ANSI_S): "S", UInt32(kVK_ANSI_T): "T", UInt32(kVK_ANSI_U): "U",
            UInt32(kVK_ANSI_V): "V", UInt32(kVK_ANSI_W): "W", UInt32(kVK_ANSI_X): "X",
            UInt32(kVK_ANSI_Y): "Y", UInt32(kVK_ANSI_Z): "Z",
            UInt32(kVK_ANSI_0): "0", UInt32(kVK_ANSI_1): "1", UInt32(kVK_ANSI_2): "2",
            UInt32(kVK_ANSI_3): "3", UInt32(kVK_ANSI_4): "4", UInt32(kVK_ANSI_5): "5",
            UInt32(kVK_ANSI_6): "6", UInt32(kVK_ANSI_7): "7", UInt32(kVK_ANSI_8): "8",
            UInt32(kVK_ANSI_9): "9", UInt32(kVK_Space): "Space",
            UInt32(kVK_F1): "F1", UInt32(kVK_F2): "F2", UInt32(kVK_F3): "F3",
            UInt32(kVK_F4): "F4", UInt32(kVK_F5): "F5", UInt32(kVK_F6): "F6",
            UInt32(kVK_F7): "F7", UInt32(kVK_F8): "F8", UInt32(kVK_F9): "F9",
            UInt32(kVK_F10): "F10", UInt32(kVK_F11): "F11", UInt32(kVK_F12): "F12",
        ]
        return map[keyCode] ?? "Key(\(keyCode))"
    }

    private func hasGCloudKey() -> Bool {
        let user = ProcessInfo.processInfo.environment["USER"] ?? "onepulp"
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        task.arguments = ["find-generic-password", "-a", user, "-s", keychainService]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        do {
            try task.run()
            task.waitUntilExit()
            return task.terminationStatus == 0
        } catch {
            return false
        }
    }

    private func isOutLoudRunning() -> Bool {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
        task.arguments = ["-z", "-G", "1", "127.0.0.1", "51730"]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        do {
            try task.run()
            task.waitUntilExit()
            return task.terminationStatus == 0
        } catch {
            return false
        }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
