import Cocoa
import IOSurface
import XCTest
@testable import HyprMac

// macOS 27 draws an NSAlert in a second window. frames as read on 27.2:
// Finder's Empty Trash prompt (62117, drawn in 62118) under Chrome

final class AlertHostsTests: XCTestCase {
    private let alertFrame = CGRect(x: 1150, y: 324, width: 260, height: 234)
    private let hostFrame = CGRect(x: 1075, y: 249, width: 410, height: 384)

    private func window(_ id: CGWindowID, pid: pid_t = 10, layer: Int = 0, _ frame: CGRect?,
                        alpha: CGFloat = 1) -> StackedWindow {
        StackedWindow(windowID: id, ownerPID: pid, layer: layer, bounds: frame, alpha: alpha)
    }

    private func host(among windows: [StackedWindow], layer: Int = 0, named: Set<CGWindowID> = [1])
        -> CGWindowID? {
        AlertHosts.host(of: window(1, layer: layer, alertFrame), among: windows, named: named)
    }

    func testTheWindowOneMarginLargerAllRoundIsTheHost() {
        XCTAssertEqual(host(among: [window(2, hostFrame)]), 2)
        XCTAssertEqual(host(among: [window(2, layer: 8, hostFrame)], layer: 8), 2, "its app is active")
    }

    func testOtherWindowsAreNotTheHost() {
        XCTAssertNil(host(among: []), "not on screen yet")
        XCTAssertNil(host(among: [window(1, hostFrame)]), "itself")
        XCTAssertNil(host(among: [window(2, pid: 11, hostFrame)]), "another app's")
        XCTAssertNil(host(among: [window(2, layer: 3, hostFrame)]), "another layer")
        XCTAssertNil(host(among: [window(2, hostFrame, alpha: 0)]), "invisible")
        XCTAssertNil(host(among: [window(2, nil)]))
        XCTAssertNil(host(among: [window(2, hostFrame)], named: [1, 2]), "AX lists it as a window of its own")
        XCTAssertNil(host(among: [window(2, alertFrame)]), "the same size")
        XCTAssertNil(host(among: [window(2, alertFrame.insetBy(dx: -300, dy: -300))]), "far larger")
        XCTAssertNil(host(among: [window(2, hostFrame.offsetBy(dx: 5, dy: 0))]), "off center")
        XCTAssertNil(host(among: [window(2, alertFrame.insetBy(dx: -75, dy: -40))]), "two margins")
    }

    func testAHostReadsAsItsAlert() {
        let hosts = AlertHosts()
        let listed = window(2, layer: 8, hostFrame, alpha: 0.5)
        XCTAssertEqual(hosts.managed(listed), listed, "nothing recorded")
        hosts.record(.init(id: 2, alert: alertFrame.size), for: 1)
        XCTAssertEqual(hosts.managed(listed), window(1, layer: 8, alertFrame, alpha: 0.5))
        XCTAssertEqual(hosts.managedID(2), 1)
        XCTAssertEqual(hosts.managedID(3), 3)
        let other = window(3, hostFrame)
        XCTAssertEqual(hosts.managed(other), other)
    }

    func testAPairIsForgottenWhenItsHostIsGone() {
        let hosts = AlertHosts()
        hosts.record(.init(id: 2, alert: alertFrame.size), for: 1)
        hosts.record(.init(id: 4, alert: alertFrame.size), for: 3)
        hosts.prune { $0 == 4 }
        XCTAssertNil(hosts.host(of: 1))
        XCTAssertEqual(hosts.managedID(2), 2)
        XCTAssertEqual(hosts.managedID(4), 3)
    }

    func testRecordingAgainReplacesBothSides() {
        let hosts = AlertHosts()
        hosts.record(.init(id: 2, alert: alertFrame.size), for: 1)
        hosts.record(.init(id: 5, alert: alertFrame.size), for: 1)
        XCTAssertEqual(hosts.managedID(2), 2)
        XCTAssertEqual(hosts.managedID(5), 1)
        hosts.record(.init(id: 5, alert: alertFrame.size), for: 6)
        XCTAssertNil(hosts.host(of: 1))
        XCTAssertEqual(hosts.managedID(5), 6)
    }

    // the whole point: with the pair known, the prompt a tile covers gets a stand-in
    func testACoveredAlertGetsAStandIn() {
        let hosts = AlertHosts()
        let chrome = window(9, pid: 20, CGRect(x: 8, y: 38, width: 2544, height: 1394))
        let raw = [chrome, window(2, hostFrame)]
        XCTAssertEqual(FloaterStandInPlan.standInBlock(1, floating: [1], hidden: [], excluded: [], in: raw), .offScreen)
        hosts.record(.init(id: 2, alert: alertFrame.size), for: 1)
        let list = raw.map(hosts.managed)
        XCTAssertNil(FloaterStandInPlan.standInBlock(1, floating: [1], hidden: [], excluded: [], in: list))
        XCTAssertEqual(FloaterStandInPlan.covered(floaters: [1: alertFrame], tiles: [9: chrome.bounds!], in: list), [1])
    }

    // a modal prompt is on layer 8 while its app is active. dropping its
    // picture there meant an icon card each time the app lost focus
    func testAnActivePromptKeepsItsPictureAndIsNotCovered() {
        let chrome = window(9, pid: 20, CGRect(x: 8, y: 38, width: 2544, height: 1394))
        let list = [window(1, layer: 8, alertFrame), chrome]
        XCTAssertNil(FloaterStandInPlan.standInBlock(1, floating: [1], hidden: [], excluded: [], in: list))
        XCTAssertEqual(FloaterStandInPlan.covered(floaters: [1: alertFrame], tiles: [9: chrome.bounds!], in: list), [])
        XCTAssertEqual(FloaterStandInPlan.standInBlock(1, floating: [1], hidden: [], excluded: [],
                                                       in: [window(1, layer: 25, alertFrame)]), .offScreen)
    }

    func testAPressOnAnotherAppsTileBuriesAnActivePrompt() {
        let tile = CGRect(x: 8, y: 38, width: 2544, height: 1394)
        func buried(tilePID: pid_t) -> Set<CGWindowID>? {
            FloaterStandInPlan.coveredByPress(
                at: CGPoint(x: 200, y: 900), in: [window(1, layer: 8, alertFrame), window(9, pid: tilePID, tile)],
                floaters: [1: alertFrame], tiles: [9: tile], frontmostPID: 10, ownPID: 1)?.floaters
        }
        XCTAssertEqual(buried(tilePID: 20), [1])
        XCTAssertNil(buried(tilePID: 10), "its own app stays active, so it stays on top")
    }

    // the prompt zooms in: read at 20:06:52.17 its window was 440 wide, later 410
    func testTheAlertsFrameIsRightWhileItZoomsIn() {
        let host = AlertHosts.Host(id: 2, alert: alertFrame.size)
        for outer in [hostFrame, hostFrame.insetBy(dx: -15, dy: -14), hostFrame.insetBy(dx: 100, dy: 90)] {
            XCTAssertEqual(host.frame(in: outer), alertFrame)
        }
        XCTAssertEqual(host.margin(in: hostFrame), 75)
        XCTAssertEqual(host.margin(in: hostFrame.insetBy(dx: 100, dy: 90)), 0, "still smaller than it will be")
    }

    func testTheStandInCropsTheShadowOff() {
        let stream = StandInStream(windowID: 1, host: .init(id: 2, alert: alertFrame.size)) { _ in self.hostFrame }
        XCTAssertEqual(stream.pictureSize(for: alertFrame.size), CGSize(width: 410, height: 384))
        let crop = stream.crop(for: alertFrame.size)
        XCTAssertEqual(crop.minX * 410, 75, accuracy: 0.001)
        XCTAssertEqual(crop.minY * 384, 75, accuracy: 0.001)
        XCTAssertEqual(crop.width * 410, 260, accuracy: 0.001)
        XCTAssertEqual(crop.height * 384, 234, accuracy: 0.001)
        let plain = StandInStream(windowID: 1)
        XCTAssertEqual(plain.pictureSize(for: alertFrame.size), alertFrame.size)
        XCTAssertEqual(plain.crop(for: alertFrame.size), CGRect(x: 0, y: 0, width: 1, height: 1))
        XCTAssertTrue(plain.matchHost())
        XCTAssertTrue(plain.fits(pictureWidth: 7))
    }

    // the picture was sized at 90 pt and cropped there for good: the prompt
    // sat 15 pt up and left in its panel
    func testTheStandInFollowsTheHostUntilItSettles() {
        var outer = hostFrame.insetBy(dx: -15, dy: -14)
        let stream = StandInStream(windowID: 1, host: .init(id: 2, alert: alertFrame.size)) { _ in outer }
        stream.resize(to: alertFrame.size, scale: 2)
        XCTAssertEqual(stream.margin, 90)
        XCTAssertTrue(stream.fits(pictureWidth: 880))
        outer = hostFrame
        XCTAssertFalse(stream.matchHost(), "a picture at the old size is not used")
        XCTAssertEqual(stream.margin, 75)
        XCTAssertFalse(stream.fits(pictureWidth: 880), "nor one that arrives late")
        XCTAssertTrue(stream.fits(pictureWidth: 820))
        XCTAssertTrue(stream.matchHost(), "settled")
        // the alert itself grows, and its window with it
        outer = hostFrame.insetBy(dx: -20, dy: -20)
        stream.resize(to: CGSize(width: 300, height: 274), scale: 2)
        XCTAssertEqual(stream.margin, 75)
    }
}
