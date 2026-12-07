import XCTest
import Carbon
import IOKit
@testable import HyprMac

final class PhysicalKeyHoldStateTests: XCTestCase {
    func testOneKeyboardDownThenUpReleases() {
        var hold = PhysicalKeyHoldState()
        XCTAssertFalse(hold.keyChanged(device: 1, isDown: true))
        XCTAssertTrue(hold.isHeld)
        XCTAssertTrue(hold.keyChanged(device: 1, isDown: false))
        XCTAssertFalse(hold.isHeld)
    }

    func testHeldOnTwoKeyboardsStaysHeldUntilBothAreUp() {
        var hold = PhysicalKeyHoldState()
        hold.keyChanged(device: 1, isDown: true)
        hold.keyChanged(device: 2, isDown: true)
        XCTAssertFalse(hold.keyChanged(device: 1, isDown: false))
        XCTAssertTrue(hold.isHeld)
        XCTAssertTrue(hold.keyChanged(device: 2, isDown: false))
        XCTAssertFalse(hold.isHeld)
    }

    func testRemovingTheHoldingKeyboardReleases() {
        var hold = PhysicalKeyHoldState()
        hold.keyChanged(device: 7, isDown: true)
        XCTAssertTrue(hold.deviceRemoved(7))
        XCTAssertFalse(hold.isHeld)
    }

    func testRemovingAnotherKeyboardKeepsTheHold() {
        var hold = PhysicalKeyHoldState()
        hold.keyChanged(device: 1, isDown: true)
        hold.keyChanged(device: 2, isDown: true)
        XCTAssertFalse(hold.deviceRemoved(2))
        XCTAssertFalse(hold.deviceRemoved(3))
        XCTAssertEqual(hold.holders, [1])
    }

    func testUpWithoutDownIsNotARelease() {
        var hold = PhysicalKeyHoldState()
        XCTAssertFalse(hold.keyChanged(device: 1, isDown: false))
        XCTAssertFalse(hold.deviceRemoved(1))
    }

    func testRepeatedDownFromOneKeyboardNeedsOneUp() {
        var hold = PhysicalKeyHoldState()
        hold.keyChanged(device: 1, isDown: true)
        hold.keyChanged(device: 1, isDown: true)
        XCTAssertTrue(hold.keyChanged(device: 1, isDown: false))
    }

    func testResetForgetsEveryHolder() {
        var hold = PhysicalKeyHoldState()
        hold.keyChanged(device: 1, isDown: true)
        hold.keyChanged(device: 2, isDown: true)
        hold.reset()
        XCTAssertFalse(hold.isHeld)
        XCTAssertFalse(hold.keyChanged(device: 1, isDown: false))
    }
}

/// Stands in for the IOHIDManager reader.
private final class FakePhysicalCapsLock: PhysicalCapsLockReading {
    var isActive = false
    var isCapsLockDown = false
    var onRelease: (() -> Void)?
    var onPress: (() -> Void)?
    var startResult = kIOReturnSuccess
    var startCount = 0
    var stopCount = 0
    var resetCount = 0

    func start(on runLoop: CFRunLoop) -> IOReturn {
        startCount += 1
        if startResult == kIOReturnSuccess { isActive = true }
        return startResult
    }

    func stop() {
        stopCount += 1
        isActive = false
        isCapsLockDown = false
    }

    func reset() {
        resetCount += 1
        isCapsLockDown = false
    }

    /// Caps Lock goes down on the keyboard.
    func press() {
        isCapsLockDown = true
        onPress?()
    }

    /// The last held Caps Lock comes up.
    func release() {
        isCapsLockDown = false
        onRelease?()
    }
}

final class HotkeyManagerPhysicalCapsLockTests: XCTestCase {
    private var physical: FakePhysicalCapsLock!
    private var granted = true
    private var manager: HotkeyManager!
    private let chordKey = UInt16(kVK_ANSI_H)
    // the double tap's clock and its Caps Lock toggle, both faked
    private var clock: TimeInterval = 100
    private var toggles = 0

    override func setUp() {
        super.setUp()
        physical = FakePhysicalCapsLock()
        granted = true
        clock = 100
        toggles = 0
        manager = HotkeyManager(physicalKeys: physical, hasKeyboardAccess: { [unowned self] in self.granted },
                                now: { [unowned self] in self.clock },
                                toggleCapsLock: { [unowned self] in self.toggles += 1 })
        manager.updateKeybinds([Keybind(keyCode: chordKey, modifiers: .hypr, action: .toggleFloating)])
        manager.updateHyprKey(.capsLock)
    }

    override func tearDown() {
        manager = nil
        physical = nil
        super.tearDown()
    }

    // MARK: helpers

    private func key(_ code: UInt16, down: Bool) -> CGEvent {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: down)!
        event.flags = []
        return event
    }

    private func hypr(_ hyprKey: HyprKey = .capsLock, down: Bool) {
        XCTAssertNil(manager.handleEvent(down ? .keyDown : .keyUp, key(hyprKey.keyCode, down: down)),
                     "the Hypr key is always swallowed")
    }

    /// true when the chord key was taken as Hypr+H
    private func chordFires() -> Bool {
        manager.handleEvent(.keyDown, key(chordKey, down: true)) == nil
    }

    private func startMonitor() {
        manager.refreshPhysicalKeyMonitor(runLoop: CFRunLoopGetCurrent())
        XCTAssertTrue(physical.isActive)
    }

    // MARK: the #81 path

    func testF18ReleaseIsIgnoredWhileCapsLockIsPhysicallyHeld() {
        startMonitor()
        physical.isCapsLockDown = true
        hypr(down: true)
        XCTAssertTrue(chordFires())
        // control comes up and macOS sends the F18 release early
        hypr(down: false)
        XCTAssertTrue(chordFires(), "Hypr should still be held")
    }

    func testPhysicalReleaseEndsHyprAfterAnIgnoredRelease() {
        startMonitor()
        physical.isCapsLockDown = true
        hypr(down: true)
        hypr(down: false)
        physical.release()
        XCTAssertFalse(chordFires(), "Hypr should end on the physical release")
    }

    func testNormalPressEndsOnThePhysicalReleaseFirst() {
        startMonitor()
        physical.isCapsLockDown = true
        hypr(down: true)
        // the physical up lands a few ms before the F18 release
        physical.release()
        XCTAssertFalse(chordFires())
        hypr(down: false)
        XCTAssertFalse(chordFires())
    }

    func testHyprKeyUpCallbackFiresOnceForAnIgnoredThenPhysicalRelease() {
        startMonitor()
        var ups = 0
        manager.onHyprKeyUp = { ups += 1 }
        physical.isCapsLockDown = true
        hypr(down: true)
        hypr(down: false)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(ups, 0)
        physical.release()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(ups, 1)
    }

    // MARK: fallback

    func testWithoutTheMonitorF18ReleaseEndsHyprAsBefore() {
        granted = false
        manager.refreshPhysicalKeyMonitor(runLoop: CFRunLoopGetCurrent())
        XCTAssertFalse(physical.isActive)
        XCTAssertEqual(physical.startCount, 0, "no keyboard is opened without access")
        // even a stale held answer is not trusted while the monitor is off
        physical.isCapsLockDown = true
        hypr(down: true)
        hypr(down: false)
        XCTAssertFalse(chordFires())
    }

    func testNonCapsLockHyprKeyIgnoresPhysicalState() {
        // right command: a native modifier, so the tap sees flagsChanged
        // and the chord carries the command flag
        manager.updateHyprKey(.rightCommand)
        physical.isActive = true
        physical.isCapsLockDown = true
        let command = UInt16(kVK_RightCommand)
        func setCommand(down: Bool) {
            let event = key(command, down: down)
            event.flags = down ? .maskCommand : []
            XCTAssertNil(manager.handleEvent(.flagsChanged, event))
        }
        func chordWithCommand() -> Bool {
            let event = key(chordKey, down: true)
            event.flags = .maskCommand
            return manager.handleEvent(.keyDown, event) == nil
        }
        setCommand(down: true)
        XCTAssertTrue(chordWithCommand())
        setCommand(down: false)
        XCTAssertFalse(chordFires(), "the held Caps Lock answer must not keep Command held")

        // a physical Caps Lock release does nothing to a Command press
        setCommand(down: true)
        physical.release()
        XCTAssertTrue(chordWithCommand())
    }

    // MARK: plain Hypr keys (#95)

    /// Hypr down, two chords, Hypr up, with a key the tap sees as plain
    /// keyDown and keyUp. Nothing holds the real key during a test, so the
    /// system reports it up, as it does once the tap swallows a real press.
    private func assertChordsWhileHeld(_ plain: HyprKey, file: StaticString = #filePath, line: UInt = #line) {
        manager.updateHyprKey(plain)
        var fired: [Action] = []
        manager.onAction = { fired.append($0) }

        hypr(plain, down: true)
        XCTAssertTrue(chordFires(), "\(plain.rawValue)+H must be swallowed as a chord", file: file, line: line)
        XCTAssertTrue(chordFires(), "\(plain.rawValue) is still held", file: file, line: line)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(fired, [.toggleFloating, .toggleFloating], file: file, line: line)

        hypr(plain, down: false)
        XCTAssertFalse(chordFires(), "the keyUp ends \(plain.rawValue) as Hypr", file: file, line: line)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(fired.count, 2, "a plain H runs nothing", file: file, line: line)
    }

    func testF13HyprKeyChordFiresAndKeyUpEndsIt() {
        assertChordsWhileHeld(.f13)
    }

    func testBackslashHyprKeyChordFiresAndKeyUpEndsIt() {
        assertChordsWhileHeld(.backslash)
    }

    func testEveryOtherPlainHyprKeyChordFires() {
        for plain in [HyprKey.f14, .f15, .f16, .f17, .f18, .f19, .f20, .tab, .grave] {
            assertChordsWhileHeld(plain)
        }
    }

    func testTapInterruptionResetEndsAPlainHyprKeyPress() {
        manager.updateHyprKey(.f13)
        hypr(.f13, down: true)
        // the keyUp was lost to sleep, a lock or a disabled tap
        manager.resetTrackingAfterTapInterruption()
        XCTAssertFalse(chordFires())
    }

    // MARK: safety

    func testTapInterruptionResetClearsHeldState() {
        startMonitor()
        physical.isCapsLockDown = true
        hypr(down: true)
        hypr(down: false)
        manager.resetTrackingAfterTapInterruption()
        XCTAssertEqual(physical.resetCount, 1)
        XCTAssertFalse(physical.isCapsLockDown)
        XCTAssertFalse(chordFires())
    }

    func testRevokedAccessStopsTheMonitorAndEndsAnIgnoredPress() {
        startMonitor()
        physical.isCapsLockDown = true
        hypr(down: true)
        hypr(down: false)
        granted = false
        manager.refreshPhysicalKeyMonitor(runLoop: CFRunLoopGetCurrent())
        XCTAssertFalse(physical.isActive)
        XCTAssertFalse(chordFires(), "no physical up is coming, so Hypr must not stay held")
    }

    // MARK: lifecycle

    func testMonitorRunsOnlyWhileCapsLockIsTheHyprKey() {
        startMonitor()
        XCTAssertEqual(physical.startCount, 1)
        // updateHyprKey refreshes on the tap's run loop, which tests don't have
        manager.updateHyprKey(.tab)
        XCTAssertFalse(physical.isActive)
        XCTAssertEqual(physical.stopCount, 1)

        manager.refreshPhysicalKeyMonitor(runLoop: CFRunLoopGetCurrent())
        XCTAssertFalse(physical.isActive, "Tab never opens the keyboards")

        manager.updateHyprKey(.capsLock)
        manager.refreshPhysicalKeyMonitor(runLoop: CFRunLoopGetCurrent())
        XCTAssertTrue(physical.isActive)
        XCTAssertEqual(physical.startCount, 2)
    }

    func testGrantAfterLaunchStartsTheMonitorOnTheNextRefresh() {
        granted = false
        manager.refreshPhysicalKeyMonitor(runLoop: CFRunLoopGetCurrent())
        XCTAssertFalse(physical.isActive)
        granted = true
        manager.refreshPhysicalKeyMonitor(runLoop: CFRunLoopGetCurrent())
        XCTAssertTrue(physical.isActive)
    }

    func testOpenFailureKeepsTheOldBehaviorAndRetries() {
        physical.startResult = IOReturn(bitPattern: 0xE000_02E2) // kIOReturnNotPermitted
        manager.refreshPhysicalKeyMonitor(runLoop: CFRunLoopGetCurrent())
        XCTAssertFalse(physical.isActive)
        physical.isCapsLockDown = true
        hypr(down: true)
        hypr(down: false)
        XCTAssertFalse(chordFires(), "a failed open must not hold Hypr")

        physical.startResult = kIOReturnSuccess
        manager.refreshPhysicalKeyMonitor(runLoop: CFRunLoopGetCurrent())
        XCTAssertTrue(physical.isActive)
        XCTAssertEqual(physical.startCount, 2)
    }

    // MARK: paused (#94)

    /// the event came back out of the tap instead of being swallowed
    private func passes(_ type: CGEventType, _ code: UInt16, flags: CGEventFlags = []) -> Bool {
        let event = key(code, down: type != .keyUp)
        event.flags = flags
        return manager.handleEvent(type, event) != nil
    }

    private func bindPause() {
        manager.updateKeybinds([Keybind(keyCode: chordKey, modifiers: .hypr, action: .toggleTiling)])
    }

    func testPausedCapsLockHyprKeyIsNotHypr() {
        bindPause()
        manager.updateTilingEnabled(false)
        // the remap is gone, so F18 here is a real F18 key
        XCTAssertTrue(passes(.keyDown, HyprKey.capsLock.keyCode))
        XCTAssertFalse(chordFires(), "nothing may resume tiling behind a plain key")
        XCTAssertTrue(passes(.keyUp, HyprKey.capsLock.keyCode))
    }

    func testPausingMidPressDropsTheHeldHypr() {
        bindPause()
        hypr(down: true)
        // Caps+P paused tiling; the remap goes away and the F18 release never comes
        manager.updateTilingEnabled(false)
        XCTAssertFalse(chordFires(), "a stuck Hypr would turn a typed key into a resume")
    }

    func testPausedTypingHyprKeyTypesAgain() {
        bindPause()
        for typing in [HyprKey.backslash, .tab, .grave] {
            manager.updateHyprKey(typing)
            manager.updateTilingEnabled(true)
            XCTAssertFalse(passes(.keyDown, typing.keyCode), "\(typing.rawValue) is swallowed while tiling is on")
            XCTAssertFalse(passes(.keyUp, typing.keyCode))

            manager.updateTilingEnabled(false)
            XCTAssertTrue(passes(.keyDown, typing.keyCode), "\(typing.rawValue) types while paused")
            XCTAssertFalse(chordFires(), "\(typing.rawValue) is not Hypr while paused")
            XCTAssertTrue(passes(.keyUp, typing.keyCode))
        }
    }

    func testPausedModifierHyprKeyPassesThroughAndStillResumes() {
        bindPause()
        manager.updateHyprKey(.rightCommand)
        let command = UInt16(kVK_RightCommand)

        XCTAssertFalse(passes(.flagsChanged, command, flags: .maskCommand), "swallowed while tiling is on")
        XCTAssertFalse(passes(.flagsChanged, command))

        manager.updateTilingEnabled(false)
        XCTAssertTrue(passes(.flagsChanged, command, flags: .maskCommand), "paused: macOS gets the key back")
        XCTAssertFalse(passes(.keyDown, chordKey, flags: .maskCommand), "Hypr+P still resumes")
        XCTAssertTrue(passes(.flagsChanged, command))
        XCTAssertTrue(passes(.keyDown, chordKey), "released: a plain key again")
    }

    // MARK: double tap toggles Caps Lock

    /// one Hypr tap: down, held for `hold`, up, then `gap` before the next event
    private func tap(_ hyprKey: HyprKey = .capsLock, hold: TimeInterval = 0.05, gap: TimeInterval = 0.1) {
        hypr(hyprKey, down: true)
        clock += hold
        hypr(hyprKey, down: false)
        clock += gap
    }

    func testDoubleTapTogglesCapsLockOnlyWhenTheSettingIsOn() {
        tap(); tap()
        XCTAssertEqual(toggles, 0, "off by default")

        manager.updateDoubleTapCapsLock(true)
        tap(); tap()
        XCTAssertEqual(toggles, 1)
    }

    func testOneTapOrSlowTapsDoNotToggle() {
        manager.updateDoubleTapCapsLock(true)
        tap()
        XCTAssertEqual(toggles, 0)
        clock += 1
        tap(gap: 0.31)
        tap()
        XCTAssertEqual(toggles, 0, "the second tap came too late; it starts a new pair")
        tap()
        XCTAssertEqual(toggles, 1)
    }

    func testAHoldIsNotATap() {
        manager.updateDoubleTapCapsLock(true)
        tap(hold: 0.4); tap()
        XCTAssertEqual(toggles, 0)
        clock += 1
        tap(); tap(hold: 0.4)
        XCTAssertEqual(toggles, 0)
    }

    func testFastChordsDoNotToggle() {
        manager.updateDoubleTapCapsLock(true)
        // Hypr+H twice in a row
        for _ in 0..<2 {
            hypr(down: true)
            XCTAssertTrue(chordFires())
            clock += 0.05
            hypr(down: false)
            clock += 0.05
        }
        // a tap, then a chord
        tap()
        hypr(down: true)
        XCTAssertTrue(chordFires())
        hypr(down: false)
        XCTAssertEqual(toggles, 0)
    }

    func testAKeyBetweenTheTapsStartsOver() {
        manager.updateDoubleTapCapsLock(true)
        tap()
        XCTAssertFalse(chordFires(), "a plain H")
        tap()
        XCTAssertEqual(toggles, 0)
        tap()
        XCTAssertEqual(toggles, 1, "the tap after the key was the first of a new pair")
    }

    func testFourTapsToggleTwice() {
        manager.updateDoubleTapCapsLock(true)
        tap(); tap(); tap(); tap()
        XCTAssertEqual(toggles, 2)
    }

    func testAResetBetweenTheTapsStartsOver() {
        manager.updateDoubleTapCapsLock(true)
        tap()
        hypr(down: true)
        // a wake or a tap timeout drops the press; that is not a release
        manager.resetTrackingAfterTapInterruption()
        XCTAssertEqual(toggles, 0)
        tap()
        XCTAssertEqual(toggles, 0)
    }

    func testThePhysicalReleaseCountsOnce() {
        manager.updateDoubleTapCapsLock(true)
        startMonitor()
        for _ in 0..<2 {
            physical.isCapsLockDown = true
            hypr(down: true)
            clock += 0.05
            // the keyboard's own release lands first, then the F18 keyUp
            physical.release()
            hypr(down: false)
            clock += 0.05
        }
        XCTAssertEqual(toggles, 1)
    }

    func testDoubleTapWorksForAModifierHyprKey() {
        manager.updateDoubleTapCapsLock(true)
        manager.updateHyprKey(.rightCommand)
        let command = UInt16(kVK_RightCommand)
        for step in 0..<4 {
            let down = step.isMultiple(of: 2)
            let event = key(command, down: down)
            event.flags = down ? .maskCommand : []
            XCTAssertNil(manager.handleEvent(.flagsChanged, event))
            clock += 0.05
        }
        XCTAssertEqual(toggles, 1)
    }

    func testDoubleTapDoesNothingWhilePaused() {
        manager.updateDoubleTapCapsLock(true)
        // right command still runs Hypr shortcuts while paused, but not this
        manager.updateHyprKey(.rightCommand)
        manager.updateTilingEnabled(false)
        let command = UInt16(kVK_RightCommand)
        for step in 0..<4 {
            let down = step.isMultiple(of: 2)
            let event = key(command, down: down)
            event.flags = down ? .maskCommand : []
            _ = manager.handleEvent(.flagsChanged, event)
            clock += 0.05
        }
        XCTAssertEqual(toggles, 0)
    }

    func testResumingMakesTheHyprKeyHyprAgain() {
        manager.updateTilingEnabled(false)
        manager.updateTilingEnabled(true)
        hypr(down: true)
        XCTAssertTrue(chordFires())
        hypr(down: false)
    }
}

/// A physical press with no `hypr ↓` after it reaches `onHyprMiss`.
final class HotkeyManagerMissedPressTests: XCTestCase {
    private var physical: FakePhysicalCapsLock!
    private var manager: HotkeyManager!
    private var clock: TimeInterval = 100
    private var scheduled: [(delay: TimeInterval, work: () -> Void)] = []
    private var misses: [HyprMissWatch.Miss] = []

    override func setUp() {
        super.setUp()
        physical = FakePhysicalCapsLock()
        clock = 100
        scheduled = []
        misses = []
        manager = HotkeyManager(physicalKeys: physical, hasKeyboardAccess: { true },
                                now: { [unowned self] in self.clock },
                                toggleCapsLock: {},
                                scheduleMissCheck: { [unowned self] delay, work in
                                    self.scheduled.append((delay, work))
                                })
        manager.updateHyprKey(.capsLock)
        manager.onHyprMiss = { [unowned self] in self.misses.append($0) }
    }

    override func tearDown() {
        manager = nil
        physical = nil
        super.tearDown()
    }

    private func hypr(down: Bool) {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(HyprKey.capsLock.keyCode), keyDown: down)!
        event.flags = []
        _ = manager.handleEvent(down ? .keyDown : .keyUp, event)
    }

    /// time passes and the scheduled checks run
    private func runChecks(after seconds: TimeInterval = HyprMissWatch.grace) {
        clock += seconds
        let due = scheduled
        scheduled = []
        due.forEach { $0.work() }
    }

    func testPressFollowedByF18IsNoMiss() {
        physical.press()
        XCTAssertEqual(scheduled.map(\.delay), [HyprMissWatch.grace])
        clock += 0.01
        hypr(down: true)
        runChecks()
        XCTAssertTrue(misses.isEmpty)
    }

    func testF18BeforeTheKeyboardCallbackIsNoMiss() {
        // the tap can see the F18 first; Hypr is then already held
        hypr(down: true)
        physical.press()
        XCTAssertTrue(scheduled.isEmpty, "a key already held as Hypr can't miss")
    }

    func testPressWithNoF18IsAMiss() {
        physical.press()
        runChecks()
        XCTAssertEqual(misses.count, 1)
        XCTAssertTrue(misses[0].startsEpisode)
        XCTAssertTrue(misses[0].log)
    }

    func testPausedPressIsNotWatched() {
        manager.updateTilingEnabled(false)
        physical.press()
        XCTAssertTrue(scheduled.isEmpty, "paused, Caps Lock has no remap to wait for")
    }

    func testOtherHyprKeyIsNotWatched() {
        manager.updateHyprKey(.f18)
        manager.onHyprMiss = { [unowned self] in self.misses.append($0) }
        physical.press()
        XCTAssertTrue(scheduled.isEmpty)
    }

    func testPauseBeforeTheCheckDropsIt() {
        physical.press()
        manager.updateTilingEnabled(false)
        runChecks()
        XCTAssertTrue(misses.isEmpty)
    }

    func testSecureInputNoticeOncePerRun() {
        physical.press()
        runChecks()
        XCTAssertTrue(manager.claimSecureInputNotice())
        physical.press()
        runChecks(after: 0.5)
        XCTAssertEqual(misses.count, 2)
        XCTAssertFalse(misses[1].startsEpisode)
        XCTAssertFalse(manager.claimSecureInputNotice(), "one notice per run of misses")
        // Hypr works again: the next run gets its own notice
        hypr(down: true)
        hypr(down: false)
        clock += 5
        physical.isCapsLockDown = false
        physical.press()
        runChecks()
        XCTAssertTrue(misses[2].startsEpisode)
        XCTAssertTrue(manager.claimSecureInputNotice())
    }
}

/// Native modifier Hypr keys derive down/up from event flags so a missed
/// flagsChanged (Secure Input, USB reconnect, sleep) cannot invert state.
final class HotkeyManagerNativeModifierTests: XCTestCase {
    private var manager: HotkeyManager!
    private let leftOption = UInt16(kVK_Option)
    private let rightOption = UInt16(kVK_RightOption)
    private let oneKey = UInt16(kVK_ANSI_1)

    private var leftOptionFlags: CGEventFlags {
        CGEventFlags(rawValue: CGEventFlags.maskAlternate.rawValue | UInt64(NX_DEVICELALTKEYMASK))
    }

    private var rightOptionFlags: CGEventFlags {
        CGEventFlags(rawValue: CGEventFlags.maskAlternate.rawValue | UInt64(NX_DEVICERALTKEYMASK))
    }

    private var bothOptionFlags: CGEventFlags {
        CGEventFlags(rawValue: CGEventFlags.maskAlternate.rawValue
            | UInt64(NX_DEVICELALTKEYMASK)
            | UInt64(NX_DEVICERALTKEYMASK))
    }

    override func setUp() {
        super.setUp()
        manager = HotkeyManager(physicalKeys: FakePhysicalCapsLock(), hasKeyboardAccess: { false })
        manager.updateKeybinds([
            Keybind(keyCode: oneKey, modifiers: .hypr, action: .switchWorkspace(1)),
            Keybind(keyCode: oneKey, modifiers: [.hypr, .option], action: .switchWorkspace(2))
        ])
        manager.updateHyprKey(.leftOption)
    }

    override func tearDown() {
        manager = nil
        super.tearDown()
    }

    private func send(_ type: CGEventType, _ keyCode: UInt16, flags: CGEventFlags) -> CGEvent? {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(keyCode), keyDown: type != .keyUp)!
        event.flags = flags
        return manager.handleEvent(type, event)
    }

    func testStaleKeyDownClearDoesNotInvertNextLeftOptionPress() {
        // Left Option pressed, then its release is lost (Secure Input / USB glitch).
        XCTAssertNil(send(.flagsChanged, leftOption, flags: leftOptionFlags))
        // A plain keyDown clears stale hyprKeyDown and must also clear leftOption from tracked modifiers.
        XCTAssertNotNil(send(.keyDown, oneKey, flags: []), "plain 1 passes through")

        // Pressing Left Option again must engage Hypr, not toggle it off.
        XCTAssertNil(send(.flagsChanged, leftOption, flags: leftOptionFlags))
        XCTAssertNil(send(.keyDown, oneKey, flags: leftOptionFlags), "Left Option+1 must still match Hypr+1")

        // Releasing Left Option ends Hypr cleanly.
        XCTAssertNil(send(.flagsChanged, leftOption, flags: []))
        XCTAssertNotNil(send(.keyDown, oneKey, flags: []), "plain 1 passes through after release")
    }

    func testDroppedReleaseFollowedImmediatelyByPressDoesNotInvert() {
        XCTAssertNil(send(.flagsChanged, leftOption, flags: leftOptionFlags))
        // Release missed; user immediately presses Left Option again without typing another key.
        XCTAssertNil(send(.flagsChanged, leftOption, flags: leftOptionFlags))
        XCTAssertNil(send(.keyDown, oneKey, flags: leftOptionFlags), "Hypr must stay down on a second press")

        XCTAssertNil(send(.flagsChanged, leftOption, flags: []))
        XCTAssertNotNil(send(.keyDown, oneKey, flags: []))
    }

    func testDroppedPressFollowedByReleaseDoesNotEngageHypr() {
        // Left Option went down during Secure Input; only its release reaches the tap.
        XCTAssertNil(send(.flagsChanged, leftOption, flags: []))
        XCTAssertNotNil(send(.keyDown, oneKey, flags: []), "an orphan release must not set hyprKeyDown")

        // Next real press works normally.
        XCTAssertNil(send(.flagsChanged, leftOption, flags: leftOptionFlags))
        XCTAssertNil(send(.keyDown, oneKey, flags: leftOptionFlags))
    }

    func testBothOptionKeysDistinguishLeftHyprFromRightOption() {
        var fired: [Action] = []
        manager.onAction = { fired.append($0) }

        // Left Option alone: Option flag is stripped so Hypr+1 fires.
        XCTAssertNil(send(.flagsChanged, leftOption, flags: leftOptionFlags))
        XCTAssertNil(send(.keyDown, oneKey, flags: leftOptionFlags))

        // Add Right Option: Option flag stays so Hypr+Option+1 fires.
        XCTAssertNotNil(send(.flagsChanged, rightOption, flags: bothOptionFlags))
        XCTAssertNil(send(.keyDown, oneKey, flags: bothOptionFlags))

        // Release Left Option while Right Option stays held: Hypr ends, Right Option+1 passes through.
        XCTAssertNil(send(.flagsChanged, leftOption, flags: rightOptionFlags))
        XCTAssertNotNil(send(.keyDown, oneKey, flags: rightOptionFlags), "Right Option+1 belongs to macOS")

        XCTAssertNotNil(send(.flagsChanged, rightOption, flags: []))

        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(fired, [.switchWorkspace(1), .switchWorkspace(2)])
    }

    func testDroppedSiblingReleaseDoesNotPoisonLeftOptionChords() {
        var fired: [Action] = []
        manager.onAction = { fired.append($0) }

        // Right Option pressed, then its release is lost.
        XCTAssertNotNil(send(.flagsChanged, rightOption, flags: rightOptionFlags))

        // Left Option pressed alone: device bits show Right Option is up, so Hypr+1 (not Hypr+Option+1) fires.
        XCTAssertNil(send(.flagsChanged, leftOption, flags: leftOptionFlags))
        XCTAssertNil(send(.keyDown, oneKey, flags: leftOptionFlags))

        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(fired, [.switchWorkspace(1)])
    }

    func testSiblingFlagsChangedClearsStaleHyprKeyDown() {
        // Left Option pressed, then its release is lost.
        XCTAssertNil(send(.flagsChanged, leftOption, flags: leftOptionFlags))
        // Right Option pressed alone: device bits show Left Option is up, so stale Hypr clears immediately.
        XCTAssertNotNil(send(.flagsChanged, rightOption, flags: rightOptionFlags))
        XCTAssertNotNil(send(.keyDown, oneKey, flags: rightOptionFlags), "Right Option+1 passes through, not Hypr+Option+1")
    }

    func testSyntheticFlagsWithoutDeviceBitsSurviveDroppedRelease() {
        // Virtual/remapped events may carry only the generic .maskAlternate flag.
        XCTAssertNil(send(.flagsChanged, leftOption, flags: .maskAlternate))
        // Dropped release, followed immediately by another press with generic flag only.
        XCTAssertNil(send(.flagsChanged, leftOption, flags: .maskAlternate))
        XCTAssertNil(send(.keyDown, oneKey, flags: .maskAlternate), "must stay down when generic flag is set")

        XCTAssertNil(send(.flagsChanged, leftOption, flags: []))
        XCTAssertNotNil(send(.keyDown, oneKey, flags: []))
    }
}
