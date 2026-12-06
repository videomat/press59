import Foundation

/// A key event as the Hyper key logic sees it.
struct HyperKeyEvent {
    var isDown: Bool
    var isRepeat = false
    /// Whether this is the Hyper key itself (Caps Lock, which sends F18).
    var isHyperKey = false
    /// The typed character, lowercased, if any.
    var character: String?
    /// The virtual key code, for keys without a character such as the arrows.
    var keyCode: Int64?
}

/// What to do with a key event.
enum HyperKeyAction: Equatable {
    /// Let the event through unchanged.
    case passThrough
    /// Let it through with ⌃⌥⇧⌘ added.
    case addHyperModifiers
    /// Drop it.
    case swallow
    /// Drop it and toggle Caps Lock (a quick tap of the Hyper key).
    case toggleCapsLock
    /// Drop it and open Settings.
    case openSettings
    /// Drop it and open (or hide) the app.
    case openApp(URL)
    /// Drop it and wait: the app is already in front, so letting go of the key soon gets
    /// `.openApp` (which hides it), and holding it goes to the app's next window instead.
    /// See `HyperKeyState.nextWindowElapsed()`.
    case waitForHold(URL)
    /// Drop it and move the front window.
    case moveWindow(WindowKey)

    /// Whether the event should still reach other apps.
    var passesEvent: Bool {
        self == .passThrough || self == .addHyperModifiers
    }
}

/// The Hyper key's decision-making, separate from the event tap so it can be tested:
/// - Hyper + an assigned key opens that app; Hyper + `settingsKey` opens Settings.
/// - If that app is already in front, a quick press hides it instead.
/// - Holding the key for `nextWindowDelay` goes to the app's next window once per press.
/// - Hyper + an arrow key or Return moves the front window (optional).
/// - Hyper + any other key gets ⌃⌥⇧⌘.
/// - Pressing and releasing Hyper with no other key in between is a quick tap.
/// - Holding Hyper on its own for `cheatSheetDelay` shows the cheat sheet instead.
struct HyperKeyState {
    static let settingsKey = ","
    static let cheatSheetDelay: TimeInterval = 0.5
    /// How long an app's key is held before it goes to the app's next window.
    static let nextWindowDelay: TimeInterval = 0.35

    /// An app's key that is pressed and not released yet.
    private struct HeldAppKey {
        /// Which press this is. See `heldAppPress`.
        var id: Int
        var keyCode: Int64
        var appURL: URL
        /// Whether this press opened the app, rather than finding it in front.
        var openedApp = false
        /// Whether it opened the app, holding it went to another window, or another key was
        /// pressed since. In each case, letting go of it does nothing.
        var isUsed = false
        /// Whether another key was pressed since, so holding it no longer switches windows.
        var isInterrupted = false
        /// One successful switch consumes this hold until the app key is released.
        var hasSwitchedWindow = false
    }

    private(set) var isHyperDown = false
    private var heldAppKey: HeldAppKey?
    private var appPressCount = 0
    var heldAppKeyCode: Int64? { heldAppKey?.keyCode }
    /// Tells one press of an app's key from the next, even of the same key: a press whose
    /// key-up was missed is followed by another with the same key code.
    var heldAppPress: Int? { heldAppKey?.id }
    /// Whether the held key opened its app, so that was already shown and counted.
    var heldAppKeyOpenedApp: Bool { heldAppKey?.openedApp ?? false }
    /// Whether an app's key is held, so `nextWindowElapsed()` may be due.
    var isWaitingForHold: Bool { heldAppKey.map { !$0.isInterrupted && !$0.hasSwitchedWindow } ?? false }
    /// Whether another key was pressed while Hyper was held, so releasing it isn't a quick tap.
    private var wasHyperUsed = false
    /// Keys pressed while Hyper was held and not released yet, by key code, with what their
    /// key-down got: `.swallow` or `.addHyperModifiers`.
    private var heldKeys: [Int64: HyperKeyAction] = [:]

    mutating func handle(
        _ event: HyperKeyEvent,
        quickTapTogglesCapsLock: Bool,
        movesWindows: Bool,
        appForKey: (String) -> URL?,
        isFrontmost: (URL) -> Bool = { _ in false }
    ) -> HyperKeyAction {
        if event.isHyperKey {
            if event.isDown {
                if !event.isRepeat {
                    isHyperDown = true
                    wasHyperUsed = false
                }
                return .swallow
            }
            let wasTap = isHyperDown && !wasHyperUsed
            isHyperDown = false
            return wasTap && quickTapTogglesCapsLock ? .toggleCapsLock : .swallow
        }

        // A held app key decides on release, even if Hyper was let go first.
        if var held = heldAppKey, let keyCode = event.keyCode {
            if keyCode == held.keyCode {
                if !event.isDown {
                    heldAppKey = nil
                    heldKeys[keyCode] = nil
                    return held.isUsed ? .swallow : .openApp(held.appURL)
                }
                if event.isRepeat { return .swallow }
                // Pressed again, so its key-up was missed: a new press.
                heldAppKey = nil
            } else if event.isDown {
                held.isUsed = true
                held.isInterrupted = true
                heldAppKey = held
            }
        }

        guard isHyperDown else {
            // Still held from a shortcut after Hyper was let go: its repeats and key-up go the way
            // its key-down did, so "c" isn't typed into the app that Hyper + C just opened.
            guard let keyCode = event.keyCode, let held = heldKeys[keyCode] else { return .passThrough }
            if event.isDown && !event.isRepeat {
                // Pressed again, so its key-up was missed.
                heldKeys[keyCode] = nil
                return .passThrough
            }
            if !event.isDown { heldKeys[keyCode] = nil }
            return held
        }
        wasHyperUsed = true

        var action = shortcutAction(for: event, movesWindows: movesWindows, appForKey: appForKey)
        if case .openApp(let appURL) = action, let keyCode = event.keyCode {
            appPressCount += 1
            if isFrontmost(appURL) {
                heldAppKey = HeldAppKey(id: appPressCount, keyCode: keyCode, appURL: appURL)
                action = .waitForHold(appURL)
            } else {
                // Opened now. Holding on goes through its windows once it's in front, and letting
                // go does nothing more.
                heldAppKey = HeldAppKey(id: appPressCount, keyCode: keyCode, appURL: appURL,
                                        openedApp: true, isUsed: true)
            }
        }
        if let keyCode = event.keyCode {
            heldKeys[keyCode] = event.isDown ? (action.passesEvent ? .addHyperModifiers : .swallow) : nil
        }
        return action
    }

    /// What a key does while Hyper is held.
    private func shortcutAction(
        for event: HyperKeyEvent,
        movesWindows: Bool,
        appForKey: (String) -> URL?
    ) -> HyperKeyAction {
        // Act on the first key-down only; repeats and key-ups of a shortcut are dropped too.
        let acts = event.isDown && !event.isRepeat
        if movesWindows, let keyCode = event.keyCode, let windowKey = WindowKey(keyCode: keyCode) {
            return acts ? .moveWindow(windowKey) : .swallow
        }
        if event.character == Self.settingsKey {
            return acts ? .openSettings : .swallow
        }
        if let character = event.character, let appURL = appForKey(character) {
            return acts ? .openApp(appURL) : .swallow
        }
        return .addHyperModifiers
    }

    /// Called when Hyper has been held for `cheatSheetDelay`. Returns whether to show the cheat sheet:
    /// only while Hyper is still down on its own. Releasing it afterwards is then not a quick tap.
    mutating func holdElapsed() -> Bool {
        guard isHyperDown, !wasHyperUsed else { return false }
        wasHyperUsed = true
        return true
    }

    /// Returns the held app once the delay expires. Complete the attempt even if switching fails.
    func nextWindowElapsed() -> URL? {
        isWaitingForHold ? heldAppKey?.appURL : nil
    }

    /// The key has been held for `nextWindowDelay`, so it's a long press: letting go of it no
    /// longer hides the app, even while the app isn't ready and no window was switched yet.
    mutating func holdDelayElapsed() {
        guard isWaitingForHold else { return }
        heldAppKey?.isUsed = true
    }

    /// A slow launch does not consume the hold. Once ready, exactly one attempt is allowed.
    mutating func takeWindowAttempt(isReady: Bool) -> URL? {
        guard isReady, let app = nextWindowElapsed() else { return nil }
        finishWindowAttempt()
        return app
    }

    /// Consume this hold even when no window can be selected. A long press must not hide on release.
    mutating func finishWindowAttempt() {
        heldAppKey?.isUsed = true
        heldAppKey?.hasSwitchedWindow = true
    }

    /// Lets go of the held app key without a key-up, doing nothing: its release went unseen,
    /// so it must not go to the next window, and hiding the app now would come as a surprise.
    mutating func releaseHeldAppKey() {
        guard let keyCode = heldAppKey?.keyCode else { return }
        heldAppKey = nil
        heldKeys[keyCode] = nil
    }

    mutating func reset() {
        isHyperDown = false
        wasHyperUsed = false
        heldKeys = [:]
        heldAppKey = nil
    }
}

/// Keeps a cycle stable when an app reorders its window list after every raise.
struct StableWindowCycle<Window> {
    private var order: [Window] = []

    mutating func next(available: [Window], current: Window?, equals: (Window, Window) -> Bool) -> Window? {
        order.removeAll { old in !available.contains { equals(old, $0) } }
        for window in available where !order.contains(where: { equals($0, window) }) {
            order.append(window)
        }
        guard order.count > 1 else { return nil }
        let index = current.flatMap { current in order.firstIndex { equals($0, current) } } ?? -1
        return order[(index + 1) % order.count]
    }
}
