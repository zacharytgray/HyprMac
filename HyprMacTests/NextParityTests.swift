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

    // MARK: - user actions on layouts that fit

    /// [A|B] turned to a stack: A's 700 high floor fits, so next pre-shapes
    /// the new split before writing
    func testToggleSplitPreShapesForAFittingFloor() {
        let rig = ParityRig(screens: [ParityScreen(x: 0, width: 1920, height: 1080)], listed: true)
        let a = rig.window(201), b = rig.window(202)
        rig.engine.tileWindows([a, b], onWorkspace: 1, screen: rig.screen)
        rig.observe(a, CGSize(width: 0, height: 700))
        rig.app.reset()
        let outcome = rig.engine.toggleSplit(a, onWorkspace: 1, screen: rig.screen)
        XCTAssertEqual(ParityRig.describe(outcome) + " " + rig.fingerprint(), "accepted setters=7 batches=[201:1904x700,202:1904x356] frames=[201:8,8,1904x700 202:8,716,1904x356] tree=(0.6617 V 201 202) last=1920x1080 floors=[201:0x700/observed]")
    }

    /// [A|(B/C)] turned to a stack: the inner split keeps its automatic
    /// vertical pin, so B and C stack 260 high in the wide bottom slot
    func testToggleSplitOfTheRootWithAFittingFloor() {
        let rig = ParityRig(screens: [ParityScreen(x: 0, width: 1920, height: 1080)], listed: true)
        let windows = [rig.window(203), rig.window(204), rig.window(205)]
        rig.observe(windows[1], CGSize(width: 700, height: 0))
        rig.engine.tileWindows(windows, onWorkspace: 1, screen: rig.screen)
        rig.app.reset()
        let outcome = rig.engine.toggleSplit(windows[0], onWorkspace: 1, screen: rig.screen)
        XCTAssertEqual(ParityRig.describe(outcome) + " " + rig.fingerprint(), "accepted setters=11 batches=[203:1904x528,204:1904x260,205:1904x260] frames=[203:8,8,1904x528 204:8,544,1904x260 205:8,812,1904x260] tree=(0.5000 V 203 (0.5000 Va 204 205)) last=1920x1080 floors=[204:700x0/observed]")
    }

    /// 393 over a 390 slot is inside next's 5 pt slack: the toggle writes
    /// the even split (B2)
    func testToggleSplitIntoTheSlackZoneWritesTheEvenSplit() {
        let rig = ParityRig(screens: [ParityScreen(x: 0, width: 804, height: 1000)], listed: true)
        let a = rig.window(206), b = rig.window(207)
        rig.engine.tileWindows([a, b], onWorkspace: 1, screen: rig.screen)
        rig.refuse(a, CGSize(width: 393, height: 0))
        rig.app.reset()
        let outcome = rig.engine.toggleSplit(a, onWorkspace: 1, screen: rig.screen)
        XCTAssertEqual(ParityRig.describe(outcome) + " " + rig.fingerprint(), "accepted setters=7 batches=[206:390x984,207:390x984] frames=[206:8,8,393x984 207:406,8,390x984] tree=(0.5000 H 206 207) last=804x1000 floors=[206:393x0/observed]")
    }

    /// B's app refuses below 700 high and the memory has no entry yet.
    /// next writes the even stack, B stops at 700, and the adjusted pass
    /// settles the ratio
    func testToggleSplitIntoAnUnknownFloorWritesAndSettles() {
        let rig = ParityRig(screens: [ParityScreen(x: 0, width: 1920, height: 1080)], listed: true)
        let a = rig.window(208), b = rig.window(209)
        rig.engine.tileWindows([a, b], onWorkspace: 1, screen: rig.screen)
        rig.app.floors[b.windowID] = CGSize(width: 0, height: 700)
        rig.app.reset()
        let outcome = rig.engine.toggleSplit(a, onWorkspace: 1, screen: rig.screen)
        XCTAssertEqual(ParityRig.describe(outcome) + " " + rig.fingerprint(), "accepted setters=13 batches=[208:1904x528,209:1904x528 | 208:1904x356,209:1904x700] frames=[208:8,8,1904x356 209:8,372,1904x700] tree=(0.3383 V 208 209) last=1920x1080 floors=[209:0x700/observed]")
    }

    func testKeyboardResizePlainStep() {
        let rig = ParityRig(screens: [ParityScreen(x: 0, width: 1920, height: 1080)], listed: true)
        let windows = [rig.window(211), rig.window(212), rig.window(213)]
        rig.engine.tileWindows(windows, onWorkspace: 1, screen: rig.screen)
        rig.app.reset()
        let first = rig.engine.resizeInDirection(windows[0], direction: .right, onWorkspace: 1, screen: rig.screen)
        let right = ParityRig.describe(first) + " " + rig.fingerprint()
        rig.app.reset()
        let second = rig.engine.resizeInDirection(windows[1], direction: .down, onWorkspace: 1, screen: rig.screen)
        XCTAssertEqual(right, "accepted setters=9 batches=[211:1043x1064,212:853x528,213:853x528] frames=[211:8,8,1043x1064 212:1059,8,853x528 213:1059,544,853x528] tree=(0.5500 Ha u 211 (0.5000 Va 212 213)) last=1920x1080 floors=[]")
        XCTAssertEqual(ParityRig.describe(second) + " " + rig.fingerprint(), "accepted setters=9 batches=[211:1043x1064,212:853x581,213:853x475] frames=[211:8,8,1043x1064 212:1059,8,853x581 213:1059,597,853x475] tree=(0.5500 Ha u 211 (0.5500 Va u 212 213)) last=1920x1080 floors=[]")
    }

    /// B is seeded 900 wide; a step right leaves its slot 853. next writes
    /// 853 and the guess comes down to what B took
    func testKeyboardResizeAcrossASeededFloor() {
        let rig = ParityRig(screens: [ParityScreen(x: 0, width: 1920, height: 1080)], listed: true)
        let a = rig.window(214), b = rig.window(215)
        rig.engine.tileWindows([a, b], onWorkspace: 1, screen: rig.screen)
        rig.seed(b, CGSize(width: 900, height: 0))
        rig.app.reset()
        let outcome = rig.engine.resizeInDirection(a, direction: .right, onWorkspace: 1, screen: rig.screen)
        XCTAssertEqual(ParityRig.describe(outcome) + " " + rig.fingerprint(), "accepted setters=6 batches=[214:1043x1064,215:853x1064] frames=[214:8,8,1043x1064 215:1059,8,853x1064] tree=(0.5500 Ha u 214 215) last=1920x1080 floors=[215:853x0/seeded]")
    }

    /// B refuses below 870; a step right leaves its slot 853, 17 short.
    /// next writes 853, B stops at 870, and the adjusted pass settles the
    /// ratio at 0.5410. a second step does the same and lands there again
    func testKeyboardResizeJustPastAnObservedFloor() {
        let rig = ParityRig(screens: [ParityScreen(x: 0, width: 1920, height: 1080)], listed: true)
        let a = rig.window(216), b = rig.window(217)
        rig.engine.tileWindows([a, b], onWorkspace: 1, screen: rig.screen)
        rig.refuse(b, CGSize(width: 870, height: 0))
        rig.app.reset()
        let outcome = rig.engine.resizeInDirection(a, direction: .right, onWorkspace: 1, screen: rig.screen)
        let first = ParityRig.describe(outcome) + " " + rig.fingerprint()
        // the same step again
        rig.app.reset()
        let again = rig.engine.resizeInDirection(a, direction: .right, onWorkspace: 1, screen: rig.screen)
        XCTAssertEqual(first, "accepted setters=12 batches=[216:1043x1064,217:853x1064 | 216:1026x1064,217:870x1064] frames=[216:8,8,1026x1064 217:1042,8,870x1064] tree=(0.5410 Ha u 216 217) last=1920x1080 floors=[217:870x0/observed]")
        XCTAssertEqual(ParityRig.describe(again) + " " + rig.fingerprint(), "accepted setters=12 batches=[216:1121x1064,217:775x1064 | 216:1026x1064,217:870x1064] frames=[216:8,8,1026x1064 217:1042,8,870x1064] tree=(0.5410 Ha u 216 217) last=1920x1080 floors=[217:870x0/observed]")
    }

    /// [A|(B/C)] with A's 1100 floor: A trades places with B
    func testSwapInOneTreeWithAFittingFloor() {
        let rig = ParityRig(screens: [ParityScreen(x: 0, width: 1920, height: 1080)], listed: true)
        let windows = [rig.window(221), rig.window(222), rig.window(223)]
        rig.observe(windows[0], CGSize(width: 1100, height: 0))
        rig.engine.tileWindows(windows, onWorkspace: 1, screen: rig.screen)
        rig.app.reset()
        let can = rig.engine.canSwapWindows(windows[0], windows[1], onWorkspace: 1, screen: rig.screen)
        let outcome = rig.engine.swapWindowsOutcome(windows[0], windows[1], onWorkspace: 1, screen: rig.screen)
        XCTAssertEqual("can=\(can) " + ParityRig.describe(outcome) + " " + rig.fingerprint(), "can=true accepted setters=10 batches=[221:1100x528,222:796x1064,223:1100x528] frames=[221:812,8,1100x528 222:8,8,796x1064 223:812,544,1100x528] tree=(0.4202 Ha 222 (0.5000 Va 221 223)) last=1920x1080 floors=[221:1100x0/observed]")
    }

    /// B on the left screen trades places with C on the right one, whose
    /// 1100 floor then sits in B's old slot
    func testSwapAcrossMonitorsWithAFittingFloor() {
        let left = ParityScreen(x: 0, width: 1920, height: 1080)
        let right = ParityScreen(x: 1920, width: 1920, height: 1080)
        let rig = ParityRig(screens: [left, right], listed: true)
        let a = rig.window(231), b = rig.window(232), c = rig.window(233), d = rig.window(234)
        rig.observe(c, CGSize(width: 1100, height: 0))
        rig.engine.tileWindows([a, b], onWorkspace: 1, screen: left)
        rig.engine.tileWindows([c, d], onWorkspace: 2, screen: right)
        rig.app.reset()
        let can = rig.engine.canSwapWindows(b, onWorkspace: 1, screen: left, with: c, onWorkspace: 2, screen: right)
        let outcome = rig.engine.swapWindowsOutcome(b, onWorkspace: 1, screen: left,
                                                    with: c, onWorkspace: 2, screen: right)
        XCTAssertEqual("can=\(can) " + ParityRig.describe(outcome) + " "
                       + rig.fingerprint(trees: [(1, left), (2, right)]), "can=true accepted setters=13 batches=[231:796x1064,233:1100x1064 | 232:1100x1064,234:796x1064] frames=[231:8,8,796x1064 232:1928,8,1100x1064 233:812,8,1100x1064 234:3036,8,796x1064] trees=[ws1:(0.4202 Ha 231 233) last=1920x1080 ws2:(0.5798 Ha 232 234) last=1920x1080] floors=[233:1100x0/observed]")
    }

    /// C, the lower right tile on a 2560 desk, trades places with D on a
    /// laptop, where E keeps a 500 wide floor that fits. swap is next's
    /// own flow again, so neither tree is judged or dropped from
    func testSwapAcrossUnequalMonitorsWithAFittingFloor() {
        let desk = ParityScreen(x: 0, width: 2560, height: 1440)
        let laptop = ParityScreen(x: 2560, width: 1512, height: 982)
        let rig = ParityRig(screens: [desk, laptop], listed: true)
        let a = rig.window(251), b = rig.window(252), c = rig.window(253)
        let d = rig.window(254), e = rig.window(255)
        rig.observe(e, CGSize(width: 500, height: 0))
        rig.engine.tileWindows([a, b, c], onWorkspace: 1, screen: desk)
        rig.engine.tileWindows([d, e], onWorkspace: 2, screen: laptop)
        rig.app.reset()
        let can = rig.engine.canSwapWindows(c, onWorkspace: 1, screen: desk, with: d, onWorkspace: 2, screen: laptop)
        let outcome = rig.engine.swapWindowsOutcome(c, onWorkspace: 1, screen: desk,
                                                    with: d, onWorkspace: 2, screen: laptop)
        XCTAssertEqual("can=\(can) " + ParityRig.describe(outcome) + " "
                       + rig.fingerprint(trees: [(1, desk), (2, laptop)]), "can=true accepted setters=16 batches=[251:1268x1424,252:1268x708,254:1268x708 | 253:744x966,255:744x966] frames=[251:8,8,1268x1424 252:1284,8,1268x708 253:2568,466,744x966 254:1284,724,1268x708 255:3320,466,744x966] trees=[ws1:(0.5000 Ha 251 (0.5000 Va 252 254)) last=2560x1440 ws2:(0.5000 Ha 253 255) last=1512x982] floors=[255:500x0/observed]")
    }

    /// a seeded 1700 no ratio can hold: next refuses before any write (B5)
    func testSwapRefusedByASeededFloor() {
        let rig = ParityRig(screens: [ParityScreen(x: 0, width: 1920, height: 1080)], listed: true)
        let windows = (241...244).map { rig.window(CGWindowID($0)) }
        _ = rig.engine.seedTree(windows, onWorkspace: 1, screen: rig.screen)
        rig.placeOnLayout(windows)
        rig.seed(windows[0], CGSize(width: 1700, height: 0))
        rig.app.reset()
        let before = rig.fingerprint()
        let can = rig.engine.canSwapWindows(windows[0], windows[3], onWorkspace: 1, screen: rig.screen)
        let outcome = rig.engine.swapWindowsOutcome(windows[0], windows[3], onWorkspace: 1, screen: rig.screen)
        XCTAssertFalse(can)
        XCTAssertNil(outcome)
        XCTAssertEqual(rig.fingerprint(), before)
        XCTAssertEqual(before, "setters=0 batches=[] frames=[241:8,8,948x528 242:964,8,948x528 243:964,544,948x528 244:8,544,948x528] tree=(0.5000 Ha (0.5000 Va 241 244) (0.5000 Va 242 243)) last=1920x1080 floors=[241:1700x0/seeded]")
    }

    // MARK: - moves, as the engine calls next's moves make

    /// moveToWorkspace to a workspace shown on another monitor: the outlook
    /// fits, so the window leaves by membership and the retile lays out
    /// each screen
    func testMoveToAVisibleWorkspaceOnAnotherMonitor() {
        let left = ParityScreen(x: 0, width: 1920, height: 1080)
        let right = ParityScreen(x: 1920, width: 1920, height: 1080)
        let rig = ParityRig(screens: [left, right], listed: true)
        let a = rig.window(301), b = rig.window(302), c = rig.window(303)
        let d = rig.window(304), e = rig.window(305)
        rig.observe(d, CGSize(width: 1100, height: 0))
        rig.engine.tileWindows([a, b, c], onWorkspace: 1, screen: left)
        rig.engine.tileWindows([d, e], onWorkspace: 2, screen: right)
        rig.app.reset()
        let outlook = rig.engine.admissionOutlook(c, onWorkspace: 2, screen: right)
        rig.engine.removeWindowMembershipOnly(c, fromWorkspace: 1)
        rig.engine.tileWindows([a, b], onWorkspace: 1, screen: left)
        rig.engine.tileWindows([d, e, c], onWorkspace: 2, screen: right)
        XCTAssertEqual("outlook=\(ParityRig.describe(outlook)) "
                       + rig.fingerprint(trees: [(1, left), (2, right)]), "outlook=fits setters=15 batches=[301:948x1064,302:948x1064 | 303:796x528,304:1100x1064,305:796x528] frames=[301:8,8,948x1064 302:964,8,948x1064 303:3036,544,796x528 304:1928,8,1100x1064 305:3036,8,796x528] trees=[ws1:(0.5000 Ha 301 302) last=1920x1080 ws2:(0.5798 Ha 304 (0.5000 Va 305 303)) last=1920x1080] floors=[304:1100x0/observed]")
    }

    /// moveToWorkspace to a hidden workspace: parked, the source retiled,
    /// and the switch's reveal lays the destination out with it
    func testMoveToAHiddenWorkspaceThenReveal() {
        let rig = ParityRig(screens: [ParityScreen(x: 0, width: 1920, height: 1080)], listed: true)
        let a = rig.window(311), b = rig.window(312), c = rig.window(313)
        let f = rig.window(314), g = rig.window(315)
        rig.observe(f, CGSize(width: 1100, height: 0))
        rig.engine.tileWindows([f, g], onWorkspace: 3, screen: rig.screen)
        rig.park([f, g])
        rig.engine.tileWindows([a, b, c], onWorkspace: 1, screen: rig.screen)
        rig.app.reset()
        let outlook = rig.engine.admissionOutlook(c, onWorkspace: 3, screen: rig.screen)
        rig.engine.removeWindowMembershipOnly(c, fromWorkspace: 1)
        rig.park([c])
        rig.engine.tileWindows([a, b], onWorkspace: 1, screen: rig.screen)
        let moved = rig.fingerprint(trees: [(1, rig.screen), (3, rig.screen)])
        // the switch to 3
        rig.park([a, b])
        rig.app.reset()
        rig.engine.tileWindows([f, g, c], onWorkspace: 3, screen: rig.screen)
        XCTAssertEqual("outlook=\(ParityRig.describe(outlook)) " + moved, "outlook=fits setters=6 batches=[311:948x1064,312:948x1064] frames=[311:8,8,948x1064 312:964,8,948x1064 313:1919,1079,948x528 314:1919,1079,1100x1064 315:1919,1079,796x1064] trees=[ws1:(0.5000 Ha 311 312) last=1920x1080 ws3:(0.5798 Ha 314 315) last=1920x1080] floors=[314:1100x0/observed]")
        XCTAssertEqual(rig.fingerprint(trees: [(1, rig.screen), (3, rig.screen)]), "setters=10 batches=[ | 314:1100x1064 | 315:796x528 | 313:796x528 | 313:796x528] frames=[311:1919,1079,948x1064 312:1919,1079,948x1064 313:1116,544,796x528 314:8,8,1100x1064 315:1116,8,796x528] trees=[ws1:(0.5000 Ha 311 312) last=1920x1080 ws3:(0.5798 Ha 314 (0.5000 Va 315 313)) last=1920x1080] floors=[314:1100x0/observed]")
    }

    /// moveToWorkspace with follow to a hidden workspace: no park and no
    /// source retile, the switch reveals the destination with the window
    /// where it stands, and the source comes back on the way home
    func testMoveWithFollowToAHiddenWorkspace() {
        let rig = ParityRig(screens: [ParityScreen(x: 0, width: 1920, height: 1080)], listed: true)
        let a = rig.window(321), b = rig.window(322), c = rig.window(323)
        let f = rig.window(324), g = rig.window(325)
        rig.observe(f, CGSize(width: 1100, height: 0))
        rig.observe(a, CGSize(width: 0, height: 700))
        rig.engine.tileWindows([f, g], onWorkspace: 3, screen: rig.screen)
        rig.park([f, g])
        rig.engine.tileWindows([a, b, c], onWorkspace: 1, screen: rig.screen)
        rig.app.reset()
        let outlook = rig.engine.admissionOutlook(c, onWorkspace: 3, screen: rig.screen)
        rig.engine.removeWindowMembershipOnly(c, fromWorkspace: 1)
        // the switch to 3
        rig.park([a, b])
        rig.engine.tileWindows([f, g, c], onWorkspace: 3, screen: rig.screen)
        let followed = rig.fingerprint(trees: [(1, rig.screen), (3, rig.screen)])
        // and back to 1
        rig.park([f, g, c])
        rig.app.reset()
        rig.engine.tileWindows([a, b], onWorkspace: 1, screen: rig.screen)
        XCTAssertEqual("outlook=\(ParityRig.describe(outlook)) " + followed, "outlook=fits setters=9 batches=[ | 324:1100x1064 | 323:796x528,325:796x528] frames=[321:1919,1079,948x1064 322:1919,1079,948x528 323:1116,544,796x528 324:8,8,1100x1064 325:1116,8,796x528] trees=[ws1:(0.5000 Ha 321 322) last=1920x1080 ws3:(0.5798 Ha 324 (0.5000 Va 325 323)) last=1920x1080] floors=[321:0x700/observed 324:1100x0/observed]")
        XCTAssertEqual(rig.fingerprint(trees: [(1, rig.screen), (3, rig.screen)]), "setters=6 batches=[ | 321:948x1064 | 322:948x1064] frames=[321:8,8,948x1064 322:964,8,948x1064 323:1919,1079,796x528 324:1919,1079,1100x1064 325:1919,1079,796x528] trees=[ws1:(0.5000 Ha 321 322) last=1920x1080 ws3:(0.5798 Ha 324 (0.5000 Va 325 323)) last=1920x1080] floors=[321:0x700/observed 324:1100x0/observed]")
    }

    /// moveWindows with two windows for a visible workspace on another
    /// monitor: the destination is laid out for its projected members
    /// first, then the sources leave and every visible space is retiled
    func testBatchMoveToAVisibleWorkspaceOnAnotherMonitor() {
        let left = ParityScreen(x: 0, width: 1920, height: 1080)
        let right = ParityScreen(x: 1920, width: 1920, height: 1080)
        let rig = ParityRig(screens: [left, right], listed: true)
        let a = rig.window(331), b = rig.window(332), c = rig.window(333), d = rig.window(334)
        let e = rig.window(335)
        rig.observe(a, CGSize(width: 1100, height: 0))
        rig.observe(e, CGSize(width: 0, height: 600))
        rig.engine.tileWindows([a, b, c, d], onWorkspace: 1, screen: left)
        rig.engine.tileWindows([e], onWorkspace: 2, screen: right)
        rig.app.reset()
        let outlook = rig.engine.projectedAdmissionOutlook([c, d, e], incoming: [333, 334],
                                                           onWorkspace: 2, screen: right)
        let layout = rig.engine.tileWindows([c, d, e], onWorkspace: 2, screen: right,
                                            alsoRestoringWithin: rig.engine.displayManager.cgRect(for: left))
        let destination = rig.fingerprint(trees: [(1, left), (2, right)])
        rig.engine.removeWindowMembershipOnly(c, fromWorkspace: 1)
        rig.engine.removeWindowMembershipOnly(d, fromWorkspace: 1)
        rig.app.reset()
        rig.engine.tileWindows([a, b], onWorkspace: 1, screen: left)
        rig.engine.tileWindows([c, d, e], onWorkspace: 2, screen: right)
        XCTAssertEqual("outlook=\(ParityRig.describe(outlook)) published=\(layout.published) "
                       + destination, "outlook=fits published=true setters=11 batches=[333:948x528,334:948x528,335:948x1064] frames=[331:8,8,1100x1064 332:1116,8,796x528 333:2884,8,948x528 334:2884,544,948x528 335:1928,8,948x1064] trees=[ws1:(0.5798 Ha 331 (0.5000 Va 332 (0.5000 Ha 333 334))) last=1920x1080 ws2:(0.5000 Ha 335 (0.5000 Va 333 334)) last=1920x1080] floors=[331:1100x0/observed 335:0x600/observed]")
        XCTAssertEqual(rig.fingerprint(trees: [(1, left), (2, right)]), "setters=6 batches=[331:1100x1064,332:796x1064] frames=[331:8,8,1100x1064 332:1116,8,796x1064 333:2884,8,948x528 334:2884,544,948x528 335:1928,8,948x1064] trees=[ws1:(0.5798 Ha 331 332) last=1920x1080 ws2:(0.5000 Ha 335 (0.5000 Va 333 334)) last=1920x1080] floors=[331:1100x0/observed 335:0x600/observed]")
    }

    // MARK: - float to tile, maximize

    /// [A|B] whose ratio A's 1100 floor moved: a floater tiled by hand goes
    /// in by smart insert on the live ratios (B7)
    func testFloatToTileIntoATreeAFloorShaped() {
        let rig = ParityRig(screens: [ParityScreen(x: 0, width: 1920, height: 1080)], listed: true)
        let a = rig.window(401), b = rig.window(402), c = rig.window(403)
        rig.observe(a, CGSize(width: 1100, height: 0))
        rig.engine.tileWindows([a, b], onWorkspace: 1, screen: rig.screen)
        rig.app.reset()
        let result = rig.engine.forceInsertWindow(c, toWorkspace: 1, on: rig.screen)
        XCTAssertEqual("\(result) " + rig.fingerprint(), "inserted setters=9 batches=[401:1100x1064,402:796x528,403:796x528] frames=[401:8,8,1100x1064 402:1116,8,796x528 403:1116,544,796x528] tree=(0.5798 Ha 401 (0.5000 Va 402 403)) last=1920x1080 floors=[401:1100x0/observed]")
    }

    func testMaximizeThenEndMaximize() {
        let rig = ParityRig(screens: [ParityScreen(x: 0, width: 1920, height: 1080)], listed: true)
        let windows = [rig.window(411), rig.window(412), rig.window(413)]
        rig.observe(windows[0], CGSize(width: 1100, height: 0))
        rig.engine.tileWindows(windows, onWorkspace: 1, screen: rig.screen)
        rig.app.reset()
        let result = rig.engine.maximize(windows[1], onWorkspace: 1, screen: rig.screen)
        let maximized = "\(result) " + rig.fingerprint()
        // a pass while it fills the screen
        rig.app.reset()
        rig.engine.tileWindows(windows, onWorkspace: 1, screen: rig.screen)
        let pass = rig.fingerprint()
        rig.app.reset()
        let ended = rig.engine.endMaximize(onWorkspace: 1, screen: rig.screen)
        XCTAssertEqual(maximized, "maximized setters=4 batches=[412:1904x1064] frames=[411:8,8,1100x1064 412:8,8,1904x1064 413:1116,544,796x528] tree=(0.5798 Ha 411 (0.5000 Va 412 413)) last=1920x1080 floors=[411:1100x0/observed]")
        XCTAssertEqual(pass, "setters=0 batches=[] frames=[411:8,8,1100x1064 412:8,8,1904x1064 413:1116,544,796x528] tree=(0.5798 Ha 411 (0.5000 Va 412 413)) last=1920x1080 floors=[411:1100x0/observed]")
        XCTAssertEqual("ended=\(ended) " + rig.fingerprint(), "ended=true setters=9 batches=[411:1100x1064,412:796x528,413:796x528] frames=[411:8,8,1100x1064 412:1116,8,796x528 413:1116,544,796x528] tree=(0.5798 Ha 411 (0.5000 Va 412 413)) last=1920x1080 floors=[411:1100x0/observed]")
    }

    // MARK: - tiled drags

    func testDragSwapInOneTree() {
        let rig = ParityRig(screens: [ParityScreen(x: 0, width: 1920, height: 1080)], listed: true)
        let windows = [rig.window(501), rig.window(502), rig.window(503)]
        rig.observe(windows[0], CGSize(width: 1100, height: 0))
        rig.engine.tileWindows(windows, onWorkspace: 1, screen: rig.screen)
        let outcome = rig.drag(501, by: CGSize(width: 900, height: 400), mode: .swap(targetID: 503))
        XCTAssertEqual(outcome + " " + rig.fingerprint(), "committed setters=9 batches=[501:1100x528,502:1100x528,503:796x1064] frames=[501:812,544,1100x528 502:812,8,1100x528 503:8,8,796x1064] tree=(0.4202 Ha 503 (0.5000 Va 502 501)) last=1920x1080 floors=[501:1100x0/observed]")
    }

    /// 1 and 3 seeded 420 high, 1 dropped under 3 on a 1200x800 screen: no
    /// ratio holds both, so next refuses with noRoom (B3)
    func testDragDropRefusedBySeededFloors() {
        let rig = ParityRig(screens: [ParityScreen(x: 0, width: 1200, height: 800)], listed: true)
        let windows = [rig.window(511), rig.window(512), rig.window(513)]
        rig.engine.tileWindows(windows, onWorkspace: 1, screen: rig.screen)
        rig.seed(windows[0], CGSize(width: 0, height: 420))
        rig.seed(windows[2], CGSize(width: 0, height: 420))
        let before = rig.fingerprint()
        let outcome = rig.drag(511, by: CGSize(width: 700, height: 300),
                               mode: .insert(targetID: 513, edge: .bottom))
        XCTAssertEqual(before, "setters=10 batches=[511:588x784,512:588x388,513:588x388] frames=[511:8,8,588x784 512:604,8,588x388 513:604,404,588x388] tree=(0.5000 Ha 511 (0.5000 Va 512 513)) last=1200x800 floors=[511:0x420/seeded 513:0x420/seeded]")
        XCTAssertEqual(outcome + " " + rig.fingerprint(), "rejectedRestored(preflight(HyprMac.TiledDragRejection.noRoom)) setters=9 batches=[511:588x784,512:588x388,513:588x388] frames=[511:8,8,588x784 512:604,8,588x388 513:604,404,588x388] tree=(0.5000 Ha 511 (0.5000 Va 512 513)) last=1200x800 floors=[511:0x420/seeded 513:0x420/seeded]")
    }

    /// 1 seeded 230 high, dropped under 3: next moves the new split for it
    /// (B4)
    func testDragDropSteersTheRatioForASeededFloor() {
        let rig = ParityRig(screens: [ParityScreen(x: 0, width: 1200, height: 800)], listed: true)
        let windows = [rig.window(521), rig.window(522), rig.window(523)]
        rig.engine.tileWindows(windows, onWorkspace: 1, screen: rig.screen)
        rig.seed(windows[0], CGSize(width: 0, height: 230))
        let outcome = rig.drag(521, by: CGSize(width: 700, height: 300),
                               mode: .insert(targetID: 523, edge: .bottom))
        XCTAssertEqual(outcome + " " + rig.fingerprint(), "committed setters=9 batches=[521:1184x230,522:1184x388,523:1184x150] frames=[521:8,562,1184x230 522:8,8,1184x388 523:8,404,1184x150] tree=(0.5000 Va 522 (0.3969 V 523 521)) last=1200x800 floors=[521:0x230/seeded]")
    }

    /// 2's observed 1012 wide swaps into 1's column: the most the 0.85
    /// ratio gives is 1000, 12 short, inside the drop's 20 pt margin, so
    /// next writes it. the app takes the 1000
    func testDragDropJustShortOfAnObservedFloor() {
        let rig = ParityRig(screens: [ParityScreen(x: 0, width: 1200, height: 800)], listed: true)
        let windows = [rig.window(531), rig.window(532), rig.window(533)]
        rig.engine.tileWindows(windows, onWorkspace: 1, screen: rig.screen)
        rig.observe(windows[1], CGSize(width: 1012, height: 0))
        let outcome = rig.drag(532, by: CGSize(width: -500, height: 200), mode: .swap(targetID: 531))
        XCTAssertEqual(outcome + " " + rig.fingerprint(), "committed setters=9 batches=[531:174x388,532:1002x784,533:174x388] frames=[531:1018,8,174x388 532:8,8,1002x784 533:1018,404,174x388] tree=(0.8500 Ha 532 (0.5000 Va 531 533)) last=1200x800 floors=[532:1012x0/observed]")
    }

    /// 1's right edge dragged to 700 wide leaves 2 at 476, under its 500
    /// floor: next refuses with noRoom and puts 1 back
    func testDragResizeAcrossAnObservedFloor() {
        let rig = ParityRig(screens: [ParityScreen(x: 0, width: 1200, height: 800)], listed: true)
        let a = rig.window(541), b = rig.window(542)
        rig.engine.tileWindows([a, b], onWorkspace: 1, screen: rig.screen)
        rig.refuse(b, CGSize(width: 500, height: 0))
        let outcome = rig.drag(541, resizeTo: CGSize(width: 700, height: 784), mode: nil)
        XCTAssertEqual(outcome + " " + rig.fingerprint(), "rejectedRestored(preflight(HyprMac.TiledDragRejection.noRoom)) setters=6 batches=[541:588x784,542:588x784] frames=[541:8,8,588x784 542:604,8,588x784] tree=(0.5000 Ha 541 542) last=1200x800 floors=[542:500x0/observed]")
    }

    // MARK: - floors, recovery floats, restores and snapshots, as next

    /// 3's learned floor is 7 pt over its 788 slot: outside the fit's 5 pt
    /// slack, inside the 10 pt lowering delta. the press retests and 3
    /// takes the slot, and the floor stays. the next retile pre-shapes the
    /// slot for it again
    func testARetestKeepsAFloorFiveToTenPointsStaleAndARetileWidensTheSlot() {
        let rig = ParityRig(screens: [ParityScreen(x: 0, width: 1600, height: 1000)], listed: true)
        let a = rig.window(601), b = rig.window(602), c = rig.window(603)
        rig.engine.tileWindows([a, b], onWorkspace: 1, screen: rig.screen)
        rig.observe(c, CGSize(width: 795, height: 0))
        let before = ParityRig.describe(rig.engine.admissionOutlook(c, onWorkspace: 1, screen: rig.screen))
        rig.app.reset()
        let retest = rig.engine.revalidateAdmission([a, b, c], incoming: [603], onWorkspace: 1, screen: rig.screen)
        let pressed = "published=\(retest.published) " + rig.fingerprint()
        let after = ParityRig.describe(rig.engine.admissionOutlook(c, onWorkspace: 1, screen: rig.screen))
        rig.app.reset()
        rig.engine.tileWindows([a, b, c], onWorkspace: 1, screen: rig.screen)
        XCTAssertEqual("before=\(before) after=\(after)", "before=revalidatable after=revalidatable")
        XCTAssertEqual(pressed, "published=true setters=9 batches=[601:788x984,602:788x488,603:788x488] frames=[601:8,8,788x984 602:804,8,788x488 603:804,504,788x488] tree=(0.5000 Ha 601 (0.5000 Va 602 603)) last=1600x1000 floors=[603:795x0/observed]")
        XCTAssertEqual(rig.fingerprint(), "setters=9 batches=[601:781x984,602:795x488,603:795x488] frames=[601:8,8,781x984 602:797,8,795x488 603:797,504,795x488] tree=(0.4956 Ha 601 (0.5000 Va 602 603)) last=1600x1000 floors=[603:795x0/observed]")
    }

    /// a newcomer that turns out to have one fixed size floats at the
    /// recovery's turn with no retry and no rule prompt reason. the move
    /// onto its screen first is for fit drops only, which the branch's
    /// AdmissionRecoveryTests pin with its own seams
    func testAFixedSizeNewcomerFloatsWhereItStands() {
        let screen = ParityScreen(x: 0, width: 1920, height: 1080)
        let window = makeWindow(id: 611)
        let recovery = AdmissionRecovery()
        var scheduled: [() -> Void] = []
        var log: [String] = []
        recovery.schedule = { _, body in scheduled.append(body) }
        recovery.liveWindow = { $0 == 611 ? window : nil }
        recovery.workspaceFor = { $0 == 611 ? 2 : nil }
        recovery.homeScreenForWorkspace = { _ in screen }
        recovery.isWorkspaceVisible = { _ in true }
        recovery.isReadable = { _ in true }
        recovery.isResizable = { _ in false }
        recovery.attempt = { _, _, bypass, _ in
            log.append("attempt \(bypass.keys.sorted())")
            return AdmissionRecovery.AttemptResult(failure: .geometryMismatch(611))
        }
        recovery.floatInPlace = { window, reason in log.append("float \(window.windowID) \(reason)") }
        recovery.note(TilingEngine.AdmissionResult(workspace: 2, screen: screen, generation: 7,
                                                   insertedIDs: [611], publishedIDs: [612],
                                                   failure: .geometryMismatch(612), restoredIDs: [612],
                                                   refusedIDs: []))
        scheduled.forEach { $0() }
        XCTAssertEqual(log, ["float 611 declares one fixed size"])
        XCTAssertTrue(recovery.pendingWindowIDs.isEmpty)
    }

    /// the restored shape is refused (1 never moves), and 5, a newcomer
    /// smart insert found no slot for, is left where it stands: the live
    /// tree stays and nothing goes to the admission recovery
    func testARefusedVisibleRestoreLeavesANewcomerWithNoSlotAsNext() {
        let restore = ParityRestoreRig()
        let rig = restore.rig
        // two splits deep: the grid fills it, so 5 finds no slot
        rig.engine.maxSplitsPerMonitor[rig.screen.localizedName] = 2
        let tiled = (621...624).map { restore.assign(CGWindowID($0), toWorkspace: 1) }
        rig.engine.tileWindows(tiled, onWorkspace: 1, screen: rig.screen)
        restore.assign(625, toWorkspace: 1)
        rig.app.frozen = [621]
        rig.app.reset()
        let column = { (top: CGWindowID, bottom: CGWindowID) in
            LayoutNode.split(override: .vertical, ratio: 0.5, userSet: false,
                             left: rig.leaf(top), right: rig.leaf(bottom))
        }
        let saved = LayoutNode.split(override: .horizontal, ratio: 0.5, userSet: false,
                                     left: column(624, 623), right: column(622, 621))
        let outcome = restore.restore(saved, workspace: 1)
        XCTAssertEqual("verdict=\(outcome.verdict) failures=\(outcome.shapeFailures)"
                       + " refused=\(outcome.refusedNewcomers) pending=\(restore.recovery.pendingWindowIDs.sorted())",
                       "verdict=failed failures=[1: HyprMac.LayoutRestoreOutcome.ShapeFailure.rejected(Optional(HyprMac.FrameSizingFailure.geometryMismatch(621)))] refused=[:] pending=[]")
        XCTAssertEqual(rig.fingerprint(), "setters=24 batches=[621:948x528,622:948x528,623:948x528,624:948x528 | 621:948x528,622:948x528,623:948x528,624:948x528] frames=[621:8,8,948x528 622:964,8,948x528 623:964,544,948x528 624:8,544,948x528 625:60,50,520x380] tree=(0.5000 Ha (0.5000 Va 621 624) (0.5000 Va 622 623)) last=1920x1080 floors=[]")
    }

    /// a display with an empty name gives a key like ":1920x1080". a save
    /// under it, manual or automatic, is kept and read back, as next
    func testASnapshotUnderADisplayWithNoNameSavesAndRestores() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("hyprmac-parity-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let key = LayoutSnapshotStore.displayKey(screens: [ParityScreen(x: 0, width: 1920, height: 1080, name: ""),
                                                           ParityScreen(x: 1920, width: 1512, height: 982, name: "Built-in")])
        let layout = [WorkspaceLayout(workspace: 1, root: .split(override: nil, ratio: 0.6, userSet: true,
                                                                left: .leaf(SavedWindowRef(bundleID: "app.631", title: "")),
                                                                right: .leaf(SavedWindowRef(bundleID: "app.632", title: ""))))]
        let store = LayoutSnapshotStore(fileURL: url)
        let auto = try store.save(displayKey: key, workspaces: layout, manual: false)
        let manual = try store.save(displayKey: key, workspaces: layout, manual: true)
        let reloaded = LayoutSnapshotStore(fileURL: url).snapshot(for: key)
        XCTAssertEqual("key=\(key) auto=\(auto) manual=\(manual) read=\(store.snapshot(for: key)?.workspaces == layout)"
                       + " reloaded=\(reloaded?.workspaces == layout) isManual=\(reloaded?.isManual == true)",
                       "key=:1920x1080|Built-in:1512x982 auto=true manual=true read=true reloaded=true isManual=true")
    }

    /// unplugging the desk moves its workspaces to the laptop. ws2 already
    /// lived on the laptop, hidden, with a user ratio: its tree stays as
    /// it was, and nothing is written
    func testUnplugLeavesAHiddenFittingTreeOnTheKeptScreenUnchanged() {
        let laptop = ParityScreen(x: 4000, width: 1512, height: 982)
        let desk = ParityScreen(x: 0, width: 2560, height: 1440)
        let rig = ParityRig(screens: [desk, laptop])
        let one = [rig.window(641), rig.window(642)]
        let two = [rig.window(643), rig.window(644), rig.window(645)]
        let three = [rig.window(646), rig.window(647)]
        rig.engine.tileWindows(one, onWorkspace: 1, screen: desk)
        rig.engine.tileWindows(two, onWorkspace: 2, screen: laptop)
        rig.engine.tileWindows(three, onWorkspace: 3, screen: desk)
        rig.observe(two[0], CGSize(width: 600, height: 0))
        rig.engine.existingTree(forWorkspace: 2, screen: laptop)?.root.splitRatio = 0.55
        rig.engine.existingTree(forWorkspace: 2, screen: laptop)?.root.userSetRatio = true
        rig.park(two + three)
        let kept = rig.tree(2, laptop)
        rig.screens = [laptop]
        rig.app.reset()
        rig.engine.handleDisplayChange(currentScreens: [laptop], homeScreenForWorkspace: { _ in laptop })
        XCTAssertEqual(rig.tree(2, laptop), kept)
        XCTAssertEqual(rig.fingerprint(trees: [(1, laptop), (2, laptop), (3, laptop)]), "setters=0 batches=[] frames=[641:8,-1432,1268x1424 642:1284,-1432,1268x1424 643:5511,-1,744x966 644:5511,-1,744x479 645:5511,-1,744x479 646:5511,-1,1268x1424 647:5511,-1,1268x1424] trees=[ws1:(0.5000 Ha 641 642) last=1512x982 ws2:(0.5500 Ha u 643 (0.5000 Va 644 645)) last=1512x982 ws3:(0.5000 Ha 646 647) last=1512x982] floors=[643:600x0/observed]")
    }

    // MARK: - a user ratio next's adjusted pass settles

    /// a hidden restore of a hand-set 0.3 split under A's 700 floor. the
    /// pre-shape keeps the user ratio, the reveal is refused, and next's
    /// adjusted pass gives the ratio way
    func testAHiddenRestoreWhoseUserRatioTheAdjustedPassMoves() {
        let rig = ParityRig(screens: [ParityScreen(x: 0, width: 1920, height: 1080)])
        let a = rig.window(901), b = rig.window(902)
        rig.refuse(a, CGSize(width: 700, height: 0))
        let saved = LayoutNode.split(override: .horizontal, ratio: 0.3, userSet: true,
                                     left: rig.leaf(901), right: rig.leaf(902))
        rig.park([a, b])
        let outcome = rig.engine.rebuildTree(forWorkspace: 1, screen: rig.screen, from: saved,
                                             windows: [a, b], applyFrames: false, resolve: rig.resolve)
        let published = rig.tree(1, rig.screen)
        rig.app.reset()
        rig.engine.tileWindows([a, b], onWorkspace: 1, screen: rig.screen)
        XCTAssertEqual("outcome=\(outcome) published=\(published) " + rig.fingerprint(), "outcome=rebuilt(inserted: 0, refusedNewcomers: []) published=(0.3000 H u 901 902) last=nil setters=12 batches=[ | 901:567x1064 | 902:1329x1064 | 901:700x1064,902:1196x1064] frames=[901:8,-1072,700x1064 902:716,-1072,1196x1064] tree=(0.3697 H u 901 902) last=1920x1080 floors=[901:700x0/observed]")
    }

    /// the same user ratio on a visible restore of three windows
    func testAVisibleRestoreWhoseUserRatioTheAdjustedPassMoves() {
        let rig = ParityRig(screens: [ParityScreen(x: 0, width: 1920, height: 1080)])
        let a = rig.window(921), b = rig.window(922), c = rig.window(923)
        rig.refuse(a, CGSize(width: 700, height: 0))
        let saved = LayoutNode.split(override: .horizontal, ratio: 0.3, userSet: true,
                                     left: rig.leaf(921),
                                     right: .split(override: nil, ratio: 0.5, userSet: false,
                                                   left: rig.leaf(922), right: rig.leaf(923)))
        let outcome = rig.engine.rebuildTree(forWorkspace: 1, screen: rig.screen, from: saved,
                                             windows: [a, b, c], applyFrames: true, resolve: rig.resolve)
        XCTAssertEqual("outcome=\(outcome) " + rig.fingerprint(), "outcome=rebuilt(inserted: 0, refusedNewcomers: []) setters=18 batches=[921:567x1064,922:660x1064,923:660x1064 | 921:700x1064,922:594x1064,923:594x1064] frames=[921:8,-1072,700x1064 922:716,-1072,594x1064 923:1318,-1072,594x1064] tree=(0.3697 H u 921 (0.5000 922 923)) last=nil floors=[921:700x0/observed]")
    }

    /// a split resized by keyboard on a 2560 desk, then unplugged to the
    /// laptop with A's 800 floor known. the reveal writes next's pre-shape,
    /// is refused, and the adjusted pass moves the user ratio
    func testAnUnplugWhoseUserRatioTheAdjustedPassMoves() {
        let big = ParityScreen(x: 0, width: 2560, height: 1440)
        let laptop = ParityScreen(x: 3000, width: 1512, height: 982)
        let rig = ParityRig(screens: [big, laptop], listed: true)
        let a = rig.window(931), b = rig.window(932)
        rig.engine.tileWindows([a, b], onWorkspace: 1, screen: big)
        for _ in 0..<3 { _ = rig.engine.resizeInDirection(b, direction: .left, onWorkspace: 1, screen: big) }
        rig.refuse(a, CGSize(width: 800, height: 0))
        let before = rig.tree(1, big)
        rig.screens = [laptop]
        rig.engine.displayManager.refresh()
        rig.engine.handleDisplayChange(currentScreens: [laptop], homeScreenForWorkspace: { _ in laptop })
        let published = rig.tree(1, laptop)
        rig.park([a, b])
        rig.app.reset()
        rig.engine.tileWindows([a, b], onWorkspace: 1, screen: laptop)
        XCTAssertEqual("before=\(before) published=\(published) " + rig.fingerprint(screen: laptop), "before=(0.3500 Ha u 931 932) last=2560x1440 published=(0.3500 Ha u 931 932) last=1512x982 setters=14 batches=[ | 931:520x966 | 931:520x966 | 932:968x966 | 932:968x966 | 931:800x966,932:688x966] frames=[931:3008,8,800x966 932:3816,8,688x966] tree=(0.5374 Ha u 931 932) last=1512x982 floors=[931:800x0/observed]")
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

    /// `listed`: the display manager lists the screens, as a live one does.
    /// a drag needs that to find its screen. the older tests keep the empty
    /// list they were pinned with
    init(screens: [NSScreen], listed: Bool = false) {
        self.screens = screens
        var source: (() -> [NSScreen])?
        let app = self.app
        engine = TilingEngine(displayManager: DisplayManager(screenSource: { source?() ?? [] }),
                              frameSizingIOFactory: { _, generation in app.io(generation) })
        source = { [unowned self] in self.screens }
        if listed { engine.displayManager.refresh() }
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

    /// a guess from the window's AX minimum, not something the app refused
    func seed(_ window: HyprWindow, _ size: CGSize) {
        window.observedMinSize = size
        window.minSizeProvenance = .seeded
        engine.primeMinimumSizes([window])
    }

    /// observed, and the app really refuses below it
    func refuse(_ window: HyprWindow, _ size: CGSize) {
        app.floors[window.windowID] = size
        observe(window, size)
    }

    /// a press on `id`, the window moved by `offset` or resized to `size`,
    /// and the release with `mode`
    func drag(_ id: CGWindowID, by offset: CGSize = .zero, resizeTo size: CGSize? = nil,
              mode: TiledDragMode?) -> String {
        let captured = engine.captureTiledDrag(draggedID: id, workspace: 1, screen: screen, floatingIDs: [])
        guard case let .captured(snapshot) = captured else { return "not captured \(captured)" }
        app.frames[id]?.origin.x += offset.width
        app.frames[id]?.origin.y += offset.height
        if let size { app.frames[id]?.size = size }
        app.reset()
        let outcome = engine.dropTiledDrag(snapshot, mode: mode, currentLocation: { [unowned self] in
            (1, self.screen, [])
        })
        return Self.describe(outcome)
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

    /// the same line with several trees, each by workspace
    func fingerprint(trees keys: [(Int, NSScreen)]) -> String {
        let line = fingerprint()
        guard let treeStart = line.range(of: " tree="), let floorStart = line.range(of: " floors=") else { return line }
        let trees = keys.map { "ws\($0.0):" + tree($0.0, $0.1) }.joined(separator: " ")
        return String(line[..<treeStart.lowerBound]) + " trees=[" + trees + "]" + String(line[floorStart.lowerBound...])
    }

    static func describe(_ outcome: TilingEngine.LayoutApplicationOutcome?) -> String {
        guard let outcome else { return "nil" }
        if case .accepted = outcome { return "accepted" }
        if case let .rejectedRestored(reason, _, _) = outcome { return "rejectedRestored(\(reason))" }
        if case let .degraded(reason, restoration, attempted, _, _) = outcome {
            return "degraded(\(reason), \(restoration.map { "\($0)" } ?? "nil"), attempted=\(attempted))"
        }
        return "other"
    }

    static func describe(_ outlook: TilingEngine.AdmissionOutlook) -> String {
        switch outlook {
        case .fits: return "fits"
        case .revalidatable: return "revalidatable"
        case .refused: return "refused"
        }
    }

    static func describe(_ outcome: TiledDragDropOutcome) -> String {
        switch outcome {
        case .ignored: return "ignored"
        case .committed: return "committed"
        case let .rejectedRestored(reason, _): return "rejectedRestored(\(reason))"
        case let .degraded(reason, restoration, _, _):
            return "degraded(\(reason.map { "\($0)" } ?? "nil"), \(restoration.map { "\($0)" } ?? "nil"))"
        case .superseded: return "superseded"
        case let .acrossTrees(inner, _): return "acrossTrees(\(describe(inner)))"
        }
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

/// A layout restore on a ParityRig's engine: the workspace manager, the
/// orchestrator and the admission recovery a restore runs through, with
/// the recovery's timers held.
private final class ParityRestoreRig {
    let rig = ParityRig(screens: [ParityScreen(x: 0, width: 1920, height: 1080)], listed: true)
    let workspaceManager: WorkspaceManager
    let cache = WindowStateCache()
    let orchestrator: WorkspaceOrchestrator
    let recovery = AdmissionRecovery()
    private var assigned: [HyprWindow] = []

    init() {
        let displayManager = rig.engine.displayManager
        workspaceManager = WorkspaceManager(displayManager: displayManager)
        workspaceManager.initializeMonitors()
        let focusBorder = FocusBorder()
        let revalidation = MinimaRevalidation()
        orchestrator = WorkspaceOrchestrator(
            workspaceManager: workspaceManager, tilingEngine: rig.engine,
            accessibility: AccessibilityManager(), displayManager: displayManager,
            cursorManager: CursorManager(), stateCache: cache,
            focusController: FocusStateController(focusBorder: focusBorder), focusBorder: focusBorder,
            dimmingOverlay: DimmingOverlay(), suppressions: SuppressionRegistry(), revalidation: revalidation)
        revalidation.workspaceFor = { [workspaceManager] in workspaceManager.workspaceFor($0) }
        recovery.schedule = { _, _ in }
        orchestrator.allWindows = { [unowned self] in assigned }
        orchestrator.tileAllVisibleSpaces = { _ in }
    }

    @discardableResult
    func assign(_ id: CGWindowID, toWorkspace workspace: Int) -> HyprWindow {
        let window = rig.window(id)
        cache.cachedWindows[id] = window
        workspaceManager.assignWindow(id, toWorkspace: workspace)
        assigned.append(window)
        return window
    }

    func restore(_ root: LayoutNode, workspace: Int) -> LayoutRestoreOutcome {
        let restorer = LayoutRestorer(engine: rig.engine, orchestrator: orchestrator,
                                      workspaceManager: workspaceManager, stateCache: cache,
                                      recovery: recovery, isScratchpad: { _ in false },
                                      ref: { SavedWindowRef(bundleID: "app.\($0.windowID)", title: "") })
        let snapshot = LayoutSnapshot(schemaVersion: LayoutSnapshot.currentSchemaVersion, displayKey: "parity",
                                      timestamp: Date(), isManual: true,
                                      workspaces: [WorkspaceLayout(workspace: workspace, root: root)])
        return restorer.restore(snapshot, windows: assigned)
    }
}

/// Windows that will not shrink below `floors`. A batch is the writes
/// between two reads.
private final class ParityApp {
    var frames: [CGWindowID: CGRect] = [:]
    var floors: [CGWindowID: CGSize] = [:]
    var failNextSizeWriteID: CGWindowID?
    /// windows that answer every write and never move
    var frozen: Set<CGWindowID> = []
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
                if frozen.contains(id) { return .success }
                let floor = floors[id] ?? .zero
                var frame = frames[id] ?? .zero
                frame.size = CGSize(width: max(size.width, floor.width), height: max(size.height, floor.height))
                frames[id] = frame
                return .success
            },
            writePosition: { [self] id, position, _ in
                startBatchIfNeeded()
                setters += 1
                if frozen.contains(id) { return .success }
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
    /// nil keeps the synthetic name
    let name: String?

    init(x: CGFloat, width: CGFloat, height: CGFloat, name: String? = nil) {
        bounds = NSRect(x: x, y: 0, width: width, height: height)
        self.name = name
        super.init()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var frame: NSRect { bounds }
    override var visibleFrame: NSRect { bounds }
    override var localizedName: String { name ?? super.localizedName }
}
