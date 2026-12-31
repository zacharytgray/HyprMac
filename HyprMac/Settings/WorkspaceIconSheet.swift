// Sheet for a workspace's icon, opened from its row in the Workspaces tab:
// an emoji, or an SF Symbol from a searchable list. A sheet and not a
// popover, which would close when the emoji viewer takes the click.

import SwiftUI

/// Draws a workspace's icon. Decoration: the number or name beside it is
/// what VoiceOver reads.
struct WorkspaceIconView: View {
    let icon: WorkspaceIcon
    let size: CGFloat

    var body: some View {
        Group {
            switch icon {
            case .emoji(let emoji): Text(emoji).font(.system(size: size))
            case .symbol(let name): Image(systemName: name).font(.system(size: size, weight: .semibold))
            }
        }
        .fixedSize()
        .accessibilityHidden(true)
    }
}

struct WorkspaceIconSheet: View {
    let workspace: Int
    @ObservedObject private var config = UserConfig.shared
    @Environment(\.dismiss) private var dismiss

    @State private var picked: WorkspaceIcon?
    @State private var emojiText = ""
    @State private var query = ""
    @FocusState private var emojiFocused: Bool

    private var name: String { UserConfig.workspaceDisplayName(workspace, names: config.workspaceNames) }

    var body: some View {
        VStack(alignment: .leading, spacing: HyprSpacing.lg) {
            HStack(spacing: HyprSpacing.md) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Icon for \(name)")
                        .font(.hyprTitle)
                    Text("Pick an emoji or a symbol.")
                        .font(.hyprCaption)
                        .foregroundStyle(Color.hyprTextSecondary)
                }
                Spacer()
                if let picked { WorkspaceIconView(icon: picked, size: 26) }
            }
            .frame(height: 36)

            HStack(spacing: HyprSpacing.sm) {
                TextField("Paste an emoji or select from the list", text: $emojiText)
                    .textFieldStyle(.roundedBorder)
                    .focused($emojiFocused)
                    .onChange(of: emojiText) { emojiTyped($0) }
                Button("Emoji list…") {
                    emojiFocused = true
                    // the viewer types into the focused field, focused a turn from now
                    DispatchQueue.main.async { NSApp.orderFrontCharacterPalette(nil) }
                }
            }

            VStack(alignment: .leading, spacing: HyprSpacing.sm) {
                TextField("Search symbols", text: $query)
                    .textFieldStyle(.roundedBorder)
                symbolGrid
            }

            HStack {
                if config.workspaceIcons[String(workspace)] != nil {
                    Button("Remove icon") { save(nil) }
                }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save") { save(picked) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(picked == nil)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(HyprSpacing.xl)
        .frame(width: 440)
        .onAppear(perform: load)
    }

    private var symbolGrid: some View {
        let names = WorkspaceSymbols.matches(query)
        return ScrollView {
            if names.isEmpty {
                Text("No symbol found. The full name of any SF Symbol works too.")
                    .font(.hyprCaption)
                    .foregroundStyle(Color.hyprTextSecondary)
                    .frame(maxWidth: .infinity)
                    .padding(.top, HyprSpacing.xl)
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 9), spacing: 4) {
                ForEach(names, id: \.self) { symbol in
                    let isPicked = picked == .symbol(symbol)
                    Button {
                        emojiText = ""
                        picked = .symbol(symbol)
                    } label: {
                        Image(systemName: symbol)
                            .font(.system(size: 16))
                            .frame(maxWidth: .infinity, minHeight: 34)
                            .background(RoundedRectangle(cornerRadius: HyprRadius.md, style: .continuous)
                                .fill(isPicked ? Color.accentColor.opacity(0.3) : .clear))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(symbol)
                    .accessibilityLabel(symbol)
                    .accessibilityAddTraits(isPicked ? .isSelected : [])
                }
            }
        }
        .frame(height: 220)
    }

    private func load() {
        picked = config.workspaceIcons[String(workspace)].flatMap(WorkspaceIcon.init(saved:))
        if case .emoji(let emoji) = picked { emojiText = emoji }
    }

    // the field holds one emoji: a new one replaces it, other text goes
    private func emojiTyped(_ text: String) {
        let emoji = WorkspaceIcon.lastEmoji(in: text)
        if let emoji {
            picked = .emoji(emoji)
        } else if case .emoji = picked {
            picked = nil
        }
        if text != emoji ?? "" { emojiText = emoji ?? "" }
    }

    private func save(_ icon: WorkspaceIcon?) {
        config.workspaceIcons[String(workspace)] = icon?.saved
        dismiss()
    }
}
