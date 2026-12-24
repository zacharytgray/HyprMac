import XCTest
@testable import HyprMac

final class FrameReadbackPollerTests: XCTestCase {
    func testFirstReadOnlyForATargetTheLeftScreenCanHold() {
        let landscape = CGRect(x: 0, y: 0, width: 3440, height: 1440)
        let portrait = CGRect(x: -1080, y: -126, width: 1080, height: 1920)
        let parked = CGRect(x: 3439, y: 1347, width: 1064, height: 900)
        let ids = TilingEngine.firstReadWindowIDs(
            originals: [1: parked, 2: parked, 3: CGRect(x: 9000, y: 9000, width: 500, height: 500)],
            targets: [(1, CGRect(x: 8, y: 38, width: 1700, height: 1300)),
                      (2, CGRect(x: -1072, y: -88, width: 1064, height: 1874)),
                      (3, CGRect(x: 8, y: 38, width: 500, height: 500))],
            screens: [landscape, portrait])
        XCTAssertEqual(ids, [1], "2 is taller than the screen it leaves, 3 stands on no screen")
    }

    func testAFirstReadWindowSizesWithoutTheSecondRead() {
        let window = makeWindow(id: 36)
        let target = CGRect(x: 8, y: 38, width: 1700, height: 1300)
        var frame = CGRect(x: 3439, y: 1347, width: 1064, height: 900)
        var sleepsBeforeSize = 0
        var sleeps = 0
        var time: TimeInterval = 0
        let io = FrameSizingIO(
            setMessagingTimeout: { _, _ in .success },
            writeSize: { _, size, _ in
                if frame.size != size { sleepsBeforeSize = sleeps }
                frame.size = size
                return .success
            },
            writePosition: { _, position, _ in frame.origin = position; return .success },
            readPosition: { _, _ in (.success, frame.origin) },
            readSize: { _, _ in (.success, frame.size) },
            now: { time }, sleep: { time += $0; sleeps += 1 }, currentGeneration: { 1 })

        let result = FrameReadbackPoller(generation: { 1 }, ioFactory: { _, _ in io })
            .applyWorkspaceReveal([(window, target)], positionFirstWindowIDs: [36],
                                  firstReadWindowIDs: [36],
                                  usableFrame: target, gap: 8, generation: 1)

        XCTAssertEqual(result.verdict, .accepted)
        XCTAssertEqual(sleepsBeforeSize, 0)
    }

    func testWorkspaceRevealSettlesDestinationPositionBeforeTallResize() {
        let window = makeWindow(id: 31)
        let target = CGRect(x: -1072, y: -88, width: 1064, height: 1874)
        var frame = CGRect(x: 3439, y: 1347, width: 1064, height: 900)
        var destinationReady = false
        var writes: [String] = []
        var time: TimeInterval = 0
        let io = FrameSizingIO(
            setMessagingTimeout: { _, _ in .success },
            writeSize: { _, size, _ in
                writes.append("size")
                frame.size = CGSize(width: size.width,
                                    height: destinationReady ? size.height : min(size.height, 1528))
                return .success
            },
            writePosition: { _, position, _ in writes.append("position"); frame.origin = position; return .success },
            readPosition: { _, _ in (.success, frame.origin) },
            readSize: { _, _ in (.success, frame.size) },
            now: { time }, sleep: { time += $0; destinationReady = true }, currentGeneration: { 1 })

        let result = FrameReadbackPoller(generation: { 1 }, ioFactory: { _, _ in io })
            .applyWorkspaceReveal([(window, target)], positionFirstWindowIDs: [31],
                                  usableFrame: target, gap: 8, generation: 1)

        XCTAssertEqual(result.verdict, .accepted)
        XCTAssertEqual(frame, target)
        XCTAssertEqual(writes, ["position", "size", "size"])
    }

    // issue #43, live trace 22:51:45: Ghostty parked at the hide corner with
    // 1708x950, revealed into the Dell's bottom slot. Put at the slot origin
    // with its old size it hangs below the screen, and the app ignores both
    // size writes: `size→(-956,559,1708,905)`.
    private final class Ghostty {
        var frame: CGRect
        var writes: [String] = []
        var time: TimeInterval = 0
        init(_ frame: CGRect) { self.frame = frame }

        func io(screen: CGRect) -> FrameSizingIO {
            FrameSizingIO(
                setMessagingTimeout: { _, _ in .success },
                writeSize: { [unowned self] _, size, _ in
                    writes.append("size")
                    if screen.contains(frame) { frame.size = size } else { frame.size.height = 905 }
                    return .success
                },
                writePosition: { [unowned self] _, position, _ in
                    writes.append("position"); frame.origin = position; return .success
                },
                readPosition: { [unowned self] _, _ in (.success, frame.origin) },
                readSize: { [unowned self] _, _ in (.success, frame.size) },
                now: { [unowned self] in time }, sleep: { [unowned self] in time += $0 },
                currentGeneration: { 1 })
        }
    }

    private let dellUsable = CGRect(x: -1920, y: 29, width: 1920, height: 1051)
    private let parked = CGRect(x: 3439, y: 1472, width: 1708, height: 950)
    private let bottomSlot = CGRect(x: -956, y: 558.5, width: 948, height: 513.5)

    func testRevealStagesAParkedWindowWhoseOldSizeWouldHangOffTheScreen() {
        let window = makeWindow(id: 43)
        let app = Ghostty(parked)
        let staging = TilingEngine.stagingOrigins(originals: [43: parked],
                                                  targets: [(43, bottomSlot)],
                                                  destination: dellUsable)
        XCTAssertEqual(staging, [43: CGPoint(x: -1708, y: 130)])

        let io = app.io(screen: dellUsable)
        let result = FrameReadbackPoller(generation: { 1 }, ioFactory: { _, _ in io })
            .applyWorkspaceReveal([(window, bottomSlot)], positionFirstWindowIDs: [43],
                                stagingOrigins: staging,
                                usableFrame: dellUsable, gap: 8, generation: 1)

        XCTAssertEqual(result.verdict, .accepted)
        XCTAssertEqual(app.frame, bottomSlot)
        XCTAssertEqual(app.writes, ["position", "size", "position", "size"])
    }

    // a window whose old size stands on the screen from its target is left
    // alone. one wider than the screen stands at its left edge, its height
    // still pulled in, and is moved to its target again after the size
    func testStagingLeavesAWindowAloneWhenItsOldSizeStandsOnTheScreen() {
        let topSlot = CGRect(x: -1912, y: 37, width: 948, height: 1035)
        let staging = TilingEngine.stagingOrigins(
            originals: [1: CGRect(x: 3439, y: 1472, width: 1904, height: 950),
                        2: CGRect(x: 3439, y: 1472, width: 3424, height: 950)],
            targets: [(1, topSlot), (2, bottomSlot)],
            destination: dellUsable)
        XCTAssertEqual(staging, [2: CGPoint(x: -1920, y: 130)])
    }

    func testAPositionFirstRefusalIsMarkedSoItNeverBecomesTheAppsHint() {
        let window = makeWindow(id: 44)
        let app = Ghostty(parked)
        let io = app.io(screen: dellUsable)

        let result = FrameReadbackPoller(generation: { 1 }, ioFactory: { _, _ in io })
            .applyWorkspaceReveal([(window, bottomSlot)], positionFirstWindowIDs: [44],
                                usableFrame: dellUsable, gap: 8, generation: 1)

        XCTAssertEqual(result.verdict, .rejected(.outsideUsableFrame(44)))
        XCTAssertEqual(result.observations.map(\.positionFirst), [true])
        XCTAssertEqual(app.frame.size, CGSize(width: 1708, height: 905))
    }

    // Orca at 12:07:13: parked, written position-first onto the portrait,
    // read back 1096x1429 against 1064x1874. short on height, it may not
    // have settled, so the width it teaches is provisional
    private func orcaPass(readback: CGSize, positionFirst: Bool) -> FrameReadbackPoller.Result {
        let window = makeWindow(id: 108863)
        let target = CGRect(x: -1072, y: -88, width: 1064, height: 1874)
        let portrait = CGRect(x: -1080, y: -96, width: 1080, height: 1890)
        var frame = CGRect(x: 3439, y: 1347, width: 1096, height: 900)
        var time: TimeInterval = 0
        let io = FrameSizingIO(
            setMessagingTimeout: { _, _ in .success },
            writeSize: { _, _, _ in frame.size = readback; return .success },
            writePosition: { _, position, _ in frame.origin = position; return .success },
            readPosition: { _, _ in (.success, frame.origin) },
            readSize: { _, _ in (.success, frame.size) },
            now: { time }, sleep: { time += $0 }, currentGeneration: { 1 })
        let poller = FrameReadbackPoller(generation: { 1 }, ioFactory: { _, _ in io })
        return positionFirst
            ? poller.applyWorkspaceReveal([(window, target)], positionFirstWindowIDs: [108863],
                                          usableFrame: portrait, gap: 8, generation: 1)
            : poller.applyLayout([(window, target)], usableFrame: portrait, gap: 8, generation: 1)
    }

    func testAPositionFirstReadbackShortOnTheOtherAxisIsUnsettled() throws {
        let result = orcaPass(readback: CGSize(width: 1096, height: 1429), positionFirst: true)

        guard case .rejected = result.verdict else { return XCTFail("\(result.verdict)") }
        XCTAssertEqual(result.conflicts.map(\.actual), [CGSize(width: 1096, height: 1429)],
                       "the pass still answers the conflict")
        let observation = try XCTUnwrap(result.observations.first)
        XCTAssertTrue(observation.widthConflict)
        XCTAssertFalse(observation.heightConflict)
        XCTAssertTrue(observation.positionFirst)
        XCTAssertTrue(observation.unsettled)
    }

    func testAPositionFirstReadbackThatTookTheOtherAxisIsSettled() throws {
        let result = orcaPass(readback: CGSize(width: 1096, height: 1874), positionFirst: true)

        let observation = try XCTUnwrap(result.observations.first)
        XCTAssertTrue(observation.widthConflict)
        XCTAssertTrue(observation.positionFirst)
        XCTAssertFalse(observation.unsettled)
    }

    func testAnInPlaceReadbackShortOnTheOtherAxisIsSettled() throws {
        let result = orcaPass(readback: CGSize(width: 1096, height: 1429), positionFirst: false)

        guard case .rejected = result.verdict else { return XCTFail("\(result.verdict)") }
        let observation = try XCTUnwrap(result.observations.first)
        XCTAssertTrue(observation.widthConflict)
        XCTAssertFalse(observation.positionFirst)
        XCTAssertFalse(observation.unsettled, "only a window moved before it was sized is held back")
    }

    func testAPositionFirstReadbackOverOnHeightAndShortOnWidthIsUnsettled() throws {
        let result = orcaPass(readback: CGSize(width: 900, height: 1906), positionFirst: true)

        let observation = try XCTUnwrap(result.observations.first)
        XCTAssertFalse(observation.widthConflict)
        XCTAssertTrue(observation.heightConflict)
        XCTAssertTrue(observation.unsettled)
    }

    // short means more than the 20 pt undershoot tolerance, the same strict
    // comparison the readback uses for on-target
    func testTheOtherAxisMustBeShortByMoreThanTheTolerance() throws {
        for (short, unsettled) in [(CGFloat(10), false), (20, false), (21, true)] {
            let result = orcaPass(readback: CGSize(width: 1096, height: 1874 - short), positionFirst: true)
            let observation = try XCTUnwrap(result.observations.first, "\(short)")
            XCTAssertEqual(observation.unsettled, unsettled, "\(short) pt short")
        }
    }

    // Outlook at 13:30:30: parked at 2544 wide, written 1268 on a reveal,
    // read back 2544 with its height on target. it had not resized yet
    private func outlookPass(readbackWidth: CGFloat, positionFirst: Bool) -> FrameReadbackPoller.Result {
        let window = makeWindow(id: 301)
        let target = CGRect(x: -2552, y: 38, width: 1268, height: 1394)
        let usable = CGRect(x: -2560, y: 30, width: 2560, height: 1410)
        let parked = CGRect(x: 2559, y: 1439, width: 2544, height: 1394)
        var frame = parked
        var time: TimeInterval = 0
        let io = FrameSizingIO(
            setMessagingTimeout: { _, _ in .success },
            writeSize: { _, size, _ in
                frame.size = CGSize(width: readbackWidth, height: size.height)
                return .success
            },
            writePosition: { _, position, _ in frame.origin = position; return .success },
            readPosition: { _, _ in (.success, frame.origin) },
            readSize: { _, _ in (.success, frame.size) },
            now: { time }, sleep: { time += $0 }, currentGeneration: { 1 })
        return FrameReadbackPoller(generation: { 1 }, ioFactory: { _, _ in io })
            .applyWorkspaceReveal([(window, target)], positionFirstWindowIDs: positionFirst ? [301] : [],
                                  usableFrame: usable, gap: 8, generation: 1,
                                  originalFrames: [301: parked])
    }

    func testAPositionFirstReadbackAtItsPreWriteSizeIsUnsettled() throws {
        let result = outlookPass(readbackWidth: 2544, positionFirst: true)

        guard case .rejected = result.verdict else { return XCTFail("\(result.verdict)") }
        let observation = try XCTUnwrap(result.observations.first)
        XCTAssertTrue(observation.widthConflict)
        XCTAssertFalse(observation.heightConflict)
        XCTAssertTrue(observation.unsettled)
    }

    func testAPositionFirstReadbackThatLeftItsPreWriteSizeIsSettled() throws {
        let result = outlookPass(readbackWidth: 1400, positionFirst: true)

        let observation = try XCTUnwrap(result.observations.first)
        XCTAssertTrue(observation.widthConflict)
        XCTAssertFalse(observation.unsettled, "it resized and stopped at its own floor")
    }

    func testASizeFirstReadbackAtItsPreWriteSizeIsSettled() throws {
        let result = outlookPass(readbackWidth: 2544, positionFirst: false)

        let observation = try XCTUnwrap(result.observations.first)
        XCTAssertTrue(observation.widthConflict)
        XCTAssertFalse(observation.unsettled, "only a window moved before it was sized is held back")
    }

    func testAPositionFirstReadbackOverOnBothAxesIsSettled() {
        // the parked Ghostty of issue #43 keeps teaching its own floor
        let window = makeWindow(id: 47)
        let app = Ghostty(parked)
        let result = FrameReadbackPoller(generation: { 1 }, ioFactory: { _, _ in app.io(screen: self.dellUsable) })
            .applyWorkspaceReveal([(window, bottomSlot)], positionFirstWindowIDs: [47],
                                usableFrame: dellUsable, gap: 8, generation: 1)

        XCTAssertEqual(result.observations.map(\.unsettled), [false])
    }

    // the floor this teaches is the width it stood at in the corner. the
    // observation carries that width so the engine can say so
    func testObservationCarriesThePreWriteSize() throws {
        let window = makeWindow(id: 45)
        let app = Ghostty(parked)
        let io = app.io(screen: dellUsable)

        let result = FrameReadbackPoller(generation: { 1 }, ioFactory: { _, _ in io })
            .applyWorkspaceReveal([(window, bottomSlot)], positionFirstWindowIDs: [45],
                                usableFrame: dellUsable, gap: 8, generation: 1,
                                originalFrames: [45: parked])

        XCTAssertEqual(result.observations.count, 1)
        let observation = try XCTUnwrap(result.observations.first)
        XCTAssertEqual(observation.preWriteSize?.width, 1708)
        XCTAssertEqual(observation.actual.width, 1708)
    }

    func testObservationFromAPassWithoutOriginalsHasNoPreWriteSize() {
        let window = makeWindow(id: 46)
        let target = CGRect(x: 0, y: 0, width: 300, height: 400)
        var time: TimeInterval = 0
        let io = FrameSizingIO(
            setMessagingTimeout: { _, _ in .success },
            writeSize: { _, _, _ in .success },
            writePosition: { _, _, _ in .success },
            readPosition: { _, _ in (.success, CGPoint.zero) },
            readSize: { _, _ in (.success, CGSize(width: 450, height: 400)) },
            now: { time }, sleep: { time += $0 }, currentGeneration: { 1 }
        )
        let result = FrameReadbackPoller(generation: { 1 }, ioFactory: { _, _ in io })
            .applyFinal([(window, target)],
                        usableFrame: CGRect(x: 0, y: 0, width: 1000, height: 800),
                        gap: 8, generation: 1)

        XCTAssertEqual(result.observations.count, 1)
        XCTAssertNil(result.observations.first?.preWriteSize)
    }

    func testKeptPreWriteAxesFlagsAWidthEqualToTheOldWidth() {
        let kept = FrameReadbackPoller.keptPreWriteAxes(
            before: CGSize(width: 1064, height: 933), actual: CGSize(width: 1064, height: 933),
            widthConflict: true, heightConflict: false)
        XCTAssertTrue(kept.width)
        XCTAssertFalse(kept.height)
    }

    func testKeptPreWriteAxesAllowsOnePoint() {
        let within = FrameReadbackPoller.keptPreWriteAxes(
            before: CGSize(width: 1064, height: 900), actual: CGSize(width: 1065, height: 901),
            widthConflict: true, heightConflict: true)
        XCTAssertTrue(within.width)
        XCTAssertTrue(within.height)
        let past = FrameReadbackPoller.keptPreWriteAxes(
            before: CGSize(width: 1064, height: 900), actual: CGSize(width: 1065.5, height: 898.5),
            widthConflict: true, heightConflict: true)
        XCTAssertFalse(past.width)
        XCTAssertFalse(past.height)
    }

    func testKeptPreWriteAxesIgnoresAnAxisWithNoConflict() {
        let kept = FrameReadbackPoller.keptPreWriteAxes(
            before: CGSize(width: 1064, height: 933), actual: CGSize(width: 1064, height: 933),
            widthConflict: false, heightConflict: false)
        XCTAssertFalse(kept.width)
        XCTAssertFalse(kept.height)
    }

    func testKeptPreWriteAxesNeedsAPreWriteSize() {
        let kept = FrameReadbackPoller.keptPreWriteAxes(
            before: nil, actual: CGSize(width: 1064, height: 933),
            widthConflict: true, heightConflict: true)
        XCTAssertFalse(kept.width)
        XCTAssertFalse(kept.height)
    }

    func testWorkspaceRevealStopsWhenSupersededWhilePositionSettles() {
        let window = makeWindow(id: 32)
        let target = CGRect(x: -1072, y: -88, width: 1064, height: 1874)
        var frame = CGRect(x: 3439, y: 1347, width: 1064, height: 900)
        var generation: UInt64 = 1
        var sizeWrites = 0
        var time: TimeInterval = 0
        let io = FrameSizingIO(
            setMessagingTimeout: { _, _ in .success },
            writeSize: { _, _, _ in sizeWrites += 1; return .success },
            writePosition: { _, position, _ in frame.origin = position; return .success },
            readPosition: { _, _ in (.success, frame.origin) },
            readSize: { _, _ in (.success, frame.size) },
            now: { time }, sleep: { time += $0; generation = 2 }, currentGeneration: { generation })

        let result = FrameReadbackPoller(generation: { generation }, ioFactory: { _, _ in io })
            .applyWorkspaceReveal([(window, target)], positionFirstWindowIDs: [32],
                                  usableFrame: target, gap: 8, generation: 1)

        XCTAssertEqual(result.verdict, .unknown(.superseded))
        XCTAssertEqual(sizeWrites, 0)
    }

    func testWorkspaceRevealPropagatesPositionSettleReadFailure() {
        let window = makeWindow(id: 33)
        let target = CGRect(x: -1072, y: -88, width: 1064, height: 1874)
        var sizeWrites = 0
        let io = FrameSizingIO(
            setMessagingTimeout: { _, _ in .success },
            writeSize: { _, _, _ in sizeWrites += 1; return .success },
            writePosition: { _, _, _ in .success },
            readPosition: { _, _ in (.cannotComplete, nil) },
            readSize: { _, _ in (.success, target.size) },
            now: { 0 }, sleep: { _ in }, currentGeneration: { 1 })

        let result = FrameReadbackPoller(generation: { 1 }, ioFactory: { _, _ in io })
            .applyWorkspaceReveal([(window, target)], positionFirstWindowIDs: [33],
                                  usableFrame: target, gap: 8, generation: 1)

        XCTAssertEqual(result.verdict, .unknown(.readFailed(33, .cannotComplete)))
        XCTAssertEqual(sizeWrites, 0)
    }

    func testOrdinaryLayoutKeepsExistingSizeFirstSequence() {
        let window = makeWindow(id: 34)
        let target = CGRect(x: 0, y: 0, width: 300, height: 400)
        var frame = target
        var writes: [String] = []
        let io = FrameSizingIO(
            setMessagingTimeout: { _, _ in .success },
            writeSize: { _, size, _ in writes.append("size"); frame.size = size; return .success },
            writePosition: { _, position, _ in writes.append("position"); frame.origin = position; return .success },
            readPosition: { _, _ in (.success, frame.origin) },
            readSize: { _, _ in (.success, frame.size) },
            now: { 0 }, sleep: { _ in }, currentGeneration: { 1 })

        let result = FrameReadbackPoller(generation: { 1 }, ioFactory: { _, _ in io })
            .applyLayout([(window, target)], usableFrame: target, gap: 8, generation: 1)

        XCTAssertEqual(result.verdict, .accepted)
        XCTAssertEqual(writes, ["size", "position", "size"])
    }

    func testEmptyLayoutStillHonorsSupersession() {
        let io = FrameSizingIO(
            setMessagingTimeout: { _, _ in .success },
            writeSize: { _, _, _ in .success },
            writePosition: { _, _, _ in .success },
            readPosition: { _, _ in (.success, .zero) },
            readSize: { _, _ in (.success, CGSize(width: 100, height: 100)) },
            now: { 0 }, sleep: { _ in }, currentGeneration: { 2 }
        )
        let result = FrameReadbackPoller(generation: { 2 }, ioFactory: { _, _ in io })
            .applyLayout([], usableFrame: .zero, gap: 8, generation: 1)
        XCTAssertEqual(result.verdict, .unknown(.superseded))
    }

    func testDuplicateCaptureInputsFailSafelyBeforeDictionaryConstruction() {
        let window = makeWindow(id: 38)
        let io = FrameSizingIO(
            setMessagingTimeout: { _, _ in .success },
            writeSize: { _, _, _ in .success },
            writePosition: { _, _, _ in .success },
            readPosition: { _, _ in (.success, .zero) },
            readSize: { _, _ in (.success, CGSize(width: 100, height: 100)) },
            now: { 0 }, sleep: { _ in }, currentGeneration: { 1 }
        )
        let result = FrameReadbackPoller(generation: { 1 }, ioFactory: { _, _ in io })
            .captureFrames([window, window], generation: 1)
        XCTAssertEqual(result.verdict, .unknown(.duplicateWindowID(38)))
    }

    func testDuplicateInputsRejectWithoutDictionaryTrapOrAXCalls() {
        let window = makeWindow(id: 39)
        var called = false
        let io = FrameSizingIO(
            setMessagingTimeout: { _, _ in called = true; return .success },
            writeSize: { _, _, _ in called = true; return .success },
            writePosition: { _, _, _ in called = true; return .success },
            readPosition: { _, _ in called = true; return (.success, .zero) },
            readSize: { _, _ in called = true; return (.success, CGSize(width: 100, height: 100)) },
            now: { 0 }, sleep: { _ in }, currentGeneration: { 1 }
        )
        let target = CGRect(x: 0, y: 0, width: 300, height: 400)
        let result = FrameReadbackPoller(generation: { 1 }, ioFactory: { _, _ in io })
            .applyLayout([(window, target), (window, target)],
                         usableFrame: CGRect(x: 0, y: 0, width: 1000, height: 800),
                         gap: 8, generation: 1)
        XCTAssertEqual(result.verdict, .rejected(.duplicateWindowID(39)))
        XCTAssertFalse(called)
    }

    func testUnknownReadbackDoesNotCacheOrProduceMinimumEvidence() {
        let window = makeWindow(id: 40)
        let original = CGRect(x: 20, y: 20, width: 600, height: 500)
        let target = CGRect(x: 0, y: 0, width: 300, height: 400)
        window.cachedFrame = original
        var reads = 0
        var time: TimeInterval = 0
        let io = FrameSizingIO(
            setMessagingTimeout: { _, _ in .success },
            writeSize: { _, _, _ in .success },
            writePosition: { _, _, _ in .success },
            readPosition: { _, _ in
                reads += 1
                return reads == 1 ? (.success, CGPoint.zero) : (.cannotComplete, nil)
            },
            readSize: { _, _ in (.success, CGSize(width: 450, height: 400)) },
            now: { time }, sleep: { time += $0 }, currentGeneration: { 1 }
        )
        let poller = FrameReadbackPoller(generation: { 1 }, ioFactory: { _, _ in io })
        let result = poller.applyLayout([(window, target)],
                                        usableFrame: CGRect(x: 0, y: 0, width: 1000, height: 800),
                                        gap: 8, generation: 1)
        XCTAssertEqual(result.verdict, .unknown(.readFailed(40, .cannotComplete)))
        XCTAssertTrue(result.conflicts.isEmpty)
        XCTAssertTrue(result.observations.isEmpty)
        XCTAssertTrue(result.accepted.isEmpty)
        XCTAssertNil(window.cachedFrame)
    }

    func testFinalPassReturnsVerifiedRejection() {
        let window = makeWindow(id: 41)
        let target = CGRect(x: 0, y: 0, width: 300, height: 400)
        var time: TimeInterval = 0
        let io = FrameSizingIO(
            setMessagingTimeout: { _, _ in .success },
            writeSize: { _, _, _ in .success },
            writePosition: { _, _, _ in .success },
            readPosition: { _, _ in (.success, CGPoint.zero) },
            readSize: { _, _ in (.success, CGSize(width: 450, height: 400)) },
            now: { time }, sleep: { time += $0 }, currentGeneration: { 1 }
        )
        let result = FrameReadbackPoller(generation: { 1 }, ioFactory: { _, _ in io })
            .applyFinal([(window, target)],
                        usableFrame: CGRect(x: 0, y: 0, width: 1000, height: 800),
                        gap: 8, generation: 1)
        XCTAssertEqual(result.verdict, .rejected(.geometryMismatch(41)))
        XCTAssertEqual(result.conflicts.count, 1)
    }

    func testCellRoundedOvershootAcceptsAndTeachesNoMinimum() {
        let window = makeWindow(id: 43)
        let target = CGRect(x: 20, y: 20, width: 3424, height: 1301)
        let rounded = CGRect(x: 20, y: 20, width: 3425, height: 1309)
        var time: TimeInterval = 0
        let io = FrameSizingIO(
            setMessagingTimeout: { _, _ in .success },
            writeSize: { _, _, _ in .success },
            writePosition: { _, _, _ in .success },
            readPosition: { _, _ in (.success, rounded.origin) },
            readSize: { _, _ in (.success, rounded.size) },
            now: { time }, sleep: { time += $0 }, currentGeneration: { 1 }
        )
        let result = FrameReadbackPoller(generation: { 1 }, ioFactory: { _, _ in io })
            .applyLayout([(window, target)],
                         usableFrame: CGRect(x: 0, y: 0, width: 3600, height: 1400),
                         gap: 8, generation: 1)
        XCTAssertEqual(result.verdict, .accepted)
        XCTAssertTrue(result.conflicts.isEmpty)
        XCTAssertTrue(result.observations.isEmpty)
        XCTAssertEqual(result.accepted.count, 1)
        XCTAssertNil(window.observedMinSize)
    }

    func testRejectedLayoutBlamesTheOversizedWindowNotTheRoundedOne() {
        let rounded = makeWindow(id: 44)
        let oversized = makeWindow(id: 45)
        let roundedTarget = CGRect(x: 0, y: 0, width: 500, height: 800)
        let oversizedTarget = CGRect(x: 508, y: 0, width: 492, height: 800)
        let actual: [CGWindowID: CGRect] = [
            44: CGRect(x: 0, y: 0, width: 508, height: 800),
            45: CGRect(x: 508, y: 0, width: 600, height: 800)
        ]
        var time: TimeInterval = 0
        let io = FrameSizingIO(
            setMessagingTimeout: { _, _ in .success },
            writeSize: { _, _, _ in .success },
            writePosition: { _, _, _ in .success },
            readPosition: { id, _ in (.success, actual[id]?.origin) },
            readSize: { id, _ in (.success, actual[id]?.size) },
            now: { time }, sleep: { time += $0 }, currentGeneration: { 1 }
        )
        let result = FrameReadbackPoller(generation: { 1 }, ioFactory: { _, _ in io })
            .applyLayout([(rounded, roundedTarget), (oversized, oversizedTarget)],
                         usableFrame: CGRect(x: 0, y: 0, width: 1200, height: 800),
                         gap: 8, generation: 1)
        XCTAssertEqual(result.verdict, .rejected(.geometryMismatch(45)))
        XCTAssertEqual(result.conflicts.map { $0.window.windowID }, [45])
        XCTAssertEqual(result.observations.map { $0.window.windowID }, [45])
    }

    func testSupersededReadbackPreservesNewerCachedFrame() {
        let window = makeWindow(id: 42)
        let target = CGRect(x: 0, y: 0, width: 300, height: 400)
        let newer = CGRect(x: 500, y: 0, width: 500, height: 800)
        window.cachedFrame = target
        var generation: UInt64 = 1
        let io = FrameSizingIO(
            setMessagingTimeout: { _, _ in .success },
            writeSize: { _, _, _ in .success },
            writePosition: { _, _, _ in .success },
            readPosition: { _, _ in
                window.cachedFrame = newer
                generation = 2
                return (.success, target.origin)
            },
            readSize: { _, _ in (.success, target.size) },
            now: { 0 }, sleep: { _ in }, currentGeneration: { generation }
        )
        let result = FrameReadbackPoller(generation: { generation }, ioFactory: { _, _ in io })
            .applyLayout([(window, target)],
                         usableFrame: CGRect(x: 0, y: 0, width: 1000, height: 800),
                         gap: 8, generation: 1)
        XCTAssertEqual(result.verdict, .unknown(.superseded))
        XCTAssertEqual(window.cachedFrame, newer)
    }

    func testEachEntryPointReportsItsPhase() {
        let window = makeWindow(id: 50)
        let target = CGRect(x: 0, y: 0, width: 300, height: 400)
        var time: TimeInterval = 0
        let io = FrameSizingIO(
            setMessagingTimeout: { _, _ in .success },
            writeSize: { _, _, _ in .success },
            writePosition: { _, _, _ in .success },
            readPosition: { _, _ in (.success, target.origin) },
            readSize: { _, _ in (.success, target.size) },
            now: { time }, sleep: { time += $0 }, currentGeneration: { 1 }
        )
        let poller = FrameReadbackPoller(generation: { 1 }, ioFactory: { _, _ in io })
        let usable = CGRect(x: 0, y: 0, width: 1000, height: 800)

        XCTAssertEqual(poller.applyLayout([(window, target)], usableFrame: usable,
                                          gap: 8, generation: 1).progress.phase, .candidate)
        XCTAssertEqual(poller.applyFinal([(window, target)], usableFrame: usable,
                                         gap: 8, generation: 1).progress.phase, .adjusted)
        XCTAssertEqual(poller.applyRestoration([(window, target)], usableFrame: usable,
                                               gap: 8, generation: 1).progress.phase, .restoration)
    }

    func testClassifiedResultCarriesWriteProgress() {
        let window = makeWindow(id: 51)
        let target = CGRect(x: 0, y: 0, width: 300, height: 400)
        let oversized = CGRect(x: 0, y: 0, width: 600, height: 400)
        var time: TimeInterval = 0
        let io = FrameSizingIO(
            setMessagingTimeout: { _, _ in .success },
            writeSize: { _, _, _ in .success },
            writePosition: { _, _, _ in .success },
            readPosition: { _, _ in (.success, oversized.origin) },
            readSize: { _, _ in (.success, oversized.size) },
            now: { time }, sleep: { time += $0 }, currentGeneration: { 1 }
        )
        let result = FrameReadbackPoller(generation: { 1 }, ioFactory: { _, _ in io })
            .applyLayout([(window, target)],
                         usableFrame: CGRect(x: 0, y: 0, width: 1000, height: 800),
                         gap: 8, generation: 1)

        XCTAssertEqual(result.verdict, .rejected(.geometryMismatch(51)))
        XCTAssertEqual(result.progress.targetIDs, [51])
        XCTAssertEqual(result.progress.possiblyWritten, [51])
        XCTAssertEqual(result.progress.writesCompleted, [51])
        XCTAssertTrue(result.progress.readbackComplete)
        XCTAssertEqual(result.observations.count, 1)
    }

    func testSupersededEntryStillNamesItsPhaseAndTargets() {
        let window = makeWindow(id: 52)
        let io = FrameSizingIO(
            setMessagingTimeout: { _, _ in .success },
            writeSize: { _, _, _ in .success },
            writePosition: { _, _, _ in .success },
            readPosition: { _, _ in (.success, .zero) },
            readSize: { _, _ in (.success, CGSize(width: 100, height: 100)) },
            now: { 0 }, sleep: { _ in }, currentGeneration: { 9 }
        )
        let result = FrameReadbackPoller(generation: { 9 }, ioFactory: { _, _ in io })
            .applyRestoration([(window, CGRect(x: 0, y: 0, width: 100, height: 100))],
                              usableFrame: CGRect(x: 0, y: 0, width: 500, height: 500),
                              gap: 8, generation: 3)

        XCTAssertEqual(result.verdict, .unknown(.superseded))
        XCTAssertEqual(result.progress.phase, .restoration)
        XCTAssertEqual(result.progress.generation, 3)
        XCTAssertEqual(result.progress.targetIDs, [52])
        XCTAssertTrue(result.progress.possiblyWritten.isEmpty)
    }

    func testOversizeAtTheWrongOriginTeachesNoMinimum() {
        let window = makeWindow(id: 60)
        let target = CGRect(x: 0, y: 0, width: 300, height: 400)
        // the app never moved: it is still where it was, at the size it was
        let stale = CGRect(x: 400, y: 120, width: 600, height: 500)
        var time: TimeInterval = 0
        let io = FrameSizingIO(
            setMessagingTimeout: { _, _ in .success },
            writeSize: { _, _, _ in .success },
            writePosition: { _, _, _ in .success },
            readPosition: { _, _ in (.success, stale.origin) },
            readSize: { _, _ in (.success, stale.size) },
            now: { time }, sleep: { time += $0 }, currentGeneration: { 1 }
        )
        let result = FrameReadbackPoller(generation: { 1 }, ioFactory: { _, _ in io })
            .applyLayout([(window, target)],
                         usableFrame: CGRect(x: 0, y: 0, width: 1000, height: 800),
                         gap: 8, generation: 1)

        XCTAssertEqual(result.verdict, .rejected(.geometryMismatch(60)))
        XCTAssertTrue(result.conflicts.isEmpty, "stale geometry must not trigger an adjusted write")
        XCTAssertTrue(result.observations.isEmpty)
    }

    func testWrongOriginWindowDoesNotBlockAGoodNeighboursEvidence() {
        let stranded = makeWindow(id: 61)
        let oversized = makeWindow(id: 62)
        let strandedTarget = CGRect(x: 0, y: 0, width: 500, height: 800)
        let oversizedTarget = CGRect(x: 508, y: 0, width: 492, height: 800)
        let actual: [CGWindowID: CGRect] = [
            // never moved: wrong origin and a size that means nothing
            61: CGRect(x: 0, y: 50, width: 560, height: 700),
            // moved, settled, and refused to be this narrow
            62: CGRect(x: 508, y: 0, width: 600, height: 800)
        ]
        var time: TimeInterval = 0
        let io = FrameSizingIO(
            setMessagingTimeout: { _, _ in .success },
            writeSize: { _, _, _ in .success },
            writePosition: { _, _, _ in .success },
            readPosition: { id, _ in (.success, actual[id]?.origin) },
            readSize: { id, _ in (.success, actual[id]?.size) },
            now: { time }, sleep: { time += $0 }, currentGeneration: { 1 }
        )
        let result = FrameReadbackPoller(generation: { 1 }, ioFactory: { _, _ in io })
            .applyLayout([(stranded, strandedTarget), (oversized, oversizedTarget)],
                         usableFrame: CGRect(x: 0, y: 0, width: 1200, height: 800),
                         gap: 8, generation: 1)

        XCTAssertEqual(result.verdict, .rejected(.geometryMismatch(61)))
        XCTAssertEqual(result.observations.map { $0.window.windowID }, [62])
        XCTAssertEqual(result.conflicts.map { $0.window.windowID }, [62])
    }

    func testOvershootIsLearnedOnlyPastTheRoundingBoundary() {
        func observations(actualWidth: CGFloat) -> [FrameReadbackPoller.Observation] {
            let window = makeWindow(id: 63)
            let target = CGRect(x: 0, y: 0, width: 300, height: 400)
            let actual = CGRect(x: 0, y: 0, width: actualWidth, height: 400)
            var time: TimeInterval = 0
            let io = FrameSizingIO(
                setMessagingTimeout: { _, _ in .success },
                writeSize: { _, _, _ in .success },
                writePosition: { _, _, _ in .success },
                readPosition: { _, _ in (.success, actual.origin) },
                readSize: { _, _ in (.success, actual.size) },
                now: { time }, sleep: { time += $0 }, currentGeneration: { 1 }
            )
            return FrameReadbackPoller(generation: { 1 }, ioFactory: { _, _ in io })
                .applyLayout([(window, target)],
                             usableFrame: CGRect(x: 0, y: 0, width: 1000, height: 800),
                             gap: 8, generation: 1).observations
        }

        XCTAssertTrue(observations(actualWidth: 320).isEmpty)
        XCTAssertEqual(observations(actualWidth: 321).count, 1)
    }

    func testAggregateRejectionOnRoundedFramesTeachesNoMinimum() {
        let rounded = makeWindow(id: 66)
        let neighbour = makeWindow(id: 67)
        let roundedTarget = CGRect(x: 0, y: 0, width: 500, height: 800)
        let neighbourTarget = CGRect(x: 508, y: 0, width: 492, height: 800)
        // 16 pt of cell rounding: inside the per-window allowance, through
        // the 8 pt gap and 8 pt into the neighbour
        let actual: [CGWindowID: CGRect] = [
            66: CGRect(x: 0, y: 0, width: 516, height: 800),
            67: neighbourTarget
        ]
        var time: TimeInterval = 0
        let io = FrameSizingIO(
            setMessagingTimeout: { _, _ in .success },
            writeSize: { _, _, _ in .success },
            writePosition: { _, _, _ in .success },
            readPosition: { id, _ in (.success, actual[id]?.origin) },
            readSize: { id, _ in (.success, actual[id]?.size) },
            now: { time }, sleep: { time += $0 }, currentGeneration: { 1 }
        )
        let result = FrameReadbackPoller(generation: { 1 }, ioFactory: { _, _ in io })
            .applyLayout([(rounded, roundedTarget), (neighbour, neighbourTarget)],
                         usableFrame: CGRect(x: 0, y: 0, width: 1200, height: 800),
                         gap: 8, generation: 1)

        XCTAssertEqual(result.verdict, .rejected(.overlap(66, 67)))
        // the rounding gets the adjusted pass, with room for the cell it
        // grew by, instead of a rollback on every retile
        XCTAssertEqual(result.conflicts.map(\.window.windowID), [66])
        XCTAssertTrue(result.observations.isEmpty, "but no window here refused its own size")
        XCTAssertTrue(result.accepted.isEmpty, "a rejected layout accepts nothing")
    }

    func testRestorationReadbackIsNeverLearningEvidence() {
        let window = makeWindow(id: 64)
        // the original frame we are rolling back to, answered oversized
        let target = CGRect(x: 0, y: 0, width: 300, height: 400)
        let actual = CGRect(x: 0, y: 0, width: 600, height: 400)
        var time: TimeInterval = 0
        let io = FrameSizingIO(
            setMessagingTimeout: { _, _ in .success },
            writeSize: { _, _, _ in .success },
            writePosition: { _, _, _ in .success },
            readPosition: { _, _ in (.success, actual.origin) },
            readSize: { _, _ in (.success, actual.size) },
            now: { time }, sleep: { time += $0 }, currentGeneration: { 1 }
        )
        let result = FrameReadbackPoller(generation: { 1 }, ioFactory: { _, _ in io })
            .applyRestoration([(window, target)],
                              usableFrame: CGRect(x: 0, y: 0, width: 1000, height: 800),
                              gap: 8, generation: 1)

        XCTAssertEqual(result.verdict, .rejected(.geometryMismatch(64)))
        XCTAssertTrue(result.conflicts.isEmpty)
        XCTAssertTrue(result.observations.isEmpty)
        XCTAssertTrue(result.accepted.isEmpty)
    }

    /// an accept is what lowers a remembered floor and the app's hint, so a
    /// readback that never settles must not produce one
    func testAnUnstableReadbackAcceptsNothing() {
        let window = makeWindow(id: 67)
        let target = CGRect(x: 0, y: 0, width: 300, height: 400)
        var reads = 0
        var time: TimeInterval = 0
        let io = FrameSizingIO(
            setMessagingTimeout: { _, _ in .success },
            writeSize: { _, _, _ in .success },
            writePosition: { _, _, _ in .success },
            readPosition: { _, _ in (.success, CGPoint.zero) },
            readSize: { _, _ in
                reads += 1
                return (.success, CGSize(width: reads.isMultiple(of: 2) ? 300 : 340, height: 400))
            },
            now: { time }, sleep: { time += $0 }, currentGeneration: { 1 }
        )
        let result = FrameReadbackPoller(generation: { 1 }, ioFactory: { _, _ in io })
            .applyLayout([(window, target)],
                         usableFrame: CGRect(x: 0, y: 0, width: 1000, height: 800),
                         gap: 8, generation: 1)

        XCTAssertNotEqual(result.verdict, .accepted)
        XCTAssertFalse(result.progress.readbackStable)
        XCTAssertTrue(result.accepted.isEmpty)
        XCTAssertTrue(result.observations.isEmpty)
    }

    func testIOFailureAfterPartialSamplesTeachesNothing() {
        let oversized = makeWindow(id: 65)
        let unreadable = makeWindow(id: 66)
        let oversizedTarget = CGRect(x: 0, y: 0, width: 300, height: 400)
        let unreadableTarget = CGRect(x: 508, y: 0, width: 300, height: 400)
        var time: TimeInterval = 0
        let io = FrameSizingIO(
            setMessagingTimeout: { _, _ in .success },
            writeSize: { _, _, _ in .success },
            writePosition: { _, _, _ in .success },
            readPosition: { id, _ in
                id == 65 ? (.success, CGPoint.zero) : (.cannotComplete, nil)
            },
            readSize: { _, _ in (.success, CGSize(width: 600, height: 400)) },
            now: { time }, sleep: { time += $0 }, currentGeneration: { 1 }
        )
        let result = FrameReadbackPoller(generation: { 1 }, ioFactory: { _, _ in io })
            .applyLayout([(oversized, oversizedTarget), (unreadable, unreadableTarget)],
                         usableFrame: CGRect(x: 0, y: 0, width: 1000, height: 800),
                         gap: 8, generation: 1)

        XCTAssertEqual(result.verdict, .unknown(.readFailed(66, .cannotComplete)))
        XCTAssertEqual(result.actualFrames.count, 1, "the first window did read back")
        XCTAssertTrue(result.observations.isEmpty)
    }

    func testLearningRefusalNamesTheGuardThatStoppedIt() {
        let target = CGRect(x: 0, y: 0, width: 300, height: 400)
        let onTarget = CGRect(x: 0, y: 0, width: 600, height: 400)
        let complete = FrameSizingAttempt.Progress(
            phase: .candidate, generation: 1, targetIDs: [90],
            possiblyWritten: [90], writesCompleted: [90],
            readbackComplete: true, readbackStable: true
        )
        func refusal(verdict: FrameSizingAttempt.Verdict = .rejected(.geometryMismatch(90)),
                     progress: FrameSizingAttempt.Progress = complete,
                     actual: CGRect = onTarget) -> FrameReadbackPoller.LearningRefusal? {
            FrameReadbackPoller.learningRefusal(windowID: 90, target: target, actual: actual,
                                                verdict: verdict, progress: progress,
                                                positionTolerance: 1)
        }

        XCTAssertNil(refusal())
        XCTAssertEqual(refusal(verdict: .accepted), .notRejected)
        XCTAssertEqual(refusal(verdict: .unknown(.attemptsExhausted)), .notRejected)
        XCTAssertEqual(refusal(verdict: .rejected(.writeFailed(90, .cannotComplete))), .ioFailure)
        XCTAssertEqual(refusal(verdict: .rejected(.cleanupFailed(90, primary: nil,
                                                                error: .cannotComplete))), .ioFailure)
        // another window's aggregate failure does not silence this one
        XCTAssertNil(refusal(verdict: .rejected(.overlap(91, 92))))
        XCTAssertNil(refusal(verdict: .rejected(.geometryMismatch(91))))

        var restoration = complete
        restoration.phase = .restoration
        XCTAssertEqual(refusal(progress: restoration), .restorationPhase)

        var unwritten = complete
        unwritten.writesCompleted = []
        XCTAssertEqual(refusal(progress: unwritten), .writesIncomplete)

        var partial = complete
        partial.readbackComplete = false
        XCTAssertEqual(refusal(progress: partial), .readbackIncomplete)

        var unstable = complete
        unstable.readbackStable = false
        XCTAssertEqual(refusal(progress: unstable), .readbackIncomplete)

        XCTAssertEqual(refusal(actual: onTarget.offsetBy(dx: 2, dy: 0)), .originMismatch)
        XCTAssertEqual(refusal(actual: onTarget.offsetBy(dx: 0, dy: 2)), .originMismatch)
        XCTAssertNil(refusal(actual: onTarget.offsetBy(dx: 1, dy: 1)))
    }

    func testAnEmptyAttemptCannotSatisfyTheLearningGuards() {
        // an attempt with no targets reports a complete, stable readback of
        // nothing. no window is in writesCompleted, so nothing can learn.
        let empty = FrameSizingAttempt.Progress(phase: .candidate, generation: 1,
                                                readbackComplete: true, readbackStable: true)
        XCTAssertEqual(FrameReadbackPoller.learningRefusal(
            windowID: 90, target: CGRect(x: 0, y: 0, width: 300, height: 400),
            actual: CGRect(x: 0, y: 0, width: 600, height: 400),
            verdict: .rejected(.geometryMismatch(90)), progress: empty,
            positionTolerance: 1
        ), .writesIncomplete)
    }

    func testAxisNamingCoversBothSingleAndDoubleConflicts() {
        XCTAssertEqual(FrameReadbackPoller.axis(width: true, height: true), "width+height")
        XCTAssertEqual(FrameReadbackPoller.axis(width: true, height: false), "width")
        XCTAssertEqual(FrameReadbackPoller.axis(width: false, height: true), "height")
        XCTAssertEqual(FrameReadbackPoller.axis(width: false, height: false), "none")
    }
}

final class FrameReadbackPollerInPlaceTests: XCTestCase {
    private struct Desk {
        let a = makeWindow(id: 41)
        let b = makeWindow(id: 42)
        let left = CGRect(x: 8, y: 8, width: 492, height: 784)
        let right = CGRect(x: 508, y: 8, width: 492, height: 784)
        let usable = CGRect(x: 0, y: 0, width: 1008, height: 800)
        var frames: [CGWindowID: CGRect] { [41: left, 42: right] }
    }

    private func io(_ desk: Desk, operations: @escaping (String) -> Void,
                    time: @escaping () -> TimeInterval, sleep: @escaping (TimeInterval) -> Void) -> FrameSizingIO {
        let frames = desk.frames
        return FrameSizingIO(
            setMessagingTimeout: { _, _ in operations("timeout"); return .success },
            writeSize: { _, _, _ in operations("size"); return .success },
            writePosition: { _, _, _ in operations("position"); return .success },
            readPosition: { id, _ in operations("read"); return (.success, frames[id]?.origin) },
            readSize: { id, _ in operations("read"); return (.success, frames[id]?.size) },
            now: time, sleep: sleep, currentGeneration: { 1 })
    }

    /// the retile's first pass hands the poller the frames the engine just
    /// captured; a layout every window already stands on is accepted from
    /// them, and it publishes like a written one
    func testALayoutAlreadyInPlaceIsAcceptedFromTheCaptureWithoutAWrite() {
        let desk = Desk()
        var operations: [String] = []
        var time: TimeInterval = 0
        let poller = FrameReadbackPoller(generation: { 1 }, ioFactory: { [desk] _, _ in
            self.io(desk, operations: { operations.append($0) }, time: { time }, sleep: { time += $0 })
        })

        let result = poller.applyLayout([(desk.a, desk.left), (desk.b, desk.right)],
                                        usableFrame: desk.usable, gap: 8, generation: 1,
                                        originalFrames: desk.frames)

        XCTAssertEqual(result.verdict, .accepted)
        XCTAssertFalse(operations.contains("size") || operations.contains("position"), "\(operations)")
        XCTAssertEqual(operations.filter { $0 == "read" }.count, 4, "a second read of both windows")
        XCTAssertEqual(time, 0, "no settle")
        XCTAssertTrue(result.progress.verifiedInPlace)
        XCTAssertTrue(FrameSizingProgressReport(candidate: result.progress).candidateVerified)
        XCTAssertEqual(desk.a.cachedFrame, desk.left, "nothing moved, so the cache stands")
    }

    /// two stable reads, as for a written frame: a window that moved
    /// between the capture and the second read is written
    func testASecondReadThatDiffersWritesInstead() {
        let desk = Desk()
        var operations: [String] = []
        var time: TimeInterval = 0
        let moved = desk.left.offsetBy(dx: 40, dy: 0)
        let io = FrameSizingIO(
            setMessagingTimeout: { _, _ in .success },
            writeSize: { _, _, _ in operations.append("size"); return .success },
            writePosition: { _, _, _ in operations.append("position"); return .success },
            // the capture handed over says 41 stands on its slot; the second
            // read, the first through this io, finds it elsewhere
            readPosition: { id, _ in (.success, id == 41 ? moved.origin : desk.frames[id]?.origin) },
            readSize: { id, _ in (.success, desk.frames[id]?.size) },
            now: { time }, sleep: { time += $0 }, currentGeneration: { 1 })
        let poller = FrameReadbackPoller(generation: { 1 }, ioFactory: { _, _ in io })

        let result = poller.applyLayout([(desk.a, desk.left), (desk.b, desk.right)],
                                        usableFrame: desk.usable, gap: 8, generation: 1,
                                        originalFrames: desk.frames)

        XCTAssertFalse(result.progress.verifiedInPlace)
        XCTAssertTrue(operations.contains("size"), "the ordinary pass ran: \(operations)")
    }

    /// in place is all or nothing: one window off its slot runs the
    /// ordinary pass, and that pass writes every window, the one already
    /// standing on its slot too
    func testOneWindowOffItsTargetWritesEveryWindow() {
        let desk = Desk()
        var frames = desk.frames
        frames[42] = CGRect(x: 508, y: 8, width: 400, height: 784)
        let originals = frames
        var sized: Set<CGWindowID> = []
        var time: TimeInterval = 0
        let io = FrameSizingIO(
            setMessagingTimeout: { _, _ in .success },
            writeSize: { id, size, _ in sized.insert(id); frames[id]?.size = size; return .success },
            writePosition: { id, position, _ in frames[id]?.origin = position; return .success },
            readPosition: { id, _ in (.success, frames[id]?.origin) },
            readSize: { id, _ in (.success, frames[id]?.size) },
            now: { time }, sleep: { time += $0 }, currentGeneration: { 1 })
        let poller = FrameReadbackPoller(generation: { 1 }, ioFactory: { _, _ in io })

        let result = poller.applyLayout([(desk.a, desk.left), (desk.b, desk.right)],
                                        usableFrame: desk.usable, gap: 8, generation: 1,
                                        originalFrames: originals)

        XCTAssertEqual(result.verdict, .accepted)
        XCTAssertFalse(result.progress.verifiedInPlace)
        XCTAssertEqual(sized, [41, 42], "one pass, every target written")
        XCTAssertEqual(result.progress.writesCompleted, [41, 42])
    }

    func testWithoutTheOriginalsThePassWrites() {
        let desk = Desk()
        var operations: [String] = []
        var time: TimeInterval = 0
        let poller = FrameReadbackPoller(generation: { 1 }, ioFactory: { [desk] _, _ in
            self.io(desk, operations: { operations.append($0) }, time: { time }, sleep: { time += $0 })
        })

        let result = poller.applyLayout([(desk.a, desk.left), (desk.b, desk.right)],
                                        usableFrame: desk.usable, gap: 8, generation: 1)

        XCTAssertEqual(result.verdict, .accepted)
        XCTAssertTrue(operations.contains("size"))
        XCTAssertFalse(result.progress.verifiedInPlace)
    }
}

final class FrameReadbackPollerBudgetTests: XCTestCase {
    /// one deadline covered every setter and every sample of the whole key,
    /// so eight healthy windows ran out of it on plain IPC latency
    func testTheDeadlineGrowsWithTheNumberOfTargets() {
        let base = FrameSizingConfiguration()
        XCTAssertEqual(FrameReadbackPoller.scaled(base, for: 3).deadline, base.deadline)
        let eight = FrameReadbackPoller.scaled(base, for: 8)
        XCTAssertEqual(eight.deadline, base.deadline + 5 * FrameReadbackPoller.perWindowBudget, accuracy: 0.0001)
        XCTAssertGreaterThanOrEqual(Double(eight.maximumAttempts) * eight.pollInterval, eight.deadline)
    }

    /// a reveal of two parked windows spent the base deadline in its write
    /// phase with both position settles succeeding, and timed out before a
    /// single readback
    func testTheDeadlineGrowsWithEveryPositionFirstTarget() {
        let base = FrameSizingConfiguration()
        let reveal = FrameReadbackPoller.scaled(base, for: 3, positionFirst: 2)
        XCTAssertEqual(reveal.deadline, base.deadline + 2 * base.positionSettleBudget, accuracy: 0.0001)
        XCTAssertGreaterThanOrEqual(Double(reveal.maximumAttempts) * reveal.pollInterval, reveal.deadline)
        XCTAssertEqual(FrameReadbackPoller.scaled(base, for: 3, positionFirst: 0).deadline, base.deadline)
    }

    /// what is left of the attempt's whole budget caps every growth a pass
    /// may ask for: the per-target term, the scale-change budget and the
    /// timeout recovery's budget
    func testARemainingBudgetCapsEveryGrowth() {
        let poller = FrameReadbackPoller(generation: { 1 }, ioFactory: { _, _ in
            FrameSizingIO(setMessagingTimeout: { _, _ in .success },
                          writeSize: { _, _, _ in .success }, writePosition: { _, _, _ in .success },
                          readPosition: { _, _ in (.success, nil) }, readSize: { _, _ in (.success, nil) },
                          now: { 0 }, sleep: { _ in }, currentGeneration: { 1 })
        })
        XCTAssertEqual(poller.withRemainingBudget(0.2).deadline, 0.2, accuracy: 0.0001)
        XCTAssertEqual(poller.withRemainingBudget(5).deadline, poller.deadline, accuracy: 0.0001,
                       "a budget larger than the deadline changes nothing")
        var base = FrameSizingConfiguration()
        base.deadlineCap = 0.5
        XCTAssertEqual(FrameReadbackPoller.scaled(base, for: 8, positionFirst: 3).deadline, 0.5, accuracy: 0.0001)
        XCTAssertEqual(base.withScaleChangeBudget.deadline, 0.5, accuracy: 0.0001)
        XCTAssertEqual(base.withTimeoutRecoveryBudget.deadline, 0.5, accuracy: 0.0001)
    }

    /// the cap each settle may spend is what was budgeted for it, not a
    /// third of the grown deadline: three settles at a third each would
    /// leave nothing for the size writes and the readback
    func testASettleKeepsTheCapItWasBudgetedFor() {
        let base = FrameSizingConfiguration()
        let reveal = FrameReadbackPoller.scaled(base, for: 3, positionFirst: 3)
        XCTAssertEqual(reveal.positionSettleBudget, base.positionSettleBudget, accuracy: 0.0001)
        XCTAssertLessThan(3 * reveal.positionSettleBudget, reveal.deadline)
        XCTAssertEqual(FrameReadbackPoller.scaled(base, for: 3).positionSettleBudget, base.deadline / 3,
                       accuracy: 0.0001, "unscaled: the documented third")
        XCTAssertEqual(base.withScaleChangeBudget.positionSettleBudget,
                       base.withScaleChangeBudget.deadline / 3, accuracy: 0.0001,
                       "the scale-change budget still grows the cap")
    }

    /// Raycast Settings: moved, took the height, stayed at the 960 it had
    func testAWindowThatKeepsItsOwnWidthIsFixedOnWidth() {
        XCTAssertEqual(FrameReadbackPoller.fixedAxis(
            original: CGSize(width: 960, height: 934), target: CGSize(width: 1708, height: 1395),
            actual: CGSize(width: 960, height: 1395), tolerance: 20), .width)
    }

    /// the Screen Sharing case: aspect-locked, and already as wide as its slot
    func testAKeptHeightWithTheWidthAlreadyOnTargetIsUnproven() {
        let original = CGRect(x: 1295, y: 227, width: 848, height: 529)
        let target = CGRect(x: 2582, y: 38, width: 850, height: 1300)
        let actual = CGRect(x: 2582, y: 38, width: 850, height: 530)
        XCTAssertNil(FrameReadbackPoller.fixedAxis(original: original.size, target: target.size,
                                                   actual: actual.size, tolerance: 20))
        XCTAssertEqual(FrameReadbackPoller.unprovenFixedAxis(original: original, target: target,
                                                             actual: actual, tolerance: 20), .height)
    }

    func testUnprovenNeedsAMoveAndAKeptLength() {
        let original = CGRect(x: 100, y: 100, width: 850, height: 530)
        let stayed = CGRect(x: 100, y: 100, width: 850, height: 530)
        XCTAssertNil(FrameReadbackPoller.unprovenFixedAxis(
            original: original, target: CGRect(x: 100, y: 100, width: 850, height: 1300),
            actual: stayed, tolerance: 20), "no move, so no sign the app is answering")
        XCTAssertNil(FrameReadbackPoller.unprovenFixedAxis(
            original: original, target: CGRect(x: 500, y: 38, width: 850, height: 1300),
            actual: CGRect(x: 500, y: 38, width: 850, height: 900), tolerance: 20),
            "it grew, so it is catching up or stopping short, not keeping its length")
    }

    func testShortfallsThatAreNotAKeptLengthAreNotFixed() {
        // the portrait Terminal stops short wherever it is asked, not at its old height
        XCTAssertNil(FrameReadbackPoller.fixedAxis(
            original: CGSize(width: 800, height: 600), target: CGSize(width: 800, height: 1500),
            actual: CGSize(width: 800, height: 1160), tolerance: 20))
        // nothing moved on the other axis: no proof the app took the write at all
        XCTAssertNil(FrameReadbackPoller.fixedAxis(
            original: CGSize(width: 960, height: 1395), target: CGSize(width: 1708, height: 1395),
            actual: CGSize(width: 960, height: 1395), tolerance: 20))
        // still catching up on the other axis
        XCTAssertNil(FrameReadbackPoller.fixedAxis(
            original: CGSize(width: 960, height: 934), target: CGSize(width: 1708, height: 1395),
            actual: CGSize(width: 960, height: 1100), tolerance: 20))
        // a min-size window is larger, not shorter
        XCTAssertNil(FrameReadbackPoller.fixedAxis(
            original: CGSize(width: 1200, height: 934), target: CGSize(width: 900, height: 1395),
            actual: CGSize(width: 1200, height: 1395), tolerance: 20))
    }

    // MARK: capture budget and per-window mismatch settle

    func testACaptureOfEightSlowButAnsweringWindowsFitsItsBudget() {
        let windows = (1...8).map { makeWindow(id: CGWindowID(700 + $0)) }
        let app = LaggingSizeApp(frames: Dictionary(uniqueKeysWithValues: windows.enumerated().map {
            ($0.element.windowID, CGRect(x: CGFloat($0.offset) * 100, y: 0, width: 90, height: 400))
        }))
        app.readCost = 0.025

        let captured = FrameReadbackPoller(generation: { 1 }, ioFactory: { _, _ in app.io() })
            .captureFrames(windows, generation: 1)

        // 16 reads at 25 ms is 0.4 s, past the base 0.36
        XCTAssertEqual(captured.verdict, .accepted)
        XCTAssertEqual(captured.actualFrames.count, 8)
        XCTAssertEqual(app.time, 0.4, accuracy: 0.001)
    }

    func testTheCaptureBudgetGrowsPerWindowLikeAPassAndStopsAtTheCap() {
        let base = FrameSizingConfiguration()
        XCTAssertEqual(FrameReadbackPoller.captureConfiguration(base, for: 3).deadline, base.deadline)
        XCTAssertEqual(FrameReadbackPoller.captureConfiguration(base, for: 8).deadline,
                       FrameReadbackPoller.scaled(base, for: 8).deadline, accuracy: 0.0001)
        XCTAssertEqual(FrameReadbackPoller.captureConfiguration(base, for: 40).deadline,
                       FrameReadbackPoller.captureDeadlineCap, accuracy: 0.0001)
        // a remaining budget below the cap still holds
        var remaining = base
        remaining.deadlineCap = 0.5
        XCTAssertEqual(FrameReadbackPoller.captureConfiguration(remaining, for: 8).deadline, 0.5,
                       accuracy: 0.0001)
    }

    /// two readback samples of eight windows, position and size each at
    /// 25 ms, are 0.8 s. the deadline grown for eight windows was 0.76 s,
    /// so a pass that wrote every frame timed out before its second sample
    func testEightWindowsAt25msAReadFinishTheirPass() {
        let windows = (1...8).map { makeWindow(id: CGWindowID(730 + $0)) }
        let targets = (0..<8).map { CGRect(x: CGFloat($0) * 400, y: 0, width: 392, height: 800) }
        let app = LaggingSizeApp(frames: Dictionary(uniqueKeysWithValues: windows.enumerated().map {
            ($0.element.windowID, CGRect(x: CGFloat($0.offset) * 300, y: 0, width: 600, height: 700))
        }))
        app.readCost = 0.025

        let result = FrameReadbackPoller(generation: { 1 }, ioFactory: { _, _ in app.io() })
            .applyLayout(Array(zip(windows, targets)),
                         usableFrame: CGRect(x: 0, y: 0, width: 3200, height: 800),
                         gap: 8, generation: 1)

        XCTAssertEqual(result.verdict, .accepted)
        XCTAssertEqual(result.actualFrames.count, 8)
        XCTAssertGreaterThan(app.time, 0.8 - 0.0001, "two full samples were read")
        XCTAssertLessThanOrEqual(app.time, FrameReadbackPoller.scaled(FrameSizingConfiguration(), for: 8).deadline)
    }

    /// slow writes to the first two windows used to spend the third
    /// window's 240 ms settle. it read stale twice right after its setter,
    /// was judged a refusal and taught its old width as a minimum
    func testSlowWritesToEarlierWindowsDoNotShortenALaterWindowsSettle() {
        let windows = (1...3).map { makeWindow(id: CGWindowID(710 + $0)) }
        let targets = [CGRect(x: 0, y: 0, width: 594, height: 800),
                       CGRect(x: 602, y: 0, width: 594, height: 800),
                       CGRect(x: 1204, y: 0, width: 596, height: 800)]
        let app = LaggingSizeApp(frames: Dictionary(uniqueKeysWithValues: windows.enumerated().map {
            ($0.element.windowID, CGRect(x: CGFloat($0.offset) * 50, y: 0, width: 700, height: 800))
        }))
        app.setterCost = [711: 0.03, 712: 0.03]
        app.sizeLag = 0.08

        let result = FrameReadbackPoller(generation: { 1 }, ioFactory: { _, _ in app.io() })
            .applyLayout(Array(zip(windows, targets)),
                         usableFrame: CGRect(x: 0, y: 0, width: 1800, height: 800),
                         gap: 8, generation: 1)

        XCTAssertEqual(result.verdict, .accepted)
        XCTAssertTrue(result.observations.isEmpty)
        XCTAssertTrue(result.conflicts.isEmpty)
    }

    /// a window that really refuses is still judged, once its own settle
    /// has run from its own last setter. writes that spent most of the
    /// deadline leave the readback room for that settle
    func testARefusalIsJudgedAFullSettleAfterItsOwnSetter() {
        let app = refusingAfterSlowWrites()
        let configuration = FrameSizingConfiguration()

        let result = FrameSizingAttempt(io: app.io(), configuration: configuration)
            .apply(targets: Self.refusalTargets, usableFrame: Self.refusalUsable, gap: 8, generation: 1)

        XCTAssertEqual(result.verdict, .rejected(.geometryMismatch(722)))
        XCTAssertTrue(result.progress.readbackStable)
        guard let setter = app.lastSetter[722] else { return XCTFail("722 was never written") }
        XCTAssertEqual(setter, 0.21, accuracy: 0.001)
        XCTAssertGreaterThanOrEqual(app.time - setter, configuration.minimumMismatchSettle - 0.0001)
        XCTAssertGreaterThan(app.time, configuration.deadline, "the readback ran past the base deadline")
    }

    /// that room stays inside the pass's cap
    func testTheSettleRoomStaysInsideThePassCap() {
        let app = refusingAfterSlowWrites()
        var configuration = FrameSizingConfiguration()
        configuration.deadlineCap = configuration.deadline

        let result = FrameSizingAttempt(io: app.io(), configuration: configuration)
            .apply(targets: Self.refusalTargets, usableFrame: Self.refusalUsable, gap: 8, generation: 1)

        XCTAssertEqual(result.verdict, .unknown(.deadlineExceeded))
        XCTAssertLessThan(app.time, configuration.deadline + 0.05)
    }

    private static let refusalUsable = CGRect(x: 0, y: 0, width: 1800, height: 800)
    private static let refusalTargets: [FrameSizingAttempt.Target] = [
        .init(windowID: 721, frame: CGRect(x: 0, y: 0, width: 896, height: 800)),
        .init(windowID: 722, frame: CGRect(x: 904, y: 0, width: 496, height: 800))
    ]

    // 721's three setters take 210 ms; 722 never goes below 700 wide
    private func refusingAfterSlowWrites() -> LaggingSizeApp {
        let app = LaggingSizeApp(frames: [721: CGRect(x: 0, y: 0, width: 500, height: 800),
                                          722: CGRect(x: 600, y: 0, width: 700, height: 800)])
        app.setterCost = [721: 0.07]
        app.floors = [722: 700]
        return app
    }
}

/// An app that answers each call after a cost, and reports its old size for
/// `sizeLag` after a size write, the way Dia does. A window with a floor
/// never takes a width below it.
private final class LaggingSizeApp {
    var time: TimeInterval = 0
    var frames: [CGWindowID: CGRect]
    var setterCost: [CGWindowID: TimeInterval] = [:]
    var readCost: TimeInterval = 0
    var sizeLag: TimeInterval = 0
    var floors: [CGWindowID: CGFloat] = [:]
    /// when each window's last setter returned
    private(set) var lastSetter: [CGWindowID: TimeInterval] = [:]
    private var pending: [CGWindowID: (size: CGSize, at: TimeInterval)] = [:]

    init(frames: [CGWindowID: CGRect]) {
        self.frames = frames
    }

    func io() -> FrameSizingIO {
        FrameSizingIO(
            setMessagingTimeout: { _, _ in .success },
            writeSize: { [unowned self] id, size, _ in
                time += setterCost[id] ?? 0
                var landed = size
                if let floor = floors[id] { landed.width = max(landed.width, floor) }
                pending[id] = (landed, time + sizeLag)
                lastSetter[id] = time
                return .success
            },
            writePosition: { [unowned self] id, position, _ in
                time += setterCost[id] ?? 0
                frames[id]?.origin = position
                lastSetter[id] = time
                return .success
            },
            readPosition: { [unowned self] id, _ in
                time += readCost
                return (.success, frames[id]?.origin)
            },
            readSize: { [unowned self] id, _ in
                time += readCost
                if let next = pending[id], time >= next.at - 0.000_001 {
                    frames[id]?.size = next.size
                    pending[id] = nil
                }
                return (.success, frames[id]?.size)
            },
            now: { [unowned self] in time },
            sleep: { [unowned self] in time += $0 },
            currentGeneration: { 1 })
    }
}
