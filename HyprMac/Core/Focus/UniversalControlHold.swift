// Universal Control moves this Mac's keyboard to an iPad or another Mac when
// the user clicks there, and makes itself the front app. The keyboard stays
// there after the pointer comes back. It returns only with a real click on
// this Mac: 53 of 53 hand-backs in a MacBook's log over 2026-11-29 and 30,
// none on a timeout (one waited 55 s), a key press or a pointer move.
// HyprMac's synthetic focus clicks (posted to the app's pid) never counted.
//
// It publishes where the keyboard and pointer are on the notify key
// `user.uid.<uid>.com.apple.universalcontrol.inputstate`: bit 0x1 is the
// keyboard away, 0x2 the pointer away.
//
// While the keyboard is away, hover keeps the dim, border and focus record
// on the window under the pointer, and leaves the front app alone: fronting
// a window then only made it look ready for keys that went to the iPad. The
// user's click hands the keyboard back and lands as usual. A hand-back with
// no click here (a disconnect, an app taking the front) gets the deferred
// front switch.

import CoreGraphics
import Foundation

/// Pure bookkeeping for the hold. `WindowManager` feeds it the notify state,
/// app activations, local pointer moves and presses, and asks `holdsKeyboard`
/// before a hover focus fronts anything.
struct UniversalControlHold {
    static let bundleID = "com.apple.universalcontrol"
    static func inputStateName(uid: uid_t = getuid()) -> String {
        "user.uid.\(uid).com.apple.universalcontrol.inputstate"
    }
    static let keyboardAway: UInt64 = 0x1
    static let pointerAway: UInt64 = 0x2

    enum Change: Equatable {
        case none
        /// the keyboard went to the other device
        case tookKeyboard
        /// the keyboard is back. `pointerBackFor` is how long the pointer had
        /// been back, nil when it never came back first. `byClick` is a local
        /// press since then: that click hands the keys back and lands on its
        /// own. `deferred` is hover's pick whose front switch waited
        case handedBack(pointerBackFor: TimeInterval?, byClick: Bool, deferred: CGWindowID?)
    }

    /// debug builds: another app plays Universal Control for live checks
    /// on a Mac with no iPad (`WindowManager`, debug notification)
    var standInBundleID: String?

    /// last value of the notify key
    private(set) var inputState: UInt64 = 0
    /// the key has published a nonzero state this run, so it is live on this
    /// macOS and decides alone. until then the front app stands in
    private(set) var inputStateLive = false
    /// Universal Control (or the stand-in) is the front app
    private(set) var frontmost = false
    private(set) var tookAt: TimeInterval?
    /// first local pointer move, or pointer bit cleared, while it holds the keys
    private(set) var pointerBackAt: TimeInterval?
    /// hover's latest pick while the keys were away
    private(set) var deferredWindowID: CGWindowID?
    private var lastPressAt: TimeInterval?

    /// The keyboard is on the other device.
    var holdsKeyboard: Bool {
        inputStateLive ? inputState & Self.keyboardAway != 0 : frontmost
    }

    mutating func inputStateChanged(_ state: UInt64, at now: TimeInterval) -> Change {
        let held = holdsKeyboard
        inputState = state
        if state != 0 { inputStateLive = true }
        if holdsKeyboard, state & Self.pointerAway == 0, pointerBackAt == nil, held {
            pointerBackAt = now
        }
        return transition(from: held, at: now)
    }

    mutating func activated(bundleID: String?, at now: TimeInterval) -> Change {
        let held = holdsKeyboard
        frontmost = bundleID != nil
            && (bundleID == Self.bundleID || bundleID == standInBundleID)
        return transition(from: held, at: now)
    }

    /// A pointer move on this Mac. Universal Control filters the pointer
    /// while it is on the other device, so a move here means it is back.
    /// true for the first move after the return.
    mutating func pointerMoved(at now: TimeInterval) -> Bool {
        guard holdsKeyboard, pointerBackAt == nil else { return false }
        pointerBackAt = now
        return true
    }

    /// A real mouse press on this Mac.
    mutating func notePress(at now: TimeInterval) {
        lastPressAt = now
    }

    enum HoverFocus: Equatable {
        /// front the window's app and make it key, as hover always does
        case front
        /// the dim, border and record only; the front switch waits
        case visualOnly
    }

    /// What a hover focus of `windowID` does now. While the keys are away
    /// it is remembered for the hand-back.
    mutating func hoverFocus(_ windowID: CGWindowID) -> HoverFocus {
        guard holdsKeyboard else { return .front }
        deferredWindowID = windowID
        return .visualOnly
    }

    enum FollowUp: Equatable {
        /// a click here took the keys back; it lands on its own
        case leaveToClick
        /// nothing waited: refocus under the pointer as after any activation
        case refocus
        /// front the window under the pointer, even though hover already
        /// recorded it. the app Universal Control fronts on its way out may
        /// have taken the record meanwhile
        case frontDeferred
        /// a keyboard action just moved focus; that pick stands
        case keepKeyboardPick
        /// the pointer moved and hover fronted a window itself since
        case hoverTookOver
    }

    /// What follows a hand-back, decided a moment after it so a press that
    /// arrives second still counts.
    static func followUp(byClick: Bool, pressedSince: Bool, buttonDown: Bool,
                         deferred: CGWindowID?, keyboardActionJustRan: Bool,
                         hoverFrontedSince: Bool = false) -> FollowUp {
        if byClick || pressedSince || buttonDown { return .leaveToClick }
        if keyboardActionJustRan { return .keepKeyboardPick }
        if hoverFrontedSince { return .hoverTookOver }
        return deferred == nil ? .refocus : .frontDeferred
    }

    /// A local press at or after `time`. The press and Universal Control's
    /// hand-back reach HyprMac in either order, so the caller asks again a
    /// moment after the hand-back.
    func pressed(since time: TimeInterval) -> Bool {
        guard let press = lastPressAt else { return false }
        return press >= time
    }

    private mutating func transition(from held: Bool, at now: TimeInterval) -> Change {
        switch (held, holdsKeyboard) {
        case (false, true):
            tookAt = now
            pointerBackAt = nil
            deferredWindowID = nil
            return .tookKeyboard
        case (true, false):
            let since = pointerBackAt ?? tookAt ?? now
            let change = Change.handedBack(pointerBackFor: pointerBackAt.map { now - $0 },
                                           byClick: pressed(since: since), deferred: deferredWindowID)
            tookAt = nil
            pointerBackAt = nil
            deferredWindowID = nil
            return change
        default:
            return .none
        }
    }
}
