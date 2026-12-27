// Which AX windows discovery lets into its snapshot. One place for the rule,
// with plain values in and out, so tests drive it without live AX.

import ApplicationServices

/// The identity half of discovery's AX walk: which windows HyprMac manages
/// at all, and how.
///
/// Standard windows of regular apps get in as they always have: role
/// `AXWindow`, subrole `AXStandardWindow` (or none), not modal. They are
/// the only windows that tile.
///
/// A standard window of an app that is not regular (an accessory or
/// menu bar app) tiles too when it sits on the normal layer and can be
/// resized: BetterTouchTool's settings and configuration windows. Such
/// apps flip between regular and accessory while their settings are
/// open, and the same window must not swap between tile and pop-up.
///
/// Every other real window is a pop-up and gets in as a floater: dialogs
/// and alerts (modal or not), Open and Save panels run modally, inspector
/// and utility palettes, system dialogs, and the fixed-size windows of an
/// app that is not regular (About This Mac is System Information running
/// as a UI element). A pop-up always floats where its app put it, so it
/// can't be buried behind tiles. It must also be:
///
/// - not a subrole that is decoration, not a window (`deniedSubroles`);
/// - backed by its own CG window, found through `_AXUIElementGetWindow`
///   and never by position, that is visible (alpha above 0.01) and at
///   least `minimumPopUpSide` on each side, the smallest window the focus
///   marks fit on. Chrome and Word keep a 52x20 "Window" dialog on screen,
///   and TextEdit a display-sized `AXUnknown` one; neither is anything a
///   person sees. Granola's 42x70 call widget is too small to mark;
/// - on a layer a pop-up uses (`popUpLayers`): the normal layer for anyone;
///   the floating layer (a palette while its app is active) and the modal
///   panel layer (a modal dialog while its app is active) only for a
///   regular app. Notification banners, Spotlight, launchers and capture
///   overlays sit higher and stay out;
/// - not the Siri button macOS 27 shows beside selected text
///   (`isSiriAffordance`), whose window is far bigger than what it draws.
///
/// Sheets (role `AXSheet`), menus, popovers, tooltips and anything else
/// that is not role `AXWindow` stay out.
///
/// The Quick Look preview panel (`QLPreviewPanel`) keeps its own rule. It
/// is a shared panel living in whichever app opened it (Finder, Messages,
/// Mail), not in a Quick Look process. On the macOS 15.7 hub, in-process, it
/// reports role `AXWindow` and subrole `"Quick Look"`; its role description
/// is the generic `window`, and it has no identifier, title or document. So
/// the subrole is the only Quick Look signal. An admitted panel always
/// floats (`FloatingAdmissionPolicy`); it never enters a tree. The rule adds
/// what the panel must also be before it is managed:
///
/// - not modal;
/// - not in native full screen (`AXFullScreen`);
/// - backed by its own CG window, found through `_AXUIElementGetWindow`
///   and never by position, that is visible (alpha above 0.01) on the
///   normal or floating layer. The panel sits at the floating level (CG
///   layer 3) while its app is active. Quick Look's own full-screen view
///   sets the panel's alpha to 0 and draws on higher layers, so a panel in
///   that view fails this check and leaves the snapshot.
///
/// Threading: pure; no state.
enum WindowAdmissionFilter {

    /// Subrole `QLPreviewPanel` reports. Read on macOS 15.7.9 (24G830).
    static let quickLookSubrole = "Quick Look"

    /// CG layers a Quick Look panel can sit on: normal, and floating while
    /// its app is active.
    static let quickLookLayers: Set<Int> = [
        Int(CGWindowLevelForKey(.normalWindow)),
        Int(CGWindowLevelForKey(.floatingWindow)),
    ]

    /// CG layer AppKit puts a modal dialog on while its app is active
    /// (`NSModalPanelWindowLevel`). It drops to the normal layer when the
    /// app is not.
    static let modalPanelLayer = Int(CGWindowLevelForKey(.modalPanelWindow))

    /// Layers discovery reads windows from: the normal and floating layers,
    /// and the modal panel layer.
    static let walkedLayers: Set<Int> = quickLookLayers.union([modalPanelLayer])

    /// Subroles that are never a window a person deals with. `AXUnknown`
    /// is what helper and overlay windows report (TextEdit keeps a
    /// display-sized one on screen); `AXSiriUIAffordance` is the Siri
    /// button decoration.
    static let deniedSubroles: Set<String> = ["AXUnknown", "AXSiriUIAffordance"]

    /// A pop-up smaller than this on either side is left alone, as before
    /// pop-ups floated: too small for the focus marks to draw
    /// (`CornerMarkGeometry.smallestMarkedSide`, 104.5 pt). That keeps out
    /// helpers like the 52x20 one Chrome and Word each keep on screen, and
    /// tiny call widgets like Granola's 42x70 "Nub".
    static let minimumPopUpSide: CGFloat = CornerMarkGeometry.smallestMarkedSide

    /// Identifier of the button in the Siri selection window. Read on macOS
    /// 27.2.1 in Messages.
    static let siriButtonIdentifier = "siri"

    /// Whether a dialog is the Siri button macOS shows beside selected text.
    ///
    /// The app that owns the text owns the window: a non-modal, untitled
    /// `AXDialog`, 280x168 and clear except for a 25x23 button. Its size
    /// passes `minimumPopUpSide` and its subrole is a plain dialog's, so only
    /// the content tells: one button named `siri`, alone inside a hosting
    /// group. A dialog with anything else in it is a real one.
    static func isSiriAffordance<Element>(_ window: Element,
                                          children: (Element) -> [Element],
                                          role: (Element) -> String?,
                                          identifier: (Element) -> String?) -> Bool {
        var element = window
        // window > group > button, with room for one more group
        for _ in 0..<3 {
            let content = children(element)
            guard content.count == 1 else { return false }
            element = content[0]
            switch role(element) {
            case kAXGroupRole as String: continue
            case kAXButtonRole as String: return identifier(element) == siriButtonIdentifier
            default: return false
            }
        }
        return false
    }

    /// Layers a pop-up can be admitted from. Only a regular app's dialogs
    /// and palettes sit above the normal layer while their app is active.
    static func popUpLayers(isRegularApp: Bool) -> Set<Int> {
        isRegularApp ? walkedLayers : [Int(CGWindowLevelForKey(.normalWindow))]
    }

    /// Why a window stayed out of the snapshot.
    enum DropReason: String, Equatable {
        case role
        case subrole
        /// a modal Quick Look panel
        case modal
        /// a Quick Look panel in native full screen
        case fullScreen
        /// a Quick Look panel or pop-up whose own CG window is missing or
        /// invisible, or a Quick Look panel on a layer it never uses
        case noVisibleWindow
        /// a pop-up smaller than `minimumPopUpSide` on a side
        case tooSmall
        /// a pop-up above the layers it may use (`popUpLayers`)
        case layer
        /// the Siri button beside selected text (`isSiriAffordance`)
        case siriAffordance
    }

    enum Verdict: Equatable {
        /// an ordinary standard window; discovery matches it as before
        case standard
        /// a Quick Look panel, managed as a floating window
        case quickLookPanel
        /// a dialog, alert, palette or other app's window, managed as a
        /// floating window
        case popUp
        case dropped(DropReason)
    }

    /// The on-screen CG entry for a window's own id.
    struct CGWindowFacts: Equatable {
        let layer: Int
        let alpha: CGFloat
        var size: CGSize = CGSize(width: 1000, height: 1000)
    }

    static func isQuickLookSubrole(_ subrole: String?) -> Bool {
        subrole == quickLookSubrole
    }

    /// Decide one AX window.
    ///
    /// `isFullScreen` and `cgWindow` are asked only for a Quick Look or
    /// pop-up candidate, so a standard window costs no extra AX reads.
    /// `cgWindow` is the entry for the id `_AXUIElementGetWindow` returned,
    /// or nil when there is no such id or no on-screen entry for it.
    /// `isRegularApp` is false for an accessory or background app. Its
    /// standard windows tile only when on the normal layer and
    /// `isResizable` does not say no (nil is an app that did not answer);
    /// `isResizable` is asked for nothing else. `isSiriAffordance` is asked
    /// only of a non-modal dialog that would otherwise get in.
    static func classify(role: String?,
                         subrole: String?,
                         isModal: Bool,
                         isRegularApp: Bool = true,
                         isFullScreen: () -> Bool,
                         cgWindow: () -> CGWindowFacts?,
                         isResizable: () -> Bool? = { false },
                         isSiriAffordance: () -> Bool = { false }) -> Verdict {
        guard role == kAXWindowRole as String else { return .dropped(.role) }
        if isQuickLookSubrole(subrole) {
            if isModal { return .dropped(.modal) }
            if isFullScreen() { return .dropped(.fullScreen) }
            guard let cg = cgWindow(), quickLookLayers.contains(cg.layer), cg.alpha > 0.01 else {
                return .dropped(.noVisibleWindow)
            }
            return .quickLookPanel
        }
        let standardSubrole = subrole == nil || subrole == kAXStandardWindowSubrole as String
        if isRegularApp, !isModal, standardSubrole { return .standard }
        if let subrole, deniedSubroles.contains(subrole) { return .dropped(.subrole) }
        guard let cg = cgWindow(), cg.alpha > 0.01 else { return .dropped(.noVisibleWindow) }
        guard cg.size.width >= minimumPopUpSide, cg.size.height >= minimumPopUpSide else {
            return .dropped(.tooSmall)
        }
        guard popUpLayers(isRegularApp: isRegularApp).contains(cg.layer) else { return .dropped(.layer) }
        // an accessory app's settings window tiles like any app's. fixed
        // size ones (About This Mac) stay pop-ups
        if !isRegularApp, !isModal, standardSubrole, cg.layer == Int(CGWindowLevelForKey(.normalWindow)),
           isResizable() != false {
            return .standard
        }
        if !isModal, subrole == kAXDialogSubrole as String, isSiriAffordance() {
            return .dropped(.siriAffordance)
        }
        return .popUp
    }
}
