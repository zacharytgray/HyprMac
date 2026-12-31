// Menu bar dropdown contents and workspace label.

import SwiftUI

/// `MenuBarExtra` dropdown contents: status header, per-monitor
/// workspace state, and standard actions (Settings, Retile, Check
/// for Updates, Quit). Restyled to match the settings window — same
/// surface treatment, mono accent typography, cyan active-state
/// indicator. The label rendered in the menu bar itself is
/// `WorkspaceIndicatorLabel` (below).
struct MenuBarView: View {
    let appDelegate: AppDelegate
    @ObservedObject var config = UserConfig.shared
    @ObservedObject private var menuBarState = MenuBarState.shared
    @ObservedObject private var updateState = UpdateState.shared
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss
    #if !HYPRMAC_DEBUG_VARIANT
    @ObservedObject var updates: UpdateController
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: HyprSpacing.md) {
            header
            workspacePanel
            actions
        }
        .padding(HyprSpacing.md)
        .frame(width: 320)
        .background(Color.hyprBackground)
        // hover focus pauses while this panel is open (OwnPanelTracker)
        .background(HostingWindowReader { OwnPanelTracker.shared.track($0) })
    }

    // MARK: header

    private var header: some View {
        HStack(spacing: HyprSpacing.sm) {
            VStack(alignment: .leading, spacing: 4) {
                HyprLockup(markSize: 18)
                Text(config.enabled ? "Tiling active" : "Tiling paused")
                    .font(.hyprMonoXs)
                    .foregroundStyle(config.enabled ? Color.overlayPrimary : Color.hyprTextTertiary)
            }
            Spacer(minLength: HyprSpacing.sm)
            Toggle("", isOn: $config.enabled)
                .toggleStyle(HyprToggleStyle())
                .labelsHidden()
        }
        .padding(.horizontal, HyprSpacing.xs)
    }

    // MARK: workspace panel

    @ViewBuilder
    private var workspacePanel: some View {
        if MenuBarPresentation.showsWorkspaceState(
            enabled: config.enabled,
            indicatorEnabled: true,
            hasData: menuBarState.hasData,
            monitors: menuBarState.monitors,
            scratchpadHasWindows: menuBarState.scratchpadHasWindows) {
            HyprPanel("Workspaces") {
                ForEach(menuBarState.monitors) { monitor in
                    monitorRow(monitor)
                }
                if menuBarState.scratchpadHasWindows {
                    Rectangle()
                        .fill(Color.hyprSeparator)
                        .frame(height: 0.5)
                    HStack(spacing: 4) {
                        Image(nsImage: MenuBarPresentation.scratchpadMarkImage(
                            visible: menuBarState.scratchpadVisible))
                            .renderingMode(.template)
                            .resizable()
                            .scaledToFit()
                            .frame(height: 12)
                            .accessibilityHidden(true)
                        Text("Scratchpad")
                            .font(.hyprMonoXs)
                            .accessibilityLabel(menuBarState.scratchpadVisible ? "Scratchpad, shown" : "Scratchpad")
                        Spacer()
                    }
                    .foregroundStyle(Color.overlaySecondary)
                    .padding(.horizontal, HyprSpacing.md)
                    .padding(.vertical, HyprSpacing.sm)
                }
            }
        }
    }

    private func monitorRow(_ monitor: MenuBarMonitorSnapshot) -> some View {
        VStack(alignment: .leading, spacing: HyprSpacing.sm) {
            HStack(spacing: HyprSpacing.sm) {
                Image(systemName: monitor.isPortrait ? "rectangle.portrait" : "display")
                    .font(.system(size: 11))
                Text(monitor.name).font(.hyprBody).lineLimit(1).truncationMode(.middle)
                Spacer()
            }.foregroundStyle(Color.hyprTextSecondary)
            LazyVGrid(
                columns: Array(repeating: GridItem(.fixed(25), spacing: 6), count: 5),
                alignment: .leading,
                spacing: 6
            ) {
                ForEach(monitor.workspaces) { workspace in
                    Button {
                        guard config.enabled else { return }
                        appDelegate.windowManager?.handleAction(.switchWorkspace(workspace.id))
                    } label: {
                        Text(UserConfig.workspaceDisplayName(workspace.id, names: config.workspaceNames,
                                                             fallback: "\(workspace.id)"))
                            .font(.hyprMonoSm).lineLimit(1).minimumScaleFactor(0.5)
                            .frame(width: 25, height: 23)
                            .background(RoundedRectangle(cornerRadius: 4).fill(workspace.isActive ? Color.overlayPrimary : (workspace.isOccupied ? Color.overlaySecondary.opacity(0.24) : Color.white.opacity(0.06))))
                            .foregroundStyle(workspace.isActive ? Color.hyprBackground : Color.hyprTextPrimary)
                    }.buttonStyle(.plain).disabled(!config.enabled).help("Switch to \(UserConfig.workspaceDisplayName(workspace.id, names: config.workspaceNames, fallback: "workspace \(workspace.id)"))")
                }
            }
        }
        .padding(.horizontal, HyprSpacing.md)
        .padding(.vertical, HyprSpacing.sm)
    }

    // MARK: actions

    /// For the rows that open something, which would otherwise come up with
    /// this panel still in front. `dismiss` and not a plain close of the
    /// window: macOS 27 would still count the panel as open, and the next
    /// click on the menu bar item would only end that.
    private func closeAnd(_ open: () -> Void) {
        dismiss()
        open()
    }

    private var actions: some View {
        VStack(spacing: 1) {
            MenuBarRow("Keybinds", icon: "keyboard") {
                closeAnd { appDelegate.windowManager?.handleAction(.showKeybinds) }
            } trailing: {
                if let binding = config.keybinds.first(where: { $0.action == .showKeybinds }) {
                    KeybadgeView(bind: binding, fontSize: 11)
                }
            }
            MenuBarRow("Workspace overview", icon: "rectangle.grid.3x2") {
                closeAnd { appDelegate.windowManager?.handleAction(.showWorkspaceOverview) }
            } trailing: {
                if let binding = config.keybinds.first(where: { $0.action == .showWorkspaceOverview }) {
                    KeybadgeView(bind: binding, fontSize: 11)
                }
            }
            MenuBarRow("Settings…", icon: "gearshape") {
                closeAnd {
                    openWindow(id: "settings")
                    NSApp.activate(ignoringOtherApps: true)
                }
            }
            MenuBarRow("Tutorial", icon: "sparkles") {
                closeAnd { appDelegate.showTutorial() }
            }
            MenuBarRow("Retile all spaces", icon: "rectangle.3.group") {
                NotificationCenter.default.post(name: .hyprMacRetileAll, object: nil)
            } trailing: {
                if let binding = config.keybinds.first(where: { $0.action == .retileAll }) {
                    KeybadgeView(bind: binding, fontSize: 11)
                }
            }
            #if !HYPRMAC_DEBUG_VARIANT
            if RuntimeVariant.updatesManagedExternally {
                MenuBarRow(MenuBarPresentation.managedUpdatesTitle(nixInstall: RuntimeVariant.updatesManagedByNix),
                           icon: "shippingbox", action: {}) {
                    versionLabel
                }
                .disabled(true)
            } else {
                let row = MenuBarPresentation.updateRow(for: updateState.notice, currentVersion: appVersion)
                MenuBarRow(row.title, icon: row.icon, accent: row.highlighted) {
                    closeAnd { updates.activate() }
                } trailing: {
                    HStack(spacing: 5) {
                        if !row.highlighted && UpdateChannel.isBeta(appVersion) { BetaBadge() }
                        Text(row.version)
                            .font(.hyprMonoXs)
                            .foregroundStyle(row.highlighted ? Color.hyprCyan : Color.hyprTextTertiary)
                    }
                    // a beta's version is long; the title wraps before it truncates
                    .fixedSize()
                }
                .disabled(!UpdatePresentation.canActivate(notice: updateState.notice,
                                                          canCheckForUpdates: updates.canCheckForUpdates))
            }
            #endif
            Rectangle()
                .fill(Color.hyprSeparator)
                .frame(height: 0.5)
                .padding(.vertical, HyprSpacing.xs)
            MenuBarRow("Quit HyprMac", icon: "power", destructive: true) {
                NSApp.terminate(nil)
            }
        }
    }

    private var versionLabel: some View {
        HStack(spacing: 5) {
            if UpdateChannel.isBeta(appVersion) { BetaBadge() }
            Text("v\(appVersion)")
                .font(.hyprMonoXs)
                .foregroundStyle(Color.hyprTextTertiary)
        }
        .fixedSize()
    }

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
    }
}

// MARK: - menu row

private struct MenuBarRow<Trailing: View>: View {
    let label: String
    let icon: String
    let destructive: Bool
    /// colored icon and heavier label, for the one row that wants attention
    let accent: Bool
    let action: () -> Void
    let trailing: () -> Trailing

    @State private var hovering = false

    init(_ label: String,
         icon: String,
         destructive: Bool = false,
         accent: Bool = false,
         action: @escaping () -> Void,
         @ViewBuilder trailing: @escaping () -> Trailing = { EmptyView() }) {
        self.label = label
        self.icon = icon
        self.destructive = destructive
        self.accent = accent
        self.action = action
        self.trailing = trailing
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: HyprSpacing.md) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(destructive ? Color.red.opacity(0.85)
                                     : (accent ? Color.hyprCyan : Color.hyprTextSecondary))
                    .frame(width: 16)
                Text(label)
                    .font(accent ? .hyprBody.weight(.semibold) : .hyprBody)
                    .foregroundStyle(destructive ? Color.red.opacity(0.95) : Color.hyprTextPrimary)
                    // two lines, then an ellipsis: app names can be long
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(1)
                Spacer()
                trailing()
            }
            .padding(.horizontal, HyprSpacing.md)
            .padding(.vertical, HyprSpacing.sm - 1)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: HyprRadius.md, style: .continuous)
                    .fill(hovering ? Color.hyprTextTertiary.opacity(0.10) : Color.clear)
            )
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(HyprMotion.snap, value: hovering)
    }
}

/// Opens the Settings window from AppKit code, such as a reopen of the app.
/// SwiftUI only hands out `openWindow` inside views, so the menu bar label
/// stores it when it first appears. The label is built even while the menu
/// bar item is hidden.
enum SettingsWindow {
    static var openWindow: OpenWindowAction?

    @discardableResult
    static func show() -> Bool {
        guard let openWindow else { return false }
        openWindow(id: "settings")
        NSApp.activate(ignoringOtherApps: true)
        return true
    }

    /// Opens Settings at `section`, scrolled to `anchor`.
    @discardableResult
    static func show(_ section: SettingsSection, at anchor: SettingsAnchor? = nil,
                     route: SettingsRoute = .shared) -> Bool {
        guard openWindow != nil else { return false }
        route.request = SettingsRoute.Request(section: section, anchor: anchor)
        return show()
    }
}

// Bridge for the menu bar label between WindowManager (which knows the
// workspace state but is not available at app init) and the SwiftUI
// MenuBarExtra label (which is built before WindowManager exists).
// WorkspaceStatusPresenter.updateMenuBarState writes to .shared after every poll;
// WorkspaceIndicatorLabel observes it.
class MenuBarState: ObservableObject {
    static let shared = MenuBarState()
    /// The Numbers strip in words, for VoiceOver ("Workspaces 1, 4, showing 4").
    @Published var numbersText = ""
    @Published var numberEntries: [MenuBarNumberEntry] = []
    /// A window fills a display showing now. The label swaps the numbers for one icon.
    @Published var isFullscreen = false
    @Published var monitors: [MenuBarMonitorSnapshot] = []
    /// The compact style's one badge: the focused workspace, else the one
    /// on the cursor's screen. nil with no screens.
    @Published var compactWorkspace: MenuBarCompactWorkspace?
    @Published var hasData = false
    /// Whether the main scratchpad holds windows (false = no scratchpad mark).
    @Published var scratchpadHasWindows = false
    /// Whether the scratchpad layer is currently summoned (filled mark).
    @Published var scratchpadVisible = false
}

struct MenuBarMonitorSnapshot: Equatable, Identifiable {
    let id: Int
    let name: String
    let currentWorkspace: Int
    let isPortrait: Bool
    let workspaces: [MenuBarWorkspaceBadge]

    init(id: Int, name: String, currentWorkspace: Int, isPortrait: Bool,
         workspaces: [MenuBarWorkspaceBadge] = []) {
        self.id = id
        self.name = name
        self.currentWorkspace = currentWorkspace
        self.isPortrait = isPortrait
        self.workspaces = workspaces
    }
}

/// One workspace in the Numbers strip.
struct MenuBarNumberEntry: Equatable, Identifiable {
    let id: Int
    let isActive: Bool
}

struct MenuBarWorkspaceBadge: Equatable, Identifiable {
    let id: Int
    let isActive: Bool
    let isOccupied: Bool
}

/// The workspace the Compact style shows, and what its badge marks.
struct MenuBarCompactWorkspace: Equatable {
    let id: Int
    let isMaximized: Bool
}

/// What the Compact style draws: a badge with the workspace's number, or
/// with its name when that is one Latin letter or digit; else the name as text,
/// beside the fullscreen icon while the workspace has a maximized window.
enum MenuBarCompactLabel: Equatable {
    case name(String, fullscreen: Bool)
    case symbol(String)
}

/// What the menu bar item shows. Per Mac, kept in UserDefaults.
enum MenuBarStyle: String, CaseIterable, Identifiable {
    case full
    case compact
    case hidden

    var id: Self { self }

    var displayName: String {
        switch self {
        case .full: return "Full"
        case .compact: return "Compact"
        case .hidden: return "Hidden"
        }
    }

    /// The stored style. Read only; `@AppStorage` does the writing.
    static var stored: MenuBarStyle {
        UserDefaults.standard.string(forKey: UserConfig.menuBarStyleKey).flatMap(MenuBarStyle.init) ?? .full
    }

    /// Style for a Mac that still has the two old settings.
    static func migrated(showIcon: Bool, showIndicator: Bool) -> MenuBarStyle {
        if !showIcon { return .hidden }
        return showIndicator ? .full : .compact
    }
}

enum MenuBarPresentation {
    static func workspaceBadgeRows(_ badges: [MenuBarWorkspaceBadge]) -> [[MenuBarWorkspaceBadge]] {
        stride(from: 0, to: badges.count, by: 5).map { start in
            Array(badges[start..<min(start + 5, badges.count)])
        }
    }

    /// The Numbers strip in words, for VoiceOver: "Workspaces 1, 4, showing 4".
    /// Empty when no workspace is in use. Empty workspaces are left out.
    static func workspaceNumbers(active: Set<Int>, occupied: Set<Int>) -> String {
        let inUse = active.union(occupied).filter { Constants.workspaceRange.contains($0) }.sorted()
        guard !inUse.isEmpty else { return "" }
        let shown = inUse.filter { active.contains($0) }.map(String.init)
        let noun = inUse.count == 1 ? "Workspace" : "Workspaces"
        let list = "\(noun) \(inUse.map(String.init).joined(separator: ", "))"
        guard !shown.isEmpty else { return list }
        return "\(list), showing \(shown.joined(separator: " and "))"
    }

    /// The Numbers image's VoiceOver label: the strip, then the scratchpad.
    static func numbersAccessibilityLabel(numbersText: String, scratchpadHasWindows: Bool,
                                          scratchpadVisible: Bool = false) -> String {
        guard scratchpadHasWindows else { return numbersText }
        let stash = "Windows in the scratchpad" + (scratchpadVisible ? ", shown" : "")
        return numbersText.isEmpty ? stash : "\(numbersText). \(stash)"
    }

    /// The Numbers strip as entries in order: the workspace, and whether
    /// it is shown now. Empty workspaces are left out.
    static func workspaceNumberEntries(active: Set<Int>, occupied: Set<Int>) -> [MenuBarNumberEntry] {
        active.union(occupied).filter { Constants.workspaceRange.contains($0) }.sorted().map {
            MenuBarNumberEntry(id: $0, isActive: active.contains($0))
        }
    }

    // the app's own mono face (`Font.hyprMonoSm` and the menu's badges)
    static let numbersFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .medium)
    static let numbersBadgeHeight: CGFloat = 15
    static let numbersGap: CGFloat = 4
    static let numbersBadgeRadius: CGFloat = 3.5
    // a shown badge is this much wider than its number; a plain number 2
    static let numbersBadgePadding: CGFloat = 8
    static let numbersPlainPadding: CGFloat = 2

    // the scratchpad mark is an S in a badge the same size and corner as
    // the shown workspace's. the outline is about as thick as the digits'
    // strokes. the wider gap after it keeps "S 2 4" from reading as one row
    static let scratchpadMarkLineWidth: CGFloat = 1.3
    static let numbersStripGap: CGFloat = 8
    // the fullscreen icon that stands in for the numbers, at a menu bar symbol's size
    static let fullscreenSymbolConfig = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)

    /// The Numbers strip drawn as one template image in SF Mono: a menu bar
    /// label draws text in the menu bar's own font and ignores a set one.
    /// A shown workspace is a filled rounded badge with its number cut out,
    /// like the shown workspace in the menu's grid. A label also keeps only
    /// one image, so the scratchpad mark comes first in it, and the
    /// fullscreen icon takes the numbers' place while a window fills a shown
    /// display. nil when there is nothing to draw.
    static func numbersImage(_ entries: [MenuBarNumberEntry],
                             scratchpadHasWindows: Bool = false,
                             scratchpadVisible: Bool = false,
                             fullscreen: Bool = false) -> NSImage? {
        let arrow = fullscreen
            ? NSImage(systemSymbolName: "arrow.up.left.and.arrow.down.right",
                      accessibilityDescription: nil)?.withSymbolConfiguration(fullscreenSymbolConfig)
            : nil
        let entries = arrow == nil ? entries : []
        let hasMark = scratchpadHasWindows
        guard !entries.isEmpty || arrow != nil || hasMark else { return nil }
        let strings = entries.map { numbersText("\($0.id)") }
        let widths = zip(entries, strings).map { entry, text in
            ceil(text.size().width) + (entry.isActive ? numbersBadgePadding : numbersPlainPadding)
        }
        let mark = numbersText("S")
        let markWidth = hasMark ? badgeWidth(mark) : 0
        let stripWidth = arrow.map { ceil($0.size.width) }
            ?? widths.reduce(0, +) + numbersGap * CGFloat(max(entries.count - 1, 0))
        let gap = markWidth > 0 && stripWidth > 0 ? numbersStripGap : 0
        let height = max(numbersBadgeHeight, ceil(arrow?.size.height ?? 0))
        let width = markWidth + gap + stripWidth
        let image = NSImage(size: NSSize(width: width, height: height), flipped: false) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            var x: CGFloat = 0
            if hasMark {
                let slot = NSRect(x: 0, y: (height - numbersBadgeHeight) / 2,
                                  width: markWidth, height: numbersBadgeHeight)
                drawBadge(mark, in: slot, style: scratchpadVisible ? .filled : .outlined, context: context)
                x = markWidth + gap
            }
            if let arrow {
                arrow.draw(in: NSRect(x: x, y: (height - arrow.size.height) / 2,
                                      width: arrow.size.width, height: arrow.size.height))
            }
            for (index, entry) in entries.enumerated() {
                let slot = NSRect(x: x, y: (height - numbersBadgeHeight) / 2,
                                  width: widths[index], height: numbersBadgeHeight)
                drawBadge(strings[index], in: slot, style: entry.isActive ? .filled : .plain, context: context)
                x += widths[index] + numbersGap
            }
            return true
        }
        image.isTemplate = true
        return image
    }

    /// The scratchpad mark alone, for the menu's Workspaces panel.
    static func scratchpadMarkImage(visible: Bool) -> NSImage {
        let mark = numbersText("S")
        let size = NSSize(width: badgeWidth(mark), height: numbersBadgeHeight)
        let image = NSImage(size: size, flipped: false) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            drawBadge(mark, in: rect, style: visible ? .filled : .outlined, context: context)
            return true
        }
        image.isTemplate = true
        return image
    }

    private static func numbersText(_ string: String) -> NSAttributedString {
        NSAttributedString(string: string, attributes: [.font: numbersFont, .foregroundColor: NSColor.black])
    }

    // a shown workspace's badge width, which the scratchpad mark shares
    static func badgeWidth(_ text: NSAttributedString) -> CGFloat {
        ceil(text.size().width) + numbersBadgePadding
    }

    private enum BadgeStyle { case plain, outlined, filled }

    // one slot of the strip. plain is the bare number; filled is the shown
    // workspace, its text cut out; outlined is the same badge as a ring.
    // every style centers the text the same way, so baselines line up
    private static func drawBadge(_ text: NSAttributedString, in slot: NSRect,
                                  style: BadgeStyle, context: CGContext) {
        let size = text.size()
        let origin = NSPoint(x: slot.midX - size.width / 2, y: slot.midY - size.height / 2)
        NSColor.black.set()
        switch style {
        case .plain:
            text.draw(at: origin)
        case .filled:
            NSBezierPath(roundedRect: slot, xRadius: numbersBadgeRadius, yRadius: numbersBadgeRadius).fill()
            context.saveGState()
            context.setBlendMode(.destinationOut)
            text.draw(at: origin)
            context.restoreGState()
        case .outlined:
            // inset by half the line so the outer edge matches the filled badge
            let inset = scratchpadMarkLineWidth / 2
            let radius = numbersBadgeRadius - inset
            let ring = NSBezierPath(roundedRect: slot.insetBy(dx: inset, dy: inset),
                                    xRadius: radius, yRadius: radius)
            ring.lineWidth = scratchpadMarkLineWidth
            ring.stroke()
            text.draw(at: origin)
        }
    }

    static func monitorSummary(_ monitors: [MenuBarMonitorSnapshot], names: [String: String]) -> String {
        monitors.map { "\($0.name): \(UserConfig.workspaceDisplayName($0.currentWorkspace, names: names))" }
            .joined(separator: "\n")
    }

    static func showsWorkspaceState(enabled: Bool, indicatorEnabled: Bool,
                                    hasData: Bool, monitors: [MenuBarMonitorSnapshot],
                                    scratchpadHasWindows: Bool) -> Bool {
        enabled && indicatorEnabled && hasData
            && (!monitors.isEmpty || scratchpadHasWindows)
    }

    /// The menu's update row: a plain check, or the pending update.
    struct UpdateRow: Equatable {
        let title: String
        let icon: String
        /// the version on the right: the pending one, else the running one
        let version: String
        let highlighted: Bool
    }

    static func updateRow(for notice: UpdateNotice?, currentVersion: String) -> UpdateRow {
        switch notice {
        case nil:
            return UpdateRow(title: "Check for updates…", icon: "arrow.down.circle",
                             version: "v\(currentVersion)", highlighted: false)
        case .available(let version):
            return UpdateRow(title: "Update available", icon: "arrow.down.circle.fill",
                             version: "v\(version)", highlighted: true)
        case .ready(let version):
            return UpdateRow(title: "Restart to update", icon: "arrow.clockwise.circle.fill",
                             version: "v\(version)", highlighted: true)
        }
    }

    /// The disabled menu row shown instead of the update row when
    /// something outside HyprMac updates it.
    static func managedUpdatesTitle(nixInstall: Bool) -> String {
        nixInstall ? "Updates are managed by Nix" : "Updates are managed by your package manager"
    }

    /// The line under that title in Settings → General → Updates.
    static func managedUpdatesHint(nixInstall: Bool) -> String {
        nixInstall
            ? "Update HyprMac through Nix."
            : "To turn the in-app updater back on, run this in Terminal, then quit and reopen HyprMac."
    }

    /// The command that clears the defaults key. nil for a Nix install,
    /// where the key doesn't decide anything.
    static func updaterBackOnCommand(nixInstall: Bool) -> String? {
        nixInstall ? nil : "defaults delete com.zachgray.HyprMac \(RuntimeVariant.updatesManagedExternallyKey)"
    }

    /// Tooltip for the menu bar item's update dot.
    static func updateHelp(for notice: UpdateNotice) -> String {
        switch notice {
        case .available(let version): return "HyprMac \(version) is available"
        case .ready(let version): return "HyprMac \(version) is ready to install"
        }
    }

    /// The symbol glyph for a one-character name: a Latin (ASCII) letter or
    /// a digit, lowercased as symbol names are (`w.square` draws a capital W).
    /// nil for any other name: SF Symbols has letter badges only for a–z.
    static func badgeGlyph(_ name: String) -> String? {
        guard name.count == 1, let char = name.first, char.isASCII,
              char.isLetter || char.isNumber else { return nil }
        return name.lowercased()
    }

    // no name keeps the number; a Latin letter or a digit takes its place in
    // the badge; any other name is text, in full. A blank name counts as
    // none, as everywhere else.
    static func compactLabel(_ workspace: MenuBarCompactWorkspace, names: [String: String]) -> MenuBarCompactLabel {
        let name = UserConfig.workspaceDisplayName(workspace.id, names: names, fallback: "")
        guard let glyph = name.isEmpty ? String(workspace.id) : badgeGlyph(name) else {
            return .name(name, fullscreen: workspace.isMaximized)
        }
        // filled when maximized
        return .symbol("\(glyph).square\(workspace.isMaximized ? ".fill" : "")")
    }

    // 17 pt medium is about the size of the icons next to it
    static let compactPointSize: CGFloat = 17
    // the square is 20x18 at that size; the box keeps the item's width and height
    static let compactCanvasSize = NSSize(width: 20, height: 20)

    // swiftui sizing is ignored in a menu bar label, so size the image itself
    static func compactImage(symbol: String) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: compactPointSize, weight: .medium)
        guard let glyph = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(config) else { return nil }
        let canvas = NSImage(size: compactCanvasSize, flipped: false) { rect in
            let origin = NSPoint(x: rect.midX - glyph.size.width / 2,
                                 y: rect.midY - glyph.size.height / 2)
            glyph.draw(in: NSRect(origin: origin, size: glyph.size))
            return true
        }
        canvas.isTemplate = true
        return canvas
    }
}

/// The fullscreen icon, then the text, for a Compact name; the HStack
/// around it spaces them.
struct MenuBarLabelText: View {
    let fullscreen: Bool
    let text: String

    var body: some View {
        if fullscreen {
            Image(systemName: "arrow.up.left.and.arrow.down.right")
        }
        if !text.isEmpty {
            Text(text)
                .font(.system(size: 12, weight: .regular))
        }
    }
}

// the label stays visible while tiling is paused
struct WorkspaceIndicatorLabel: View {
    @ObservedObject private var config = UserConfig.shared
    @ObservedObject private var state = MenuBarState.shared
    @AppStorage(UserConfig.menuBarStyleKey) private var style: MenuBarStyle = .full
    @Environment(\.openWindow) private var openWindow

    @ObservedObject private var updateState = UpdateState.shared

    var body: some View {
        HStack(spacing: 4) {
            content
            if let notice = updateState.notice {
                MenuBarUpdateDot()
                    .help(MenuBarPresentation.updateHelp(for: notice))
            }
        }
        .onAppear { SettingsWindow.openWindow = openWindow }
    }

    @ViewBuilder private var content: some View {
        if style == .compact, state.hasData, let workspace = state.compactWorkspace {
            Group {
                switch MenuBarPresentation.compactLabel(workspace, names: config.workspaceNames) {
                case .name(let name, let fullscreen):
                    HStack(spacing: 5) {
                        MenuBarLabelText(fullscreen: fullscreen, text: name)
                    }
                case .symbol(let symbol):
                    if let image = MenuBarPresentation.compactImage(symbol: symbol) {
                        Image(nsImage: image)
                    } else {
                        Image(systemName: symbol)
                    }
                }
            }
            .help(MenuBarPresentation.monitorSummary(state.monitors, names: config.workspaceNames))
        } else if style != .compact, state.hasData,
                  // a label keeps one image, so the scratchpad mark is drawn into the numbers
                  let image = MenuBarPresentation.numbersImage(
                    state.numberEntries,
                    scratchpadHasWindows: state.scratchpadHasWindows,
                    scratchpadVisible: state.scratchpadVisible,
                    fullscreen: state.isFullscreen) {
            Image(nsImage: image)
                .accessibilityLabel(MenuBarPresentation.numbersAccessibilityLabel(
                    numbersText: state.isFullscreen ? "Full screen" : state.numbersText,
                    scratchpadHasWindows: state.scratchpadHasWindows,
                    scratchpadVisible: state.scratchpadVisible))
                .help(MenuBarPresentation.monitorSummary(state.monitors, names: config.workspaceNames))
        } else {
            Image(systemName: "rectangle.split.2x2")
        }
    }
}

/// The "update pending" mark for the menu bar item: one bullet after the
/// label. A menu bar label is drawn as one image and one line of text in
/// the menu bar's own font, so a second image is dropped and a font size is
/// ignored; the mark has to be a small glyph. A compact fixed-width item
/// can append the same glyph, or draw its own dot when
/// `UpdateState.shared.notice` is set.
struct MenuBarUpdateDot: View {
    static let glyph = "•"

    var body: some View {
        Text(Self.glyph)
            .accessibilityLabel("Update available")
    }
}
