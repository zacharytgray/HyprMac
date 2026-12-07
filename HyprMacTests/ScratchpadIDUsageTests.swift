import Foundation
import XCTest
@testable import HyprMac

// a source scan for code that treats the scratchpad as workspace 0. each
// such place asks ScratchpadID instead: isScratchpad(_:) for "any
// scratchpad", an ID comparison for "this one". the repo's CLAUDE.md has
// the rule.

final class ScratchpadIDUsageTests: XCTestCase {
    private static let patterns = [
        #"ScratchpadController\.workspace\b"#,
        #"scratchpadWorkspace"#,
        #"WindowRule\.scratchpad\b"#,
        #"\b(workspace|ws|recordedWs) (==|!=) 0\b"#,
    ]
    // the controller's old name for it
    private static let controllerPattern = #"Self\.workspace\b"#

    func testNothingTreatsTheScratchpadAsWorkspaceZero() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("HyprMac")
        let regexes = try Self.patterns.map { try NSRegularExpression(pattern: $0) }
        let controller = try NSRegularExpression(pattern: Self.controllerPattern)
        let files = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        var found: [String] = []
        var scanned = 0
        for case let url as URL in files where url.pathExtension == "swift" {
            scanned += 1
            let relative = String(url.path.dropFirst(root.path.count + 1))
            let text = try String(contentsOf: url, encoding: .utf8)
            for (index, raw) in text.components(separatedBy: .newlines).enumerated() {
                let line = raw.trimmingCharacters(in: .whitespaces)
                if line.hasPrefix("//") { continue }
                let range = NSRange(line.startIndex..., in: line)
                if regexes.contains(where: { $0.firstMatch(in: line, range: range) != nil })
                    || (url.lastPathComponent == "ScratchpadController.swift"
                        && controller.firstMatch(in: line, range: range) != nil) {
                    found.append("\(relative):\(index + 1): \(line)")
                }
            }
        }
        XCTAssertGreaterThan(scanned, 100, "the scan found the sources")
        XCTAssertTrue(found.isEmpty, "use ScratchpadID instead:\n" + found.sorted().joined(separator: "\n"))
    }

    // the scan itself: each pattern catches the shape it is for
    func testThePatternsCatchTheOldShapes() throws {
        let regexes = try Self.patterns.map { try NSRegularExpression(pattern: $0) }
        let caught = { (line: String) in
            regexes.contains { $0.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil }
        }
        for line in ["if workspace == 0 { return }", "guard ws != 0 else { return }",
                     "guard recordedWs != 0 else { continue }", "x == ScratchpadController.workspace",
                     "TilingEngine.scratchpadWorkspace", "(WindowRule.scratchpad, \"Scratchpad\")"] {
            XCTAssertTrue(caught(line), line)
        }
        for line in ["guard !ScratchpadID.isScratchpad(ws) else { return }", "if workspace == 10 {",
                     "layer == 0", "workspace == 0x10"] {
            XCTAssertFalse(caught(line), line)
        }
    }
}
