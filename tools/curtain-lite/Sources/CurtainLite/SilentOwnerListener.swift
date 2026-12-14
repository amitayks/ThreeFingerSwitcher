import AppKit
import CoreGraphics
import LocalAuthentication
import LocalAuthenticationEmbeddedUI
import OpenDirectory

/// Keep Awake's **silent owner check** (`keep-awake-silent-touch-id`): Touch ID listens behind the
/// curtain with no prompt, so the owner's finger on the sensor ends the session and a stranger gets
/// no hint at all.
///
/// Live facts this rests on (owner-verified on hardware, macOS 27, 2026-10-10):
/// - An `LAAuthenticationView` in an almost-transparent 2×2 window reads a resting finger in ~1–2 s
///   with **no system prompt** — but ONLY while this app is the active app and that window is key.
/// - The same view in a window of an inactive app never reads the finger.
///
/// So the listener owns focus whenever it can:
/// - It takes focus when a person touches the Mac (`attend`, also shows the fingerprint icon) and
///   when the trusted agent has been idle for `idleGrab` seconds (silent, icon hidden).
/// - It gives focus back the moment the agent acts: a trusted key event that arrives while this app
///   is active is held, the agent's app is re-activated, and the held keys are re-posted ~0.15 s later
///   (marked with `repostMarker` so the curtain passes them untouched). Agent clicks activate their
///   target app by themselves.
/// - Wrong finger → `.failed` at once (the controller decides: password prompt or lock). An embedded
///   evaluation does NOT end on a wrong finger — the system silently retries (owner test 2026-10-10) —
///   so a `NoMatchWatcher` reads the system's own "no-match" log line. Touch ID lockout also ends in
///   `.failed`. Cancels caused by losing focus are not failures; the listener re-arms in front again.
/// - With `passwordOnNoMatch` (Curtain mode) a wrong finger does not report `.failed`: the listener
///   switches to **blind password entry** — a focused secure field in its own key window, so the owner
///   types the login password and presses Return even on a screen dimmed to black (no click on "Use
///   Password…"). The password is checked with OpenDirectory; while entry is open the curtain passes
///   hardware keys ONLY while this app is active (they land in the field). 30 s without a key, or 5
///   wrong passwords, return to silent Touch ID listening.
/// CURTAIN LITE CHANGE (password-only mode): on a Mac with no usable Touch ID (Intel with a closed lid,
/// no enrolled finger, or an external keyboard whose sensor Intel cannot read) the listener runs with
/// `passwordOnly`: no Touch ID evaluation, no idle focus grab (agents are never interrupted), and the
/// first person's input opens the blind password card directly. Upstream: ThreeFingerSwitcher 1714192.
@MainActor
final class SilentOwnerListener {
    enum Result: Equatable { case success, failed }

    /// Agent idle time after which the listener takes focus by itself.
    nonisolated static let idleGrab: TimeInterval = 15
    /// Delay between re-activating the agent's app and re-posting its held keys.
    nonisolated static let handBackDelay: TimeInterval = 0.15
    /// `eventSourceUserData` stamp on re-posted agent keys (the curtain passes them as-is).
    nonisolated static let repostMarker: Int64 = 0x5446_5343   // "TFSC"

    /// Owner-check outcomes.
    private let onResult: (Result) -> Void
    /// Curtain mode: a wrong finger opens blind password entry instead of reporting `.failed`.
    private let passwordOnNoMatch: Bool
    /// CURTAIN LITE: no Touch ID at all; a person's input opens the password card.
    let passwordOnly: Bool
    /// Lets the curtain pass hardware keys into the password field (set only during entry).
    var setKeyPassThrough: (Bool) -> Void = { _ in }
    nonisolated static let passwordIdleTimeout: TimeInterval = 30
    /// CURTAIN LITE: a trusted user (Screen Sharing owner, agent) acted this recently -> the card stays
    /// away, so it never steals focus from them (zion, 2026-12-14: remote clicks were lost to the card).
    nonisolated static let trustedQuiet: TimeInterval = 5
    nonisolated static let maxPasswordTries = 5
    private var passwordField: NSSecureTextField?
    /// CURTAIN LITE: the card was opened by the owner's own request (menu Lower / Quit). Trusted keys
    /// (Screen Sharing) then type into it instead of closing it.
    private var ownerRequested = false
    private var passwordTries = 0
    private var passwordDeadline: DispatchWorkItem?
    private var verifying = false
    /// Where the Touch ID view sits during password entry (nil otherwise).
    private var touchIDSlot: NSView?
    private var passwordCard: CurtainPasswordCard?
    private var typingObserver: NSObjectProtocol?
    /// Back-off for Touch ID re-arms that end without an answer (1 s doubling to 15 s).
    private var rearmDelay: TimeInterval = 1
    private var window: NSWindow?
    private var context: LAContext?
    private var evaluating = false
    /// Bumped per evaluation and on cancel: a late answer from an old context is ignored.
    private var generation = 0
    private var paused = false
    private var handingBack = false
    private var held: [CGEvent] = []
    private var returnApp: NSRunningApplication?
    private var lastTrusted = Date().timeIntervalSinceReferenceDate
    private var lastGrab: TimeInterval = 0
    private var retryAfter: TimeInterval = 0
    private var timer: Timer?
    private var activationObserver: NSObjectProtocol?
    private var noMatchWatcher: NoMatchWatcher?

    /// Touch ID can read a finger now (no sensor / clamshell / lockout → false; the controller then
    /// uses the visible prompt instead).
    static func available() -> Bool {
        var err: NSError?
        return LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &err)
    }

    init(passwordOnNoMatch: Bool = false, passwordOnly: Bool = false, onResult: @escaping (Result) -> Void) {
        self.passwordOnNoMatch = passwordOnNoMatch
        self.passwordOnly = passwordOnly
        self.onResult = onResult
    }

    /// True while blind password entry is open.
    var inPasswordEntry: Bool { passwordField != nil }

    private var now: TimeInterval { Date().timeIntervalSinceReferenceDate }
    private var isFront: Bool { NSApp.isActive }

    // MARK: - Lifecycle

    func start() {
        let w = KeyableWindow(contentRect: NSRect(x: 0, y: 0, width: 2, height: 2),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = false
        w.ignoresMouseEvents = true          // agent clicks fall through to the app underneath
        w.level = .screenSaver
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        w.isReleasedWhenClosed = false
        window = w
        hideIcon()
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated { self?.otherAppActivated(app) }
        }
        let t = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        t.tolerance = 0.3
        RunLoop.main.add(t, forMode: .common)
        timer = t
        if passwordOnly { return }   // CURTAIN LITE: nothing to listen to until a person touches the Mac
        let watcher = NoMatchWatcher { [weak self] in self?.fingerNotRecognized() }
        watcher.start()
        noMatchWatcher = watcher
        takeFocus()   // listen from the first second (the agent is idle at arm time)
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        noMatchWatcher?.stop()
        noMatchWatcher = nil
        endPasswordEntry(resume: false)
        if let o = activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(o) }
        activationObserver = nil
        cancelEvaluation()
        flushHeld()
        let wasFront = isFront
        window?.makeFirstResponder(nil)
        window?.contentView = nil
        window?.orderOut(nil)
        window = nil
        // Give the screen back to the app that was in front before the curtain took focus.
        if wasFront, let app = returnApp, !app.isTerminated { app.activate() }
    }

    /// A person touched the Mac: take focus now and show the fingerprint icon (the owner's cue).
    func attend() {
        if passwordOnly, now - lastTrusted < Self.trustedQuiet { return }   // CURTAIN LITE rule 1
        if inPasswordEntry { focusPasswordField(); return }
        if passwordOnly {
            // CURTAIN LITE: open the blind password card (after 5 wrong passwords, wait 30 s first).
            guard now >= retryAfter else { return }
            paused = true
            beginPasswordEntry()
            return
        }
        paused = false
        retryAfter = 0
        showIcon()
        takeFocus()
    }

    /// CURTAIN LITE: the owner asked to lower the curtain (menu Lower / Quit). Open the card now, also for
    /// a remote owner; success ends the session like a person's correct password, nothing else does.
    func requestUnlock() {
        ownerRequested = true
        if inPasswordEntry { focusPasswordField(); return }
        paused = true
        retryAfter = 0
        beginPasswordEntry()
        GuardLog.write("password-entry requested by the owner (lower / quit)")
    }

    /// Pause while the visible password prompt is up (it needs focus); resume afterwards.
    func setPaused(_ on: Bool) {
        paused = on
        if on { cancelEvaluation() } else { retryAfter = 0 }
    }

    // MARK: - Agent input (called by the curtain tap for every trusted event)

    /// Returns true when the event was HELD (the curtain swallows it; it is re-posted after focus
    /// returns to the agent's app). Only keyboard events need this: they go to the key window — ours.
    func noteTrusted(_ type: CGEventType, _ event: CGEvent) -> Bool {
        lastTrusted = now
        // CURTAIN LITE: an owner-requested card takes the trusted user's keys (they type the password remotely).
        if ownerRequested, inPasswordEntry { return false }
        // CURTAIN LITE rule 4: the trusted user (Screen Sharing owner, agent) types while the card is open:
        // close the card and re-deliver the keys to the app they were meant for, instead of holding them.
        if passwordOnly, inPasswordEntry, Self.isKeyboard(type), let copy = event.copy() {
            GuardLog.write("password-entry closed (trusted keys)")
            endPasswordEntry(resume: false)
            paused = false
            copy.setIntegerValueField(.eventSourceUserData, value: Self.repostMarker)
            held.append(copy)
            if !handingBack { handBack() }
            return true
        }
        guard isFront || handingBack || inPasswordEntry, Self.isKeyboard(type), let copy = event.copy() else { return false }
        copy.setIntegerValueField(.eventSourceUserData, value: Self.repostMarker)
        held.append(copy)
        // During password entry the agent waits: its keys must not land in the owner's field.
        if !handingBack, !inPasswordEntry { handBack() }
        return true
    }

    nonisolated static func isKeyboard(_ type: CGEventType) -> Bool {
        type == .keyDown || type == .keyUp || type == .flagsChanged
    }

    private func handBack() {
        handingBack = true
        cancelEvaluation()
        hideIcon()
        if let app = returnApp, !app.isTerminated { app.activate() } else { NSApp.hide(nil) }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.handBackDelay) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.handingBack else { return }
                self.flushHeld()
            }
        }
    }

    private func flushHeld() {
        let events = held
        held = []
        handingBack = false
        for e in events { e.post(tap: .cgSessionEventTap) }
    }

    // MARK: - Focus + evaluation

    private func otherAppActivated(_ app: NSRunningApplication?) {
        guard let app, app.processIdentifier != getpid() else { return }
        returnApp = app
        // CURTAIN LITE rule 2: a trusted user moved focus away from the card: close it, do not fight back.
        if passwordOnly, inPasswordEntry, now - lastTrusted < Self.trustedQuiet {
            GuardLog.write("password-entry closed (trusted input took focus)")
            endPasswordEntry(resume: true)
            return
        }
        rearmDelay = 1
        // Touch ID stops reading once we are not in front; drop the context so the next grab is clean.
        cancelEvaluation()
        hideIcon()
    }

    private func tick() {
        if passwordOnly { return }   // CURTAIN LITE: no Touch ID evaluation, no idle focus grab
        // Password entry: Touch ID keeps listening beside the field (another enrolled finger works).
        if inPasswordEntry {
            if isFront, !evaluating, !verifying { startEvaluation() }
            return
        }
        guard !paused, !handingBack else { return }
        if isFront {
            if !evaluating { ensureKey(); startEvaluation() }
        } else if now - lastTrusted >= Self.idleGrab, now - lastGrab >= 5 {
            takeFocus()
        }
    }

    private func takeFocus() {
        guard !paused, !handingBack, window != nil else { return }
        lastGrab = now
        if !isFront {
            if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != getpid() {
                returnApp = front
            }
            NSApp.activate(ignoringOtherApps: true)
        }
        ensureKey()
        startEvaluation()
    }

    /// Order front + key ONLY when not already key: each call is a WindowServer round trip, and the
    /// per-input path must never repeat it (perf audit 2026-10-10).
    private func ensureKey() {
        guard let window, !(isFront && window.isKeyWindow) else { return }
        window.orderFrontRegardless()
        window.makeKey()
    }

    /// True when the password field is already being edited (its field editor is first responder).
    /// `makeFirstResponder(field)` while editing ENDS and RESTARTS editing — each restart spawned a new
    /// CursorUIViewService indicator; at input rates that leaked thousands and pinned WindowServer.
    private var passwordFieldIsEditing: Bool {
        guard let window, let field = passwordField else { return false }
        if window.firstResponder === field { return true }
        if let editor = window.firstResponder as? NSText, editor.delegate === field { return true }
        return false
    }

    private func startEvaluation() {
        guard !passwordOnly else { return }   // CURTAIN LITE
        guard !evaluating, now >= retryAfter, let window else { return }
        guard !paused || inPasswordEntry else { return }
        let ctx = LAContext()
        ctx.localizedFallbackTitle = ""
        if let slot = touchIDSlot {
            // Password entry: the sensor icon sits beside the field; the field keeps keyboard focus.
            slot.subviews.forEach { $0.removeFromSuperview() }
            let view = LAAuthenticationView(context: ctx, controlSize: .small)
            view.frame = slot.bounds
            view.autoresizingMask = [.width, .height]
            slot.addSubview(view)
            if let field = passwordField, !passwordFieldIsEditing { window.makeFirstResponder(field) }
        } else {
            let view = LAAuthenticationView(context: ctx, controlSize: .large)
            view.frame = NSRect(origin: .zero, size: window.frame.size)
            view.autoresizingMask = [.width, .height]
            window.contentView = view
        }
        context = ctx
        evaluating = true
        generation += 1
        let g = generation
        ctx.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics,
                           localizedReason: "end Keep Awake") { [weak self] ok, error in
            let code = (error as? LAError)?.code
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.evaluationEnded(g, ok: ok, code: code) }
            }
        }
    }

    private func evaluationEnded(_ g: Int, ok: Bool, code: LAError.Code?) {
        guard g == generation, evaluating else { return }   // a cancelled context's late answer
        context = nil
        evaluating = false
        if ok || code == .authenticationFailed || code == .biometryLockout { rearmDelay = 1 }
        if ok {
            if inPasswordEntry { GuardLog.write("password-entry closed by touch id") }
            endPasswordEntry(resume: false)
            onResult(.success)
            return
        }
        if inPasswordEntry {
            // Wrong finger again or lockout: the password field stays; re-arm Touch ID unless locked out.
            retryAfter = now + (code == .biometryLockout ? 3600 : 1)
            return
        }
        switch code {
        case .authenticationFailed?, .biometryLockout?:
            // A finger was read and it is not the owner's (or Touch ID gave up).
            wrongFinger()
        default:
            // Lost focus, system cancel, not interactive…: not an answer. Re-arm with back-off so a
            // repeating non-answer can't rebuild the Touch ID view every second forever.
            retryAfter = now + rearmDelay
            rearmDelay = min(rearmDelay * 2, 15)
        }
    }

    /// The system reported a wrong finger. Only OUR silent evaluation counts (the visible prompt has
    /// its own retries and its password option).
    private func fingerNotRecognized() {
        guard evaluating, !paused, isFront else { return }
        cancelEvaluation()
        wrongFinger()
    }

    private func wrongFinger() {
        paused = true
        if passwordOnNoMatch { beginPasswordEntry() } else { onResult(.failed) }
    }

    // MARK: - Blind password entry (Curtain mode, after a wrong finger)

    private func beginPasswordEntry() {
        guard let window, passwordField == nil else { return }
        passwordTries = 0
        if passwordOnly, let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != getpid() {
            returnApp = front   // CURTAIN LITE: give the screen back to it when the card closes
        }
        let card = CurtainPasswordCard(touchID: !passwordOnly)
        let side = CurtainPasswordCard.size
        touchIDSlot = card.touchIDSlot
        passwordCard = card
        let field = card.field
        field.target = self
        field.action = #selector(passwordSubmitted(_:))
        window.contentView = card
        window.hasShadow = true
        if let screen = NSScreen.main ?? NSScreen.screens.first {
            let f = screen.frame
            window.setFrame(NSRect(x: f.midX - side.width / 2, y: f.midY - side.height / 2,
                                   width: side.width, height: side.height), display: true)
        }
        window.alphaValue = 1
        passwordField = field
        setKeyPassThrough(true)
        typingObserver = NotificationCenter.default.addObserver(
            forName: NSControl.textDidChangeNotification, object: field, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.armPasswordDeadline() } }
        retryAfter = now + 1          // the wrong finger is probably still on the sensor
        focusPasswordField()
        armPasswordDeadline()
        GuardLog.write(passwordOnly ? "password-entry open (password only)" : "password-entry open (finger not recognized)")
    }

    private func focusPasswordField() {
        guard let window, let field = passwordField else { return }
        if !isFront { NSApp.activate(ignoringOtherApps: true) }
        ensureKey()
        if !passwordFieldIsEditing { window.makeFirstResponder(field) }
        // The idle deadline is re-armed by real typing (textDidChange), never by pointer noise.
    }

    private func armPasswordDeadline() {
        passwordDeadline?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.endPasswordEntry(resume: true) }
        }
        passwordDeadline = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.passwordIdleTimeout, execute: work)
    }

    @objc private func passwordSubmitted(_ sender: NSSecureTextField) {
        let password = sender.stringValue
        guard !password.isEmpty, !verifying else { return }
        verifying = true
        armPasswordDeadline()
        let user = NSUserName()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let ok = Self.verifyLoginPassword(user: user, password: password)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.passwordChecked(ok) }
            }
        }
    }

    private func passwordChecked(_ ok: Bool) {
        verifying = false
        guard let field = passwordField else { return }
        if ok {
            GuardLog.write("password-entry ok")
            endPasswordEntry(resume: false)
            onResult(.success)
            return
        }
        passwordTries += 1
        field.stringValue = ""
        passwordCard?.shake()
        GuardLog.write("password-entry wrong (\(passwordTries))")
        if passwordTries >= Self.maxPasswordTries {
            endPasswordEntry(resume: true)
            retryAfter = now + 30
        }
    }

    /// Close entry. `resume` returns to silent Touch ID listening (timeout / too many tries).
    private func endPasswordEntry(resume: Bool) {
        passwordDeadline?.cancel()
        passwordDeadline = nil
        ownerRequested = false
        guard passwordField != nil else { return }
        cancelEvaluation()
        if let o = typingObserver { NotificationCenter.default.removeObserver(o) }
        typingObserver = nil
        // Leave no text field behind in the key window (a stale secure field kept re-activating text
        // input on every later makeKey).
        window?.makeFirstResponder(nil)
        window?.contentView = NSView()
        touchIDSlot = nil
        passwordCard = nil
        window?.hasShadow = false
        retryAfter = 0
        passwordField?.stringValue = ""
        passwordField = nil
        setKeyPassThrough(false)
        hideIcon()
        if resume {
            GuardLog.write("password-entry closed")
            paused = false
            if !held.isEmpty { handBack() }
            else if passwordOnly, isFront {
                // CURTAIN LITE: the card is gone; give focus back so the agent keeps working.
                if let app = returnApp, !app.isTerminated { app.activate() } else { NSApp.hide(nil) }
            }
        }
    }

    /// The login password check (OpenDirectory, the local user's record). Never logs the password.
    nonisolated static func verifyLoginPassword(user: String, password: String) -> Bool {
        do {
            let node = try ODNode(session: ODSession.default(), type: ODNodeType(kODNodeTypeAuthentication))
            let record = try node.record(withRecordType: kODRecordTypeUsers, name: user, attributes: nil)
            try record.verifyPassword(password)
            return true
        } catch {
            return false
        }
    }

    private func cancelEvaluation() {
        generation += 1
        guard let ctx = context else { evaluating = false; return }
        context = nil
        evaluating = false
        ctx.invalidate()
    }

    // MARK: - The fingerprint icon

    private func showIcon() {
        guard let window, let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let side: CGFloat = 96
        let f = screen.frame
        let target = NSRect(x: f.midX - side / 2, y: f.midY - side / 2, width: side, height: side)
        if window.frame == target, window.alphaValue == 1 { return }
        window.setFrame(NSRect(x: f.midX - side / 2, y: f.midY - side / 2, width: side, height: side), display: true)
        window.alphaValue = 1
    }

    private func hideIcon() {
        guard let window else { return }
        window.setFrame(NSRect(x: 0, y: 0, width: 2, height: 2), display: false)
        window.alphaValue = 0.01   // not 0: a fully transparent window is not key-able for Touch ID
    }
}

/// A borderless window that can become key (Touch ID reads only for the key window of the active app).
private final class KeyableWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Watches the system log for Touch ID's "no-match" (a finger was read and it is not enrolled).
/// LocalAuthentication has no public per-attempt callback, and an embedded evaluation keeps retrying
/// silently, so this is the only signal for "wrong finger" before lockout. `/usr/bin/log stream` runs
/// as the user (admin needed to read the log; without it nothing arrives and lockout stays the
/// fallback). Fail-soft: if Apple changes the message, the listener still works, it just waits for
/// lockout to show the prompt.
@MainActor
final class NoMatchWatcher {
    nonisolated static let predicate = #"process == "coreauthd" AND eventMessage CONTAINS "received no-match""#
    private let onNoMatch: () -> Void
    private var process: Process?
    private var buffer = ""

    init(onNoMatch: @escaping () -> Void) { self.onNoMatch = onNoMatch }

    func start() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        p.arguments = ["stream", "--style", "compact", "--predicate", Self.predicate]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        pipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.consume(text) } }
        }
        do { try p.run(); process = p } catch { pipe.fileHandleForReading.readabilityHandler = nil }
    }

    func stop() {
        if let p = process {
            (p.standardOutput as? Pipe)?.fileHandleForReading.readabilityHandler = nil
            if p.isRunning { p.terminate() }
        }
        process = nil
    }

    /// Exposed for tests: feed raw stream text; fires once per no-match line.
    func consume(_ text: String) {
        buffer += text
        while let nl = buffer.firstIndex(of: "\n") {
            let line = String(buffer[..<nl])
            buffer.removeSubrange(...nl)
            if Self.isNoMatch(line) { onNoMatch() }
        }
    }

    /// A real coreauthd no-match line. NOT the stream's own banner, which echoes the predicate
    /// ("Filtering the log data using \"… received no-match\"") — matching it opened the password
    /// card a few ms after every curtain start (owner report 2026-10-10).
    nonisolated static func isNoMatch(_ line: String) -> Bool {
        !line.hasPrefix("Filtering") && line.contains("coreauthd[") && line.contains("has received no-match")
    }
}
