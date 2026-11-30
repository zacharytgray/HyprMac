// Corner brackets shown around the focused window while the Hypr key is
// held. Screenshot-tool style: four L-shaped marks at the window corners,
// scale-in on Hypr-down, fade-out on Hypr-up. Independent of the
// focus-border toggle, off when the bracket style is off.

import Cocoa

/// Camera/screenshot-style corner brackets pointing at the focused
/// window's corners. Single borderless `NSPanel` at `.floating` tier
/// hosting four `CAShapeLayer`s — one per corner. On a window above that
/// tier, like a modal dialog, the panel goes just above it (`ChromeLevel`).
///
/// Lifecycle:
/// ```
/// hidden  --show()-->     visible   (scale-in + fade-in)
/// visible --updatePos()-> visible   (re-stamp paths, no animation)
/// visible --hide()-->     hidden   (fade-out + orderOut)
/// ```
///
/// Threading: main-thread only.
class FocusBrackets {
    private(set) var trackedWindowID: CGWindowID?
    private(set) var isVisible = false

    private var panel: NSPanel?
    private var hostView: NSView?
    // ordered [topLeft, topRight, bottomLeft, bottomRight]
    private var cornerLayers: [CAShapeLayer] = []
    // contrast outline drawn behind each corner. same path, wider stroke,
    // color picked from accent brightness (white outline behind dark
    // accent, black outline behind light accent).
    private var outlineLayers: [CAShapeLayer] = []
    private var trackedFrame: CGRect?
    // set while the marks travel to a teleported window's new frame
    private var glideTarget: CGRect?
    private(set) var style: FocusBracketStyle = .rounded
    private(set) var markRadius: CGFloat = UserConfigDefaults.focusBracketRadius
    private(set) var markThickness: CGFloat = UserConfigDefaults.focusBracketThickness
    private(set) var markLength: CGFloat = UserConfigDefaults.focusBracketLength

    /// Set by `applyAppearance` from the bracket color.
    var accentCGColor: CGColor = UserConfigDefaults.focusBracketColor.cgColor

    /// Primary screen height for CG → NS coordinate flip. Set from
    /// `WindowManager` alongside `FocusBorder.primaryScreenHeight`.
    var primaryScreenHeight: CGFloat = 0

    /// Live CG layers by window id. The panel takes its level from the
    /// marked window (`ChromeLevel`), so the marks draw on a modal dialog
    /// and not under it. Tests inject it.
    var windowLayers: ([CGWindowID]) -> [CGWindowID: Int] = WindowStacking.layers(of:)

    /// The panel's level, nil before the first show. For tests.
    var currentPanelLevel: NSWindow.Level? { panel?.level }

    private enum Tuning {
        // inset from window edge — brackets sit *inside* the window
        // padded away from its edge. shared with the floater marks.
        static let inset: CGFloat = CornerMarkGeometry.focusMarkInset
        // outward translation each corner starts at during scale-in.
        // brackets snap inward from this offset, mimicking a camera
        // autofocus locking on.
        static let initialOffset: CGFloat = 6
        static let scaleInDurationSec: TimeInterval = 0.10
        static let fadeOutDurationSec: TimeInterval = 0.12
    }

    deinit {
        panel?.orderOut(nil)
    }

    // MARK: - public API

    /// Where the marks sit now, CG coordinates. nil while hidden.
    var frame: CGRect? { isVisible ? trackedFrame : nil }

    /// Show brackets around `rect`. Scale-in animation on first appear,
    /// re-stamps in place when already visible on a different window or
    /// frame. With `glide`, a window switch travels from the old window
    /// instead of scaling in.
    func show(around rect: CGRect, windowID: CGWindowID, glide: TimeInterval? = nil) {
        mainThreadOnly()
        guard style != .off else { hide(); return }
        if isGliding(to: rect, windowID: windowID) { return }
        cancelGlide()

        let p: NSPanel
        if let existing = panel {
            p = existing
        } else {
            p = makePanel(frame: panelRect(for: rect))
            panel = p
        }
        let level = ChromeLevel.forWindow(layer: windowLayers([windowID])[windowID])
        if p.level != level { p.level = level }

        let isFirstAppear = !isVisible
        let isWindowSwitch = trackedWindowID != nil && trackedWindowID != windowID
        let glideFrom = glide != nil && !isFirstAppear && isWindowSwitch ? trackedFrame : nil

        // stampCornerPaths needs a tracked id, so set it before the first stamp
        // (and after every hide, which clears it).
        trackedWindowID = windowID
        if let glideFrom, let glide, self.glide(from: glideFrom, to: rect, duration: glide) {
            applyStrokeColors()
            return
        }
        trackedFrame = rect
        p.setFrame(panelRect(for: rect), display: false)
        layoutHostView(in: p)
        stampCornerPaths()

        applyStrokeColors()

        p.alphaValue = 1.0
        p.orderFront(nil)
        isVisible = true
        if isFirstAppear || isWindowSwitch {
            animateScaleIn()
        }
    }

    // accent color may have changed since last show — update both
    // the colored stroke and the contrast outline behind it.
    private func applyStrokeColors() {
        let outline = Self.contrastOutlineColor(for: accentCGColor)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for layer in cornerLayers { layer.strokeColor = accentCGColor }
        for layer in outlineLayers { layer.strokeColor = outline }
        CATransaction.commit()
    }

    /// Repaint the marks in `color` when it changed. No re-stamp, no animation.
    func recolor(_ color: CGColor) {
        mainThreadOnly()
        guard color != accentCGColor else { return }
        accentCGColor = color
        applyStrokeColors()
    }

    /// Re-position brackets to `rect` without animation. Called when the
    /// focused window changes mid-press (e.g. via Hypr+arrow).
    func updatePosition(_ rect: CGRect) {
        mainThreadOnly()
        guard let p = panel, isVisible else { return }
        if isGliding(to: rect, windowID: trackedWindowID) { return }
        cancelGlide()
        p.setFrame(panelRect(for: rect), display: false)
        layoutHostView(in: p)
        stampCornerPaths()
        trackedFrame = rect
    }

    /// Rebuild visible bracket paths after the configured radius changes.
    func refreshCornerRadius() {
        mainThreadOnly()
        guard isVisible else { return }
        stampCornerPaths()
    }

    /// Apply bracket style and color without replaying the entrance animation.
    func applyAppearance(
        style: FocusBracketStyle,
        color: CGColor,
        radius: CGFloat,
        thickness: CGFloat,
        length: CGFloat = UserConfigDefaults.focusBracketLength
    ) {
        mainThreadOnly()
        self.style = style
        accentCGColor = color
        markRadius = max(0, min(32, radius))
        markThickness = max(1, min(6, thickness))
        markLength = max(4, min(40, length))
        guard style != .off else { hide(); return }
        guard isVisible else { return }
        stampCornerPaths()
        let outline = Self.contrastOutlineColor(for: color)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for layer in cornerLayers { layer.strokeColor = color }
        for layer in outlineLayers { layer.strokeColor = outline }
        CATransaction.commit()
    }

    func currentAppearance() -> (style: FocusBracketStyle, color: CGColor?, radius: CGFloat, thickness: CGFloat, length: CGFloat) {
        (style, cornerLayers.first?.strokeColor, markRadius, markThickness, markLength)
    }

    func currentPathCount() -> Int {
        cornerLayers.compactMap(\.path).count
    }

    func currentStrokeWidths() -> (mark: CGFloat?, outline: CGFloat?) {
        (cornerLayers.first?.lineWidth, outlineLayers.first?.lineWidth)
    }

    func currentPathBounds() -> CGRect? {
        cornerLayers.first?.path?.boundingBox
    }

    /// Fade out and order out. Cheap to call repeatedly — no-op when
    /// already hidden.
    func hide(fade: Bool = true) {
        mainThreadOnly()
        guard isVisible, let p = panel else { return }
        isVisible = false
        trackedWindowID = nil
        trackedFrame = nil
        glideTarget = nil
        // a pass about to block the main thread would hold a fade until it ends
        guard fade else {
            p.orderOut(nil)
            return
        }

        let captured = p
        let duration = Tuning.fadeOutDurationSec

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = duration
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            captured.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard self?.isVisible == false else { return }
            captured.orderOut(nil)
            captured.alphaValue = 1.0
        })
    }

    // MARK: - drawing

    /// `target` is the window's rect in host coordinates. nil is the
    /// whole host, which is the window except mid-glide.
    private func stampCornerPaths(in target: CGRect? = nil) {
        guard let host = hostView, trackedWindowID != nil else { return }
        let bounds = host.bounds
        let paths = CornerMarkGeometry.paths(
            in: target ?? bounds, inset: Tuning.inset,
            radius: markRadius, legLength: markLength)

        ensureCornerLayers(host: host)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for i in 0..<4 {
            outlineLayers[i].frame = bounds
            outlineLayers[i].path = paths[i]
            outlineLayers[i].lineWidth = CornerMarkGeometry.outlineWidth(markThickness)
            cornerLayers[i].frame = bounds
            cornerLayers[i].path = paths[i]
            cornerLayers[i].lineWidth = markThickness
        }
        CATransaction.commit()
    }

    private func ensureCornerLayers(host: NSView) {
        guard cornerLayers.isEmpty, let hostLayer = host.layer else { return }
        let outlineColor = Self.contrastOutlineColor(for: accentCGColor)
        for _ in 0..<4 {
            // outline layer first so it sits *behind* the colored stroke.
            let outline = CAShapeLayer()
            outline.fillColor = nil
            outline.strokeColor = outlineColor
            outline.lineWidth = CornerMarkGeometry.outlineWidth(markThickness)
            outline.lineCap = .round
            outline.lineJoin = .round
            hostLayer.addSublayer(outline)
            outlineLayers.append(outline)

            let layer = CAShapeLayer()
            layer.fillColor = nil
            layer.strokeColor = accentCGColor
            layer.lineWidth = markThickness
            layer.lineCap = .round
            layer.lineJoin = .round
            hostLayer.addSublayer(layer)
            cornerLayers.append(layer)
        }
    }

    /// Pick a contrasting outline color for `accent`. Dark accents get a
    /// white outline; light accents get a black one. Falls back to black
    /// for colors whose components can't be resolved.
    static func contrastOutlineColor(for accent: CGColor) -> CGColor {
        guard let ns = NSColor(cgColor: accent)?
                .usingColorSpace(.deviceRGB) else {
            return NSColor.black.cgColor
        }
        // ITU-R BT.601 relative luminance
        let lum = 0.299 * ns.redComponent
                + 0.587 * ns.greenComponent
                + 0.114 * ns.blueComponent
        return (lum < 0.5 ? NSColor.white : NSColor.black).cgColor
    }

    // MARK: - animation

    /// Travel the marks from `old` to `new`, CG coordinates, while the
    /// window itself snaps. The panel covers both frames for the trip and
    /// shrinks back to the window when it lands. Same screen only.
    @discardableResult
    func glide(from old: CGRect, to new: CGRect, duration: TimeInterval) -> Bool {
        mainThreadOnly()
        guard let p = panel, isVisible, cornerLayers.count == 4 else { return false }
        let union = old.union(new)
        p.setFrame(panelRect(for: union), display: false)
        layoutHostView(in: p)
        // the new frame inside the union panel, NS (y up) host coordinates
        let target = CGRect(x: new.minX - union.minX, y: union.maxY - new.maxY,
                            width: new.width, height: new.height)
        stampCornerPaths(in: target)
        trackedFrame = new
        glideTarget = new

        // where each corner starts, relative to where it lands. CG y grows
        // down, so the NS offset flips sign. ordered TL, TR, BL, BR
        let top = -(old.minY - new.minY), bottom = -(old.maxY - new.maxY)
        let left = old.minX - new.minX, right = old.maxX - new.maxX
        let offsets = [CGSize(width: left, height: top), CGSize(width: right, height: top),
                       CGSize(width: left, height: bottom), CGSize(width: right, height: bottom)]

        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in self?.finishGlide(at: new) }
        for i in 0..<4 {
            for layer in [outlineLayers[i], cornerLayers[i]] {
                layer.removeAnimation(forKey: "scaleIn")
                layer.removeAnimation(forKey: "fadeIn")
                let move = CABasicAnimation(keyPath: "transform")
                move.fromValue = NSValue(caTransform3D: CATransform3DMakeTranslation(offsets[i].width, offsets[i].height, 0))
                move.toValue = NSValue(caTransform3D: CATransform3DIdentity)
                move.duration = duration
                move.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.3, 1)
                layer.transform = CATransform3DIdentity
                layer.opacity = 1
                layer.add(move, forKey: "glide")
            }
        }
        CATransaction.commit()
        return true
    }

    /// Move the marks to `new` and play the entrance there, for a window
    /// sent to another screen, where `glide` can't follow.
    @discardableResult
    func arrive(at new: CGRect) -> Bool {
        mainThreadOnly()
        guard panel != nil, isVisible, cornerLayers.count == 4 else { return false }
        updatePosition(new)
        // the press's own show() for this frame keeps the entrance running
        glideTarget = new
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in self?.finishGlide(at: new) }
        animateScaleIn()
        CATransaction.commit()
        return true
    }

    private func isGliding(to rect: CGRect, windowID: CGWindowID?) -> Bool {
        guard let glideTarget, isVisible, windowID == trackedWindowID else { return false }
        return TeleportPlanner.travel(glideTarget, rect) < TeleportPlanner.minimumTravel
    }

    private func cancelGlide() {
        guard glideTarget != nil else { return }
        glideTarget = nil
        for layer in outlineLayers + cornerLayers { layer.removeAnimation(forKey: "glide") }
    }

    // back to a panel the size of the window, so the rest of the class
    // can keep assuming panel rect == window rect
    private func finishGlide(at rect: CGRect) {
        guard let glideTarget, glideTarget.equalTo(rect), isVisible, let p = panel else { return }
        self.glideTarget = nil
        p.setFrame(panelRect(for: rect), display: false)
        layoutHostView(in: p)
        stampCornerPaths()
    }

    private func animateScaleIn() {
        guard cornerLayers.count == 4 else { return }
        let off = Tuning.initialOffset
        // direction each corner translates outward from the window center
        // during the initial state — TL: (-,+), TR: (+,+), BL: (-,-), BR: (+,-)
        let offsets: [CGSize] = [
            CGSize(width: -off, height: off),
            CGSize(width: off, height: off),
            CGSize(width: -off, height: -off),
            CGSize(width: off, height: -off),
        ]
        for i in 0..<4 {
            for layer in [outlineLayers[i], cornerLayers[i]] {
                let dx = offsets[i].width
                let dy = offsets[i].height
                let from = CATransform3DMakeTranslation(dx, dy, 0)
                let to = CATransform3DIdentity

                let trans = CABasicAnimation(keyPath: "transform")
                trans.fromValue = NSValue(caTransform3D: from)
                trans.toValue = NSValue(caTransform3D: to)
                trans.duration = Tuning.scaleInDurationSec
                trans.timingFunction = CAMediaTimingFunction(name: .easeOut)
                trans.fillMode = .both
                trans.isRemovedOnCompletion = true

                let opacity = CABasicAnimation(keyPath: "opacity")
                opacity.fromValue = 0
                opacity.toValue = 1
                opacity.duration = Tuning.scaleInDurationSec
                opacity.timingFunction = CAMediaTimingFunction(name: .easeOut)
                opacity.fillMode = .both
                opacity.isRemovedOnCompletion = true

                layer.transform = to
                layer.opacity = 1
                layer.add(trans, forKey: "scaleIn")
                layer.add(opacity, forKey: "fadeIn")
            }
        }
    }

    // MARK: - panel setup

    private func makePanel(frame: NSRect) -> NSPanel {
        let p = ClickThroughPanel(contentRect: frame,
                                  styleMask: [.borderless, .nonactivatingPanel],
                                  backing: .buffered, defer: false)
        p.isFloatingPanel = true
        p.level = ChromeLevel.normal
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = false
        p.ignoresMouseEvents = true
        p.collectionBehavior = [.canJoinAllSpaces, .stationary]
        p.animationBehavior = .none

        let host = NSView()
        let hosted = CALayer()
        hosted.masksToBounds = false
        host.layer = hosted
        host.wantsLayer = true
        p.contentView?.addSubview(host)
        hostView = host
        layoutHostView(in: p)
        return p
    }

    private func layoutHostView(in panel: NSPanel) {
        guard let host = hostView, let content = panel.contentView else { return }
        host.frame = content.bounds
    }

    /// Panel rect = window rect exactly (no expansion). Brackets are
    /// inset *into* the window via path coordinates, not via panel size.
    private func panelRect(for cgRect: CGRect) -> NSRect {
        let primaryH = primaryScreenHeight
        let nsY = primaryH - cgRect.origin.y - cgRect.height
        return NSRect(x: cgRect.origin.x, y: nsY,
                      width: cgRect.width, height: cgRect.height)
    }
}

/// The four rounded corner marks of the Hypr-key focus marks.
enum CornerMarkGeometry {
    /// how far the marks sit inside the window edge
    static let focusMarkInset: CGFloat = 14

    /// The contrast outline behind each mark: the mark's stroke plus a
    /// point on each side.
    static func outlineWidth(_ thickness: CGFloat) -> CGFloat { thickness + 2 }

    /// The smallest window side the default focus marks fit on. Along each
    /// axis two corner marks each reach the inset, the arc radius and a leg
    /// in from the edge, and a gap of one outline stroke keeps their round
    /// caps apart: 2 × (14 + 20 + 15) + (4.5 + 2) = 104.5 pt. The scale-in
    /// starts the marks outward, so it needs no more room. Below this the
    /// marks meet or cross. A pop-up smaller on either side is left alone
    /// (`WindowAdmissionFilter.minimumPopUpSide`).
    static let smallestMarkedSide: CGFloat =
        2 * (focusMarkInset + UserConfigDefaults.focusBracketRadius + UserConfigDefaults.focusBracketLength)
        + outlineWidth(UserConfigDefaults.focusBracketThickness)

    /// One path per corner, ordered [topLeft, topRight, bottomLeft,
    /// bottomRight], in NS (y up) coordinates of `frame`. Each is a
    /// straight leg, a 90° arc of `radius`, and another leg, tangent to
    /// the edges inset by `inset`.
    static func paths(in frame: CGRect, inset: CGFloat, radius r: CGFloat,
                      legLength leg: CGFloat) -> [CGPath] {
        let x0 = frame.minX, y0 = frame.minY
        let W = frame.maxX
        let H = frame.maxY

        // arc centers chosen so the arc is tangent to the inset edges:
        // top edge at y = H - inset, left edge at x = inset, etc.
        let centers = [
            CGPoint(x: x0 + inset + r, y: H - inset - r),  // TL
            CGPoint(x: W - inset - r, y: H - inset - r),   // TR
            CGPoint(x: x0 + inset + r, y: y0 + inset + r), // BL
            CGPoint(x: W - inset - r, y: y0 + inset + r),  // BR
        ]
        let arcs: [(CGFloat, CGFloat)] = [
            (.pi / 2, .pi),         // TL: top tangent → left tangent
            (0, .pi / 2),           // TR: right tangent → top tangent
            (.pi, 3 * .pi / 2),     // BL: left tangent → bottom tangent
            (3 * .pi / 2, 2 * .pi), // BR: bottom tangent → right tangent
        ]
        return (0..<4).map {
            cornerPath(center: centers[$0], arcRadius: r,
                       startAngle: arcs[$0].0, endAngle: arcs[$0].1, legLength: leg)
        }
    }

    /// Build a single corner bracket: a straight leg, a 90° arc, another
    /// straight leg. Legs extend tangent to the arc, along the window's
    /// inset edges.
    private static func cornerPath(center: CGPoint,
                                   arcRadius: CGFloat,
                                   startAngle: CGFloat,
                                   endAngle: CGFloat,
                                   legLength: CGFloat) -> CGPath {
        let path = CGMutablePath()
        let start = CGPoint(x: center.x + arcRadius * cos(startAngle),
                            y: center.y + arcRadius * sin(startAngle))
        let end = CGPoint(x: center.x + arcRadius * cos(endAngle),
                          y: center.y + arcRadius * sin(endAngle))
        // tangent unit vectors at start (going away from the arc) and
        // end (going away from the arc). for a CCW arc, the before-arc
        // direction at `start` is the radius rotated -90°, and the
        // after-arc direction at `end` is the radius rotated +90°.
        let startTangent = CGPoint(x: sin(startAngle), y: -cos(startAngle))
        let endTangent = CGPoint(x: -sin(endAngle), y: cos(endAngle))

        let leg1 = CGPoint(x: start.x + startTangent.x * legLength,
                           y: start.y + startTangent.y * legLength)
        let leg2 = CGPoint(x: end.x + endTangent.x * legLength,
                           y: end.y + endTangent.y * legLength)

        path.move(to: leg1)
        path.addLine(to: start)
        if arcRadius > 0 {
            path.addArc(center: center, radius: arcRadius,
                        startAngle: startAngle, endAngle: endAngle,
                        clockwise: false)
        }
        path.addLine(to: leg2)
        return path
    }
}

/// Which color the Hypr-key focus marks use: the Floating color on a
/// floating window, the configured mark color otherwise.
enum FocusMarkColor {
    static func resolve(focusedIsFloating: Bool, markColor: CGColor,
                        floatingColor: CGColor) -> CGColor {
        focusedIsFloating ? floatingColor : markColor
    }
}
