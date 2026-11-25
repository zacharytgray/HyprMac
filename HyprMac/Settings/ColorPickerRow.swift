// Color swatch used by Settings → Appearance for the corner marks, the
// focus border, the floating outline and the overlay accent. The swatch is
// a button that opens the shared color panel for its row, beside Settings.

import AppKit
import SwiftUI

/// `HStack` row of label + optional Reset button + color swatch,
/// sharing the "default vs. user-customized hex" reset semantics.
/// When `defaultLabel` is set and the color is unset (`!isCustom`),
/// shows a mono "<token> · default" chip next to the swatch instead
/// of a Reset button.
struct ColorPickerRow: View {
    let label: String
    let isCustom: Bool
    let onReset: () -> Void
    @Binding var color: Color
    var defaultLabel: String? = nil
    /// Read by VoiceOver as "<title> color" when `label` is empty.
    var accessibilityTitle: String = ""

    @State private var panelOwner = UUID()
    @State private var swatchView = SwatchViewHolder()

    var body: some View {
        HStack(spacing: 6) {
            if !label.isEmpty {
                Text(label)
                Spacer()
            }
            if isCustom {
                Button("Default", action: onReset)
                    .buttonStyle(.settings)
            } else if let defaultLabel {
                Text(defaultLabel)
                    .font(.hyprMonoXs)
                    .foregroundStyle(Color.settingsTextFaint)
            }
            Button(action: openPanel) { swatch }
                .buttonStyle(SwatchButtonStyle())
                .background(SwatchViewReader(holder: swatchView))
                .accessibilityLabel((label.isEmpty ? accessibilityTitle : label) + " color")
                .accessibilityValue(NSColor(color).hexString)
                .onDisappear { ColorPanelRouter.shared.release(panelOwner) }
        }
    }

    // a navy key with a rounded swatch and a hairline
    private var swatch: some View {
        RoundedRectangle(cornerRadius: HyprRadius.sm + 1, style: .continuous)
            .fill(color)
            .frame(width: 38, height: 20)
            .overlay(
                RoundedRectangle(cornerRadius: HyprRadius.sm + 1, style: .continuous)
                    .strokeBorder(Color.settingsHairline, lineWidth: 1)
            )
            .padding(2)
            .background(
                RoundedRectangle(cornerRadius: HyprRadius.md, style: .continuous)
                    .fill(Color.settingsRaised)
            )
            .contentShape(Rectangle())
    }

    private func openPanel() {
        let binding = $color
        ColorPanelRouter.shared.open(for: panelOwner, color: NSColor(color), anchor: swatchView.anchor) {
            binding.wrappedValue = Color(nsColor: $0)
        }
    }
}

// the swatch's AppKit view, so the panel knows its window and where it is
private final class SwatchViewHolder {
    weak var view: NSView?

    var anchor: ColorPanelRouter.Anchor? {
        guard let view, let window = view.window else { return nil }
        return .init(window: window, swatch: window.convertToScreen(view.convert(view.bounds, to: nil)))
    }
}

private struct SwatchViewReader: NSViewRepresentable {
    let holder: SwatchViewHolder

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        holder.view = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        holder.view = nsView
    }
}

// dims while pressed, like the other Settings buttons
private struct SwatchButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.75 : 1)
            .animation(HyprMotion.snap, value: configuration.isPressed)
    }
}

/// Hands the shared color panel to one swatch at a time. The swatch that
/// opened it last gets its changes. A swatch that goes away lets go, and
/// then no swatch gets them.
///
/// While a swatch holds it, the panel rides with the Settings window: a
/// child window ordered above it at its level, so it stays in front with
/// Settings and doesn't hide when HyprMac leaves the front. It opens beside
/// the swatch, unless the user moved it. Letting go puts it back as found.
@MainActor
final class ColorPanelRouter: NSObject {
    static let shared = ColorPanelRouter(panel: { NSColorPanel.shared })

    /// The window a swatch sits in, and the swatch's frame on screen.
    struct Anchor {
        let window: NSWindow
        let swatch: NSRect
    }

    private let panel: () -> NSPanel?
    private(set) var owner: UUID?
    private var onChange: ((NSColor) -> Void)?
    /// the panel's own settings from before it was attached
    private var saved: (hidesOnDeactivate: Bool, isFloatingPanel: Bool, level: NSWindow.Level)?
    /// where the panel was last put, on screen and from its window's origin
    private var placed: (frame: NSRect, offset: NSPoint)?

    /// `panel` returns nil in tests that check only the routing.
    init(panel: @escaping () -> NSPanel?) {
        self.panel = panel
    }

    func open(for id: UUID, color: NSColor, anchor: Anchor? = nil,
              onChange: @escaping (NSColor) -> Void) {
        claim(id, onChange: onChange)
        guard let panel = panel() else { return }
        if let colors = panel as? NSColorPanel {
            // detach first so setting the start color writes to no one
            colors.setTarget(nil)
            colors.setAction(nil)
            colors.showsAlpha = false
            colors.isContinuous = true
            colors.color = color
            colors.setTarget(self)
            colors.setAction(#selector(panelChanged(_:)))
        }
        if let anchor {
            place(panel, beside: anchor)
            attach(panel, to: anchor.window)
        }
        panel.orderFront(nil)
    }

    func claim(_ id: UUID, onChange: @escaping (NSColor) -> Void) {
        owner = id
        self.onChange = onChange
    }

    /// Does nothing unless `id` owns the panel, so an old row going away
    /// can't cut off the row that took over.
    func release(_ id: UUID) {
        guard owner == id else { return }
        owner = nil
        onChange = nil
        guard let panel = panel() else { return }
        if let colors = panel as? NSColorPanel {
            colors.setTarget(nil)
            colors.setAction(nil)
        }
        panel.orderOut(nil)
        detach(panel)
    }

    func deliver(_ color: NSColor) {
        onChange?(color)
    }

    /// Make `panel` a child of `window`, above it at its level. It keeps
    /// showing while HyprMac is not in front. A floating panel drops to the
    /// normal level when its app leaves the front, so it stops being one.
    func attach(_ panel: NSPanel, to window: NSWindow) {
        if saved == nil {
            saved = (panel.hidesOnDeactivate, panel.isFloatingPanel, panel.level)
        }
        if panel.parent !== window {
            panel.parent?.removeChildWindow(panel)
            window.addChildWindow(panel, ordered: .above)
        }
        panel.isFloatingPanel = false
        panel.level = window.level
        panel.hidesOnDeactivate = false
    }

    /// Undo `attach`: no parent, and the panel's own settings back.
    func detach(_ panel: NSPanel) {
        panel.parent?.removeChildWindow(panel)
        guard let saved else { return }
        self.saved = nil
        panel.isFloatingPanel = saved.isFloatingPanel
        panel.level = saved.level
        panel.hidesOnDeactivate = saved.hidesOnDeactivate
    }

    private func place(_ panel: NSPanel, beside anchor: Anchor) {
        let window = anchor.window.frame
        if let placed, Self.userMoved(panel: panel.frame, window: window, placed: placed) { return }
        guard let visible = anchor.window.screen?.visibleFrame else { return }
        let frame = Self.besideFrame(panel: panel.frame.size, window: window,
                                     swatch: anchor.swatch, visible: visible)
        panel.setFrame(frame, display: false)
        placed = (frame, NSPoint(x: frame.minX - window.minX, y: frame.minY - window.minY))
    }

    /// Whether the panel is somewhere HyprMac didn't put it. Where it was
    /// put, or the same distance from its window after Settings moved it
    /// along, still counts as ours.
    nonisolated static func userMoved(panel: NSRect, window: NSRect,
                          placed: (frame: NSRect, offset: NSPoint)) -> Bool {
        let offset = NSPoint(x: panel.minX - window.minX, y: panel.minY - window.minY)
        return panel.origin != placed.frame.origin && offset != placed.offset
    }

    /// Where the panel opens: touching the window's right edge, else its
    /// left, else inside the screen's right edge, so the pointer goes from
    /// the swatch to the panel without crossing a tile. Its middle is level
    /// with the swatch, kept on the screen. AppKit coordinates.
    nonisolated static func besideFrame(panel size: NSSize, window: NSRect, swatch: NSRect,
                            visible: NSRect) -> NSRect {
        let x: CGFloat
        if window.maxX + size.width <= visible.maxX {
            x = window.maxX
        } else if window.minX - size.width >= visible.minX {
            x = window.minX - size.width
        } else {
            x = visible.maxX - size.width
        }
        let y = min(max(swatch.midY - size.height / 2, visible.minY), visible.maxY - size.height)
        return NSRect(x: x.rounded(), y: y.rounded(), width: size.width, height: size.height)
    }

    @objc private func panelChanged(_ sender: NSColorPanel) {
        deliver(sender.color)
    }
}
