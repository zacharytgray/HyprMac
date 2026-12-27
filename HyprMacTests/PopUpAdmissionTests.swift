import Cocoa
import XCTest
@testable import HyprMac

// pop-ups: every real window on the normal layer floats, whoever owns it,
// and only standard windows tile: any of a regular app, and the resizable
// layer-0 ones of an app that is not regular (BetterTouchTool's settings). AX and CG facts go in as
// plain values, read on the macOS 15.7 hub: NSAlert and runModal Open and
// Save panels are AXDialog, modal, on layer 8 while their app is active and
// layer 0 when it isn't; a plain NSPanel is AXDialog on layer 0; a utility
// panel is AXFloatingWindow on layer 3; About This Mac is System
// Information running as a UI element, AXStandardWindow on layer 0.

final class PopUpAdmissionTests: XCTestCase {

    private typealias Filter = WindowAdmissionFilter

    private func cg(_ layer: Int = 0, alpha: CGFloat = 1, width: CGFloat = 420, height: CGFloat = 200)
        -> Filter.CGWindowFacts {
        .init(layer: layer, alpha: alpha, size: CGSize(width: width, height: height))
    }

    private func classify(role: String? = "AXWindow", subrole: String?, modal: Bool = false,
                          regular: Bool = true, resizable: Bool? = false,
                          cg: Filter.CGWindowFacts?) -> Filter.Verdict {
        Filter.classify(role: role, subrole: subrole, isModal: modal, isRegularApp: regular,
                        isFullScreen: { false }, cgWindow: { cg }, isResizable: { resizable })
    }

    // MARK: - admitted

    func testAModalAlertIsAPopUp() {
        XCTAssertEqual(classify(subrole: "AXDialog", modal: true, cg: cg(8, width: 260, height: 204)), .popUp)
    }

    // Word's Cmd-O panel, the report this started from
    func testAModalOpenOrSavePanelIsAPopUpWhetherItsAppIsActiveOrNot() {
        XCTAssertEqual(classify(subrole: "AXDialog", modal: true, cg: cg(8, width: 945, height: 448)), .popUp)
        XCTAssertEqual(classify(subrole: "AXDialog", modal: true, cg: cg(0, width: 945, height: 448)), .popUp)
        XCTAssertEqual(Filter.modalPanelLayer, 8)
    }

    func testANonModalDialogIsAPopUp() {
        XCTAssertEqual(classify(subrole: "AXDialog", cg: cg(0)), .popUp)
    }

    func testAUtilityPaletteIsAPopUpOnTheFloatingOrNormalLayer() {
        XCTAssertEqual(classify(subrole: "AXFloatingWindow", cg: cg(3, width: 260, height: 339)), .popUp)
        XCTAssertEqual(classify(subrole: "AXFloatingWindow", cg: cg(0, width: 260, height: 339)), .popUp)
    }

    func testASystemDialogAndAModalStandardWindowArePopUps() {
        XCTAssertEqual(classify(subrole: "AXSystemDialog", cg: cg(0)), .popUp)
        XCTAssertEqual(classify(subrole: "AXSystemFloatingWindow", cg: cg(0)), .popUp)
        XCTAssertEqual(classify(subrole: "AXStandardWindow", modal: true, cg: cg(8)), .popUp)
    }

    func testAboutThisMacIsAPopUp() {
        // a UI element app's fixed-size standard window never tiles
        XCTAssertEqual(classify(subrole: "AXStandardWindow", regular: false, cg: cg(0, width: 280, height: 527)),
                       .popUp)
        XCTAssertEqual(classify(subrole: nil, regular: false, cg: cg(0)), .popUp)
        XCTAssertEqual(classify(subrole: "AXDialog", regular: false, cg: cg(0)), .popUp)
    }

    // BetterTouchTool's settings window floated as a pop-up whenever BTT
    // was an accessory app, and tiled while it was regular
    func testAnAccessoryAppsResizableStandardWindowTiles() {
        for subrole in ["AXStandardWindow", nil] as [String?] {
            XCTAssertEqual(classify(subrole: subrole, regular: false, resizable: true,
                                    cg: cg(0, width: 850, height: 644)), .standard, subrole ?? "nil")
            // an app that did not answer is not called fixed
            XCTAssertEqual(classify(subrole: subrole, regular: false, resizable: nil,
                                    cg: cg(0, width: 850, height: 644)), .standard, subrole ?? "nil")
        }
    }

    func testAnAccessoryAppsFixedSizeWindowStillFloats() {
        // About BetterTouchTool declares min = max, About This Mac can't be sized
        XCTAssertEqual(classify(subrole: "AXStandardWindow", regular: false, resizable: false,
                                cg: cg(0, width: 1015, height: 639)), .popUp)
    }

    func testAnAccessoryAppsDialogsPanelsAndRaisedWindowsNeverTile() {
        func verdict(_ subrole: String?, modal: Bool = false, layer: Int = 0) -> Filter.Verdict {
            Filter.classify(role: "AXWindow", subrole: subrole, isModal: modal, isRegularApp: false,
                            isFullScreen: { false }, cgWindow: { self.cg(layer, width: 600, height: 400) },
                            isResizable: { XCTFail("asked only of a layer-0 standard window"); return true })
        }
        for subrole in ["AXDialog", "AXFloatingWindow", "AXSystemDialog", "AXSystemFloatingWindow"] {
            XCTAssertEqual(verdict(subrole), .popUp, subrole)
        }
        XCTAssertEqual(verdict("AXStandardWindow", modal: true), .popUp, "a modal one")
        XCTAssertEqual(verdict("AXStandardWindow", layer: 3), .dropped(.layer), "a launcher above layer 0")
    }

    func testARegularAppsStandardWindowIsNeverAskedIfResizable() {
        let verdict = Filter.classify(role: "AXWindow", subrole: "AXStandardWindow", isModal: false,
                                      isRegularApp: true, isFullScreen: { false }, cgWindow: { nil },
                                      isResizable: { XCTFail("no extra read"); return false })
        XCTAssertEqual(verdict, .standard, "a fixed-size one floats later, through admission")
    }

    func testStandardWindowsOfRegularAppsStillTileWithNoExtraReads() {
        for subrole in ["AXStandardWindow", nil] as [String?] {
            let verdict = Filter.classify(
                role: "AXWindow", subrole: subrole, isModal: false, isRegularApp: true,
                isFullScreen: { XCTFail("no full-screen read"); return false },
                cgWindow: { XCTFail("matched as before, not by its own id"); return nil })
            XCTAssertEqual(verdict, .standard)
        }
    }

    // MARK: - kept out

    func testSheetsMenusPopoversAndOtherRolesStayOut() {
        for role in ["AXSheet", "AXMenu", "AXPopover", "AXHelpTag", "AXDrawer", "AXGroup"] as [String?] + [nil] {
            XCTAssertEqual(classify(role: role, subrole: "AXDialog", cg: cg(0)), .dropped(.role), role ?? "nil")
        }
    }

    func testHelperSubrolesStayOut() {
        // TextEdit keeps a display-sized AXUnknown window on layer 0
        XCTAssertEqual(classify(subrole: "AXUnknown", cg: cg(0, width: 1920, height: 1080)), .dropped(.subrole))
        XCTAssertEqual(classify(subrole: "AXSiriUIAffordance", cg: cg(0)), .dropped(.subrole))
        XCTAssertEqual(classify(subrole: "AXUnknown", regular: false, cg: cg(0)), .dropped(.subrole))
    }

    func testWindowsAboveTheNormalLayerStayOut() {
        let high = [WindowStacking.statusLayer, WindowStacking.popUpMenuLayer, WindowStacking.screenSaverLayer,
                    WindowStacking.mainMenuLayer, Int(CGWindowLevelForKey(.utilityWindow))]
        for layer in high {
            XCTAssertEqual(classify(subrole: "AXDialog", cg: cg(layer)), .dropped(.layer), "layer \(layer)")
        }
        // a launcher or banner from an app that is not regular: only layer 0
        for layer in [3, 8] + high {
            XCTAssertEqual(classify(subrole: "AXStandardWindow", regular: false, cg: cg(layer)), .dropped(.layer),
                           "layer \(layer)")
        }
    }

    func testInvisibleAndTinyHelperWindowsStayOut() {
        XCTAssertEqual(classify(subrole: "AXDialog", cg: cg(0, alpha: 0)), .dropped(.noVisibleWindow))
        XCTAssertEqual(classify(subrole: "AXDialog", cg: nil), .dropped(.noVisibleWindow), "no own id")
        // Chrome's and Word's 52x20 'Window'
        XCTAssertEqual(classify(subrole: "AXDialog", cg: cg(0, width: 52, height: 20)), .dropped(.tooSmall))
        XCTAssertEqual(classify(subrole: "AXDialog", cg: cg(0, width: 0, height: 0)), .dropped(.tooSmall))
    }

    // MARK: - the Siri button beside selected text

    private struct Node {
        var role: String?
        var identifier: String?
        var children: [Node] = []
    }

    private func isSiri(_ content: [Node]) -> Bool {
        Filter.isSiriAffordance(Node(role: "AXWindow", children: content), children: { $0.children },
                                role: { $0.role }, identifier: { $0.identifier })
    }

    private let siriButton = Node(role: "AXButton", identifier: "siri")

    // Messages on macOS 27.2.1: 280x168 window > hosting group > 25x23 button
    func testTheSiriButtonBesideSelectedTextStaysOut() {
        let content = [Node(role: "AXGroup", children: [siriButton])]
        func verdict(modal: Bool = false, content: [Node]) -> Filter.Verdict {
            Filter.classify(role: "AXWindow", subrole: "AXDialog", isModal: modal, isFullScreen: { false },
                            cgWindow: { self.cg(0, width: 280, height: 168) },
                            isSiriAffordance: { self.isSiri(content) })
        }
        XCTAssertEqual(verdict(content: content), .dropped(.siriAffordance))
        XCTAssertEqual(verdict(modal: true, content: content), .popUp, "a modal dialog is never it")
        XCTAssertEqual(verdict(content: [Node(role: "AXGroup", children: [Node(role: "AXButton", identifier: "ok")])]),
                       .popUp, "a real dialog of the same size still floats")
    }

    func testOnlyALoneSiriButtonIsTheSiriAffordance() {
        XCTAssertTrue(isSiri([siriButton]))
        XCTAssertTrue(isSiri([Node(role: "AXGroup", children: [siriButton])]))
        XCTAssertFalse(isSiri([]), "no content, or an app that did not answer")
        XCTAssertFalse(isSiri([Node(role: "AXGroup")]))
        XCTAssertFalse(isSiri([Node(role: "AXButton")]), "no identifier")
        XCTAssertFalse(isSiri([Node(role: "AXImage", identifier: "siri")]))
        XCTAssertFalse(isSiri([siriButton, Node(role: "AXStaticText")]), "a dialog that offers Siri among other things")
        XCTAssertFalse(isSiri([Node(role: "AXGroup", children: [siriButton, Node(role: "AXTextField")])]))
    }

    func testOnlyANonModalDialogThatWouldGetInIsAskedForItsContent() {
        func ask(_ subrole: String?, modal: Bool = false, size: CGFloat = 280) {
            _ = Filter.classify(role: "AXWindow", subrole: subrole, isModal: modal, isFullScreen: { false },
                                cgWindow: { self.cg(0, width: size, height: size) },
                                isSiriAffordance: { XCTFail("no content read: \(subrole ?? "nil")"); return false })
        }
        ask("AXStandardWindow")
        ask(nil)
        ask("AXFloatingWindow")
        ask("AXDialog", modal: true)
        ask("AXDialog", size: 53)
    }

    // MARK: - too small for the focus marks

    func testTheCutoffIsTheSmallestSideTheDefaultMarksFitOn() {
        // two corners of inset + arc radius + leg, and one outline stroke
        // between their round caps
        let reach = CornerMarkGeometry.focusMarkInset + UserConfigDefaults.focusBracketRadius
            + UserConfigDefaults.focusBracketLength
        let gap = UserConfigDefaults.focusBracketThickness + 2
        XCTAssertEqual(Filter.minimumPopUpSide, 2 * reach + gap)
        XCTAssertEqual(Filter.minimumPopUpSide, 104.5)
    }

    func testAPopUpJustBelowTheCutoffOnEitherAxisIsLeftAlone() {
        let side = Filter.minimumPopUpSide
        let below = side.nextDown
        for (w, h) in [(below, 400), (400, below), (below, below)] as [(CGFloat, CGFloat)] {
            XCTAssertEqual(classify(subrole: "AXDialog", cg: cg(0, width: w, height: h)), .dropped(.tooSmall),
                           "\(w)x\(h)")
            XCTAssertEqual(classify(subrole: "AXDialog", modal: true, cg: cg(8, width: w, height: h)),
                           .dropped(.tooSmall), "modal \(w)x\(h)")
            XCTAssertEqual(classify(subrole: "AXFloatingWindow", cg: cg(3, width: w, height: h)),
                           .dropped(.tooSmall), "palette \(w)x\(h)")
        }
    }

    func testAPopUpAtOrAboveTheCutoffOnBothAxesIsAdmitted() {
        let side = Filter.minimumPopUpSide
        for (w, h) in [(side, side), (side, 400), (400, side), (side.nextUp, side.nextUp)] as [(CGFloat, CGFloat)] {
            XCTAssertEqual(classify(subrole: "AXDialog", cg: cg(0, width: w, height: h)), .popUp, "\(w)x\(h)")
            XCTAssertEqual(classify(subrole: "AXDialog", modal: true, cg: cg(8, width: w, height: h)), .popUp,
                           "modal \(w)x\(h)")
        }
    }

    // Granola's meeting widget: a non-modal AXDialog, pref 42x70
    func testGranolasNubIsLeftAloneAsBeforePopUpsFloated() {
        XCTAssertEqual(classify(subrole: "AXDialog", cg: cg(0, width: 42, height: 70)), .dropped(.tooSmall))
    }

    func testTheCutoffIsForPopUpsOnlyAndStandardWindowsTileAtAnySize() {
        XCTAssertEqual(classify(subrole: "AXStandardWindow", cg: cg(0, width: 42, height: 70)), .standard)
        XCTAssertEqual(classify(subrole: nil, cg: cg(0, width: 42, height: 70)), .standard)
        XCTAssertEqual(classify(subrole: "AXStandardWindow", regular: false, cg: cg(0, width: 42, height: 70)),
                       .dropped(.tooSmall), "an app that is not regular only has pop-ups")
    }

    func testTheMarksDoNotMeetAtTheCutoffAndDoBelowIt() {
        let thickness = UserConfigDefaults.focusBracketThickness
        let outline = CornerMarkGeometry.outlineWidth(thickness)
        func gap(_ side: CGFloat) -> CGFloat {
            let paths = CornerMarkGeometry.paths(
                in: CGRect(x: 0, y: 0, width: side, height: side), inset: CornerMarkGeometry.focusMarkInset,
                radius: UserConfigDefaults.focusBracketRadius, legLength: UserConfigDefaults.focusBracketLength)
            // TL and TR along x; the stroke reaches half the outline past each path
            return paths[1].boundingBoxOfPath.minX - paths[0].boundingBoxOfPath.maxX - outline
        }
        XCTAssertEqual(gap(Filter.minimumPopUpSide), 0, accuracy: 0.001, "caps just apart at the cutoff")
        XCTAssertLessThan(gap(Filter.minimumPopUpSide - 1), 0, "caps overlap below it")
        XCTAssertLessThan(gap(70), 0, "Granola's 70 pt side")
    }

    // MARK: - the walk

    func testAnAppThatIsNotRegularIsWalkedOnlyWithANormalWindowOnScreen() {
        func walked(_ policy: NSApplication.ActivationPolicy, _ windows: [Filter.CGWindowFacts],
                    pid: pid_t = 50, bundle: String = "com.apple.SystemProfiler") -> Bool {
            AccessibilityManager.isWalkedOtherApp(policy: policy, pid: pid, bundleID: bundle,
                                                  excludedBundleIDs: ["com.apple.quicklook.QuickLookUIService"],
                                                  windows: windows, ownPID: 1)
        }
        XCTAssertTrue(walked(.accessory, [cg(0, width: 280, height: 527)]))
        XCTAssertTrue(walked(.prohibited, [cg(0)]))
        XCTAssertFalse(walked(.accessory, []), "most accessory apps own no window: no AX read")
        XCTAssertFalse(walked(.accessory, [cg(3), cg(8)]), "above the normal layer only")
        XCTAssertFalse(walked(.accessory, [cg(0, alpha: 0)]))
        XCTAssertFalse(walked(.accessory, [cg(0, width: 52, height: 20)]))
        XCTAssertFalse(walked(.accessory, [cg(0, width: Filter.minimumPopUpSide.nextDown, height: 400)]),
                       "same cutoff as admission")
        XCTAssertTrue(walked(.accessory, [cg(0, width: Filter.minimumPopUpSide, height: Filter.minimumPopUpSide)]))
        XCTAssertFalse(walked(.accessory, [cg(0)], pid: 1), "never HyprMac itself")
        XCTAssertFalse(walked(.accessory, [cg(0)], bundle: "com.apple.quicklook.QuickLookUIService"))
        XCTAssertFalse(walked(.regular, [cg(0)]), "regular apps go through isWalked")
    }

    // MARK: - floating policy

    func testAPopUpAlwaysFloatsWhateverTheRules() {
        typealias P = FloatingAdmissionPolicy
        let titleTile = FloatingRule(bundleID: "com.example", action: .tile, match: .titleIs("Open"))
        let appTile = FloatingRule(bundleID: "com.example", action: .tile, match: nil)
        XCTAssertEqual(P.reason(rule: nil, isSizeSettable: true, isPopUp: true), .popUp)
        XCTAssertEqual(P.reason(rule: .tile(titleTile), isSizeSettable: true, isPopUp: true), .popUp)
        XCTAssertEqual(P.reason(rule: .tile(appTile), isSizeSettable: true, isPopUp: true), .popUp)
        XCTAssertEqual(P.reason(rule: .float(nil), isSizeSettable: true, isPopUp: true), .popUp)
        XCTAssertEqual(P.reason(rule: nil, isSizeSettable: true, isQuickLookPanel: true, isPopUp: true), .quickLook)
        XCTAssertNil(P.reason(rule: nil, isSizeSettable: true), "a standard window still tiles")
    }

    func testHyprTRefusesModalDialogsAndPalettesButNotAPlainDialog() {
        typealias P = FloatingAdmissionPolicy
        let modal = HyprWindow.PopUp(subrole: "AXDialog", isModal: true, layer: 8)
        let modalInactive = HyprWindow.PopUp(subrole: "AXDialog", isModal: true, layer: 0)
        let palette = HyprWindow.PopUp(subrole: "AXFloatingWindow", isModal: false, layer: 0)
        let raised = HyprWindow.PopUp(subrole: "AXDialog", isModal: false, layer: 3)
        let dialog = HyprWindow.PopUp(subrole: "AXDialog", isModal: false, layer: 0)
        XCTAssertEqual(P.tileRefusal(isQuickLookPanel: false, isSizeSettable: true, popUp: modal), P.modalTileMessage)
        XCTAssertEqual(P.tileRefusal(isQuickLookPanel: false, isSizeSettable: true, popUp: modalInactive),
                       P.modalTileMessage)
        XCTAssertEqual(P.tileRefusal(isQuickLookPanel: false, isSizeSettable: true, popUp: palette),
                       P.raisedTileMessage)
        XCTAssertEqual(P.tileRefusal(isQuickLookPanel: false, isSizeSettable: true, popUp: raised),
                       P.raisedTileMessage)
        XCTAssertNil(P.tileRefusal(isQuickLookPanel: false, isSizeSettable: true, popUp: dialog))
        XCTAssertEqual(P.tileRefusal(isQuickLookPanel: false, isSizeSettable: false, popUp: dialog),
                       P.notResizableTileMessage)
    }

    // MARK: - discovery

    private func popUp(_ id: CGWindowID, pid: pid_t = 900, modal: Bool = false, layer: Int = 0) -> HyprWindow {
        let window = makeWindow(id: id, pid: pid)
        window.popUp = .init(subrole: "AXDialog", isModal: modal, layer: layer)
        return window
    }

    private func discovery(settable: Bool? = false)
        -> (WindowDiscoveryService, WindowStateCache) {
        let access = StubAccessibility()
        access.stateAnswer = .absent
        let cache = WindowStateCache()
        let display = DisplayManager()
        let service = WindowDiscoveryService(
            stateCache: cache, accessibility: access, displayManager: display,
            workspaceManager: WorkspaceManager(displayManager: display),
            bundleIDForPID: { _ in "com.example.app" },
            isWindowSizeSettable: { _ in settable },
            windowTitle: { _ in "" })
        return (service, cache)
    }

    private func poll(_ service: WindowDiscoveryService, _ snapshot: [HyprWindow],
                      focused: CGWindowID = 0, rules: [FloatingRule] = []) -> WindowChanges {
        service.computeChanges(snapshot: snapshot, runningPIDs: [900, 901], excludedBundleIDs: [],
                               floatingRules: rules, focusedWindowID: focused)
    }

    func testAPopUpIsAdmittedAsAFloaterThatHoverLeavesAlone() {
        let (service, cache) = discovery()
        let alert = popUp(60, modal: true, layer: 8)
        let opened = poll(service, [alert])
        XCTAssertEqual(opened.newWindows.map(\.windowID), [60])
        XCTAssertTrue(cache.floatingWindowIDs.contains(60))
        XCTAssertTrue(alert.isFloating)
        // not the #114 mark: that one also keeps a floater out of keep-in-front
        XCTAssertFalse(cache.popupWindowIDs.contains(60))
        XCTAssertFalse(cache.filePanelWindowIDs.contains(60), "no identifier read for a pop-up")
        XCTAssertNil(service.secondsUntilARetryIsDue, "no fixed-size re-check hands it back to tiling")
    }

    func testATitleTileRuleDoesNotTileAPopUp() {
        let (service, cache) = discovery(settable: true)
        let rule = FloatingRule(bundleID: "com.example.app", action: .tile, match: .titleIs(""))
        _ = poll(service, [popUp(61)], rules: [rule])
        XCTAssertTrue(cache.floatingWindowIDs.contains(61))
    }

    func testAClosedPopUpIsForgottenNotKeptAsAGhost() {
        let (service, cache) = discovery()
        _ = poll(service, [popUp(62)])
        let closed = poll(service, [])
        XCTAssertEqual(closed.goneIDs, [62])
        XCTAssertEqual(closed.fullyForgottenIDs, [62])
        XCTAssertFalse(cache.hiddenWindowIDs.contains(62), "no ghost")
        XCTAssertFalse(cache.floatingWindowIDs.contains(62))
        XCTAssertFalse(cache.knownWindowIDs.contains(62))
    }

    func testAFocusedPopUpThatClosesLeavesFocusToMacOS() {
        let (service, _) = discovery()
        _ = poll(service, [popUp(63, modal: true)])
        let closed = poll(service, [], focused: 63)
        XCTAssertEqual(closed.goneIDs, [63])
        XCTAssertFalse(closed.focusedWindowGone, "no refocus under the cursor")
        XCTAssertTrue(closed.focusedPopUpGone, "the record follows macOS instead")
    }

    func testAFocusedStandardWindowThatClosesStillRefocuses() {
        let (service, _) = discovery(settable: true)
        _ = poll(service, [makeWindow(id: 64, pid: 900)])
        let closed = poll(service, [], focused: 64)
        XCTAssertTrue(closed.focusedWindowGone)
    }

    // MARK: - modal focus

    func testAModalHoldsOnlyItsOwnAppsOtherWindows() {
        let main = makeWindow(id: 70, pid: 900)
        let modal = popUp(71, pid: 900, modal: true, layer: 8)
        let otherApp = makeWindow(id: 72, pid: 901)
        let plainDialog = popUp(73, pid: 900)
        let all = [main, modal, otherApp, plainDialog]
        let known: Set<CGWindowID> = [70, 71, 72, 73]
        func holder(_ w: HyprWindow, hidden: Set<CGWindowID> = [], stillModal: Bool = true) -> CGWindowID? {
            WindowManager.modalHolder(of: w, among: all, known: known, hidden: hidden,
                                      isStillModal: { _ in stillModal })?.windowID
        }
        XCTAssertEqual(holder(main), 71)
        XCTAssertEqual(holder(plainDialog), 71)
        XCTAssertNil(holder(modal), "the modal itself is never held")
        XCTAssertNil(holder(otherApp), "another app's windows are free")
        XCTAssertNil(holder(main, stillModal: false), "a closed modal holds nothing")
        XCTAssertNil(holder(main, hidden: [71]))
    }

    func testKeyboardFocusOffAModalToAnotherAppsTileGoesThere() {
        let tile = makeWindow(id: 80, pid: 901)
        XCTAssertTrue(ActionDispatcher.keyboardFocusTarget(tile, heldBy: nil, focusedID: 81) === tile)
    }

    func testKeyboardFocusToAWindowAModalHoldsLandsOnTheModalOrStaysQuietly() {
        let main = makeWindow(id: 82, pid: 900)
        let modal = popUp(83, pid: 900, modal: true)
        // from another app's tile: macOS would bring the dialog forward
        XCTAssertTrue(ActionDispatcher.keyboardFocusTarget(main, heldBy: modal, focusedID: 84) === modal)
        // from the dialog itself: nothing to do, no retry
        XCTAssertNil(ActionDispatcher.keyboardFocusTarget(main, heldBy: modal, focusedID: 83))
    }
}

// admission of a pop-up never moves focus, and the record follows only what
// macOS did: the dispatcher's pass after a discovery poll writes no focus
final class PopUpAdmissionFocusTests: XCTestCase {

    private var configDir: URL?
    private var store: ConfigStore?

    override func tearDownWithError() throws {
        store?.stopFileWatcher()
        store = nil
        if let configDir { try? FileManager.default.removeItem(at: configDir) }
    }

    private final class Stub: AccessibilityManager {
        var focused: HyprWindow?
        override func getFocusedWindow() -> HyprWindow? { focused }
    }

    private struct Harness {
        let dispatcher: ActionDispatcher
        let focus: FocusStateController
        let accessibility: Stub
        let stateCache: WindowStateCache
        let workspaces: WorkspaceManager
        let writes: () -> [CGWindowID]
        let refocuses: () -> Int
    }

    private func makeHarness() throws -> Harness {
        let screen = PopUpTestScreen()
        let displayManager = DisplayManager(screenSource: { [screen] })
        let engine = TilingEngine(displayManager: displayManager, frameSizingIOFactory: acceptingFrameSizingIOFactory())
        let stateCache = WindowStateCache()
        let suppressions = SuppressionRegistry()
        let focusBorder = FocusBorder()
        let focusController = FocusStateController(focusBorder: focusBorder)
        let dimmingOverlay = DimmingOverlay()
        let accessibility = Stub()
        let cursorManager = CursorManager()
        let workspaceManager = WorkspaceManager(displayManager: displayManager)
        let orchestrator = WorkspaceOrchestrator(
            workspaceManager: workspaceManager, tilingEngine: engine,
            accessibility: accessibility, displayManager: displayManager,
            cursorManager: cursorManager, stateCache: stateCache,
            focusController: focusController, focusBorder: focusBorder,
            dimmingOverlay: dimmingOverlay, suppressions: suppressions,
            revalidation: MinimaRevalidation())
        let floating = FloatingWindowController(
            stateCache: stateCache, suppressions: suppressions,
            workspaceManager: workspaceManager, tilingEngine: engine,
            displayManager: displayManager, accessibility: accessibility,
            cursorManager: cursorManager, focusController: focusController,
            focusBorder: focusBorder, dimmingOverlay: dimmingOverlay)
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PopUpAdmission-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        configDir = dir
        let store = ConfigStore(localConfigURL: dir.appendingPathComponent("config.json"),
                                monitorConfigURL: dir.appendingPathComponent("monitor-config.json"),
                                iCloudRootURL: dir.appendingPathComponent("cloud", isDirectory: true))
        self.store = store
        let config = UserConfig(store: store, iCloudSyncEnabled: false)
        // Zach's setup: no border, so the focus invariant never steps in
        config.showFocusBorder = false
        let dispatcher = ActionDispatcher(
            stateCache: stateCache, accessibility: accessibility,
            displayManager: displayManager, cursorManager: cursorManager,
            workspaceManager: workspaceManager, tilingEngine: engine,
            focusController: focusController, focusBorder: focusBorder,
            keybindOverlay: KeybindOverlayController(), appLauncher: AppLauncherManager(),
            workspaceOrchestrator: orchestrator, floatingController: floating,
            config: config)
        dispatcher.screenUnderCursor = { screen }
        dispatcher.retile = { windows in
            let tiles = windows.filter { !stateCache.floatingWindowIDs.contains($0.windowID) }
            let result = engine.tileWindows(tiles, onWorkspace: 1, screen: screen)
            stateCache.cachedWindows = Dictionary(uniqueKeysWithValues: windows.map { ($0.windowID, $0) })
            for w in windows { stateCache.knownWindowIDs.insert(w.windowID) }
            stateCache.tiledPositions = engine.intendedTileRects()
            return [result]
        }
        var writes: [CGWindowID] = []
        dispatcher.focusWindow = { w, _ in writes.append(w.windowID) }
        var refocuses = 0
        dispatcher.refocusUnderCursor = { refocuses += 1 }
        return Harness(dispatcher: dispatcher, focus: focusController, accessibility: accessibility,
                       stateCache: stateCache, workspaces: workspaceManager,
                       writes: { writes }, refocuses: { refocuses })
    }

    private func dialog(_ id: CGWindowID, pid: pid_t, modal: Bool = false, in h: Harness) -> HyprWindow {
        let w = makeWindow(id: id, pid: pid)
        w.popUp = .init(subrole: "AXDialog", isModal: modal, layer: modal ? 8 : 0)
        h.stateCache.setFloating(true, window: w)
        h.workspaces.assignWindow(id, toWorkspace: 1)
        return w
    }

    private func changes(new: [HyprWindow] = [], gone: Set<CGWindowID> = [], popUpGone: Bool = false) -> WindowChanges {
        var c = WindowChanges(newWindows: new, newOnDisabledMonitor: [], returned: [],
                              goneIDs: gone, fullyForgottenIDs: gone, screenDrift: [],
                              focusedWindowGone: false, requestsRecheck: false)
        c.focusedPopUpGone = popUpGone
        return c
    }

    func testAdmittingAPopUpMacOSLeftInTheBackgroundDoesNotMoveFocus() throws {
        let h = try makeHarness()
        let left = makeWindow(id: 90, pid: 900), right = makeWindow(id: 91, pid: 901)
        _ = h.dispatcher.retile([left, right])
        h.focus.recordFocus(left.windowID, reason: "test")
        h.accessibility.focused = left

        let d = dialog(92, pid: 901, in: h)
        _ = h.dispatcher.applyChanges(changes(new: [d]), allWindows: [left, right, d])

        XCTAssertEqual(h.writes(), [], "no focus write")
        XCTAssertEqual(h.refocuses(), 0)
        XCTAssertEqual(h.focus.lastFocusedID, left.windowID, "the record stays on the tile")
    }

    func testAPopUpMacOSMadeKeyTakesTheRecordWithNoWrite() throws {
        let h = try makeHarness()
        let left = makeWindow(id: 93, pid: 900), right = makeWindow(id: 94, pid: 901)
        _ = h.dispatcher.retile([left, right])
        h.focus.recordFocus(right.windowID, reason: "test")

        // NSAlert runModal: macOS makes the alert key in its app
        let alert = dialog(95, pid: 900, modal: true, in: h)
        h.accessibility.focused = alert
        _ = h.dispatcher.applyChanges(changes(new: [alert]), allWindows: [left, right, alert])

        XCTAssertEqual(h.writes(), [])
        XCTAssertEqual(h.focus.lastFocusedID, alert.windowID)
    }

    func testClosingTheFocusedPopUpFollowsMacOSWithNoWrite() throws {
        let h = try makeHarness()
        let left = makeWindow(id: 96, pid: 900), right = makeWindow(id: 97, pid: 901)
        _ = h.dispatcher.retile([left, right])
        let alert = dialog(98, pid: 900, modal: true, in: h)
        h.focus.recordFocus(alert.windowID, reason: "test")
        h.stateCache.forget(alert.windowID)

        // macOS hands the keyboard back to the alert's app window, while the
        // pointer sits over the other tile
        h.accessibility.focused = left
        _ = h.dispatcher.applyChanges(changes(gone: [alert.windowID], popUpGone: true), allWindows: [left, right])

        XCTAssertEqual(h.refocuses(), 0, "no refocus under the cursor")
        XCTAssertEqual(h.writes(), [])
        XCTAssertEqual(h.focus.lastFocusedID, left.windowID)
    }
}

// hover onto a window its app's modal dialog holds records nothing and
// focuses nothing; another app's tile still takes hover
final class PopUpHoverTests: XCTestCase {

    private func tracker(holder: HyprWindow?, records: @escaping (CGWindowID) -> Void,
                         focuses: @escaping (CGWindowID) -> Void) -> MouseTrackingManager {
        let tile = makeWindow(id: 50, pid: 900)
        let t = MouseTrackingManager()
        t.isFocusFollowsMouseEnabled = { true }
        t.primaryScreenHeight = { 1000 }
        t.mouseLocationNS = { CGPoint(x: 100, y: 900) }
        t.now = { 100 }
        t.hoverThrottleInterval = { 0 }
        t.resolveTopmostWindowID = { _ in 50 }
        t.tiledPositions = { [50: CGRect(x: 0, y: 0, width: 500, height: 500)] }
        t.cachedWindow = { $0 == 50 ? tile : nil }
        t.isWindowVisible = { _ in true }
        t.lastFocusedID = { 60 }
        t.modalHolder = { _ in holder }
        t.recordFocus = { id, _ in records(id) }
        t.onFocusForFFM = { focuses($0.windowID) }
        return t
    }

    func testHoverOntoAWindowAModalHoldsDoesNothing() {
        var recorded: [CGWindowID] = [], focused: [CGWindowID] = []
        let modal = makeWindow(id: 51, pid: 900)
        modal.popUp = .init(subrole: "AXDialog", isModal: true, layer: 8)
        tracker(holder: modal, records: { recorded.append($0) }, focuses: { focused.append($0) }).handleMouseMove()
        XCTAssertEqual(recorded, [])
        XCTAssertEqual(focused, [])
    }

    func testHoverOntoAFreeWindowStillFocusesIt() {
        var recorded: [CGWindowID] = [], focused: [CGWindowID] = []
        tracker(holder: nil, records: { recorded.append($0) }, focuses: { focused.append($0) }).handleMouseMove()
        XCTAssertEqual(recorded, [50])
        XCTAssertEqual(focused, [50])
    }
}

private final class PopUpTestScreen: SyntheticScreen {
    override var frame: NSRect { NSRect(x: 4000, y: 0, width: 1600, height: 1000) }
    override var visibleFrame: NSRect { frame }
}
