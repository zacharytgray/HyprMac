// Universal Control keeps this Mac's keyboard for a moment after the pointer
// comes back from an iPad or another Mac. It takes the front when the
// keyboard leaves, and about 1.1 s after the pointer returns it fronts the
// app that had it before and lets the keys go. It does that only while it is
// still frontmost. Any other front switch first makes it log "Skipping key
// focus activation (no longer front-most)" and keep the keys until a real
// click on this Mac. Hover focus switched the front within that second, so
// keys and Hypr presses went nowhere until the next click.
//
// So hover focus waits while Universal Control is frontmost, and focus goes to
// the window under the pointer once it hands the keyboard back.

import Foundation

/// Pure bookkeeping for the hold. `WindowManager` feeds it app activations and
/// local pointer moves; the mouse tracker asks `holds(at:)`.
struct UniversalControlHold {
    static let bundleID = "com.apple.universalcontrol"
    /// longest hold after the pointer is back. it handed the keys back
    /// 1.1 s after the return on a MacBook (2026-11-30); past this, hover
    /// goes back to work rather than freeze
    static let maxHold: TimeInterval = 3

    enum Activation: Equatable {
        /// not about Universal Control
        case none
        /// it took the front: the keyboard went to the other device
        case tookFront
        /// another app took the front from it. `pointerBackFor` is how long
        /// the pointer had been back, nil when it never moved here
        case handedBack(pointerBackFor: TimeInterval?)
    }

    /// debug builds: another app plays Universal Control for live checks
    /// on a Mac with no iPad (`WindowManager`, debug notification)
    var standInBundleID: String?

    private(set) var frontmost = false
    /// first local pointer move while it was frontmost
    private(set) var pointerBackAt: TimeInterval?
    private var expiryNoted = false

    mutating func activated(bundleID: String?, at now: TimeInterval) -> Activation {
        if bundleID == Self.bundleID || (bundleID != nil && bundleID == standInBundleID) {
            let took = !frontmost
            frontmost = true
            pointerBackAt = nil
            expiryNoted = false
            return took ? .tookFront : .none
        }
        guard frontmost else { return .none }
        let back = pointerBackAt.map { now - $0 }
        frontmost = false
        pointerBackAt = nil
        expiryNoted = false
        return .handedBack(pointerBackFor: back)
    }

    /// A pointer move on this Mac. Universal Control filters the pointer
    /// while it is on the other device, so a move here means it is back.
    /// true for the first move after the return.
    mutating func pointerMoved(at now: TimeInterval) -> Bool {
        guard frontmost, pointerBackAt == nil else { return false }
        pointerBackAt = now
        return true
    }

    /// Hover and refocus wait. Always while the pointer is away; at most
    /// `maxHold` after it came back.
    func holds(at now: TimeInterval) -> Bool {
        guard frontmost else { return false }
        guard let back = pointerBackAt else { return true }
        return now - back < Self.maxHold
    }

    /// true once per hold, the first time it is found expired
    mutating func claimExpiry(at now: TimeInterval) -> Bool {
        guard frontmost, let back = pointerBackAt, now - back >= Self.maxHold, !expiryNoted else { return false }
        expiryNoted = true
        return true
    }
}
