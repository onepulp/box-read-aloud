import Cocoa
import Carbon.HIToolbox
import AVFoundation
import ApplicationServices

enum PlaybackState {
    case idle
    case playing
    case paused
}

enum QuickActionKind: String, CaseIterable {
    case boxRead = "boxRead"
    case clipboard = "clipboard"
    case copyAndRead = "copyAndRead"

    var label: String {
        switch self {
        case .boxRead: return "Read Box Aloud"
        case .clipboard: return "Read Clipboard"
        case .copyAndRead: return "Copy & Read Selection"
        }
    }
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
    private var hotKeyRefs: [UInt32: EventHotKeyRef] = [:]
    private var handlerInstalled = false
    private var recorderWindow: ShortcutRecorderWindow?

    private var audioPlayer: AVAudioPlayer?
    private var currentFileURL: URL?

    private let ttsRunner = "\(NSHomeDirectory())/.local/bin/box-read-aloud"
    private let ttsBin = "\(NSHomeDirectory())/.local/bin/box-read-tts"
    private let queueDir = "/tmp/box_read_queue"
    private let keychainService = "box-read-aloud-gcloud-tts"

    private let speedPref = "speakingRate"
    private let voicePref = "gcloudVoice"
    private let leftClickOpensMenuPref = "leftClickOpensMenu"
    private let quickActionPref = "quickActionKind"

    // Hotkey IDs: 1 = BoxRead, 2 = Clipboard, 3 = CopyAndRead
    private let hotKeyBoxID: UInt32 = 1
    private let hotKeyClipID: UInt32 = 2
    private let hotKeyCopyID: UInt32 = 3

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

    private var leftClickOpensMenu: Bool {
        UserDefaults.standard.bool(forKey: leftClickOpensMenuPref)
    }

    private var quickAction: QuickActionKind {
        let raw = UserDefaults.standard.string(forKey: quickActionPref) ?? QuickActionKind.boxRead.rawValue
        return QuickActionKind(rawValue: raw) ?? .boxRead
    }

    private var currentSpeed: Double {
        let val = UserDefaults.standard.object(forKey: speedPref) as? Double
        return val ?? 1.0
    }

    private var currentVoice: String {
        return UserDefaults.standard.string(forKey: voicePref) ?? "en-US-Chirp3-HD-Aoede"
    }

    private func hotKeyPrefKeys(for id: UInt32) -> (code: String, mods: String, defCode: UInt32, defMods: UInt32) {
        switch id {
        case hotKeyClipID:
            return ("hotKeyClipCode", "hotKeyClipMods", UInt32(kVK_ANSI_C), UInt32(optionKey | shiftKey))
        case hotKeyCopyID:
            return ("hotKeyCopyCode", "hotKeyCopyMods", UInt32(kVK_ANSI_X), UInt32(optionKey | shiftKey))
        default:
            // Preserve existing user preference keys for Box Read Aloud
            return ("hotKeyCode", "hotKeyModifiers", UInt32(kVK_ANSI_R), UInt32(optionKey | shiftKey))
        }
    }

    private func getHotKey(id: UInt32) -> (keyCode: UInt32, modifiers: UInt32) {
        let info = hotKeyPrefKeys(for: id)
        let code = (UserDefaults.standard.object(forKey: info.code) as? UInt32) ?? info.defCode
        let mods = (UserDefaults.standard.object(forKey: info.mods) as? UInt32) ?? info.defMods
        return (code, mods)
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

        registerAllHotKeys()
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

    private func registerAllHotKeys() {
        if !handlerInstalled {
            var eventSpec = EventTypeSpec(
                eventClass: OSType(kEventClassKeyboard),
                eventKind: UInt32(kEventHotKeyPressed)
            )
            let selfPtr = Unmanaged.passUnretained(self).toOpaque()
            InstallEventHandler(
                GetApplicationEventTarget(),
                { _, eventRef, userData in
                    guard let userData = userData, let eventRef = eventRef else { return noErr }
                    var hkID = EventHotKeyID()
                    GetEventParameter(
                        eventRef,
                        EventParamName(kEventParamDirectObject),
                        EventParamType(typeEventHotKeyID),
                        nil,
                        MemoryLayout<EventHotKeyID>.size,
                        nil,
                        &hkID
                    )
                    let delegate = Unmanaged<AppDelegate>.fromOpaque(userData).takeUnretainedValue()
                    DispatchQueue.main.async {
                        delegate.handleHotKey(id: hkID.id)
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

        for id in [hotKeyBoxID, hotKeyClipID, hotKeyCopyID] {
            let hk = getHotKey(id: id)
            registerHotKey(id: id, keyCode: hk.keyCode, modifiers: hk.modifiers)
        }
    }

    private func registerHotKey(id: UInt32, keyCode: UInt32, modifiers: UInt32) {
        if let existing = hotKeyRefs[id] {
            UnregisterEventHotKey(existing)
            hotKeyRefs[id] = nil
        }
        var ref: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: OSType(0x42524144), id: id)
        RegisterEventHotKey(
            keyCode,
            modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &ref
        )
        if let ref = ref {
            hotKeyRefs[id] = ref
        }
    }

    private func handleHotKey(id: UInt32) {
        switch id {
        case hotKeyClipID:
            readClipboard()
        case hotKeyCopyID:
            copyAndReadSelection()
        default:
            togglePauseOrRun(.boxRead)
        }
    }

    private func togglePauseOrRun(_ action: QuickActionKind) {
        switch currentPlaybackState() {
        case .playing:
            pauseSpeaking()
        case .paused:
            resumeSpeaking()
        case .idle:
            runQuickAction(action)
        }
    }

    private func runQuickAction(_ action: QuickActionKind) {
        switch action {
        case .boxRead:
            startReading()
        case .clipboard:
            readClipboard()
        case .copyAndRead:
            copyAndReadSelection()
        }
    }

    @objc private func handleClick(_ sender: NSStatusBarButton) {
        guard let event = NSApp.currentEvent else { return }
        let isRightClick = event.type == .rightMouseUp || event.modifierFlags.contains(.control)

        if leftClickOpensMenu {
            if isRightClick {
                togglePauseOrRun(quickAction)
            } else {
                showContextMenu()
            }
        } else {
            if isRightClick {
                showContextMenu()
            } else {
                togglePauseOrRun(quickAction)
            }
        }
    }

    private func showContextMenu() {
        let menu = NSMenu()
        let boxHK = getHotKey(id: hotKeyBoxID)
        let clipHK = getHotKey(id: hotKeyClipID)
        let copyHK = getHotKey(id: hotKeyCopyID)

        let boxStr = formatHotKey(keyCode: boxHK.keyCode, modifiers: boxHK.modifiers)
        let clipStr = formatHotKey(keyCode: clipHK.keyCode, modifiers: clipHK.modifiers)
        let copyStr = formatHotKey(keyCode: copyHK.keyCode, modifiers: copyHK.modifiers)

        let stateNow = currentPlaybackState()
        switch stateNow {
        case .playing:
            let pauseItem = NSMenuItem(title: "Pause", action: #selector(pauseSpeakingAction), keyEquivalent: "")
            pauseItem.target = self
            menu.addItem(pauseItem)

            let stopItem = NSMenuItem(title: "Stop Audio", action: #selector(stopSpeakingAction), keyEquivalent: "")
            stopItem.target = self
            menu.addItem(stopItem)
            menu.addItem(NSMenuItem.separator())

        case .paused:
            let resumeItem = NSMenuItem(title: "Resume", action: #selector(resumeSpeakingAction), keyEquivalent: "")
            resumeItem.target = self
            menu.addItem(resumeItem)

            let stopItem = NSMenuItem(title: "Stop Audio", action: #selector(stopSpeakingAction), keyEquivalent: "")
            stopItem.target = self
            menu.addItem(stopItem)
            menu.addItem(NSMenuItem.separator())

        case .idle:
            break
        }

        // 1. Read Box Aloud + shortcut changer underneath
        let readItem = NSMenuItem(title: "Read Box Aloud (\(boxStr))", action: #selector(startReadingAction), keyEquivalent: "")
        readItem.target = self
        menu.addItem(readItem)

        let changeBoxHK = NSMenuItem(title: "Change Shortcut…", action: #selector(openShortcutRecorder(_:)), keyEquivalent: "")
        changeBoxHK.target = self
        changeBoxHK.tag = Int(hotKeyBoxID)
        changeBoxHK.indentationLevel = 1
        menu.addItem(changeBoxHK)

        // 2. Read Clipboard + shortcut changer underneath
        let clipItem = NSMenuItem(title: "Read Clipboard (\(clipStr))", action: #selector(readClipboardAction), keyEquivalent: "")
        clipItem.target = self
        menu.addItem(clipItem)

        let changeClipHK = NSMenuItem(title: "Change Shortcut…", action: #selector(openShortcutRecorder(_:)), keyEquivalent: "")
        changeClipHK.target = self
        changeClipHK.tag = Int(hotKeyClipID)
        changeClipHK.indentationLevel = 1
        menu.addItem(changeClipHK)

        // 3. Copy & Read Selection + shortcut changer underneath
        let copyItem = NSMenuItem(title: "Copy & Read Selection (\(copyStr))", action: #selector(copyAndReadAction), keyEquivalent: "")
        copyItem.target = self
        menu.addItem(copyItem)

        let changeCopyHK = NSMenuItem(title: "Change Shortcut…", action: #selector(openShortcutRecorder(_:)), keyEquivalent: "")
        changeCopyHK.target = self
        changeCopyHK.tag = Int(hotKeyCopyID)
        changeCopyHK.indentationLevel = 1
        menu.addItem(changeCopyHK)

        menu.addItem(NSMenuItem.separator())

        // Click Behavior submenu
        let clickMenu = NSMenu()
        let leftActionItem = NSMenuItem(title: "Left-Click: Quick Action  |  Right-Click: Menu", action: #selector(setLeftClickAction), keyEquivalent: "")
        leftActionItem.target = self
        leftActionItem.state = leftClickOpensMenu ? .off : .on
        clickMenu.addItem(leftActionItem)

        let leftMenuItem = NSMenuItem(title: "Left-Click: Menu  |  Right-Click: Quick Action", action: #selector(setLeftClickMenu), keyEquivalent: "")
        leftMenuItem.target = self
        leftMenuItem.state = leftClickOpensMenu ? .on : .off
        clickMenu.addItem(leftMenuItem)

        clickMenu.addItem(NSMenuItem.separator())
        let headerItem = NSMenuItem(title: "One-Click Action:", action: nil, keyEquivalent: "")
        headerItem.isEnabled = false
        clickMenu.addItem(headerItem)

        let activeQuick = quickAction
        for kind in QuickActionKind.allCases {
            let item = NSMenuItem(title: kind.label, action: #selector(selectQuickAction(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = kind.rawValue
            item.state = (kind == activeQuick) ? .on : .off
            clickMenu.addItem(item)
        }

        let clickRoot = NSMenuItem(title: "Click Behavior: \(activeQuick.label)", action: nil, keyEquivalent: "")
        clickRoot.submenu = clickMenu
        menu.addItem(clickRoot)

        // Speed submenu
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

    @objc private func setLeftClickAction() {
        UserDefaults.standard.set(false, forKey: leftClickOpensMenuPref)
    }

    @objc private func setLeftClickMenu() {
        UserDefaults.standard.set(true, forKey: leftClickOpensMenuPref)
    }

    @objc private func selectQuickAction(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String else { return }
        UserDefaults.standard.set(raw, forKey: quickActionPref)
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

    @objc private func openShortcutRecorder(_ sender: NSMenuItem) {
        let hkID = UInt32(sender.tag)
        let currentHK = getHotKey(id: hkID)
        let currentStr = formatHotKey(keyCode: currentHK.keyCode, modifiers: currentHK.modifiers)
        let actionTitle: String
        switch hkID {
        case hotKeyClipID: actionTitle = "Read Clipboard"
        case hotKeyCopyID: actionTitle = "Copy & Read Selection"
        default: actionTitle = "Read Box Aloud"
        }

        let win = ShortcutRecorderWindow(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 120),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        win.title = "\(actionTitle) Shortcut"
        win.isReleasedWhenClosed = false
        win.level = .floating
        win.center()

        let label = NSTextField(labelWithString: "Press new shortcut for \(actionTitle)\n(current: \(currentStr)  •  Esc to cancel)")
        label.alignment = .center
        label.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        label.frame = NSRect(x: 20, y: 35, width: 320, height: 50)
        win.contentView?.addSubview(label)

        win.onRecord = { [weak self] keyCode, mods in
            guard let self = self else { return }
            let info = self.hotKeyPrefKeys(for: hkID)
            UserDefaults.standard.set(keyCode, forKey: info.code)
            UserDefaults.standard.set(mods, forKey: info.mods)
            self.registerHotKey(id: hkID, keyCode: keyCode, modifiers: mods)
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
    @objc private func copyAndReadAction() { copyAndReadSelection() }
    @objc private func pauseSpeakingAction() { pauseSpeaking() }
    @objc private func resumeSpeakingAction() { resumeSpeaking() }
    @objc private func stopSpeakingAction() { stopSpeaking() }
    @objc private func quitApp() { NSApp.terminate(nil) }

    private func startReading() {
        stopSpeaking()
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/zsh")
        task.arguments = ["-c", "\"\(ttsRunner)\" >/dev/null 2>&1 &"]
        try? task.run()
    }

    private func readClipboard() {
        stopSpeaking()
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/zsh")
        task.arguments = ["-c", "\"\(ttsBin)\" \"$(/usr/bin/pbpaste)\" >/dev/null 2>&1 &"]
        try? task.run()
    }

    private func copyAndReadSelection() {
        stopSpeaking()
        // Prompt for Accessibility if not yet trusted (required for CGEvent Cmd+C)
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        guard AXIsProcessTrustedWithOptions(options) else {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/say")
            task.arguments = ["Please enable BoxReadAloud in Accessibility settings."]
            try? task.run()
            return
        }

        // Wait briefly for menu to close and hotkey modifiers (e.g. Option/Shift) to be released
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            // Use .privateState so physically held modifier keys don't corrupt Cmd+C
            if let src = CGEventSource(stateID: .privateState),
               let keyDown = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(kVK_ANSI_C), keyDown: true),
               let keyUp = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(kVK_ANSI_C), keyDown: false) {
                keyDown.flags = .maskCommand
                keyUp.flags = .maskCommand
                keyDown.post(tap: .cghidEventTap)
                keyUp.post(tap: .cghidEventTap)
            }

            // Wait briefly for the target app to populate the pasteboard, then read it
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                self?.readClipboard()
            }
        }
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
