// Color swatch used by Settings → Appearance for the corner marks, the
// focus border, the floating outline and the overlay accent. The swatch is
// a button that opens the shared color panel for its row.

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
        ColorPanelRouter.shared.open(for: panelOwner, color: NSColor(color)) {
            binding.wrappedValue = Color(nsColor: $0)
        }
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
@MainActor
final class ColorPanelRouter: NSObject {
    static let shared = ColorPanelRouter(panel: { NSColorPanel.shared })

    private let panel: () -> NSColorPanel?
    private(set) var owner: UUID?
    private var onChange: ((NSColor) -> Void)?

    /// `panel` returns nil in tests, so only the routing runs.
    init(panel: @escaping () -> NSColorPanel?) {
        self.panel = panel
    }

    func open(for id: UUID, color: NSColor, onChange: @escaping (NSColor) -> Void) {
        claim(id, onChange: onChange)
        guard let panel = panel() else { return }
        // detach first so setting the start color writes to no one
        panel.setTarget(nil)
        panel.setAction(nil)
        panel.showsAlpha = false
        panel.isContinuous = true
        panel.color = color
        panel.setTarget(self)
        panel.setAction(#selector(panelChanged(_:)))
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
        panel.setTarget(nil)
        panel.setAction(nil)
        panel.orderOut(nil)
    }

    func deliver(_ color: NSColor) {
        onChange?(color)
    }

    @objc private func panelChanged(_ sender: NSColorPanel) {
        deliver(sender.color)
    }
}
