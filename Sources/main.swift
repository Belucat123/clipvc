import AppKit
import AVFoundation
import CoreAudio
import SwiftUI

final class App: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    /// CLIPVC_PREVIEW=<folder> opens only the clip window on that folder, for testing.
    let preview = ProcessInfo.processInfo.environment["CLIPVC_PREVIEW"]
    lazy var folder = preview.map { URL(fileURLWithPath: $0) } ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Music/clipvc")
    let systemRing = Ring(), micRing = Ring()
    var system: SystemAudio?, mic: DeviceReader?
    var micInUse: Microphone?, micRate = 0.0, micProblem: String?
    var timer: Timer?
    var call = CallWatch()
    let voice = VoiceKeyword()
    var ticks = 0
    var activity: NSObjectProtocol?
    var onlyInCalls: Bool {
        get { UserDefaults.standard.object(forKey: "onlyInCalls") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "onlyInCalls") }
    }
    var listening: Bool { !paused && (!onlyInCalls || call.inCall) }
    var problem: String?
    var paused = false, userQuit = false
    var combo = Combo.load()
    let hotKey = HotKey()
    var item: NSStatusItem!
    var rebuild: DispatchWorkItem?
    var signalSource: DispatchSourceSignal?
    var hud: NSPanel?
    var recorder: (NSPanel, Any)?
    var window: NSWindow?
    lazy var library = Library(folder: folder)
    var micChoice: String? { UserDefaults.standard.string(forKey: "microphoneUID") }
    var micOn: Bool {
        get { UserDefaults.standard.object(forKey: "microphone") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "microphone") }
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        setIcon("waveform")
        let menu = NSMenu(); menu.delegate = self; item.menu = menu

        buildMainMenu()
        if preview != nil { showWindow(); return }
        // launchd starts it quietly; opening it by hand shows the window.
        if ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] != "local.clipvc" { showWindow() }

        // Let the Mac idle-sleep even though capture is always running.
        var allow: UInt32 = 1, a = address(kAudioHardwarePropertySleepingIsAllowed)
        AudioObjectSetPropertyData(systemObject, &a, 0, nil, 4, &allow)

        HotKey.action = { [weak self] in self?.saveClip() }
        if !hotKey.register(combo) { showHUD("\(combo.label) is taken. Pick another in the menu.") }

        // `kill -USR1 <pid>` saves a clip too, for scripts.
        signal(SIGUSR1, SIG_IGN)
        signalSource = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        signalSource?.setEventHandler { [weak self] in self?.saveClip() }
        signalSource?.resume()

        checkCall()
        startCapture()
        voice.onKeyword = { [weak self] in self?.saveClip() }
        voice.onChange = { [weak self] in
            guard let self else { return }
            syncMic()
            if !listening, !voice.testing { forget() }   // a tryout leaves nothing behind
        }
        if micOn { askForMicrophone(); if voice.enabled { voice.ask() } }
        syncMic()
        // Keeps App Nap from slowing the timer down; the Mac can still sleep.
        activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Following Discord calls")
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.tick() }
        timer?.tolerance = 0.05
        for sel in [kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDefaultInputDevice] {
            var p = address(sel)
            AudioObjectAddPropertyListenerBlock(systemObject, &p, .main) { [weak self] _, _ in self?.scheduleRestart() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.scheduleRestart()
        }
    }

    // A non-zero exit makes launchd bring the app back unless Quit was chosen.
    func applicationWillTerminate(_ n: Notification) { stopCapture(); if !userQuit { exit(1) } }

    // MARK: capture

    @discardableResult
    func checkCall() -> Bool {
        let changed = call.update(discordAudio(), now: ProcessInfo.processInfo.systemUptime)
        if changed { NSLog("discord call %@", call.inCall ? "started" : "ended") }
        return changed
    }
    /// Twice a second follows Discord calls; every 2 s, mics being plugged in or switched.
    func tick() {
        if checkCall(), onlyInCalls { listeningChanged() }
        ticks += 1
        if ticks % 4 == 0 { syncMic() }
    }
    /// Slightly delayed, so a save made right at the cutoff still gets its sound.
    func forget() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [self] in systemRing.clear(); micRing.clear() }
    }
    func listeningChanged() {
        if listening {
            guard system == nil else { return }
            startCapture()
        } else {
            rebuild?.cancel()
            stopCapture(); forget(); problem = nil; setIcon("waveform")
        }
    }

    func startCapture() {
        stopCapture()
        guard listening else { setIcon("waveform"); return }
        do { system = try SystemAudio(ring: systemRing); problem = nil }
        catch {
            problem = "\(error)"; NSLog("capture: %@", problem!)
            scheduleRestart(after: 5)
        }
        syncMic()
        setIcon(problem == nil ? "waveform" : "waveform.badge.exclamationmark")
    }
    func stopCapture() { system?.stop(); system = nil; stopMic() }
    func stopMic() { mic?.stop(); mic = nil; micInUse = nil; micRate = 0 }

    /// Makes the running mic match the settings; does nothing when it already does.
    func syncMic() {
        updateMic()
        voice.sync(micRunning: mic != nil, micOn: micOn)
    }
    private func updateMic() {
        guard micOn, listening || voice.testing else { stopMic(); micProblem = nil; return }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            stopMic(); micProblem = "not allowed yet"; return
        }
        guard let want = pickMicrophone(preferred: micChoice) else { stopMic(); micProblem = "none connected"; return }
        let rate = property(want.id, kAudioDevicePropertyNominalSampleRate, kRate) ?? kRate
        if mic != nil, micInUse?.id == want.id, micRate == rate { return }
        stopMic()
        do {
            mic = try DeviceReader(device: want.id, rate: rate, ring: micRing, mono: true) { [voice] p, n in voice.hear(p, n) }
            micInUse = want; micRate = rate; micProblem = nil
            NSLog("microphone: %@, %.0f Hz", want.name, rate)
        } catch {
            if micProblem != "\(error)" { NSLog("microphone: %@", "\(error)") }
            micProblem = "\(error)"
        }
    }
    func askForMicrophone() {
        AVCaptureDevice.requestAccess(for: .audio) { ok in
            DispatchQueue.main.async {
                if !ok { NSLog("microphone: access denied"); self.showHUD("Microphone access is off in System Settings") }
                self.syncMic()
            }
        }
    }
    func scheduleRestart(after s: Double = 0.7) {
        rebuild?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.startCapture() }
        rebuild = w
        DispatchQueue.main.asyncAfter(deadline: .now() + s, execute: w)
    }

    // MARK: saving

    func saveClip() {
        guard !paused else { showHUD("Paused, nothing to save"); return }
        guard listening else { showHUD("Not in a Discord call, nothing to save"); return }
        let to = nowSamples(), stamp = Date()
        // Wait briefly so audio still in flight at the key press is included.
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.2) { [self] in
            do {
                guard let first = [systemRing.firstSample, micRing.firstSample].compactMap({ $0 }).min(), first < to
                else { throw AudioError("Nothing recorded yet, saving", -1) }
                let from = max(first, to - Int64(kRate * kClipSeconds)), count = Int(to - from)
                var l = [Float](repeating: 0, count: count), r = l
                systemRing.mix(from: from, to: to, intoL: &l, intoR: &r)
                var ml = [Float](repeating: 0, count: count), mr = ml, micPeak: Float = 0
                micRing.mix(from: from, to: to, intoL: &ml, intoR: &mr)
                for i in 0..<count { l[i] += ml[i]; r[i] += mr[i]; micPeak = max(micPeak, abs(ml[i])) }
                var silent = true
                for i in 0..<count {
                    l[i] = min(1, max(-1, l[i])); r[i] = min(1, max(-1, r[i]))
                    if l[i] != 0 || r[i] != 0 { silent = false }
                }
                let data = try encodeMP3(left: l, right: r)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
                let base = "clipvc " + f.string(from: stamp)
                let url = freeURL(in: folder, base: base)
                try data.write(to: url, options: .atomic)
                NSLog("saved %@ (%.1f s, silent: %@, mic peak: %.4f)", url.lastPathComponent, Double(count) / kRate, silent ? "yes" : "no", micPeak)
                let secs = Int((Double(count) / kRate).rounded())
                DispatchQueue.main.async {
                    self.showHUD(silent ? "Saved, but it was all silence" : "Saved the last \(secs) seconds")
                    self.setIcon("checkmark.circle.fill")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.setIcon("waveform") }
                }
            } catch {
                NSLog("save: %@", "\(error)")
                DispatchQueue.main.async { self.showHUD("Couldn't save: \(error)") }
            }
        }
    }

    // MARK: window

    func applicationShouldHandleReopen(_ a: NSApplication, hasVisibleWindows: Bool) -> Bool { showWindow(); return false }
    func applicationShouldTerminateAfterLastWindowClosed(_ a: NSApplication) -> Bool { false }
    func windowWillClose(_ n: Notification) { library.stop(); voice.stopTest() }

    @objc func showWindow() {
        if window == nil {
            let root = ClipWindow(lib: library, voice: voice, hotkey: { [unowned self] in combo.label }, saveLast: { [unowned self] in saveClip() })
            let w = NSWindow(contentViewController: NSHostingController(rootView: root))
            w.title = "clipvc"; w.isReleasedWhenClosed = false; w.delegate = self
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            w.setContentSize(NSSize(width: 900, height: 480)); w.center()
            if preview == nil { w.setFrameAutosaveName("clips") }
            window = w
        }
        library.refresh()
        // A fresh open starts on the newest clip; a window already open is left alone.
        if window?.isVisible != true, window?.isMiniaturized != true { library.selectLatest() }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
    @objc func showKeyword() { showWindow(); DispatchQueue.main.async { self.voice.showSettings = true } }
    /// Never shown for a menu bar app, but it provides ⌘W and text editing keys.
    func buildMainMenu() {
        let main = NSMenu()
        for (title, items) in [
            ("File", [("Close", #selector(NSWindow.performClose(_:)), "w")]),
            ("Edit", [("Undo", Selector(("undo:")), "z"), ("Cut", #selector(NSText.cut(_:)), "x"), ("Copy", #selector(NSText.copy(_:)), "c"),
                      ("Paste", #selector(NSText.paste(_:)), "v"), ("Select All", #selector(NSText.selectAll(_:)), "a")]),
        ] {
            let sub = NSMenu(title: title), top = NSMenuItem()
            for (t, s, k) in items { sub.addItem(NSMenuItem(title: t, action: s, keyEquivalent: k)) }
            top.submenu = sub; main.addItem(top)
        }
        NSApp.mainMenu = main
    }

    // MARK: menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ title: String, _ action: Selector?, on: Bool = false) {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: ""); i.target = self
            i.state = on ? .on : .off; menu.addItem(i)
        }
        let status: String
        if paused { status = "Paused" }
        else if !listening { status = "Waiting for a Discord call" }
        else if let problem { status = problem }
        else if let t = systemRing.lastLoud {
            let s = Double(nowSamples() - t) / kRate
            status = s < 2 ? "Listening: hearing sound now" : "Listening: last sound \(s < 90 ? "\(Int(s)) s" : "\(Int(s / 60)) min") ago"
        } else { status = "Listening: no sound heard yet" }
        add(status, nil)
        menu.addItem(.separator())
        add("Open clipvc…", #selector(showWindow))
        add("Save Last 30 Seconds  (\(combo.label))", #selector(saveFromMenu))
        add("Open Clips Folder", #selector(openFolder))
        menu.addItem(.separator())
        add(voice.enabled ? "Voice Keyword: “\(voice.phrase)”…" : "Voice Keyword: Off…", #selector(showKeyword))
        add("Change Hotkey…", #selector(changeHotkey))
        add("Microphone: " + (micOn ? micInUse?.name ?? micProblem ?? "starting" : "Off"), nil)
        menu.items.last?.submenu = microphoneMenu()
        add("Only During Discord Calls", #selector(toggleCalls), on: onlyInCalls)
        add("Pause Listening", #selector(togglePause), on: paused)
        add("Audio Permission Settings…", #selector(openPrivacy))
        menu.addItem(.separator())
        add("Quit clipvc", #selector(quit))
    }
    @objc func saveFromMenu() { saveClip() }
    @objc func openFolder() {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(folder)
    }
    @objc func openPrivacy() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
    }
    @objc func toggleCalls() { onlyInCalls.toggle(); listeningChanged() }
    @objc func togglePause() {
        paused.toggle()
        listeningChanged()
    }
    func microphoneMenu() -> NSMenu {
        let m = NSMenu()
        func add(_ title: String, _ uid: String?, _ on: Bool, _ action: Selector) {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
            i.target = self; i.state = on ? .on : .off; i.representedObject = uid; m.addItem(i)
        }
        add("Off", nil, !micOn, #selector(micOff))
        m.addItem(.separator())
        add("Automatic", nil, micOn && micChoice == nil, #selector(chooseMic))
        for d in microphones() {
            add(d.name + (d.bluetooth ? " (lowers headphone quality)" : ""), d.uid, micOn && micChoice == d.uid, #selector(chooseMic))
        }
        return m
    }
    @objc func micOff() { micOn = false; syncMic(); micRing.clear() }
    @objc func chooseMic(_ i: NSMenuItem) {
        UserDefaults.standard.set(i.representedObject as? String, forKey: "microphoneUID")
        micOn = true; askForMicrophone()
    }
    @objc func quit() { userQuit = true; NSApp.terminate(nil) }

    @objc func changeHotkey() {
        guard recorder == nil else { return }
        hotKey.unregister()
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 340, height: 90), styleMask: [.titled], backing: .buffered, defer: false)
        p.title = "Change Hotkey"; p.isReleasedWhenClosed = false; p.level = .floating
        let t = NSTextField(wrappingLabelWithString: "Press the new hotkey (with ⌘, ⌥ or ⌃, or an F key).\nEsc cancels. Current: \(combo.label)")
        t.alignment = .center; t.frame = NSRect(x: 16, y: 20, width: 308, height: 50)
        p.contentView!.addSubview(t); p.center()
        NSApp.activate(ignoringOtherApps: true); p.makeKeyAndOrderFront(nil)
        let m = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self else { return e }
            if e.keyCode == 53 { self.finishHotkey(nil) }
            else if let c = Combo(event: e) { self.finishHotkey(c) }
            else { NSSound.beep() }
            return nil
        }
        recorder = (p, m!)
    }
    func finishHotkey(_ new: Combo?) {
        if let (p, m) = recorder { NSEvent.removeMonitor(m); p.orderOut(nil); recorder = nil }
        if let new {
            if hotKey.register(new) { combo = new; new.save(); showHUD("Hotkey is now \(new.label)"); return }
            showHUD("\(new.label) is taken, keeping \(combo.label)")
        }
        _ = hotKey.register(combo)
    }

    // MARK: feedback (visual only, a beep would end up in the next clip)

    func setIcon(_ name: String) {
        let img = NSImage(systemSymbolName: paused ? "pause.circle" : name, accessibilityDescription: "clipvc")
        img?.isTemplate = true; item.button?.image = img
        item.button?.appearsDisabled = !listening   // dimmed while not listening
    }
    func showHUD(_ text: String) {
        hud?.orderOut(nil)
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 15, weight: .medium); label.sizeToFit()
        let size = NSSize(width: label.frame.width + 40, height: 44)
        let p = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isReleasedWhenClosed = false; p.level = .statusBar; p.isOpaque = false; p.backgroundColor = .clear
        p.ignoresMouseEvents = true; p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        let v = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        v.material = .hudWindow; v.state = .active; v.wantsLayer = true; v.layer?.cornerRadius = 12; v.layer?.masksToBounds = true
        label.setFrameOrigin(NSPoint(x: 20, y: (44 - label.frame.height) / 2)); v.addSubview(label)
        p.contentView = v
        if let s = NSScreen.main?.visibleFrame { p.setFrameOrigin(NSPoint(x: s.midX - size.width / 2, y: s.maxY - 70)) }
        p.orderFrontRegardless(); hud = p
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak p] in p?.orderOut(nil) }
    }
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
