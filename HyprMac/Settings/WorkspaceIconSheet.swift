// Sheet for a workspace's icon, opened from its row in the Workspaces tab:
// one search over symbols, apps and emoji, or a picture file. A sheet and not a popover,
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
    // sites with free icons to download. HyprMac itself never contacts them
    static let iconSites: [(name: String, detail: String, url: URL)] = [
        ("Iconify", "symbols and logos from many free icon sets", URL(string: "https://icon-sets.iconify.design/")!),
        ("Dashboard Icons", "color logos of apps and services", URL(string: "https://dashboardicons.com/")!),
    ]

    let workspace: Int
    @ObservedObject private var config = UserConfig.shared
    @Environment(\.dismiss) private var dismiss

    @State private var search: WorkspaceIconSearch
    @State private var picked: WorkspaceIcon?
    /// nil while the list is being read
    @State private var apps: [InstalledApp]?
    @State private var pictureError: String?
    @FocusState private var searchFocused: Bool

    init(workspace: Int, search: WorkspaceIconSearch = WorkspaceIconSearch(), apps: [InstalledApp]? = nil) {
        self.workspace = workspace
        _search = State(initialValue: search)
        _picked = State(initialValue: UserConfig.shared.workspaceIcons[String(workspace)]
            .flatMap(WorkspaceIcon.init(saved:)))
        _apps = State(initialValue: apps)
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

            VStack(alignment: .leading, spacing: HyprSpacing.sm) {
                searchField
                filterRow
                results.frame(height: 260)
            }

            Divider()
            pictureRow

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
        picked = icon
        pictureError = nil
    }

    private func highlight(_ isPicked: Bool) -> some View {
        RoundedRectangle(cornerRadius: HyprRadius.md, style: .continuous)
            .fill(isPicked ? Color.accentColor.opacity(0.3) : .clear)
    }

    // MARK: search

    private var searchField: some View {
        HStack(spacing: HyprSpacing.sm) {
            TextField("Search icons, or paste an emoji", text: $search.query)
                .textFieldStyle(.roundedBorder)
                .focused($searchFocused)
                .onChange(of: search.query) { text in
                    // a pasted emoji is the choice, not something to search for
                    guard let emoji = WorkspaceIcon.lastEmoji(in: text) else { return }
                    pick(.emoji(emoji))
                    search.query = ""
                }
            Button {
                searchFocused = true
                // the viewer types into the focused field, focused a turn from now
                DispatchQueue.main.async { NSApp.orderFrontCharacterPalette(nil) }
            } label: {
                Image(systemName: "face.smiling")
            }
            .help("Open the macOS emoji viewer, which also has flags and skin tones")
            .accessibilityLabel("Open the macOS emoji viewer")
        }
    }

    private var filterRow: some View {
        HStack(spacing: 6) {
            filterButton("All", isOn: search.filter.isEmpty) { search.searchEverything() }
            ForEach(WorkspaceIconSearch.Kind.allCases, id: \.self) { kind in
                filterButton(kind.rawValue, isOn: search.filter.contains(kind)) { search.toggle(kind) }
            }
        }
    }

    private func filterButton(_ title: String, isOn: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.hyprCaption)
                .foregroundStyle(isOn ? Color.white : Color.hyprTextSecondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Capsule().fill(isOn ? Color.accentColor : Color.primary.opacity(0.08)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    private var results: some View {
        let symbols = search.symbols
        let emoji = search.emoji
        let found = search.apps(in: apps ?? [])
        let readingApps = apps == nil && search.includes(.apps)
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 4) {
                if !symbols.isEmpty {
                    header("Symbols")
                    grid(symbols, id: \.self) { symbol in
                        cell(.symbol(symbol), name: symbol) { Image(systemName: symbol).font(.system(size: 16)) }
                    }
                }
                if readingApps || !found.isEmpty {
                    header("Apps")
                    if readingApps {
                        ProgressView().controlSize(.small).frame(maxWidth: .infinity)
                    }
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 2), spacing: 2) {
                        ForEach(found) { appRow($0) }
                    }
                }
                if !emoji.isEmpty {
                    header("Emoji")
                    grid(emoji, id: \.id) { item in
                        cell(.emoji(item.emoji), name: item.name) { Text(item.emoji).font(.system(size: 19)) }
                    }
                }
                if symbols.isEmpty, emoji.isEmpty, found.isEmpty, !readingApps {
                    VStack(spacing: HyprSpacing.sm) {
                        caption("Nothing found.")
                        if !search.filter.isEmpty {
                            Button("Search everything") { search.searchEverything() }
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, HyprSpacing.xl)
                }
            }
        }
    }

    private func header(_ title: String) -> some View {
        caption(title)
            .padding(.top, 4)
            .accessibilityAddTraits(.isHeader)
    }

    private func grid<Item, ID: Hashable, Cell: View>(_ items: [Item], id: KeyPath<Item, ID>,
                                                      @ViewBuilder cell: @escaping (Item) -> Cell) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 9), spacing: 4) {
            ForEach(items, id: id) { cell($0) }
        }
    }

    private func cell<Label: View>(_ icon: WorkspaceIcon, name: String, @ViewBuilder label: () -> Label) -> some View {
        Button { pick(icon) } label: {
            label()
                .frame(maxWidth: .infinity, minHeight: 34)
                .background(highlight(picked == icon))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(name)
        .accessibilityLabel(name)
        .accessibilityAddTraits(picked == icon ? .isSelected : [])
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

    // MARK: picture

    private var pictureRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: HyprSpacing.md) {
                Button("Choose a file…", action: choosePicture)
                    .help("PNG, SVG, ICNS, JPEG and other picture files. A black or white drawing takes the color of the text beside it.")
                Spacer(minLength: 0)
                caption("Download icons:")
                ForEach(Self.iconSites, id: \.name) { site in
                    Link(site.name, destination: site.url).font(.hyprCaption).help(site.detail)
                }
            }
            if let pictureError {
                Text(pictureError)
                    .font(.hyprCaption)
                    .foregroundStyle(.red)
            } else {
                caption("HyprMac keeps a copy on this Mac. It doesn't sync over iCloud.")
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
        } catch {
            pictureError = error.localizedDescription
        }
    }

    private func save(_ icon: WorkspaceIcon?) {
        config.workspaceIcons[String(workspace)] = icon?.saved
        dismiss()
    }
}
