// An active mouse tap that takes the press on a line between two tiles away
// from the app under it, so the app never starts its own resize. It also
// takes a right drag with Hypr held, anywhere in a tile.
//
// The press is held until it moves. A click, or a drag along the line, goes
// to the app with the held press first. A drag across the line is ours, and
// so is the second press of a double-click.
// Runs on its own thread, like StandInPressTap, and decides from a snapshot
// the main thread keeps current. It asks only for the button whose switch is
// on, and is not installed while both are off.

import Cocoa

final class DividerTap {
    struct Zone {
        let rect: CGRect
        let divider: TiledDivider
    }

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
    /// what a Hypr + right drag can move
    private var dividers: [TiledDivider] = []
    /// every tile a Hypr + right drag can resize
    private var slots: [CGWindowID: CGRect] = [:]
    private var primaryHeight: CGFloat = 0
    private var hyprHeld = false
    private var tap: CFMachPort?
    private var runLoop: CFRunLoop?
    private var source: CFRunLoopSource?

    // tap thread only
    private var press = DividerPress()
    private var heldDown: CGEvent?
    private var tileDrag = TileDrag.idle
    private var heldRight: CGEvent?

    var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return tap != nil
    }

    func update(_ zones: [Zone], dividers: [TiledDivider], slots: [CGWindowID: CGRect], primaryHeight: CGFloat) {
        lock.lock()
        self.zones = zones
        self.dividers = dividers
        self.slots = slots
        self.primaryHeight = primaryHeight
        lock.unlock()
    }

    func noteHypr(held: Bool) {
        lock.lock()
        hyprHeld = held
        lock.unlock()
    }

    func start(left: Bool, right: Bool) {
        guard !isRunning, left || right else { return }
        var types: [CGEventType] = []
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
        hyprLog(.notice, .mouse, "divider tap on: left=\(left) right=\(right)")
    }

    func stop() {
        lock.lock()
        let tap = self.tap, runLoop = self.runLoop, source = self.source
        self.tap = nil
        self.runLoop = nil
        self.source = nil
        zones = []
        dividers = []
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
            tileDrag = .idle
            heldRight = nil
            DispatchQueue.main.async { [weak self] in self?.onCancel() }
            return true
        case .leftMouseDown:
            step = press.down(at: event.location, on: divider(for: event),
                              clicks: Int(event.getIntegerValueField(.mouseEventClickState)))
            heldDown = step == .hold ? event.copy() : nil
        case .leftMouseDragged:
            step = press.drag(to: event.location)
        case .leftMouseUp:
            step = press.up(at: event.location)
        case .rightMouseDown, .rightMouseDragged, .rightMouseUp:
            return handleRight(type, event, proxy)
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

    // MARK: - Hypr + right drag

    private enum TileDrag {
        case idle
        case held(TileResize, CGPoint)
        case dragging(CGPoint)
    }

    /// Tap thread. True when the event goes on to the app.
    private func handleRight(_ type: CGEventType, _ event: CGEvent, _ proxy: CGEventTapProxy) -> Bool {
        let point = event.location
        switch (type, tileDrag) {
        case (.rightMouseDown, _):
            tileDrag = .idle
            heldRight = nil
            lock.lock()
            let held = hyprHeld, slots = self.slots, dividers = self.dividers, height = primaryHeight
            lock.unlock()
            guard held else { return true }
            let target = Self.mouseTarget(at: point, primaryHeight: height)
            guard let slot = slots[target],
                  let resize = TileResize(windowID: target, slot: slot, press: point, dividers: dividers) else {
                return true
            }
            tileDrag = .held(resize, point)
            heldRight = event.copy()
            return false
        case (.rightMouseDragged, let .held(resize, start)):
            guard hypot(point.x - start.x, point.y - start.y) >= DividerPress.threshold else { return false }
            tileDrag = .dragging(start)
            heldRight = nil
            let delta = CGSize(width: point.x - start.x, height: point.y - start.y)
            DispatchQueue.main.async { [weak self] in self?.onTileBegin(resize, delta) }
            return false
        case (.rightMouseDragged, let .dragging(start)):
            let delta = CGSize(width: point.x - start.x, height: point.y - start.y)
            DispatchQueue.main.async { [weak self] in self?.onTileMove(delta) }
            return false
        case (.rightMouseUp, .held):
            // a right click that never moved is the app's
            tileDrag = .idle
            heldRight?.tapPostEvent(proxy)
            heldRight = nil
            return true
        case (.rightMouseUp, let .dragging(start)):
            tileDrag = .idle
            let delta = CGSize(width: point.x - start.x, height: point.y - start.y)
            DispatchQueue.main.async { [weak self] in self?.onTileEnd(delta) }
            return false
        default:
            return true
        }
    }
}

private func dividerTapCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent,
                                refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    guard let refcon else { return Unmanaged.passUnretained(event) }
    let tap = Unmanaged<DividerTap>.fromOpaque(refcon).takeUnretainedValue()
    return tap.handle(type, event, proxy) ? Unmanaged.passUnretained(event) : nil
}
