// The handle between two tiles: shows on hover, drags as an outline that
// stops at the minimums HyprMac knows, and resizes both sides once on
// release. Hypr + right drag moves the same lines from inside a tile. Each
// has its own switch in Settings → Advanced → Experimental.

import Cocoa

final class DividerController {
    private enum Tuning {
        // apps start a resize up to 3.4 pt outside their edge and 2.7 inside,
        // measured on 30 drags. past that a press is a scroll bar's or a button's
        static let reach: CGFloat = 4
        static let refresh: TimeInterval = 0.25
        static let handleLength: CGFloat = 96
        static let handleThickness: CGFloat = 4
    }

    /// The Experimental switches. Each takes only its own input.
    struct Switches: Equatable {
        var handle = false
        var rightDrag = false
        var isAnyOn: Bool { handle || rightDrag }
    }

    var switches: () -> Switches = { .init() }
    var dividers: () -> [TiledDivider] = { [] }
    var slots: () -> [CGWindowID: CGRect] = { [:] }
    /// where a Hypr + right drag puts every tile it changes
    var tileFrames: (TileResize, CGSize) -> [CGWindowID: CGRect] = { _, _ in [:] }
    /// a Hypr + right drag let go this far from its press
    var commitTile: (TileResize, CGSize) -> Void = { _, _ in }
    /// the divider let go at this position
    var commit: (TiledDivider, CGFloat) -> Void = { _, _ in }
    var accentColor: () -> NSColor = { .hyprCyan }
    var primaryHeight: () -> CGFloat = { 0 }
    var cornerRadius: () -> CGFloat = { 10 }

    private let tap = DividerTap()
    private let handle = TiledDropPreviewPanel()
    private let near = TiledDropPreviewPanel()
    private let far = TiledDropPreviewPanel()
    /// one outline per tile a Hypr + right drag changes
    private var tilePanels: [CGWindowID: TiledDropPreviewPanel] = [:]
    private var isStarted = false
    private var running = Switches()
    private var timer: Timer?
    private var zones: [DividerTap.Zone] = []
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
            self.commitTile(tile, delta)
            self.refresh()
        }
        tap.onCancel = { [weak self] in self?.clear() }
        if wanted.handle { Self.allowBackgroundCursor() }
        tap.start(left: wanted.handle, right: wanted.rightDrag)
        refresh()
        let timer = Timer(timeInterval: Tuning.refresh, repeats: true) { [weak self] _ in self?.refresh() }
        timer.tolerance = Tuning.refresh / 4
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func refresh() {
        guard dragged == nil, tile == nil else { return }
        let lines = dividers()
        zones = running.handle ? lines.map { .init(rect: $0.grabRect(reach: Tuning.reach), divider: $0) } : []
        tap.update(zones, dividers: running.rightDrag ? lines : [],
                   slots: running.rightDrag ? slots() : [:], primaryHeight: primaryHeight())
        if hovered != nil { hover(at: CGEvent(source: nil)?.location) }
    }

    func noteHypr(held: Bool) { tap.noteHypr(held: held) }

    private func moveTile(by delta: CGSize) {
        guard let tile else { return }
        let (frame, atLimit) = tile.resized(tile.slot, by: delta)
        var frames = tileFrames(tile, delta)
        if frames.isEmpty { frames = [tile.windowID: frame] }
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
        guard running.handle else { return }
        hover(at: CGEvent(source: nil)?.location)
    }

    private func hover(at point: CGPoint?) {
        guard running.handle, dragged == nil, tile == nil else { return }
        guard let point, zones.contains(where: { $0.rect.contains(point) }),
              let divider = DividerTap.divider(at: point, in: zones, primaryHeight: primaryHeight()) else {
            if hovered != nil {
                hovered = nil
                handle.hide()
                NSCursor.arrow.set()
            }
            return
        }
        setCursor(for: divider)
        guard divider != hovered else { return }
        hovered = divider
        showHandle(divider, at: divider.position, atLimit: false)
    }

    private func begin(_ divider: TiledDivider, at position: CGFloat) {
        hyprLog(.notice, .mouse, "divider drag: ws\(divider.workspace) \(divider.axis) leaf=\(divider.leafID) "
                + "from=\(Int(divider.position)) range=\(Int(divider.range.lowerBound))...\(Int(divider.range.upperBound))")
        dragged = divider
        move(to: position)
    }

    private func move(to position: CGFloat) {
        guard let divider = dragged else { return }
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
        let stopped = divider.clamped(divider.middle)
        hyprLog(.notice, .mouse, "divider even: ws\(divider.workspace) leaf=\(divider.leafID) "
                + "from=\(Int(divider.position)) middle=\(Int(divider.middle)) line=\(Int(stopped))")
        settle(divider, at: stopped)
    }

    private func settle(_ divider: TiledDivider, at position: CGFloat) {
        clear()
        if abs(position - divider.position) >= TilingConfig.manualResizeMinimumMove {
            commit(divider, position)
        }
        refresh()
    }

    private func clear() {
        dragged = nil
        hovered = nil
        tile = nil
        [handle, near, far].forEach { $0.hide() }
        tilePanels.values.forEach { $0.hide() }
        tilePanels = [:]
        NSCursor.arrow.set()
    }

    private func showHandle(_ divider: TiledDivider, at position: CGFloat, atLimit: Bool) {
        let extent = divider.extent
        let long = min(Tuning.handleLength, (divider.axis == .horizontal ? extent.height : extent.width) / 2)
        let thick = Tuning.handleThickness
        style(handle, atLimit: atLimit, radius: thick / 2)
        handle.isSolid = true
        handle.show(divider.axis == .horizontal
            ? CGRect(x: position - thick / 2, y: extent.midY - long / 2, width: thick, height: long)
            : CGRect(x: extent.midX - long / 2, y: position - thick / 2, width: long, height: thick))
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
