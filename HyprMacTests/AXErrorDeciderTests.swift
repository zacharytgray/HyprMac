import Cocoa
import XCTest
@testable import HyprMac

// every place that decides what an AXError means, pinned for all 16 codes.
// the expected answers are today's rules, written out as the raw codes that
// get each answer. routing a decider through AXFault must leave every row
// as it is.

/// Every `AXError` the SDK has: success and 15 errors. Not `CaseIterable`.
let allAXErrors: [AXError] = [
    .success, .failure, .illegalArgument, .invalidUIElement, .invalidUIElementObserver,
    .cannotComplete, .attributeUnsupported, .actionUnsupported, .notificationUnsupported,
    .notImplemented, .notificationAlreadyRegistered, .notificationNotRegistered, .apiDisabled,
    .noValue, .parameterizedAttributeUnsupported, .notEnoughPrecision,
]

private let success: Int32 = 0
private let invalidElement: Int32 = -25202
private let cannotComplete: Int32 = -25204
private let attributeUnsupported: Int32 = -25205
private let notImplemented: Int32 = -25208
private let alreadyRegistered: Int32 = -25209
private let noValue: Int32 = -25212

final class AXErrorDeciderTests: XCTestCase {
    func testTheListHoldsEveryCodeOnce() {
        XCTAssertEqual(Set(allAXErrors.map(\.rawValue)).count, 16)
        XCTAssertEqual(Set(allAXErrors.map(\.rawValue)), Set([0] + (-25214 ... -25200).map { Int32($0) }))
    }

    // MARK: - discovery

    func testIsUnanswered() {
        let answered: Set<Int32> = [success, attributeUnsupported, noValue, invalidElement]
        for e in allAXErrors {
            XCTAssertEqual(AccessibilityManager.isUnanswered(e), !answered.contains(e.rawValue), "\(e.rawValue)")
        }
    }

    func testElementAnswersRoleRead() {
        for e in allAXErrors {
            let expected: Bool? = switch e.rawValue {
            case success: true
            case invalidElement: false
            default: nil
            }
            XCTAssertEqual(WindowDiscoveryService.roleAnswer(e), expected, "\(e.rawValue)")
        }
    }

    func testStallBackoffStartsOnlyOnATimeout() {
        for e in allAXErrors {
            var backoff = StallBackoff()
            let skip = backoff.noteListReadFailure(7, error: e, now: Date(timeIntervalSince1970: 1000))
            XCTAssertEqual(skip != nil, e.rawValue == cannotComplete, "\(e.rawValue)")
        }
    }

    func testRegistered() {
        for e in allAXErrors {
            XCTAssertEqual(AXNotificationService.registered(e),
                           [success, alreadyRegistered].contains(e.rawValue), "\(e.rawValue)")
        }
    }

    func testAppSubscriptionPassEndsOnlyOnATimeout() {
        let names = AXNotificationService.appNotifications
        for e in allAXErrors {
            var retry = AppSubscriptionRetry()
            var asked: [String] = []
            let results = retry.pass(names, now: 50) { name in
                asked.append(name)
                return asked.count == 1 ? e : .success
            }
            let ends = e.rawValue == cannotComplete
            XCTAssertEqual(results.count, ends ? 1 : names.count, "\(e.rawValue)")
            XCTAssertEqual(retry.silentAt, ends ? 50 : nil, "\(e.rawValue)")
        }
    }

    func testElementLive() {
        for e in allAXErrors {
            XCTAssertEqual(WindowManager.elementLive(roleRead: e), e.rawValue == success, "\(e.rawValue)")
        }
    }

    func testFocusedWindowFullScreenCheck() {
        for e in allAXErrors {
            XCTAssertEqual(WindowManager.fullScreenCheckAnswered(e), e.rawValue == success, "\(e.rawValue)")
        }
    }

    // MARK: - HyprWindow reads

    func testFullScreenState() {
        for e in allAXErrors {
            let expected: Bool? = switch e.rawValue {
            case success: true
            case cannotComplete: nil
            default: false
            }
            XCTAssertEqual(HyprWindow.fullScreenAnswer(e, value: NSNumber(value: true)), expected, "\(e.rawValue)")
        }
        XCTAssertEqual(HyprWindow.fullScreenAnswer(.success, value: NSNumber(value: false)), false)
        XCTAssertEqual(HyprWindow.fullScreenAnswer(.success, value: nil), false)
    }

    func testIsFilePanel() {
        for e in allAXErrors {
            let read = HyprWindow.filePanelRead(e, value: "open-panel" as NSString)
            switch e.rawValue {
            case success:
                XCTAssertTrue(read.answer)
                XCTAssertTrue(read.kept)
            case attributeUnsupported, noValue:
                XCTAssertFalse(read.answer, "\(e.rawValue)")
                XCTAssertTrue(read.kept, "\(e.rawValue)")
            default:
                XCTAssertFalse(read.answer, "\(e.rawValue)")
                XCTAssertFalse(read.kept, "\(e.rawValue)")
            }
        }
        let other = HyprWindow.filePanelRead(.success, value: "main" as NSString)
        XCTAssertFalse(other.answer)
        XCTAssertTrue(other.kept)
    }

    func testHasCloseButton() {
        let button = AXUIElementCreateApplication(4242)
        for e in allAXErrors {
            let expected: Bool? = switch e.rawValue {
            case success: true
            case attributeUnsupported, noValue: false
            default: nil
            }
            XCTAssertEqual(HyprWindow.closeButtonAnswer(e, value: button), expected, "\(e.rawValue)")
        }
        XCTAssertEqual(HyprWindow.closeButtonAnswer(.success, value: nil), false)
    }

    // MARK: - HyprWindow writes

    func testARefusedWriteIsOnlyMinus25205() {
        for e in allAXErrors {
            XCTAssertEqual(HyprWindow.isRefusedWrite(e), e.rawValue == attributeUnsupported, "\(e.rawValue)")
        }
    }

    func testTheResendStopsOnAnyNudgeAnswerButSuccessAndARefusal() {
        let target = CGSize(width: 500, height: 400)
        for e in allAXErrors {
            var writes: [CGSize] = []
            let answer = HyprWindow.resendRefusedSize(target) { size in
                writes.append(size)
                return writes.count == 1 ? e : .notEnoughPrecision
            }
            if e.rawValue == success || e.rawValue == attributeUnsupported {
                XCTAssertEqual(writes, [CGSize(width: 499, height: 400), target])
                XCTAssertEqual(answer, .notEnoughPrecision)
            } else {
                XCTAssertEqual(writes, [CGSize(width: 499, height: 400)], "\(e.rawValue)")
                XCTAssertEqual(answer, e, "\(e.rawValue)")
            }
        }
    }

    func testParkFailsOnAnythingButSuccess() {
        for e in allAXErrors {
            let screen = DeciderScreen()
            let workspaces = WorkspaceManager(displayManager: DisplayManager(screenSource: { [screen] }))
            var failed = 0
            workspaces.onParkFailed = { failed += 1 }
            workspaces.hideInCorner(ParkAnswerWindow(id: 4801, answer: e), on: screen)
            XCTAssertEqual(failed, e.rawValue == success ? 0 : 1, "\(e.rawValue)")
        }
    }

    // MARK: - frame sizing failures

    func testIsTimeoutAndIsDirectCannotComplete() {
        for e in allAXErrors {
            let busy = e.rawValue == cannotComplete
            XCTAssertEqual(FrameSizingFailure.writeFailed(1, e).isTimeout, busy, "\(e.rawValue)")
            XCTAssertEqual(FrameSizingFailure.readFailed(1, e).isTimeout, busy, "\(e.rawValue)")
            XCTAssertEqual(FrameSizingFailure.cleanupFailed(1, primary: nil, error: e).isTimeout, busy,
                           "\(e.rawValue)")
            XCTAssertEqual(FrameSizingFailure.writeFailed(1, e).isDirectCannotComplete, busy, "\(e.rawValue)")
            XCTAssertEqual(FrameSizingFailure.readFailed(1, e).isDirectCannotComplete, busy, "\(e.rawValue)")
            XCTAssertFalse(FrameSizingFailure.cleanupFailed(1, primary: nil, error: e).isDirectCannotComplete)
        }
    }

    func testRefusingWindowIDs() {
        for e in allAXErrors {
            let nobody = [cannotComplete, invalidElement].contains(e.rawValue)
            XCTAssertEqual(FrameSizingFailure.writeFailed(3, e).refusingWindowIDs, nobody ? [] : [3], "\(e.rawValue)")
            XCTAssertEqual(FrameSizingFailure.readFailed(3, e).refusingWindowIDs, [], "\(e.rawValue)")
        }
    }

    // MARK: - through a scripted FrameSizingIO

    private static let id: CGWindowID = 61
    private static let target = CGRect(x: 0, y: 0, width: 400, height: 300)
    private static let usable = CGRect(x: 0, y: 0, width: 1000, height: 800)

    private func apply(_ fake: ScriptedFrameIO, server: CGRect? = nil, configure: (inout FrameSizingIO) -> Void = { _ in })
        -> FrameSizingAttempt.Result {
        var io = fake.io()
        if let server { io.serverFrame = { _ in server } }
        configure(&io)
        return FrameSizingAttempt(io: io).apply(targets: [.init(windowID: Self.id, frame: Self.target)],
                                                usableFrame: Self.usable, gap: 8, generation: 1)
    }

    /// accepted on success, unavailable on -25202, else `failed(e)`
    private func expected(_ e: AXError, unknown: Bool,
                          _ failed: (AXError) -> FrameSizingFailure) -> FrameSizingAttempt.Verdict {
        switch e.rawValue {
        case success: return .accepted
        case invalidElement: return .unknown(.windowUnavailable(Self.id))
        default: return unknown ? .unknown(failed(e)) : .rejected(failed(e))
        }
    }

    func testTheFirstTimeoutSetBeforeAWrite() {
        for e in allAXErrors {
            let fake = ScriptedFrameIO(frame: Self.target)
            fake.timeoutErrors = [e]
            XCTAssertEqual(apply(fake).verdict, expected(e, unknown: false) { .writeFailed(Self.id, $0) },
                           "\(e.rawValue)")
        }
    }

    func testTheTimeoutSetBeforeTheReadback() {
        for e in allAXErrors {
            let fake = ScriptedFrameIO(frame: Self.target)
            fake.timeoutErrors = [.success, .success, .success, e]
            XCTAssertEqual(apply(fake).verdict, expected(e, unknown: true) { .readFailed(Self.id, $0) },
                           "\(e.rawValue)")
        }
    }

    func testABeginThatFails() {
        for e in allAXErrors {
            let fake = ScriptedFrameIO(frame: Self.target)
            let result = apply(fake) { io in
                io.beginFrameWrite = { [unowned fake] _, timeout, _ in
                    fake.time += timeout
                    return .failed(e)
                }
            }
            // a begin that reports .failed(.success) is still a failure
            let verdict: FrameSizingAttempt.Verdict = e.rawValue == invalidElement
                ? .unknown(.windowUnavailable(Self.id)) : .rejected(.writeFailed(Self.id, e))
            XCTAssertEqual(result.verdict, verdict, "\(e.rawValue)")
            XCTAssertEqual(result.progress.timeoutShapedCannotComplete, e.rawValue == cannotComplete,
                           "\(e.rawValue)")
        }
    }

    func testASetterAnswerWithTheWindowServerToJudge() {
        for e in allAXErrors {
            let fake = ScriptedFrameIO(frame: Self.target)
            fake.writeErrors = [e]
            var suspects = FrameSuspects()
            let result = apply(fake, server: Self.target) { suspects = $0.suspects }
            let refused = e.rawValue == attributeUnsupported
            let verdict: FrameSizingAttempt.Verdict = refused
                ? .accepted : expected(e, unknown: false) { .writeFailed(Self.id, $0) }
            XCTAssertEqual(result.verdict, verdict, "\(e.rawValue)")
            XCTAssertEqual(result.progress.serverJudged, refused ? [Self.id] : [], "\(e.rawValue)")
            XCTAssertEqual(suspects.contains(.init(pid: 0, windowID: Self.id)), refused, "\(e.rawValue)")
        }
    }

    func testASetterAnswerWithNoWindowServer() {
        for e in allAXErrors {
            let fake = ScriptedFrameIO(frame: Self.target)
            fake.writeErrors = [e]
            var suspects = FrameSuspects()
            let result = apply(fake) { suspects = $0.suspects }
            XCTAssertEqual(result.verdict, expected(e, unknown: false) { .writeFailed(Self.id, $0) },
                           "\(e.rawValue)")
            XCTAssertTrue(result.progress.serverJudged.isEmpty, "\(e.rawValue)")
            XCTAssertFalse(suspects.contains(.init(pid: 0, windowID: Self.id)), "\(e.rawValue)")
        }
    }

    func testBothSizeSettersAnswerAndTheWindowServerHasItOffTarget() {
        let old = CGRect(x: 0, y: 0, width: 200, height: 300)
        for e in allAXErrors {
            let fake = ScriptedFrameIO(frame: Self.target)
            fake.writeErrors = [e, .success, e]
            let verdict: FrameSizingAttempt.Verdict = e.rawValue == attributeUnsupported
                ? .rejected(.writeFailed(Self.id, .attributeUnsupported))
                : expected(e, unknown: false) { .writeFailed(Self.id, $0) }
            XCTAssertEqual(apply(fake, server: old).verdict, verdict, "\(e.rawValue)")
        }
    }

    func testASlowSetterIsTimeoutShapedOnlyOnMinus25204() {
        for e in allAXErrors {
            let fake = ScriptedFrameIO(frame: Self.target)
            fake.writeErrors = [e]
            fake.writeAdvances = [FrameSizingConfiguration().perCallTimeout]
            XCTAssertEqual(apply(fake, server: Self.target).progress.timeoutShapedCannotComplete,
                           e.rawValue == cannotComplete, "\(e.rawValue)")
        }
    }

    func testAPositionRead() {
        for e in allAXErrors {
            let fake = ScriptedFrameIO(frame: Self.target)
            fake.positionReads = [(e, Self.target.origin)]
            fake.readAdvances = [FrameSizingConfiguration().perCallTimeout]
            let result = apply(fake)
            XCTAssertEqual(result.verdict, expected(e, unknown: true) { .readFailed(Self.id, $0) }, "\(e.rawValue)")
            XCTAssertEqual(result.progress.timeoutShapedCannotComplete, e.rawValue == cannotComplete,
                           "\(e.rawValue)")
        }
    }

    func testASizeRead() {
        for e in allAXErrors {
            let fake = ScriptedFrameIO(frame: Self.target)
            fake.sizeReads = [(e, Self.target.size)]
            XCTAssertEqual(apply(fake).verdict, expected(e, unknown: true) { .readFailed(Self.id, $0) },
                           "\(e.rawValue)")
        }
    }

    // MARK: - through RawOperations

    private func begin(copy: AXError, disable: AXError) -> (String, [String]) {
        var ops: [String] = []
        let application = AXFrameWriteBatch.Application()
        let batch = AXFrameWriteBatch(raw: .init(
            makeApplication: { _ in application },
            setApplicationTimeout: { _, _ in ops.append("timeout"); return .success },
            copyEnhancedUI: { _ in ops.append("read"); return (copy, kCFBooleanTrue) },
            setEnhancedUI: { _, on in ops.append(on ? "on" : "off"); return on ? .success : disable }
        ))
        switch batch.begin(ownerPID: 77, timeout: 0.1, checkpoint: { nil }) {
        case let .ready(token):
            let before = ops.count
            _ = batch.end(token, timeout: 0.1, checkpoint: { nil })
            return (ops.count > before ? "ready, restores" : "ready, nothing to restore", Array(ops[..<before]))
        case let .failed(error): return ("failed \(error.rawValue)", ops)
        case let .failedAfterCleanup(primary, cleanup): return ("failed \(primary.rawValue) after \(cleanup)", ops)
        case let .interrupted(reason): return ("interrupted \(reason)", ops)
        case let .interruptedAfterBegin(_, reason): return ("interrupted after begin \(reason)", ops)
        }
    }

    func testTheEnhancedUIRead() {
        for e in allAXErrors {
            let (outcome, ops) = begin(copy: e, disable: .success)
            switch e.rawValue {
            case attributeUnsupported, noValue:
                XCTAssertEqual(outcome, "ready, nothing to restore", "\(e.rawValue)")
                XCTAssertEqual(ops, ["timeout", "read"], "\(e.rawValue)")
            case success:
                XCTAssertEqual(outcome, "ready, restores")
                XCTAssertEqual(ops, ["timeout", "read", "timeout", "off"])
            default:
                XCTAssertEqual(outcome, "failed \(e.rawValue)", "\(e.rawValue)")
                XCTAssertEqual(ops, ["timeout", "read"], "\(e.rawValue)")
            }
        }
    }

    func testTheEnhancedUIDisable() {
        for e in allAXErrors {
            let (outcome, ops) = begin(copy: .success, disable: e)
            switch e.rawValue {
            case notImplemented:
                XCTAssertEqual(outcome, "ready, nothing to restore")
                XCTAssertEqual(ops, ["timeout", "read", "timeout", "off"])
            case success:
                XCTAssertEqual(outcome, "ready, restores")
                XCTAssertEqual(ops, ["timeout", "read", "timeout", "off"])
            default:
                // the cleanup puts enhanced UI back before the failure returns
                XCTAssertEqual(outcome, "failed \(e.rawValue)", "\(e.rawValue)")
                XCTAssertEqual(ops, ["timeout", "read", "timeout", "off", "timeout", "on"], "\(e.rawValue)")
            }
        }
    }
}

private final class DeciderScreen: SyntheticScreen {
    override var frame: NSRect { NSRect(x: 0, y: 0, width: 1400, height: 900) }
    override var visibleFrame: NSRect { frame }
}

private final class ParkAnswerWindow: HyprWindow {
    let answer: AXError
    init(id: CGWindowID, answer: AXError) {
        self.answer = answer
        super.init(element: AXUIElementCreateApplication(48000), windowID: id, ownerPID: 48000)
    }
    override func setPositionOnly(_ point: CGPoint) -> AXError { answer }
}

/// One window, answered from `frame`, with scripted errors in call order.
private final class ScriptedFrameIO {
    var time: TimeInterval = 0
    var frame: CGRect
    var timeoutErrors: [AXError] = []
    var writeErrors: [AXError] = []
    var writeAdvances: [TimeInterval] = []
    var positionReads: [(AXError, CGPoint?)] = []
    var sizeReads: [(AXError, CGSize?)] = []
    var readAdvances: [TimeInterval] = []

    init(frame: CGRect) { self.frame = frame }

    private func next<T>(_ list: inout [T]) -> T? { list.isEmpty ? nil : list.removeFirst() }

    func io() -> FrameSizingIO {
        FrameSizingIO(
            setMessagingTimeout: { [unowned self] _, _ in next(&timeoutErrors) ?? .success },
            writeSize: { [unowned self] _, size, _ in
                time += next(&writeAdvances) ?? 0
                if let error = next(&writeErrors) { return error }
                frame.size = size
                return .success
            },
            writePosition: { [unowned self] _, point, _ in
                time += next(&writeAdvances) ?? 0
                if let error = next(&writeErrors) { return error }
                frame.origin = point
                return .success
            },
            readPosition: { [unowned self] _, _ in
                time += next(&readAdvances) ?? 0
                return next(&positionReads) ?? (.success, frame.origin)
            },
            readSize: { [unowned self] _, _ in next(&sizeReads) ?? (.success, frame.size) },
            now: { [unowned self] in time },
            sleep: { [unowned self] in time += $0 },
            currentGeneration: { 1 }
        )
    }
}
