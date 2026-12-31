// Sheet for a workspace's icon, opened from its row in the Workspaces tab:
// a symbol, an app's icon, an emoji or a picture. A sheet and not a popover,
// which would close when the emoji viewer takes the click.

import SwiftUI
import UniformTypeIdentifiers

/// Draws a workspace's icon. Decoration: the number or name beside it is
/// what VoiceOver reads.
struct WorkspaceIconView: View {
    let icon: WorkspaceIcon
    let size: CGFloat

    var body: some View {
        Group {
            switch icon {
            case .emoji(let emoji):
                Text(emoji).font(.system(size: size))
            case .symbol(let name):
                Image(systemName: name).font(.system(size: size, weight: .semibold))
            case .app, .image:
                if let picture = icon.picture {
                    // about as tall as an emoji of that size
                    Image(nsImage: picture)
                        .renderingMode(icon.isSingleColor ? .template : .original)
                        .resizable().interpolation(.high)
                        .frame(width: size * 1.25, height: size * 1.25)
                }
            }
        }
        .fixedSize()
        .accessibilityHidden(true)
    }
}

struct WorkspaceIconSheet: View {
    enum Tab: String, CaseIterable {
        case symbols = "Symbols", apps = "Apps", emoji = "Emoji", picture = "Picture"
    }

    // sites with free icons to download. HyprMac itself never contacts them
    static let iconSites: [(name: String, detail: String, url: URL)] = [
        ("Iconify", "symbols and logos from many free icon sets", URL(string: "https://icon-sets.iconify.design/")!),
        ("Dashboard Icons", "color logos of apps and services", URL(string: "https://dashboardicons.com/")!),
    ]

    let workspace: Int
    @ObservedObject private var config = UserConfig.shared
    @Environment(\.dismiss) private var dismiss

    @State private var tab: Tab
    @State private var picked: WorkspaceIcon?
    @State private var emojiText = ""
    @State private var symbolQuery = ""
    @State private var appQuery = ""
    /// nil while the list is being read
    @State private var apps: [InstalledApp]?
    @State private var pictureError: String?
    @FocusState private var emojiFocused: Bool

    init(workspace: Int, tab: Tab? = nil, apps: [InstalledApp]? = nil) {
        self.workspace = workspace
        let icon = UserConfig.shared.workspaceIcons[String(workspace)].flatMap(WorkspaceIcon.init(saved:))
        _picked = State(initialValue: icon)
        _apps = State(initialValue: apps)
        if case .emoji(let emoji) = icon { _emojiText = State(initialValue: emoji) }
        _tab = State(initialValue: tab ?? Self.tab(for: icon))
    }

    static func tab(for icon: WorkspaceIcon?) -> Tab {
        switch icon {
        case nil, .symbol: return .symbols
        case .app: return .apps
        case .emoji: return .emoji
        case .image: return .picture
        }
    }

    private var name: String { UserConfig.workspaceDisplayName(workspace, names: config.workspaceNames) }

    var body: some View {
        VStack(alignment: .leading, spacing: HyprSpacing.lg) {
            HStack(spacing: HyprSpacing.md) {
                Text("Icon for \(name)")
                    .font(.hyprTitle)
                    .lineLimit(1)
                Spacer()
                if let picked { WorkspaceIconView(icon: picked, size: 26) }
            }
            .frame(height: 36)

            Picker("Kind of icon", selection: $tab) {
                ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            Group {
                switch tab {
                case .symbols: symbolTab
                case .apps: appTab
                case .emoji: emojiTab
                case .picture: pictureTab
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .frame(height: 260, alignment: .top)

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
        .task {
            guard apps == nil else { return }
            apps = await Task.detached(priority: .userInitiated) { InstalledApp.all() }.value
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.hyprCaption)
            .foregroundStyle(Color.hyprTextSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func pick(_ icon: WorkspaceIcon) {
        emojiText = ""
        picked = icon
    }

    private func highlight(_ isPicked: Bool) -> some View {
        RoundedRectangle(cornerRadius: HyprRadius.md, style: .continuous)
            .fill(isPicked ? Color.accentColor.opacity(0.3) : .clear)
    }

    // MARK: symbols

    private var symbolTab: some View {
        let names = WorkspaceSymbols.matches(symbolQuery)
        return VStack(alignment: .leading, spacing: HyprSpacing.sm) {
            TextField("Search symbols", text: $symbolQuery)
                .textFieldStyle(.roundedBorder)
            ScrollView {
                if names.isEmpty {
                    caption("No symbol found. The full name of any SF Symbol works too.")
                        .frame(maxWidth: .infinity)
                        .padding(.top, HyprSpacing.xl)
                }
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 9), spacing: 4) {
                    ForEach(names, id: \.self) { symbol in
                        let isPicked = picked == .symbol(symbol)
                        Button { pick(.symbol(symbol)) } label: {
                            Image(systemName: symbol)
                                .font(.system(size: 16))
                                .frame(maxWidth: .infinity, minHeight: 34)
                                .background(highlight(isPicked))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(symbol)
                        .accessibilityLabel(symbol)
                        .accessibilityAddTraits(isPicked ? .isSelected : [])
                    }
                }
            }
        }
    }

    // MARK: apps

    private var appTab: some View {
        VStack(alignment: .leading, spacing: HyprSpacing.sm) {
            TextField("Search apps", text: $appQuery)
                .textFieldStyle(.roundedBorder)
            if let apps {
                let found = InstalledApp.matches(apps, query: appQuery)
                ScrollView {
                    if found.isEmpty {
                        caption("No app found.")
                            .frame(maxWidth: .infinity)
                            .padding(.top, HyprSpacing.xl)
                    }
                    LazyVStack(spacing: 2) {
                        ForEach(found) { appRow($0) }
                    }
                }
            } else {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func appRow(_ app: InstalledApp) -> some View {
        let icon = WorkspaceIcon.app(app.bundleID)
        return Button { pick(icon) } label: {
            HStack(spacing: HyprSpacing.sm) {
                WorkspaceIconView(icon: icon, size: 18)
                    .frame(width: 24, height: 24)
                Text(app.name).font(.hyprBody).lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, HyprSpacing.sm)
            .padding(.vertical, 3)
            .background(highlight(picked == icon))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(picked == icon ? .isSelected : [])
    }

    // MARK: emoji

    private var emojiTab: some View {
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

    // MARK: picture

    private var pictureTab: some View {
        VStack(alignment: .leading, spacing: HyprSpacing.md) {
            Button("Choose a file…", action: choosePicture)
            if let pictureError {
                Text(pictureError)
                    .font(.hyprCaption)
                    .foregroundStyle(.red)
            }
            caption("PNG, SVG, ICNS, JPEG and other picture files. HyprMac keeps its own copy on this Mac; pictures don't sync over iCloud. A black or white drawing takes the color of the text beside it.")
            Divider()
            caption("Need an icon? Download one here, then choose the file.")
            ForEach(Self.iconSites, id: \.name) { site in
                VStack(alignment: .leading, spacing: 1) {
                    Link(site.name, destination: site.url).font(.hyprBody)
                    caption(site.detail)
                }
            }
        }
    }

    private func choosePicture() {
        let panel = NSOpenPanel()
        panel.title = "Choose a Picture"
        panel.allowedContentTypes = [.image, .icns]
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            pick(.image(try WorkspacePictures.add(url)))
            pictureError = nil
        } catch {
            pictureError = error.localizedDescription
        }
    }

    private func save(_ icon: WorkspaceIcon?) {
        config.workspaceIcons[String(workspace)] = icon?.saved
        dismiss()
    }
}
