import XCTest

final class HyperKeyLogicTests: XCTestCase {
    private let chrome = URL(fileURLWithPath: "/Applications/Google Chrome.app")
    private var state = HyperKeyState()

    override func setUp() {
        super.setUp()
        state = HyperKeyState()
    }

    private let slack = URL(fileURLWithPath: "/Applications/Slack.app")
    /// The app in front, for keys that act differently when their app already is.
    private var frontmost: URL?

    override func tearDown() {
        frontmost = nil
        super.tearDown()
    }

    private func press(
        _ event: HyperKeyEvent,
        quickTapTogglesCapsLock: Bool = true,
        movesWindows: Bool = true
    ) -> HyperKeyAction {
        state.handle(
            event,
            quickTapTogglesCapsLock: quickTapTogglesCapsLock,
            movesWindows: movesWindows,
            appForKey: { [chrome, slack] key in key == "c" ? chrome : key == "s" ? slack : nil },
            isFrontmost: { [frontmost] in $0 == frontmost }
        )
    }

    private static let hyperDown = HyperKeyEvent(isDown: true, isHyperKey: true)
    private static let hyperRepeat = HyperKeyEvent(isDown: true, isRepeat: true, isHyperKey: true)
    private static let hyperUp = HyperKeyEvent(isDown: false, isHyperKey: true)
    private static func down(_ character: String) -> HyperKeyEvent { HyperKeyEvent(isDown: true, character: character, keyCode: keyCode(character)) }
    private static func up(_ character: String) -> HyperKeyEvent { HyperKeyEvent(isDown: false, character: character, keyCode: keyCode(character)) }
    private static func repeated(_ character: String) -> HyperKeyEvent {
        HyperKeyEvent(isDown: true, isRepeat: true, character: character, keyCode: keyCode(character))
    }
    /// A made-up key code for each character, clear of the arrows and Return.
    private static func keyCode(_ character: String) -> Int64 { 1000 + Int64(character.unicodeScalars.first!.value) }

    // MARK: - Moving windows

    private static let leftArrowDown = HyperKeyEvent(isDown: true, character: "\u{F702}", keyCode: 123)
    private static let leftArrowUp = HyperKeyEvent(isDown: false, character: "\u{F702}", keyCode: 123)

    func testHyperArrowMovesTheWindow() {
        _ = press(Self.hyperDown)
        XCTAssertEqual(press(Self.leftArrowDown), .moveWindow(.left))
        XCTAssertEqual(press(Self.leftArrowUp), .swallow)
    }

    func testHyperArrowGetsModifiersWhenMovingWindowsIsOff() {
        _ = press(Self.hyperDown)
        XCTAssertEqual(press(Self.leftArrowDown, movesWindows: false), .addHyperModifiers)
    }

    func testHyperReturnFillsTheScreen() {
        let returnDown = HyperKeyEvent(isDown: true, character: "\r", keyCode: 36)
        _ = press(Self.hyperDown)
        XCTAssertEqual(press(returnDown), .moveWindow(.fill))
        XCTAssertEqual(press(HyperKeyEvent(isDown: false, character: "\r", keyCode: 36)), .swallow)
        XCTAssertEqual(press(returnDown, movesWindows: false), .addHyperModifiers)
    }

    func testReturnWithoutHyperPassesThrough() {
        XCTAssertEqual(press(HyperKeyEvent(isDown: true, character: "\r", keyCode: 36)), .passThrough)
    }

    func testArrowWithoutHyperPassesThrough() {
        XCTAssertEqual(press(Self.leftArrowDown), .passThrough)
    }

    // MARK: - Cheat sheet

    func testHoldingHyperAloneShowsTheCheatSheet() {
        _ = press(Self.hyperDown)
        XCTAssertTrue(state.holdElapsed())
    }

    func testReleasingAfterTheCheatSheetIsNotATap() {
        _ = press(Self.hyperDown)
        _ = state.holdElapsed()
        XCTAssertEqual(press(Self.hyperUp), .swallow)
    }

    func testShortcutDuringTheCheatSheetStillWorks() {
        _ = press(Self.hyperDown)
        _ = state.holdElapsed()
        XCTAssertEqual(press(Self.down("c")), .openApp(chrome))
    }

    func testNoCheatSheetOnceAnotherKeyWasPressed() {
        _ = press(Self.hyperDown)
        _ = press(Self.down("c"))
        XCTAssertFalse(state.holdElapsed())
    }

    func testNoCheatSheetAfterRelease() {
        _ = press(Self.hyperDown)
        _ = press(Self.hyperUp)
        XCTAssertFalse(state.holdElapsed())
    }

    // MARK: - Quick tap

    func testQuickTapTogglesCapsLock() {
        XCTAssertEqual(press(Self.hyperDown), .swallow)
        XCTAssertEqual(press(Self.hyperUp), .toggleCapsLock)
    }

    func testHoldingWithAutoRepeatIsStillATap() {
        XCTAssertEqual(press(Self.hyperDown), .swallow)
        XCTAssertEqual(press(Self.hyperRepeat), .swallow)
        XCTAssertEqual(press(Self.hyperRepeat), .swallow)
        XCTAssertEqual(press(Self.hyperUp), .toggleCapsLock)
    }

    func testQuickTapDoesNothingWhenTurnedOff() {
        XCTAssertEqual(press(Self.hyperDown, quickTapTogglesCapsLock: false), .swallow)
        XCTAssertEqual(press(Self.hyperUp, quickTapTogglesCapsLock: false), .swallow)
    }

    func testUsingHyperIsNotATap() {
        _ = press(Self.hyperDown)
        _ = press(Self.down("j"))
        _ = press(Self.up("j"))
        XCTAssertEqual(press(Self.hyperUp), .swallow)
    }

    func testReleaseWithoutPressIsNotATap() {
        XCTAssertEqual(press(Self.hyperUp), .swallow)
    }

    // MARK: - Assigned keys

    func testAssignedKeyOpensTheApp() {
        _ = press(Self.hyperDown)
        XCTAssertEqual(press(Self.down("c")), .openApp(chrome))
        XCTAssertEqual(press(Self.up("c")), .swallow)
    }

    func testAssignedKeyRepeatDoesNotOpenAgain() {
        _ = press(Self.hyperDown)
        XCTAssertEqual(press(Self.down("c")), .openApp(chrome))
        XCTAssertEqual(press(HyperKeyEvent(isDown: true, isRepeat: true, character: "c")), .swallow)
    }

    // MARK: - App already in front: quick press hides, holding goes to the next window

    func testQuickPressWithTheAppInFrontActsOnRelease() {
        frontmost = chrome
        _ = press(Self.hyperDown)
        XCTAssertEqual(press(Self.down("c")), .waitForHold(chrome))
        XCTAssertTrue(state.isWaitingForHold)
        XCTAssertEqual(press(Self.repeated("c")), .swallow)
        XCTAssertEqual(press(Self.up("c")), .openApp(chrome))
        XCTAssertFalse(state.isWaitingForHold)
    }

    func testHoldingWithTheAppInFrontSwitchesWindowsAndDoesNotHide() {
        frontmost = chrome
        _ = press(Self.hyperDown)
        _ = press(Self.down("c"))
        XCTAssertEqual(state.nextWindowElapsed(), chrome)
        state.finishWindowAttempt()
        // Continuing to hold, including auto-repeat, must not switch again.
        XCTAssertFalse(state.isWaitingForHold)
        XCTAssertNil(state.nextWindowElapsed())
        XCTAssertEqual(press(Self.repeated("c")), .swallow)
        XCTAssertNil(state.nextWindowElapsed())
        XCTAssertEqual(press(Self.up("c")), .swallow)
        XCTAssertNil(state.nextWindowElapsed())
    }

    func testReleasingAndHoldingAgainAllowsOneMoreSwitch() {
        frontmost = chrome
        _ = press(Self.hyperDown)
        _ = press(Self.down("c"))
        state.finishWindowAttempt()
        XCTAssertEqual(press(Self.up("c")), .swallow)
        XCTAssertEqual(press(Self.down("c")), .waitForHold(chrome))
        XCTAssertEqual(state.nextWindowElapsed(), chrome)
        state.finishWindowAttempt()
        XCTAssertNil(state.nextWindowElapsed())
        XCTAssertEqual(press(Self.up("c")), .swallow)
    }

    func testHoldingAfterOpeningAlsoSwitchesOnlyOnce() {
        _ = press(Self.hyperDown)
        XCTAssertEqual(press(Self.down("c")), .openApp(chrome))
        XCTAssertEqual(state.nextWindowElapsed(), chrome)
        state.finishWindowAttempt()
        XCTAssertNil(state.nextWindowElapsed())
        XCTAssertEqual(press(Self.repeated("c")), .swallow)
        XCTAssertEqual(press(Self.up("c")), .swallow)
    }

    func testSlowAppWaitsUntilReadyAndSwitchesOnlyOnce() {
        _ = press(Self.hyperDown)
        _ = press(Self.down("c"))
        for _ in 0..<10 {
            XCTAssertNil(state.takeWindowAttempt(isReady: false))
            XCTAssertTrue(state.isWaitingForHold)
        }
        XCTAssertEqual(state.takeWindowAttempt(isReady: true), chrome)
        XCTAssertNil(state.takeWindowAttempt(isReady: true))
        XCTAssertEqual(press(Self.up("c")), .swallow)
    }

    func testReleaseWhileAppIsLaunchingCancelsPendingSwitch() {
        _ = press(Self.hyperDown)
        _ = press(Self.down("c"))
        XCTAssertNil(state.takeWindowAttempt(isReady: false))
        _ = press(Self.up("c"))
        XCTAssertNil(state.takeWindowAttempt(isReady: true))
    }

    func testAnotherKeyCancelsSwitchWaitingForApp() {
        _ = press(Self.hyperDown)
        _ = press(Self.down("c"))
        XCTAssertNil(state.takeWindowAttempt(isReady: false))
        _ = press(Self.down("x"))
        XCTAssertNil(state.takeWindowAttempt(isReady: true))
    }

    func testFailedHoldIsConsumedWithoutHidingOnRelease() {
        frontmost = chrome
        _ = press(Self.hyperDown)
        _ = press(Self.down("c"))
        XCTAssertEqual(state.nextWindowElapsed(), chrome)
        state.finishWindowAttempt()
        XCTAssertNil(state.nextWindowElapsed())
        XCTAssertFalse(state.isWaitingForHold)
        XCTAssertEqual(press(Self.repeated("c")), .swallow)
        XCTAssertEqual(press(Self.up("c")), .swallow)
        _ = press(Self.down("c"))
        XCTAssertEqual(state.nextWindowElapsed(), chrome)
    }

    func testLongPressDoesNotHideWhileTheAppIsNotReady() {
        frontmost = chrome
        _ = press(Self.hyperDown)
        _ = press(Self.down("c"))
        state.holdDelayElapsed()
        XCTAssertNil(state.takeWindowAttempt(isReady: false))
        // Still waiting for the app, but letting go now must not hide it.
        XCTAssertTrue(state.isWaitingForHold)
        XCTAssertEqual(press(Self.up("c")), .swallow)
    }

    func testLongPressStillSwitchesOnceTheAppIsReady() {
        frontmost = chrome
        _ = press(Self.hyperDown)
        _ = press(Self.down("c"))
        state.holdDelayElapsed()
        XCTAssertNil(state.takeWindowAttempt(isReady: false))
        XCTAssertEqual(state.takeWindowAttempt(isReady: true), chrome)
        XCTAssertEqual(press(Self.up("c")), .swallow)
    }

    func testEachPressOfTheSameKeyIsItsOwnHold() {
        frontmost = chrome
        _ = press(Self.hyperDown)
        _ = press(Self.down("c"))
        let first = state.heldAppPress
        XCTAssertNotNil(first)
        // Its key-up was missed, so the key comes down again.
        XCTAssertEqual(press(Self.down("c")), .waitForHold(chrome))
        XCTAssertNotEqual(state.heldAppPress, first)
        _ = press(Self.up("c"))
        XCTAssertNil(state.heldAppPress)
    }

    func testHeldKeyKnowsWhetherItOpenedTheApp() {
        _ = press(Self.hyperDown)
        _ = press(Self.down("c"))
        XCTAssertTrue(state.heldAppKeyOpenedApp)
        _ = press(Self.up("c"))
        frontmost = chrome
        _ = press(Self.down("c"))
        XCTAssertFalse(state.heldAppKeyOpenedApp)
    }

    func testWindowCycleSurvivesFrontToBackReordering() {
        var cycle = StableWindowCycle<Int>()
        XCTAssertEqual(cycle.next(available: [1, 2, 3], current: 1, equals: ==), 2)
        XCTAssertEqual(cycle.next(available: [2, 1, 3], current: 2, equals: ==), 3)
        XCTAssertEqual(cycle.next(available: [3, 2, 1], current: 3, equals: ==), 1)
    }

    func testWindowCycleHandlesClosedAndNewWindows() {
        var cycle = StableWindowCycle<Int>()
        _ = cycle.next(available: [1, 2, 3], current: 1, equals: ==)
        XCTAssertEqual(cycle.next(available: [3, 1, 4], current: 1, equals: ==), 3)
        XCTAssertEqual(cycle.next(available: [3, 1, 4], current: 3, equals: ==), 4)
        XCTAssertNil(cycle.next(available: [4], current: 4, equals: ==))
    }

    func testReleasingHyperFirstStillHidesOnTheKeysRelease() {
        frontmost = chrome
        _ = press(Self.hyperDown)
        _ = press(Self.down("c"))
        XCTAssertEqual(press(Self.hyperUp), .swallow)
        XCTAssertEqual(press(Self.up("c")), .openApp(chrome))
    }

    func testAnotherKeyWhileHeldCancelsTheHold() {
        frontmost = chrome
        _ = press(Self.hyperDown)
        _ = press(Self.down("c"))
        XCTAssertEqual(press(Self.down("s")), .openApp(slack))
        // The hold is now the new key's.
        XCTAssertEqual(state.nextWindowElapsed(), slack)
        XCTAssertEqual(press(Self.up("c")), .swallow)
        XCTAssertEqual(state.nextWindowElapsed(), slack)
    }

    func testAKeyWithoutAnAppWhileHeldCancelsTheHold() {
        frontmost = chrome
        _ = press(Self.hyperDown)
        _ = press(Self.down("c"))
        XCTAssertEqual(press(Self.down("x")), .addHyperModifiers)
        XCTAssertFalse(state.isWaitingForHold)
        XCTAssertNil(state.nextWindowElapsed())
        XCTAssertEqual(press(Self.up("c")), .swallow)
    }

    func testAppNotInFrontOpensRightAway() {
        frontmost = slack
        _ = press(Self.hyperDown)
        XCTAssertEqual(press(Self.down("c")), .openApp(chrome))
    }

    func testHoldingAfterOpeningSwitchesWindowsAndReleaseDoesNothing() {
        frontmost = slack
        _ = press(Self.hyperDown)
        XCTAssertEqual(press(Self.down("c")), .openApp(chrome))
        XCTAssertEqual(press(Self.repeated("c")), .swallow)
        XCTAssertEqual(state.nextWindowElapsed(), chrome)
        XCTAssertEqual(press(Self.up("c")), .swallow)
        XCTAssertFalse(state.isWaitingForHold)
    }

    func testMissedReleaseOfTheAppKeyEndsTheHoldWithoutHiding() {
        frontmost = chrome
        _ = press(Self.hyperDown)
        _ = press(Self.down("c"))
        _ = press(Self.hyperUp)
        state.releaseHeldAppKey()
        XCTAssertFalse(state.isWaitingForHold)
        XCTAssertNil(state.nextWindowElapsed())
        // A key-up that turns up late after all neither hides the app nor is held back.
        XCTAssertEqual(press(Self.up("c")), .passThrough)
        XCTAssertEqual(press(Self.down("c")), .passThrough)
    }

    func testResetEndsTheHold() {
        frontmost = chrome
        _ = press(Self.hyperDown)
        _ = press(Self.down("c"))
        state.reset()
        XCTAssertNil(state.nextWindowElapsed())
        XCTAssertEqual(press(Self.up("c")), .passThrough)
    }

    func testCommaOpensSettings() {
        _ = press(Self.hyperDown)
        XCTAssertEqual(press(Self.down(",")), .openSettings)
        XCTAssertEqual(press(Self.up(",")), .swallow)
    }

    // MARK: - Unassigned keys and normal typing

    func testUnassignedKeyGetsHyperModifiers() {
        _ = press(Self.hyperDown)
        XCTAssertEqual(press(Self.down("j")), .addHyperModifiers)
        XCTAssertEqual(press(Self.up("j")), .addHyperModifiers)
    }

    func testKeyWithoutCharacterGetsHyperModifiers() {
        _ = press(Self.hyperDown)
        XCTAssertEqual(press(HyperKeyEvent(isDown: true, character: nil)), .addHyperModifiers)
    }

    func testTypingWithoutHyperPassesThrough() {
        XCTAssertEqual(press(Self.down("c")), .passThrough)
        XCTAssertEqual(press(Self.up("c")), .passThrough)
        XCTAssertEqual(press(Self.down(",")), .passThrough)
    }

    func testKeysPassThroughAgainAfterHyperIsReleased() {
        _ = press(Self.hyperDown)
        _ = press(Self.hyperUp)
        XCTAssertEqual(press(Self.down("c")), .passThrough)
    }

    // MARK: - Keys still held after Hyper is released

    func testShortcutKeyHeldAfterHyperIsNotTyped() {
        _ = press(Self.hyperDown)
        XCTAssertEqual(press(Self.down("c")), .openApp(chrome))
        _ = press(Self.hyperUp)
        XCTAssertEqual(press(Self.repeated("c")), .swallow)
        XCTAssertEqual(press(Self.up("c")), .swallow)
        XCTAssertEqual(press(Self.down("c")), .passThrough)
        XCTAssertEqual(press(Self.up("c")), .passThrough)
    }

    func testUnassignedKeyHeldAfterHyperKeepsItsModifiers() {
        _ = press(Self.hyperDown)
        XCTAssertEqual(press(Self.down("j")), .addHyperModifiers)
        _ = press(Self.hyperUp)
        XCTAssertEqual(press(Self.repeated("j")), .addHyperModifiers)
        XCTAssertEqual(press(Self.up("j")), .addHyperModifiers)
        XCTAssertEqual(press(Self.down("j")), .passThrough)
    }

    func testOtherKeysTypeWhileAShortcutKeyIsStillHeld() {
        _ = press(Self.hyperDown)
        _ = press(Self.down("c"))
        _ = press(Self.hyperUp)
        XCTAssertEqual(press(Self.down("j")), .passThrough)
    }

    func testHeldKeyPressedAgainAfterAMissedKeyUpIsTyped() {
        _ = press(Self.hyperDown)
        _ = press(Self.down("c"))
        _ = press(Self.hyperUp)
        XCTAssertEqual(press(Self.down("c")), .passThrough)
    }

    func testOnlyPassingActionsReachOtherApps() {
        XCTAssertTrue(HyperKeyAction.passThrough.passesEvent)
        XCTAssertTrue(HyperKeyAction.addHyperModifiers.passesEvent)
        XCTAssertFalse(HyperKeyAction.swallow.passesEvent)
        XCTAssertFalse(HyperKeyAction.toggleCapsLock.passesEvent)
        XCTAssertFalse(HyperKeyAction.openSettings.passesEvent)
        XCTAssertFalse(HyperKeyAction.openApp(chrome).passesEvent)
    }
}
