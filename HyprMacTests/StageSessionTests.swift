import XCTest
@testable import HyprMac

// onboarding then the tutorial: which step comes next, and the focus
// indicator choice over its two config keys
final class StageSessionTests: XCTestCase {
    func testOnboardingStartsAtAccessOnlyWhileAccessIsMissing() {
        XCTAssertEqual(StageSession.onboarding(accessGranted: false).screen, .onboarding(.access))
        let granted = StageSession.onboarding(accessGranted: true)
        XCTAssertNotEqual(granted.screen, .onboarding(.access))
        XCTAssertTrue(granted.onboardingDone.contains(.access))
    }

    /// The Access step alone, with Keep floating windows in front as given.
    private func accessAlone(floatersInFront: Bool, granted: Bool) throws -> (StageSession, () -> Bool) {
        let (config, dir) = try tempConfig()
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        config.keepFloatingWindowsInFront = floatersInFront
        let access = ScreenRecordingAccess()
        access.inProcess = { granted }
        access.freshCheck = { $0(false) }
        let session = StageSession.accessOnly()
        session.config = config
        session.screenRecording = access
        var closed = false
        session.onClose = { closed = true }
        return (session, { closed })
    }

    func testAccessAloneOffersScreenRecordingOnlyWhenASettingUsesIt() throws {
        for (floaters, granted) in [(false, false), (true, true)] {
            let (session, isClosed) = try accessAlone(floatersInFront: floaters, granted: granted)
            session.nextOnboardingStep()
            XCTAssertNil(session.awaitingScreenRecording)
            XCTAssertTrue(isClosed())
        }
        let (session, isClosed) = try accessAlone(floatersInFront: true, granted: false)
        session.nextOnboardingStep()
        XCTAssertEqual(session.awaitingScreenRecording, false)
        XCTAssertFalse(isClosed())
        session.continuePastScreenRecording()
        XCTAssertTrue(isClosed(), "it is optional")
        XCTAssertEqual(session.screen, .onboarding(.access), "never on to steps that change settings")
    }

    func testAskingShowsThePromptOrTheListButNotBoth() {
        for prompts in [true, false] {
            let access = ScreenRecordingAccess()
            var windows: Set<CGWindowID> = [1], asked = 0, opened = 0, later: [() -> Void] = [], panels = 0
            access.systemWindows = { windows }
            access.request = { asked += 1; if prompts { windows.insert(2) } }
            access.showDragPanel = { opensList, _ in panels += 1; if opensList { opened += 1 } }
            access.schedule = { later.append($1) }
            access.ask()
            later.forEach { $0() }
            XCTAssertEqual(asked, 1)
            XCTAssertEqual(opened, prompts ? 0 : 1)
            access.ask()
            XCTAssertEqual(asked, 1, "again goes straight to the list")
            XCTAssertEqual(opened, prompts ? 1 : 2)
            XCTAssertEqual(panels, 2, "the icon to drag comes either way")
        }
    }

    func testTheSmallSetupWindowIsCenteredAndFitsTheScreen() {
        let visible = CGRect(x: -2560, y: 0, width: 2560, height: 1410)
        let frame = TutorialWindowController.compactFrame(in: visible)
        XCTAssertEqual(frame.size, TutorialWindowController.compactSize)
        XCTAssertEqual(frame.midX, visible.midX)
        XCTAssertEqual(frame.midY, visible.midY)
        let small = CGRect(x: 0, y: 40, width: 640, height: 480)
        XCTAssertEqual(TutorialWindowController.compactFrame(in: small), small)
    }

    func testBackNeverReturnsToAccess() {
        let session = StageSession.onboarding(accessGranted: false)
        XCTAssertFalse(session.canGoBack)
        session.nextOnboardingStep()
        session.previousOnboardingStep()
        session.previousOnboardingStep()
        XCTAssertNotEqual(session.screen, .onboarding(.access))
    }

    func testOnboardingRunsAccessThenHyprKeyThenMakeItYours() {
        let session = StageSession.onboarding(accessGranted: false)
        session.nextOnboardingStep()
        XCTAssertEqual(session.screen, .onboarding(.hyprKey))
        XCTAssertFalse(session.canGoBack)
        session.nextOnboardingStep()
        XCTAssertEqual(session.screen, .onboarding(.makeItYours))
        XCTAssertTrue(session.canGoBack)
        session.previousOnboardingStep()
        XCTAssertEqual(session.screen, .onboarding(.hyprKey))
        session.close()
    }

    func testEveryOfferedHyprKeyHasANote() {
        for key in HyprKey.pickerChoices {
            XCTAssertFalse(key.onboardingNote.isEmpty, "\(key)")
        }
    }

    private func tempConfig() throws -> (UserConfig, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = ConfigStore(localConfigURL: dir.appendingPathComponent("config.json"),
                                monitorConfigURL: dir.appendingPathComponent("monitors.json"),
                                iCloudRootURL: dir.appendingPathComponent("icloud"))
        return (UserConfig(store: store, iCloudSyncEnabled: false, showDockIcon: false, repairsOnLaunch: false), dir)
    }

    /// A session on a temp config and defaults, with Screen Recording as given.
    private func onboarding(granted: Bool, fresh: Bool = false) throws -> (StageSession, UserConfig, UserDefaults) {
        let (config, dir) = try tempConfig()
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let suite = "StageSessionTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let access = ScreenRecordingAccess()
        access.inProcess = { granted }
        access.freshCheck = { $0(fresh) }
        let session = StageSession.onboarding(accessGranted: true)
        session.config = config
        session.screenRecording = access
        session.resumeDefaults = defaults
        session.nextOnboardingStep()
        XCTAssertEqual(session.screen, .onboarding(.makeItYours))
        return (session, config, defaults)
    }

    func testTakingTheTutorialMovesToItsFirstLesson() throws {
        let (session, _, _) = try onboarding(granted: true)
        session.finishOnboarding(takeTutorial: true)
        XCTAssertEqual(session.screen, .tutorial(StageSession.builtLessons[0]))
        XCTAssertTrue(session.onboardingDone.contains(.makeItYours))
        session.close()
    }

    func testSkippingForNowClosesAndAReplayStartsTheTutorial() throws {
        var closed = false
        let (session, _, _) = try onboarding(granted: true)
        session.onClose = { closed = true }
        session.finishOnboarding(takeTutorial: false)
        XCTAssertTrue(closed)
        XCTAssertEqual(StageSession.tutorial().screen, .tutorial(.hyprKey))
    }

    // MARK: keep floating windows in front

    func testFloatersInFrontIsPreselectedAndWrittenWhenOnboardingEnds() throws {
        let (session, config, _) = try onboarding(granted: true)
        XCTAssertTrue(session.keepFloatersInFront, "preselected on")
        XCTAssertFalse(config.keepFloatingWindowsInFront, "not written while the step is open")
        session.finishOnboarding(takeTutorial: true)
        XCTAssertTrue(config.keepFloatingWindowsInFront)
        XCTAssertNil(session.awaitingScreenRecording, "granted: straight on")
        XCTAssertEqual(session.screen, .tutorial(StageSession.builtLessons[0]))
        session.close()
    }

    func testTurnedOffOnboardingJustMovesOn() throws {
        var closed = false
        let (session, config, _) = try onboarding(granted: false)
        session.onClose = { closed = true }
        session.keepFloatersInFront = false
        session.finishOnboarding(takeTutorial: false)
        XCTAssertFalse(config.keepFloatingWindowsInFront)
        XCTAssertNil(session.awaitingScreenRecording)
        XCTAssertTrue(closed)
    }

    // on without the grant: the step asks first, and a reopen on the way
    // lands in the tutorial that was picked
    func testOnWithoutTheGrantWaitsAndRemembersTheTutorial() throws {
        let (session, config, defaults) = try onboarding(granted: false)
        session.finishOnboarding(takeTutorial: true)
        XCTAssertTrue(config.keepFloatingWindowsInFront)
        XCTAssertEqual(session.awaitingScreenRecording, true)
        XCTAssertEqual(session.screen, .onboarding(.makeItYours))
        XCTAssertTrue(defaults.bool(forKey: AppDelegate.tutorialAfterReopenKey))

        session.continuePastScreenRecording()
        XCTAssertNil(session.awaitingScreenRecording)
        XCTAssertFalse(defaults.bool(forKey: AppDelegate.tutorialAfterReopenKey))
        XCTAssertEqual(session.screen, .tutorial(StageSession.builtLessons[0]))
        XCTAssertTrue(config.keepFloatingWindowsInFront, "going on without it keeps the switch on")
        session.close()
    }

    func testBackFromScreenRecordingReturnsToTheChoices() throws {
        let (session, _, defaults) = try onboarding(granted: false)
        session.finishOnboarding(takeTutorial: true)
        session.backFromScreenRecording()
        XCTAssertNil(session.awaitingScreenRecording)
        XCTAssertEqual(session.screen, .onboarding(.makeItYours))
        XCTAssertFalse(defaults.bool(forKey: AppDelegate.tutorialAfterReopenKey))
        XCTAssertFalse(session.onboardingDone.contains(.makeItYours))

        // skipping the tutorial never asks for it after a reopen
        session.finishOnboarding(takeTutorial: false)
        XCTAssertEqual(session.awaitingScreenRecording, false)
        XCTAssertFalse(defaults.bool(forKey: AppDelegate.tutorialAfterReopenKey))
    }

    func testFocusIndicatorChoiceRoundTripsThroughBothKeys() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ConfigStore(localConfigURL: dir.appendingPathComponent("config.json"),
                                monitorConfigURL: dir.appendingPathComponent("monitors.json"),
                                iCloudRootURL: dir.appendingPathComponent("icloud"))
        let config = UserConfig(store: store, iCloudSyncEnabled: false, showDockIcon: false, repairsOnLaunch: false)
        for choice in FocusIndicatorChoice.allCases {
            choice.apply(to: config)
            XCTAssertEqual(FocusIndicatorChoice(bracketStyle: config.focusBracketStyle,
                                                showBorder: config.showFocusBorder), choice)
        }
        FocusIndicatorChoice.cornersAndBorders.apply(to: config)
        XCTAssertEqual(config.focusBracketStyle, .rounded)
        XCTAssertTrue(config.showFocusBorder)
    }
}
