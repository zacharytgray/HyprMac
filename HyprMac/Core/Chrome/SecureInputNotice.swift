// "Keyboard shortcuts are paused while <App> has secure input on." Shown
// when a Hypr press is lost because another app holds Secure Event Input,
// once per run of missed presses. HyprMac's own HUD: it takes no clicks,
// never takes focus, and fades on its own.

import AppKit
import SwiftUI

final class SecureInputNoticeController {
    var lifetime: TimeInterval = 4

    private var panel: NSPanel?
    private var hideWork: DispatchWorkItem?

    var isShowing: Bool { panel != nil }

    static func message(holder: String) -> String {
        "Keyboard shortcuts are paused while \(holder) has secure input on"
    }

    /// Top center of the screen under the pointer.
    func show(holder: String) {
        mainThreadOnly()
        close()
        let hosting = NSHostingView(rootView: SecureInputNoticeView(text: Self.message(holder: holder)))
        let size = hosting.fittingSize
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: size.width, height: size.height)
        let rect = NSRect(x: visible.midX - size.width / 2, y: visible.maxY - size.height - 24,
                          width: size.width, height: size.height)
        let p = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.isFloatingPanel = true
        p.level = Constants.interfaceWindowLevel
        p.hidesOnDeactivate = false
        p.ignoresMouseEvents = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        hosting.frame = NSRect(origin: .zero, size: rect.size)
        p.contentView = hosting
        p.alphaValue = 0
        p.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { $0.duration = 0.15; p.animator().alphaValue = 1 }
        panel = p
        let work = DispatchWorkItem { [weak self] in self?.fadeOut() }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + lifetime, execute: work)
    }

    func close() {
        hideWork?.cancel()
        hideWork = nil
        panel?.close()
        panel = nil
    }

    private func fadeOut() {
        guard let p = panel else { return }
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.25; p.animator().alphaValue = 0 }) { [weak self] in
            guard self?.panel === p else { return }
            self?.close()
        }
    }
}

private struct SecureInputNoticeView: View {
    let text: String

    var body: some View {
        HStack(spacing: HyprSpacing.sm) {
            Image(systemName: "lock.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.hyprMagenta)
            Text(text)
                .font(.hyprBody)
                .foregroundStyle(Color.hyprTextPrimary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 460, alignment: .leading)
        }
        .padding(.horizontal, HyprSpacing.md)
        .padding(.vertical, HyprSpacing.sm)
        .background(
            RoundedRectangle(cornerRadius: HyprRadius.lg, style: .continuous)
                .fill(Color.hyprBackground)
                .overlay(RoundedRectangle(cornerRadius: HyprRadius.lg, style: .continuous)
                    .stroke(Color.hyprCyan.opacity(0.6), lineWidth: 1))
                .shadow(color: .black.opacity(0.3), radius: 12, y: 4)
        )
        .padding(12)
    }
}
