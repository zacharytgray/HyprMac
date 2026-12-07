import Cocoa
import XCTest
@testable import HyprMac

// the classifier's whole table, as docs/architecture.md writes it:
// 16 codes by 4 kinds of call, plus a code the SDK does not have.

final class AXFaultTests: XCTestCase {
    private typealias Row = (read: AXFault, write: AXFault, action: AXFault, subscribe: AXFault)

    private static let table: [Int32: Row] = [
        0: (.none, .none, .none, .none),
        -25200: (.other, .other, .other, .other),
        -25201: (.other, .other, .other, .other),
        -25202: (.stale, .stale, .stale, .stale),
        -25203: (.other, .other, .other, .other),
        -25204: (.busy, .busy, .busy, .busy),
        -25205: (.unsupported, .refused, .other, .other),
        -25206: (.other, .other, .unsupported, .other),
        -25207: (.other, .other, .other, .unsupported),
        -25208: (.other, .other, .other, .other),
        -25209: (.other, .other, .other, .none),
        -25210: (.other, .other, .other, .other),
        -25211: (.denied, .denied, .denied, .denied),
        -25212: (.unsupported, .other, .other, .other),
        -25213: (.other, .other, .other, .other),
        -25214: (.other, .other, .other, .other),
    ]

    func testEveryCodeByEveryKind() throws {
        XCTAssertEqual(Set(Self.table.keys), Set(allAXErrors.map(\.rawValue)))
        for error in allAXErrors {
            let row = try XCTUnwrap(Self.table[error.rawValue])
            XCTAssertEqual(AXFault.classify(error, .read), row.read, "\(error.rawValue) read")
            XCTAssertEqual(AXFault.classify(error, .write), row.write, "\(error.rawValue) write")
            XCTAssertEqual(AXFault.classify(error, .action), row.action, "\(error.rawValue) action")
            XCTAssertEqual(AXFault.classify(error, .subscribe), row.subscribe, "\(error.rawValue) subscribe")
        }
    }

    func testAnUnknownCodeIsOther() throws {
        let unknown = try XCTUnwrap(AXError(rawValue: -24999))
        for kind: AXCallKind in [.read, .write, .action, .subscribe] {
            XCTAssertEqual(AXFault.classify(unknown, kind), .other)
        }
    }
}
