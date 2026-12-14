// Where every window was when HyprMac quit to install an update, for the
// launch that follows. A normal launch spreads the open windows across
// workspaces from scratch; after an update the user should find the desk
// as they left it.
//
// The other apps keep running across HyprMac's own relaunch, so their
// window ids stay valid. Each window is saved by id and owning pid, which
// is exact where a layout snapshot's bundle id and title are a best guess.

import Cocoa

/// One relaunch's worth of window state. Written once, read once.
struct RelaunchHandoff: Codable, Equatable {
    static let currentSchemaVersion = 1
    /// an install and relaunch takes seconds. past this the file is from
    /// some other quit and the ids may belong to other windows
    static let maxAge: TimeInterval = 10 * 60

    struct WindowKey: Codable, Hashable {
        let id: CGWindowID
        let pid: pid_t
    }

    struct Floater: Codable, Equatable {
        let window: WindowKey
        let workspace: Int
        /// where the user last had it; nil when no frame could be read
        let frame: CGRect?
    }

    var schemaVersion = RelaunchHandoff.currentSchemaVersion
    let savedAt: Date
    let displayKey: String
    /// the workspace each monitor was showing
    let visibleWorkspaces: [Int]
    let focused: WindowKey?
    /// tiled windows: each workspace's tree, leaves written with `ref`
    let workspaces: [WorkspaceLayout]
    let floaters: [Floater]
    /// main's members
    let scratchpad: [WindowKey]
    /// each custom scratchpad's members, by id. nil when there are none, so
    /// the file is unchanged for a user with no custom scratchpad. a build
    /// before them ignores the key
    var customScratchpads: [CustomScratchpad]? = nil

    struct CustomScratchpad: Codable, Equatable {
        let id: Int
        let windows: [WindowKey]
    }

    /// Custom scratchpad members grouped by id, ids ascending, nil for none.
    static func customScratchpads(_ members: Set<CGWindowID>,
                                  scratchpadOf: (CGWindowID) -> ScratchpadID?,
                                  key: (CGWindowID) -> WindowKey?) -> [CustomScratchpad]? {
        var byID: [Int: [WindowKey]] = [:]
        for id in members.sorted() {
            guard let scratchpad = scratchpadOf(id), scratchpad.ownsWholeApps, let key = key(id) else { continue }
            byID[scratchpad.workspace, default: []].append(key)
        }
        guard !byID.isEmpty else { return nil }
        return byID.keys.sorted().map { CustomScratchpad(id: $0, windows: byID[$0] ?? []) }
    }

    /// The leaf written for a window, so `LayoutRestorer` matches it exactly.
    static func ref(id: CGWindowID, pid: pid_t) -> SavedWindowRef {
        SavedWindowRef(bundleID: "pid:\(pid)", title: "wid:\(id)")
    }

    /// `layouts` with more windows to place: each workspace's go into its
    /// `unplaced`, and a workspace with no layout gets one with no tree. The
    /// restore sends them there and the next tile pass lays them out.
    /// Workspaces stay in ascending order.
    static func placing(_ tiles: [Int: [WindowKey]], into layouts: [WorkspaceLayout]) -> [WorkspaceLayout] {
        let tiles = tiles.filter { !$0.value.isEmpty }
        guard !tiles.isEmpty else { return layouts }
        var byWorkspace = Dictionary(layouts.map { ($0.workspace, $0) }, uniquingKeysWith: { first, _ in first })
        for (workspace, keys) in tiles {
            var layout = byWorkspace[workspace] ?? WorkspaceLayout(workspace: workspace, root: nil)
            let have = Set(layout.refs)
            layout.unplaced += keys.map { ref(id: $0.id, pid: $0.pid) }.filter { !have.contains($0) }
            byWorkspace[workspace] = layout
        }
        return byWorkspace.keys.sorted().compactMap { byWorkspace[$0] }
    }

    /// The window id a leaf written by `ref(id:pid:)` names.
    static func windowID(_ ref: SavedWindowRef) -> CGWindowID? {
        guard ref.title.hasPrefix("wid:") else { return nil }
        return CGWindowID(ref.title.dropFirst(4))
    }

    /// Fresh, from this build's schema, and for the displays connected now.
    func isUsable(now: Date, displayKey: String, maxAge: TimeInterval? = RelaunchHandoff.maxAge) -> Bool {
        let age = now.timeIntervalSince(savedAt)
        return schemaVersion == Self.currentSchemaVersion
            && age >= 0 && age <= (maxAge ?? .infinity)
            && displayKey == self.displayKey
    }

    /// The tiled part in the form `LayoutRestorer.restore` takes.
    var layoutSnapshot: LayoutSnapshot {
        LayoutSnapshot(schemaVersion: LayoutSnapshot.currentSchemaVersion,
                       displayKey: displayKey, timestamp: savedAt,
                       isManual: false, workspaces: workspaces)
    }
}

/// File for the handoff, next to the config. Main-thread only.
struct RelaunchHandoffStore {
    static let shared = RelaunchHandoffStore(
        fileURL: ConfigStore.configDir.appendingPathComponent("relaunch-handoff.json"))

    let fileURL: URL

    func write(_ handoff: RelaunchHandoff) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try encoder.encode(handoff).write(to: fileURL, options: .atomic)
    }

    /// Drop a handoff whose relaunch never happened.
    func discard() {
        try? FileManager.default.removeItem(at: fileURL)
    }

    /// Read the handoff and delete the file, so it applies to one launch
    /// only. Returns nil when there is none or it no longer fits.
    /// The tutorial's desk, next to the config on this Mac (Application
    /// Support, never iCloud). It has no age limit: a tutorial takes minutes.
    static let tutorialDesk = RelaunchHandoffStore(
        fileURL: ConfigStore.configDir.appendingPathComponent("tutorial-desk.json"))

    /// `maxAge` nil for the tutorial's desk, which can be any age.
    func take(now: Date = Date(), displayKey: String,
              maxAge: TimeInterval? = RelaunchHandoff.maxAge) -> RelaunchHandoff? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        try? FileManager.default.removeItem(at: fileURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let handoff = try? decoder.decode(RelaunchHandoff.self, from: data) else {
            hyprLog(.notice, .lifecycle, "relaunch handoff: unreadable, ignored")
            return nil
        }
        guard handoff.isUsable(now: now, displayKey: displayKey, maxAge: maxAge) else {
            hyprLog(.notice, .lifecycle, "relaunch handoff: ignored, saved \(Int(now.timeIntervalSince(handoff.savedAt)))s ago"
                    + " for '\(handoff.displayKey)', now '\(displayKey)'")
            return nil
        }
        return handoff
    }
}
