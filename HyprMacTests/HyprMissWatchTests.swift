import XCTest
@testable import HyprMac

final class HyprMissWatchTests: XCTestCase {
    private var watch = HyprMissWatch()

    override func setUp() {
        super.setUp()
        watch = HyprMissWatch()
    }

    func testHyprDownAfterThePressIsNoMiss() {
        _ = watch.hyprDown(at: 10.02)
        XCTAssertNil(watch.check(pressAt: 10, now: 10.15))
    }

    func testHyprDownJustBeforeThePressIsNoMiss() {
        // the F18 can reach the tap before the keyboard reader's callback
        _ = watch.hyprDown(at: 9.97)
        XCTAssertNil(watch.check(pressAt: 10, now: 10.15))
    }

    func testOlderHyprDownIsAMiss() {
        _ = watch.hyprDown(at: 9)
        let miss = watch.check(pressAt: 10, now: 10.15)
        XCTAssertEqual(miss, HyprMissWatch.Miss(pressAt: 10, startsEpisode: true, log: true,
                                                unlogged: 0, episodeMisses: 1))
    }

    func testNoHyprDownEverIsAMiss() {
        XCTAssertNotNil(watch.check(pressAt: 10, now: 10.15))
    }

    func testLogIsRateLimitedAndCountsTheRest() {
        let first = watch.check(pressAt: 10, now: 10.15)
        let second = watch.check(pressAt: 11, now: 11.15)
        let third = watch.check(pressAt: 12, now: 12.15)
        XCTAssertEqual(first?.log, true)
        XCTAssertEqual(second?.log, false)
        XCTAssertEqual(second?.unlogged, 1)
        XCTAssertEqual(third?.unlogged, 2)
        XCTAssertEqual(third?.episodeMisses, 3)
        // past the interval the next line carries the two skipped
        let later = watch.check(pressAt: 20.5, now: 20.65)
        XCTAssertEqual(later?.log, true)
        XCTAssertEqual(later?.unlogged, 2)
        XCTAssertEqual(watch.check(pressAt: 21, now: 21.15)?.unlogged, 1)
    }

    func testRecoveryEndsTheRunAndReportsIt() {
        _ = watch.check(pressAt: 10, now: 10.15)
        _ = watch.check(pressAt: 11, now: 11.15)
        let back = watch.hyprDown(at: 13.5)
        XCTAssertEqual(back, HyprMissWatch.Recovery(misses: 2, duration: 3.5))
        XCTAssertNil(watch.hyprDown(at: 14), "no run to end")
        XCTAssertEqual(watch.check(pressAt: 15, now: 15.15)?.startsEpisode, true)
    }

    func testNoticeOncePerRun() {
        _ = watch.check(pressAt: 10, now: 10.15)
        XCTAssertTrue(watch.claimNotice())
        XCTAssertFalse(watch.claimNotice())
        _ = watch.hyprDown(at: 12)
        _ = watch.check(pressAt: 13, now: 13.15)
        XCTAssertTrue(watch.claimNotice())
    }

    func testResetForgetsEverything() {
        _ = watch.check(pressAt: 10, now: 10.15)
        _ = watch.claimNotice()
        watch.reset()
        XCTAssertTrue(watch.claimNotice())
        XCTAssertEqual(watch.check(pressAt: 11, now: 11.15)?.log, true)
    }
}

final class HyprRemapStateTests: XCTestCase {
    private let ours: [String: Any] = ["HIDKeyboardModifierMappingSrc": KeyMappingMerge.capsLock,
                                       "HIDKeyboardModifierMappingDst": KeyMappingMerge.f18]

    func testReadsTheSystemList() {
        XCTAssertEqual(HyprRemapState.read([ours]), .present)
        XCTAssertEqual(HyprRemapState.read([] as [Any]), .missing)
        XCTAssertEqual(HyprRemapState.read(nil), .missing)
        XCTAssertEqual(HyprRemapState.read("junk"), .unreadable)
    }

    func testKeyboardsWithoutTheRemap() {
        let boards = [
            HIDKeyboardMapping(id: 1, name: "Built-in", hasList: true, list: [KeyMappingMerge.ours]),
            HIDKeyboardMapping(id: 2, name: "BT", hasList: false),
            HIDKeyboardMapping(id: 3, name: "Other", hasList: true, list: []),
            // a list HyprMac can't read says nothing either way
            HIDKeyboardMapping(id: 4, name: "Odd", hasList: true, list: nil),
        ]
        XCTAssertEqual(HyprRemapState.keyboardsWithout(boards), ["BT", "Other"])
    }
}

final class HyprMissReportTests: XCTestCase {
    private func report(secure: SecureInputState = SecureInputState(enabled: false, pid: nil, appName: nil),
                        tap: Bool? = true, remap: HyprRemapState = .present,
                        keyboards: [String] = [], unlogged: Int = 0) -> HyprMissReport {
        HyprMissReport(
            miss: HyprMissWatch.Miss(pressAt: 1, startsEpisode: true, log: true, unlogged: unlogged, episodeMisses: 2),
            secureInput: secure, tapEnabled: tap, lastKeyEventAgo: 0.8,
            hidButtonDown: false, sessionButtonDown: true, hyprMacButtonDown: false, menuTracking: false,
            lastSyntheticClickAgo: 0.42, lastSyntheticClickTarget: "wid=8905 pid=28035",
            remap: remap, keyboardsWithoutRemap: keyboards,
            otherKeyTaps: [KeyTapInfo(pid: 77, name: "Tool", atHID: true, enabled: true),
                           KeyTapInfo(pid: 78, name: nil, atHID: false, enabled: false)],
            frontmost: "Teams(28035)")
    }

    func testLineNamesEveryCandidate() {
        let line = report().line
        XCTAssertTrue(line.hasPrefix("hypr miss: Caps Lock went down with no hypr ↓ within 150 ms (miss 2 of this run)"), line)
        for part in ["secureInput=off", "tap=enabled", "tapLastKey=0.80s ago",
                     "mouse hid=up session=down hyprmac=up menuTracking=false",
                     "lastSyntheticClick=0.42s ago wid=8905 pid=28035", "remap=present",
                     "keyTaps=[Tool(77) hid; ?(78) session off]", "front=Teams(28035)"] {
            XCTAssertTrue(line.contains(part), "missing \(part) in \(line)")
        }
        XCTAssertFalse(line.contains("keyboardsWithoutRemap"))
    }

    func testLineShowsTheSecureInputHolderAndProblems() {
        var r = report(secure: SecureInputState(enabled: true, pid: 28035, appName: "Microsoft Teams"),
                       tap: false, remap: .missing, keyboards: ["BT"], unlogged: 3)
        r.lastSyntheticClickAgo = nil
        r.lastSyntheticClickTarget = nil
        let line = r.line
        XCTAssertTrue(line.contains("lastSyntheticClick=never "), line)
        XCTAssertTrue(line.contains("secureInput=on holder=Microsoft Teams(28035)"), line)
        XCTAssertTrue(line.contains("tap=DISABLED"), line)
        XCTAssertTrue(line.contains("remap=missing"), line)
        XCTAssertTrue(line.contains("keyboardsWithoutRemap=[BT]"), line)
        XCTAssertTrue(line.contains("(miss 2 of this run; 3 earlier miss(es) not logged)"), line)
    }

    func testHolderComesFromThisUsersConsoleEntry() {
        let users: [[String: Any]] = [
            ["kCGSSessionUserIDKey": NSNumber(value: 502), "kCGSSessionSecureInputPID": NSNumber(value: 77)],
            ["kCGSSessionUserIDKey": NSNumber(value: 501), "kCGSSessionSecureInputPID": NSNumber(value: 81712)],
        ]
        XCTAssertEqual(SecureInputState.holderPID(consoleUsers: users, uid: 501), 81712)
        XCTAssertNil(SecureInputState.holderPID(consoleUsers: users, uid: 503))
        XCTAssertNil(SecureInputState.holderPID(consoleUsers: [["kCGSSessionUserIDKey": NSNumber(value: 501)]], uid: 501))
    }

    func testNoticeText() {
        XCTAssertEqual(SecureInputNoticeController.message(holder: "Microsoft Teams"),
                       "Keyboard shortcuts are paused while Microsoft Teams has secure input on")
        XCTAssertEqual(SecureInputState(enabled: true, pid: 5, appName: nil).holderDescription, "pid 5")
        XCTAssertEqual(SecureInputState(enabled: true, pid: nil, appName: nil).holderDescription, "another app")
    }
}
