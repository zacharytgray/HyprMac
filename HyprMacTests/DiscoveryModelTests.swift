import XCTest
@testable import HyprMac

/// Runs the real discovery service against a small model of a desktop,
/// through every sequence of events up to a depth, and checks after each
/// poll what must hold whatever happened before.
///
/// The service has several ways to keep a missing window (unreadable, still
/// listed, a tab switch, a full-screen Space, the mass-gone guard, a locked
/// session), and each is tested on its own elsewhere. This is for what they
/// do to each other. A failure prints the shortest sequence that breaks a
/// rule. `HYPRMAC_MODEL_DEPTH=4` takes ten seconds and finds more.
final class DiscoveryModelTests: XCTestCase {

    /// AX's answer per window, from the model.
    private final class ModelAccessibility: AccessibilityManager {
        var answer: (CGWindowID) -> AccessibilityManager.HiddenWindowState? = { _ in nil }
        override func hiddenWindowState(windowID: CGWindowID, pid: pid_t) -> AccessibilityManager.HiddenWindowState? {
            answer(windowID)
        }
        override func isBackingOff(pid: pid_t) -> Bool { false }
        override var secondsUntilABackoffEnds: TimeInterval? { nil }
    }

    private enum Event: CustomStringConvertible, Equatable {
        case lock, unlock
        /// the walk sees nothing and no app answers, as right after a wake
        case blank, unblank
        case close(CGWindowID), minimize(CGWindowID), restore(CGWindowID)
        /// off the screen, still listed by its app
        case leave(CGWindowID)
        case wait

        var description: String {
            switch self {
            case .lock: return "lock"
            case .unlock: return "unlock"
            case .blank: return "blank"
            case .unblank: return "unblank"
            case .close(let w): return "close \(w)"
            case .minimize(let w): return "minimize \(w)"
            case .restore(let w): return "restore \(w)"
            case .leave(let w): return "leave \(w)"
            case .wait: return "wait 6s"
            }
        }
    }

    private enum Place { case shown, minimized, away, closed }

    private final class Desk {
        // two windows of one app, two of another, one of a third
        static let owners: [CGWindowID: pid_t] = [1: 100, 2: 100, 3: 200, 4: 200, 5: 300]
        var place: [CGWindowID: Place] = Dictionary(uniqueKeysWithValues: owners.keys.map { ($0, .shown) })
        var locked = false
        var blank = false
        var clock = Date(timeIntervalSinceReferenceDate: 0)
        let cache = WindowStateCache()
        private let access = ModelAccessibility()
        let service: WindowDiscoveryService
        var trace: [String] = []
        /// polls in a row that saw a blank desktop while unlocked
        var blankPolls = 0
        /// windows missing at every unlocked poll since, with the first one's time
        var missingSince: [CGWindowID: Date] = [:]

        /// what AX says of an open window while the session is interrupted:
        /// a locked session lists none, sleeping displays may list them all
        let lockedAnswer: AccessibilityManager.HiddenWindowState

        init(lockedAnswer: AccessibilityManager.HiddenWindowState) {
            self.lockedAnswer = lockedAnswer
            let display = DisplayManager()
            service = WindowDiscoveryService(
                stateCache: cache, accessibility: access, displayManager: display,
                workspaceManager: WorkspaceManager(displayManager: display),
                bundleIDForPID: { "app\($0)" }, isWindowSizeSettable: { _ in true },
                windowTitle: { _ in nil }, hasCloseButton: { _ in true })
            service.now = { [unowned self] in self.clock }
            service.onScreenWindows = { [] }
            access.answer = { [unowned self] id in
                if self.dark { return self.locked ? self.lockedAnswer : nil }
                switch self.place[id]! {
                case .shown, .away: return .present
                case .minimized: return .minimized
                case .closed: return .absent
                }
            }
            service.isOrderedOutBesideAnother = { [unowned self] id, pid in
                func off(_ id: CGWindowID) -> Bool { self.place[id] != .closed && (self.dark || self.place[id] != .shown) }
                return off(id) && Self.owners.contains { $0.key != id && $0.value == pid && off($0.key) }
            }
            service.elementAnswers = { [unowned self] id, _ in self.place[id] != .closed }
            _ = poll()
        }

        var dark: Bool { locked || blank }
        var shown: Set<CGWindowID> { dark ? [] : Set(place.filter { $0.value == .shown }.keys) }

        /// answers no AX read. 100, 200 and 300 can be real processes here
        private static let noApp = AXUIElementCreateApplication(0)

        func snapshot() -> [HyprWindow] {
            shown.sorted().map { id in
                let w = HyprWindow(element: Self.noApp, windowID: id, ownerPID: Self.owners[id]!)
                w.cachedFrame = CGRect(x: 300 * CGFloat(id), y: 0, width: 280, height: 700)
                return w
            }
        }

        func poll() -> WindowChanges {
            service.computeChanges(snapshot: snapshot(), runningPIDs: Set(Self.owners.values),
                                   excludedBundleIDs: [], focusedWindowID: 0, unreadableWindowIDs: [])
        }

        func apply(_ e: Event) {
            trace.append(e.description)
            switch e {
            case .lock: locked = true; service.noteSystemInterruption("com.apple.screenIsLocked")
            case .unlock: locked = false; service.noteSystemInterruption("com.apple.screenIsUnlocked")
            case .blank: blank = true
            case .unblank: blank = false
            case .close(let w): place[w] = .closed
            case .minimize(let w): place[w] = .minimized
            case .restore(let w): place[w] = .shown
            case .leave(let w): place[w] = .away
            case .wait: clock.addTimeInterval(5.4)
            }
            clock.addTimeInterval(0.6)
        }

        func possible() -> [Event] {
            var events: [Event] = [.wait, locked ? .unlock : .lock, blank ? .unblank : .blank]
            // windows 1 and 5 stand for "one of two" and "the only one"
            for w: CGWindowID in [1, 5] where !locked {
                switch place[w]! {
                case .shown: events += [.close(w), .minimize(w), .leave(w)]
                case .minimized, .away: events += [.restore(w)]
                case .closed: break
                }
            }
            return events
        }
    }

    private var failures: [String: (count: Int, first: String)] = [:]

    private func check(_ ok: Bool, _ rule: String, _ desk: Desk, _ detail: @autoclosure () -> String) {
        guard !ok else { return }
        let line = desk.trace.joined(separator: " → ") + "  |  " + detail()
        if let seen = failures[rule] {
            failures[rule] = (seen.count + 1, line.count < seen.first.count ? line : seen.first)
        } else {
            failures[rule] = (1, line)
        }
    }

    private func step(_ desk: Desk, _ event: Event) {
        desk.apply(event)
        let before = desk.cache.knownWindowIDs
        let hiddenBefore = desk.cache.hiddenWindowIDs
        let c = desk.poll()
        let known = desk.cache.knownWindowIDs, hidden = desk.cache.hiddenWindowIDs
        let unaccounted = known.subtracting(desk.shown).subtracting(desk.service.heldWindowIDs)
        check(unaccounted.isEmpty, "1 a known window the walk missed is held", desk, "not held: \(unaccounted.sorted())")
        check(known.isDisjoint(with: hidden), "2 known and hidden are disjoint", desk, "\(known.intersection(hidden))")
        check(desk.cache.reservedHiddenWindowIDs.isSubset(of: hidden), "3 reserved is hidden", desk, "")
        if desk.locked {
            check(known == before && hidden == hiddenBefore, "4 a locked desk changes nothing", desk,
                  "known \(before.sorted()) → \(known.sorted())")
        }
        // a hold is a promise of time: five seconds for a window its app lists
        if desk.locked {
            desk.missingSince = [:]
        } else {
            for id in before where !desk.shown.contains(id) {
                let since = desk.missingSince[id] ?? desk.clock
                desk.missingSince[id] = since
                if !desk.blank, desk.place[id] == .away, c.goneIDs.contains(id) {
                    check(desk.clock.timeIntervalSince(since) >= WindowDiscoveryService.listedHoldSpan,
                          "5 a listed window is held its whole span", desk,
                          "\(id) gone \(desk.clock.timeIntervalSince(since))s after the first unlocked poll without it")
                }
            }
            for id in desk.shown { desk.missingSince[id] = nil }
        }
    }

    private func settle(_ desk: Desk) {
        if desk.locked { step(desk, .unlock) }
        if desk.blank { step(desk, .unblank) }
        for _ in 0..<4 { step(desk, .wait) }
        desk.apply(.wait)
        let last = desk.poll()
        check(!last.needsRetile, "6 a still desk stops retiling", desk, "gone \(last.goneIDs.sorted())")
        check(desk.cache.knownWindowIDs == desk.shown, "7 a still desk is known as it is", desk,
              "known \(desk.cache.knownWindowIDs.sorted()) shown \(desk.shown.sorted())")
        check(desk.service.heldWindowIDs.isEmpty, "8 a still desk holds nothing", desk,
              "\(desk.service.heldWindowIDs.sorted())")
    }

    func testEverySequenceOfEventsKeepsTheRules() {
        let depth = Int(ProcessInfo.processInfo.environment["HYPRMAC_MODEL_DEPTH"] ?? "") ?? 3
        var runs = 0
        // replay from the start for every sequence: the service has no copy
        var answer = AccessibilityManager.HiddenWindowState.absent
        func explore(_ path: [Event]) {
            let desk = Desk(lockedAnswer: answer)
            for e in path { step(desk, e) }
            let next = path.count < depth ? desk.possible() : []
            settle(desk)
            runs += 1
            for e in next { explore(path + [e]) }
        }
        for a in [AccessibilityManager.HiddenWindowState.absent, .present] {
            answer = a
            explore([])
        }
        XCTAssertGreaterThan(runs, 400)
        for (rule, f) in failures.sorted(by: { $0.key < $1.key }) {
            XCTFail("\(rule): \(f.count) times, first by \(f.first)")
        }
    }
}
