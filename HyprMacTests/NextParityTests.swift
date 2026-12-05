import XCTest
import Cocoa
@testable import HyprMac

// NextParityTests pin what automatic passes do on layouts that fit, as
// 67cf0c6 (next) did them: the frames written, how many batches and setter
// calls, the tree's ratios and pins, and the floors kept. The layout fit
// work may change a pass only where windows truly can't fit, so every
// expectation here comes from running this same file on next.
//
// only APIs present on next and on the fit branch, so the file runs on both.
// synthetic screens and a fake app, so it runs headless.

final class NextParityTests: XCTestCase {

    // MARK: - admission

    func testAdmissionOfTwoThreeAndFourWindowsLandscape() {
        let rig = ParityRig(screens: [ParityScreen(x: 0, width: 1920, height: 1080)])
        assertAdmissions(rig, expected: [
            "setters=6 batches=[1:948x1064,2:948x1064] frames=[1:8,-1072,948x1064 2:964,-1072,948x1064] tree=(0.5000 Ha 1 2) last=1920x1080 floors=[]",
            "setters=9 batches=[1:948x1064,2:948x528,3:948x528] frames=[1:8,-1072,948x1064 2:964,-1072,948x528 3:964,-536,948x528] tree=(0.5000 Ha 1 (0.5000 Va 2 3)) last=1920x1080 floors=[]",
            "setters=12 batches=[1:948x528,2:948x528,3:948x528,4:948x528] frames=[1:8,-1072,948x528 2:964,-1072,948x528 3:964,-536,948x528 4:8,-536,948x528] tree=(0.5000 Ha (0.5000 Va 1 4) (0.5000 Va 2 3)) last=1920x1080 floors=[]"
        ])
    }

    func testAdmissionOfTwoThreeAndFourWindowsPortrait() {
        let rig = ParityRig(screens: [ParityScreen(x: 0, width: 1080, height: 1920)])
        assertAdmissions(rig, expected: [
            "setters=6 batches=[1:1064x948,2:1064x948] frames=[1:8,-1912,1064x948 2:8,-956,1064x948] tree=(0.5000 Va 1 2) last=1080x1920 floors=[]",
            "setters=9 batches=[1:1064x948,2:528x948,3:528x948] frames=[1:8,-1912,1064x948 2:8,-956,528x948 3:544,-956,528x948] tree=(0.5000 Va 1 (0.5000 Ha 2 3)) last=1080x1920 floors=[]",
            "setters=12 batches=[1:528x948,2:528x948,3:528x948,4:528x948] frames=[1:8,-1912,528x948 2:8,-956,528x948 3:544,-956,528x948 4:544,-1912,528x948] tree=(0.5000 Va (0.5000 Ha 1 4) (0.5000 Ha 2 3)) last=1080x1920 floors=[]"
        ])
    }

    /// a known floor that fits: next pre-shapes the split before writing
    func testAdmissionBesideAFittingObservedFloor() {
        let rig = ParityRig(screens: [ParityScreen(x: 0, width: 1920, height: 1080)])
        let a = rig.window(11), b = rig.window(12)
        rig.observe(a, CGSize(width: 1100, height: 0))
        rig.engine.tileWindows([a], onWorkspace: 1, screen: rig.screen)
        rig.app.reset()
        rig.engine.tileWindows([a, b], onWorkspace: 1, screen: rig.screen)
        XCTAssertEqual(rig.fingerprint(), "setters=6 batches=[11:1100x1064,12:796x1064] frames=[11:8,-1072,1100x1064 12:1116,-1072,796x1064] tree=(0.5798 Ha 11 12) last=1920x1080 floors=[11:1100x0/observed]")
    }

    // MARK: - removal, switch, retile, config

    func testCloseRetile() {
        let rig = ParityRig(screens: [ParityScreen(x: 0, width: 1920, height: 1080)])
        let windows = [rig.window(21), rig.window(22), rig.window(23)]
        rig.observe(windows[0], CGSize(width: 1000, height: 0))
        rig.engine.tileWindows(windows, onWorkspace: 1, screen: rig.screen)
        rig.app.reset()
        rig.engine.removeWindowID(23)
        rig.app.frames.removeValue(forKey: 23)
        rig.engine.tileWindows(Array(windows.prefix(2)), onWorkspace: 1, screen: rig.screen)
        XCTAssertEqual(rig.fingerprint(), "setters=6 batches=[21:1000x1064,22:896x1064] frames=[21:8,-1072,1000x1064 22:1016,-1072,896x1064] tree=(0.5273 Ha 21 22) last=1920x1080 floors=[21:1000x0/observed]")
    }

    func testExplicitRemovalRetile() {
        let rig = ParityRig(screens: [ParityScreen(x: 0, width: 1920, height: 1080)])
        let windows = [rig.window(24), rig.window(25), rig.window(26)]
        rig.observe(windows[1], CGSize(width: 0, height: 700))
        rig.engine.tileWindows(windows, onWorkspace: 1, screen: rig.screen)
        rig.app.reset()
        rig.engine.removeWindow(windows[0], fromWorkspace: 1)
        XCTAssertEqual(rig.fingerprint(), "setters=0 batches=[] frames=[24:8,-1072,948x1064 25:964,-1072,948x700 26:964,-364,948x356] tree=(0.5000 Va 25 26) last=1920x1080 floors=[25:0x700/observed]")
    }

    /// the windows come back from the parking corner on a workspace switch
    func testSwitchRevealWithAFittingFloor() {
        let rig = ParityRig(screens: [ParityScreen(x: 0, width: 1920, height: 1080)])
        let windows = [rig.window(31), rig.window(32), rig.window(33)]
        rig.engine.tileWindows(windows, onWorkspace: 1, screen: rig.screen)
        rig.observe(windows[0], CGSize(width: 1100, height: 0))
        rig.park(windows)
        rig.app.reset()
        rig.engine.tileWindows(windows, onWorkspace: 1, screen: rig.screen)
        XCTAssertEqual(rig.fingerprint(), "setters=11 batches=[ | 31:1100x1064 | 32:796x528 | 32:796x528 | 33:796x528 | 33:796x528] frames=[31:8,-1072,1100x1064 32:1116,-1072,796x528 33:1116,-536,796x528] tree=(0.5798 Ha 31 (0.5000 Va 32 33)) last=1920x1080 floors=[31:1100x0/observed]")
    }

    func testSwitchRevealWithoutFloors() {
        let rig = ParityRig(screens: [ParityScreen(x: 0, width: 1920, height: 1080)])
        let windows = [rig.window(34), rig.window(35), rig.window(36)]
        rig.engine.tileWindows(windows, onWorkspace: 1, screen: rig.screen)
        rig.park(windows)
        rig.app.reset()
        rig.engine.tileWindows(windows, onWorkspace: 1, screen: rig.screen)
        XCTAssertEqual(rig.fingerprint(), "setters=9 batches=[ | 34:948x1064 | 35:948x528 | 36:948x528] frames=[34:8,-1072,948x1064 35:964,-1072,948x528 36:964,-536,948x528] tree=(0.5000 Ha 34 (0.5000 Va 35 36)) last=1920x1080 floors=[]")
    }

    func testRetileAllPutsAMovedTileBack() {
        let rig = ParityRig(screens: [ParityScreen(x: 0, width: 1920, height: 1080)])
        let windows = [rig.window(41), rig.window(42), rig.window(43)]
        rig.observe(windows[2], CGSize(width: 600, height: 400))
        rig.engine.tileWindows(windows, onWorkspace: 1, screen: rig.screen)
        rig.app.frames[42]?.origin.x += 40
        rig.app.reset()
        rig.engine.tileWindows(windows, onWorkspace: 1, screen: rig.screen)
        XCTAssertEqual(rig.fingerprint(), "setters=9 batches=[41:948x1064,42:948x528,43:948x528] frames=[41:8,-1072,948x1064 42:964,-1072,948x528 43:964,-536,948x528] tree=(0.5000 Ha 41 (0.5000 Va 42 43)) last=1920x1080 floors=[43:600x400/observed]")
    }

    func testGapChangeRetile() {
        let rig = ParityRig(screens: [ParityScreen(x: 0, width: 1920, height: 1080)])
        let windows = [rig.window(51), rig.window(52), rig.window(53)]
        rig.observe(windows[0], CGSize(width: 900, height: 0))
        rig.engine.tileWindows(windows, onWorkspace: 1, screen: rig.screen)
        rig.app.reset()
        rig.engine.gapSize = 20
        rig.engine.tileWindows(windows, onWorkspace: 1, screen: rig.screen)
        XCTAssertEqual(rig.fingerprint(), "setters=9 batches=[51:942x1064,52:942x522,53:942x522] frames=[51:8,-1072,942x1064 52:970,-1072,942x522 53:970,-530,942x522] tree=(0.5000 Ha 51 (0.5000 Va 52 53)) last=1920x1080 floors=[51:900x0/observed]")
    }

    // MARK: - startup

    /// seeded guesses on a portrait screen: the candidate is refused, and the
    /// recovery's retry rebuilds with what it learned
    func testStartupRetryWithSeededFloorsOnAPortraitScreen() {
        let rig = ParityRig(screens: [ParityScreen(x: 0, width: 1080, height: 1920)])
        rig.engine.maxSplitsPerMonitor[rig.screen.localizedName] = 2
        let windows = (1...4).map { rig.window(CGWindowID(60 + $0)) }
        let rect = rig.engine.displayManager.cgRect(for: rig.screen)
        for window in windows {
            window.observedMinSize = CGSize(width: 420, height: 300)
            window.minSizeProvenance = .seeded
            rig.app.frames[window.windowID] = rect
        }
        rig.app.failNextSizeWriteID = windows.last?.windowID
        let admission = rig.engine.tileWindows(windows, onWorkspace: 1, screen: rig.screen)
        let first = rig.fingerprint()

        for (window, width) in zip(windows, [574, 528, 708, 640] as [CGFloat]) {
            rig.app.floors[window.windowID] = CGSize(width: width, height: 300)
        }
        rig.app.reset()
        let bypass = Dictionary(uniqueKeysWithValues: windows.map { ($0.windowID, admission.generation &+ 1) })
        let retry = rig.engine.retryAdmission(windows, onWorkspace: 1, screen: rig.screen,
                                              bypassingMinimaBefore: bypass,
                                              refusingImpossibleArrangements: true)
        XCTAssertEqual(first, "setters=16 batches=[61:1080x1920,62:1080x1920,63:1080x1920,64:1080x1920] frames=[61:0,-1920,1080x1920 62:0,-1920,1080x1920 63:0,-1920,1080x1920 64:0,-1920,1080x1920] tree=no tree floors=[61:420x300/seeded 62:420x300/seeded 63:420x300/seeded 64:420x300/seeded]")
        XCTAssertEqual("published=\(retry.published) " + rig.fingerprint(), "published=true setters=24 batches=[61:528x948,62:528x948,63:528x948,64:528x948 | 61:1064x470,62:1064x470,63:1064x470,64:1064x470] frames=[61:8,-478,1064x470 62:8,-1434,1064x470 63:8,-1912,1064x470 64:8,-956,1064x470] tree=(0.5000 Va (0.5000 Va 63 62) (0.5000 Va 64 61)) last=1080x1920 floors=[61:574x0/observed 62:420x300/seeded 63:708x0/observed 64:640x0/observed]")
    }

    // MARK: - floors that fit

    /// 491 over a 488 slot is inside next's 5 pt slack: no pre-shape
    func testAFloorInsideTheSlackKeepsHalf() {
        let rig = ParityRig(screens: [ParityScreen(x: 0, width: 1000, height: 700)])
        let a = rig.window(71), b = rig.window(72)
        rig.observe(a, CGSize(width: 491, height: 0))
        rig.engine.tileWindows([a, b], onWorkspace: 1, screen: rig.screen)
        XCTAssertEqual(rig.fingerprint(), "setters=6 batches=[71:488x684,72:488x684] frames=[71:8,-692,488x684 72:504,-692,488x684] tree=(0.5000 Ha 71 72) last=1000x700 floors=[71:491x0/observed]")
    }

    /// [A|(B,C)]: A's floor narrows the right column, so B and C turn by
    /// aspect and stack. no pin stays behind
    func testAnAspectTurnLeavesNoPin() {
        let rig = ParityRig(screens: [ParityScreen(x: 0, width: 2560, height: 1080)])
        let windows = [rig.window(81), rig.window(82), rig.window(83)]
        _ = rig.engine.seedTree(windows, onWorkspace: 1, screen: rig.screen)
        rig.placeOnLayout(windows)
        rig.observe(windows[0], CGSize(width: 1700, height: 0))
        rig.app.reset()
        rig.engine.tileWindows(windows, onWorkspace: 1, screen: rig.screen)
        let first = rig.fingerprint()
        // a later pass of the same windows
        rig.app.reset()
        rig.engine.tileWindows(windows, onWorkspace: 1, screen: rig.screen)
        XCTAssertEqual(first, "setters=9 batches=[81:1700x1064,82:414x1064,83:414x1064] frames=[81:8,-1072,1700x1064 82:1716,-1072,414x1064 83:2138,-1072,414x1064] tree=(0.6698 Ha 81 (0.5000 Ha 82 83)) last=2560x1080 floors=[81:1700x0/observed]")
        XCTAssertEqual(rig.fingerprint(), "setters=0 batches=[] frames=[81:8,-1072,1700x1064 82:1716,-1072,414x1064 83:2138,-1072,414x1064] tree=(0.6698 Ha 81 (0.5000 Ha 82 83)) last=2560x1080 floors=[81:1700x0/observed]")
    }

    /// the same shape restored with free splits: once A has its 1700, the
    /// right column is portrait and B and C stack. no pin stays behind
    func testAnAspectTurnOfFreeSplitsStacksWithoutAPin() {
        let rig = ParityRig(screens: [ParityScreen(x: 0, width: 2560, height: 1080)])
        let a = rig.window(84), b = rig.window(85), c = rig.window(86)
        rig.observe(a, CGSize(width: 1700, height: 0))
        let saved = LayoutNode.split(override: nil, ratio: 0.5, userSet: false,
                                     left: rig.leaf(84),
                                     right: .split(override: nil, ratio: 0.5, userSet: false,
                                                   left: rig.leaf(85), right: rig.leaf(86)))
        rig.park([a, b, c])
        _ = rig.engine.rebuildTree(forWorkspace: 1, screen: rig.screen, from: saved,
                                   windows: [a, b, c], applyFrames: false, resolve: rig.resolve)
        let published = rig.tree(1, rig.screen)
        rig.app.reset()
        rig.engine.tileWindows([a, b, c], onWorkspace: 1, screen: rig.screen)
        let revealed = rig.fingerprint()
        rig.app.reset()
        rig.engine.tileWindows([a, b, c], onWorkspace: 1, screen: rig.screen)
        XCTAssertEqual(published, "(0.5000 84 (0.5000 85 86)) last=nil")
        XCTAssertEqual(revealed, "setters=9 batches=[ | 84:1700x1064 | 85:836x528 | 86:836x528] frames=[84:8,-1072,1700x1064 85:1716,-1072,836x528 86:1716,-536,836x528] tree=(0.6698 84 (0.5000 85 86)) last=2560x1080 floors=[84:1700x0/observed]")
        XCTAssertEqual(rig.fingerprint(), "setters=0 batches=[] frames=[84:8,-1072,1700x1064 85:1716,-1072,836x528 86:1716,-536,836x528] tree=(0.6698 84 (0.5000 85 86)) last=2560x1080 floors=[84:1700x0/observed]")
    }

    /// [(A/B)|C]: an observed A and a seeded B. next sizes the column for A
    /// only; the guess does not steer it
    func testASeededFloorDoesNotSteerTheColumn() {
        let rig = ParityRig(screens: [ParityScreen(x: 0, width: 1920, height: 1400)])
        let a = rig.window(91), b = rig.window(92), c = rig.window(93)
        rig.observe(a, CGSize(width: 1100, height: 0))
        b.observedMinSize = CGSize(width: 1300, height: 0)
        b.minSizeProvenance = .seeded
        rig.engine.primeMinimumSizes([b])
        let saved = LayoutNode.split(override: nil, ratio: 0.5, userSet: false,
                                     left: .split(override: nil, ratio: 0.5, userSet: false,
                                                  left: rig.leaf(91), right: rig.leaf(92)),
                                     right: rig.leaf(93))
        let outcome = rig.engine.rebuildTree(forWorkspace: 1, screen: rig.screen, from: saved,
                                             windows: [a, b, c], applyFrames: true, resolve: rig.resolve)
        XCTAssertEqual("\(outcome)", "rebuilt(inserted: 0, refusedNewcomers: [])")
        XCTAssertEqual(rig.fingerprint(), "setters=9 batches=[91:1100x688,92:1100x688,93:796x1384] frames=[91:8,-1392,1100x688 92:8,-696,1100x688 93:1116,-1392,796x1384] tree=(0.5798 (0.5000 91 92) 93) last=nil floors=[91:1100x0/observed 92:1100x0/seeded]")
    }

    /// the windows already stand on the plain layout, under a floor that
    /// rules it out. next pre-shapes from the floor and writes
    func testAKnownFloorPreShapesALayoutTheWindowsStandOn() {
        let rig = ParityRig(screens: [ParityScreen(x: 0, width: 1000, height: 700)])
        let a = rig.window(101), b = rig.window(102)
        _ = rig.engine.seedTree([a, b], onWorkspace: 1, screen: rig.screen)
        rig.placeOnLayout([a, b])
        rig.observe(a, CGSize(width: 700, height: 0))
        rig.app.reset()
        rig.engine.tileWindows([a, b], onWorkspace: 1, screen: rig.screen)
        XCTAssertEqual(rig.fingerprint(), "setters=6 batches=[101:700x684,102:276x684] frames=[101:8,-692,700x684 102:716,-692,276x684] tree=(0.7154 Ha 101 102) last=1000x700 floors=[101:700x0/observed]")
    }

    // MARK: - publish points

    func testUnplugMigratesAFittingTreeAndTheRevealWritesIt() {
        let laptop = ParityScreen(x: 4000, width: 1512, height: 982)
        let desk = ParityScreen(x: 0, width: 2560, height: 1440)
        let rig = ParityRig(screens: [desk, laptop])
        let windows = [rig.window(111), rig.window(112), rig.window(113)]
        rig.engine.tileWindows(windows, onWorkspace: 1, screen: desk)
        rig.observe(windows[0], CGSize(width: 640, height: 0))
        rig.screens = [laptop]
        rig.engine.handleDisplayChange(currentScreens: [laptop], homeScreenForWorkspace: { _ in laptop })
        let published = rig.tree(1, laptop)
        rig.park(windows)
        rig.app.reset()
        rig.engine.tileWindows(windows, onWorkspace: 1, screen: laptop)
        XCTAssertEqual(published, "(0.5000 Ha 111 (0.5000 Va 112 113)) last=1512x982")
        XCTAssertEqual(rig.fingerprint(screen: laptop), "setters=12 batches=[ | 111:744x966 | 111:744x966 | 112:744x479 | 112:744x479 | 113:744x479 | 113:744x479] frames=[111:4008,-974,744x966 112:4760,-974,744x479 113:4760,-487,744x479] tree=(0.5000 Ha 111 (0.5000 Va 112 113)) last=1512x982 floors=[111:640x0/observed]")
    }

    /// landscape to portrait: the turn drops the automatic pins, as next
    func testMigrationToAPortraitScreen() {
        let portrait = ParityScreen(x: 4000, width: 1080, height: 1920)
        let desk = ParityScreen(x: 0, width: 1920, height: 1080)
        let rig = ParityRig(screens: [desk, portrait])
        let windows = [rig.window(121), rig.window(122), rig.window(123)]
        rig.engine.tileWindows(windows, onWorkspace: 1, screen: desk)
        rig.observe(windows[1], CGSize(width: 500, height: 500))
        rig.screens = [portrait]
        rig.engine.handleDisplayChange(currentScreens: [portrait], homeScreenForWorkspace: { _ in portrait })
        let published = rig.tree(1, portrait)
        rig.park(windows)
        rig.app.reset()
        rig.engine.tileWindows(windows, onWorkspace: 1, screen: portrait)
        XCTAssertEqual(published, "(0.5000 121 (0.5000 122 123)) last=1080x1920")
        XCTAssertEqual(rig.fingerprint(screen: portrait), "setters=10 batches=[ | 121:1064x948 | 122:528x948 | 123:528x948 | 123:528x948] frames=[121:4008,-1912,1064x948 122:4008,-956,528x948 123:4544,-956,528x948] tree=(0.5000 121 (0.5000 122 123)) last=1080x1920 floors=[122:500x500/observed]")
    }

    func testACollisionThatFitsMergesAsNext() {
        let left = ParityScreen(x: 0, width: 1400, height: 900)
        let right = ParityScreen(x: 2000, width: 1400, height: 900)
        let destination = ParityScreen(x: 4000, width: 1800, height: 1000)
        let rig = ParityRig(screens: [left, right, destination])
        let first = [rig.window(131), rig.window(132)]
        let second = [rig.window(133)]
        rig.observe(first[0], CGSize(width: 500, height: 0))
        rig.observe(second[0], CGSize(width: 400, height: 0))
        _ = rig.engine.seedTree(first, onWorkspace: 1, screen: left)
        _ = rig.engine.seedTree(second, onWorkspace: 1, screen: right)
        rig.screens = [destination]
        rig.engine.handleDisplayChange(currentScreens: [destination],
                                       homeScreenForWorkspace: { _ in destination })
        let published = rig.tree(1, destination)
        rig.park(first + second)
        rig.app.reset()
        rig.engine.tileWindows(first + second, onWorkspace: 1, screen: destination)
        XCTAssertEqual(published, "(0.5000 Ha 131 (0.5000 Va 132 133)) last=1800x1000")
        XCTAssertEqual(rig.fingerprint(screen: destination), "setters=9 batches=[ | 131:888x984 | 132:888x488 | 133:888x488] frames=[131:4008,-992,888x984 132:4904,-992,888x488 133:4904,-496,888x488] tree=(0.5000 Ha 131 (0.5000 Va 132 133)) last=1800x1000 floors=[131:500x0/observed 133:400x0/observed]")
    }

    func testAHiddenRestoreThatFitsPublishesTheSavedShape() {
        let rig = ParityRig(screens: [ParityScreen(x: 0, width: 1920, height: 1080)])
        let a = rig.window(141), b = rig.window(142), c = rig.window(143)
        rig.observe(a, CGSize(width: 700, height: 0))
        rig.observe(c, CGSize(width: 0, height: 600))
        let saved = LayoutNode.split(override: .horizontal, ratio: 0.4, userSet: true,
                                     left: rig.leaf(141),
                                     right: .split(override: nil, ratio: 0.5, userSet: false,
                                                   left: rig.leaf(142), right: rig.leaf(143)))
        rig.park([a, b, c])
        let outcome = rig.engine.rebuildTree(forWorkspace: 1, screen: rig.screen, from: saved,
                                             windows: [a, b, c], applyFrames: false, resolve: rig.resolve)
        let published = rig.tree(1, rig.screen)
        rig.app.reset()
        rig.engine.tileWindows([a, b, c], onWorkspace: 1, screen: rig.screen)
        XCTAssertEqual("\(outcome)", "rebuilt(inserted: 0, refusedNewcomers: [])")
        XCTAssertEqual(published, "(0.4000 H u 141 (0.5000 142 143)) last=nil")
        XCTAssertEqual(rig.fingerprint(), "setters=9 batches=[ | 141:758x1064 | 142:565x1064 | 143:565x1064] frames=[141:8,-1072,758x1064 142:774,-1072,565x1064 143:1347,-1072,565x1064] tree=(0.4000 H u 141 (0.5000 142 143)) last=1920x1080 floors=[141:700x0/observed 143:0x600/observed]")
    }

    func testAVisibleRestoreThatFits() {
        let rig = ParityRig(screens: [ParityScreen(x: 0, width: 1920, height: 1080)])
        let a = rig.window(151), b = rig.window(152), c = rig.window(153)
        rig.observe(b, CGSize(width: 800, height: 0))
        let saved = LayoutNode.split(override: nil, ratio: 0.5, userSet: false,
                                     left: rig.leaf(151),
                                     right: .split(override: .vertical, ratio: 0.6, userSet: false,
                                                   left: rig.leaf(152), right: rig.leaf(153)))
        let outcome = rig.engine.rebuildTree(forWorkspace: 1, screen: rig.screen, from: saved,
                                             windows: [a, b, c], applyFrames: true, resolve: rig.resolve)
        XCTAssertEqual("\(outcome)", "rebuilt(inserted: 0, refusedNewcomers: [])")
        XCTAssertEqual(rig.fingerprint(), "setters=9 batches=[151:948x1064,152:948x634,153:948x422] frames=[151:8,-1072,948x1064 152:964,-1072,948x634 153:964,-430,948x422] tree=(0.5000 151 (0.6000 V 152 153)) last=nil floors=[152:800x0/observed]")
    }

    // MARK: - helpers

    /// two, then three, then four windows, one arriving at a time
    private func assertAdmissions(_ rig: ParityRig, expected: [String],
                                  file: StaticString = #filePath, line: UInt = #line) {
        var windows = [rig.window(1)]
        rig.engine.tileWindows(windows, onWorkspace: 1, screen: rig.screen)
        for (index, id) in [CGWindowID(2), 3, 4].enumerated() {
            windows.append(rig.window(id))
            rig.app.reset()
            rig.engine.tileWindows(windows, onWorkspace: 1, screen: rig.screen)
            XCTAssertEqual(rig.fingerprint(), expected[index], "\(windows.count) windows", file: file, line: line)
        }
    }
}

// MARK: - rig

private final class ParityRig {
    var screens: [NSScreen]
    let app = ParityApp()
    let engine: TilingEngine
    private var windows: [CGWindowID: HyprWindow] = [:]

    var screen: NSScreen { screens[0] }

    init(screens: [NSScreen]) {
        self.screens = screens
        var source: (() -> [NSScreen])?
        let app = self.app
        engine = TilingEngine(displayManager: DisplayManager(screenSource: { source?() ?? [] }),
                              frameSizingIOFactory: { _, generation in app.io(generation) })
        source = { [unowned self] in self.screens }
    }

    /// a new window, standing on the first screen away from any tile
    func window(_ id: CGWindowID) -> HyprWindow {
        let window = makeWindow(id: id)
        windows[id] = window
        let rect = engine.displayManager.cgRect(for: screen)
        let step = CGFloat(windows.count % 5) * 30
        app.frames[id] = CGRect(x: rect.minX + 60 + step, y: rect.minY + 50 + step, width: 520, height: 380)
        return window
    }

    func observe(_ window: HyprWindow, _ size: CGSize) {
        window.observedMinSize = size
        window.minSizeProvenance = .observed
        engine.primeMinimumSizes([window])
    }

    /// in the parking corner, as a hidden workspace's windows stand
    func park(_ list: [HyprWindow]) {
        let union = screens.map { engine.displayManager.cgRect(for: $0) }.reduce(CGRect.null) { $0.union($1) }
        for window in list {
            let size = app.frames[window.windowID]?.size ?? CGSize(width: 400, height: 300)
            app.frames[window.windowID] = CGRect(origin: CGPoint(x: union.maxX - 1, y: union.maxY - 1), size: size)
        }
    }

    /// on the frames the tree lays them out at now
    func placeOnLayout(_ list: [HyprWindow]) {
        let rect = engine.displayManager.cgRect(for: screen)
        guard let tree = engine.existingTree(forWorkspace: 1, screen: screen) else { return }
        for (window, frame) in tree.layout(in: rect, gap: engine.gapSize, padding: engine.outerPadding)
        where list.contains(where: { $0.windowID == window.windowID }) {
            app.frames[window.windowID] = frame
        }
    }

    func leaf(_ id: CGWindowID) -> LayoutNode { .leaf(SavedWindowRef(bundleID: "app.\(id)", title: "")) }

    func resolve(_ ref: SavedWindowRef) -> HyprWindow? {
        CGWindowID(ref.bundleID.dropFirst(4)).flatMap { windows[$0] }
    }

    func tree(_ workspace: Int, _ screen: NSScreen) -> String {
        guard let tree = engine.existingTree(forWorkspace: workspace, screen: screen) else { return "no tree" }
        let last = tree.lastLayoutRect.map { "\(Int($0.width))x\(Int($0.height))" } ?? "nil"
        return Self.describe(tree.root) + " last=" + last
    }

    /// writes, frames, the tree and the floors, as one line
    func fingerprint(screen: NSScreen? = nil) -> String {
        let screen = screen ?? self.screen
        let batches = app.batches.map { batch in
            batch.keys.sorted().map { "\($0):\(Self.size(batch[$0]!))" }.joined(separator: ",")
        }.joined(separator: " | ")
        let frames = app.frames.keys.sorted().map { id -> String in
            let f = app.frames[id]!
            return "\(id):\(Int(f.minX.rounded())),\(Int(f.minY.rounded())),\(Self.size(f.size))"
        }.joined(separator: " ")
        let floors = engine.knownMinimumSizes.keys.sorted().map { id -> String in
            let entry = engine.knownMinimumSizes[id]!
            return "\(id):\(Self.size(entry.size))/\(entry.provenance)"
        }.joined(separator: " ")
        return "setters=\(app.setters) batches=[\(batches)] frames=[\(frames)] tree=\(tree(1, screen))"
            + " floors=[\(floors)]"
    }

    static func size(_ size: CGSize) -> String { "\(Int(size.width.rounded()))x\(Int(size.height.rounded()))" }

    static func describe(_ node: BSPNode) -> String {
        if let window = node.window { return "\(window.windowID)" }
        guard let left = node.left, let right = node.right else { return "_" }
        var head = String(format: "%.4f", node.splitRatio)
        if let pin = node.splitOverride {
            head += pin == .horizontal ? " H" : " V"
            if node.splitOverrideIsAutomatic { head += "a" }
        }
        if node.userSetRatio { head += " u" }
        return "(\(head) \(describe(left)) \(describe(right)))"
    }
}

/// Windows that will not shrink below `floors`. A batch is the writes
/// between two reads.
private final class ParityApp {
    var frames: [CGWindowID: CGRect] = [:]
    var floors: [CGWindowID: CGSize] = [:]
    var failNextSizeWriteID: CGWindowID?
    private(set) var batches: [[CGWindowID: CGSize]] = []
    private(set) var setters = 0
    private var readSinceWrite = true
    private var time: TimeInterval = 0

    func reset() {
        batches = []
        setters = 0
        readSinceWrite = true
    }

    func io(_ generation: @escaping () -> UInt64) -> FrameSizingIO {
        FrameSizingIO(
            setMessagingTimeout: { _, _ in .success },
            writeSize: { [self] id, size, _ in
                startBatchIfNeeded()
                setters += 1
                if failNextSizeWriteID == id {
                    failNextSizeWriteID = nil
                    return .cannotComplete
                }
                batches[batches.count - 1][id] = size
                let floor = floors[id] ?? .zero
                var frame = frames[id] ?? .zero
                frame.size = CGSize(width: max(size.width, floor.width), height: max(size.height, floor.height))
                frames[id] = frame
                return .success
            },
            writePosition: { [self] id, position, _ in
                startBatchIfNeeded()
                setters += 1
                var frame = frames[id] ?? CGRect(origin: .zero, size: CGSize(width: 100, height: 100))
                frame.origin = position
                frames[id] = frame
                return .success
            },
            readPosition: { [self] id, _ in
                readSinceWrite = true
                return (.success, frames[id]?.origin ?? .zero)
            },
            readSize: { [self] id, _ in
                readSinceWrite = true
                return (.success, frames[id]?.size ?? CGSize(width: 100, height: 100))
            },
            now: { [self] in time }, sleep: { [self] in time += $0 }, currentGeneration: generation)
    }

    private func startBatchIfNeeded() {
        guard readSinceWrite else { return }
        readSinceWrite = false
        batches.append([:])
    }
}

private final class ParityScreen: SyntheticScreen {
    let bounds: NSRect

    init(x: CGFloat, width: CGFloat, height: CGFloat) {
        bounds = NSRect(x: x, y: 0, width: width, height: height)
        super.init()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var frame: NSRect { bounds }
    override var visibleFrame: NSRect { bounds }
}
