// Sheet for a custom scratchpad's key, opened from its card in the
// Workspaces tab. Save is off while the chord is taken, by HyprMac or by a
// macOS shortcut, and the caption says what holds it.

import SwiftUI

struct ScratchpadKeySheet: View {
    let scratchpad: ScratchpadDefinition
    @ObservedObject private var config = UserConfig.shared
    @Environment(\.dismiss) private var dismiss

    @State private var recordedKeyCode: UInt16 = 0
    @State private var useHypr = true
    @State private var useShift = false
    @State private var useControl = false
    @State private var useOption = false
    @State private var useCommand = false
    /// macOS shortcuts that are on. nil when they couldn't be read
    @State private var system: [SystemShortcut]? = []

    var body: some View {
        VStack(alignment: .leading, spacing: HyprSpacing.lg) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Key for \(scratchpad.name)")
                    .font(.hyprTitle)
                Text("Press it to bring up \(scratchpad.name), and again to put it away.")
                    .font(.hyprCaption)
                    .foregroundStyle(Color.hyprTextSecondary)
            }

            VStack(alignment: .leading, spacing: HyprSpacing.sm) {
                KeyRecorderView(
                    keyCode: $recordedKeyCode,
                    useHypr: $useHypr, useShift: $useShift,
                    useControl: $useControl, useOption: $useOption,
                    useCommand: $useCommand
                )
                KeyConflictCaption(conflict: conflict, systemUnreadable: system == nil)
            }

            HStack {
                if current != nil {
                    Button("Remove key") {
                        config.removeScratchpadKey(scratchpad.id)
                        dismiss()
                    }
                }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(recordedKeyCode == 0 || conflict != nil)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(HyprSpacing.xl)
        .frame(width: 440)
        .readingSystemShortcuts(into: $system)
        .onAppear { load() }
    }

    private var current: Keybind? { config.scratchpadKey(scratchpad.id) }

    private var modifiers: ModifierFlags {
        .from(hypr: useHypr, shift: useShift, control: useControl, option: useOption, command: useCommand)
    }

    private var conflict: KeyConflict? {
        guard recordedKeyCode != 0 else { return nil }
        return config.scratchpadKeyConflict(scratchpad.id, keyCode: recordedKeyCode,
                                            modifiers: modifiers, system: system)
    }

    private func load() {
        guard let current else { return }
        recordedKeyCode = current.keyCode
        useHypr    = current.modifiers.contains(.hypr)
        useShift   = current.modifiers.contains(.shift)
        useControl = current.modifiers.contains(.control)
        useOption  = current.modifiers.contains(.option)
        useCommand = current.modifiers.contains(.command)
    }

    private func save() {
        if config.setScratchpadKey(scratchpad.id, keyCode: recordedKeyCode, modifiers: modifiers, system: system) {
            dismiss()
        }
    }
}
