// The prompt apps overlay (Hypr+Shift+I): a small card that names the
// background app that opened a window last, and gives it a float rule that
// opens its windows on the display with focus.

import AppKit
import SwiftUI

/// What the card offers and which app is picked. Plain values, so the
/// keyboard behavior is tested without a panel.
final class PromptAppsOverlayModel: ObservableObject {
    struct Row: Equatable {
        let bundleID: String
        let name: String
        let isOpen: Bool
        /// "open now", "closed 8 seconds ago"
        let when: String
        /// its windows move already, so Return takes that off
        let isAdded: Bool
    }

    enum Change: Equatable {
        case add(bundleID: String)
        case remove(bundleID: String)
    }

    let rows: [Row]
    @Published var selection = 0

    init(rows: [Row]) {
        self.rows = rows
    }

    convenience init(entries: [BackgroundWindowHistory.Entry], isAdded: (String) -> Bool, now: TimeInterval) {
        self.init(rows: entries.map { entry in
            Row(bundleID: entry.app.bundleID, name: entry.app.name, isOpen: entry.closedAt == nil,
                when: Self.when(closedAt: entry.closedAt, now: now), isAdded: isAdded(entry.app.bundleID))
        })
    }

    var picked: Row? { rows.indices.contains(selection) ? rows[selection] : nil }

    var change: Change? {
        picked.map { $0.isAdded ? .remove(bundleID: $0.bundleID) : .add(bundleID: $0.bundleID) }
    }

    var actionLabel: String? {
        switch change {
        case .add: return "Always open this app’s windows here"
        case .remove: return "Let this app choose the display"
        case nil: return nil
        }
    }

    func move(_ step: Int) {
        guard !rows.isEmpty else { return }
        selection = (selection + step + rows.count) % rows.count
    }

    static func when(closedAt: TimeInterval?, now: TimeInterval) -> String {
        guard let closedAt else { return "open now" }
        let seconds = Int(max(now - closedAt, 0))
        if seconds < 2 { return "just closed" }
        if seconds < 60 { return "closed \(seconds) seconds ago" }
        return seconds < 120 ? "closed a minute ago" : "closed \(seconds / 60) minutes ago"
    }
}

/// The same glass, type and chips as the Hypr+I card.
struct PromptAppsOverlayView: View {
    @ObservedObject var model: PromptAppsOverlayModel
    /// the key that opens it, as chips
    let keys: [String]
    let icon: (String) -> NSImage?
    let apply: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    private var palette: OverlayPalette { OverlayPalette(scheme: colorScheme) }

    static let width: CGFloat = 400

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Open windows on the display you’re using")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.primary)
                .padding(.horizontal, 4)
            if model.rows.isEmpty {
                Text("No background app has opened a window in the last few minutes. Press the key again while the window is open, or right after it closes.")
                    .font(.system(size: 12))
                    .foregroundStyle(Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
            } else {
                VStack(spacing: 2) {
                    ForEach(model.rows.indices, id: \.self) { rowView($0) }
                }
                action
            }
            footer
        }
        .padding(EdgeInsets(top: 14, leading: 14, bottom: 12, trailing: 14))
        .frame(width: Self.width, alignment: .topLeading)
        .overlayCard(cornerRadius: 14, glassTint: OverlayGlassTint.card)
    }

    private func rowView(_ index: Int) -> some View {
        let row = model.rows[index]
        let selected = model.selection == index
        return Button { model.selection = index } label: {
            HStack(spacing: 9) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(selected ? Color.overlayPrimary : Color.clear)
                    .frame(width: 3, height: 26)
                Group {
                    if let image = icon(row.bundleID) {
                        Image(nsImage: image).resizable()
                    } else {
                        Image(systemName: "app").font(.system(size: 18)).foregroundStyle(Color.secondary)
                    }
                }
                .frame(width: 26, height: 26)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(row.name)
                            .font(.system(size: 13, weight: selected ? .semibold : .regular))
                            .foregroundStyle(Color.primary)
                            .layoutPriority(1)
                        Text(row.when).font(.system(size: 11)).foregroundStyle(Color.secondary)
                    }
                    Text(row.bundleID)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Color.secondary)
                        .truncationMode(.middle)
                }
                .lineLimit(1)
                Spacer(minLength: 6)
                if row.isAdded {
                    Text("Added")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color.overlayPrimary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(palette.surface, in: Capsule())
                }
            }
            .padding(.trailing, 4)
            .frame(height: 40)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var action: some View {
        Button(action: apply) {
            HStack {
                Text(model.actionLabel ?? "")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color.primary)
                Spacer(minLength: 6)
                KeyChip("↩", fontSize: 10, onGlass: true)
            }
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(palette.surface, in: RoundedRectangle(cornerRadius: HyprRadius.md))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var footer: some View {
        HStack(spacing: 12) {
            if model.rows.count > 1 { hint(["↑", "↓"], "choose") }
            hint(["esc"], "close")
            Spacer()
            if !keys.isEmpty { hint(keys, "") }
        }
        .padding(.horizontal, 4)
        .padding(.top, 2)
    }

    private func hint(_ keys: [String], _ label: String) -> some View {
        HStack(spacing: 3) {
            ForEach(keys, id: \.self) { KeyChip($0, fontSize: 9, onGlass: true) }
            if !label.isEmpty {
                Text(label).font(.system(size: 10)).foregroundStyle(Color.secondary)
            }
        }
    }
}

/// Opens and closes the card, and owns its keys. A non-activating key panel,
/// like `WindowRulesOverlayController`'s, for the same reason.
final class PromptAppsOverlayController {
    var perform: (PromptAppsOverlayModel.Change) -> Void = { _ in }
    /// Runs when the card closes by Return, Esc or its key, not when the
    /// user moved on.
    private var restoreFocus: () -> Void = {}

    private var panel: NSPanel?
    private var keyMonitor: Any?
    private var clickMonitor: Any?
    private var activationObserver: NSObjectProtocol?
    private(set) var model: PromptAppsOverlayModel?
    /// the app in front when it opened
    private var frontPID: pid_t?

    /// Over the prompt it is about: dialogs are above HyprMac's other panels.
    static let level = NSWindow.Level.popUpMenu

    var isShowing: Bool { panel != nil }

    func show(_ model: PromptAppsOverlayModel, keys: [String], over frame: CGRect?, frontPID: pid_t?,
              restoreFocus: @escaping () -> Void) {
        mainThreadOnly()
        close(restoringFocus: false)
        self.model = model
        self.frontPID = frontPID
        self.restoreFocus = restoreFocus
        let icons = Dictionary(model.rows.compactMap { row in
            Self.icon(row.bundleID).map { (row.bundleID, $0) }
        }, uniquingKeysWith: { first, _ in first })
        let hosting = NSHostingView(rootView: PromptAppsOverlayView(model: model, keys: keys, icon: { icons[$0] },
                                                                    apply: { [weak self] in self?.apply() }))
        let size = hosting.fittingSize
        let p = PromptAppsPanel(contentRect: WindowRulesOverlayController.placement(size: size, over: frame),
                                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.isFloatingPanel = true
        p.level = Self.level
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        hosting.autoresizingMask = [.width, .height]
        p.contentView = hosting
        p.makeKeyAndOrderFront(nil)
        panel = p
        OwnPanelTracker.shared.track(p)
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.press(event.keyCode) == true ? nil : event
        }
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.noteMovedOn("click elsewhere")
        }
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self?.noteAppActivated(pid: app.processIdentifier)
        }
        hyprLog(.notice, .lifecycle, "prompt apps overlay: \(model.rows.map(\.bundleID))")
    }

    /// True when the card took the key.
    func press(_ keyCode: UInt16) -> Bool {
        guard let model else { return false }
        switch keyCode {
        case 53: close()                 // escape
        case 125: model.move(1)          // down
        case 126: model.move(-1)         // up
        case 36, 76: apply()             // return, enter
        default: return false
        }
        return true
    }

    private func apply() {
        guard let change = model?.change else { return }
        close()
        perform(change)
    }

    func noteAppActivated(pid: pid_t) {
        guard pid != frontPID, pid != getpid() else { return }
        noteMovedOn("app switch to pid \(pid)")
    }

    func noteMovedOn(_ reason: String) {
        guard isShowing else { return }
        hyprLog(.notice, .lifecycle, "prompt apps overlay closed: \(reason)")
        close(restoringFocus: false)
    }

    func close(restoringFocus: Bool = true) {
        mainThreadOnly()
        guard isShowing else { return }
        for monitor in [keyMonitor, clickMonitor].compactMap({ $0 }) { NSEvent.removeMonitor(monitor) }
        keyMonitor = nil
        clickMonitor = nil
        if let activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(activationObserver) }
        activationObserver = nil
        panel?.close()
        panel = nil
        model = nil
        frontPID = nil
        let restore = restoreFocus
        restoreFocus = {}
        if restoringFocus { restore() }
    }

    private static func icon(_ bundleID: String) -> NSImage? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
            .map { NSWorkspace.shared.icon(forFile: $0.path) }
    }
}

private final class PromptAppsPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}
