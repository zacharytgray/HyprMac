import XCTest
@testable import HyprMac

final class ScratchpadIDTests: XCTestCase {
    func testWhichNumbersAreScratchpads() {
        let table: [(Int, Bool)] = [(-1, false), (0, true), (1, false), (10, false), (11, false),
                                    (100, false), (101, true), (102, true), (500, true)]
        for (workspace, expected) in table {
            XCTAssertEqual(ScratchpadID.isScratchpad(workspace), expected, "ws\(workspace)")
            XCTAssertEqual(ScratchpadID(workspace: workspace) != nil, expected, "ws\(workspace)")
        }
    }

    func testNoRegularWorkspaceIsAScratchpad() {
        XCTAssertLessThan(Constants.workspaceCount, ScratchpadID.firstCustom)
        for workspace in Constants.workspaceRange {
            XCTAssertFalse(ScratchpadID.isScratchpad(workspace), "ws\(workspace)")
        }
    }

    func testMainIsWorkspaceZero() {
        XCTAssertEqual(ScratchpadID.main.workspace, 0)
        XCTAssertEqual(ScratchpadID(workspace: 0), .main)
        XCTAssertTrue(ScratchpadID.main.isMain)
        XCTAssertFalse(ScratchpadID.main.ownsWholeApps)
    }

    func testACustomOneOwnsWholeApps() throws {
        let custom = try XCTUnwrap(ScratchpadID(workspace: 101))
        XCTAssertFalse(custom.isMain)
        XCTAssertTrue(custom.ownsWholeApps)
        XCTAssertEqual(custom.workspace, 101)
        XCTAssertLessThan(ScratchpadID.main, custom)
        XCTAssertEqual([custom, .main].sorted(), [.main, custom])
    }
}
