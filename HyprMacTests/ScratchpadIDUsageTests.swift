import Foundation
import XCTest
@testable import HyprMac

// a source scan for the places that treat the scratchpad as workspace 0.
// each one should ask ScratchpadID instead. the list holds the sites still
// left; a new one fails the test, and a removed one must leave the list too.

final class ScratchpadIDUsageTests: XCTestCase {
    private struct Site: Hashable, CustomStringConvertible {
        let file: String
        let line: String
        let count: Int
        init(_ file: String, _ line: String, _ count: Int) {
            self.file = file; self.line = line; self.count = count
        }
        var description: String { "\(file): \(line) (x\(count))" }
    }

    private static let allowed: Set<Site> = [
        Site("Core/Input/TiledDragController.swift", #"return ScratchpadController.workspace"#, 1),
        Site("Core/Orchestration/ActionDispatcher.swift", #"return (ScratchpadController.workspace, layer.screen)"#, 1),
        Site("Core/Orchestration/DockAffordance.swift", #".filter { !visibleWorkspaces.contains($0) && $0 != scratchpadWorkspace }"#, 1),
        Site("Core/Orchestration/DockAffordance.swift", #"if hidden.contains(scratchpadWorkspace), !scratchpadVisible { return .showScratchpad }"#, 1),
        Site("Core/Orchestration/DockAffordance.swift", #"if let target = hidden.filter({ $0 != scratchpadWorkspace }).min() { return .switchWorkspace(target) }"#, 1),
        Site("Core/Orchestration/DockAffordance.swift", #"scratchpadWorkspace: Int,"#, 2),
        Site("Core/Orchestration/DockAffordance.swift", #"scratchpadWorkspace: Int, scratchpadVisible: Bool) -> Bool {"#, 1),
        Site("Core/Orchestration/DockAffordance.swift", #"scratchpadWorkspace: scratchpadWorkspace,"#, 2),
        Site("Core/Orchestration/DockAffordance.swift", #"visibleWorkspaces.contains($0) || ($0 == scratchpadWorkspace && scratchpadVisible)"#, 1),
        Site("Core/WindowManager.swift", #"scratchpadWorkspace: ScratchpadController.workspace,"#, 2),
        Site("Core/Workspace/ScratchpadController.swift", #"tilingEngine.removeWindow(focused, fromWorkspace: Self.workspace)"#, 2),
        Site("Core/Workspace/ScratchpadController.swift", #"var members: Set<CGWindowID> { workspaceManager.windowIDs(onWorkspace: Self.workspace) }"#, 1),
        Site("Core/Workspace/ScratchpadController.swift", #"workspaceManager.assignWindow(id, toWorkspace: Self.workspace)"#, 3),
        Site("Core/Workspace/ScratchpadController.swift", #"workspaceManager.workspaceFor(id) == Self.workspace"#, 1),
        Site("Models/WindowRule.swift", #"static let scratchpad = ScratchpadController.workspace"#, 1),
        Site("Settings/WorkspacesSettingsView.swift", #"[(WindowRule.scratchpad, "Scratchpad"), nil]"#, 1),
        Site("Tiling/TilingEngine.swift", #"for other in trees.keys where other.workspace == Self.scratchpadWorkspace && other != key {"#, 1),
        Site("Tiling/TilingEngine.swift", #"let key = TilingKey(workspace: Self.scratchpadWorkspace, screen: screen)"#, 2),
        Site("Tiling/TilingEngine.swift", #"static let scratchpadWorkspace = 0"#, 1),
    ]

    private static let patterns = [
        #"ScratchpadController\.workspace\b"#,
        #"scratchpadWorkspace"#,
        #"WindowRule\.scratchpad\b"#,
        #"\b(workspace|ws|recordedWs) (==|!=) 0\b"#,
    ]
    // the controller's own name for it
    private static let controllerPattern = #"Self\.workspace\b"#

    private func scan() throws -> Set<Site> {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("HyprMac")
        let regexes = try Self.patterns.map { try NSRegularExpression(pattern: $0) }
        let controller = try NSRegularExpression(pattern: Self.controllerPattern)
        let files = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        var counts: [String: [String: Int]] = [:]
        var scanned = 0
        for case let url as URL in files where url.pathExtension == "swift" {
            scanned += 1
            let relative = String(url.path.dropFirst(root.path.count + 1))
            let text = try String(contentsOf: url, encoding: .utf8)
            for raw in text.components(separatedBy: .newlines) {
                let line = raw.trimmingCharacters(in: .whitespaces)
                if line.hasPrefix("//") { continue }
                let range = NSRange(line.startIndex..., in: line)
                let matches = regexes.contains { $0.firstMatch(in: line, range: range) != nil }
                    || (url.lastPathComponent == "ScratchpadController.swift"
                        && controller.firstMatch(in: line, range: range) != nil)
                if matches { counts[relative, default: [:]][line, default: 0] += 1 }
            }
        }
        XCTAssertGreaterThan(scanned, 100, "the scan found the sources")
        return Set(counts.flatMap { file, lines in lines.map { Site(file, $0.key, $0.value) } })
    }

    func testNoNewPlaceTreatsTheScratchpadAsWorkspaceZero() throws {
        let found = try scan()
        let added = found.subtracting(Self.allowed).sorted { $0.description < $1.description }
        let gone = Self.allowed.subtracting(found).sorted { $0.description < $1.description }
        XCTAssertTrue(added.isEmpty, "use ScratchpadID instead:\n" + added.map(\.description).joined(separator: "\n"))
        XCTAssertTrue(gone.isEmpty, "fixed, so take it off the list:\n" + gone.map(\.description).joined(separator: "\n"))
    }
}
