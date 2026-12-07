// Chord recorder shared by the keybind and app-launcher editor
// sheets.

import SwiftUI

/// Chord recorder. Modifier toggles plus a record button; while
/// recording, a local `NSEvent` monitor captures the next key down.
/// Modifier-only key codes are rejected so users cannot bind to a
/// bare modifier.
struct KeyRecorderView: View {
    @Binding var keyCode: UInt16
    @Binding var useHypr: Bool
    @Binding var useShift: Bool
    @Binding var useControl: Bool
    @Binding var useOption: Bool
    @Binding var useCommand: Bool

    @State private var isRecording = false
    @State private var recordingPulse = false
    @State private var keyMonitor: Any?

    var body: some View {
        VStack(alignment: .leading, spacing: HyprSpacing.sm) {
            // modifier toggles
            HStack(spacing: HyprSpacing.xs + 2) {
                ModifierToggle("hypr", isOn: $useHypr)
                ModifierToggle("⌃ Ctrl",  isOn: $useControl)
                ModifierToggle("⌥ Opt",   isOn: $useOption)
                ModifierToggle("⇧ Shift", isOn: $useShift)
                ModifierToggle("⌘ Cmd",   isOn: $useCommand)
            }

            // chord display / record button
            Button { isRecording.toggle() } label: {
                HStack(spacing: HyprSpacing.sm) {
                    if isRecording {
                        Circle()
                            .fill(Color.hyprMagenta)
                            .frame(width: 7, height: 7)
                            .opacity(recordingPulse ? 1 : 0.3)
                            .onAppear {
                                withAnimation(.easeInOut(duration: 0.6).repeatForever(autoreverses: true)) {
                                    recordingPulse = true
                                }
                            }
                            .onDisappear { recordingPulse = false }
                        Text("Press a key…")
                            .font(.hyprBody)
                            .foregroundStyle(Color.hyprMagenta)
                    } else if keyCode != 0 {
                        KeybadgeView(bind: previewBind)
                    } else {
                        Text("Click to record a chord")
                            .font(.hyprBody)
                            .foregroundStyle(Color.hyprTextSecondary)
                    }
                    Spacer()
                }
                .padding(.horizontal, HyprSpacing.md)
                .padding(.vertical, HyprSpacing.sm + 1)
                .background(
                    RoundedRectangle(cornerRadius: HyprRadius.md, style: .continuous)
                        .fill(isRecording
                              ? Color.hyprMagenta.opacity(0.07)
                              : Color.hyprSurface)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: HyprRadius.md, style: .continuous)
                        .strokeBorder(isRecording
                                      ? Color.hyprMagenta.opacity(0.65)
                                      : Color.hyprSeparator,
                                      lineWidth: isRecording ? 1 : 0.5)
                )
            }
            .buttonStyle(.plain)
            .onAppear { setupKeyMonitor() }
            .onDisappear { removeKeyMonitor() }
        }
    }

    private var previewBind: Keybind {
        Keybind(keyCode: keyCode, modifiers: currentModifiers, action: .toggleFloating)
    }

    var currentModifiers: ModifierFlags {
        .from(hypr: useHypr, shift: useShift, control: useControl, option: useOption, command: useCommand)
    }

    private func setupKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard isRecording else { return event }
            let code = event.keyCode
            if kModifierKeyCodes.contains(Int(code)) { return nil }
            keyCode = code
            isRecording = false
            return nil
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        isRecording = false
    }
}

// MARK: - modifier toggle

struct ModifierToggle: View {
    let label: String
    @Binding var isOn: Bool

    init(_ label: String, isOn: Binding<Bool>) {
        self.label = label
        _isOn = isOn
    }

    var body: some View {
        Button { isOn.toggle() } label: {
            Text(label)
                .font(.hyprMonoSm)
                // fallback glyphs like ⇧ would otherwise make one pill taller
                .frame(height: 14)
                .padding(.horizontal, HyprSpacing.sm)
                .padding(.vertical, HyprSpacing.xs + 1)
                .background(
                    RoundedRectangle(cornerRadius: HyprRadius.sm, style: .continuous)
                        .fill(isOn
                              ? Color.hyprCyan.opacity(0.15)
                              : Color.hyprSurface)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: HyprRadius.sm, style: .continuous)
                        .strokeBorder(isOn
                                      ? Color.hyprCyan.opacity(0.55)
                                      : Color.hyprSeparator,
                                      lineWidth: 0.5)
                )
                .foregroundStyle(isOn ? Color.hyprCyan : Color.hyprTextPrimary)
        }
        .buttonStyle(.plain)
        .animation(HyprMotion.snap, value: isOn)
    }
}

// MARK: - conflict caption

/// Under a recorder: what already holds the recorded chord, and a muted line
/// when macOS shortcuts couldn't be read.
struct KeyConflictCaption: View {
    let conflict: KeyConflict?
    let systemUnreadable: Bool

    var body: some View {
        if let conflict {
            Text(conflict.message)
                .font(.caption2)
                .foregroundStyle(.red)
        }
        if systemUnreadable {
            Text("Couldn't read macOS shortcuts. Check System Settings → Keyboard → Keyboard Shortcuts.")
                .font(.caption2)
                .foregroundStyle(Color.hyprTextTertiary)
        }
    }
}

extension View {
    /// reads macOS shortcuts when the sheet opens and again whenever HyprMac
    /// becomes active, so a change in System Settings shows up
    func readingSystemShortcuts(into system: Binding<[SystemShortcut]?>) -> some View {
        onAppear { system.wrappedValue = SystemShortcuts.read() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                system.wrappedValue = SystemShortcuts.read()
            }
    }
}
