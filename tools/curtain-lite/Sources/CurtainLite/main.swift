import AppKit
import Carbon.HIToolbox
import IOKit.hid

// Curtain Lite: ONLY the Keep Awake curtain of ThreeFingerSwitcher, as a small menu-bar app.
// No trackpad gestures, no switcher, no launcher, no multitouch framework, so it builds and runs on
// Intel Macs with the Command Line Tools alone.
//
// While the curtain is up: every display is dimmed to 0, the Mac never sleeps or idle-locks, a
// person's keyboard, mouse and trackpad input is swallowed, and input from trusted apps (Vex, Screen
// Sharing) passes, so agents keep working on the screen. The owner ends it with Touch ID where the
// Mac can read a finger, else with the login password in the app's own blind card. If the app dies
// with the curtain up, its watchdog locks the Mac.
//
// Raise it with Control-Option-Command-L, the menu-bar item, or `open -g curtainlite://on`.
// Behind the curtain a person's input does nothing at all (no card, no brightness, no media keys);
// only the same shortcut opens the password card.
// Lower it with the menu's "Lower Curtain…": that asks for the login password, also for the owner
// working remotely through Screen Sharing. Quit while the curtain is up asks for the password too, and
// a sleep locks the screen before the curtain comes down. So nobody who takes over the Mac (Screen
// Sharing, an agent, another app) can lower it without the password.

// `--curtain-watchdog <pid> <marker>`: this launch is the crash watchdog, not the app.
CurtainWatchdog.runIfRequested()

enum LiteDefaults {
    static let trustedApps = [
        "ai.shift.vex.desktop",            // Vex Desktop
        "ai.shift-labs.vex.desktop.dev",   // Vex Dev (zion)
        "com.apple.screensharing.agent",   // remote control through Screen Sharing
        "com.apple.AppleVNCServer",
    ]
    static let dimPercent = 0
    static let armDelay: TimeInterval = 1.0   // let the shortcut's own key-up pass before arming
    /// The curtain is the screen saver: it raises by itself after this many seconds with no input from a
    /// person (trusted input from agents and Screen Sharing does not count). 0 turns it off. Keep it below
    /// macOS display sleep, so the curtain comes up before Apple's screen saver or lock.
    static let idleRaiseSeconds = 300

    static func register() {
        UserDefaults.standard.register(defaults: [
            "keepAwakeTrustedApps": trustedApps,
            "keepAwakeHookCommand": "",
            "dimPercent": dimPercent,
            "idleRaiseSeconds": idleRaiseSeconds,
        ])
    }
}

@MainActor
final class LiteDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private var stateItem: NSMenuItem?
    private var hotKeyRef: EventHotKeyRef?
    private var armWork: DispatchWorkItem?
    private var raiseItem: NSMenuItem?
    private var lowerItem: NSMenuItem?
    /// Quit was asked while the curtain was up: quit once the owner's password lowers it.
    private var quitAfterUnlock = false
    /// Idle raise: the last input from a person (untrusted source) while the curtain is down.
    private var lastHumanInput = Date()
    private var idleMonitor: InputActivityMonitor?
    private var idleTimer: Timer?

    private lazy var controller: KeepAwakeController = {
        let d = UserDefaults.standard
        return KeepAwakeController(effects: .live(
            policy: InputTrustPolicy.live(trustedBundleIDs: {
                d.stringArray(forKey: "keepAwakeTrustedApps") ?? LiteDefaults.trustedApps
            }),
            hookCommand: { d.string(forKey: "keepAwakeHookCommand") ?? "" }))
    }()

    func applicationDidFinishLaunching(_ notification: Notification) {
        LiteDefaults.register()
        NSApp.setActivationPolicy(.accessory)
        buildStatusItem()
        registerHotKey()
        NSAppleEventManager.shared().setEventHandler(
            self, andSelector: #selector(handleURL(_:withReply:)),
            forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
        CurtainEventTap.onShortcut = { [weak self] in
            MainActor.assumeIsolated { self?.shortcutPressed("curtain tap") }
        }
        controller.onActiveChanged = { [weak self] in
            guard let self else { return }
            // The owner just lowered the curtain (or it just rose): restart the idle count from now.
            self.lastHumanInput = Date()
            self.refresh()
            if !self.controller.isActive, self.quitAfterUnlock {
                self.quitAfterUnlock = false
                NSApp.terminate(nil)
            }
        }
        // Never strand a dimmed screen: stop (explicitly, never locks) before sleep.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.controller.isActive else { return }
                // Never let a sleep lower the curtain without the password: lock first, then restore.
                GuardLog.write("curtain-lite sleep: locking the screen before the curtain comes down")
                ScreenLocker.lock()
                self.controller.stop()
            }
        }
        GuardLog.write("curtain-lite started (trusted: \((UserDefaults.standard.stringArray(forKey: "keepAwakeTrustedApps") ?? []).joined(separator: ",")))")
        requestPermissions()
        startIdleRaise()
        refresh()
    }

    // MARK: - Idle raise (the curtain replaces Apple's screen saver)

    private func startIdleRaise() {
        let d = UserDefaults.standard
        idleMonitor = InputActivityMonitor(
            policy: InputTrustPolicy.live(trustedBundleIDs: {
                d.stringArray(forKey: "keepAwakeTrustedApps") ?? LiteDefaults.trustedApps
            }),
            onInput: { [weak self] in self?.lastHumanInput = Date() })
        let t = Timer(timeInterval: 15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.idleTick() }
        }
        t.tolerance = 5
        RunLoop.main.add(t, forMode: .common)
        idleTimer = t
        GuardLog.write("curtain-lite idle raise after \(d.integer(forKey: "idleRaiseSeconds")) s of no human input (0 = off)")
    }

    private func idleTick() {
        let limit = UserDefaults.standard.integer(forKey: "idleRaiseSeconds")
        guard limit > 0, !controller.isActive, AXIsProcessTrusted() else { return }
        let idle = Date().timeIntervalSince(lastHumanInput)
        guard idle >= Double(limit) else { return }
        // Over the macOS lock screen there is nothing to hide; the lock already protects the Mac.
        if Self.sessionIsLocked() { return }
        GuardLog.write("curtain-lite idle raise: no human input for \(Int(idle)) s")
        raiseCurtain()
    }

    private static func sessionIsLocked() -> Bool {
        guard let info = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        if (info["CGSSessionScreenIsLocked"] as? Bool) == true { return true }
        if let onConsole = info[kCGSessionOnConsoleKey as String] as? Bool, !onConsole { return true }
        return false
    }

    // MARK: - Permissions (the curtain tap needs Accessibility; keyboard events also need Input Monitoring)

    private var permissionTimer: Timer?
    private var lastPermissions = ""

    /// Ask once (this adds the app to both lists in System Settings), then log every change, so the
    /// state is readable from the guard log without the TCC database.
    private func requestPermissions() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        if !CGPreflightListenEventAccess() {
            // CGRequestListenEventAccess alone did not list the app on macOS 26 (zion). IOHIDRequestAccess and a
            // real listen-only keyboard tap both make macOS add it to Input Monitoring and show its prompt.
            _ = CGRequestListenEventAccess()
            _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
            let mask = CGEventMask(1 << CGEventType.keyDown.rawValue)
            if let probe = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .listenOnly,
                                             eventsOfInterest: mask, callback: { _, _, e, _ in Unmanaged.passUnretained(e) },
                                             userInfo: nil) {
                CGEvent.tapEnable(tap: probe, enable: false)
                CFMachPortInvalidate(probe)
            }
        }
        logPermissions()
        let t = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.logPermissions() }
        }
        t.tolerance = 2
        RunLoop.main.add(t, forMode: .common)
        permissionTimer = t
    }

    private func logPermissions() {
        let now = "accessibility=\(AXIsProcessTrusted()) inputMonitoring=\(CGPreflightListenEventAccess())"
        guard now != lastPermissions else { return }
        lastPermissions = now
        GuardLog.write("curtain-lite permissions \(now)")
        refresh()
    }

    /// Quit while the curtain is up needs the owner's password (menu, AppleScript quit, logout alike).
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard controller.isActive else { return .terminateNow }
        GuardLog.write("curtain-lite quit asked while the curtain is up: password required")
        quitAfterUnlock = true
        if !controller.requestOwnerCheck() {
            // No owner check can run (should not happen in Curtain mode): refuse rather than open the Mac.
            quitAfterUnlock = false
            GuardLog.write("curtain-lite quit refused: no owner check available")
        }
        return .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller.stop()
    }

    // MARK: - Lower (password)

    @objc func lowerCurtain() {
        guard controller.isActive else { return }
        GuardLog.write("curtain-lite lower requested: password required")
        quitAfterUnlock = false
        if !controller.requestOwnerCheck() { GuardLog.write("curtain-lite lower refused: no owner check available") }
    }

    // MARK: - Raise

    @objc func raiseCurtain() {
        guard !controller.isActive else { return }
        // Without Accessibility the controller falls back to "any input locks the Mac": refuse instead,
        // so a raise before the grants never locks anyone out by surprise.
        guard AXIsProcessTrusted() else {
            GuardLog.write("curtain-lite raise refused: no Accessibility permission")
            return
        }
        let pct = UserDefaults.standard.integer(forKey: "dimPercent")
        controller.start(KeepAwakeController.Config(
            dimLevel: KeepAwakeController.fraction(fromPercent: Double(pct)),
            dimKeyboard: true,
            lockOnStop: false,
            curtain: true))
        GuardLog.write("curtain-lite raise requested")
        // Arm after the trigger's own input is over (the controller arms on an "empty" frame).
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.controller.isActive else { return }
                self.controller.noteTouch(fingerCount: 0)
                GuardLog.write(self.controller.isCurtained ? "curtain-lite armed (curtain up)"
                                                           : "curtain-lite armed WITHOUT tap (fallback: any input locks)")
                self.refresh()
            }
        }
        armWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + LiteDefaults.armDelay, execute: work)
    }

    @objc private func handleURL(_ event: NSAppleEventDescriptor, withReply reply: NSAppleEventDescriptor) {
        guard let s = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue,
              let url = URL(string: s), url.scheme == "curtainlite" else { return }
        switch url.host ?? url.path {
        case "on": raiseCurtain()
        default: GuardLog.write("curtain-lite ignored url \(url.host ?? "")")
        }
    }

    // MARK: - Menu bar

    private func buildStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        let state = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        state.isEnabled = false
        menu.addItem(state)
        menu.addItem(.separator())
        let raise = NSMenuItem(title: "Raise Curtain", action: #selector(raiseCurtain), keyEquivalent: "l")
        raise.keyEquivalentModifierMask = [.control, .option, .command]
        raise.target = self
        menu.addItem(raise)
        let lower = NSMenuItem(title: "Lower Curtain…", action: #selector(lowerCurtain), keyEquivalent: "")
        lower.target = self
        menu.addItem(lower)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Curtain Lite", action: #selector(NSApplication.terminate(_:)), keyEquivalent: ""))
        menu.autoenablesItems = false
        item.menu = menu
        statusItem = item
        stateItem = state
        raiseItem = raise
        lowerItem = lower
    }

    private func refresh() {
        let on = controller.isActive
        raiseItem?.isEnabled = !on
        lowerItem?.isEnabled = on
        statusItem?.button?.title = on ? "◼︎" : "◻︎"
        statusItem?.button?.toolTip = on ? "Curtain is up" : "Curtain is down (⌃⌥⌘L to raise)"
        let ready = AXIsProcessTrusted() && CGPreflightListenEventAccess()
        stateItem?.title = on ? (controller.isCurtained ? "Curtain is up" : "Arming…")
                              : (ready ? "Curtain is down" : "Needs Accessibility + Input Monitoring")
    }

    // MARK: - Global shortcut (Carbon hot key: no permission needed)

    private func registerHotKey() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let me = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, _, user -> OSStatus in
            guard let user else { return noErr }
            let d = Unmanaged<LiteDelegate>.fromOpaque(user).takeUnretainedValue()
            DispatchQueue.main.async { MainActor.assumeIsolated { d.shortcutPressed("carbon hot key") } }
            return noErr
        }, 1, &spec, me, nil)
        let id = EventHotKeyID(signature: OSType(0x4355_524C), id: 1)   // "CURL"
        let mods = UInt32(controlKey | optionKey | cmdKey)
        let status = RegisterEventHotKey(UInt32(kVK_ANSI_L), mods, id, GetApplicationEventTarget(), 0, &hotKeyRef)
        GuardLog.write(status == noErr ? "curtain-lite hot key registered (ctrl+opt+cmd+L)"
                                       : "curtain-lite hot key not registered (\(status))")
        // Second path (zion, 2026-12-14: the hot key did not fire from Screen Sharing): watch key-downs
        // directly. Needs Accessibility, which the curtain already holds. A raise is idempotent.
        NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] e in
            MainActor.assumeIsolated { self?.checkShortcut(e, "global key monitor") }
        }
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            MainActor.assumeIsolated { self?.checkShortcut(e, "local key monitor") }
            return e
        }
    }

    private func checkShortcut(_ e: NSEvent, _ via: String) {
        let mods = e.modifierFlags.intersection([.control, .option, .command, .shift])
        guard e.keyCode == UInt16(kVK_ANSI_L), mods == [.control, .option, .command] else { return }
        shortcutPressed(via)
    }

    /// The one shortcut: raises the curtain when it is down; behind the curtain it opens the password card.
    func shortcutPressed(_ via: String) {
        if controller.isActive {
            GuardLog.write("curtain-lite shortcut pressed (\(via)): password card")
            lowerCurtain()
        } else {
            GuardLog.write("curtain-lite shortcut pressed (\(via)): raise")
            raiseCurtain()
        }
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = LiteDelegate()
    app.delegate = delegate
    app.run()
}
