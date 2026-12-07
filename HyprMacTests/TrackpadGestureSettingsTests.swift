import XCTest
@testable import HyprMac

final class TrackpadGestureSettingsTests: XCTestCase {
    private let builtIn = "com.apple.AppleMultitouchTrackpad"
    private let magic = "com.apple.driver.AppleBluetoothMultitouch.trackpad"

    private func read(_ prefs: [String: [String: Any]]) -> TrackpadGestureSettings {
        TrackpadGestureSettings.read { domain, key in prefs[domain]?[key] }
    }

    func testDefaultsAsOnAMacOS27MacBook() {
        // both domains as System Settings writes them, read from zachbook-pro
        let pane: [String: Any] = ["TrackpadThreeFingerDrag": 0, "TrackpadThreeFingerHorizSwipeGesture": 2,
                                   "TrackpadThreeFingerVertSwipeGesture": 2, "TrackpadFourFingerHorizSwipeGesture": 2]
        let settings = read([builtIn: pane, magic: pane])
        XCTAssertEqual(settings, .init(threeFingerDrag: false, threeFingerHorizontal: .fullScreenApps))
        XCTAssertNotNil(settings.note)
    }

    func testFullScreenAppsMovedToFourFingersHasNoNote() {
        let pane: [String: Any] = ["TrackpadThreeFingerHorizSwipeGesture": 0, "TrackpadFourFingerHorizSwipeGesture": 2]
        let settings = read([builtIn: pane, magic: pane])
        XCTAssertEqual(settings.threeFingerHorizontal, .off)
        XCTAssertFalse(settings.threeFingerDrag)
        XCTAssertNil(settings.note)
    }

    func testThreeFingerPagesIsAConflict() {
        let settings = read([builtIn: ["TrackpadThreeFingerHorizSwipeGesture": 1]])
        XCTAssertEqual(settings.threeFingerHorizontal, .pages)
        XCTAssertEqual(settings.note?.contains("pages"), true)
    }

    func testUnsetIsTheMacOSDefault() {
        XCTAssertEqual(read([:]), .init(threeFingerDrag: false, threeFingerHorizontal: .fullScreenApps))
    }

    func testThreeFingerDragInEitherDomainWins() {
        for domain in [builtIn, magic] {
            let settings = read([domain: ["TrackpadThreeFingerDrag": true, "TrackpadThreeFingerHorizSwipeGesture": 2]])
            XCTAssertTrue(settings.threeFingerDrag, domain)
            XCTAssertEqual(settings.threeFingerHorizontal, .off, "drag owns three fingers")
            XCTAssertEqual(settings.note?.contains("Three-finger drag"), true)
            XCTAssertEqual(settings.settingsURL.absoluteString.contains("Accessibility"), true)
        }
    }

    func testEitherDomainOnCountsForTheSwipe() {
        let settings = read([builtIn: ["TrackpadThreeFingerHorizSwipeGesture": 0],
                             magic: ["TrackpadThreeFingerHorizSwipeGesture": 2]])
        XCTAssertEqual(settings.threeFingerHorizontal, .fullScreenApps)
        XCTAssertEqual(settings.settingsURL.absoluteString.contains("Trackpad"), true)
    }

    func testWrongTypesAreIgnored() {
        let settings = read([builtIn: ["TrackpadThreeFingerDrag": "yes", "TrackpadThreeFingerHorizSwipeGesture": "2"],
                             magic: ["TrackpadThreeFingerHorizSwipeGesture": 0]])
        XCTAssertFalse(settings.threeFingerDrag)
        XCTAssertEqual(settings.threeFingerHorizontal, .off)
    }
}

// the one-time notice: once per kind, remembered, only while the swipe is on
final class SwipeConflictNoticePolicyTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suite = "SwipeConflictNoticePolicyTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private let drag = TrackpadGestureSettings(threeFingerDrag: true, threeFingerHorizontal: .off)
    private let fullScreen = TrackpadGestureSettings(threeFingerDrag: false, threeFingerHorizontal: .fullScreenApps)
    private let pages = TrackpadGestureSettings(threeFingerDrag: false, threeFingerHorizontal: .pages)
    private let clear = TrackpadGestureSettings(threeFingerDrag: false, threeFingerHorizontal: .off)

    func testTheKinds() {
        XCTAssertEqual(SwipeConflict(drag), .threeFingerDrag)
        XCTAssertEqual(SwipeConflict(fullScreen), .threeFingerSwipe)
        XCTAssertEqual(SwipeConflict(pages), .threeFingerSwipe)
        XCTAssertNil(SwipeConflict(clear))
    }

    func testOnlyWhileTheSwipeIsOnAndAConflictExists() {
        let policy = SwipeConflictNoticePolicy(defaults: defaults)
        XCTAssertNil(policy.conflictToShow(swipeOn: false, settings: fullScreen))
        XCTAssertNil(policy.conflictToShow(swipeOn: true, settings: clear))
        XCTAssertEqual(policy.conflictToShow(swipeOn: true, settings: fullScreen), .threeFingerSwipe)
    }

    func testOncePerKindAcrossLaunches() {
        let policy = SwipeConflictNoticePolicy(defaults: defaults)
        policy.markShown(.threeFingerSwipe)
        XCTAssertNil(policy.conflictToShow(swipeOn: true, settings: fullScreen))
        XCTAssertNil(policy.conflictToShow(swipeOn: true, settings: pages), "pages is the same kind")
        XCTAssertEqual(policy.conflictToShow(swipeOn: true, settings: drag), .threeFingerDrag)
        // a new launch reads the same record
        let relaunched = SwipeConflictNoticePolicy(defaults: defaults)
        XCTAssertNil(relaunched.conflictToShow(swipeOn: true, settings: fullScreen))
        relaunched.markShown(.threeFingerDrag)
        XCTAssertNil(SwipeConflictNoticePolicy(defaults: defaults).conflictToShow(swipeOn: true, settings: drag))
    }

    func testTheNoticeSaysWhatAndPointsAtTheFix() {
        XCTAssertTrue(drag.note?.contains("Three-finger drag") == true)
        XCTAssertEqual(drag.settingsButtonTitle, "Open Pointer Control Settings")
        XCTAssertTrue(drag.settingsURL.absoluteString.contains("Accessibility"))
        XCTAssertTrue(fullScreen.note?.contains("four fingers") == true)
        XCTAssertEqual(fullScreen.settingsButtonTitle, "Open Trackpad Settings")
        XCTAssertTrue(fullScreen.settingsURL.absoluteString.contains("Trackpad"))
    }
}
