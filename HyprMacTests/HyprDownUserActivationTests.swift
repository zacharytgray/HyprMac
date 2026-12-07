import Cocoa
import XCTest
@testable import HyprMac

// pins what a bare Hypr press does after the user brought a window forward
// themselves (Cmd-Tab, a Dock click). the MacBook case: Messages on the
// portrait screen, the cursor over Orca on the ultrawide. ensureFocus scoped
// every candidate to the cursor's workspace, so the press focused Orca under
// the cursor and the brackets went back to the app the user had left.

private final class SideScreen: SyntheticScreen {
    let bounds: NSRect
    let name: String

    init(x: CGFloat, name: String) {
        bounds = NSRect(x: x, y: 0, width: 2000, height: 1200)
        self.name = name
        super.init()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var frame: NSRect { bounds }
    override var visibleFrame: NSRect { bounds }
    override var localizedName: String { name }
}

/// answers the AX focus read with the test's pick, never the real desktop
private final class PickedAX: AccessibilityManager {
    var focused: HyprWindow?
    override func getFocusedWindow() -> HyprWindow? { focused }
}

private final class ActivationRig {
    let screens: [SideScreen]
    let displayManager: DisplayManager
    let workspaceManager: WorkspaceManager
    let cache = WindowStateCache()
    let ax = PickedAX()
    let focusController: FocusStateController
    let resolver: FocusResolver
    var frontPID: pid_t?
    var routed: [CGWindowID] = []
    var bordered: [CGWindowID] = []
    var cursor = NSPoint.zero

    init() {
        let screens = [SideScreen(x: 0, name: "Left"), SideScreen(x: 2000, name: "Right")]
        self.screens = screens
        displayManager = DisplayManager(screenSource: { screens })
        workspaceManager = WorkspaceManager(displayManager: displayManager)
        workspaceManager.initializeMonitors()
        let border = FocusBorder()
        focusController = FocusStateController(focusBorder: border)
        let engine = TilingEngine(displayManager: displayManager)
        let suppressions = SuppressionRegistry()
        let scratchpad = ScratchpadController(
            workspaceManager: workspaceManager, stateCache: cache, accessibility: ax,
            displayManager: displayManager, tilingEngine: engine,
            focusController: focusController, focusBorder: border,
            suppressions: suppressions)
        let router = TiledFocusRouter()
        resolver = FocusResolver(
            displayManager: displayManager, workspaceManager: workspaceManager,
            stateCache: cache, accessibility: ax, focusController: focusController,
            focusBorder: border, scratchpad: scratchpad, suppressions: suppressions,
            tiledFocusRouter: router)
        router.usualFocus = { [unowned self] window, _ in routed.append(window.windowID) }
        resolver.updateFocusBorder = { [unowned self] in bordered.append($0.windowID) }
        resolver.frontmostPID = { [unowned self] in frontPID }
        displayManager.mouseLocation = { [unowned self] in cursor }
    }

    func workspace(on index: Int) -> Int { workspaceManager.workspaceForScreen(screens[index]) }

    /// a tile on screen `index`, left or right half, owned by its own app
    @discardableResult
    func tile(_ raw: Int, on index: Int, right: Bool) -> HyprWindow {
        let pid = pid_t(70000 + raw)
        let window = HyprWindow(element: AXUIElementCreateApplication(pid),
                                windowID: CGWindowID(raw), ownerPID: pid)
        let screen = displayManager.cgRect(for: screens[index])
        let half = screen.width / 2
        cache.cachedWindows[window.windowID] = window
        cache.tiledPositions[window.windowID] = CGRect(
            x: screen.minX + (right ? half : 0), y: screen.minY, width: half, height: screen.height)
        workspaceManager.assignWindow(window.windowID, toWorkspace: workspace(on: index))
        return window
    }

    /// park the cursor over the middle of `window`'s tile
    func hover(_ window: HyprWindow) {
        let rect = cache.tiledPositions[window.windowID]!
        cursor = displayManager.flippedY(CGPoint(x: rect.midX, y: rect.midY))
    }
}

final class HyprDownUserActivationTests: XCTestCase {
    private var rig: ActivationRig!
    // messages and its sibling on the left screen, orca and its sibling on the right
    private var messages: HyprWindow!
    private var leftSibling: HyprWindow!
    private var orca: HyprWindow!
    private var rightSibling: HyprWindow!

    override func setUp() {
        super.setUp()
        rig = ActivationRig()
        messages = rig.tile(48958, on: 0, right: false)
        leftSibling = rig.tile(48001, on: 0, right: true)
        orca = rig.tile(52676, on: 1, right: false)
        rightSibling = rig.tile(48884, on: 1, right: true)
        XCTAssertNotEqual(rig.workspace(on: 0), rig.workspace(on: 1))
    }

    /// orca focused, then Cmd-Tab to messages on the other screen, cursor left over orca
    private func cmdTabToMessagesWithCursorOverOrca() {
        rig.focusController.recordFocus(orca.windowID, reason: "test")
        rig.hover(orca)
        rig.focusController.recordUserActivation(messages.windowID, reason: "user-activation")
        rig.frontPID = messages.ownerPID
    }

    func testHyprDownKeepsWindowActivatedOnTheOtherScreen() {
        cmdTabToMessagesWithCursorOverOrca()

        rig.resolver.ensureFocus()

        XCTAssertEqual(rig.focusController.lastFocusedID, messages.windowID)
        XCTAssertFalse(rig.routed.contains(orca.windowID), "the tile under the cursor must not take focus")
        XCTAssertEqual(rig.bordered.last, messages.windowID)
    }

    func testRepeatedHyprPressesKeepTheActivatedWindow() {
        cmdTabToMessagesWithCursorOverOrca()

        rig.resolver.ensureFocus()
        rig.resolver.ensureFocus()
        rig.resolver.ensureFocus()

        XCTAssertEqual(rig.focusController.lastFocusedID, messages.windowID)
        XCTAssertEqual(rig.focusController.userActivatedID, messages.windowID)
        XCTAssertFalse(rig.routed.contains(orca.windowID))
    }

    func testCursorOverTheOtherTileOnTheSameScreenKeepsTheActivatedWindow() {
        rig.focusController.recordFocus(leftSibling.windowID, reason: "test")
        rig.hover(leftSibling)
        rig.focusController.recordUserActivation(messages.windowID, reason: "user-activation")
        rig.frontPID = messages.ownerPID

        rig.resolver.ensureFocus()

        XCTAssertEqual(rig.focusController.lastFocusedID, messages.windowID)
        XCTAssertFalse(rig.routed.contains(leftSibling.windowID))
    }

    func testActionsTargetTheActivatedWindowWithTheCursorOnTheOtherScreen() {
        cmdTabToMessagesWithCursorOverOrca()

        XCTAssertEqual(rig.resolver.currentFocusedWindow()?.windowID, messages.windowID)
    }

    // the hold ends the moment anything else takes focus

    func testHoldEndsWhenAnotherWindowTakesFocus() {
        cmdTabToMessagesWithCursorOverOrca()
        // e.g. hover or a Hypr+arrow onto the sibling, then the cursor drifts back over orca
        rig.focusController.recordFocus(leftSibling.windowID, reason: "test")
        XCTAssertNil(rig.focusController.userActivatedID)

        rig.resolver.ensureFocus()

        XCTAssertEqual(rig.focusController.lastFocusedID, orca.windowID, "the usual cursor-scoped repair")
    }

    func testHoldEndsWhenItsAppIsNoLongerInFront() {
        cmdTabToMessagesWithCursorOverOrca()
        // Cmd-Tab on to an app with no window
        rig.frontPID = 4242
        rig.ax.focused = nil

        rig.resolver.ensureFocus()

        XCTAssertEqual(rig.focusController.lastFocusedID, orca.windowID)
    }

    func testHoldEndsWhenTheWindowIsHidden() {
        cmdTabToMessagesWithCursorOverOrca()
        rig.cache.hiddenWindowIDs.insert(messages.windowID)

        rig.resolver.ensureFocus()

        XCTAssertEqual(rig.focusController.lastFocusedID, orca.windowID)
    }

    func testHoldEndsWhenTheWindowsWorkspaceIsNotShowing() {
        cmdTabToMessagesWithCursorOverOrca()
        let hidden = rig.workspaceManager.workspacesAnchoredTo(rig.screens[0])
            .first { $0 != rig.workspace(on: 0) }!
        rig.workspaceManager.assignWindow(messages.windowID, toWorkspace: hidden)

        rig.resolver.ensureFocus()

        XCTAssertEqual(rig.focusController.lastFocusedID, orca.windowID)
    }

    func testPlainFocusOnTheOtherScreenStillFollowsTheCursor() {
        // not a user activation: the press keeps its cursor-scoped repair
        rig.focusController.recordFocus(messages.windowID, reason: "test")
        rig.hover(orca)
        rig.frontPID = messages.ownerPID

        rig.resolver.ensureFocus()

        XCTAssertEqual(rig.focusController.lastFocusedID, orca.windowID)
        XCTAssertEqual(rig.routed.last, orca.windowID)
    }

    // an app slow to report its key window: the press adopts it itself

    func testFrontAppChangeOnTheOtherScreenIsAdopted() {
        rig.focusController.recordFocus(orca.windowID, reason: "test")
        rig.hover(orca)
        rig.frontPID = messages.ownerPID
        rig.ax.focused = messages

        rig.resolver.ensureFocus()

        XCTAssertEqual(rig.focusController.lastFocusedID, messages.windowID)
        XCTAssertEqual(rig.focusController.userActivatedID, messages.windowID)
        XCTAssertFalse(rig.routed.contains(orca.windowID))
        XCTAssertEqual(rig.bordered.last, messages.windowID)
    }

    func testFrontAppWindowOnAHiddenWorkspaceIsNotAdopted() {
        rig.focusController.recordFocus(orca.windowID, reason: "test")
        rig.hover(orca)
        let hidden = rig.workspaceManager.workspacesAnchoredTo(rig.screens[0])
            .first { $0 != rig.workspace(on: 0) }!
        rig.workspaceManager.assignWindow(messages.windowID, toWorkspace: hidden)
        rig.frontPID = messages.ownerPID
        rig.ax.focused = messages

        rig.resolver.ensureFocus()

        XCTAssertEqual(rig.focusController.lastFocusedID, orca.windowID)
    }
}

final class UserActivationHoldTests: XCTestCase {
    private func held(activated: CGWindowID? = 7, remembered: CGWindowID = 7,
                      owner: pid_t? = 100, front: pid_t? = 100, onScreen: Bool = true) -> CGWindowID? {
        FocusResolution.heldUserActivation(
            activatedID: activated, rememberedID: remembered,
            ownerPID: { _ in owner }, frontmostPID: front, isOnScreen: { _ in onScreen })
    }

    func testHeldWhileNothingChanged() { XCTAssertEqual(held(), 7) }
    func testNoActivationHoldsNothing() { XCTAssertNil(held(activated: nil)) }
    func testAnotherRememberedWindowEndsTheHold() { XCTAssertNil(held(remembered: 8)) }
    func testUnknownWindowEndsTheHold() { XCTAssertNil(held(owner: nil)) }
    func testAnotherFrontAppEndsTheHold() { XCTAssertNil(held(front: 200)) }
    func testNoFrontAppEndsTheHold() { XCTAssertNil(held(front: nil)) }
    func testOffScreenEndsTheHold() { XCTAssertNil(held(onScreen: false)) }

    func testHeldWindowIsSelectableOffTheCursorsWorkspace() {
        XCTAssertTrue(FocusResolution.isSelectable(
            7, scratchpadVisible: false, isSummoned: { _ in false }, workspaceWindows: [1, 2],
            floatingWindowIDs: [], isWindowVisible: { _ in true }, heldActivationID: 7))
        XCTAssertFalse(FocusResolution.isSelectable(
            7, scratchpadVisible: false, isSummoned: { _ in false }, workspaceWindows: [1, 2],
            floatingWindowIDs: [], isWindowVisible: { _ in true }, heldActivationID: nil))
    }

    func testScratchpadStillScopesTheHeldWindow() {
        XCTAssertFalse(FocusResolution.isSelectable(
            7, scratchpadVisible: true, isSummoned: { _ in false }, workspaceWindows: [7],
            floatingWindowIDs: [], isWindowVisible: { _ in true }, heldActivationID: 7))
    }

    func testRecordUserActivationHoldsUntilAnotherWindowIsRecorded() {
        let c = FocusStateController(focusBorder: FocusBorder())
        c.recordFocus(1, reason: "test")
        c.recordUserActivation(2, reason: "user-activation")
        XCTAssertEqual(c.userActivatedID, 2)
        // the same window again keeps it
        c.recordFocus(2, reason: "ensureFocus-trackedID")
        XCTAssertEqual(c.userActivatedID, 2)
        c.recordFocus(3, reason: "test")
        XCTAssertNil(c.userActivatedID)
        XCTAssertEqual(c.lastFocusedID, 3)
    }

    func testActivatingTheAlreadyFocusedWindowStillHolds() {
        let c = FocusStateController(focusBorder: FocusBorder())
        c.recordFocus(2, reason: "test")
        c.recordUserActivation(2, reason: "user-activation")
        XCTAssertEqual(c.userActivatedID, 2)
    }
}
