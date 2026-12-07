import XCTest
@testable import HyprMac

// LayoutFit is pure, so every case here is a plain tree of makeWindow
// windows, a rect and a floor table. no engine, no screens.

final class LayoutFitTests: XCTestCase {

    private let square = CGRect(x: 0, y: 0, width: 1000, height: 1000)

    // MARK: - fixtures

    private func leaf(_ id: CGWindowID) -> BSPNode {
        BSPNode(window: makeWindow(id: id))
    }

    private func split(_ left: BSPNode, _ right: BSPNode, ratio: CGFloat = 0.5,
                       pin: SplitDirection? = nil, automatic: Bool = false,
                       userSet: Bool = false) -> BSPNode {
        let node = BSPNode()
        node.left = left
        node.right = right
        left.parent = node
        right.parent = node
        node.splitRatio = ratio
        node.userSetRatio = userSet
        node.splitOverride = pin
        node.splitOverrideIsAutomatic = automatic
        return node
    }

    private func tree(_ root: BSPNode) -> BSPTree {
        let tree = BSPTree()
        tree.root = root
        return tree
    }

    private func observed(_ width: CGFloat, _ height: CGFloat) -> LayoutFit.Floor {
        LayoutFit.Floor(size: CGSize(width: width, height: height), provenance: .observed)
    }

    private func seeded(_ width: CGFloat, _ height: CGFloat) -> LayoutFit.Floor {
        LayoutFit.Floor(size: CGSize(width: width, height: height), provenance: .seeded)
    }

    private func noEntry(_ width: CGFloat, _ height: CGFloat) -> LayoutFit.Floor {
        LayoutFit.Floor(size: CGSize(width: width, height: height), provenance: nil)
    }

    private func request(_ tree: BSPTree, _ floors: [CGWindowID: LayoutFit.Floor],
                         policy: LayoutFit.Policy = .automatic, rect: CGRect? = nil,
                         gap: CGFloat = 8, padding: CGFloat = 0, maxDepth: Int = 3,
                         newcomers: Set<CGWindowID> = [],
                         protected: Set<CGWindowID> = []) -> LayoutFit.Request {
        LayoutFit.Request(tree: tree, rect: rect ?? square, gap: gap, padding: padding,
                          policy: policy, floor: { floors[$0.windowID] ?? .none }, maxDepth: maxDepth,
                          protectedIDs: protected, newcomerIDs: newcomers)
    }

    private func fitted(_ verdict: LayoutFit.Verdict,
                        file: StaticString = #filePath, line: UInt = #line) -> BSPTree? {
        guard case .fits(let tree) = verdict else {
            XCTFail("expected .fits, got \(verdict)", file: file, line: line)
            return nil
        }
        return tree
    }

    private func reshaped(_ verdict: LayoutFit.Verdict, _ how: LayoutFit.Reshape,
                          file: StaticString = #filePath, line: UInt = #line) -> BSPTree? {
        guard case .reshaped(let tree, let actual) = verdict, actual == how else {
            XCTFail("expected .reshaped(\(how)), got \(verdict)", file: file, line: line)
            return nil
        }
        return tree
    }

    private func dropped(_ verdict: LayoutFit.Verdict,
                         file: StaticString = #filePath, line: UInt = #line)
        -> (drop: [CGWindowID], rest: BSPTree)? {
        guard case .cannotFit(let drop, let rest) = verdict else {
            XCTFail("expected .cannotFit, got \(verdict)", file: file, line: line)
            return nil
        }
        return (drop, rest)
    }

    private func refusal(_ verdict: LayoutFit.Verdict,
                         file: StaticString = #filePath, line: UInt = #line) -> CGWindowID? {
        guard case .refused(let conflict) = verdict else {
            XCTFail("expected .refused, got \(verdict)", file: file, line: line)
            return nil
        }
        return conflict
    }

    /// every evidence floor fits its slot within the shared slack
    private func assertFloorsHold(_ tree: BSPTree, _ floors: [CGWindowID: LayoutFit.Floor],
                                  rect: CGRect? = nil, gap: CGFloat = 8, padding: CGFloat = 0,
                                  file: StaticString = #filePath, line: UInt = #line) {
        let slack = TilingConfig.minSizeConflictSlackPx
        for (window, slot) in tree.layout(in: rect ?? square, gap: gap, padding: padding) {
            guard let floor = floors[window.windowID], floor.isEvidence else { continue }
            XCTAssertLessThanOrEqual(floor.size.width, slot.width + slack + 0.01,
                                     "wid \(window.windowID) width", file: file, line: line)
            XCTAssertLessThanOrEqual(floor.size.height, slot.height + slack + 0.01,
                                     "wid \(window.windowID) height", file: file, line: line)
        }
    }

    private func ids(_ tree: BSPTree) -> Set<CGWindowID> {
        Set(tree.allWindows.map(\.windowID))
    }

    private func slot(_ id: CGWindowID, in tree: BSPTree, rect: CGRect? = nil,
                      gap: CGFloat = 8, padding: CGFloat = 0) -> CGRect? {
        tree.layout(in: rect ?? square, gap: gap, padding: padding)
            .first { $0.0.windowID == id }?.1
    }

    private func extent(_ node: BSPNode, _ floors: [CGWindowID: CGSize], gap: CGFloat = 8) -> CGSize {
        LayoutFit.minimumExtent(node, direction: { $0.splitOverride ?? .horizontal }, gap: gap,
                                floor: { floors[$0.windowID] ?? .zero })
    }

    /// four windows that only fit as a 2x2 grid, held in a dwindle chain
    private func chainOfFour(_ last: CGWindowID = 4) -> (BSPTree, [CGWindowID: LayoutFit.Floor]) {
        let chain = tree(split(leaf(1), split(leaf(2), split(leaf(3), leaf(last)))))
        let floor = observed(480, 480)
        return (chain, [1: floor, 2: floor, 3: floor, last: floor])
    }

    // MARK: - extents

    func testLeafNeedsItsFloorLessTheSlack() {
        XCTAssertEqual(extent(leaf(1), [1: CGSize(width: 600, height: 400)]),
                       CGSize(width: 595, height: 395))
        XCTAssertEqual(extent(leaf(1), [1: CGSize(width: 3, height: 2)]), .zero)
        XCTAssertEqual(extent(leaf(1), [:]), .zero)
    }

    func testHorizontalSplitNeedsBothWidthsPlusTheGap() {
        let node = split(leaf(1), leaf(2), pin: .horizontal)
        let size = extent(node, [1: CGSize(width: 400, height: 300), 2: CGSize(width: 300, height: 500)])
        XCTAssertEqual(size.width, 395 + 295 + 8, accuracy: 0.001)
        XCTAssertEqual(size.height, 495, accuracy: 0.001)
    }

    func testRatioBoundsRaiseTheMinimumExtent() {
        // the left child may take at most 85%, so 795 needs (795 + 4) / 0.85
        let wideLeft = split(leaf(1), leaf(2), pin: .horizontal)
        XCTAssertEqual(extent(wideLeft, [1: CGSize(width: 800, height: 10)]).width,
                       (795 + 4) / 0.85, accuracy: 0.001)
        // and the right child at most 1 - 0.15
        let wideRight = split(leaf(1), leaf(2), pin: .horizontal)
        XCTAssertEqual(extent(wideRight, [2: CGSize(width: 800, height: 10)]).width,
                       (795 + 4) / 0.85, accuracy: 0.001)
    }

    func testVerticalSplitNeedsBothHeightsPlusTheGap() {
        let node = split(leaf(1), leaf(2), pin: .vertical)
        let size = extent(node, [1: CGSize(width: 300, height: 400), 2: CGSize(width: 500, height: 300)])
        XCTAssertEqual(size.width, 495, accuracy: 0.001)
        XCTAssertEqual(size.height, 395 + 295 + 8, accuracy: 0.001)
    }

    func testOuterPaddingIsCounted() {
        let floors = [CGWindowID(1): observed(1000, 500)]
        let single = tree(leaf(1))
        XCTAssertNotNil(fitted(LayoutFit.judge(request(single, floors, policy: .user, padding: 0))))
        // 8 pt of padding on each side leaves 984, less than 995
        XCTAssertEqual(refusal(LayoutFit.judge(request(single, floors, policy: .user, padding: 8))), 1)
    }

    // MARK: - deep trees

    func testADeepTreeThatFitsIsNotRefused() {
        let rect = CGRect(x: 0, y: 0, width: 1600, height: 800)
        let floors = [CGWindowID(4): observed(400, 100)]
        let chain = tree(split(leaf(1), split(leaf(2), split(leaf(3), leaf(4), pin: .horizontal),
                                             pin: .horizontal), pin: .horizontal))

        // the old helper moves one ancestor per axis and leaves window 4 short
        let oneAncestor = chain.deepClone()
        oneAncestor.adjustForMinSizes([(window: oneAncestor.allWindows[3], actual: CGSize(width: 400, height: 100))],
                                      in: rect, gap: 8, padding: 0)
        let short = oneAncestor.layout(in: rect, gap: 8, padding: 0)[3].1
        XCTAssertLessThan(short.width + 5, 400)

        guard let solved = fitted(LayoutFit.judge(request(chain, floors, policy: .user, rect: rect))) else { return }
        assertFloorsHold(solved, floors, rect: rect)
        XCTAssertEqual(solved.root.splitOverride, .horizontal)
        XCTAssertFalse(solved.root.splitOverrideIsAutomatic)
    }

    // MARK: - ratios

    func testRatiosThatFitAreKept() {
        let inner = split(leaf(2), leaf(3), ratio: 0.3, pin: .vertical, automatic: true)
        let input = tree(split(leaf(1), inner))
        let floors = [CGWindowID(1): observed(600, 100)]
        guard let solved = fitted(LayoutFit.judge(request(input, floors))) else { return }
        XCTAssertFalse(solved === input)
        XCTAssertEqual(solved.root.splitRatio, (600 + 4) / 1000, accuracy: 0.0001)
        XCTAssertEqual(solved.root.right!.splitRatio, 0.3, accuracy: 0.0001)
    }

    func testSolvedRatioIsClosestToTheCurrentOne() {
        let growLeft = tree(split(leaf(1), leaf(2), ratio: 0.5, pin: .horizontal, automatic: true))
        guard let raised = fitted(LayoutFit.judge(request(growLeft, [1: observed(600, 100)]))) else { return }
        XCTAssertEqual(raised.root.splitRatio, 0.604, accuracy: 0.0001)

        let growRight = tree(split(leaf(1), leaf(2), ratio: 0.84, pin: .horizontal, automatic: true))
        guard let lowered = fitted(LayoutFit.judge(request(growRight, [2: observed(300, 100)]))) else { return }
        XCTAssertEqual(lowered.root.splitRatio, 1 - (300 + 4) / 1000, accuracy: 0.0001)

        // the bare solve agrees
        let solved = LayoutFit.solveRatios(growLeft, in: square, gap: 8, padding: 0,
                                           floor: { $0.windowID == 1 ? CGSize(width: 600, height: 100) : .zero })
        XCTAssertEqual(solved?.root.splitRatio ?? 0, 0.604, accuracy: 0.0001)
        XCTAssertEqual(growLeft.root.splitRatio, 0.5)
    }

    func testAFittingUserRatioIsKept() {
        let top = split(leaf(1), leaf(2), ratio: 0.3, pin: .horizontal, userSet: true)
        let input = tree(split(top, leaf(3), pin: .vertical, automatic: true))
        let floors = [CGWindowID(3): observed(200, 700)]
        guard let solved = fitted(LayoutFit.judge(request(input, floors))) else { return }
        XCTAssertEqual(solved.root.splitRatio, 1 - (700 + 4) / 1000, accuracy: 0.0001)
        XCTAssertEqual(solved.root.left!.splitRatio, 0.3, accuracy: 0.0001)
        XCTAssertTrue(solved.root.left!.userSetRatio)
    }

    func testASeededGuessNeverMovesAFittingUserRatio() {
        // the root must move for window 3. window 1's guess would like the
        // user's 0.3 moved too, but 0.3 already holds every evidence floor
        let top = split(leaf(1), leaf(2), ratio: 0.3, pin: .horizontal, userSet: true)
        let input = tree(split(top, leaf(3), pin: .vertical, automatic: true))
        let floors = [CGWindowID(1): seeded(600, 100), 3: observed(200, 700)]
        guard let solved = fitted(LayoutFit.judge(request(input, floors))) else { return }
        XCTAssertEqual(solved.root.splitRatio, 1 - (700 + 4) / 1000, accuracy: 0.0001)
        XCTAssertEqual(solved.root.left!.splitRatio, 0.3, accuracy: 0.0001)
        XCTAssertTrue(solved.root.left!.userSetRatio)
    }

    func testTheSolveAimsAtTheFullFloorWithNoGap() {
        // with no gap, a solve that aimed at floor less slack would leave
        // window 1 at its floor 5 pt over window 2
        let pair = tree(split(leaf(1), leaf(2), pin: .horizontal, automatic: true))
        guard let solved = fitted(LayoutFit.judge(request(pair, [1: observed(600, 100)], gap: 0))) else { return }
        XCTAssertEqual(solved.root.splitRatio, 0.6, accuracy: 0.0001)
        XCTAssertGreaterThanOrEqual(slot(1, in: solved, gap: 0)!.width, 600 - 0.001)

        // full floors that cannot both be met fall back to the slack
        let tight = [CGWindowID(1): observed(602, 100), 2: observed(400, 100)]
        guard let squeezed = fitted(LayoutFit.judge(request(pair, tight, gap: 0))) else { return }
        XCTAssertEqual(squeezed.root.splitRatio, 0.597, accuracy: 0.0001)
        assertFloorsHold(squeezed, tight, gap: 0)
    }

    func testARatioThatFitsWithinTheSlackIsNeverSteered() {
        // the root holds window 1 within the slack (496 for 500). it moves only
        // to the full floor at 0.504, never to window 4's guess at 0.704
        let left = split(leaf(1), leaf(4), pin: .vertical, automatic: true)
        let right = split(leaf(2), leaf(3), pin: .vertical, automatic: true)
        let input = tree(split(left, right, pin: .horizontal, userSet: true))
        let evidence = [CGWindowID(1): observed(500, 100), 2: observed(100, 700), 3: observed(100, 200)]
        var floors = evidence
        floors[4] = seeded(700, 100)
        for table in [floors, evidence] {
            guard let solved = fitted(LayoutFit.judge(request(input, table))) else { return }
            XCTAssertEqual(solved.root.splitRatio, 0.504, accuracy: 0.0001)
            XCTAssertEqual(solved.root.right!.splitRatio, 0.704, accuracy: 0.0001)
            assertFloorsHold(solved, table)
        }
    }

    func testASplitKeepsItsAxisWhenItsFrameTurns() {
        // the root must give window 3 its 750. the left pair then sits in
        // 250x600, where its own aspect would stack it. it stays side by side
        // with an automatic pin, and the user's 0.6321 moves to give window 1
        // its 200
        let rect = CGRect(x: 0, y: 0, width: 1000, height: 600)
        let input = tree(split(split(leaf(1), leaf(2), ratio: 0.6321, userSet: true), leaf(3),
                               ratio: 0.7816, userSet: true))
        let floors = [CGWindowID(1): observed(200, 300), 3: observed(750, 100)]
        guard let solved = fitted(LayoutFit.judge(request(input, floors, policy: .user, rect: rect, gap: 0)))
        else { return }
        XCTAssertEqual(solved.root.splitRatio, 0.25, accuracy: 0.0001)
        XCTAssertEqual(solved.root.left!.splitRatio, 0.8, accuracy: 0.0001)
        XCTAssertTrue(solved.root.left!.userSetRatio)
        XCTAssertEqual(solved.root.left!.splitOverride, .horizontal)
        XCTAssertTrue(solved.root.left!.splitOverrideIsAutomatic)
        assertFloorsHold(solved, floors, rect: rect, gap: 0)
    }

    func testSolveNeverMarksARatioAsTheUsers() {
        let plain = tree(split(leaf(1), leaf(2), pin: .horizontal, automatic: true))
        guard let moved = fitted(LayoutFit.judge(request(plain, [1: observed(600, 100)]))) else { return }
        XCTAssertNotEqual(moved.root.splitRatio, 0.5)
        XCTAssertFalse(moved.root.userSetRatio)

        // a user ratio that must move stays the user's, at the nearest fit
        let users = tree(split(leaf(1), leaf(2), pin: .horizontal, automatic: true, userSet: true))
        guard let kept = fitted(LayoutFit.judge(request(users, [1: observed(600, 100)]))) else { return }
        XCTAssertEqual(kept.root.splitRatio, 0.604, accuracy: 0.0001)
        XCTAssertTrue(kept.root.userSetRatio)
    }

    // MARK: - the floor rule

    func testSeededFloorsNeverRefuse() {
        let input = tree(split(leaf(1), leaf(2), pin: .horizontal))
        let floors = [CGWindowID(1): seeded(900, 900), 2: seeded(900, 900)]
        guard let result = fitted(LayoutFit.judge(request(input, floors, policy: .user))) else { return }
        XCTAssertTrue(result === input)
        if case .cannotFit = LayoutFit.judge(request(input, floors)) { XCTFail("a seeded floor dropped a window") }
    }

    func testSeededFloorsAreIgnoredWhenNothingMustMove() {
        let input = tree(split(leaf(1), leaf(2), pin: .horizontal, automatic: true))
        // window 1 would like 0.699, but nothing must move
        let floors = [CGWindowID(1): seeded(700, 100), 2: observed(300, 100)]
        guard let result = fitted(LayoutFit.judge(request(input, floors))) else { return }
        XCTAssertTrue(result === input)
        XCTAssertEqual(result.root.splitRatio, 0.5)
    }

    func testSeededFloorsSteerARatioThatMustMove() {
        func shape() -> BSPTree {
            tree(split(split(leaf(1), leaf(3), pin: .vertical, automatic: true), leaf(2),
                       pin: .horizontal, automatic: true))
        }
        // window 1's evidence needs 0.604. window 3's guess asks for 0.704, and it is free
        let steered = LayoutFit.judge(request(shape(), [1: observed(600, 100), 3: seeded(700, 100)]))
        XCTAssertEqual(fitted(steered)?.root.splitRatio ?? 0, (700 + 4) / 1000, accuracy: 0.0001)

        // a guess that cannot be met leaves the evidence-only solve
        let unmet = LayoutFit.judge(request(shape(), [1: observed(600, 100), 3: seeded(990, 100)]))
        XCTAssertEqual(fitted(unmet)?.root.splitRatio ?? 0, (600 + 4) / 1000, accuracy: 0.0001)
    }

    func testASeededGuessNeverFlipsAnAxis() {
        // the bottom pair holds only guesses. it stays side by side
        let input = tree(split(split(leaf(1), leaf(2), pin: .horizontal, automatic: true),
                               split(leaf(3), leaf(4), pin: .horizontal, automatic: true), pin: .vertical))
        let floors = [CGWindowID(1): observed(900, 100), 2: observed(900, 100),
                      3: seeded(900, 100), 4: seeded(900, 100)]
        let verdict = LayoutFit.judge(request(input, floors, policy: .user, gap: 0))
        guard let result = reshaped(verdict, .flippedAxes) else { return }
        XCTAssertEqual(result.root.left!.splitOverride, .vertical)
        XCTAssertEqual(result.root.right!.splitOverride, .horizontal)
    }

    func testAFloorWithNoEntryCountsAsSeeded() {
        let input = tree(split(leaf(1), leaf(2), pin: .horizontal))
        let huge = [CGWindowID(1): noEntry(900, 900), 2: noEntry(900, 900)]
        XCTAssertFalse(noEntry(900, 900).isEvidence)
        XCTAssertTrue(fitted(LayoutFit.judge(request(input, huge, policy: .user))) === input)

        let steering = tree(split(split(leaf(1), leaf(3), pin: .vertical, automatic: true), leaf(2),
                                  pin: .horizontal, automatic: true))
        let steered = LayoutFit.judge(request(steering, [1: observed(600, 100), 3: noEntry(700, 100)]))
        XCTAssertEqual(fitted(steered)?.root.splitRatio ?? 0, (700 + 4) / 1000, accuracy: 0.0001)
    }

    func testAZeroFloorFromABypassDoesNotCount() {
        XCTAssertFalse(LayoutFit.Floor.none.isEvidence)
        XCTAssertFalse(observed(0, 0).isEvidence)

        let input = tree(split(leaf(1), leaf(2), pin: .horizontal))
        // with its own evidence, window 1 blocks the user's pin
        XCTAssertNotNil(refusal(LayoutFit.judge(request(input, [1: observed(600, 100), 2: observed(800, 100)],
                                                        policy: .user))))
        // bypassed, it gives window 2 the room
        guard let solved = fitted(LayoutFit.judge(request(input, [1: .none, 2: observed(800, 100)],
                                                          policy: .user))) else { return }
        XCTAssertEqual(solved.root.splitRatio, 1 - (800 + 4) / 1000, accuracy: 0.0001)
        let bypassedZero = LayoutFit.judge(request(input, [1: observed(0, 0), 2: observed(800, 100)], policy: .user))
        XCTAssertNotNil(fitted(bypassedZero))
    }

    // MARK: - the bug's case

    func testMessagesAndTodoistStackInTheBuiltInRect() {
        // 1512x982 less a 37 pt menu bar, 8 pt padding: 1496 wide inside
        let builtIn = CGRect(x: 0, y: 37, width: 1512, height: 945)
        let messages: CGWindowID = 35440, todoist: CGWindowID = 35441
        let input = tree(split(leaf(messages), leaf(todoist)))
        let floors = [messages: observed(639, 400), todoist: observed(1064, 400)]
        let verdict = LayoutFit.judge(request(input, floors, rect: builtIn, padding: 8))
        guard let stacked = reshaped(verdict, .flippedAxes) else { return }
        XCTAssertEqual(stacked.root.splitOverride, .vertical)
        XCTAssertTrue(stacked.root.splitOverrideIsAutomatic)
        assertFloorsHold(stacked, floors, rect: builtIn, padding: 8)
        let top = slot(messages, in: stacked, rect: builtIn, padding: 8)!
        let bottom = slot(todoist, in: stacked, rect: builtIn, padding: 8)!
        XCTAssertLessThan(top.maxY, bottom.minY)
        XCTAssertNil(input.root.splitOverride)
    }

    // MARK: - axes

    func testAutomaticAxesTheFitAssumedArePinned() {
        // at 0.5 the right side is 546x500 and splits side by side. once window 1
        // takes its 700, the right side is 392x500 and its aspect would stack
        // windows 2 and 3, which are too tall for that
        let wide = CGRect(x: 0, y: 0, width: 1100, height: 500)
        let input = tree(split(leaf(1), split(leaf(2), leaf(3))))
        let floors = [CGWindowID(1): observed(700, 100), 2: observed(150, 300), 3: observed(150, 300)]
        guard let solved = fitted(LayoutFit.judge(request(input, floors, rect: wide))) else { return }
        XCTAssertNil(solved.root.splitOverride)
        XCTAssertEqual(solved.root.right!.splitOverride, .horizontal)
        XCTAssertTrue(solved.root.right!.splitOverrideIsAutomatic)
        let two = slot(2, in: solved, rect: wide)!, three = slot(3, in: solved, rect: wide)!
        XCTAssertEqual(two.minY, three.minY)
        XCTAssertLessThan(two.maxX, three.minX)
        assertFloorsHold(solved, floors, rect: wide)
    }

    func testASplitWithNoFloorsStillKeepsItsAxis() {
        // the same turn, but windows 2 and 3 have no floors. the stack would
        // hold, but the pair keeps the axis it was judged on
        let wide = CGRect(x: 0, y: 0, width: 1100, height: 500)
        let input = tree(split(leaf(1), split(leaf(2), leaf(3))))
        let floors = [CGWindowID(1): observed(700, 100)]
        guard let solved = fitted(LayoutFit.judge(request(input, floors, rect: wide))) else { return }
        XCTAssertNil(solved.root.splitOverride)
        XCTAssertEqual(solved.root.right!.splitOverride, .horizontal)
        XCTAssertTrue(solved.root.right!.splitOverrideIsAutomatic)
        assertFloorsHold(solved, floors, rect: wide)
    }

    func testOnlyTheAxesThatMustFlipAreFlipped() {
        let left = split(leaf(1), leaf(4), pin: .vertical, automatic: true)
        let right = split(leaf(2), leaf(3), pin: .horizontal, automatic: true)
        let input = tree(split(left, right))
        let floors = [CGWindowID(1): observed(400, 100), 2: observed(400, 100), 3: observed(400, 100)]
        // flipping the root alone would also fit. the root is higher, so it stays
        guard let result = reshaped(LayoutFit.judge(request(input, floors)), .flippedAxes) else { return }
        XCTAssertNil(result.root.splitOverride)
        XCTAssertEqual(result.root.left!.splitOverride, .vertical)
        XCTAssertEqual(result.root.right!.splitOverride, .vertical)
        XCTAssertTrue(result.root.right!.splitOverrideIsAutomatic)
        assertFloorsHold(result, floors)
    }

    // MARK: - policies

    func testUserPolicyNeverFlipsAUserPin() {
        let input = tree(split(leaf(1), leaf(2), pin: .horizontal))
        let floors = [CGWindowID(1): observed(600, 300), 2: observed(600, 300)]
        XCTAssertNotNil(refusal(LayoutFit.judge(request(input, floors, policy: .user))))
        XCTAssertEqual(input.root.splitOverride, .horizontal)
    }

    func testUserPolicyNeverRebuilds() {
        let (chain, floors) = chainOfFour()
        XCTAssertNotNil(refusal(LayoutFit.judge(request(chain, floors, policy: .user))))
    }

    func testUserPolicyRefusesNamingTheBiggestOverflow() {
        // window 1 is 99 over its 496, window 2 is 151 over its 244
        let input = tree(split(leaf(1), split(leaf(2), leaf(3), pin: .horizontal), pin: .horizontal))
        let floors = [CGWindowID(1): observed(600, 100), 2: observed(400, 100)]
        XCTAssertEqual(refusal(LayoutFit.judge(request(input, floors, policy: .user))), 2)
    }

    func testAutomaticPolicyFlipsAUserPinThatBlocksFit() {
        let input = tree(split(leaf(1), leaf(2), pin: .horizontal))
        let floors = [CGWindowID(1): observed(600, 300), 2: observed(600, 300)]
        guard let stacked = reshaped(LayoutFit.judge(request(input, floors)), .droppedUserPins) else { return }
        XCTAssertEqual(stacked.root.splitOverride, .vertical)
        XCTAssertTrue(stacked.root.splitOverrideIsAutomatic)
        assertFloorsHold(stacked, floors)
    }

    func testAutomaticPolicyKeepsAUserPinThatFits() {
        let top = split(leaf(1), leaf(2), pin: .horizontal)
        let input = tree(split(top, leaf(3), pin: .vertical))
        let floors = [CGWindowID(1): observed(600, 200), 2: observed(600, 200), 3: observed(300, 300)]
        guard let result = reshaped(LayoutFit.judge(request(input, floors)), .droppedUserPins) else { return }
        XCTAssertEqual(result.root.splitOverride, .vertical)
        XCTAssertFalse(result.root.splitOverrideIsAutomatic)
        XCTAssertEqual(result.root.left!.splitOverride, .vertical)
        XCTAssertTrue(result.root.left!.splitOverrideIsAutomatic)
        assertFloorsHold(result, floors)
    }

    func testRebuildFindsAShapeNoFlipFinds() {
        let (chain, floors) = chainOfFour()
        guard let grid = reshaped(LayoutFit.judge(request(chain, floors)), .rebuilt) else { return }
        XCTAssertEqual(ids(grid), [1, 2, 3, 4])
        assertFloorsHold(grid, floors)
    }

    // MARK: - drops

    /// windows 2 and 3 cannot share the screen. window 1 has the biggest floor
    /// and fits beside either
    private func pairThatClashes() -> (BSPTree, [CGWindowID: LayoutFit.Floor]) {
        (tree(split(leaf(1), split(leaf(2), leaf(3), pin: .vertical, automatic: true),
                    pin: .horizontal, automatic: true)),
         [1: observed(390, 990), 2: observed(600, 600), 3: observed(590, 590)])
    }

    func testDropsFollowTheOrderUntilTheRestFits() {
        let (input, floors) = pairThatClashes()
        // window 1 has the biggest floor, so it goes first, though dropping
        // window 2 alone would have been enough. no search for the fewest
        guard let result = dropped(LayoutFit.judge(request(input, floors))) else { return }
        XCTAssertEqual(result.drop, [1, 2])
        XCTAssertEqual(ids(result.rest), [3])
    }

    func testDroppingKeepsOneWindowWhenEachFitsAlone() {
        // no two of windows 1-5 fit together. window 6 fits nowhere, so it goes
        // first, though it is protected. the loop then stops at one window
        var next: CGWindowID = 0
        let input = tree(split(randomlessChain(5, &next), leaf(6), pin: .horizontal))
        var floors: [CGWindowID: LayoutFit.Floor] = [6: observed(1100, 100)]
        for id in CGWindowID(1)...5 { floors[id] = observed(800, 800) }
        guard let result = dropped(LayoutFit.judge(request(input, floors, maxDepth: 7, protected: [6])))
        else { return }
        XCTAssertEqual(result.drop, [6, 5, 4, 3, 2])
        XCTAssertEqual(ids(result.rest), [1])
        assertFloorsHold(result.rest, floors)
    }

    /// windows 1...count in a user-pinned dwindle chain
    private func randomlessChain(_ count: Int, _ next: inout CGWindowID) -> BSPNode {
        next += 1
        let first = leaf(next)
        guard count > 1 else { return first }
        return split(first, randomlessChain(count - 1, &next), pin: count % 2 == 0 ? .vertical : .horizontal)
    }

    func testNewcomersAreDroppedFirst() {
        let (input, floors) = pairThatClashes()
        guard let result = dropped(LayoutFit.judge(request(input, floors, newcomers: [3]))) else { return }
        XCTAssertEqual(result.drop, [3])
        XCTAssertEqual(ids(result.rest), [1, 2])
    }

    func testTheBiggestEvidenceFloorIsDroppedFirst() {
        // three windows that clash pairwise, and a big guess that clashes with nothing
        let input = tree(split(split(leaf(1), leaf(2)), split(leaf(3), leaf(4))))
        let floors = [CGWindowID(1): observed(620, 620), 2: observed(610, 610), 3: observed(600, 600),
                      4: seeded(900, 900)]
        guard let result = dropped(LayoutFit.judge(request(input, floors))) else { return }
        XCTAssertEqual(result.drop, [1, 2])
        XCTAssertEqual(ids(result.rest), [3, 4])
    }

    func testAProtectedWindowIsDroppedOnlyWithoutAChoice() {
        let pair = tree(split(leaf(1), leaf(2)))
        let floors = [CGWindowID(1): observed(600, 600), 2: observed(590, 590)]
        guard let spared = dropped(LayoutFit.judge(request(pair, floors, protected: [1]))) else { return }
        XCTAssertEqual(spared.drop, [2])

        // a protected window that fits nowhere goes, and only it
        let floors2 = [CGWindowID(1): observed(1100, 100), 2: observed(300, 300)]
        guard let forced = dropped(LayoutFit.judge(request(tree(split(leaf(1), leaf(2))), floors2,
                                                           protected: [1]))) else { return }
        XCTAssertEqual(forced.drop, [1])
        XCTAssertEqual(ids(forced.rest), [2])
    }

    func testRestFitsWithoutTheDroppedWindows() {
        let (input, floors) = pairThatClashes()
        guard let result = dropped(LayoutFit.judge(request(input, floors))) else { return }
        XCTAssertTrue(ids(result.rest).isDisjoint(with: result.drop))
        XCTAssertEqual(ids(result.rest).union(result.drop), ids(input))
        assertFloorsHold(result.rest, floors)
        XCTAssertEqual(fitted(LayoutFit.judge(request(result.rest, floors))).map { $0 === result.rest }, true)
    }

    private func balanced(_ depth: Int, _ next: inout CGWindowID) -> BSPNode {
        if depth == 0 {
            next += 1
            return leaf(next)
        }
        let left = balanced(depth - 1, &next), right = balanced(depth - 1, &next)
        return split(left, right, pin: depth % 2 == 1 ? .horizontal : .vertical, automatic: true)
    }

    func testALargeTreeDropsInOrderUntilTheRestFits() {
        // equal floors drop the higher id first. the last drop was needed:
        // without it the rest still does not fit on its own shape
        let hd = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        var next: CGWindowID = 0
        let input = tree(split(balanced(3, &next), balanced(2, &next), pin: .horizontal, automatic: true))
        var floors: [CGWindowID: LayoutFit.Floor] = [:]
        for window in input.allWindows { floors[window.windowID] = observed(600, 450) }
        guard let result = dropped(LayoutFit.judge(request(input, floors, rect: hd))) else { return }
        assertFloorsHold(result.rest, floors, rect: hd)
        XCTAssertEqual(ids(result.rest).union(result.drop), ids(input))
        XCTAssertEqual(result.drop, (1...12).reversed().prefix(result.drop.count).map { CGWindowID($0) })
        var almost = input
        for id in result.drop.dropLast() { almost = almost.candidateTree(removing: id)! }
        XCTAssertNotNil(refusal(LayoutFit.judge(request(almost, floors, policy: .user, rect: hd))))
    }

    func testOneHundredTwentyEightWindowsWhereNothingFitsStayCheap() {
        // maxDepth 7 allows 128 tiles. few 600 pt windows fit a 1920x1080
        // screen; 130 pt ones fit only after some go
        let hd = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        for floor in [observed(600, 600), observed(130, 100)] {
            var next: CGWindowID = 0
            let input = tree(balanced(7, &next))
            var floors: [CGWindowID: LayoutFit.Floor] = [:]
            for window in input.allWindows { floors[window.windowID] = floor }
            let started = Date()
            let verdict = LayoutFit.judge(request(input, floors, rect: hd, maxDepth: 7))
            let took = Date().timeIntervalSince(started)
            guard let result = dropped(verdict) else { return }
            assertFloorsHold(result.rest, floors, rect: hd)
            XCTAssertFalse(result.rest.allWindows.isEmpty)
            // generous: a Debug build on a loaded machine
            XCTAssertLessThan(took, 2.0, "\(floor.size)")
        }
    }

    // MARK: - arrivals

    /// windows 1 and 2 fit under the user's pin. window 3 fits only if the pin gives way
    private func pinnedPairAndArrival() -> (BSPTree, [CGWindowID: LayoutFit.Floor]) {
        (tree(split(leaf(1), split(leaf(2), leaf(3)), pin: .horizontal)),
         [1: observed(600, 300), 2: observed(300, 300), 3: observed(900, 300)])
    }

    func testAnArrivalNeverMakesAUserPinGiveWay() {
        let (input, floors) = pinnedPairAndArrival()
        guard let result = dropped(LayoutFit.judge(request(input, floors, newcomers: [3]))) else { return }
        XCTAssertEqual(result.drop, [3])
        XCTAssertEqual(result.rest.root.splitOverride, .horizontal)
        XCTAssertFalse(result.rest.root.splitOverrideIsAutomatic)

        // the same tree with no arrival lets the pin give way
        XCTAssertNotNil(reshaped(LayoutFit.judge(request(input, floors)), .droppedUserPins))
    }

    func testAnArrivalNeverRebuildsTheIncumbents() {
        let (chain, floors) = chainOfFour()
        guard let result = dropped(LayoutFit.judge(request(chain, floors, newcomers: [4]))) else { return }
        XCTAssertEqual(result.drop, [4])
        // still the chain: 1 beside the stack of 2 over 3
        XCTAssertEqual(result.rest.root.left?.window?.windowID, 1)
        XCTAssertEqual(result.rest.root.right?.left?.window?.windowID, 2)
        XCTAssertEqual(result.rest.root.right?.right?.window?.windowID, 3)

        XCTAssertNotNil(reshaped(LayoutFit.judge(request(chain, floors)), .rebuilt))
    }

    func testAnArrivalNeverFlipsAUserPinOnlyItBlocks() {
        // the incumbents need pin 10 to give way on their own. pin 11 is in
        // the way only of the newcomer, window 5
        let top = split(leaf(1), leaf(2), pin: .horizontal)
        let pair = split(leaf(3), leaf(4), pin: .horizontal)
        let bottom = split(pair, leaf(5), pin: .horizontal, automatic: true)
        let input = tree(split(top, bottom, pin: .vertical))
        let floors = [CGWindowID(1): observed(600, 150), 2: observed(600, 150),
                      3: observed(450, 150), 4: observed(450, 150), 5: observed(500, 650)]

        guard let result = dropped(LayoutFit.judge(request(input, floors, newcomers: [5]))) else { return }
        XCTAssertEqual(result.drop, [5])
        XCTAssertEqual(result.rest.root.left!.splitOverride, .vertical)
        XCTAssertTrue(result.rest.root.left!.splitOverrideIsAutomatic)
        // the pair of 3 and 4 keeps the user's pin
        let kept = result.rest.root.right!
        XCTAssertEqual(kept.splitOverride, .horizontal)
        XCTAssertFalse(kept.splitOverrideIsAutomatic)
        XCTAssertEqual(Set(kept.allWindows().map(\.windowID)), [3, 4])
        assertFloorsHold(result.rest, floors)

        // with no arrival both pins give way
        guard let both = reshaped(LayoutFit.judge(request(input, floors)), .droppedUserPins) else { return }
        XCTAssertEqual(ids(both), [1, 2, 3, 4, 5])
        XCTAssertEqual(both.root.right!.left!.splitOverride, .vertical)
    }

    func testANewcomerGoesBeforeTheIncumbentsReshape() {
        // window 1 needs the user's side-by-side root to stack. window 3, new,
        // goes first; the user's pin then gives way for windows 1 and 2 alone
        let input = tree(split(leaf(1), split(leaf(2), leaf(3), ratio: 0.7, userSet: true), pin: .horizontal))
        let floors = [CGWindowID(1): observed(900, 100), 2: observed(100, 100), 3: observed(400, 100)]
        guard let result = dropped(LayoutFit.judge(request(input, floors, newcomers: [3]))) else { return }
        XCTAssertEqual(result.drop, [3])
        XCTAssertEqual(ids(result.rest), [1, 2])
        XCTAssertEqual(result.rest.root.splitOverride, .vertical)
        XCTAssertTrue(result.rest.root.splitOverrideIsAutomatic)
        assertFloorsHold(result.rest, floors)
    }

    func testAWindowThatFitsNowhereGoesFirstNewcomerOrNot() {
        // window 1 fits nowhere. window 2, a newcomer, fits alone and stays
        let pair = tree(split(leaf(1), leaf(2)))
        var floors = [CGWindowID(1): observed(2000, 2000), 2: observed(100, 100)]
        guard let alone = dropped(LayoutFit.judge(request(pair, floors, newcomers: [2]))) else { return }
        XCTAssertEqual(alone.drop, [1])
        XCTAssertEqual(ids(alone.rest), [2])

        // window 3 fits beside window 2, so both stay, with or without an arrival
        floors[3] = observed(100, 100)
        let three = tree(split(leaf(1), split(leaf(2), leaf(3))))
        for newcomers in [Set<CGWindowID>([2]), []] {
            guard let result = dropped(LayoutFit.judge(request(three, floors, newcomers: newcomers))) else { return }
            XCTAssertEqual(result.drop, [1])
            XCTAssertEqual(ids(result.rest), [2, 3])
        }
    }

    func testOnlyNewcomersGetTheWholeLadder() {
        // an empty key's windows are all new. they are judged as incumbents:
        // rebuilt when that fits, else dropped one at a time, never all at once
        let (chain, floors) = chainOfFour()
        guard let grid = reshaped(LayoutFit.judge(request(chain, floors, newcomers: [1, 2, 3, 4])),
                                  .rebuilt) else { return }
        XCTAssertEqual(ids(grid), [1, 2, 3, 4])

        let (input, clash) = pairThatClashes()
        guard let result = dropped(LayoutFit.judge(request(input, clash, newcomers: [1, 2, 3]))) else { return }
        XCTAssertEqual(result.drop, [1, 2])
        XCTAssertEqual(ids(result.rest), [3])
    }

    func testASplitKeepsItsAxisWhenANeighborResizes() {
        // the root must give window 1 its 450. the pair of 2 and 3 then sits in
        // 550x600, where its own aspect would stack it. it keeps side by side
        // with an automatic pin, and its 0.7 already holds, so it stays
        let rect = CGRect(x: 0, y: 0, width: 1000, height: 600)
        let input = tree(split(leaf(1), split(leaf(2), leaf(3), ratio: 0.7), ratio: 0.3,
                               pin: .horizontal, userSet: true))
        let floors = [CGWindowID(1): observed(450, 550)]
        for policy in [LayoutFit.Policy.user, .automatic] {
            guard let result = fitted(LayoutFit.judge(request(input, floors, policy: policy, rect: rect, gap: 0)))
            else { return }
            XCTAssertEqual(result.root.splitRatio, 0.45, accuracy: 0.0001)
            XCTAssertEqual(result.root.right!.splitOverride, .horizontal)
            XCTAssertTrue(result.root.right!.splitOverrideIsAutomatic)
            XCTAssertEqual(result.root.right!.splitRatio, 0.7)
            assertFloorsHold(result, floors, rect: rect, gap: 0)
        }
    }

    func testATreeThatHoldsOnlyWithinTheSlackMovesToTheFullFloor() {
        // 496 for window 1's 499 fits within the slack. the ratio still moves
        // to the full floor
        let input = tree(split(leaf(1), leaf(2)))
        let floors = [CGWindowID(1): observed(499, 100)]
        guard let result = fitted(LayoutFit.judge(request(input, floors))) else { return }
        XCTAssertFalse(result === input)
        XCTAssertEqual(result.root.splitRatio, 0.503, accuracy: 0.0001)
        XCTAssertEqual(input.root.splitRatio, 0.5)
    }

    private func hasPending(_ node: BSPNode) -> Bool {
        node.pendingSplitRatio != nil
            || node.left.map(hasPending) == true || node.right.map(hasPending) == true
    }

    // MARK: - purity

    private struct State: Equatable {
        let fingerprint: BSPTree.StructuralFingerprint
        let automatic: [Bool]
        let nodes: [ObjectIdentifier]
        let lastLayoutRect: CGRect?
    }

    private func state(_ tree: BSPTree) -> State {
        var automatic: [Bool] = []
        var nodes: [ObjectIdentifier] = []
        func walk(_ node: BSPNode) {
            automatic.append(node.splitOverrideIsAutomatic)
            nodes.append(ObjectIdentifier(node))
            if let left = node.left { walk(left) }
            if let right = node.right { walk(right) }
        }
        walk(tree.root)
        return State(fingerprint: tree.structuralFingerprint(), automatic: automatic, nodes: nodes,
                     lastLayoutRect: tree.lastLayoutRect)
    }

    func testJudgeNeverMutatesItsInput() {
        var cases: [LayoutFit.Request] = []
        let ratio = tree(split(leaf(1), leaf(2), pin: .horizontal, automatic: true))
        cases.append(request(ratio, [1: observed(600, 100)]))
        let messages = tree(split(leaf(1), leaf(2)))
        cases.append(request(messages, [1: observed(639, 400), 2: observed(1064, 400)]))
        let pinned = tree(split(leaf(1), leaf(2), pin: .horizontal))
        cases.append(request(pinned, [1: observed(600, 300), 2: observed(600, 300)]))
        cases.append(request(pinned, [1: observed(600, 300), 2: observed(600, 300)], policy: .user))
        let (chain, chainFloors) = chainOfFour()
        cases.append(request(chain, chainFloors))
        cases.append(request(chain, chainFloors, newcomers: [4]))
        let (clash, clashFloors) = pairThatClashes()
        cases.append(request(clash, clashFloors))

        for (index, req) in cases.enumerated() {
            req.tree.lastLayoutRect = CGRect(x: 0, y: 0, width: 10, height: 20)
            let before = state(req.tree)
            let verdict = LayoutFit.judge(req)
            XCTAssertEqual(state(req.tree), before, "case \(index)")
            if let result = verdict.tree, result !== req.tree {
                XCTAssertTrue(Set(state(result).nodes).isDisjoint(with: before.nodes), "case \(index) shares nodes")
            }
        }
    }

    func testHeldMembersKeepTheirLeaves() {
        // window 4 is held: the engine writes nothing to it, but it keeps its leaf
        let (chain, floors) = chainOfFour()
        guard let grid = reshaped(LayoutFit.judge(request(chain, floors)), .rebuilt) else { return }
        XCTAssertTrue(grid.allWindows.contains { $0.windowID == 4 })

        // and its own floor is judged like any other
        let pair = tree(split(leaf(1), leaf(4)))
        guard let stacked = reshaped(LayoutFit.judge(request(pair, [4: observed(900, 300)])),
                                     .flippedAxes) else { return }
        XCTAssertEqual(ids(stacked), [1, 4])
    }

    // MARK: - in place

    func testStandsOnUsesOnePointTolerance() {
        let window = makeWindow(id: 1)
        let target = CGRect(x: 100, y: 50, width: 400, height: 300)
        let layouts = [(window, target)]
        XCTAssertTrue(LayoutFit.standsOn(layouts, originals: [1: target.offsetBy(dx: 1, dy: -1)], tolerance: 1))
        XCTAssertTrue(LayoutFit.standsOn(layouts, originals: [1: CGRect(x: 100, y: 50, width: 401, height: 299)],
                                         tolerance: 1))
        XCTAssertFalse(LayoutFit.standsOn(layouts, originals: [1: target.offsetBy(dx: 1.5, dy: 0)], tolerance: 1))
        XCTAssertFalse(LayoutFit.standsOn(layouts, originals: [1: CGRect(x: 100, y: 50, width: 402, height: 300)],
                                          tolerance: 1))
        XCTAssertFalse(LayoutFit.standsOn(layouts, originals: [:], tolerance: 1))
        XCTAssertFalse(LayoutFit.standsOn([], originals: [1: target], tolerance: 1))
    }

    // MARK: - agreement with brute force

    /// splitmix64, so the cases are the same on every run
    private struct Seeded {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func unit() -> CGFloat { CGFloat(next() >> 11) / CGFloat(1 << 53) }
        mutating func below(_ bound: Int) -> Int { Int(next() % UInt64(bound)) }
    }

    private func randomShape(_ leaves: Int, _ next: inout CGWindowID, _ rng: inout Seeded) -> BSPNode {
        if leaves == 1 {
            next += 1
            return leaf(next)
        }
        let leftCount = 1 + rng.below(leaves - 1)
        let left = randomShape(leftCount, &next, &rng)
        let right = randomShape(leaves - leftCount, &next, &rng)
        let ratio = 0.15 + 0.7 * rng.unit()
        switch rng.below(3) {
        case 0: return split(left, right, ratio: ratio)
        case 1: return split(left, right, ratio: ratio, pin: .horizontal, automatic: true)
        default: return split(left, right, ratio: ratio, pin: .vertical, automatic: true)
        }
    }

    private func internalNodes(_ node: BSPNode) -> [BSPNode] {
        guard node.window == nil, let left = node.left, let right = node.right else { return [] }
        return [node] + internalNodes(left) + internalNodes(right)
    }

    /// every axis assignment, every 0.1% ratio from 0.15 to 0.85 (finer than
    /// the plan's 1%, so an error the size of a gap shows). a side only
    /// gains room as its share grows, so each split binary-searches the
    /// smallest grid ratio its left side fits and checks the right side there.
    /// returns the ratios and axes it found
    private func bruteForce(_ root: BSPNode, inner: CGSize, gap: CGFloat,
                            floors: [CGWindowID: CGSize],
                            keepingUserPins: Bool = false) -> [ObjectIdentifier: (SplitDirection, CGFloat)]? {
        let all = internalNodes(root)
        let isUserPin: (BSPNode) -> Bool = { $0.splitOverride != nil && !$0.splitOverrideIsAutomatic }
        let nodes = keepingUserPins ? all.filter { !isUserPin($0) } : all
        for mask in 0..<(1 << nodes.count) {
            var axes: [ObjectIdentifier: SplitDirection] = [:]
            for node in all where keepingUserPins && isUserPin(node) {
                axes[ObjectIdentifier(node)] = node.splitOverride
            }
            for (bit, node) in nodes.enumerated() {
                axes[ObjectIdentifier(node)] = mask & (1 << bit) == 0 ? .horizontal : .vertical
            }
            if let ratios = gridSearch(root, inner, axes, gap, floors) {
                var witness: [ObjectIdentifier: (SplitDirection, CGFloat)] = [:]
                for (key, axis) in axes { witness[key] = (axis, ratios[key]!) }
                return witness
            }
        }
        return nil
    }

    private func gridSearch(_ node: BSPNode, _ size: CGSize, _ axes: [ObjectIdentifier: SplitDirection],
                            _ gap: CGFloat, _ floors: [CGWindowID: CGSize]) -> [ObjectIdentifier: CGFloat]? {
        if let window = node.window {
            let floor = floors[window.windowID] ?? .zero
            let slack = TilingConfig.minSizeConflictSlackPx
            return floor.width <= size.width + slack && floor.height <= size.height + slack ? [:] : nil
        }
        guard let left = node.left, let right = node.right else { return [:] }
        let axis = axes[ObjectIdentifier(node)]!
        func sides(_ step: Int) -> (CGSize, CGSize) {
            let ratio = CGFloat(step) / 1000
            let span = axis == .horizontal ? size.width : size.height
            let first = span * ratio - gap / 2, second = span - span * ratio - gap / 2
            return axis == .horizontal
                ? (CGSize(width: first, height: size.height), CGSize(width: second, height: size.height))
                : (CGSize(width: size.width, height: first), CGSize(width: size.width, height: second))
        }
        var low = 150, high = 851
        while low < high {
            let mid = (low + high) / 2
            if gridSearch(left, sides(mid).0, axes, gap, floors) != nil { high = mid } else { low = mid + 1 }
        }
        guard low <= 850,
              let leftRatios = gridSearch(left, sides(low).0, axes, gap, floors),
              let rightRatios = gridSearch(right, sides(low).1, axes, gap, floors) else { return nil }
        return leftRatios.merging(rightRatios) { a, _ in a }
            .merging([ObjectIdentifier(node): CGFloat(low) / 1000]) { a, _ in a }
    }

    private func depth(_ node: BSPNode) -> Int {
        guard node.window == nil, let left = node.left, let right = node.right else { return 0 }
        return 1 + max(depth(left), depth(right))
    }

    func testRandomSmallTreesAgreeWithBruteForce() {
        var rng = Seeded(state: 0x4C41_594F_5554_4649)
        var claimed = 0, refused = 0, nearMisses = 0
        let cases = 400

        for index in 0..<cases {
            var next: CGWindowID = 0
            let input = tree(randomShape(1 + rng.below(5), &next, &rng))
            let rect = CGRect(x: CGFloat(rng.below(3)) * 100, y: CGFloat(rng.below(2)) * 25,
                              width: 700 + CGFloat(rng.below(14)) * 100,
                              height: 500 + CGFloat(rng.below(10)) * 100)
            let gap = CGFloat([0, 8, 16][rng.below(3)])
            let padding = CGFloat([0, 8, 20][rng.below(3)])
            var floors: [CGWindowID: LayoutFit.Floor] = [:]
            for window in input.allWindows where rng.below(4) != 0 {
                floors[window.windowID] = observed(rng.unit() * rect.width * 0.8,
                                                   rng.unit() * rect.height * 0.8)
            }
            let sizes = floors.mapValues(\.size)
            let inner = rect.insetBy(dx: padding, dy: padding).size

            let verdict = LayoutFit.judge(request(input, floors, policy: .user, rect: rect,
                                                  gap: gap, padding: padding))
            let claim: BSPTree?
            switch verdict {
            case .fits(let t), .reshaped(let t, .flippedAxes): claim = t
            case .refused: claim = nil
            default:
                XCTFail("case \(index): user policy returned \(verdict)")
                continue
            }

            // the oracle's witness, laid out by the real layout code
            let found = bruteForce(input.root, inner: inner, gap: gap, floors: sizes)
            if let found {
                let witness = input.deepClone()
                for (original, copy) in zip(internalNodes(input.root), internalNodes(witness.root)) {
                    let (axis, ratio) = found[ObjectIdentifier(original)]!
                    copy.splitOverride = axis
                    copy.splitRatio = ratio
                }
                assertFloorsHold(witness, floors, rect: rect, gap: gap, padding: padding)
            }

            if let claim {
                claimed += 1
                // a claim is a layout that really holds every floor, of the same windows
                assertFloorsHold(claim, floors, rect: rect, gap: gap, padding: padding)
                XCTAssertEqual(ids(claim), ids(input), "case \(index)")
                // and the grid finds one too once rounding to it is allowed for
                let margin = CGFloat(depth(input.root)) * 0.001 * max(inner.width, inner.height) + 1
                let loosened = sizes.mapValues {
                    CGSize(width: max(0, $0.width - margin), height: max(0, $0.height - margin))
                }
                XCTAssertNotNil(bruteForce(input.root, inner: inner, gap: gap, floors: loosened),
                                "case \(index): a fit the grid cannot come near")
                if found == nil { nearMisses += 1 }
            } else {
                refused += 1
                // every grid fit is a real fit, so a refusal means the grid found none
                XCTAssertNil(found, "case \(index): refused a tree the grid fits")
            }
        }

        // both answers come up often, so the test can fail either way
        XCTAssertGreaterThan(claimed, cases / 5)
        XCTAssertGreaterThan(refused, cases / 5)
        XCTAssertLessThan(nearMisses, cases / 10)
    }

    // MARK: - automatic policy against brute force

    private func randomPinnedShape(_ leaves: Int, _ next: inout CGWindowID, _ rng: inout Seeded) -> BSPNode {
        if leaves == 1 {
            next += 1
            return leaf(next)
        }
        let leftCount = 1 + rng.below(leaves - 1)
        let left = randomPinnedShape(leftCount, &next, &rng)
        let right = randomPinnedShape(leaves - leftCount, &next, &rng)
        let ratio = 0.15 + 0.7 * rng.unit()
        switch rng.below(5) {
        case 0: return split(left, right, ratio: ratio)
        case 1: return split(left, right, ratio: ratio, pin: .horizontal, automatic: true)
        case 2: return split(left, right, ratio: ratio, pin: .vertical, automatic: true)
        case 3: return split(left, right, ratio: ratio, pin: .horizontal)
        default: return split(left, right, ratio: ratio, pin: .vertical)
        }
    }

    /// 0 fits, 1 flipped axes, 2 dropped user pins, 3 rebuilt, 4 + n dropped n
    private func level(_ verdict: LayoutFit.Verdict) -> Int {
        switch verdict {
        case .fits: return 0
        case .reshaped(_, .flippedAxes): return 1
        case .reshaped(_, .droppedUserPins): return 2
        case .reshaped(_, .rebuilt): return 3
        case .cannotFit(let drop, _): return 4 + drop.count
        case .refused: return -1
        }
    }

    func testAutomaticPolicyAgreesWithBruteForce() {
        var rng = Seeded(state: 0x4155_544F_4D41_5449)
        var seen = [Int: Int]()
        let cases = 300

        for index in 0..<cases {
            var next: CGWindowID = 0
            let input = tree(randomPinnedShape(1 + rng.below(5), &next, &rng))
            let rect = CGRect(x: 0, y: CGFloat(rng.below(2)) * 25,
                              width: 700 + CGFloat(rng.below(14)) * 100,
                              height: 500 + CGFloat(rng.below(10)) * 100)
            let gap = CGFloat([0, 8, 16][rng.below(3)])
            let padding = CGFloat([0, 8][rng.below(2)])
            var floors: [CGWindowID: LayoutFit.Floor] = [:]
            for window in input.allWindows {
                let size = (rng.unit() * rect.width * 0.8, rng.unit() * rect.height * 0.8)
                switch rng.below(4) {
                case 0: break
                case 1: floors[window.windowID] = seeded(size.0, size.1)
                default: floors[window.windowID] = observed(size.0, size.1)
                }
            }
            let evidence = floors.filter { $0.value.isEvidence }
            let sizes = evidence.mapValues(\.size)
            let inner = rect.insetBy(dx: padding, dy: padding).size
            func judged(_ table: [CGWindowID: LayoutFit.Floor], _ policy: LayoutFit.Policy) -> LayoutFit.Verdict {
                LayoutFit.judge(request(input, table, policy: policy, rect: rect, gap: gap, padding: padding))
            }

            let verdict = judged(floors, .automatic)
            let withoutGuesses = judged(evidence, .automatic)
            seen[min(level(verdict), 4), default: 0] += 1

            // the floor rule: a guess never makes things worse. it can only
            // help the rebuild's order
            let ours = level(verdict), theirs = level(withoutGuesses)
            if theirs < 3 {
                XCTAssertEqual(ours, theirs, "case \(index)")
            } else if theirs == 3 {
                XCTAssertEqual(ours, 3, "case \(index)")
            } else {
                XCTAssertTrue(ours == 3 || ours == theirs, "case \(index): \(ours) vs \(theirs)")
            }
            if case .refused = judged(floors, .user) {
                if case .refused = judged(evidence, .user) {} else { XCTFail("case \(index): a guess refused") }
            }

            let keptPins = bruteForce(input.root, inner: inner, gap: gap, floors: sizes, keepingUserPins: true) != nil
            let freed = bruteForce(input.root, inner: inner, gap: gap, floors: sizes) != nil
            if keptPins { XCTAssertLessThanOrEqual(ours, 1, "case \(index): steps 1-2 missed a fit") }
            if freed { XCTAssertLessThanOrEqual(ours, 2, "case \(index): step 3 missed a fit") }

            switch verdict {
            case .fits(let tree), .reshaped(let tree, _):
                assertFloorsHold(tree, floors, rect: rect, gap: gap, padding: padding)
                XCTAssertEqual(ids(tree), ids(input), "case \(index)")
            case .cannotFit(let drop, let rest):
                assertFloorsHold(rest, floors, rect: rect, gap: gap, padding: padding)
                XCTAssertEqual(ids(rest).union(drop), ids(input), "case \(index)")
                XCTAssertTrue(ids(rest).isDisjoint(with: drop), "case \(index)")
                // drops go one at a time until the rest fits, so the last one
                // was needed: without it, the grid finds no fit for the rest
                var almost = input
                for id in drop.dropLast() { almost = almost.candidateTree(removing: id)! }
                XCTAssertNil(bruteForce(almost.root, inner: inner, gap: gap, floors: sizes),
                             "case \(index): dropped \(drop) when fewer would fit")
                // and the rest is empty only when its last window fits nowhere
                if rest.allWindows.isEmpty, let last = drop.last {
                    let floor = sizes[last] ?? .zero
                    XCTAssertTrue(floor.width > inner.width + 5 || floor.height > inner.height + 5,
                                  "case \(index): dropped everything")
                }
            case .refused:
                XCTFail("case \(index): automatic policy refused")
            }
        }

        // every kind of answer comes up, so the test can fail each way
        for kind in 0...4 { XCTAssertGreaterThan(seen[kind, default: 0], 0, "verdict level \(kind) never seen") }
        XCTAssertGreaterThan(seen[0, default: 0] + seen[1, default: 0], cases / 5)
        XCTAssertGreaterThan(seen[4, default: 0], cases / 15, "\(seen)")
    }

    // MARK: - large random trees

    func testLargeRandomTreesNeverDropEveryWindow() {
        // up to 128 windows, two fifths of the splits pinned by the user. one
        // case in four has a window that fits nowhere; every other floor is
        // within 0.8 of the rect. one case in eight is past 64 windows
        var rng = Seeded(state: 12345)
        let cases = 80
        var drops = 0, worst: TimeInterval = 0
        for index in 0..<cases {
            var next: CGWindowID = 0
            let count = index % 8 == 7 ? 65 + rng.below(64) : 2 + rng.below(63)
            let input = tree(randomPinnedShape(count, &next, &rng))
            let rect = CGRect(x: 0, y: 0, width: 800 + CGFloat(rng.below(12)) * 100,
                              height: 600 + CGFloat(rng.below(8)) * 100)
            let scale = 0.1 + rng.unit() * 0.7
            var floors: [CGWindowID: LayoutFit.Floor] = [:]
            for window in input.allWindows where rng.below(5) != 0 {
                floors[window.windowID] = observed(rng.unit() * rect.width * scale,
                                                   rng.unit() * rect.height * scale)
            }
            var nowhere: Set<CGWindowID> = []
            if rng.below(4) == 0 {
                let id = CGWindowID(1 + rng.below(count))
                nowhere.insert(id)
                floors[id] = rng.below(2) == 0 ? observed(rect.width * 1.2, 100) : observed(100, rect.height * 1.2)
            }
            var newcomers: Set<CGWindowID> = []
            if rng.below(3) == 0 { newcomers.insert(CGWindowID(1 + rng.below(count))) }

            let started = Date()
            let verdict = LayoutFit.judge(request(input, floors, rect: rect, maxDepth: 7, newcomers: newcomers))
            worst = max(worst, Date().timeIntervalSince(started))
            let result: BSPTree
            switch verdict {
            case .fits(let tree), .reshaped(let tree, _):
                XCTAssertEqual(ids(tree), ids(input), "case \(index)")
                XCTAssertTrue(nowhere.isEmpty, "case \(index)")
                result = tree
            case .cannotFit(let drop, let rest):
                drops += 1
                XCTAssertFalse(rest.allWindows.isEmpty, "case \(index): dropped every window")
                XCTAssertEqual(Set(drop.prefix(nowhere.count)), nowhere, "case \(index)")
                XCTAssertEqual(ids(rest).union(drop), ids(input), "case \(index)")
                XCTAssertTrue(ids(rest).isDisjoint(with: drop), "case \(index)")
                result = rest
            case .refused:
                XCTFail("case \(index): automatic policy refused")
                continue
            }
            // a claimed fit holds on the real layout, pending ratios applied
            XCTAssertFalse(hasPending(result.root), "case \(index)")
            assertFloorsHold(result, floors, rect: rect)
        }
        XCTAssertGreaterThan(drops, cases / 10)
        // generous: a Debug build on a loaded machine
        XCTAssertLessThan(worst, 2.0)
    }

    // MARK: - properties on small trees

    private struct SmallCase {
        let tree: BSPTree
        let floors: [CGWindowID: LayoutFit.Floor]
        let rect: CGRect
        let gap: CGFloat
        let padding: CGFloat
        let newcomers: Set<CGWindowID>
        let protected: Set<CGWindowID>

        var inner: CGRect { rect.insetBy(dx: padding, dy: padding) }
    }

    /// 2-8 windows, user and automatic pins, user ratios, every kind of floor.
    /// some floors are larger than the rect, some cases hold only within the
    /// slack, and some bring newcomers, up to every window
    private func smallCase(_ rng: inout Seeded) -> SmallCase {
        func shape(_ leaves: Int, _ next: inout CGWindowID) -> BSPNode {
            if leaves == 1 {
                next += 1
                return leaf(next)
            }
            let leftCount = 1 + rng.below(leaves - 1)
            let left = shape(leftCount, &next), right = shape(leaves - leftCount, &next)
            let ratio = 0.15 + 0.7 * rng.unit()
            let userSet = rng.below(3) == 0
            switch rng.below(5) {
            case 0: return split(left, right, ratio: ratio, userSet: userSet)
            case 1: return split(left, right, ratio: ratio, pin: .horizontal, automatic: true, userSet: userSet)
            case 2: return split(left, right, ratio: ratio, pin: .vertical, automatic: true, userSet: userSet)
            case 3: return split(left, right, ratio: ratio, pin: .horizontal, userSet: userSet)
            default: return split(left, right, ratio: ratio, pin: .vertical, userSet: userSet)
            }
        }
        var next: CGWindowID = 0
        let input = tree(shape(2 + rng.below(7), &next))
        let rect = CGRect(x: CGFloat(rng.below(2)) * 100, y: 25, width: 600 + CGFloat(rng.below(16)) * 100,
                          height: 400 + CGFloat(rng.below(12)) * 100)
        let gap = CGFloat([0, 8, 13][rng.below(3)]), padding = CGFloat([0, 8][rng.below(2)])
        let scale = 0.2 + rng.unit() * 0.6
        var floors: [CGWindowID: LayoutFit.Floor] = [:]
        for window in input.allWindows {
            var size = CGSize(width: rng.unit() * rect.width * scale, height: rng.unit() * rect.height * scale)
            // one in ten fits nowhere
            if rng.below(10) == 0 {
                if rng.below(2) == 0 { size.width = rect.width * (1.05 + rng.unit() * 0.4) }
                else { size.height = rect.height * (1.05 + rng.unit() * 0.4) }
            }
            switch rng.below(6) {
            case 0: break
            case 1: floors[window.windowID] = LayoutFit.Floor(size: size, provenance: .seeded)
            case 2: floors[window.windowID] = LayoutFit.Floor(size: size, provenance: nil)
            case 3: floors[window.windowID] = LayoutFit.Floor(size: size, provenance: .appHint)
            default: floors[window.windowID] = LayoutFit.Floor(size: size, provenance: .observed)
            }
        }
        // one in four holds only within the slack: each evidence floor sits
        // 1-4 pt past its slot on one side
        if rng.below(4) == 0 {
            for (window, slot) in input.layout(in: rect, gap: gap, padding: padding) {
                guard floors[window.windowID]?.isEvidence == true else { continue }
                let over = 1 + rng.unit() * 3, wide = rng.below(2) == 0
                let size = CGSize(width: wide ? slot.width + over : slot.width * rng.unit(),
                                  height: wide ? slot.height * rng.unit() : slot.height + over)
                floors[window.windowID] = observed(size.width, size.height)
            }
        }
        let ids = input.allWindows.map(\.windowID)
        var newcomers: Set<CGWindowID> = []
        switch rng.below(4) {
        case 0: newcomers = [ids[rng.below(ids.count)]]
        case 1: newcomers = Set(ids.filter { _ in rng.below(2) == 0 })
        case 2: newcomers = Set(ids)
        default: break
        }
        let protected: Set<CGWindowID> = rng.below(3) == 0 ? [ids[rng.below(ids.count)]] : []
        return SmallCase(tree: input, floors: floors, rect: rect, gap: gap, padding: padding,
                         newcomers: newcomers, protected: protected)
    }

    private func judged(_ small: SmallCase, _ policy: LayoutFit.Policy,
                        floors: [CGWindowID: LayoutFit.Floor]? = nil) -> LayoutFit.Verdict {
        LayoutFit.judge(request(small.tree, floors ?? small.floors, policy: policy, rect: small.rect,
                                gap: small.gap, padding: small.padding, maxDepth: 7,
                                newcomers: small.newcomers, protected: small.protected))
    }

    /// every knob of a subtree, top down
    private func knobs(_ node: BSPNode) -> [String] {
        internalNodes(node).map {
            "\($0.splitRatio) \($0.userSetRatio) \(String(describing: $0.splitOverride)) \($0.splitOverrideIsAutomatic)"
        }
    }

    /// the subtree laid out its own way in `frame` meets every evidence floor in full
    private func holdsInFull(_ node: BSPNode, in frame: CGRect, _ floors: [CGWindowID: LayoutFit.Floor],
                             gap: CGFloat) -> Bool {
        node.layout(in: frame, gap: gap).allSatisfy { window, slot in
            guard let floor = floors[window.windowID], floor.isEvidence else { return true }
            return floor.size.width <= slot.width + 0.001 && floor.size.height <= slot.height + 0.001
        }
    }

    private func fitsAlone(_ id: CGWindowID, _ small: SmallCase) -> Bool {
        guard let floor = small.floors[id], floor.isEvidence else { return true }
        return floor.size.width <= small.inner.width + 5.001 && floor.size.height <= small.inner.height + 5.001
    }

    /// the axis the real layout gives a split of `tree`
    private func axis(_ node: BSPNode, in tree: BSPTree, _ small: SmallCase) -> SplitDirection {
        node.direction(for: tree.rectForNode(node, in: small.rect, gap: small.gap, padding: small.padding) ?? .zero)
    }

    /// each split's override, its kind and the axis the real layout gives it, top down
    private func shape(_ tree: BSPTree, _ small: SmallCase) -> [String] {
        internalNodes(tree.root).map { node in
            "\(String(describing: node.splitOverride)) \(node.splitOverrideIsAutomatic) \(axis(node, in: tree, small))"
        }
    }

    /// the ratios at `node` that give both sides their full evidence floors,
    /// on the axes and in the frame `tree` lays them out with
    private func fullRange(_ node: BSPNode, in tree: BSPTree, _ small: SmallCase) -> ClosedRange<CGFloat>? {
        guard let frame = tree.rectForNode(node, in: small.rect, gap: small.gap, padding: small.padding),
              let left = node.left, let right = node.right else { return nil }
        let along = axis(node, in: tree, small)
        // minimumExtent takes the slack off; add it back for the full floor
        let full: (HyprWindow) -> CGSize = { window in
            guard let floor = small.floors[window.windowID], floor.isEvidence else { return .zero }
            return CGSize(width: floor.size.width + 5, height: floor.size.height + 5)
        }
        func need(_ side: BSPNode) -> CGFloat {
            let size = LayoutFit.minimumExtent(side, direction: { self.axis($0, in: tree, small) },
                                               gap: small.gap, floor: full)
            return along == .horizontal ? size.width : size.height
        }
        let span = along == .horizontal ? frame.width : frame.height
        let lo = max(TilingConfig.minRatio, (need(left) + small.gap / 2) / span)
        let hi = min(TilingConfig.maxRatio, 1 - (need(right) + small.gap / 2) / span)
        return lo <= hi + 1e-9 ? lo...max(lo, hi) : nil
    }

    private func describe(_ verdict: LayoutFit.Verdict) -> String {
        switch verdict {
        case .fits: return "fits"
        case .reshaped(_, let how): return "reshaped \(how)"
        case .cannotFit(let drop, _): return "drop \(drop)"
        case .refused(let conflict): return "refused \(conflict)"
        }
    }

    /// the result when it has the input's windows in the input's places
    private func sameTopology(_ verdict: LayoutFit.Verdict) -> BSPTree? {
        switch verdict {
        case .fits(let tree), .reshaped(let tree, .flippedAxes), .reshaped(let tree, .droppedUserPins): return tree
        default: return nil
        }
    }

    func testPropertyATreeThatHoldsInFullComesBackAndHeldRatiosStay() {
        var rng = Seeded(state: 0x484F_4C44_5354_4159)
        var whole = 0, held = 0, moved = 0
        for index in 0..<1000 {
            let small = smallCase(&rng)
            let holds = holdsInFull(small.tree.root, in: small.inner, small.floors, gap: small.gap)
            for policy in [LayoutFit.Policy.user, .automatic] {
                let verdict = judged(small, policy)
                if holds {
                    whole += 1
                    guard case .fits(let result) = verdict, result === small.tree else {
                        XCTFail("case \(index) \(policy): held in full, got \(describe(verdict))")
                        continue
                    }
                    // as it was, even where a window with no floor got no room
                    continue
                }
                guard let result = sameTopology(verdict) else { continue }
                for (original, node) in zip(internalNodes(small.tree.root), internalNodes(result.root)) {
                    guard let range = fullRange(node, in: result, small) else { continue }
                    if original.splitRatio >= range.lowerBound - 1e-9, original.splitRatio <= range.upperBound + 1e-9 {
                        held += 1
                        XCTAssertEqual(node.splitRatio, original.splitRatio, "case \(index) \(policy)")
                    } else {
                        // a ratio that held only within the slack, or not at all, moves into the range
                        moved += 1
                        XCTAssertGreaterThanOrEqual(node.splitRatio, range.lowerBound - 1e-9, "case \(index) \(policy)")
                        XCTAssertLessThanOrEqual(node.splitRatio, range.upperBound + 1e-9, "case \(index) \(policy)")
                    }
                }
            }
        }
        XCTAssertGreaterThan(whole, 50)
        XCTAssertGreaterThan(held, 500)
        XCTAssertGreaterThan(moved, 100)
    }

    func testPropertyBGuessesNeverChangeAnAxisAPinOrADrop() {
        var rng = Seeded(state: 0x5345_4544_5348_4150)
        var compared = 0
        for index in 0..<1000 {
            let small = smallCase(&rng)
            let evidence = small.floors.filter { $0.value.isEvidence }
            guard evidence.count < small.floors.count else { continue }
            for policy in [LayoutFit.Policy.user, .automatic] {
                let guessed = judged(small, policy), plain = judged(small, policy, floors: evidence)
                XCTAssertEqual(describe(guessed), describe(plain), "case \(index) \(policy)")
                guard let with = guessed.tree, let without = plain.tree else { continue }
                compared += 1
                XCTAssertEqual(with.allWindows.map(\.windowID), without.allWindows.map(\.windowID),
                               "case \(index) \(policy)")
                XCTAssertEqual(shape(with, small), shape(without, small), "case \(index) \(policy)")
            }
        }
        XCTAssertGreaterThan(compared, 500)
    }

    func testPropertyCTheLayoutIsTheShapeThatWasJudged() {
        // every tree returned meets the evidence floors on the real layout,
        // with nothing pending. a fit lays out every split on the axis it had,
        // and judging the result again changes nothing
        var rng = Seeded(state: 0x4A55_4447_4544_5348)
        var axesChecked = 0, rejudged = 0
        for index in 0..<1000 {
            let small = smallCase(&rng)
            let before = internalNodes(small.tree.root).map { axis($0, in: small.tree, small) }
            for policy in [LayoutFit.Policy.user, .automatic] {
                let verdict = judged(small, policy)
                guard let result = verdict.tree else { continue }
                // the last window stays even when it fits nowhere alone: the
                // one rest that may overflow, and only when no window fit alone
                if case .cannotFit = verdict, result.allWindows.count == 1,
                   small.tree.allWindows.allSatisfy({ !fitsAlone($0.windowID, small) }),
                   !LayoutFit.meetsEvidenceFloors(result, in: small.rect, gap: small.gap, padding: small.padding,
                                                  floor: { small.floors[$0.windowID] ?? .none }) { continue }
                assertFloorsHold(result, small.floors, rect: small.rect, gap: small.gap, padding: small.padding)
                XCTAssertFalse(hasPending(result.root), "case \(index)")
                if case .fits = verdict {
                    let after = internalNodes(result.root).map { axis($0, in: result, small) }
                    XCTAssertEqual(after, before, "case \(index) \(policy)")
                    axesChecked += after.count
                }
                let again = LayoutFit.judge(request(result, small.floors, policy: policy, rect: small.rect,
                                                    gap: small.gap, padding: small.padding, maxDepth: 7))
                guard case .fits(let same) = again else {
                    XCTFail("case \(index) \(policy): judged again, got \(describe(again))")
                    continue
                }
                rejudged += 1
                XCTAssertEqual(knobs(same.root), knobs(result.root), "case \(index) \(policy)")
            }
        }
        XCTAssertGreaterThan(axesChecked, 500)
        XCTAssertGreaterThan(rejudged, 1000)
    }

    func testPropertyDOneWindowStaysWhenAnyFitsAlone() {
        var rng = Seeded(state: 0x4B45_4550_4F4E_4521)
        var withNowhere = 0
        for index in 0..<1000 {
            let small = smallCase(&rng)
            let ids = small.tree.allWindows.map(\.windowID)
            let nowhere = ids.filter { !fitsAlone($0, small) }
            if !nowhere.isEmpty { withNowhere += 1 }
            let verdict = judged(small, .automatic)
            guard let result = verdict.tree else {
                XCTFail("case \(index): automatic policy refused")
                continue
            }
            if nowhere.count < ids.count {
                XCTAssertFalse(result.allWindows.isEmpty, "case \(index): \(describe(verdict))")
            }
            // a window that fits nowhere alone goes first, newcomer or not
            if case .cannotFit(let drop, _) = verdict {
                XCTAssertEqual(Set(drop.prefix(nowhere.count)), Set(nowhere), "case \(index): \(drop)")
            } else {
                XCTAssertTrue(nowhere.isEmpty, "case \(index)")
            }
        }
        XCTAssertGreaterThan(withNowhere, 100)
    }

    func testPropertyEUserPolicyNeverFlipsAUserPinRebuildsOrDrops() {
        var rng = Seeded(state: 0x5553_4552_504F_4C59)
        var trees = 0
        for index in 0..<1000 {
            let small = smallCase(&rng)
            let verdict = judged(small, .user)
            switch verdict {
            case .fits, .reshaped(_, .flippedAxes), .refused: break
            default: XCTFail("case \(index): \(describe(verdict))")
            }
            guard let result = sameTopology(verdict) else { continue }
            trees += 1
            XCTAssertEqual(result.allWindows.map(\.windowID), small.tree.allWindows.map(\.windowID))
            for (original, node) in zip(internalNodes(small.tree.root), internalNodes(result.root))
            where original.splitOverride != nil && !original.splitOverrideIsAutomatic {
                XCTAssertEqual(node.splitOverride, original.splitOverride, "case \(index)")
                XCTAssertFalse(node.splitOverrideIsAutomatic, "case \(index)")
            }
        }
        XCTAssertGreaterThan(trees, 300)
    }

    // MARK: - the tolerance

    private let tolerance = LayoutFit.tolerance

    /// a small case whose evidence floors are random fractions, sized so the
    /// root needs within two thousandths of a point of the padded rect, either
    /// side, on one axis
    private func edgeCase(_ rng: inout Seeded) -> SmallCase {
        let base = smallCase(&rng)
        let axes = Dictionary(uniqueKeysWithValues: internalNodes(base.tree.root).map {
            (ObjectIdentifier($0), axis($0, in: base.tree, base))
        })
        var units: [CGWindowID: CGSize] = [:]
        for window in base.tree.allWindows {
            units[window.windowID] = rng.below(4) == 0 ? .zero
                : CGSize(width: 0.05 + rng.unit(), height: 0.05 + rng.unit())
        }
        func need(_ scale: CGFloat, wide: Bool) -> CGFloat {
            let size = LayoutFit.minimumExtent(base.tree.root, direction: { axes[ObjectIdentifier($0)] ?? .horizontal },
                                               gap: base.gap, floor: { window in
                let unit = units[window.windowID] ?? .zero
                return CGSize(width: unit.width * scale + 5, height: unit.height * scale + 5)
            })
            return wide ? size.width : size.height
        }
        // the scale that makes the need hit `target`
        func scale(to target: CGFloat, wide: Bool) -> CGFloat {
            var low: CGFloat = 0, high = target * 40
            for _ in 0..<200 {
                let mid = (low + high) / 2
                if need(mid, wide: wide) < target { low = mid } else { high = mid }
            }
            return low
        }
        let wide = rng.below(2) == 0
        let inner = base.inner
        let edge = (wide ? inner.width : inner.height) + (rng.unit() - 0.5) * 0.004
        let loose = (wide ? inner.height : inner.width) * (0.3 + rng.unit() * 0.6)
        let tight = scale(to: edge, wide: wide), other = scale(to: loose, wide: !wide)
        var floors: [CGWindowID: LayoutFit.Floor] = [:]
        for (id, unit) in units where unit != .zero {
            let (w, h) = wide ? (tight, other) : (other, tight)
            floors[id] = observed(unit.width * w + 5, unit.height * h + 5)
        }
        return SmallCase(tree: base.tree, floors: floors, rect: base.rect, gap: base.gap, padding: base.padding,
                         newcomers: base.newcomers, protected: base.protected)
    }

    func testPropertyEveryFitMeetsItsFloorsOnTheRealLayout() {
        var rng = Seeded(state: 0x544F_4C45_5241_4E43)
        var checked = 0
        for index in 0..<2000 {
            let small = edgeCase(&rng)
            for policy in [LayoutFit.Policy.user, .automatic] {
                guard let result = judged(small, policy).tree else { continue }
                checked += 1
                for (window, slot) in result.layout(in: small.rect, gap: small.gap, padding: small.padding) {
                    guard let floor = small.floors[window.windowID], floor.isEvidence else { continue }
                    let allowance = LayoutFit.slack + 2 * tolerance
                    XCTAssertTrue(floor.size.width <= slot.width + allowance && floor.size.height <= slot.height + allowance,
                                  "case \(index) \(policy) window \(window.windowID): \(floor.size) in \(slot.size)")
                }
            }
        }
        XCTAssertGreaterThan(checked, 2000)
    }

    func testANeedAThousandthOverTheRectStillMovesItsRatio() {
        // 500.0004 and 500.0005 come within the tolerance of 1000. the ratio
        // must still move off 0.3; a fit that leaves it gives window 1 300 for 505
        let rect = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let floors = [CGWindowID(1): observed(505.0004, 100), 2: observed(505.0005, 100)]
        for policy in [LayoutFit.Policy.user, .automatic] {
            let input = tree(split(leaf(1), leaf(2), ratio: 0.3, pin: .horizontal))
            guard let result = LayoutFit.judge(request(input, floors, policy: policy, rect: rect, gap: 0)).tree else {
                XCTFail("\(policy): no tree")
                continue
            }
            XCTAssertEqual(result.root.splitRatio, 0.5, accuracy: 0.0001)
            XCTAssertGreaterThanOrEqual(slot(1, in: result, rect: rect, gap: 0)!.width, 500.0004 - tolerance)
            XCTAssertGreaterThanOrEqual(slot(2, in: result, rect: rect, gap: 0)!.width, 500.0005 - tolerance)
        }
    }

    func testARatioJustPastAOnePointRangeStillMoves() {
        // both windows need 500.0004, so the full range is the one ratio
        // 0.5000004, a hair past what fits. a ratio 0.0009 pt above it is
        // inside the noise of the low bound, but not of the high one: it must
        // move, or window 2 misses by 0.0017 pt
        let rect = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let floors = [CGWindowID(1): observed(505.0004, 100), 2: observed(505.0004, 100)]
        for policy in [LayoutFit.Policy.user, .automatic] {
            let input = tree(split(leaf(1), leaf(2), ratio: 0.5000004 + 0.0009 / 1000, pin: .horizontal))
            guard let result = fitted(LayoutFit.judge(request(input, floors, policy: policy, rect: rect, gap: 0)))
            else { continue }
            XCTAssertEqual(result.root.splitOverride, .horizontal)
            XCTAssertTrue(LayoutFit.meetsEvidenceFloors(result, in: rect, gap: 0, padding: 0,
                                                        floor: { floors[$0.windowID] ?? .none }))
        }
    }

    func testPropertyFloorsBisectedToTheEdgeStillFit() {
        // each case scales its floors to the last scale the user policy fits,
        // by bisection, then judges a few relative steps either side. stage B
        // compares in points and stage C in ratios; at the edge they must agree
        var rng = Seeded(state: 0x4544_4745_4249_5345)
        var judgedCount = 0
        for index in 0..<250 {
            var next: CGWindowID = 0
            let input = tree(randomPinnedShape(2 + rng.below(5), &next, &rng))
            let gap = CGFloat([0, 7, 8, 13][rng.below(4)]), padding = CGFloat([0, 3, 10][rng.below(3)])
            let rect = CGRect(x: CGFloat(rng.below(3000)) - 1000, y: CGFloat(rng.below(900)),
                              width: 700 + CGFloat(rng.below(1300)) + 0.5 * CGFloat(rng.below(2)),
                              height: 500 + CGFloat(rng.below(900)))
            var base: [CGWindowID: CGSize] = [:]
            for id in 1...next { base[id] = CGSize(width: 50 + rng.unit() * 600, height: 50 + rng.unit() * 500) }
            func floors(_ scale: CGFloat) -> [CGWindowID: LayoutFit.Floor] {
                base.mapValues { observed($0.width * scale, $0.height * scale) }
            }
            func judge(_ scale: CGFloat, _ policy: LayoutFit.Policy) -> LayoutFit.Verdict {
                judgedCount += 1
                let verdict = LayoutFit.judge(request(input, floors(scale), policy: policy, rect: rect, gap: gap,
                                                      padding: padding, maxDepth: 7))
                if let result = verdict.tree {
                    XCTAssertTrue(LayoutFit.meetsEvidenceFloors(result, in: rect, gap: gap, padding: padding,
                                                                floor: { floors(scale)[$0.windowID] ?? .none }),
                                  "case \(index) \(policy) scale \(scale)")
                }
                return verdict
            }
            var low: CGFloat = 0.01, high: CGFloat = 5
            if case .refused = judge(low, .user) { continue }
            for _ in 0..<50 {
                let mid = (low + high) / 2
                if case .refused = judge(mid, .user) { high = mid } else { low = mid }
            }
            for policy in [LayoutFit.Policy.user, .automatic] {
                for step in [-1e-5, -1e-6, -1e-7, 0, 1e-7, 1e-6, 1e-5] as [CGFloat] {
                    _ = judge(low * (1 + step), policy)
                }
            }
        }
        XCTAssertGreaterThan(judgedCount, 10_000)
    }

    func testTheFloorCheckCatchesABreach() {
        // at 0.3 window 1 gets 300. 305 plus twice the tolerance holds, a
        // hair more does not, and a guess never counts
        let rect = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let input = tree(split(leaf(1), leaf(2), ratio: 0.3, pin: .horizontal))
        func meets(_ floor: LayoutFit.Floor) -> Bool {
            LayoutFit.meetsEvidenceFloors(input, in: rect, gap: 0, padding: 0,
                                          floor: { $0.windowID == 1 ? floor : .none })
        }
        XCTAssertFalse(meets(observed(505, 100)))
        XCTAssertTrue(meets(observed(305 + tolerance * 1.9, 100)))
        XCTAssertFalse(meets(observed(305 + tolerance * 2.1, 100)))
        XCTAssertTrue(meets(seeded(900, 900)))
        XCTAssertFalse(meets(LayoutFit.Floor(size: CGSize(width: 100, height: 900), provenance: .appHint)))
    }

    // MARK: - arrivals and drop order, at random

    private func structure(_ node: BSPNode) -> String {
        if let window = node.window { return "\(window.windowID)" }
        guard let left = node.left, let right = node.right else { return "_" }
        return "(\(structure(left)) \(structure(right)))"
    }

    func testPropertyAnArrivalLeavesIncumbentsThatFitAsTheyAre() {
        // steps 1-2 fail with both newcomers and incumbents: no newcomer stays.
        // when the incumbents alone pass steps 1-2, no user pin flips and
        // nothing is rebuilt
        var rng = Seeded(state: 0x4152_5249_5641_4C53)
        var mixed = 0, spared = 0
        for index in 0..<3000 {
            let small = smallCase(&rng)
            let all = small.tree.allWindows.map(\.windowID)
            guard !small.newcomers.isEmpty, small.newcomers.count < all.count,
                  all.allSatisfy({ fitsAlone($0, small) }) else { continue }
            let user = { (tree: BSPTree) in
                LayoutFit.judge(self.request(tree, small.floors, policy: .user, rect: small.rect, gap: small.gap,
                                             padding: small.padding, maxDepth: 7))
            }
            guard case .refused = user(small.tree) else { continue }
            mixed += 1
            guard let result = judged(small, .automatic).tree else {
                XCTFail("case \(index): automatic policy refused")
                continue
            }
            XCTAssertTrue(ids(result).isDisjoint(with: small.newcomers), "case \(index)")
            var incumbents = small.tree
            for id in small.newcomers { incumbents = incumbents.candidateTree(removing: id)! }
            if case .refused = user(incumbents) { continue }
            spared += 1
            XCTAssertEqual(structure(result.root), structure(incumbents.root), "case \(index)")
            for (before, after) in zip(internalNodes(incumbents.root), internalNodes(result.root))
            where before.splitOverride != nil && !before.splitOverrideIsAutomatic {
                XCTAssertEqual(after.splitOverride, before.splitOverride, "case \(index)")
                XCTAssertFalse(after.splitOverrideIsAutomatic, "case \(index)")
            }
        }
        XCTAssertGreaterThan(mixed, 50)
        XCTAssertGreaterThan(spared, 20)
    }

    func testPropertyAProtectedWindowGoesOnlyAfterEveryOther() {
        // past stage A's windows and an arrival's newcomers, a protected window
        // is dropped only once no unprotected window is left. two protected
        // windows, big floors and some newcomers, so step 5 reaches them
        var rng = Seeded(state: 0x5052_4F54_4543_5444)
        var checked = 0
        for index in 0..<1500 {
            var next: CGWindowID = 0
            let count = 3 + rng.below(6)
            let input = tree(randomPinnedShape(count, &next, &rng))
            let all = input.allWindows.map(\.windowID)
            var floors: [CGWindowID: LayoutFit.Floor] = [:]
            for id in all where rng.below(8) != 0 {
                floors[id] = observed(square.width * (0.3 + rng.unit() * 0.8), square.height * (0.3 + rng.unit() * 0.8))
            }
            let protected: Set<CGWindowID> = [all[rng.below(count)], all[rng.below(count)]]
            let newcomers: Set<CGWindowID> = rng.below(3) == 0 ? [all[rng.below(count)]] : []
            guard case .cannotFit(let drop, let rest) = LayoutFit.judge(request(input, floors, maxDepth: 7,
                newcomers: newcomers, protected: protected)) else { continue }
            let unplaceable = all.filter { id in
                floors[id].map { $0.size.width > square.width + 5 || $0.size.height > square.height + 5 } ?? false
            }
            let early = Set(unplaceable).union(newcomers.count < all.count ? newcomers : [])
            guard drop.contains(where: { !early.contains($0) && protected.contains($0) }) else { continue }
            checked += 1
            XCTAssertTrue(rest.allWindows.allSatisfy { protected.contains($0.windowID) }, "case \(index): \(drop)")
        }
        XCTAssertGreaterThan(checked, 10)
    }

    // MARK: - drops among overlapping tiles

    /// three tiles on screen where 1 overlaps both others: leaving 1 out
    /// ends every overlap, so it is the one drop
    func testChooseDropsLeavesOutTheTileThatOverlapsMost() {
        let t = tree(split(leaf(1), split(leaf(2), leaf(3))))
        let frames: [CGWindowID: CGRect] = [
            1: CGRect(x: 0, y: 0, width: 700, height: 1000),
            2: CGRect(x: 500, y: 0, width: 500, height: 400),
            3: CGRect(x: 500, y: 600, width: 500, height: 400),
        ]
        XCTAssertEqual(LayoutFit.chooseDrops(request(t, [:]), frames: frames), [1])
    }

    /// a newcomer goes before an incumbent, and a protected window last
    func testChooseDropsPrefersANewcomerAndKeepsTheProtected() {
        let t = tree(split(leaf(1), leaf(2)))
        let frames: [CGWindowID: CGRect] = [
            1: CGRect(x: 0, y: 0, width: 600, height: 1000),
            2: CGRect(x: 400, y: 0, width: 600, height: 1000),
        ]
        XCTAssertEqual(LayoutFit.chooseDrops(request(t, [:], newcomers: [1]), frames: frames), [1])
        XCTAssertEqual(LayoutFit.chooseDrops(request(t, [:], protected: [2]), frames: frames), [1])
        XCTAssertEqual(LayoutFit.chooseDrops(request(t, [:], protected: [1]), frames: frames), [2])
    }

    /// five tiles in a row, each over its neighbors: a chain. the greedy
    /// pick would take the middle one first, as the judge ranks it first,
    /// and still need two more. the exact search leaves out two
    func testChooseDropsFindsTheFewestForAFewTiles() {
        let t = tree(split(leaf(1), split(leaf(2), split(leaf(5), split(leaf(3), leaf(4))))))
        let row: [CGWindowID] = [1, 2, 5, 3, 4]
        var frames: [CGWindowID: CGRect] = [:]
        for (i, id) in row.enumerated() {
            frames[id] = CGRect(x: CGFloat(i) * 150, y: 0, width: 200, height: 400)
        }
        XCTAssertEqual(Set(LayoutFit.chooseDrops(request(t, [:]), frames: frames)), [2, 3])
    }

    /// a lone window that fits nowhere is never dropped: it stays, overflowing
    func testALoneUnplaceableWindowIsNeverDropped() throws {
        let t = tree(leaf(1))
        let verdict = LayoutFit.judge(request(t, [1: observed(1200, 100)]))
        let result = try XCTUnwrap(dropped(verdict))
        XCTAssertTrue(result.drop.isEmpty)
        XCTAssertEqual(ids(result.rest), [1])
    }

    /// two windows that each fit nowhere: the one protected last stays
    func testTheLastUnplaceableWindowStays() throws {
        let t = tree(split(leaf(1), leaf(2)))
        let floors = [CGWindowID(1): observed(1200, 100), 2: observed(1200, 100)]
        let plain = try XCTUnwrap(dropped(LayoutFit.judge(request(t, floors))))
        XCTAssertEqual(plain.drop.count, 1)
        XCTAssertEqual(ids(plain.rest).count, 1)
        let guarded = try XCTUnwrap(dropped(LayoutFit.judge(request(t, floors, protected: [1]))))
        XCTAssertEqual(guarded.drop, [2])
        XCTAssertEqual(ids(guarded.rest), [1])
        let arriving = try XCTUnwrap(dropped(LayoutFit.judge(request(t, floors, newcomers: [2]))))
        XCTAssertEqual(arriving.drop, [2], "an incumbent stays before a newcomer")
    }

    /// tiles that only touch, or a frame parked off the rect, drop nothing
    func testChooseDropsIsEmptyWithoutAnOverlap() {
        let t = tree(split(leaf(1), split(leaf(2), leaf(3))))
        let frames: [CGWindowID: CGRect] = [
            1: CGRect(x: 0, y: 0, width: 500, height: 1000),
            2: CGRect(x: 499.5, y: 0, width: 500, height: 1000),
            3: CGRect(x: 999, y: 999, width: 480, height: 400),
        ]
        XCTAssertTrue(LayoutFit.chooseDrops(request(t, [:]), frames: frames).isEmpty)
    }

    // MARK: - the source

    func testOnlyStageCReadsAGuess() throws {
        // a tripwire, not the guard: property b is. stage C is the one place
        // a seeded or no-entry floor is read. outside it, every read of the
        // floor table checks for evidence on the same line
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("HyprMac/Tiling/LayoutFit.swift")
        let lines = try String(contentsOf: url, encoding: .utf8).components(separatedBy: "\n")
        guard let start = lines.firstIndex(where: { $0.contains("// MARK: - stage C") }),
              let end = lines.firstIndex(where: { $0.contains("// MARK: - end of stage C") }), start < end else {
            return XCTFail("no stage C markers in \(url.path)")
        }
        let code = lines.map { $0.components(separatedBy: "//").first ?? "" }
        var inside = 0
        for (index, line) in code.enumerated() {
            if (start...end).contains(index) {
                if line.contains("guess(") { inside += 1 }
                continue
            }
            XCTAssertFalse(line.contains("guess("), "line \(index + 1): \(line)")
            if line.contains("floors[") || line.contains("floors.values") || line.contains(".provenance") {
                XCTAssertTrue(line.contains("isEvidence"), "line \(index + 1): \(line)")
            }
        }
        XCTAssertGreaterThan(inside, 0)
    }
}
