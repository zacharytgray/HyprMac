// Per-window min-size bookkeeping for the tiling subsystem. macOS apps
// do not expose reliable `AXMinimumSize`; this class learns the actual
// floor from `FrameReadbackPoller`'s guarded readback evidence and
// remembers it for subsequent layout decisions.

import Cocoa

/// Where a remembered minimum came from.
///
/// `seeded` is a hint: `AXMinimumSize` or a per-bundle-id guess. Nothing
/// has refused a smaller frame, so it is a starting estimate only.
/// `observed` is a bound the app actually refused to shrink below, on the
/// axis it refused, read back at the origin it was told to sit at.
/// `appHint` is another window of the same app's `observed` bound, carried
/// over so a second Outlook window does not have to prove the same floor
/// with its own visible resize. It is stronger than a guess and weaker than
/// evidence: fit checks honour it, the refusal diagnostics name it as its
/// own `appHint` source, and an explicit user request (a float→tile, a
/// move, a tiled drag) sets it aside the way it sets an `observed` bound
/// aside — it is somebody else's evidence, and this window has never been
/// asked. A window that declares a smaller floor of its own is held to that
/// instead. An open or save panel, and a window that declares one fixed
/// size, never feed the hint.
enum MinSizeProvenance: String {
    case seeded, observed, appHint
}

/// A length a window kept on one axis while it took every other part of its
/// frame: a fixed or maximum size no larger slot can hold. Raycast's
/// Settings window stays 960 wide whatever it is asked.
struct FixedSize: Equatable, Codable {
    enum Axis: String, Codable { case width, height }
    let bundleID: String?
    let axis: Axis
    let length: CGFloat

    func matches(_ size: CGSize) -> Bool {
        abs((axis == .width ? size.width : size.height) - length) <= 1
    }
}

/// Per-window min-size memory.
///
/// macOS apps with hard minimums (Spotify, Messages, Xcode) refuse to
/// shrink past a UI-state-dependent floor that AX does not surface up
/// front. When a readback survives the learning guards in
/// `FrameReadbackPoller`, the observed size becomes the new known min
/// until a later layout witnesses an even tighter accepted resize and
/// lowers the bound.
///
/// Per-axis evidence is kept per axis. Zero on an axis means nothing has
/// refused anything there, and a fit check reads it as no constraint.
///
/// A window with no entry of its own starts from its app's hint when one
/// of the app's other windows has refused something. A hint rises on a
/// refusal and falls when any of the app's windows, with an entry or
/// without, accepts a smaller size, so one stubborn window cannot speak for
/// the app forever. Hints live in memory only and are
/// keyed by bundle id; an empty id names no app, and nothing persists
/// across a restart.
///
/// Hysteresis on both ends:
/// - Record: only raises, and only on the axis the app refused. A seeded
///   hint is replaced rather than merged, so an axis nothing refused does
///   not inherit a guess and call it evidence. An app hint's other axis is
///   kept unless this window just took a smaller size there: the hint is
///   another window's refusal, and dropping it sends the next pass into
///   the slot that axis already ruled out.
/// - Lower: requires an accepted size at least
///   `lowerMinSizeAcceptedDeltaPx` below the current bound — sub-pixel
///   accepts cannot ratchet the floor down.
///
/// The memory is mirrored back onto each `HyprWindow.observedMinSize` and
/// `HyprWindow.minSizeProvenance`. Only this class reads the mirror: `prime`
/// seeds from it for a window with no entry, and `minimumSize` falls back to it.
class MinSizeMemory {
    /// One remembered minimum and what kind of evidence produced it.
    struct Entry: Equatable {
        var size: CGSize
        var provenance: MinSizeProvenance
    }

    private var known: [CGWindowID: Entry] = [:]
    /// Per-axis max of every `observed` bound this app's windows have
    /// produced, keyed by bundle id. Memory only: a restart starts over,
    /// because a floor depends on the UI state the window was in.
    private var appHints: [String: CGSize] = [:]
    /// Axes of an `observed` entry that still hold the app's hint rather
    /// than the window's own refusal. They count in fit checks like the
    /// rest of the entry, but they never feed the app's hint back.
    private var carriedHintAxes: [CGWindowID: Set<FixedSize.Axis>] = [:]
    /// Axes of an `observed` entry raised only by a position-first readback
    /// that was short on its other axis or still at its size from before the
    /// write, each with the window's own bound there from before that raise.
    /// Such a floor counts like any other. It may be where the window stood,
    /// not a floor, so an accepted size below it drops it back to that
    /// earlier bound instead of lowering it to the size taken. A settled refusal on the axis confirms it.
    private var provisionalAxes: [CGWindowID: [FixedSize.Axis: CGFloat]] = [:]
    /// The floor a window declares to WindowServer, nil when it declares
    /// none or the read failed. Only caps a borrowed hint: a declared floor
    /// is not proof, so it never raises anything. Production reads
    /// `DeclaredSizeLimits`; tests leave it off so fake ids never reach a
    /// real window.
    var declaredMinimum: (CGWindowID) -> CGSize? = { _ in nil }
    /// A window that declares min equal to max (`DeclaredSizeLimits
    /// .isFixedSize`). It floats on admission, but a readback can still
    /// reach here (a float rule changed, an earlier admission); its size is
    /// its own, like a file panel's. Off in tests, as above.
    var declaresFixedSize: (CGWindowID) -> Bool = { _ in false }
    /// Windows that kept their own length on an axis, see `FixedSize`.
    private var fixedWindows: [CGWindowID: FixedSize] = [:]
    /// Unproven evidence waiting for the retry to show it again.
    private var fixedSuspects: [CGWindowID: FixedSize] = [:]
    /// The same evidence per app: a new window of that app opening at that
    /// length floats without a write. Kept across restarts when the engine
    /// is given a store, oldest out past the cap.
    private(set) var fixedAppHints: [FixedSize] = [] {
        didSet {
            if fixedAppHints != oldValue { onFixedAppHintsChanged?(fixedAppHints) }
        }
    }
    var onFixedAppHintsChanged: (([FixedSize]) -> Void)?
    static let fixedAppHintCap = 64

    func restoreFixedAppHints(_ hints: [FixedSize]) {
        fixedAppHints = Array(hints.filter { $0.bundleID != nil }.suffix(Self.fixedAppHintCap))
    }

    /// Everything currently remembered, for the state dump.
    var snapshot: [CGWindowID: Entry] { known }

    func entry(for windowID: CGWindowID) -> Entry? { known[windowID] }

    /// Sync this map and the window's mirror. If we already have a recorded
    /// bound, push it onto the window; otherwise take the app's hint if its
    /// siblings have produced one, and failing that a usable AX-seeded value
    /// as our starting estimate. Both are marked as the hints they are.
    ///
    /// The app's hint outranks the AX seed: one of this app's own windows
    /// actually refused that size, while the seed is a number the app
    /// published without being asked.
    ///
    /// The window's own declared floor outranks the hint where it is
    /// smaller. Zed's Open panel refused 829 wide; its main window declares
    /// 360 and takes 360. A declared floor often arrives after the window
    /// does, so a borrowed entry is capped again on every prime.
    func prime(_ windows: [HyprWindow]) {
        for window in windows {
            if let entry = known[window.windowID] {
                mirror(entry.provenance == .appHint ? capBorrowed(entry, of: window) : entry,
                       onto: window)
                continue
            }
            var candidate: Entry?
            if let bundleID = window.bundleID, !bundleID.isEmpty,
               let hint = appHints[bundleID], isUsable(hint) {
                candidate = Entry(size: capped(hint, for: window), provenance: .appHint)
            } else if let seeded = window.observedMinSize, isUsable(seeded) {
                candidate = Entry(size: seeded, provenance: window.minSizeProvenance)
            }
            guard let entry = candidate else { continue }
            known[window.windowID] = entry
            mirror(entry, onto: window)
            hyprLog(.debug, .lifecycle, "min-size record: wid=\(window.windowID) "
                    + "old=none new=\(Self.text(entry.size)) axis=width+height "
                    + "source=\(entry.provenance.rawValue)")
        }
    }

    func forget(windowID: CGWindowID) {
        known.removeValue(forKey: windowID)
        carriedHintAxes.removeValue(forKey: windowID)
        provisionalAxes.removeValue(forKey: windowID)
        fixedWindows.removeValue(forKey: windowID)
        fixedSuspects.removeValue(forKey: windowID)
    }

    func recordFixedSize(_ window: HyprWindow, axis: FixedSize.Axis, length: CGFloat,
                         target: CGSize, proven: Bool = true) {
        let bundleID = window.bundleID.flatMap { $0.isEmpty ? nil : $0 }
        let fixed = FixedSize(bundleID: bundleID, axis: axis, length: length)
        if !proven {
            let earlier = fixedSuspects.updateValue(fixed, forKey: window.windowID)
            guard let earlier, earlier.axis == axis, abs(earlier.length - length) <= 1 else {
                hyprLog(.debug, .tiling, "fixed-size suspect: wid=\(window.windowID) "
                        + "axis=\(axis.rawValue) length=\(String(format: "%g", Double(length)))")
                return
            }
        }
        fixedSuspects.removeValue(forKey: window.windowID)
        fixedWindows[window.windowID] = fixed
        if bundleID != nil {
            fixedAppHints = Array((fixedAppHints.filter { $0 != fixed } + [fixed])
                .suffix(Self.fixedAppHintCap))
        }
        hyprLog(.notice, .tiling, "fixed-size record: wid=\(window.windowID) "
                + "bundle=\(bundleID ?? "none") axis=\(axis.rawValue) "
                + "length=\(String(format: "%g", Double(length))) target=\(Self.text(target))")
    }

    /// What keeps `window` out of a slot: its own record, or its app's hint
    /// for the length it is standing at now.
    func fixedSize(for window: HyprWindow) -> FixedSize? {
        if let own = fixedWindows[window.windowID] { return own }
        guard let bundleID = window.bundleID, !bundleID.isEmpty,
              let size = window.cachedFrame?.size else { return nil }
        return fixedAppHints.last { $0.bundleID == bundleID && $0.matches(size) }
    }

    /// The user tiled the window by hand, so neither it nor its app's hint
    /// for that length speaks for it any more. A refusal records them again.
    func forgetFixedSize(_ window: HyprWindow) {
        fixedSuspects.removeValue(forKey: window.windowID)
        guard let fixed = fixedSize(for: window) else { return }
        fixedWindows.removeValue(forKey: window.windowID)
        fixedAppHints.removeAll { $0 == fixed }
    }

    func minimumSize(for window: HyprWindow?) -> CGSize {
        guard let window else { return .zero }
        return known[window.windowID]?.size ?? window.observedMinSize ?? .zero
    }

    /// Record a settled min-size conflict that passed `FrameReadbackPoller`'s
    /// learning guards. Raises the bound on whichever axis the app refused;
    /// never lowers from here.
    ///
    /// A seeded hint is not a floor, so real evidence replaces it instead of
    /// merging with it: the axis this readback did not refuse goes back to
    /// unknown rather than keeping a guess under an `observed` label.
    ///
    /// An app hint is a floor, only another window's. Its axis this readback
    /// did not refuse stays, carried, unless the window just took a size
    /// below it there. Dia's hint said 500x446; its next window refused the
    /// height, and with the width forgotten the retry split the same leaf
    /// the other way and watched it refuse 500 as well.
    ///
    /// An open or save panel keeps its refusal to itself. AppKit's panel
    /// declares a floor sized for its file browser, and it is admitted as a
    /// standard window, so its 829 pt would otherwise become every Zed
    /// window's floor.
    ///
    /// A `provisional` readback records the same floor, marked as one an
    /// accepted size can drop (see `provisionalAxes`).
    ///
    /// - Returns: `true` when an entry was written, so the caller can stamp
    ///   when the evidence arrived.
    @discardableResult
    func recordObserved(_ window: HyprWindow,
                        target: CGSize,
                        actual: CGSize,
                        widthConflict: Bool,
                        heightConflict: Bool,
                        phase: FrameSizingPhase,
                        sharedWithApp: Bool = true,
                        provisional: Bool = false) -> Bool {
        let id = window.windowID
        let existing = known[id]
        let carried = carriedHintAxes[id] ?? []
        // the window's own refusals, and the hint it carries beside them
        var own = CGSize.zero
        var hint = CGSize.zero
        switch existing?.provenance {
        case .observed?:
            own = existing?.size ?? .zero
            if carried.contains(.width) { hint.width = own.width; own.width = 0 }
            if carried.contains(.height) { hint.height = own.height; own.height = 0 }
        case .appHint?:
            hint = existing?.size ?? .zero
        default:
            break
        }
        let evidence = CGSize(
            width: widthConflict ? max(own.width, actual.width) : own.width,
            height: heightConflict ? max(own.height, actual.height) : own.height
        )
        // the hint stands on an axis this window has said nothing about, and
        // falls where it just took less
        let delta = TilingConfig.lowerMinSizeAcceptedDeltaPx
        var keep: Set<FixedSize.Axis> = []
        if evidence.width == 0, hint.width > 0, actual.width >= hint.width - delta { keep.insert(.width) }
        if evidence.height == 0, hint.height > 0, actual.height >= hint.height - delta { keep.insert(.height) }
        let updated = CGSize(width: keep.contains(.width) ? hint.width : evidence.width,
                             height: keep.contains(.height) ? hint.height : evidence.height)
        let axis = FrameReadbackPoller.axis(width: widthConflict, height: heightConflict)
        let old = existing.map { "\(Self.text($0.size)) source=\($0.provenance.rawValue)" } ?? "none"
        guard isUsable(updated) else {
            hyprLog(.debug, .lifecycle, "min-size record: wid=\(id) "
                    + "old=\(old) target=\(Self.text(target)) actual=\(Self.text(actual)) "
                    + "axis=\(axis) phase=\(phase.rawValue) source=readback refused=unusable")
            return false
        }
        let entry = Entry(size: updated, provenance: .observed)
        known[id] = entry
        carriedHintAxes[id] = keep.isEmpty ? nil : keep
        mirror(entry, onto: window)
        markProvisional(window, refused: (widthConflict, heightConflict), own: own,
                        updated: updated, provisional: provisional)
        // an open or save panel's floor is the panel's, not the app's, and
        // so is a fixed-size window's
        let filePanel = sharedWithApp && window.isFilePanel
        let fixedSize = sharedWithApp && !filePanel && declaresFixedSize(id)
        let shared = sharedWithApp && !filePanel && !fixedSize
        // a carried axis is the app's own hint; it does not raise itself
        if shared { rememberAppHint(for: window, evidence) }
        hyprLog(.debug, .lifecycle, "min-size record: wid=\(id) "
                + "old=\(old) new=\(Self.text(updated)) target=\(Self.text(target)) "
                + "actual=\(Self.text(actual)) axis=\(axis) phase=\(phase.rawValue) "
                + "source=readback" + (shared ? "" : " shared=false")
                + (filePanel ? " filePanel=true" : "")
                + (fixedSize ? " fixedSize=true" : "")
                + (keep.isEmpty ? "" : " kept-hint=" + keep.map(\.rawValue).sorted().joined(separator: "+")))
        return true
    }

    /// An accepted readback at least `lowerMinSizeAcceptedDeltaPx` smaller than
    /// the recorded bound unlocks a new (lower) bound. without this, a
    /// previously-recorded high mark would never relax even after the app
    /// learns to shrink (e.g., after a window-mode toggle in Xcode).
    ///
    /// Lowering relaxes an estimate, it does not establish a constraint, so
    /// the entry keeps the provenance it had. An accepted size equal to the
    /// bound changes nothing: a window that only ever fits its whole slot
    /// accepts its whole slot, which is not evidence it can be smaller.
    ///
    /// The app's hint comes down first, whatever this window remembers: a
    /// size any of the app's windows took is evidence about the app. Zed's
    /// main window had no entry, took 659 pt, and the hint stayed at 829.
    func lowerIfAccepted(_ window: HyprWindow, actual: CGSize) {
        lowerAppHint(for: window, accepted: actual)
        guard let existing = known[window.windowID] else { return }
        let knownSize = existing.size
        guard actual.width < knownSize.width - TilingConfig.lowerMinSizeAcceptedDeltaPx
            || actual.height < knownSize.height - TilingConfig.lowerMinSizeAcceptedDeltaPx else { return }
        let lowered = CGSize(width: min(knownSize.width, actual.width),
                             height: min(knownSize.height, actual.height))
        let updated = droppingProvisional(window, from: knownSize, lowered: lowered, accepted: actual)
        let axis = FrameReadbackPoller.axis(width: updated.width < knownSize.width,
                                            height: updated.height < knownSize.height)
        if isUsable(updated) {
            let entry = Entry(size: updated, provenance: existing.provenance)
            known[window.windowID] = entry
            mirror(entry, onto: window)
            hyprLog(.debug, .lifecycle, "min-size lower: wid=\(window.windowID) "
                    + "old=\(Self.text(knownSize)) new=\(Self.text(updated)) "
                    + "actual=\(Self.text(actual)) axis=\(axis) "
                    + "source=accepted was=\(existing.provenance.rawValue)")
        } else {
            known.removeValue(forKey: window.windowID)
            carriedHintAxes.removeValue(forKey: window.windowID)
            provisionalAxes.removeValue(forKey: window.windowID)
            window.observedMinSize = nil
            window.minSizeProvenance = .seeded
            hyprLog(.debug, .lifecycle, "min-size lower: wid=\(window.windowID) "
                    + "old=\(Self.text(knownSize)) new=none "
                    + "actual=\(Self.text(actual)) axis=\(axis) "
                    + "source=accepted was=\(existing.provenance.rawValue)")
        }
    }

    /// The window has been measured under a pass that set its app's hint
    /// aside, and it took `accepted`. Another window's evidence is no longer
    /// the best thing known about it, so the entry becomes its own.
    ///
    /// Per axis, and never upward: acceptance is not a refusal, so an axis
    /// the hint said nothing about stays unknown and one it did say
    /// something about comes down to what this window actually took.
    func adoptOwnEvidence(_ window: HyprWindow, accepted: CGSize) {
        guard let existing = known[window.windowID], existing.provenance == .appHint else { return }
        let old = existing.size
        let updated = CGSize(width: old.width > 0 ? min(old.width, accepted.width) : 0,
                             height: old.height > 0 ? min(old.height, accepted.height) : 0)
        lowerAppHint(for: window, accepted: accepted)
        guard isUsable(updated) else {
            known.removeValue(forKey: window.windowID)
            window.observedMinSize = nil
            window.minSizeProvenance = .seeded
            return
        }
        let entry = Entry(size: updated, provenance: .observed)
        known[window.windowID] = entry
        mirror(entry, onto: window)
        hyprLog(.debug, .lifecycle, "min-size record: wid=\(window.windowID) "
                + "old=\(Self.text(old)) new=\(Self.text(updated)) "
                + "actual=\(Self.text(accepted)) source=own-measurement was=appHint")
    }

    /// Lower the owning app's hint to a size one of its windows accepted.
    ///
    /// A hint rises on refusals and falls on accepted smaller sizes: one
    /// window's floor is not the app's floor, and without this a single
    /// stubborn window would speak for every window the app ever opens.
    /// Per-axis, same delta as the per-window lowering, and an axis the
    /// accept says nothing about (zero) is left alone. An open or save
    /// panel's sizes are the panel's, so they never move the hint; it is
    /// asked only when the hint would come down, so discovery pays nothing.
    private func lowerAppHint(for window: HyprWindow, accepted: CGSize) {
        guard let bundleID = window.bundleID, !bundleID.isEmpty,
              let existing = appHints[bundleID] else { return }
        let delta = TilingConfig.lowerMinSizeAcceptedDeltaPx
        let lowered = CGSize(
            width: accepted.width > 0 && accepted.width < existing.width - delta
                ? accepted.width : existing.width,
            height: accepted.height > 0 && accepted.height < existing.height - delta
                ? accepted.height : existing.height)
        guard lowered != existing else { return }
        if window.isFilePanel || declaresFixedSize(window.windowID) {
            hyprLog(.debug, .lifecycle, "min-size app hint: bundle=\(bundleID) "
                    + "old=\(Self.text(existing)) kept from=\(window.windowID) "
                    + "actual=\(Self.text(accepted)) source=accepted "
                    + (window.isFilePanel ? "filePanel=true" : "fixedSize=true"))
            return
        }
        if isUsable(lowered) {
            appHints[bundleID] = lowered
        } else {
            appHints.removeValue(forKey: bundleID)
        }
        hyprLog(.debug, .lifecycle, "min-size app hint: bundle=\(bundleID) "
                + "old=\(Self.text(existing)) new=\(isUsable(lowered) ? Self.text(lowered) : "none") "
                + "from=\(window.windowID) source=accepted")
    }

    /// Raise the owning app's hint to cover what this window refused.
    ///
    /// Only real evidence feeds the hint — a hint never feeds itself, so an
    /// `appHint` entry cannot ratchet the app's floor upward through window
    /// after window. Per-axis max, because one window may have refused on
    /// width and another on height.
    private func rememberAppHint(for window: HyprWindow, _ size: CGSize) {
        guard let bundleID = window.bundleID, !bundleID.isEmpty else { return }
        let existing = appHints[bundleID] ?? .zero
        let raised = CGSize(width: max(existing.width, size.width),
                            height: max(existing.height, size.height))
        guard raised != existing else { return }
        appHints[bundleID] = raised
        hyprLog(.debug, .lifecycle, "min-size app hint: bundle=\(bundleID) "
                + "old=\(existing == .zero ? "none" : Self.text(existing)) "
                + "new=\(Self.text(raised)) from=\(window.windowID)")
    }

    /// `hint` held to the window's own declared floor, per axis. An axis it
    /// declares nothing on (0, or the 1 pt a window with no floor reports)
    /// keeps the hint.
    private func capped(_ hint: CGSize, for window: HyprWindow) -> CGSize {
        guard let declared = declaredMinimum(window.windowID) else { return hint }
        return CGSize(width: declared.width > 1 ? min(hint.width, declared.width) : hint.width,
                      height: declared.height > 1 ? min(hint.height, declared.height) : hint.height)
    }

    /// A borrowed entry capped again, now that the window may have declared
    /// its floor. Stored and logged when it came down.
    private func capBorrowed(_ entry: Entry, of window: HyprWindow) -> Entry {
        let size = capped(entry.size, for: window)
        guard size != entry.size else { return entry }
        let lowered = Entry(size: size, provenance: .appHint)
        known[window.windowID] = lowered
        hyprLog(.notice, .lifecycle, "min-size app hint capped: wid=\(window.windowID) "
                + "old=\(Self.text(entry.size)) new=\(Self.text(size)) source=declared")
        return lowered
    }

    /// Keep `provisionalAxes` in step with a record. A provisional readback
    /// that raised a refused axis marks it, keeping the bound from before the
    /// first such raise. A settled refusal on an axis confirms whatever the
    /// axis holds. An axis left at zero has nothing to mark.
    private func markProvisional(_ window: HyprWindow, refused: (width: Bool, height: Bool),
                                 own: CGSize, updated: CGSize, provisional: Bool) {
        let id = window.windowID
        var marks = provisionalAxes[id] ?? [:]
        for axis in [FixedSize.Axis.width, .height] {
            let isRefused = axis == .width ? refused.width : refused.height
            let before = axis == .width ? own.width : own.height
            let after = axis == .width ? updated.width : updated.height
            if after <= 0 {
                marks[axis] = nil
            } else if isRefused, !provisional, marks[axis] != nil {
                marks[axis] = nil
                hyprLog(.notice, .lifecycle, "min-size provisional confirmed: wid=\(id) "
                        + "axis=\(axis.rawValue) floor=\(String(format: "%g", Double(after)))")
            } else if isRefused, provisional, after > before, marks[axis] == nil {
                marks[axis] = before
            }
        }
        provisionalAxes[id] = marks.isEmpty ? nil : marks
        if provisional, let marked = provisionalAxes[id] {
            hyprLog(.notice, .lifecycle, "min-size provisional: wid=\(id) floor=\(Self.text(updated)) "
                    + "axes=\(marked.keys.map(\.rawValue).sorted().joined(separator: "+")) "
                    + "— position-first and may not have settled; an accepted size below drops it")
        }
    }

    /// `lowered` with each provisional axis the window just took a size
    /// below put back to the bound it had before the provisional raise, and
    /// that bound lowered the ordinary way if the size taken is under it.
    private func droppingProvisional(_ window: HyprWindow, from knownSize: CGSize,
                                     lowered: CGSize, accepted: CGSize) -> CGSize {
        let id = window.windowID
        guard var marks = provisionalAxes[id] else { return lowered }
        let delta = TilingConfig.lowerMinSizeAcceptedDeltaPx
        var updated = lowered
        for (axis, before) in marks {
            let floor = axis == .width ? knownSize.width : knownSize.height
            let took = axis == .width ? accepted.width : accepted.height
            guard took < floor - delta else { continue }
            let value = took < before - delta ? min(before, took) : before
            if axis == .width { updated.width = value } else { updated.height = value }
            marks[axis] = nil
            hyprLog(.notice, .lifecycle, "min-size provisional dropped: wid=\(id) axis=\(axis.rawValue) "
                    + "floor=\(String(format: "%g", Double(floor))) took=\(String(format: "%g", Double(took))) "
                    + "new=\(String(format: "%g", Double(value)))")
        }
        provisionalAxes[id] = marks.isEmpty ? nil : marks
        return updated
    }

    private func mirror(_ entry: Entry, onto window: HyprWindow) {
        window.observedMinSize = entry.size
        window.minSizeProvenance = entry.provenance
    }

    private static func text(_ size: CGSize) -> String {
        String(format: "%gx%g", Double(size.width), Double(size.height))
    }

    /// Reject NaN, infinities, fully-zero sizes, and bogus AX sentinels.
    private func isUsable(_ size: CGSize) -> Bool {
        size.width.isFinite && size.height.isFinite && (size.width > 0 || size.height > 0)
            && size.width < TilingConfig.usableMinSizeMaxPx
            && size.height < TilingConfig.usableMinSizeMaxPx
    }
}
