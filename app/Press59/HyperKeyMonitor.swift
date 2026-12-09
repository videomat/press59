import AppKit
import Carbon.HIToolbox
import OSLog
import ApplicationServices
import IOKit.hidsystem

/// Turns Caps Lock into a Hyper key.
///
/// Caps Lock is remapped to F18 at the HID level with `hidutil`, so it no longer toggles
/// capitals. A keyboard event tap then treats F18 as a held modifier:
/// - Hyper + a bound key opens (or hides) that app. Held, it goes through the app's windows.
/// - Hyper + any other key is sent on as ⌃⌥⇧⌘ + key, so other apps can use it as a shortcut.
/// - A quick tap of Caps Lock on its own still toggles Caps Lock (optional).
/// - Holding Caps Lock on its own shows the cheat sheet of shortcuts (optional).
/// - Each shortcut can be shown on screen as it's pressed, for recordings (optional).
/// - Hyper + the arrow keys move the front window to halves, thirds and quarters of the screen, and
///   Hyper + Return fills the screen (optional).
final class HyperKeyMonitor: ObservableObject {
    @Published private(set) var isTrusted = AXIsProcessTrusted()
    @Published private(set) var isRunning = false
    /// Set while an app holds secure keyboard input, e.g. with a password field in focus. macOS
    /// then hides every key press from the event tap, so no shortcut works until the app lets go.
    @Published private(set) var isPausedBySecureInput = false
    /// The app holding secure input, if macOS says which. A password field in a browser
    /// extension counts as the browser.
    @Published private(set) var secureInputAppName: String?

    var secureInputMessage: String {
        "Paused: \(secureInputAppName ?? "a password field") is using secure keyboard input"
    }

    private static let f18KeyCode: Int64 = 0x4F
    private static let hyperFlags: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate, .maskShift]
    private static let hidutil = URL(fileURLWithPath: "/usr/bin/hidutil")

    /// Called when Hyper + `HyperKeyState.settingsKey` is pressed, so Settings are reachable
    /// when macOS hides the menu bar icon.
    var onOpenSettings: (() -> Void)?
    /// Called to show or hide the cheat sheet while Hyper is held on its own.
    var onShowCheatSheet: (() -> Void)?
    var onHideCheatSheet: (() -> Void)?
    /// Called after each shortcut, to show it on screen and count it.
    var onShortcut: ((Keystroke) -> Void)?
    /// Called when Caps Lock is pressed while secure input keeps its shortcuts from working.
    var onPausedPress: ((_ appName: String?) -> Void)?

    private let store: BindingStore
    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var trustTimer: Timer?
    private var secureInputTimer: Timer?
    /// Runs while paused. See `watchPausedPresses`.
    private var pausedPressTimer: Timer?
    private static let secureInputLog = Logger(subsystem: "win.press59.app", category: "SecureInput")
    private var cheatSheetTimer: Timer?
    /// Runs while Hyper is held, to notice a release the tap never saw. See `watchForMissedRelease`.
    private var releaseTimer: Timer?
    /// Runs while an app's key is held. See `updateNextWindowTimer`.
    private var nextWindowTimer: Timer?
    private var windowCycles: [pid_t: StableWindowCycle<AXUIElement>] = [:]
    private static let windowLog = Logger(subsystem: "win.press59.app", category: "WindowSwitch")
    private struct RememberedWindow {
        let pid: pid_t
        let window: AXUIElement?
        let menuItem: AXUIElement?
    }
    private var rememberedWindows: [String: RememberedWindow] = [:]
    private var appActionID = UUID()
    private var pendingActivationBundleID: String?
    private var workspaceObservers: [NSObjectProtocol] = []
    /// The press `nextWindowTimer` is for. See `HyperKeyState.heldAppPress`.
    private var nextWindowPress: Int?
    /// The app Press59 is leaving, whose focused window it has just saved.
    private var windowSavedOnLeaving: pid_t?
    /// The key of that app, for the on-screen badge.
    private var heldAppCharacter = ""
    /// The window Press59 last moved, where to, and the frame it ended up with.
    private var lastMove: (window: AXUIElement, position: WindowPosition, frame: CGRect)?
    private var state = HyperKeyState()

    init(store: BindingStore) {
        self.store = store
    }

    func start() {
        guard !isRunning else { return }
        guard requestTrust() else {
            retryStartLater()
            return
        }
        // The tap can fail even when trusted, e.g. for a moment right after Accessibility is
        // granted, so keep trying instead of leaving Caps Lock unmapped until a relaunch.
        guard installTap() else {
            retryStartLater()
            return
        }
        setCapsLockRemapped(true)
        isRunning = true
        observeAppChanges()
        watchSecureInput()
    }

    func stop() {
        appActionID = UUID()
        pendingActivationBundleID = nil
        windowSavedOnLeaving = nil
        for observer in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        workspaceObservers = []
        trustTimer?.invalidate()
        trustTimer = nil
        secureInputTimer?.invalidate()
        secureInputTimer = nil
        pausedPressTimer?.invalidate()
        pausedPressTimer = nil
        isPausedBySecureInput = false
        secureInputAppName = nil
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        }
        tap = nil
        runLoopSource = nil
        releaseHyper()
        if isRunning {
            setCapsLockRemapped(false)
        }
        isRunning = false
    }

    private func observeAppChanges() {
        let center = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(center.addObserver(forName: NSWorkspace.didDeactivateApplicationNotification,
                                                     object: nil, queue: .main) { [weak self] notification in
            guard let self, let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            // This also covers Cmd-Tab and clicks into another app. A failed read clears
            // the old memory rather than allowing a stale window to override macOS. But not the
            // window saved a moment ago, on leaving the app with its shortcut: an app that is
            // hidden or no longer in front may not give its focused window.
            let justSaved = self.windowSavedOnLeaving == app.processIdentifier
            if justSaved { self.windowSavedOnLeaving = nil }
            self.rememberFocusedWindow(of: app, keepsOldOnFailure: justSaved)
        })
        workspaceObservers.append(center.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                                     object: nil, queue: .main) { [weak self] notification in
            guard let self, let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  let bundleID = app.bundleIdentifier else { return }
            if self.windowSavedOnLeaving == app.processIdentifier { self.windowSavedOnLeaving = nil }
            if self.pendingActivationBundleID != bundleID {
                if self.pendingActivationBundleID != nil { self.cancelWindowRestoration() }
                self.rememberedWindows[bundleID] = nil
            }
        })
    }

    private func cancelWindowRestoration() {
        appActionID = UUID()
        pendingActivationBundleID = nil
    }

    // MARK: - Accessibility

    @discardableResult
    private func requestTrust() -> Bool {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        isTrusted = AXIsProcessTrustedWithOptions(options)
        return isTrusted
    }

    /// Calls `start()` again every second, once the app is trusted.
    private func retryStartLater() {
        trustTimer?.invalidate()
        trustTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] timer in
            guard let self, AXIsProcessTrusted() else { return }
            timer.invalidate()
            self.trustTimer = nil
            self.isTrusted = true
            self.start()
        }
    }

    // MARK: - Secure input

    /// macOS doesn't tell when secure input starts or ends, so ask every couple of seconds.
    private func watchSecureInput() {
        secureInputTimer?.invalidate()
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.checkSecureInput() }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        secureInputTimer = timer
        checkSecureInput()
    }

    private func checkSecureInput() {
        let isOn = IsSecureEventInputEnabled()
        let appName = isOn ? Self.secureInputAppName : nil
        // Only on a change, so the menu and Settings aren't redrawn every two seconds.
        if appName != secureInputAppName { secureInputAppName = appName }
        guard isOn != isPausedBySecureInput else { return }
        isPausedBySecureInput = isOn
        watchPausedPresses(isOn)
        Self.secureInputLog.notice("Secure input \(isOn ? "on: paused" : "off: resumed", privacy: .public), held by \(appName ?? "-", privacy: .public)")
    }

    /// The app holding secure input, which only the I/O Registry tells.
    private static var secureInputAppName: String? {
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        guard root != 0 else { return nil }
        defer { IOObjectRelease(root) }
        guard let users = IORegistryEntryCreateCFProperty(root, "IOConsoleUsers" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? [[String: Any]],
              let pid = users.lazy.compactMap({ $0["kCGSSessionSecureInputPID"] as? Int }).first else { return nil }
        return NSRunningApplication(processIdentifier: pid_t(pid))?.localizedName
    }

    /// The tap sees no key while paused, and macOS doesn't tell whether F18 is down either. But
    /// like every function key, F18 sets the Fn flag while it's held, and that still shows. So ask
    /// often enough to catch a press, to say on screen why nothing happened.
    private func watchPausedPresses(_ watches: Bool) {
        pausedPressTimer?.invalidate()
        pausedPressTimer = nil
        guard watches else { return }
        var wasDown = Self.isFunctionKeyPressed
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            let isDown = Self.isFunctionKeyPressed
            if isDown && !wasDown {
                Self.secureInputLog.notice("Caps Lock pressed while paused")
                self?.onPausedPress?(self?.secureInputAppName)
            }
            wasDown = isDown
        }
        RunLoop.main.add(timer, forMode: .common)
        pausedPressTimer = timer
    }

    /// Whether a function key such as F18 is down, going by the Fn flag. Not the arrow keys, which
    /// set it along with the keypad flag. The Fn (Globe) key and the other function keys can't be
    /// told apart from F18 here, so they show the notice too.
    private static var isFunctionKeyPressed: Bool {
        let flags = CGEventSource.flagsState(.hidSystemState)
        return flags.contains(.maskSecondaryFn) && !flags.contains(.maskNumericPad)
    }

    // MARK: - Caps Lock remapping

    /// Adds or removes only Press59's Caps Lock → F18, keeping mappings set by other tools.
    private func setCapsLockRemapped(_ remapped: Bool) {
        guard let current = KeyMappings.parse(runHidutil(["property", "--get", "UserKeyMapping"])) else {
            // The current mappings can't be read, so they can't be preserved. Remapping still has to
            // work, and removing must not leave Caps Lock stuck as F18, so fall back to Press59's own.
            runHidutil(["property", "--set", KeyMappings.json(remapped ? [KeyMappings.capsLockToF18] : [])])
            return
        }
        let updated = remapped ? KeyMappings.adding(to: current) : KeyMappings.removing(from: current)
        guard updated != current else { return }
        runHidutil(["property", "--set", KeyMappings.json(updated)])
    }

    @discardableResult
    private func runHidutil(_ arguments: [String]) -> String {
        let process = Process()
        let output = Pipe()
        process.executableURL = Self.hidutil
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return ""
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    /// Flips the system Caps Lock state (and its light), since the physical key now sends F18.
    private func toggleCapsLock() {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(kIOHIDSystemClass))
        guard service != 0 else { return }
        defer { IOObjectRelease(service) }
        var connect: io_connect_t = 0
        guard IOServiceOpen(service, mach_task_self_, UInt32(kIOHIDParamConnectType), &connect) == KERN_SUCCESS else { return }
        defer { IOServiceClose(connect) }
        var isOn = false
        IOHIDGetModifierLockState(connect, Int32(kIOHIDCapsLockState), &isOn)
        IOHIDSetModifierLockState(connect, Int32(kIOHIDCapsLockState), !isOn)
    }

    // MARK: - Event tap

    private func installTap() -> Bool {
        let mask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
            | (1 << CGEventType.leftMouseDown.rawValue) | (1 << CGEventType.rightMouseDown.rawValue)
            | (1 << CGEventType.otherMouseDown.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let monitor = Unmanaged<HyperKeyMonitor>.fromOpaque(refcon).takeUnretainedValue()
            return monitor.handle(type: type, event: event)
        }
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: CGEventMask(mask),
            callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return false }

        // Moving windows waits on other apps, on the thread the tap runs on. One that doesn't answer
        // should hold up the keyboard for a second at most, not the default six.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 1)

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.tap = tap
        runLoopSource = source
        return true
    }

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            // Keys pressed while the tap was off went by unseen, maybe Hyper's release among them.
            // Without it every key would stay a shortcut, so let go unless Hyper is known to be down.
            if !(releaseTimer != nil && Self.isHyperKeyPressed) { releaseHyper() }
            return Unmanaged.passUnretained(event)
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            cancelWindowRestoration()
            return Unmanaged.passUnretained(event)
        case .keyDown, .keyUp:
            break
        default:
            return Unmanaged.passUnretained(event)
        }

        let keyEvent = HyperKeyEvent(
            isDown: type == .keyDown,
            isRepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0,
            isHyperKey: event.getIntegerValueField(.keyboardEventKeycode) == Self.f18KeyCode,
            character: character(of: event, latinFallback: state.isHyperDown),
            keyCode: event.getIntegerValueField(.keyboardEventKeycode)
        )
        let action = state.handle(
            keyEvent,
            quickTapTogglesCapsLock: store.quickTapTogglesCapsLock,
            movesWindows: store.movesWindows,
            appForKey: { [store] in store.binding(for: $0)?.appURL },
            isFrontmost: { appURL in
                let bundleID = Bundle(url: appURL)?.bundleIdentifier
                return bundleID != nil && NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleID
            }
        )
        if keyEvent.isDown && action.passesEvent { cancelWindowRestoration() }
        updateNextWindowTimer()
        updateCheatSheet(for: keyEvent)
        if keyEvent.isHyperKey, !keyEvent.isRepeat {
            if keyEvent.isDown {
                watchForMissedRelease()
            } else {
                releaseTimer?.invalidate()
                releaseTimer = nil
            }
        }

        var keystroke: Keystroke?
        // A shortcut shows (and counts) once, on its first key-down; an app hidden on its key-up
        // after `.waitForHold` shows then.
        let isShortcutPress = keyEvent.isDown && !keyEvent.isRepeat
        switch action {
        case .passThrough, .swallow:
            break
        case .waitForHold:
            heldAppCharacter = keyEvent.character ?? ""
        case .addHyperModifiers:
            event.flags.formUnion(Self.hyperFlags)
            keystroke = Keystroke.hyper(character: keyEvent.character, keyCode: keyEvent.keyCode)
        case .toggleCapsLock:
            toggleCapsLock()
        case .openSettings:
            onOpenSettings?()
            keystroke = .settings
        case .openApp(let appURL):
            heldAppCharacter = keyEvent.character ?? ""
            toggle(appURL, key: keyEvent.character ?? "")
        // Windows are moved after the tap returns: that waits on other apps, and a tap that takes
        // too long to answer is turned off by macOS.
        case .moveWindow(let key):
            DispatchQueue.main.async { [weak self] in
                guard let self, let position = self.moveFrontWindow(key) else { return }
                self.onShortcut?(.window(key, position))
            }
        }
        if let keystroke, isShortcutPress {
            // After the tap returns, so showing or counting it never holds up the keyboard.
            DispatchQueue.main.async { [weak self] in self?.onShortcut?(keystroke) }
        }
        return action.passesEvent ? Unmanaged.passUnretained(event) : nil
    }

    // MARK: - Missed release

    /// Whether macOS has the Caps Lock key (F18 once remapped) as physically down.
    private static var isHyperKeyPressed: Bool {
        isKeyPressed(f18KeyCode)
    }

    /// Whether macOS has the key as physically down.
    private static func isKeyPressed(_ keyCode: Int64) -> Bool {
        CGEventSource.keyState(.hidSystemState, key: CGKeyCode(keyCode))
    }

    /// The tap doesn't see every key: none while a password field has the keyboard (secure input),
    /// and none while macOS has turned the tap off. If Hyper is let go then, it would stay held here
    /// and every key typed afterwards would be a shortcut. So while it's held, check that it's
    /// still down.
    private func watchForMissedRelease() {
        releaseTimer?.invalidate()
        releaseTimer = nil
        // Only when the key reads as down right after it was pressed: if it can't be read here,
        // it would look let go straight away.
        guard Self.isHyperKeyPressed else { return }
        var timesUp = 0
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            timesUp = Self.isHyperKeyPressed ? 0 : timesUp + 1
            // Twice in a row, so a release that's only waiting its turn in the tap is handled first.
            if timesUp >= 2 { self?.releaseHyper() }
        }
        RunLoop.main.add(timer, forMode: .common)
        releaseTimer = timer
    }

    /// Lets go of Hyper without a key-up.
    private func releaseHyper() {
        releaseTimer?.invalidate()
        releaseTimer = nil
        state.reset()
        updateNextWindowTimer()
        endCheatSheet()
    }

    // MARK: - Next window

    /// Runs while an app's key is held, to go to its next window once the app is in front.
    private func updateNextWindowTimer() {
        guard state.isWaitingForHold else {
            nextWindowTimer?.invalidate()
            nextWindowTimer = nil
            nextWindowPress = nil
            return
        }
        // Another press, even of the same key, waits its own delay.
        if nextWindowPress != state.heldAppPress {
            nextWindowTimer?.invalidate()
            nextWindowTimer = nil
        }
        guard nextWindowTimer == nil else { return }
        guard let keyCode = state.heldAppKeyCode else { return }
        nextWindowPress = state.heldAppPress
        // The tap misses key-ups too (secure input, the tap turned off), for example when the
        // app just opened puts focus in a password field. So check the key is still down, but
        // only if it reads as down now: if it can't be read, it would look let go straight away.
        let checksKey = Self.isKeyPressed(keyCode)
        var timesUp = 0
        // The delay belongs to the physical press. Afterwards only readiness is polled;
        // the expensive window/menu selection still gets exactly one attempt.
        let timer = Timer(fire: Date().addingTimeInterval(HyperKeyState.nextWindowDelay),
                          interval: 0.1, repeats: true) { [weak self] _ in
            guard let self else { return }
            guard let appURL = self.state.nextWindowElapsed() else {
                self.updateNextWindowTimer()
                return
            }
            if checksKey {
                timesUp = Self.isKeyPressed(keyCode) ? 0 : timesUp + 1
                // Up now: wait, so a key-up only waiting its turn in the tap is handled first.
                guard timesUp == 0 else {
                    // Twice in a row: the tap missed it.
                    if timesUp >= 2 {
                        self.state.releaseHeldAppKey()
                        self.updateNextWindowTimer()
                    }
                    return
                }
            }
            // A long press from here on, so letting go won't hide the app, ready or not.
            self.state.holdDelayElapsed()
            let ready = self.isReadyForWindowSwitch(appURL)
            let opened = self.state.heldAppKeyOpenedApp
            guard let target = self.state.takeWindowAttempt(isReady: ready) else { return }
            self.updateNextWindowTimer()
            guard self.raiseNextWindow(of: target) else { return }
            self.cancelWindowRestoration()
            self.onShortcut?(.nextWindow(key: self.heldAppCharacter, appURL: target, opened: opened))
        }
        RunLoop.main.add(timer, forMode: .common)
        nextWindowTimer = timer
    }

    private func isReadyForWindowSwitch(_ appURL: URL) -> Bool {
        guard let bundleID = Bundle(url: appURL)?.bundleIdentifier,
              let app = NSWorkspace.shared.frontmostApplication,
              app.bundleIdentifier == bundleID, app.isFinishedLaunching,
              pendingActivationBundleID != bundleID else { return false }
        var window: CFTypeRef?
        return AXUIElementCopyAttributeValue(AXUIElementCreateApplication(app.processIdentifier),
                                            kAXFocusedWindowAttribute as CFString, &window) == .success
            && window.map { CFGetTypeID($0) == AXUIElementGetTypeID() } == true
    }

    // MARK: - Cheat sheet

    private func updateCheatSheet(for event: HyperKeyEvent) {
        if event.isHyperKey && event.isDown {
            if !event.isRepeat && store.showsCheatSheet { scheduleCheatSheet() }
            return
        }
        // Letting go of Hyper or pressing any other key ends the hold.
        endCheatSheet()
    }

    private func scheduleCheatSheet() {
        cheatSheetTimer?.invalidate()
        cheatSheetTimer = Timer.scheduledTimer(withTimeInterval: HyperKeyState.cheatSheetDelay, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.cheatSheetTimer = nil
            if self.state.holdElapsed() {
                self.onShowCheatSheet?()
            }
        }
    }

    private func endCheatSheet() {
        cheatSheetTimer?.invalidate()
        cheatSheetTimer = nil
        onHideCheatSheet?()
    }

    /// The typed character, lowercased. With `latinFallback` (only while Hyper is held, so ordinary
    /// typing isn't slowed), a letter that can't be a shortcut, e.g. Cyrillic, becomes the one the key
    /// has in your Latin layout, as macOS does for ⌘ shortcuts.
    private func character(of event: CGEvent, latinFallback: Bool) -> String? {
        var length = 0
        var chars = [UniChar](repeating: 0, count: 4)
        event.keyboardGetUnicodeString(maxStringLength: chars.count, actualStringLength: &length, unicodeString: &chars)
        guard length > 0 else { return nil }
        let typed = String(utf16CodeUnits: chars, count: length).lowercased()
        guard latinFallback, !KeySuggestions.availableKeys.contains(typed),
              typed.unicodeScalars.allSatisfy(CharacterSet.letters.contains),
              let latin = KeyboardLayout.latinCharacter(for: UInt16(event.getIntegerValueField(.keyboardEventKeycode))),
              KeySuggestions.availableKeys.contains(latin) else { return typed }
        return latin
    }

    // MARK: - Apps

    /// Reports the shortcut only after the requested action succeeds.
    private func toggle(_ appURL: URL, key: String) {
        let actionID = UUID()
        appActionID = actionID
        let bundleID = Bundle(url: appURL)?.bundleIdentifier
        let outgoing = NSWorkspace.shared.frontmostApplication
        let hides = store.hidesFrontmostApp && bundleID != nil && outgoing?.bundleIdentifier == bundleID
        pendingActivationBundleID = hides ? nil : bundleID
        // Accessibility queries must run after the keyboard event tap returns.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.appActionID == actionID else { return }
            if let outgoing, NSWorkspace.shared.frontmostApplication?.processIdentifier == outgoing.processIdentifier {
                self.windowSavedOnLeaving = self.rememberFocusedWindow(of: outgoing) ? outgoing.processIdentifier : nil
            }
            if hides, let outgoing {
                self.hideApp(outgoing, appURL: appURL, key: key, actionID: actionID)
                return
            }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            NSWorkspace.shared.openApplication(at: appURL, configuration: configuration) { [weak self] app, _ in
                DispatchQueue.main.async {
                    guard let self else { return }
                    guard let app else {
                        // It didn't open, so nothing is pending: otherwise holding its key would
                        // wait for it, and Cmd-Tabbing to it would keep stale window memory.
                        if self.appActionID == actionID { self.pendingActivationBundleID = nil }
                        self.windowSavedOnLeaving = nil
                        return
                    }
                    self.onShortcut?(.app(key: key, appURL: appURL, hid: false))
                    self.restoreAfterActivation(app, actionID: actionID)
                }
            }
        }
    }

    private func restoreAfterActivation(_ app: NSRunningApplication, actionID: UUID, attempt: Int = 0) {
        guard appActionID == actionID, !app.isTerminated else { return }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier {
            restoreRememberedWindow(of: app)
            pendingActivationBundleID = nil
        } else if attempt < 10 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                self?.restoreAfterActivation(app, actionID: actionID, attempt: attempt + 1)
            }
        } else {
            pendingActivationBundleID = nil
        }
    }

    private func hideApp(_ app: NSRunningApplication, appURL: URL, key: String,
                         actionID: UUID, attempt: Int = 0) {
        guard appActionID == actionID, !app.isTerminated else { return }
        if attempt == 0 {
            app.hide()
        } else {
            // A Space transition can leave a hide request with only focus changed.
            // Ask the app directly to hide, then verify on a later run-loop turn.
            let result = AXUIElementSetAttributeValue(AXUIElementCreateApplication(app.processIdentifier),
                                                      kAXHiddenAttribute as CFString, kCFBooleanTrue)
            if result != .success { app.hide() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, self.appActionID == actionID, !app.isTerminated else { return }
            if app.isHidden {
                self.onShortcut?(.app(key: key, appURL: appURL, hid: true))
            } else if attempt < 3 {
                self.hideApp(app, appURL: appURL, key: key, actionID: actionID, attempt: attempt + 1)
            }
        }
    }

    /// Returns whether the app's focused window was saved. If it can't be read, the window saved
    /// before is forgotten, unless `keepsOldOnFailure`.
    @discardableResult
    private func rememberFocusedWindow(of app: NSRunningApplication, keepsOldOnFailure: Bool = false) -> Bool {
        guard let bundleID = app.bundleIdentifier else { return false }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXFocusedWindowAttribute as CFString, &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else {
            if !keepsOldOnFailure { rememberedWindows[bundleID] = nil }
            return false
        }
        let window = focused as! AXUIElement
        rememberedWindows[bundleID] = RememberedWindow(
            pid: app.processIdentifier, window: window,
            menuItem: nil
        )
        return true
    }

    private func restoreRememberedWindow(of app: NSRunningApplication) {
        guard let bundleID = app.bundleIdentifier, let saved = rememberedWindows[bundleID] else { return }
        guard saved.pid == app.processIdentifier else {
            rememberedWindows[bundleID] = nil
            return
        }
        // Retained Window-menu entries can select windows on another Space even when
        // AXWindows only lists the windows on the current Space.
        if let item = saved.menuItem,
           AXUIElementPerformAction(item, kAXPressAction as CFString) == .success { return }
        if let window = saved.window {
            AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
            if AXUIElementPerformAction(window, kAXRaiseAction as CFString) == .success { return }
        }
        // Closed windows and restarted apps fall back to normal app activation.
        rememberedWindows[bundleID] = nil
    }

    /// Cycles a stable list of windows; Accessibility does not promise front-to-back order.
    /// Returns whether a window was raised.
    private func raiseNextWindow(of appURL: URL) -> Bool {
        guard let bundleID = Bundle(url: appURL)?.bundleIdentifier,
              let app = NSWorkspace.shared.frontmostApplication,
              app.bundleIdentifier == bundleID else {
            return false
        }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &value)
        guard result == .success, let windows = value as? [AXUIElement] else {
            return false
        }
        let switchable = windows.filter(Self.isSwitchable)
        // Menu selection is scoped to browsers (see `menuSwitchedBrowsers`), whose final
        // Window-menu group lists browser windows rather than native document tabs.
        if selectNextWindowFromMenu(of: appElement) { return true }
        var focused: CFTypeRef?
        AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &focused)
        let current = focused.flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
        windowCycles = windowCycles.filter { NSRunningApplication(processIdentifier: $0.key)?.isTerminated == false }
        guard let next = windowCycles[app.processIdentifier, default: StableWindowCycle()].next(
            available: switchable, current: current, equals: { CFEqual($0, $1) }
        ) else { return false }
        AXUIElementSetAttributeValue(next, kAXMainAttribute as CFString, kCFBooleanTrue)
        let raised = AXUIElementPerformAction(next, kAXRaiseAction as CFString)
        guard raised == .success else { return false }
        rememberedWindows[bundleID] = RememberedWindow(pid: app.processIdentifier, window: next, menuItem: nil)
        return true
    }

    /// The browsers whose windows are switched through their Window menu, which also lists the
    /// windows on other Spaces. Each is checked by hand: an app's last menu group can hold
    /// something other than its windows.
    private static let menuSwitchedBrowsers: Set<String> = [
        "com.apple.Safari", "com.brave.Browser", "com.google.Chrome",
        "com.microsoft.edgemac", "org.mozilla.firefox",
    ]

    /// Standard Window menus put the checked current window and the other window
    /// entries in one group, separated from commands such as Minimize and Zoom.
    private func selectNextWindowFromMenu(of application: AXUIElement) -> Bool {
        guard let menu = windowMenuEntries(of: application), menu.items.count > 1 else { return false }
        let next = menu.items[(menu.current + 1) % menu.items.count]
        let result = AXUIElementPerformAction(next, kAXPressAction as CFString)
        guard result == .success else {
            Self.windowLog.debug("Window menu selection failed: \(result.rawValue)")
            return false
        }
        var pid: pid_t = 0
        if AXUIElementGetPid(application, &pid) == .success,
           let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier {
            rememberedWindows[bundleID] = RememberedWindow(pid: pid, window: nil, menuItem: next)
        }
        return true
    }

    private func windowMenuEntries(of application: AXUIElement) -> (items: [AXUIElement], current: Int)? {
        func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
            return value
        }
        func children(_ element: AXUIElement) -> [AXUIElement] {
            attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
        }
        var pid: pid_t = 0
        guard AXUIElementGetPid(application, &pid) == .success,
              let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier,
              Self.menuSwitchedBrowsers.contains(bundleID) else { return nil }
        guard let bar = attribute(application, kAXMenuBarAttribute),
              CFGetTypeID(bar) == AXUIElementGetTypeID() else {
            Self.windowLog.debug("Window menu unavailable: no menu bar")
            return nil
        }
        // Deliberately support the English menu layout only.
        // Unknown/localized layouts use AX windows instead of guessing menu commands.
        guard let heading = children(bar as! AXUIElement).first(where: {
            attribute($0, kAXTitleAttribute) as? String == "Window"
        }), let menu = children(heading).first else {
            Self.windowLog.debug("Window menu unavailable: unsupported menu layout")
            return nil
        }
        let items = children(menu)
        func isSeparator(_ item: AXUIElement) -> Bool {
            attribute(item, kAXRoleAttribute) as? String == "AXSeparator"
                || (attribute(item, kAXTitleAttribute) as? String ?? "").isEmpty
        }
        guard let separator = items.lastIndex(where: isSeparator), separator + 1 < items.count else {
            Self.windowLog.debug("Window menu unavailable: no final separated group")
            return nil
        }
        let windows = Array(items[(separator + 1)...])
        guard windows.allSatisfy({
            attribute($0, kAXRoleAttribute) as? String == kAXMenuItemRole
                && attribute($0, kAXEnabledAttribute) as? Bool == true
                && (attribute($0, kAXMenuItemCmdCharAttribute) as? String ?? "").isEmpty
                && children($0).isEmpty
        }) else {
            Self.windowLog.debug("Window menu unavailable: final group contains commands or submenus")
            return nil
        }
        let checked = windows.indices.filter {
            !(attribute(windows[$0], kAXMenuItemMarkCharAttribute) as? String ?? "").isEmpty
        }
        guard checked.count == 1, let current = checked.first else {
            Self.windowLog.debug("Window menu unavailable: no unique checked window")
            return nil
        }
        return (windows, current)
    }

    /// A non-minimized window that can become the app's main window.
    private static func isSwitchable(_ window: AXUIElement) -> Bool {
        var role: CFTypeRef?
        var subrole: CFTypeRef?
        var minimized: CFTypeRef?
        AXUIElementCopyAttributeValue(window, kAXRoleAttribute as CFString, &role)
        AXUIElementCopyAttributeValue(window, kAXSubroleAttribute as CFString, &subrole)
        AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &minimized)
        var canBecomeMain: DarwinBoolean = false
        AXUIElementIsAttributeSettable(window, kAXMainAttribute as CFString, &canBecomeMain)
        // Browser windows need not report AXStandardWindow. Accept other main-capable
        // windows too, while excluding sheets, tooltips and floating utility panels.
        let isFloating = subrole as? String == kAXFloatingWindowSubrole
        let accepted = role as? String == kAXWindowRole && minimized as? Bool != true
            && !isFloating && (subrole as? String == kAXStandardWindowSubrole || canBecomeMain.boolValue)
        return accepted
    }

    // MARK: - Windows

    /// Moves the front app's focused window within the screen it's mostly on. Arrows combine with
    /// the previous move (see `WindowPosition.next`) while the window stays where Press59 put it.
    /// Returns where it went, or nil if there's no window to move.
    private func moveFrontWindow(_ key: WindowKey) -> WindowPosition? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              let mainScreen = NSScreen.screens.first else { return nil }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let window = value as! AXUIElement

        let mainHeight = mainScreen.frame.height
        guard let current = frame(of: window) else { return nil }
        var previous: WindowPosition?
        if let lastMove, CFEqual(lastMove.window, window), Self.isSameFrame(lastMove.frame, current) {
            previous = lastMove.position
        }
        let position = WindowPosition.next(key, after: previous)
        let currentInAppKit = ScreenCoordinates.flip(current, mainScreenHeight: mainHeight)
        let screen = NSScreen.screens.max { overlap($0.frame, currentInAppKit) < overlap($1.frame, currentInAppKit) } ?? mainScreen
        let target = ScreenCoordinates.flip(position.frame(in: screen.visibleFrame), mainScreenHeight: mainHeight)

        // Position, size, then position again: an app may refuse a size that doesn't fit where the
        // window still is, and resizing can nudge the window.
        setPosition(target.origin, of: window)
        setSize(target.size, of: window)
        setPosition(target.origin, of: window)
        // Remember where it actually ended up: apps may keep a minimum size or snap to a grid.
        lastMove = frame(of: window).map { (window, position, $0) }
        return position
    }

    /// Frames within a point of each other, allowing for rounding.
    private static func isSameFrame(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) <= 1 && abs(a.minY - b.minY) <= 1 && abs(a.width - b.width) <= 1 && abs(a.height - b.height) <= 1
    }

    private func overlap(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let intersection = a.intersection(b)
        return intersection.isNull ? 0 : intersection.width * intersection.height
    }

    private func frame(of window: AXUIElement) -> CGRect? {
        var positionValue: CFTypeRef?
        var sizeValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &positionValue) == .success,
              AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &sizeValue) == .success else { return nil }
        var position = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionValue as! AXValue, .cgPoint, &position),
              AXValueGetValue(sizeValue as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: position, size: size)
    }

    private func setPosition(_ position: CGPoint, of window: AXUIElement) {
        var position = position
        guard let value = AXValueCreate(.cgPoint, &position) else { return }
        AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, value)
    }

    private func setSize(_ size: CGSize, of window: AXUIElement) {
        var size = size
        guard let value = AXValueCreate(.cgSize, &size) else { return }
        AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, value)
    }
}
