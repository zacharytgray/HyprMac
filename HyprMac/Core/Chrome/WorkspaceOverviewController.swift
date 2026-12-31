import Cocoa
import SwiftUI

struct WorkspaceWindowSnapshot: Identifiable, Equatable {
    let id: CGWindowID
    let title: String
    let appName: String
    let bundleID: String?
    let normalizedFrame: CGRect

    init(id: CGWindowID, title: String, bundleID: String?, appName: String? = nil,
         normalizedFrame: CGRect) {
        self.id = id
        self.title = title
        self.appName = appName ?? title
        self.bundleID = bundleID
        self.normalizedFrame = normalizedFrame
    }
}

struct WorkspaceSnapshot: Identifiable, Equatable {
    let id: Int
    let monitorID: Int
    let monitorName: String
    let isActive: Bool
    let windows: [WorkspaceWindowSnapshot]
}

/// A custom scratchpad's windows in the overview footer, under its name.
struct ScratchpadOverviewGroup: Identifiable, Equatable {
    let id: Int
    let name: String
    let windows: [WorkspaceWindowSnapshot]
}

/// What the overview shows: the workspace cards, main's footer group and
/// one footer group per custom scratchpad with windows.
struct WorkspaceOverviewContent: Equatable {
    var workspaces: [WorkspaceSnapshot]
    var scratchpad: [WorkspaceWindowSnapshot] = []
    var customScratchpads: [ScratchpadOverviewGroup] = []
}

enum WorkspaceOverviewPresentation {
    static let columnCount = 5

    /// Fresh windows always render. Known or cached unhidden windows survive
    /// a transient AX omission until discovery classifies them. Hidden windows
    /// render only while their tile is deliberately reserved (minimized,
    /// app-hidden, another Space, or an unresolved AX outage). A hidden id
    /// with no reservation has been verified closed and must not linger in UI.
    static func displayedWindowIDs(assigned: Set<CGWindowID>,
                                   current: Set<CGWindowID>,
                                   knownOrCached: Set<CGWindowID>,
                                   hidden: Set<CGWindowID>,
                                   reservedHidden: Set<CGWindowID>) -> [CGWindowID] {
        let awaitingDiscovery = knownOrCached.subtracting(hidden)
        return assigned.intersection(current.union(reservedHidden).union(awaitingDiscovery)).sorted()
    }

    static func windowMatches(_ window: WorkspaceWindowSnapshot, query: String) -> Bool {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return needle.isEmpty
            || window.title.localizedCaseInsensitiveContains(needle)
            || window.appName.localizedCaseInsensitiveContains(needle)
            || (window.bundleID?.localizedCaseInsensitiveContains(needle) ?? false)
    }

    static func visibleWorkspaces(_ snapshots: [WorkspaceSnapshot], query: String,
                                  names: [String: String]) -> [WorkspaceSnapshot] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return snapshots }
        return snapshots.filter { workspace in
            String(workspace.id).contains(needle)
                || (cardName(workspace.id, names: names)?.localizedCaseInsensitiveContains(needle) ?? false)
                || workspace.monitorName.localizedCaseInsensitiveContains(needle)
                || workspace.windows.contains { windowMatches($0, query: needle) }
        }
    }

    static func normalized(_ frame: CGRect?, in screen: CGRect) -> CGRect {
        guard let frame, screen.width > 0, screen.height > 0 else {
            return CGRect(x: 0.08, y: 0.08, width: 0.84, height: 0.84)
        }
        let minX = max(0, min(1, (frame.minX - screen.minX) / screen.width))
        let minY = max(0, min(1, (frame.minY - screen.minY) / screen.height))
        let maxX = max(minX, min(1, (frame.maxX - screen.minX) / screen.width))
        let maxY = max(minY, min(1, (frame.maxY - screen.minY) / screen.height))
        return CGRect(x: minX, y: minY,
                      width: max(0, maxX - minX),
                      height: max(0, maxY - minY))
    }

    static func workspaceShortcut(characters: String?, modifiers: NSEvent.ModifierFlags) -> Int? {
        let blocked: NSEvent.ModifierFlags = [.command, .control, .option, .shift]
        guard modifiers.intersection(blocked).isEmpty,
              let characters, characters.count == 1,
              let digit = Int(characters) else { return nil }
        if digit == 0 { return Constants.workspaceCount }
        return Constants.workspaceRange.contains(digit) ? digit : nil
    }

    /// Custom scratchpad groups cut to the windows that match `query`; a
    /// group with none left is dropped. A match on the group's name keeps
    /// all of its windows.
    static func filteredScratchpadGroups(_ groups: [ScratchpadOverviewGroup],
                                         query: String) -> [ScratchpadOverviewGroup] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        return groups.compactMap { group in
            let nameMatches = !trimmed.isEmpty && group.name.localizedCaseInsensitiveContains(trimmed)
            let windows = nameMatches ? group.windows : group.windows.filter { windowMatches($0, query: query) }
            return windows.isEmpty ? nil : ScratchpadOverviewGroup(id: group.id, name: group.name, windows: windows)
        }
    }

    static func overviewHeight(snapshots: [WorkspaceSnapshot], scratchpadCount: Int,
                               customScratchpadGroups: Int = 0, maximum: CGFloat) -> CGFloat {
        let cardsPerRow = columnCount
        let rowHeights = stride(from: 0, to: snapshots.count, by: cardsPerRow).map { start in
            snapshots[start..<min(start + cardsPerRow, snapshots.count)]
                .map { CGFloat(170 + $0.windows.count * 19) }.max() ?? 170
        }
        let grid = rowHeights.reduce(0, +) + CGFloat(max(0, rowHeights.count - 1) * 12)
        let headerAndInsets: CGFloat = 55 + 16 + 44 + 48
        // the footer card, then one more label and row per further group
        let groups = (scratchpadCount > 0 ? 1 : 0) + customScratchpadGroups
        let scratchpad: CGFloat = groups > 0 ? CGFloat(62 + (groups - 1) * 44) : 0
        return min(maximum, max(320, grid + headerAndInsets + scratchpad))
    }

    /// The custom name an overview card shows after its number, or nil.
    static func cardName(_ workspace: Int, names: [String: String]) -> String? {
        let name = UserConfig.workspaceDisplayName(workspace, names: names, fallback: "")
        return name.isEmpty ? nil : name
    }

    /// Everything the workspace-switch HUD says. Caption and number (or the
    /// custom name) only — the monitor name belongs to the overview, not to
    /// the switch flash.
    static func overlaysInCapturesHUDText(shown: Bool) -> (caption: String, title: String) {
        ("SCREENSHOTS AND RECORDINGS", shown ? "Overlays shown" : "Overlays hidden")
    }

    static func fullscreenHUDText(isOn: Bool) -> (caption: String, number: String) {
        ("FULLSCREEN", isOn ? "On" : "Off")
    }

    /// Hypr+L: "WORKSPACE 3" (or its name) over "Floating" or "Tiled".
    static func workspaceFloatingHUDText(workspace: Int, names: [String: String],
                                         floating: Bool) -> (caption: String, number: String) {
        (UserConfig.workspaceDisplayName(workspace, names: names).uppercased(), floating ? "Floating" : "Tiled")
    }

    static func switchHUDText(workspace: Int, names: [String: String]) -> (caption: String, number: String) {
        ("WORKSPACE", UserConfig.workspaceDisplayName(workspace, names: names, fallback: "\(workspace)"))
    }
}

/// What the open overview shows. Discovery pushes fresh snapshots in while
/// it is open; the view keeps its search text and focus across updates.
final class WorkspaceOverviewModel: ObservableObject {
    @Published private(set) var snapshots: [WorkspaceSnapshot]
    @Published private(set) var scratchpad: [WorkspaceWindowSnapshot]
    @Published private(set) var customScratchpads: [ScratchpadOverviewGroup]
    /// the trackpad swipe's pick, outlined; nil when no swipe drives it
    @Published var selected: Int?

    init(snapshots: [WorkspaceSnapshot], scratchpad: [WorkspaceWindowSnapshot] = [],
         customScratchpads: [ScratchpadOverviewGroup] = []) {
        self.snapshots = snapshots
        self.scratchpad = scratchpad
        self.customScratchpads = customScratchpads
    }

    // equal snapshots don't publish, so a quiet poll doesn't redraw the grid
    func update(snapshots: [WorkspaceSnapshot], scratchpad: [WorkspaceWindowSnapshot],
                customScratchpads: [ScratchpadOverviewGroup] = []) {
        if snapshots != self.snapshots { self.snapshots = snapshots }
        if scratchpad != self.scratchpad { self.scratchpad = scratchpad }
        if customScratchpads != self.customScratchpads { self.customScratchpads = customScratchpads }
    }
}

struct WorkspaceHUDGeneration {
    private(set) var value = 0
    mutating func next() -> Int { value += 1; return value }
    func shouldHide(_ candidate: Int) -> Bool { candidate == value }
}

final class WorkspaceOverviewController {
    var onSelectWorkspace: (Int) -> Void = { _ in }
    var onSelectWindow: (Int, CGWindowID) -> Void = { _, _ in }
    /// Where the overview opens. Wired to the cursor's screen.
    var screenUnderCursor: () -> NSScreen? = { NSScreen.main }

    /// A trackpad swipe driving the open overview. `ring` is the cards in
    /// the order they show; `displayID` is the display it opened on.
    private struct SwipeSession {
        let ring: [Int]
        let current: Int
        let displayID: CGDirectDisplayID
    }

    private var overviewPanel: NSPanel?
    private var overviewModel: WorkspaceOverviewModel?
    private var hudPanel: NSPanel?
    private var keyMonitor: Any?
    private var hudGeneration = WorkspaceHUDGeneration()
    private var swipe: SwipeSession?

    func toggle(snapshots: [WorkspaceSnapshot], scratchpad: [WorkspaceWindowSnapshot] = [],
                customScratchpads: [ScratchpadOverviewGroup] = []) {
        if overviewPanel != nil { close(); return }
        showOverview(.init(workspaces: snapshots, scratchpad: scratchpad, customScratchpads: customScratchpads))
    }

    var isOpen: Bool { overviewPanel != nil }

    /// Push fresh snapshots into the open overview. `snapshots` is only
    /// called while it is open, so a closed overview costs no AX walk.
    /// The panel keeps its frame; the grid scrolls.
    func refreshIfOpen(_ snapshots: () -> WorkspaceOverviewContent) {
        guard isOpen, let overviewModel else { return }
        let fresh = snapshots()
        overviewModel.update(snapshots: fresh.workspaces, scratchpad: fresh.scratchpad,
                             customScratchpads: fresh.customScratchpads)
    }

    /// A trackpad swipe opens the overview on `screen` with `current`
    /// selected. An overview already open (Hypr+O) gives way to this one.
    /// False when it didn't open.
    func beginSwipe(_ content: WorkspaceOverviewContent, on screen: NSScreen, current: Int) -> Bool {
        if isOpen { close() }
        showOverview(content, on: screen)
        guard let overviewModel else { return false }
        overviewModel.selected = current
        swipe = SwipeSession(ring: content.workspaces.map(\.id), current: current,
                             displayID: Self.displayID(screen))
        return true
    }

    /// The selection, `steps` along the cards from the current workspace,
    /// wrapping.
    func moveSwipe(steps: Int) {
        guard let swipe, let overviewModel else { return }
        overviewModel.selected = SwipeRing.target(ring: swipe.ring, current: swipe.current, steps: steps)
    }

    /// The fingers lifted: closes the overview and returns the workspace to
    /// open. nil when the pick is the current workspace, the swipe was
    /// cancelled (Esc closes the overview), or its display went away.
    func endSwipe(steps: Int) -> Int? {
        guard let session = swipe else { return nil }
        let target = SwipeRing.target(ring: session.ring, current: session.current, steps: steps)
        let displayGone = !NSScreen.screens.contains {
            Self.displayID($0) == session.displayID
        }
        close()
        if displayGone {
            hyprLog(.debug, .lifecycle, "swipe overview lift dropped: its display is gone")
            return nil
        }
        return target == session.current ? nil : target
    }

    private static func displayID(_ screen: NSScreen) -> CGDirectDisplayID {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }

    /// Closes the overview only when a swipe drives it.
    func cancelSwipe() {
        guard swipe != nil else { return }
        close()
    }

    func close() {
        swipe = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        guard let panel = overviewPanel else { return }
        overviewPanel = nil
        overviewModel = nil
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            panel.close()
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.10
            panel.animator().alphaValue = 0
        } completionHandler: { panel.close() }
    }

    func showSwitchHUD(workspace: Int, screen: NSScreen) {
        let text = WorkspaceOverviewPresentation.switchHUDText(workspace: workspace,
                                                               names: UserConfig.shared.workspaceNames)
        presentHUD(OverviewHostingView(rootView: WorkspaceSwitchHUD(text: text)), on: screen, for: 0.9)
    }

    /// The switch HUD, saying a window started or stopped filling the display.
    func showFullscreenHUD(isOn: Bool, screen: NSScreen) {
        let text = WorkspaceOverviewPresentation.fullscreenHUDText(isOn: isOn)
        presentHUD(OverviewHostingView(rootView: WorkspaceSwitchHUD(text: text)), on: screen, for: 0.9)
    }

    /// The switch HUD, saying a workspace floats every window or tiles again.
    func showWorkspaceFloatingHUD(workspace: Int, floating: Bool, screen: NSScreen) {
        let text = WorkspaceOverviewPresentation.workspaceFloatingHUDText(
            workspace: workspace, names: UserConfig.shared.workspaceNames, floating: floating)
        presentHUD(OverviewHostingView(rootView: WorkspaceSwitchHUD(text: text)), on: screen, for: 0.9)
    }

    /// Whether HyprMac's overlays now show in screen captures.
    func showOverlaysInCapturesHUD(shown: Bool, screen: NSScreen) {
        let text = WorkspaceOverviewPresentation.overlaysInCapturesHUDText(shown: shown)
        showStatusHUD(caption: text.caption, title: text.title, detail: nil, failed: false, screen: screen)
    }

    /// The switch HUD's look for a short status, e.g. a layout save.
    func showStatusHUD(caption: String, title: String, detail: String?, failed: Bool, screen: NSScreen) {
        let view = StatusHUD(caption: caption, title: title, detail: detail, failed: failed)
        // a sentence takes longer to read than a number
        presentHUD(OverviewHostingView(rootView: view), on: screen, for: detail == nil ? 1.1 : 1.8)
    }

    private func presentHUD(_ hosting: NSView, on screen: NSScreen, for seconds: TimeInterval) {
        let generation = hudGeneration.next()
        hudPanel?.close()
        let size = hosting.fittingSize
        let frame = NSRect(x: screen.visibleFrame.midX - size.width / 2,
                           y: screen.visibleFrame.minY + 12,
                           width: size.width, height: size.height)
        let panel = makePanel(frame: frame, canKey: false)
        hosting.frame = NSRect(origin: .zero, size: size)
        panel.contentView = hosting
        // the caller is about to block the main thread in AX work, so the
        // panel has to be on screen before this returns. no fade-in: an
        // animation needs run-loop turns we are not going to get. draw the
        // layout, then push the frame to the window server by hand.
        hosting.layoutSubtreeIfNeeded()
        panel.alphaValue = 1
        panel.orderFrontRegardless()
        hudPanel = panel
        panel.displayIfNeeded()
        CATransaction.flush()

        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self, weak panel] in
            guard let self, self.hudGeneration.shouldHide(generation) else { return }
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                panel?.close()
            } else {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.14
                    panel?.animator().alphaValue = 0
                } completionHandler: { panel?.close() }
            }
            if self.hudPanel === panel { self.hudPanel = nil }
        }
    }

    private func showOverview(_ content: WorkspaceOverviewContent, on chosen: NSScreen? = nil) {
        guard let screen = chosen ?? screenUnderCursor() else { return }
        let snapshots = content.workspaces
        let maxWidth = min(1400, screen.visibleFrame.width - 48)
        let maxHeight = screen.visibleFrame.height - 48
        let model = WorkspaceOverviewModel(snapshots: snapshots, scratchpad: content.scratchpad,
                                           customScratchpads: content.customScratchpads)
        let view = WorkspaceOverviewView(
            model: model,
            selectWorkspace: { [weak self] workspace in
                self?.close(); self?.onSelectWorkspace(workspace)
            },
            selectWindow: { [weak self] workspace, window in
                self?.close(); self?.onSelectWindow(workspace, window)
            })
        let hosting = OverviewHostingView(rootView: view)
        let contentHeight = WorkspaceOverviewPresentation.overviewHeight(
            snapshots: snapshots, scratchpadCount: content.scratchpad.count,
            customScratchpadGroups: content.customScratchpads.filter { !$0.windows.isEmpty }.count,
            maximum: maxHeight)
        let frame = NSRect(x: screen.visibleFrame.midX - maxWidth / 2,
                           y: screen.visibleFrame.midY - contentHeight / 2,
                           width: maxWidth, height: contentHeight)
        let panel = makePanel(frame: frame, canKey: true)
        hosting.frame = NSRect(origin: .zero, size: frame.size)
        hosting.autoresizingMask = [.width, .height]
        panel.contentView = hosting
        let animate = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        panel.alphaValue = animate ? 0 : 1
        panel.makeKeyAndOrderFront(nil)
        overviewPanel = panel
        overviewModel = model
        if animate {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.12
                panel.animator().alphaValue = 1
            }
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 { self?.close(); return nil }
            if UserConfig.shared.enabled,
               let workspace = WorkspaceOverviewPresentation.workspaceShortcut(
                characters: event.charactersIgnoringModifiers,
                modifiers: event.modifierFlags) {
                self?.close()
                self?.onSelectWorkspace(workspace)
                return nil
            }
            return event
        }
    }

    private func makePanel(frame: NSRect, canKey: Bool) -> NSPanel {
        let panel = OverviewPanel(contentRect: frame,
                                  styleMask: [.borderless, .nonactivatingPanel],
                                  backing: .buffered, defer: false)
        panel.acceptsKeyboard = canKey
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isFloatingPanel = true
        panel.level = Constants.interfaceWindowLevel
        panel.hidesOnDeactivate = false
        return panel
    }
}

#if DEBUG
// the real views in the real panels with sample data, for --preview-overlays
extension WorkspaceOverviewController {
    func previewHUDPanels() -> [NSPanel] {
        let names = ["4": "Research"]
        let views: [NSView] = [
            OverviewHostingView(rootView: WorkspaceSwitchHUD(
                text: WorkspaceOverviewPresentation.switchHUDText(workspace: 3, names: names))),
            OverviewHostingView(rootView: WorkspaceSwitchHUD(
                text: WorkspaceOverviewPresentation.switchHUDText(workspace: 4, names: names))),
            OverviewHostingView(rootView: WorkspaceSwitchHUD(
                text: WorkspaceOverviewPresentation.fullscreenHUDText(isOn: true))),
            OverviewHostingView(rootView: StatusHUD(caption: "LAYOUT", title: "Saved", detail: "7 windows",
                                                    failed: false)),
            OverviewHostingView(rootView: StatusHUD(caption: "LAYOUT", title: "Couldn't save",
                                                    detail: "The snapshot file couldn't be written",
                                                    failed: true)),
        ]
        return views.map { hosting in
            let size = hosting.fittingSize
            let panel = makePanel(frame: NSRect(origin: .zero, size: size), canKey: false)
            hosting.frame = NSRect(origin: .zero, size: size)
            panel.contentView = hosting
            return panel
        }
    }

    func previewOverviewPanel(size: CGSize) -> NSPanel {
        func window(_ id: CGWindowID, _ app: String, _ bundleID: String, _ frame: CGRect) -> WorkspaceWindowSnapshot {
            WorkspaceWindowSnapshot(id: id, title: app, bundleID: bundleID, appName: app,
                                    normalizedFrame: frame)
        }
        let left = CGRect(x: 0, y: 0, width: 0.5, height: 1)
        let right = CGRect(x: 0.5, y: 0, width: 0.5, height: 1)
        let windows: [Int: [WorkspaceWindowSnapshot]] = [
            1: [window(11, "Safari", "com.apple.Safari", left), window(12, "Notes", "com.apple.Notes", right)],
            2: [window(21, "Terminal", "com.apple.Terminal", CGRect(x: 0, y: 0, width: 1, height: 1)),
                window(22, "Finder", "com.apple.finder", CGRect(x: 0.55, y: 0.15, width: 0.35, height: 0.5))],
            3: [window(31, "Mail", "com.apple.mail", left), window(32, "Calendar", "com.apple.iCal", right)],
        ]
        let snapshots = Constants.workspaceRange.map { id in
            WorkspaceSnapshot(id: id, monitorID: 1, monitorName: "Built-in Display", isActive: id == 2,
                              windows: windows[id] ?? [])
        }
        let model = WorkspaceOverviewModel(
            snapshots: snapshots,
            scratchpad: [window(91, "Music", "com.apple.Music", CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8))])
        let hosting = OverviewHostingView(rootView: WorkspaceOverviewView(
            model: model, selectWorkspace: { _ in }, selectWindow: { _, _ in }))
        let panel = makePanel(frame: NSRect(origin: .zero, size: size), canKey: false)
        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.autoresizingMask = [.width, .height]
        panel.contentView = hosting
        return panel
    }
}
#endif

private final class OverviewPanel: NSPanel {
    var acceptsKeyboard = false
    override var canBecomeKey: Bool { acceptsKeyboard }
    override var canBecomeMain: Bool { false }
}

private final class OverviewHostingView<Content: View>: OverlayHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }
}

private struct StatusHUD: View {
    let caption: String
    let title: String
    let detail: String?
    let failed: Bool
    var body: some View {
        VStack(spacing: 5) {
            Text(caption).font(.system(size: 10, weight: .semibold, design: .monospaced))
                .tracking(2).foregroundStyle(failed ? AnyShapeStyle(Color.red) : AnyShapeStyle(.secondary))
            Text(title).font(.system(size: 26, weight: .bold, design: .rounded))
                .foregroundStyle(.primary)
            if let detail {
                Text(detail).font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 26).padding(.vertical, 15)
        .overlayCard(cornerRadius: 15, glassTint: OverlayGlassTint.hud)
        .padding(64)
    }
}

private struct WorkspaceSwitchHUD: View {
    let text: (caption: String, number: String)
    var body: some View {
        VStack(spacing: 5) {
            Text(text.caption).font(.system(size: 10, weight: .semibold, design: .monospaced))
                .tracking(2).foregroundStyle(.secondary)
            // a custom name has no length limit; keep the panel on screen
            Text(text.number).font(.system(size: 40, weight: .bold, design: .rounded))
                .lineLimit(1).frame(maxWidth: 480)
                .foregroundStyle(.primary)
        }
        .padding(.horizontal, 26).padding(.vertical, 15)
        .overlayCard(cornerRadius: 15, glassTint: OverlayGlassTint.hud)
        .padding(64)
    }
}

struct WorkspaceOverviewView: View {
    @ObservedObject private var config = UserConfig.shared
    @Environment(\.colorScheme) private var colorScheme
    private var palette: OverlayPalette { OverlayPalette(scheme: colorScheme) }
    @ObservedObject var model: WorkspaceOverviewModel
    let selectWorkspace: (Int) -> Void
    let selectWindow: (Int, CGWindowID) -> Void
    var onCardFramesChange: (([Int: CGRect]) -> Void)? = nil
    @State private var query = ""
    @FocusState private var searchFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ViewThatFits(in: .horizontal) {
                HStack {
                    title
                    Spacer()
                    search
                }
                VStack(alignment: .leading, spacing: 10) {
                    title
                    search.frame(maxWidth: .infinity)
                }
            }
            ScrollViewReader { scroller in
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 0), spacing: 12, alignment: .top), count: WorkspaceOverviewPresentation.columnCount), spacing: 12) {
                        ForEach(WorkspaceOverviewPresentation.visibleWorkspaces(model.snapshots, query: query,
                                                                                      names: config.workspaceNames)) { workspace in
                            WorkspaceCard(workspace: workspace,
                                          isSelected: model.selected == workspace.id,
                                          selectWorkspace: selectWorkspace,
                                          selectWindow: selectWindow)
                                .frame(maxWidth: .infinity)
                                .id(workspace.id)
                                .background(GeometryReader { proxy in
                                    Color.clear.preference(
                                        key: WorkspaceOverviewCardFramesKey.self,
                                        value: [workspace.id: proxy.frame(in: .named("workspaceOverview"))])
                                })
                        }
                    }
                }
                // a tall grid on a short display: keep the swipe's pick in view
                .onChange(of: model.selected) { selected in
                    if let selected { scroller.scrollTo(selected) }
                }
            }
            .disabled(!config.enabled)
            if !filteredScratchpad.isEmpty || !filteredCustomScratchpads.isEmpty { scratchpadFooter }
        }
        .padding(22)
        .overlayCard(cornerRadius: 18, glassTint: OverlayGlassTint.card)
        .padding(24)
        .coordinateSpace(name: "workspaceOverview")
        .onPreferenceChange(WorkspaceOverviewCardFramesKey.self) { frames in
            onCardFramesChange?(frames)
        }
        .onAppear { DispatchQueue.main.async { searchFocused = true } }
    }

    private var title: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("WORKSPACE OVERVIEW").font(.system(size: 17, weight: .semibold, design: .monospaced))
            Text(!config.enabled ? "Tiling paused · Resume tiling to switch workspaces"
                 : model.selected != nil ? "Lift your fingers to switch · Esc to cancel"
                 : "Keys 1–9, 0 to switch · Type to search · Esc to close")
                .font(.system(size: 12)).foregroundStyle(.secondary)
        }
    }

    private var search: some View {
        TextField("Find workspace or app", text: $query)
            .textFieldStyle(.roundedBorder)
            .frame(idealWidth: 230, maxWidth: 230)
            .focused($searchFocused)
    }

    private var scratchpadFooter: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !filteredScratchpad.isEmpty { footerGroup("SCRATCHPAD", filteredScratchpad) }
            ForEach(filteredCustomScratchpads) { group in
                footerGroup(group.name.uppercased(), group.windows)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12).padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 10).fill(palette.surface))
    }

    private func footerGroup(_ label: String, _ windows: [WorkspaceWindowSnapshot]) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(label)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .tracking(1.4)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), alignment: .leading)],
                      alignment: .leading, spacing: 7) {
                ForEach(windows) { window in
                    HStack(spacing: 5) {
                        WorkspaceAppIcon(bundleID: window.bundleID).frame(width: 16, height: 16)
                        Text(window.appName).font(.system(size: 11)).lineLimit(1)
                    }
                }
            }
        }
    }

    private var filteredScratchpad: [WorkspaceWindowSnapshot] {
        model.scratchpad.filter { WorkspaceOverviewPresentation.windowMatches($0, query: query) }
    }

    /// Custom groups with a window that matches the search, each cut down
    /// to its matches.
    private var filteredCustomScratchpads: [ScratchpadOverviewGroup] {
        WorkspaceOverviewPresentation.filteredScratchpadGroups(model.customScratchpads, query: query)
    }
}

private struct WorkspaceOverviewCardFramesKey: PreferenceKey {
    static let defaultValue: [Int: CGRect] = [:]

    static func reduce(value: inout [Int: CGRect], nextValue: () -> [Int: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}

private struct WorkspaceCard: View {
    @ObservedObject private var config = UserConfig.shared
    @Environment(\.colorScheme) private var colorScheme
    private var palette: OverlayPalette { OverlayPalette(scheme: colorScheme) }
    let workspace: WorkspaceSnapshot
    var isSelected = false
    let selectWorkspace: (Int) -> Void
    let selectWindow: (Int, CGWindowID) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Button { selectWorkspace(workspace.id) } label: {
                HStack {
                    let name = WorkspaceOverviewPresentation.cardName(workspace.id, names: config.workspaceNames)
                    // the number stays: the overview's digit keys switch by it
                    Text("\(workspace.id)").font(.system(size: 20, weight: .bold, design: .rounded))
                    if let name {
                        Text(name).font(.system(size: 15, weight: .semibold, design: .rounded)).lineLimit(1)
                    }
                    Text(workspace.monitorName).font(.system(size: 11, design: .monospaced)).lineLimit(1)
                        .foregroundStyle(name == nil ? HierarchicalShapeStyle.primary : .secondary)
                    Spacer()
                    if workspace.isActive { Text("ACTIVE").font(.system(size: 9, weight: .bold, design: .monospaced)).foregroundStyle(.secondary) }
                }
            }.buttonStyle(.plain)
            GeometryReader { proxy in
                ZStack(alignment: .topLeading) {
                    RoundedRectangle(cornerRadius: 7).fill(palette.preview)
                    ForEach(workspace.windows) { window in
                        let frame = window.normalizedFrame
                        Button { selectWindow(workspace.id, window.id) } label: {
                            ZStack {
                                RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(0.12))
                                WorkspaceAppIcon(bundleID: window.bundleID).frame(width: 20, height: 20)
                            }
                        }
                        .buttonStyle(.plain)
                        .help(window.title)
                        .frame(width: max(28, frame.width * proxy.size.width), height: max(24, frame.height * proxy.size.height))
                        .position(x: (frame.midX * proxy.size.width), y: (frame.midY * proxy.size.height))
                    }
                    if workspace.windows.isEmpty {
                        Text("Empty").font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }.clipped()
            }.frame(height: 112)
            if !workspace.windows.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(workspace.windows) { window in
                        Button { selectWindow(workspace.id, window.id) } label: {
                            HStack(spacing: 6) {
                                WorkspaceAppIcon(bundleID: window.bundleID).frame(width: 15, height: 15)
                                Text(window.appName).font(.system(size: 10, weight: .medium)).lineLimit(1)
                                Text(window.title).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                                Spacer(minLength: 0)
                            }
                        }
                        .buttonStyle(.plain)
                        .help(window.title)
                    }
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(workspace.isActive ? palette.activeSurface : palette.surface))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(palette.separator))
        // the trackpad swipe's pick
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor, lineWidth: 3)
                    .opacity(isSelected ? 1 : 0))
    }

}

private struct WorkspaceAppIcon: View {
    let bundleID: String?

    var body: some View {
        appIcon.resizable().aspectRatio(contentMode: .fit)
    }

    private var appIcon: Image {
        guard let bundleID, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            return Image(systemName: "macwindow")
        }
        return Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
    }
}
