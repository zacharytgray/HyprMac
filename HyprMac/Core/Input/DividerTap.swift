// An active mouse tap that takes the press on a line between two tiles away
// from the app under it, so the app never starts its own resize. It also
// takes a right drag with Hypr held, anywhere in a tile.
//
// The press is held until it moves. A click, or a drag along the line, goes
// to the app with the held press first. A drag across the line is ours, and
// so is the second press of a double-click.
// Runs on its own thread, like StandInPressTap, and decides from a snapshot
// the main thread keeps current. It asks only for the button whose switch is
// on, and is not installed while both are off. For a resize it also asks
// for scrolling: that is how a trackpad reports two fingers that slide.

import Cocoa

final class DividerTap {
    typealias Zone = TileGrips.Zone

    /// main thread
    var onBegin: (TiledDivider, CGFloat) -> Void = { _, _ in }
    var onMove: (CGFloat) -> Void = { _ in }
    var onEnd: (CGFloat) -> Void = { _ in }
    var onEven: (TiledDivider) -> Void = { _ in }
    var onCancel: () -> Void = {}
    var onTileBegin: (TileResize, CGSize) -> Void = { _, _ in }
    var onTileMove: (CGSize) -> Void = { _ in }
    var onTileEnd: (CGSize) -> Void = { _ in }

    private let lock = NSLock()
    private var zones: [Zone] = []
    /// what a resize from inside a tile can move
    private var edges: [CGWindowID: [BSPTargetEdge: EdgeGrip]] = [:]
    /// every tile a drag from inside can resize
    private var slots: [CGWindowID: CGRect] = [:]
    /// two fingers resize without a press
    private var fingersResize = false
    private var naturalScroll = true
    /// the modifier the Hypr key itself sets
    private var hyprFlag: CGEventFlags = []
    private var primaryHeight: CGFloat = 0
    private var hyprHeld = false
    private var tap: CFMachPort?
    private var runLoop: CFRunLoop?
    private var source: CFRunLoopSource?

    // tap thread only
    private var press = DividerPress()
    private var heldDown: CGEvent?
    private var resizePress = ResizePress()
    private var heldResize: CGEvent?

    var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return tap != nil
    }

    func update(_ zones: [Zone], edges: [CGWindowID: [BSPTargetEdge: EdgeGrip]], slots: [CGWindowID: CGRect],
                fingersResize: Bool, naturalScroll: Bool,
                hyprFlag: CGEventFlags, primaryHeight: CGFloat) {
        lock.lock()
        self.fingersResize = fingersResize
        self.naturalScroll = naturalScroll
        self.hyprFlag = hyprFlag
        self.zones = zones
        self.edges = edges
        self.slots = slots
        self.primaryHeight = primaryHeight
        lock.unlock()
    }

    func noteHypr(held: Bool) {
        lock.lock()
        hyprHeld = held
        lock.unlock()
    }

    func start(left: Bool, right: Bool, scrolling: Bool) {
        guard !isRunning, left || right else { return }
        var types: [CGEventType] = scrolling ? [.scrollWheel] : []
        if left { types += [.leftMouseDown, .leftMouseDragged, .leftMouseUp] }
        if right { types += [.rightMouseDown, .rightMouseDragged, .rightMouseUp] }
        let mask: CGEventMask = types.reduce(0) { $0 | (1 << $1.rawValue) }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                          options: .defaultTap, eventsOfInterest: mask,
                                          callback: dividerTapCallback,
                                          userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            hyprLog(.notice, .mouse, "divider tap could not be created")
            return
        }
        let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        lock.lock()
        self.tap = tap
        self.source = source
        lock.unlock()
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [weak self] in
            self?.lock.lock()
            self?.runLoop = CFRunLoopGetCurrent()
            self?.lock.unlock()
            CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            ready.signal()
            CFRunLoopRun()
        }
        thread.name = "HyprMac.DividerTap"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
        hyprLog(.notice, .mouse, "divider tap on: left=\(left) right=\(right) scroll=\(scrolling)")
    }

    func stop() {
        lock.lock()
        let tap = self.tap, runLoop = self.runLoop, source = self.source
        self.tap = nil
        self.runLoop = nil
        self.source = nil
        zones = []
        edges = [:]
        slots = [:]
        lock.unlock()
        guard let tap else { return }
        CGEvent.tapEnable(tap: tap, enable: false)
        if let runLoop, let source {
            CFRunLoopRemoveSource(runLoop, source, .commonModes)
            CFRunLoopStop(runLoop)
        }
        CFMachPortInvalidate(tap)
        hyprLog(.notice, .mouse, "divider tap off")
    }

    /// Tap thread. True when the event goes on to the app.
    fileprivate func handle(_ type: CGEventType, _ event: CGEvent, _ proxy: CGEventTapProxy) -> Bool {
        let step: DividerPress.Step
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            lock.lock()
            let tap = self.tap
            lock.unlock()
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            press.reset()
            heldDown = nil
            resizePress.reset()
            heldResize = nil
            DispatchQueue.main.async { [weak self] in self?.onCancel() }
            return true
        case .scrollWheel:
            return handleScroll(event, proxy)
        case .rightMouseDown, .rightMouseDragged, .rightMouseUp:
            return handleRight(type, event, proxy)
        case .leftMouseDown:
            step = press.down(at: event.location, on: divider(for: event),
                              clicks: Int(event.getIntegerValueField(.mouseEventClickState)))
            heldDown = step == .hold ? event.copy() : nil
        case .leftMouseDragged:
            step = press.drag(to: event.location)
        case .leftMouseUp:
            step = press.up(at: event.location)
        default:
            return true
        }
        switch step {
        case .pass:
            return true
        case .hold:
            return false
        case .giveBack:
            // goes in below this tap, so it does not come back here
            heldDown?.tapPostEvent(proxy)
            heldDown = nil
            return true
        case let .begin(divider, position):
            heldDown = nil
            DispatchQueue.main.async { [weak self] in self?.onBegin(divider, position) }
            return false
        case let .move(position):
            DispatchQueue.main.async { [weak self] in self?.onMove(position) }
            return false
        case let .end(position):
            DispatchQueue.main.async { [weak self] in self?.onEnd(position) }
            return false
        case let .even(divider):
            heldDown = nil
            DispatchQueue.main.async { [weak self] in self?.onEven(divider) }
            return false
        }
    }

    /// The divider this press is on, nil for the app's own press.
    private func divider(for event: CGEvent) -> TiledDivider? {
        guard event.getIntegerValueField(.eventSourceUnixProcessID) != Int64(getpid()),
              // any modifier leaves the press to the app, or to a Hypr drag
              event.flags.isDisjoint(with: [.maskShift, .maskControl, .maskAlternate, .maskCommand]) else {
            return nil
        }
        lock.lock()
        let zones = self.zones, height = primaryHeight
        lock.unlock()
        return Self.divider(at: event.location, in: zones, primaryHeight: height)
    }

    /// The innermost zone at `point`, when the click there would go to one
    /// of its own tiles or to nothing at all.
    static func divider(at point: CGPoint, in zones: [Zone], primaryHeight: CGFloat) -> TiledDivider? {
        guard let zone = zones.last(where: { $0.rect.contains(point) }) else { return nil }
        let target = mouseTarget(at: point, primaryHeight: primaryHeight)
        if zone.divider.memberIDs.contains(target) { return zone.divider }
        // the desktop is not in this list. a floater, a menu or another tile is
        guard let listed = WindowStacking.onScreenIDs(), !listed.contains(target) else { return nil }
        return zone.divider
    }

    /// The window the window server would give a click at `point`. The window
    /// list alone is not enough: HazeOver keeps a click-through dim window on
    /// the normal layer, right behind the active window and over the rest.
    static func mouseTarget(at point: CGPoint, primaryHeight: CGFloat) -> CGWindowID {
        let number = NSWindow.windowNumber(at: CGPoint(x: point.x, y: primaryHeight - point.y),
                                           belowWindowWithWindowNumber: 0)
        return number > 0 ? CGWindowID(number) : 0
    }

    /// Hypr is the only modifier down. With another one the drag is the app's.
    /// `hyprFlag` is what the Hypr key itself sets, empty for Caps Lock.
    static func isHyprAlone(_ flags: CGEventFlags, hyprFlag: CGEventFlags) -> Bool {
        flags.intersection([.maskShift, .maskControl, .maskAlternate, .maskCommand])
            .subtracting(hyprFlag).isEmpty
    }

    // MARK: - Hypr + right drag

    /// Tap thread. What a drag from this event would resize, nil for the app's.
    private func resize(for event: CGEvent) -> TileResize? {
        let point = event.location
        lock.lock()
        let held = hyprHeld, flag = hyprFlag, slots = self.slots, edges = self.edges, height = primaryHeight
        lock.unlock()
        guard held, !edges.isEmpty, Self.isHyprAlone(event.flags, hyprFlag: flag),
              event.getIntegerValueField(.eventSourceUnixProcessID) != Int64(getpid()) else { return nil }
        let target = Self.mouseTarget(at: point, primaryHeight: height)
        guard let slot = slots[target] else { return nil }
        return TileResize(windowID: target, slot: slot, press: point, grips: edges[target] ?? [:])
    }

    /// Tap thread. True when the event goes on to the app.
    private func handleRight(_ type: CGEventType, _ event: CGEvent, _ proxy: CGEventTapProxy) -> Bool {
        let step: ResizePress.Step
        switch type {
        case .rightMouseDown:
            step = resizePress.down(at: event.location) { resize(for: event) }
            heldResize = step == .hold ? event.copy() : nil
        case .rightMouseDragged:
            step = resizePress.drag(to: event.location)
        default:
            step = resizePress.up(at: event.location)
        }
        return finishResizeStep(step, proxy)
    }

    /// Tap thread. True when the scroll goes on to the app.
    private func handleScroll(_ event: CGEvent, _ proxy: CGEventTapProxy) -> Bool {
        lock.lock()
        let fingersResize = self.fingersResize, natural = naturalScroll
        lock.unlock()
        guard let scroll = TrackpadScroll(event, natural: natural) else { return true }
        let step = resizePress.scroll(scroll, at: event.location) {
            fingersResize ? resize(for: event) : nil
        }
        return finishResizeStep(step, proxy)
    }

    /// Tap thread. True when the event goes on to the app.
    private func finishResizeStep(_ step: ResizePress.Step, _ proxy: CGEventTapProxy) -> Bool {
        switch step {
        case .pass:
            return true
        case .hold:
            return false
        case .giveBack:
            // a click that never moved is the app's
            heldResize?.tapPostEvent(proxy)
            heldResize = nil
            return true
        case let .begin(resize, delta):
            heldResize = nil
            DispatchQueue.main.async { [weak self] in self?.onTileBegin(resize, delta) }
        case let .move(delta):
            DispatchQueue.main.async { [weak self] in self?.onTileMove(delta) }
        case let .end(delta):
            DispatchQueue.main.async { [weak self] in self?.onTileEnd(delta) }
        case .cancel:
            DispatchQueue.main.async { [weak self] in self?.onCancel() }
        }
        return false
    }
}

private func dividerTapCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent,
                                refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    guard let refcon else { return Unmanaged.passUnretained(event) }
    let tap = Unmanaged<DividerTap>.fromOpaque(refcon).takeUnretainedValue()
    return tap.handle(type, event, proxy) ? Unmanaged.passUnretained(event) : nil
}
