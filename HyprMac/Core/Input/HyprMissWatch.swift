// Spots a physical Caps Lock press that never became Hypr. The keyboard
// reader (`PhysicalKeyMonitor`) sees the key below the remap; the event tap
// sees the F18 the remap makes. On a MacBook, 507 presses in a day reached
// the tap 0–31 ms after the keyboard's own down. A press with no `hypr ↓`
// inside `grace` was lost on the way, and the log line written then says
// what stood in the way: secure input, a disabled tap, a lost remap, a
// mouse button held, or another app's keyboard tap.

import AppKit
import Carbon

/// Pure bookkeeping for missed presses: which press missed, the rate limit
/// on the log line, and one secure input notice per run of misses. A run
/// (an "episode") lasts from the first miss to the next `hypr ↓`.
struct HyprMissWatch {
    /// longest wait for the F18 after the keyboard's own down
    static let grace: TimeInterval = 0.15
    /// the F18 can land a little before the keyboard reader's callback
    static let lead: TimeInterval = 0.05
    /// at most one full line this often; the rest are counted
    static let logInterval: TimeInterval = 10

    struct Miss: Equatable {
        let pressAt: TimeInterval
        /// first miss since Hypr last worked
        let startsEpisode: Bool
        /// write the full line now; false inside the rate limit
        let log: Bool
        /// misses not written since the last line, this one excluded
        let unlogged: Int
        /// misses so far in this run, this one included
        let episodeMisses: Int
    }

    struct Recovery: Equatable {
        let misses: Int
        /// from the first missed press to the `hypr ↓` that ended the run
        let duration: TimeInterval
    }

    private var lastHyprDown: TimeInterval?
    private var episodeStart: TimeInterval?
    private var episodeMisses = 0
    private var lastLogAt: TimeInterval?
    private var unlogged = 0
    private var noticeShown = false

    /// The tap saw Hypr go down. Ends a run of misses.
    mutating func hyprDown(at time: TimeInterval) -> Recovery? {
        lastHyprDown = time
        guard let start = episodeStart else { return nil }
        let recovery = Recovery(misses: episodeMisses, duration: time - start)
        episodeStart = nil
        episodeMisses = 0
        noticeShown = false
        return recovery
    }

    /// `grace` after a press: nil when a `hypr ↓` came with it.
    mutating func check(pressAt: TimeInterval, now: TimeInterval) -> Miss? {
        if let down = lastHyprDown, down >= pressAt - Self.lead { return nil }
        let starts = episodeStart == nil
        if starts {
            episodeStart = pressAt
            episodeMisses = 0
        }
        episodeMisses += 1
        let due = lastLogAt.map { now - $0 >= Self.logInterval } ?? true
        let skipped = unlogged
        if due {
            lastLogAt = now
            unlogged = 0
        } else {
            unlogged += 1
        }
        return Miss(pressAt: pressAt, startsEpisode: starts, log: due,
                    unlogged: due ? skipped : unlogged, episodeMisses: episodeMisses)
    }

    /// true once per run: the secure input notice goes up on the first
    /// miss that finds secure input on, not on each press after it.
    mutating func claimNotice() -> Bool {
        guard !noticeShown else { return false }
        noticeShown = true
        return true
    }

    /// Hypr key changed, paused, or the tap restarted: start clean.
    mutating func reset() {
        self = HyprMissWatch()
    }
}

/// Who holds Secure Event Input. While it is on, macOS gives event taps no
/// keys at all, HyprMac's included, and nothing can override it.
struct SecureInputState: Equatable {
    let enabled: Bool
    let pid: pid_t?
    let appName: String?

    static func read() -> SecureInputState {
        let enabled = IsSecureEventInputEnabled()
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        let users = IORegistryEntryCreateCFProperty(root, "IOConsoleUsers" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? [[String: Any]]
        let pid = enabled ? holderPID(consoleUsers: users ?? [], uid: getuid()) : nil
        let name = pid.flatMap { NSRunningApplication(processIdentifier: $0)?.localizedName }
        return SecureInputState(enabled: enabled, pid: pid, appName: name)
    }

    /// The holder from the registry's console user list. Not from
    /// `CGSessionCopyCurrentDictionary`: on macOS 15 its copy of the same
    /// key names the frontmost app, whoever holds secure input.
    static func holderPID(consoleUsers: [[String: Any]], uid: uid_t) -> pid_t? {
        for user in consoleUsers {
            guard (user["kCGSSessionUserIDKey"] as? NSNumber)?.uint32Value == uid,
                  let raw = user["kCGSSessionSecureInputPID"] as? NSNumber, raw.int32Value > 0 else { continue }
            return raw.int32Value
        }
        return nil
    }

    /// For the notice: the app by name when macOS says which one it is.
    var holderDescription: String {
        if let appName { return appName }
        if let pid { return "pid \(pid)" }
        return "another app"
    }
}

/// Another process's tap that can hold or drop keys before HyprMac's.
struct KeyTapInfo: Equatable {
    let pid: pid_t
    let name: String?
    let atHID: Bool
    let enabled: Bool

    // no latency: the list's latency fields read as hundreds of seconds for idle taps
    var description: String {
        "\(name ?? "?")(\(pid)) \(atHID ? "hid" : "session")\(enabled ? "" : " off")"
    }

    /// Active (filtering) taps of other processes that take key downs.
    /// Listen-only taps can't drop anything, so they're left out.
    static func readOthers() -> [KeyTapInfo] {
        var count: UInt32 = 0
        guard CGGetEventTapList(0, nil, &count) == .success, count > 0 else { return [] }
        var list = [CGEventTapInformation](repeating: CGEventTapInformation(), count: Int(count))
        guard CGGetEventTapList(count, &list, &count) == .success else { return [] }
        let own = getpid()
        let keyDown = CGEventMask(1) << CGEventType.keyDown.rawValue
        return list.prefix(Int(count)).compactMap { tap in
            guard tap.tappingProcess != own,
                  tap.options == .defaultTap,
                  tap.eventsOfInterest & keyDown != 0,
                  // a per-app tap only sees that app's events; annotated taps come after ours
                  tap.processBeingTapped == 0,
                  tap.tapPoint == .cghidEventTap || tap.tapPoint == .cgSessionEventTap else { return nil }
            let name = NSRunningApplication(processIdentifier: tap.tappingProcess)?.localizedName
            return KeyTapInfo(pid: tap.tappingProcess, name: name, atHID: tap.tapPoint == .cghidEventTap,
                              enabled: tap.enabled)
        }
    }
}

/// The remap as the event system holds it right now.
enum HyprRemapState: Equatable {
    case present
    case missing
    case unreadable

    static func read(_ raw: Any?) -> HyprRemapState {
        guard let list = KeyMappingMerge.parse(raw) else { return .unreadable }
        return list.contains(KeyMappingMerge.ours) ? .present : .missing
    }

    /// Keyboards whose own copy lacks the remap: Caps Lock there stays
    /// Caps Lock (#103). A keyboard with no copy at all counts too.
    static func keyboardsWithout(_ keyboards: [HIDKeyboardMapping]) -> [String] {
        keyboards.filter { kb in
            guard kb.hasList else { return true }
            guard let list = kb.list else { return false }
            return !list.contains(KeyMappingMerge.ours)
        }.map(\.name)
    }
}

/// Everything the miss line reports. Built on main from live reads; the
/// line itself is pure so tests can pin it.
struct HyprMissReport {
    var miss: HyprMissWatch.Miss
    var secureInput: SecureInputState
    /// nil when there is no tap
    var tapEnabled: Bool?
    /// seconds since the tap last saw any key or modifier; nil if never
    var lastKeyEventAgo: TimeInterval?
    var hidButtonDown: Bool
    var sessionButtonDown: Bool
    var hyprMacButtonDown: Bool
    var menuTracking: Bool
    /// seconds since HyprMac's last synthetic focus click, and its target
    var lastSyntheticClickAgo: TimeInterval?
    var lastSyntheticClickTarget: String?
    var remap: HyprRemapState
    var keyboardsWithoutRemap: [String]
    var otherKeyTaps: [KeyTapInfo]
    var frontmost: String?

    var line: String {
        func ago(_ t: TimeInterval?) -> String { t.map { String(format: "%.2fs ago", $0) } ?? "never" }
        var parts: [String] = []
        let secure = secureInput.enabled
            ? "on holder=\(secureInput.appName ?? "?")(\(secureInput.pid.map(String.init) ?? "?"))"
            : "off"
        parts.append("secureInput=\(secure)")
        parts.append("tap=\(tapEnabled.map { $0 ? "enabled" : "DISABLED" } ?? "none")")
        parts.append("tapLastKey=\(ago(lastKeyEventAgo))")
        parts.append("mouse hid=\(hidButtonDown ? "down" : "up") session=\(sessionButtonDown ? "down" : "up") "
                     + "hyprmac=\(hyprMacButtonDown ? "down" : "up") menuTracking=\(menuTracking)")
        parts.append("lastSyntheticClick=\(ago(lastSyntheticClickAgo))"
                     + (lastSyntheticClickTarget.map { " \($0)" } ?? ""))
        parts.append("remap=\(remap)")
        if !keyboardsWithoutRemap.isEmpty {
            parts.append("keyboardsWithoutRemap=[\(keyboardsWithoutRemap.joined(separator: ", "))]")
        }
        parts.append("keyTaps=[\(otherKeyTaps.map(\.description).joined(separator: "; "))]")
        parts.append("front=\(frontmost ?? "?")")
        let count = "miss \(miss.episodeMisses) of this run"
            + (miss.unlogged > 0 ? "; \(miss.unlogged) earlier miss(es) not logged" : "")
        return "hypr miss: Caps Lock went down with no hypr ↓ within \(Int(HyprMissWatch.grace * 1000)) ms "
            + "(\(count)) — " + parts.joined(separator: " ")
    }
}
