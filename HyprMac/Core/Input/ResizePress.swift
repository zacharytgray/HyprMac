// What a press, or two fingers on a trackpad, inside a tile turn into while
// Hypr is held. Pure state, so it can be tested without an event tap.
//
// Two fingers that slide on a trackpad scroll and leave the pointer where it
// is, pressed down or not. So the scroll is the drag there.

import Cocoa

/// One step of a two-finger slide. nil for a mouse wheel, which has no phases.
struct TrackpadScroll: Equatable {
    enum Phase { case resting, began, moved, ended, cancelled, momentum, momentumEnded }
    var phase: Phase
    /// how far the fingers went, y down
    var delta = CGSize.zero

    init(_ phase: Phase, _ delta: CGSize = .zero) {
        self.phase = phase
        self.delta = delta
    }

    /// `natural`: what is scrolled follows the fingers
    init?(_ event: CGEvent, natural: Bool) {
        switch event.getIntegerValueField(.scrollWheelEventMomentumPhase) {
        case 0: break
        case 3: self.init(.momentumEnded); return
        default: self.init(.momentum); return
        }
        let phase: Phase
        switch event.getIntegerValueField(.scrollWheelEventScrollPhase) {
        case 1: phase = .began
        case 2: phase = .moved
        case 4: phase = .ended
        case 8: phase = .cancelled
        case 128: phase = .resting
        default: return nil
        }
        let sign: CGFloat = natural ? 1 : -1
        self.init(phase, CGSize(width: sign * event.getDoubleValueField(.scrollWheelEventPointDeltaAxis2),
                                height: sign * event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1)))
    }
}

struct ResizePress {
    enum Step: Equatable {
        /// not ours: the event goes on
        case pass
        /// kept from the app, nothing to do
        case hold
        /// a click: the held press goes out first, then this event
        case giveBack
        case begin(TileResize, CGSize)
        case move(CGSize)
        case end(CGSize)
        case cancel
    }

    /// Fingers wander more than a pressed button before they mean it.
    static let fingerThreshold: CGFloat = 8

    private struct Drag {
        var resize: TileResize
        var start: CGPoint
        var scrolled = CGSize.zero
        /// no button is down
        var fingersOnly: Bool
        var isMoving = false
    }
    private var drag: Drag?
    /// the rest of this slide, and its momentum, stays from the app
    private var ownsScroll = false

    var isIdle: Bool { drag == nil }

    mutating func reset() {
        drag = nil
        ownsScroll = false
    }

    // MARK: - the button

    /// `resize` is asked for only when this press starts one.
    mutating func down(at point: CGPoint, _ resize: () -> TileResize?) -> Step {
        if drag?.fingersOnly == true {
            // the fingers slid a little before they pressed
            drag?.fingersOnly = false
            return .hold
        }
        drag = resize().map { Drag(resize: $0, start: point, fingersOnly: false) }
        return drag == nil ? .pass : .hold
    }

    mutating func drag(to point: CGPoint) -> Step {
        guard let drag, !drag.fingersOnly else { return .pass }
        return advance(to: point)
    }

    mutating func up(at point: CGPoint) -> Step {
        guard let drag, !drag.fingersOnly else { return .pass }
        self.drag = nil
        return drag.isMoving ? .end(Self.delta(drag, point)) : .giveBack
    }

    // MARK: - two fingers

    /// `resize` is asked for only when this slide could start one.
    mutating func scroll(_ scroll: TrackpadScroll, at point: CGPoint, _ resize: () -> TileResize?) -> Step {
        switch scroll.phase {
        case .resting:
            return .pass
        case .momentum:
            return ownsScroll ? .hold : .pass
        case .momentumEnded:
            defer { ownsScroll = false }
            return ownsScroll ? .hold : .pass
        case .began:
            ownsScroll = false
            if drag?.fingersOnly == true {
                // the last slide's end never came
                let wasMoving = drag?.isMoving == true
                drag = nil
                if wasMoving { return .cancel }
            }
            if drag == nil { drag = resize().map { Drag(resize: $0, start: point, fingersOnly: true) } }
            guard drag != nil else { return .pass }
            fallthrough
        case .moved:
            guard drag != nil else { return ownsScroll ? .hold : .pass }
            ownsScroll = true
            drag?.scrolled.width += scroll.delta.width
            drag?.scrolled.height += scroll.delta.height
            return advance(to: point)
        case .ended, .cancelled:
            guard let drag, drag.fingersOnly else { return ownsScroll ? .hold : .pass }
            self.drag = nil
            guard drag.isMoving else { return .hold }
            return scroll.phase == .ended ? .end(Self.delta(drag, point)) : .cancel
        }
    }

    private mutating func advance(to point: CGPoint) -> Step {
        guard let drag else { return .pass }
        let delta = Self.delta(drag, point)
        if drag.isMoving { return .move(delta) }
        guard hypot(delta.width, delta.height) >= (drag.fingersOnly ? Self.fingerThreshold : DividerPress.threshold) else {
            return .hold
        }
        self.drag?.isMoving = true
        return .begin(drag.resize, delta)
    }

    private static func delta(_ drag: Drag, _ point: CGPoint) -> CGSize {
        CGSize(width: point.x - drag.start.x + drag.scrolled.width,
               height: point.y - drag.start.y + drag.scrolled.height)
    }
}
