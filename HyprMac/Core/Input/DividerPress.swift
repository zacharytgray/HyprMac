// What a press on a divider turns into. Pure state, so it can be
// tested without an event tap.

import Cocoa

struct DividerPress {
    enum Step: Equatable {
        /// not ours: the event goes on
        case pass
        /// held back, nothing decided
        case hold
        /// it was the app's after all: the held press goes out first, then
        /// this event
        case giveBack
        case begin(TiledDivider, CGFloat)
        case move(CGFloat)
        case end(CGFloat)
        /// a double-click let go: both sides even again
        case even(TiledDivider)
    }

    /// pointer travel that decides what the press is
    static let threshold: CGFloat = 3

    private enum State: Equatable {
        case idle
        case held(TiledDivider, CGPoint, isRepeat: Bool)
        case dragging(TiledDivider, grab: CGFloat)
    }
    private var state = State.idle

    var isIdle: Bool { state == .idle }

    /// `clicks` is the event's click count. From the second on the press never
    /// goes back to the app: macOS stretches a window whose edge is
    /// double-clicked over its neighbour.
    mutating func down(at point: CGPoint, on divider: TiledDivider?, clicks: Int = 1) -> Step {
        guard let divider else { state = .idle; return .pass }
        state = .held(divider, point, isRepeat: clicks > 1)
        return .hold
    }

    mutating func drag(to point: CGPoint) -> Step {
        switch state {
        case .idle:
            return .pass
        case let .held(divider, start, isRepeat):
            let dx = abs(point.x - start.x), dy = abs(point.y - start.y)
            guard max(dx, dy) >= Self.threshold else { return .hold }
            // along the line is a scroll bar or a selection, not a resize
            let across = divider.axis == .horizontal ? dx : dy
            let along = divider.axis == .horizontal ? dy : dx
            guard across >= along else {
                if isRepeat { return .hold }
                state = .idle
                return .giveBack
            }
            let grab = divider.along(start) - divider.position
            state = .dragging(divider, grab: grab)
            return .begin(divider, divider.along(point) - grab)
        case let .dragging(divider, grab):
            return .move(divider.along(point) - grab)
        }
    }

    mutating func up(at point: CGPoint) -> Step {
        defer { state = .idle }
        switch state {
        case .idle: return .pass
        case let .held(divider, _, isRepeat): return isRepeat ? .even(divider) : .giveBack
        case let .dragging(divider, grab): return .end(divider.along(point) - grab)
        }
    }

    mutating func reset() { state = .idle }
}
