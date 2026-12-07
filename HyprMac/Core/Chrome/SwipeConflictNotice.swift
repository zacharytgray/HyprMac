// A one-time notice when a macOS trackpad gesture clashes with the swipe
// between workspaces: three-finger drag (the swipe does nothing) or a
// three-finger swipe between pages or full-screen apps (both happen). Once
// per kind, per Mac, remembered across launches. HyprMac's own HUD, like
// the failed-tile prompt: no notification permission, never takes focus.
// Its button opens the System Settings pane that fixes it, as the Settings
// row's does.

import AppKit
import SwiftUI

enum SwipeConflict: String, CaseIterable {
    /// macOS three-finger drag: the swipe does nothing
    case threeFingerDrag
    /// a macOS three-finger swipe between pages or full-screen apps: both
    /// happen
    case threeFingerSwipe

    init?(_ settings: TrackpadGestureSettings) {
        if settings.threeFingerDrag {
            self = .threeFingerDrag
        } else if settings.threeFingerHorizontal != .off {
            self = .threeFingerSwipe
        } else {
            return nil
        }
    }
}

/// Whether to show the notice, and the per-Mac record of kinds shown.
/// Internal state in UserDefaults, not a setting.
struct SwipeConflictNoticePolicy {
    static let defaultsKey = "SwipeConflictNoticesShown"
    let defaults: UserDefaults

    /// The conflict to tell the user about now: the swipe is on, macOS
    /// has a clashing gesture on, and that kind was never shown.
    func conflictToShow(swipeOn: Bool, settings: TrackpadGestureSettings) -> SwipeConflict? {
        guard swipeOn, let conflict = SwipeConflict(settings), !shown.contains(conflict.rawValue) else { return nil }
        return conflict
    }

    func markShown(_ conflict: SwipeConflict) {
        defaults.set(Array(shown.union([conflict.rawValue])).sorted(), forKey: Self.defaultsKey)
    }

    private var shown: Set<String> {
        Set(defaults.stringArray(forKey: Self.defaultsKey) ?? [])
    }
}

/// The notice's panel, top center of the screen under the pointer. Clicks
/// work without activating HyprMac; it hides on its own after `lifetime`.
final class SwipeConflictNoticeController {
    var lifetime: TimeInterval = 20
    var openURL: (URL) -> Void = { NSWorkspace.shared.open($0) }

    private var panel: NSPanel?
    private var hideWork: DispatchWorkItem?

    var isShowing: Bool { panel != nil }

    func show(_ settings: TrackpadGestureSettings) {
        mainThreadOnly()
        guard let note = settings.note else { return }
        close()
        let view = SwipeConflictNoticeView(text: note, buttonTitle: settings.settingsButtonTitle, open: { [weak self] in
            self?.close()
            self?.openURL(settings.settingsURL)
        }, dismiss: { [weak self] in
            self?.close()
        })
        let hosting = NSHostingView(rootView: view)
        let size = hosting.fittingSize
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(origin: .zero, size: size)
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
        p.becomesKeyOnlyIfNeeded = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        hosting.frame = NSRect(origin: .zero, size: rect.size)
        p.contentView = hosting
        p.orderFrontRegardless()
        panel = p
        let work = DispatchWorkItem { [weak self] in self?.close() }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + lifetime, execute: work)
    }

    func close() {
        hideWork?.cancel()
        hideWork = nil
        panel?.close()
        panel = nil
    }
}

private struct SwipeConflictNoticeView: View {
    let text: String
    let buttonTitle: String
    let open: () -> Void
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: HyprSpacing.md) {
            Image(systemName: "hand.draw")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(Color.red)
            VStack(alignment: .leading, spacing: HyprSpacing.sm) {
                Text("HyprMac's trackpad swipe between workspaces")
                    .font(.hyprBody.weight(.semibold))
                    .foregroundStyle(Color.hyprTextPrimary)
                Text(text)
                    .font(.hyprBody)
                    .foregroundStyle(Color.hyprTextPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(width: 380, alignment: .leading)
                HStack(spacing: HyprSpacing.sm) {
                    Button(buttonTitle, action: open).controlSize(.small)
                    Button("OK", action: dismiss).controlSize(.small)
                }
            }
        }
        .padding(HyprSpacing.md)
        .background(
            RoundedRectangle(cornerRadius: HyprRadius.lg, style: .continuous)
                .fill(Color.hyprBackground)
                .overlay(RoundedRectangle(cornerRadius: HyprRadius.lg, style: .continuous)
                    .stroke(Color.red.opacity(0.6), lineWidth: 1))
                .shadow(color: .black.opacity(0.3), radius: 12, y: 4)
        )
        .padding(12)
    }
}
