// The handle between two tiles: shows on hover, drags as an outline that
// stops at the minimums HyprMac knows, and resizes once on release. On a
// line with stacked tiles beside it, the bar shows what would move: the
// whole line near the spot where two of them meet, else one tile's edge.
// Hypr + right drag moves the same lines from inside a tile. Each has its own
// switch in Settings → Advanced → Experimental.

import Cocoa

final class DividerController {
    private enum Tuning {
        static let refresh: TimeInterval = 0.25
        static let handleLength: CGFloat = 96
        static let handleThickness: CGFloat = 4
        static let barInset: CGFloat = 6
        static let knobThickness: CGFloat = 10
    }

    /// The Experimental switches. Each takes only its own input.
    struct Switches: Equatable {
        var handle = false
        var rightDrag = false
        /// two fingers on a trackpad resize without a press
        var fingersResize = false
        var isAnyOn: Bool { handle || rightDrag }
    }

    var switches: () -> Switches = { .init() }
    var grips: () -> TileGrips = { TileGrips() }
    var slots: () -> [CGWindowID: CGRect] = { [:] }
    /// where a resize puts every tile it changes
    var tileFrames: (TileResize, CGSize) -> [CGWindowID: CGRect] = { _, _ in [:] }
    /// a resize let go this far from its press
    var commitTile: (TileResize, CGSize) -> Void = { _, _ in }
    /// the modifier the Hypr key itself sets, empty for one that sets none
    var hyprFlag: () -> CGEventFlags = { [] }
    var accentColor: () -> NSColor = { .hyprCyan }
    var primaryHeight: () -> CGFloat = { 0 }
    var cornerRadius: () -> CGFloat = { 10 }

    private let tap = DividerTap()
    private let handle = TiledDropPreviewPanel()
    /// the spot on a line that moves all of it
    private let knob = TiledDropPreviewPanel()
    /// the same two for the other edge a resize from inside would move
    private let otherHandle = TiledDropPreviewPanel()
    private let otherKnob = TiledDropPreviewPanel()
    private let near = TiledDropPreviewPanel()
    private let far = TiledDropPreviewPanel()
    /// one outline per tile a resize changes
    private var tilePanels: [CGWindowID: TiledDropPreviewPanel] = [:]
    private var isStarted = false
    private var running = Switches()
    private var timer: Timer?
    private var zones: [DividerTap.Zone] = []
    private var edges: [CGWindowID: [BSPTargetEdge: EdgeGrip]] = [:]
    private var tiles: [CGWindowID: CGRect] = [:]
    private var hyprHeld = false
    /// what a resize from here would move, shown while Hypr is held
    private var hint: TileResize?
    private var hovered: TiledDivider?
    private var dragged: TiledDivider?
    private var tile: TileResize?

    /// HyprMac runs. Installs nothing while both switches are off.
    func start() {
        isStarted = true
        applySwitches()
    }

    func stop() {
        isStarted = false
        applySwitches()
    }

    /// Follow a switch flipped in Settings, or a start or stop.
    func applySwitches() {
        let wanted = isStarted ? switches() : Switches()
        guard wanted != running else { return }
        if running.isAnyOn {
            timer?.invalidate()
            timer = nil
            tap.stop()
            zones = []
            edges = [:]
            tiles = [:]
            clear()
        }
        running = wanted
        guard wanted.isAnyOn else { return }
        tap.onBegin = { [weak self] divider, position in self?.begin(divider, at: position) }
        tap.onMove = { [weak self] position in self?.move(to: position) }
        tap.onEnd = { [weak self] position in self?.end(at: position) }
        tap.onEven = { [weak self] divider in self?.even(divider) }
        tap.onTileBegin = { [weak self] resize, delta in
            hyprLog(.notice, .mouse, "tile drag: ws\(resize.workspace) window=\(resize.windowID) "
                    + "x=\(resize.horizontal.map { $0.isFar ? "right" : "left" } ?? "none") "
                    + "y=\(resize.vertical.map { $0.isFar ? "bottom" : "top" } ?? "none")")
            self?.clear()
            self?.tile = resize
            self?.moveTile(by: delta)
        }
        tap.onTileMove = { [weak self] delta in self?.moveTile(by: delta) }
        tap.onTileEnd = { [weak self] delta in
            guard let self, let tile = self.tile else { return }
            self.clear()
            if tile.waiting(by: delta) == nil { self.commitTile(tile, delta) }
            self.refresh()
        }
        tap.onCancel = { [weak self] in self?.clear() }
        if wanted.handle { Self.allowBackgroundCursor() }
        // pressed or not, two sliding fingers arrive as scrolling
        tap.start(left: wanted.handle, right: wanted.rightDrag, scrolling: wanted.rightDrag)
        refresh()
        let timer = Timer(timeInterval: Tuning.refresh, repeats: true) { [weak self] _ in self?.refresh() }
        timer.tolerance = Tuning.refresh / 4
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func refresh() {
        guard dragged == nil, tile == nil else { return }
        // two-finger resize was flipped in Settings
        if isStarted, switches() != running { return applySwitches() }
        let grips = grips()
        zones = running.handle ? grips.zones : []
        edges = running.rightDrag ? grips.edges : [:]
        tiles = slots()
        tap.update(zones, edges: edges, slots: running.rightDrag ? tiles : [:],
                   fingersResize: running.fingersResize,
                   // macOS leaves this out until it is changed, and starts on
                   naturalScroll: UserDefaults.standard.object(forKey: "com.apple.swipescrolldirection") as? Bool ?? true,
                   hyprFlag: hyprFlag(), primaryHeight: primaryHeight())
        if hovered != nil { hover(at: CGEvent(source: nil)?.location) }
    }

    func noteHypr(held: Bool) {
        tap.noteHypr(held: held)
        hyprHeld = held
        if !held { hideHint() }
    }

    private func moveTile(by delta: CGSize) {
        guard let tile else { return }
        let (frame, isStopped) = tile.resized(tile.slot, by: delta)
        var atLimit = isStopped
        var frames = tileFrames(tile, delta)
        if let stretched = tile.waiting(by: delta) {
            // follows the pointer, in the color that says letting go does nothing
            frames = [tile.windowID: stretched]
            atLimit = true
        } else if frames.isEmpty {
            frames = [tile.windowID: frame]
        } else if frames.count == 1, frames[tile.windowID] == tile.slot, frame != tile.slot {
            atLimit = true
        }
        for (id, panel) in tilePanels where frames[id] == nil { panel.hide() }
        for (id, frame) in frames {
            let panel = tilePanels[id] ?? TiledDropPreviewPanel()
            tilePanels[id] = panel
            style(panel, atLimit: atLimit, radius: cornerRadius())
            panel.show(frame)
        }
    }

    /// Main thread, every mouse move.
    func noteMouseMove() {
        guard running.isAnyOn else { return }
        let point = CGEvent(source: nil)?.location
        hover(at: point)
        showHint(at: point)
    }

    /// With Hypr held, the edges a resize from here would move, on lines
    /// where it depends on the spot.
    private func showHint(at point: CGPoint?) {
        guard running.rightDrag, dragged == nil, tile == nil, hovered == nil, hyprHeld,
              let point, let (id, slot) = tiles.first(where: { $0.value.contains(point) }),
              let grips = edges[id], DividerTap.mouseTarget(at: point, primaryHeight: primaryHeight()) == id,
              let next = TileResize(windowID: id, slot: slot, press: point, grips: grips) else { return hideHint() }
        guard next != hint else { return }
        hideHint()
        hint = next
        for (edge, bar, knob) in [(next.horizontal, handle, knob), (next.vertical, otherHandle, otherKnob)] {
            guard let divider = edge?.divider, divider.bar != nil else { continue }
            showHandle(divider, at: divider.position, atLimit: false, bar: bar, knob: knob)
        }
    }

    private func hideHint() {
        guard hint != nil else { return }
        hint = nil
        [handle, knob, otherHandle, otherKnob].forEach { $0.hide() }
    }

    private func hover(at point: CGPoint?) {
        guard running.handle, dragged == nil, tile == nil else { return }
        guard let point, zones.contains(where: { $0.rect.contains(point) }),
              let divider = DividerTap.divider(at: point, in: zones, primaryHeight: primaryHeight()) else {
            if hovered != nil {
                hovered = nil
                handle.hide()
                knob.hide()
                NSCursor.arrow.set()
            }
            return
        }
        setCursor(for: divider)
        guard divider != hovered else { return }
        hideHint()
        hovered = divider
        showHandle(divider, at: divider.position, atLimit: false)
    }

    private func begin(_ divider: TiledDivider, at position: CGFloat) {
        hyprLog(.notice, .mouse, "divider drag: ws\(divider.workspace) \(divider.axis) leaf=\(divider.leafID) "
                + (divider.solo.map { "alone=\($0.id) \($0.edge)\($0.steps.isEmpty ? "" : " steps=\($0.steps.map { Int($0) })") " } ?? "")
                + "from=\(Int(divider.position)) range=\(Int(divider.range.lowerBound))...\(Int(divider.range.upperBound))")
        knob.hide()
        dragged = divider
        // both sides as two boxes only where they are the whole change
        if divider.solo != nil || !divider.partners.isEmpty { tile = resize(divider) }
        if tile != nil { handle.hide() }
        move(to: position)
    }

    private func move(to position: CGFloat) {
        guard let divider = dragged else { return }
        if tile != nil {
            moveTile(by: Self.delta(divider, to: position))
            cursor(for: divider).set()
            return
        }
        let stopped = divider.clamped(position)
        let atLimit = abs(stopped - position) > 0.5
        let sides = divider.sides(at: stopped)
        for (panel, rect) in [(near, sides.near), (far, sides.far)] {
            style(panel, atLimit: atLimit, radius: cornerRadius())
            panel.show(rect)
        }
        showHandle(divider, at: stopped, atLimit: atLimit)
        cursor(for: divider).set()
    }

    private func end(at position: CGFloat) {
        guard let divider = dragged else { return }
        let stopped = divider.clamped(position)
        hyprLog(.notice, .mouse, "divider drop: ws\(divider.workspace) leaf=\(divider.leafID) "
                + "asked=\(Int(position)) line=\(Int(stopped))")
        settle(divider, at: stopped)
    }

    /// A double-click: the line goes to the middle, or as near as the minimums let it.
    private func even(_ divider: TiledDivider) {
        // an edge that goes in steps has no middle
        guard divider.solo?.steps.isEmpty != false else { return clear() }
        let stopped = divider.clamped(divider.middle)
        hyprLog(.notice, .mouse, "divider even: ws\(divider.workspace) leaf=\(divider.leafID) "
                + "from=\(Int(divider.position)) middle=\(Int(divider.middle)) line=\(Int(stopped))")
        settle(divider, at: stopped)
    }

    private func settle(_ divider: TiledDivider, at position: CGFloat) {
        let resize = resize(divider)
        clear()
        if let resize, abs(position - divider.position) >= TilingConfig.manualResizeMinimumMove {
            commitTile(resize, Self.delta(divider, to: position))
        }
        refresh()
    }

    private func resize(_ divider: TiledDivider) -> TileResize? {
        tiles[divider.solo?.id ?? divider.leafID].map { TileResize(divider, slot: $0) }
    }

    private static func delta(_ divider: TiledDivider, to position: CGFloat) -> CGSize {
        let by = position - divider.position
        return divider.axis == .horizontal ? CGSize(width: by, height: 0) : CGSize(width: 0, height: by)
    }

    private func clear() {
        dragged = nil
        hovered = nil
        hint = nil
        tile = nil
        [handle, knob, otherHandle, otherKnob, near, far].forEach { $0.hide() }
        tilePanels.values.forEach { $0.hide() }
        tilePanels = [:]
        NSCursor.arrow.set()
    }

    /// The bar runs along what would move: a tile's edge, or the whole line.
    /// Around the spot for the whole line it gets a knob, filled while the
    /// pointer is on it. A line with one tile on each side keeps a short bar.
    private func showHandle(_ divider: TiledDivider, at position: CGFloat, atLimit: Bool,
                            bar panel: TiledDropPreviewPanel? = nil, knob knobPanel: TiledDropPreviewPanel? = nil) {
        let handle = panel ?? self.handle, knob = knobPanel ?? self.knob
        let extent = divider.extent
        func strip(_ low: CGFloat, _ high: CGFloat, _ thick: CGFloat) -> CGRect {
            divider.axis == .horizontal
                ? CGRect(x: position - thick / 2, y: low, width: thick, height: high - low)
                : CGRect(x: low, y: position - thick / 2, width: high - low, height: thick)
        }
        let thick = Tuning.handleThickness
        style(handle, atLimit: atLimit, radius: thick / 2)
        handle.isSolid = true
        if let bar = divider.bar, bar.upperBound - bar.lowerBound > Tuning.barInset * 4 {
            handle.show(strip(bar.lowerBound + Tuning.barInset, bar.upperBound - Tuning.barInset, thick))
        } else {
            let middle = divider.axis == .horizontal ? extent.midY : extent.midX
            let long = min(Tuning.handleLength, (divider.axis == .horizontal ? extent.height : extent.width) / 2)
            handle.show(strip(middle - long / 2, middle + long / 2, thick))
        }
        guard let spot = divider.knob, dragged == nil else { return knob.hide() }
        style(knob, atLimit: false, radius: Tuning.knobThickness / 2)
        knob.isSolid = divider.solo == nil
        knob.show(strip(spot.lowerBound, spot.upperBound, Tuning.knobThickness))
    }

    private func style(_ panel: TiledDropPreviewPanel, atLimit: Bool, radius: CGFloat) {
        panel.primaryScreenHeight = primaryHeight()
        panel.accentColor = atLimit ? .systemOrange : accentColor()
        panel.cornerRadius = radius
    }

    /// The same pointer macOS shows on a window's edge, so nothing changes
    /// as the pointer crosses from one to the other.
    private func cursor(for divider: TiledDivider) -> NSCursor {
        if #available(macOS 15.0, *) {
            return .frameResize(position: divider.axis == .horizontal ? .right : .bottom, directions: .all)
        }
        return divider.axis == .horizontal ? .resizeLeftRight : .resizeUpDown
    }

    /// The app under the pointer answers the same move, sometimes after us.
    private func setCursor(for divider: TiledDivider) {
        cursor(for: divider).set()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
            guard let self, self.hovered == divider, self.dragged == nil else { return }
            self.cursor(for: divider).set()
        }
    }

    /// The window server ignores a background app's cursor unless its
    /// connection asks. Private, and long used by other tools.
    private static func allowBackgroundCursor() {
        typealias Main = @convention(c) () -> Int32
        typealias Set = @convention(c) (Int32, Int32, CFString, CFTypeRef) -> Int32
        let handle = UnsafeMutableRawPointer(bitPattern: -2)
        guard let main = dlsym(handle, "CGSMainConnectionID"),
              let set = dlsym(handle, "CGSSetConnectionProperty") else { return }
        let connection = unsafeBitCast(main, to: Main.self)()
        _ = unsafeBitCast(set, to: Set.self)(connection, connection,
                                             "SetsCursorInBackground" as CFString, kCFBooleanTrue)
    }
}
