// The math behind the trackpad swipe picker: touch frames in, overview
// events out. No AppKit, so the feel is unit-tested from simulated touch
// streams (SwipePickerTests). Units are trackpad widths (normalized 0...1)
// and seconds.
//
// How a swipe feels:
// - three fingers move sideways past a small dead zone: the picker starts
//   counting steps, with the overview still hidden
// - the fingers' travel builds a position. Detents along it pick the
//   workspace. The first detent sits a little past the dead zone, the rest
//   evenly spaced. Each boundary has hysteresis, so a finger resting on one
//   never flickers between two
// - faster movement covers more detents per distance (pointer-acceleration
//   style gain), so a long fast move reaches far, a slow one picks precisely
// - a flick never shows the overview. Lifting before the overview shows
//   switches straight to the neighbor, at most one step. Within the flick
//   window the selection stays within one step
// - the overview shows only once the swipe is clearly a pick: past the
//   flick window with the fingers still down, and either settled (slow for
//   a moment) or already two steps out. A lift then opens what it shows
// - moving back walks the selection back in the same touch. Lifting on the
//   current workspace switches nothing, shown or not

import CoreGraphics
import Foundation

struct SwipePicker {
    enum Event: Equatable {
        /// the swipe is a deliberate pick: show the overview with the
        /// selection this many steps from the current workspace. positive
        /// is fingers moving left
        case open(Int)
        /// the selection moved, while the overview shows
        case select(Int)
        /// every finger up with the overview showing: open the workspace
        /// this many steps away; 0 closes it and switches nothing
        case commit(Int)
        /// every finger up before the overview showed: switch straight to
        /// the neighbor, 1 or -1. a flick that came back sends nothing
        case flick(Int)
        /// a fourth finger with the overview showing: close it, switch
        /// nothing
        case cancel
    }

    enum Tuning {
        /// travel before the overview opens, about 6 mm. a resting or
        /// brushing touch moves less and never flashes it
        static let deadZone: Double = 0.04
        /// where the first step sits, from the touch start. past the dead
        /// zone so opening shows the current workspace before anything moves
        static let firstDetent: Double = 0.07
        /// travel per further step at slow speed, about 11 mm on a Magic
        /// Trackpad: easy to stop on one. five steps fit in under half the pad
        static let detentSpacing: Double = 0.075
        /// each boundary moves this far past itself in the direction of
        /// travel, so turning back must undo it. 18% of a step, about 2 mm,
        /// well over finger jitter
        static let hysteresis: Double = 0.18 * detentSpacing
        /// a lift this soon after the dead zone is a flick: one step, no
        /// overview. the overview shows no sooner
        static let flickWindow: TimeInterval = 0.2
        /// after the flick window, fingers slower than this (widths per
        /// second) for `settleTime` are picking, so the overview shows. a
        /// flick out and back is still fast when it lifts
        static let settleSpeed: Double = 0.5
        /// how long the fingers stay slow, or still, before the overview
        /// shows. long enough that a flick out and back with a short pause
        /// at the turn (about 50 ms) stays a flick
        static let settleTime: TimeInterval = 0.15
        /// after the flick window, this many steps out, still heading out,
        /// shows the overview at once: a long move is a reach, not a flick
        static let revealSteps = 2
        /// below this speed (widths per second) the gain is 1: slow, precise
        static let slowSpeed: Double = 0.25
        /// at and above this speed the gain is at its most
        static let fastSpeed: Double = 1.2
        /// the most travel a fast move gets per distance. modest, so a long
        /// fast swipe lands around five steps instead of spinning the ring
        /// (1.8 overshot a fast 45% swipe to six)
        static let maxGain: Double = 1.6
        /// the speed is smoothed over about this long, so one noisy frame
        /// doesn't kick the gain
        static let speedSmoothing: TimeInterval = 0.05
        /// frames closer than this count as this far apart, so a
        /// duplicate timestamp can't make an infinite speed
        static let minFrameInterval: TimeInterval = 1.0 / 240
    }

    private struct Open {
        var position: Double
        var steps = 0
        /// what the overview shows, or would, and what a lift opens
        var shown = 0
        var lastX: Double?
        var lastTime: TimeInterval
        var speed = 0.0
        /// when the fingers crossed the dead zone
        let openedAt: TimeInterval
        /// the overview shows; until then a lift is a flick
        var revealed = false
        /// since when the fingers have been slower than `settleSpeed`;
        /// nil while faster
        var slowSince: TimeInterval?
    }

    private enum Phase {
        /// fewer than three fingers, none opened
        case idle
        /// three fingers down, inside the dead zone
        case watching(start: CGPoint)
        /// past the dead zone, the overview shown or not yet
        case open(Open)
        /// not this touch: vertical, four fingers, or cancelled. waits for
        /// every finger up
        case spent
    }

    private var phase = Phase.idle

    /// the overview shows
    var isOpen: Bool {
        if case .open(let state) = phase { return state.revealed }
        return false
    }

    /// past the dead zone with the overview still hidden, three fingers
    /// down: `tick` may show it, for fingers that hold still and send no
    /// frames
    var isWaitingToReveal: Bool {
        if case .open(let state) = phase { return !state.revealed && state.lastX != nil }
        return false
    }

    /// `points` are the normalized positions of the non-resting fingers
    /// now; `time` is the event's timestamp in seconds.
    mutating func feed(_ points: [CGPoint], at time: TimeInterval) -> Event? {
        guard !points.isEmpty else {
            defer { phase = .idle }
            guard case .open(let state) = phase else { return nil }
            if state.revealed { return .commit(state.shown) }
            return state.shown == 0 ? nil : .flick(state.shown)
        }
        if case .spent = phase { return nil }
        // four or more fingers are another gesture
        guard points.count <= 3 else {
            let wasOpen = isOpen
            phase = .spent
            // a hidden pick just ends: there is nothing to close
            return wasOpen ? .cancel : nil
        }
        guard points.count == 3 else {
            switch phase {
            case .open(var state):
                // fingers leave one at a time. hold the selection until the
                // last is up, and start over from wherever three land again
                state.lastX = nil
                phase = .open(state)
            default:
                phase = .idle
            }
            return nil
        }
        let center = CGPoint(x: points.map(\.x).reduce(0, +) / 3,
                             y: points.map(\.y).reduce(0, +) / 3)
        switch phase {
        case .idle, .spent:
            phase = .watching(start: center)
            return nil
        case .watching(let start):
            let dx = Double(center.x - start.x), dy = Double(center.y - start.y)
            guard max(abs(dx), abs(dy)) >= Tuning.deadZone else { return nil }
            // vertical is Mission Control or App Exposé
            guard abs(dx) > abs(dy) else {
                phase = .spent
                return nil
            }
            // the dead zone's travel counts, so going back the same way
            // lands on the current workspace
            phase = .open(Open(position: -dx, lastX: Double(center.x), lastTime: time, openedAt: time))
            return nil
        case .open(var state):
            let x = Double(center.x)
            guard let lastX = state.lastX else {
                state.lastX = x
                state.lastTime = time
                phase = .open(state)
                return nil
            }
            let travel = lastX - x
            let dt = max(time - state.lastTime, Tuning.minFrameInterval)
            state.speed += (1 - exp(-dt / Tuning.speedSmoothing)) * (abs(travel) / dt - state.speed)
            // until the overview shows the travel counts plainly, so a fast
            // flick doesn't bank a jump, and a flick out and back comes
            // back to where it started
            state.position += travel * (state.revealed ? Self.gain(speed: state.speed) : 1)
            state.steps = Self.steps(at: state.position, from: state.steps)
            state.lastX = x
            state.lastTime = time
            if state.speed < Tuning.settleSpeed {
                state.slowSince = state.slowSince ?? time
            } else {
                state.slowSince = nil
            }
            guard state.revealed else {
                // hidden, a lift is a flick: at most one step
                state.shown = max(-1, min(1, state.steps))
                let outward = travel * state.position > 0
                guard Self.reveals(state, at: time, outward: outward) else {
                    phase = .open(state)
                    return nil
                }
                state.revealed = true
                state.shown = state.steps
                phase = .open(state)
                return .open(state.shown)
            }
            let changed = state.steps != state.shown
            state.shown = state.steps
            phase = .open(state)
            return changed ? .select(state.shown) : nil
        }
    }

    /// Fingers that hold still may send no frames. Called on a timer while
    /// `isWaitingToReveal`: shows the overview once no frame has come for
    /// `settleTime`, past the flick window.
    mutating func tick(at time: TimeInterval) -> Event? {
        guard case .open(var state) = phase, !state.revealed, state.lastX != nil,
              time - state.openedAt >= Tuning.flickWindow,
              time - state.lastTime >= Tuning.settleTime else { return nil }
        state.revealed = true
        // past the flick window the hidden steps show
        state.shown = state.steps
        phase = .open(state)
        return .open(state.shown)
    }

    /// Past the flick window, and settled, or two steps out and still
    /// heading out. Coming back from two steps is a flick out and back
    /// until the fingers settle.
    private static func reveals(_ state: Open, at time: TimeInterval, outward: Bool) -> Bool {
        guard time - state.openedAt >= Tuning.flickWindow else { return false }
        if outward, abs(state.steps) >= Tuning.revealSteps { return true }
        guard let slowSince = state.slowSince else { return false }
        return time - slowSince >= Tuning.settleTime
    }

    /// 1 below the slow speed, `maxGain` above the fast one, a smooth ramp
    /// between.
    static func gain(speed: Double) -> Double {
        let t = max(0, min(1, (speed - Tuning.slowSpeed) / (Tuning.fastSpeed - Tuning.slowSpeed)))
        return 1 + (Tuning.maxGain - 1) * t * t * (3 - 2 * t)
    }

    /// The boundary between step `k` and `k + 1` away from the current
    /// workspace, k >= 0, before hysteresis.
    static func boundary(_ k: Int) -> Double {
        Tuning.firstDetent + Double(k) * Tuning.detentSpacing
    }

    /// The step at `position`, given the step it was on. Crossing a
    /// boundary takes `hysteresis` past it, in either direction.
    static func steps(at position: Double, from current: Int) -> Int {
        var s = current
        while true {
            let sign: Double = s >= 0 ? 1 : -1
            // further from the current workspace
            if s >= 0, position >= boundary(s) + Tuning.hysteresis { s += 1; continue }
            if s <= 0, position <= -(boundary(-s) + Tuning.hysteresis) { s -= 1; continue }
            // back toward it
            if s != 0, sign * position <= boundary(abs(s) - 1) - Tuning.hysteresis {
                s -= Int(sign)
                continue
            }
            return s
        }
    }
}

/// Which way the fingers walk the overview's cards. Natural moves the
/// cards with the fingers, the way natural scrolling moves content: fingers
/// left bring up the next workspace, the card to the right. Inverted moves
/// the selection with the fingers: fingers left pick the card to the left.
enum SwipeDirection: String, Codable, CaseIterable {
    case natural
    case inverted

    /// turns the picker's steps (positive is fingers moving left) into
    /// steps along the cards (positive is the next workspace)
    var sign: Int { self == .natural ? 1 : -1 }
}

/// The overview's walk: its workspaces in the order it shows them, as a
/// ring, so one swipe reaches every one of them both ways.
enum SwipeRing {
    /// `steps` away from `current` along `ring`, wrapping. A current not in
    /// the ring stays put.
    static func target(ring: [Int], current: Int, steps: Int) -> Int {
        guard let index = ring.firstIndex(of: current) else { return current }
        let count = ring.count
        return ring[((index + steps) % count + count) % count]
    }
}
