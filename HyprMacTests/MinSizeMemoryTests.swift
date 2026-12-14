import Cocoa
import XCTest
@testable import HyprMac

// What MinSizeMemory is allowed to believe, and on what evidence. A seed
// is a hint; only a readback the app refused to shrink below is a
// constraint. Zero on an axis means "nothing has refused anything here".

final class MinSizeMemoryTests: XCTestCase {

    func testObservedEvidenceReplacesASeededHintInsteadOfMergingWithIt() {
        let window = makeWindow(id: 70)
        window.observedMinSize = CGSize(width: 520, height: 360)
        let memory = MinSizeMemory()
        memory.prime([window])

        memory.recordObserved(window, target: CGSize(width: 480, height: 700),
                              actual: CGSize(width: 1200, height: 700),
                              widthConflict: true, heightConflict: false,
                              phase: .candidate)

        // the seeded 360 was never refused by anything, so it does not get
        // to ride along as if it had been
        XCTAssertEqual(memory.minimumSize(for: window), CGSize(width: 1200, height: 0))
    }

    func testOneAxisEvidenceLeavesTheOtherAxisUnknown() {
        let window = makeWindow(id: 71)
        let memory = MinSizeMemory()

        memory.recordObserved(window, target: CGSize(width: 1100, height: 600),
                              actual: CGSize(width: 1100, height: 900),
                              widthConflict: false, heightConflict: true,
                              phase: .candidate)

        XCTAssertEqual(memory.minimumSize(for: window), CGSize(width: 0, height: 900))
    }

    func testSecondObservationRaisesOnlyTheAxisItRefused() {
        let window = makeWindow(id: 72)
        let memory = MinSizeMemory()
        memory.recordObserved(window, target: CGSize(width: 480, height: 700),
                              actual: CGSize(width: 1200, height: 700),
                              widthConflict: true, heightConflict: false,
                              phase: .candidate)

        memory.recordObserved(window, target: CGSize(width: 1100, height: 600),
                              actual: CGSize(width: 1100, height: 900),
                              widthConflict: false, heightConflict: true,
                              phase: .candidate)

        XCTAssertEqual(memory.minimumSize(for: window), CGSize(width: 1200, height: 900))
    }

    func testConstraintWiderThanMostOfTheScreenIsKept() {
        // 1700 is 88% of a 1920-wide screen. it still fits beside nothing,
        // but it fits above and below something, so capping it would throw
        // away a real constraint.
        let window = makeWindow(id: 73)
        let memory = MinSizeMemory()

        memory.recordObserved(window, target: CGSize(width: 940, height: 400),
                              actual: CGSize(width: 1700, height: 400),
                              widthConflict: true, heightConflict: false,
                              phase: .candidate)

        XCTAssertEqual(memory.minimumSize(for: window), CGSize(width: 1700, height: 0))
    }

    func testWholeSlotAcceptKeepsAFullSlotOnlyWindowsBound() {
        // a window that only ever fits the whole slot accepts the whole
        // slot. that is not evidence it can be smaller.
        let window = makeWindow(id: 74)
        let memory = MinSizeMemory()
        memory.recordObserved(window, target: CGSize(width: 940, height: 500),
                              actual: CGSize(width: 1700, height: 900),
                              widthConflict: true, heightConflict: true,
                              phase: .candidate)

        memory.lowerIfAccepted(window, actual: CGSize(width: 1700, height: 900))

        XCTAssertEqual(memory.minimumSize(for: window), CGSize(width: 1700, height: 900))
    }

    func testAcceptedSmallerSizeLowersOnlyTheAxisThatCameDown() {
        let window = makeWindow(id: 75)
        let memory = MinSizeMemory()
        memory.recordObserved(window, target: CGSize(width: 600, height: 500),
                              actual: CGSize(width: 1200, height: 900),
                              widthConflict: true, heightConflict: true,
                              phase: .candidate)

        memory.lowerIfAccepted(window, actual: CGSize(width: 800, height: 900))

        XCTAssertEqual(memory.minimumSize(for: window), CGSize(width: 800, height: 900))
    }

    func testSubPixelAcceptCannotRatchetTheFloorDown() {
        let window = makeWindow(id: 76)
        let memory = MinSizeMemory()
        memory.recordObserved(window, target: CGSize(width: 600, height: 500),
                              actual: CGSize(width: 1200, height: 900),
                              widthConflict: true, heightConflict: true,
                              phase: .candidate)

        memory.lowerIfAccepted(window, actual: CGSize(width: 1195, height: 900))

        XCTAssertEqual(memory.minimumSize(for: window), CGSize(width: 1200, height: 900))
    }

    func testSentinelEvidenceIsRefusedOutright() {
        let window = makeWindow(id: 77)
        let memory = MinSizeMemory()

        memory.recordObserved(window, target: CGSize(width: 600, height: 500),
                              actual: CGSize(width: 20000, height: 900),
                              widthConflict: true, heightConflict: true,
                              phase: .candidate)

        XCTAssertEqual(memory.minimumSize(for: window), .zero)
        XCTAssertNil(window.observedMinSize)
    }

    func testASeededHintIsRememberedAsAHint() {
        let window = makeWindow(id: 79)
        window.observedMinSize = CGSize(width: 520, height: 360)
        let memory = MinSizeMemory()

        memory.prime([window])

        XCTAssertEqual(memory.entry(for: 79),
                       MinSizeMemory.Entry(size: CGSize(width: 520, height: 360),
                                           provenance: .seeded))
        XCTAssertEqual(window.minSizeProvenance, .seeded)
    }

    func testRefusalEvidenceIsRememberedAsAConstraint() {
        let window = makeWindow(id: 80)
        window.observedMinSize = CGSize(width: 520, height: 360)
        let memory = MinSizeMemory()
        memory.prime([window])

        memory.recordObserved(window, target: CGSize(width: 480, height: 700),
                              actual: CGSize(width: 1200, height: 700),
                              widthConflict: true, heightConflict: false,
                              phase: .candidate)

        XCTAssertEqual(memory.entry(for: 80),
                       MinSizeMemory.Entry(size: CGSize(width: 1200, height: 0),
                                           provenance: .observed))
        XCTAssertEqual(window.minSizeProvenance, .observed)
    }

    func testPrimingDoesNotDowngradeAConstraintBackToAHint() {
        let window = makeWindow(id: 81)
        let memory = MinSizeMemory()
        memory.recordObserved(window, target: CGSize(width: 480, height: 700),
                              actual: CGSize(width: 1200, height: 700),
                              widthConflict: true, heightConflict: false,
                              phase: .candidate)

        memory.prime([window])

        XCTAssertEqual(memory.entry(for: 81)?.provenance, .observed)
    }

    func testLoweringKeepsTheProvenanceOfTheBoundItLowers() {
        let window = makeWindow(id: 82)
        window.observedMinSize = CGSize(width: 520, height: 360)
        let memory = MinSizeMemory()
        memory.prime([window])

        memory.lowerIfAccepted(window, actual: CGSize(width: 400, height: 340))

        // an accepted frame relaxes the guess, it does not turn it into a
        // constraint the app imposed
        XCTAssertEqual(memory.entry(for: 82),
                       MinSizeMemory.Entry(size: CGSize(width: 400, height: 340),
                                           provenance: .seeded))
    }

    func testLoweringAnUnknownWindowDoesNothing() {
        let window = makeWindow(id: 78)
        let memory = MinSizeMemory()

        memory.lowerIfAccepted(window, actual: CGSize(width: 400, height: 300))

        XCTAssertEqual(memory.minimumSize(for: window), .zero)
        XCTAssertNil(window.observedMinSize)
    }

    // MARK: - per-app hints

    private func outlookWindow(_ id: CGWindowID) -> HyprWindow {
        let window = makeWindow(id: id)
        window.bundleID = "com.microsoft.Outlook"
        return window
    }

    func testANewWindowOfTheSameAppStartsFromWhatItsSiblingRefused() {
        let memory = MinSizeMemory()
        let first = outlookWindow(90)
        memory.recordObserved(first, target: CGSize(width: 744, height: 841),
                              actual: CGSize(width: 938, height: 841),
                              widthConflict: true, heightConflict: false,
                              phase: .candidate)

        let second = outlookWindow(91)
        memory.prime([second])

        XCTAssertEqual(memory.minimumSize(for: second), CGSize(width: 938, height: 0))
        XCTAssertEqual(memory.entry(for: 91)?.provenance, .appHint)
        XCTAssertEqual(second.minSizeProvenance, .appHint)
    }

    // issue #43: a parked Ghostty window refused 1708x905 on its way across
    // screens, and every Ghostty window opened after it started from that
    func testARefusalNotSharedWithTheAppStaysWithItsWindow() {
        let memory = MinSizeMemory()
        let crossing = outlookWindow(130)
        memory.recordObserved(crossing, target: CGSize(width: 948, height: 513.5),
                              actual: CGSize(width: 1708, height: 905),
                              widthConflict: true, heightConflict: true,
                              phase: .candidate, sharedWithApp: false)

        let sibling = outlookWindow(131)
        memory.prime([sibling])

        XCTAssertEqual(memory.minimumSize(for: crossing), CGSize(width: 1708, height: 905))
        XCTAssertNil(memory.entry(for: 131))
    }

    func testAnAppHintDoesNotReachAnotherApp() {
        let memory = MinSizeMemory()
        memory.recordObserved(outlookWindow(92), target: CGSize(width: 744, height: 841),
                              actual: CGSize(width: 938, height: 841),
                              widthConflict: true, heightConflict: false,
                              phase: .candidate)

        let safari = makeWindow(id: 93)
        safari.bundleID = "com.apple.Safari"
        memory.prime([safari])

        XCTAssertNil(memory.entry(for: 93))
    }

    func testTheWindowsOwnEvidenceReplacesTheHintEvenWhenItIsLower() {
        let memory = MinSizeMemory()
        memory.recordObserved(outlookWindow(94), target: CGSize(width: 744, height: 841),
                              actual: CGSize(width: 938, height: 841),
                              widthConflict: true, heightConflict: false,
                              phase: .candidate)
        let second = outlookWindow(95)
        memory.prime([second])

        memory.recordObserved(second, target: CGSize(width: 600, height: 841),
                              actual: CGSize(width: 700, height: 841),
                              widthConflict: true, heightConflict: false,
                              phase: .candidate)

        XCTAssertEqual(memory.entry(for: 95),
                       MinSizeMemory.Entry(size: CGSize(width: 700, height: 0),
                                           provenance: .observed))
    }

    func testTheHintIsThePerAxisMaxOfWhatTheAppsWindowsRefused() {
        let memory = MinSizeMemory()
        memory.recordObserved(outlookWindow(96), target: CGSize(width: 744, height: 841),
                              actual: CGSize(width: 938, height: 841),
                              widthConflict: true, heightConflict: false,
                              phase: .candidate)
        memory.recordObserved(outlookWindow(97), target: CGSize(width: 900, height: 400),
                              actual: CGSize(width: 900, height: 620),
                              widthConflict: false, heightConflict: true,
                              phase: .candidate)

        let third = outlookWindow(98)
        memory.prime([third])

        XCTAssertEqual(memory.minimumSize(for: third), CGSize(width: 938, height: 620))
    }

    func testAHintNeverOverwritesAWindowThatAlreadyHasAnEntry() {
        let memory = MinSizeMemory()
        let veteran = outlookWindow(99)
        memory.recordObserved(veteran, target: CGSize(width: 600, height: 841),
                              actual: CGSize(width: 700, height: 841),
                              widthConflict: true, heightConflict: false,
                              phase: .candidate)
        memory.recordObserved(outlookWindow(100), target: CGSize(width: 744, height: 841),
                              actual: CGSize(width: 938, height: 841),
                              widthConflict: true, heightConflict: false,
                              phase: .candidate)

        memory.prime([veteran])

        XCTAssertEqual(memory.entry(for: 99),
                       MinSizeMemory.Entry(size: CGSize(width: 700, height: 0),
                                           provenance: .observed))
    }

    func testAnAcceptedSizeBelowTheHintLowersItForTheNextWindow() {
        let memory = MinSizeMemory()
        memory.recordObserved(outlookWindow(103), target: CGSize(width: 744, height: 841),
                              actual: CGSize(width: 938, height: 841),
                              widthConflict: true, heightConflict: false,
                              phase: .candidate)
        let second = outlookWindow(104)
        memory.prime([second])

        // this window took 744 without complaint, so 938 is one window's
        // floor and not the app's
        memory.lowerIfAccepted(second, actual: CGSize(width: 744, height: 841))

        let third = outlookWindow(105)
        memory.prime([third])
        XCTAssertEqual(memory.minimumSize(for: third), CGSize(width: 744, height: 0))
    }

    func testAWindowWithItsOwnEvidenceAlsoLowersTheAppsHint() {
        let memory = MinSizeMemory()
        let veteran = outlookWindow(106)
        memory.recordObserved(veteran, target: CGSize(width: 744, height: 841),
                              actual: CGSize(width: 938, height: 841),
                              widthConflict: true, heightConflict: false,
                              phase: .candidate)

        memory.lowerIfAccepted(veteran, actual: CGSize(width: 700, height: 841))

        let next = outlookWindow(107)
        memory.prime([next])
        XCTAssertEqual(memory.minimumSize(for: next), CGSize(width: 700, height: 0))
    }

    func testWindowsWithNoBundleIDDoNotShareAHintBucket() {
        let memory = MinSizeMemory()
        let anonymous = makeWindow(id: 108)
        anonymous.bundleID = ""
        memory.recordObserved(anonymous, target: CGSize(width: 744, height: 841),
                              actual: CGSize(width: 938, height: 841),
                              widthConflict: true, heightConflict: false,
                              phase: .candidate)

        let stranger = makeWindow(id: 109)
        stranger.bundleID = ""
        memory.prime([stranger])

        XCTAssertNil(memory.entry(for: 109), "an empty bundle id names no app")
    }

    func testTheWindowsOwnMeasurementReplacesAHintTheAttemptSetAside() {
        let memory = MinSizeMemory()
        memory.recordObserved(outlookWindow(112), target: CGSize(width: 744, height: 841),
                              actual: CGSize(width: 938, height: 841),
                              widthConflict: true, heightConflict: false,
                              phase: .candidate)
        let second = outlookWindow(113)
        memory.prime([second])

        memory.adoptOwnEvidence(second, accepted: CGSize(width: 744, height: 841))

        XCTAssertEqual(memory.entry(for: 113),
                       MinSizeMemory.Entry(size: CGSize(width: 744, height: 0),
                                           provenance: .observed))
    }

    func testAHintDoesNotCountAsObservedEvidence() {
        let memory = MinSizeMemory()
        memory.recordObserved(outlookWindow(101), target: CGSize(width: 744, height: 841),
                              actual: CGSize(width: 938, height: 841),
                              widthConflict: true, heightConflict: false,
                              phase: .candidate)
        let second = outlookWindow(102)
        memory.prime([second])

        memory.lowerIfAccepted(second, actual: CGSize(width: 800, height: 0))

        // lowering relaxes the estimate; it does not promote a guess into a
        // bound the app imposed
        XCTAssertEqual(memory.entry(for: 102)?.provenance, .appHint)
    }

    // MARK: - a hint's other axis

    private func diaWindow(_ id: CGWindowID) -> HyprWindow {
        let window = makeWindow(id: id)
        window.bundleID = "company.thebrowser.dia"
        return window
    }

    private func diaHint(_ memory: MinSizeMemory, from id: CGWindowID) {
        memory.recordObserved(diaWindow(id), target: CGSize(width: 368, height: 413.5),
                              actual: CGSize(width: 500, height: 446),
                              widthConflict: true, heightConflict: true,
                              phase: .candidate)
    }

    func testARefusalKeepsTheHintedAxisItSaidNothingAbout() {
        // Dia's hint said 500x446. its next window refused the height in a
        // full-width slot, which says nothing about the width
        let memory = MinSizeMemory()
        diaHint(memory, from: 140)
        let second = diaWindow(141)
        memory.prime([second])

        memory.recordObserved(second, target: CGSize(width: 744, height: 413.5),
                              actual: CGSize(width: 744, height: 446),
                              widthConflict: false, heightConflict: true,
                              phase: .candidate)

        XCTAssertEqual(memory.entry(for: 141),
                       MinSizeMemory.Entry(size: CGSize(width: 500, height: 446), provenance: .observed))
    }

    func testAHintedAxisTheWindowTookLessOnIsDropped() {
        let memory = MinSizeMemory()
        diaHint(memory, from: 142)
        let second = diaWindow(143)
        memory.prime([second])

        memory.recordObserved(second, target: CGSize(width: 368, height: 413.5),
                              actual: CGSize(width: 368, height: 446),
                              widthConflict: false, heightConflict: true,
                              phase: .candidate)

        XCTAssertEqual(memory.minimumSize(for: second), CGSize(width: 0, height: 446))
    }

    func testACarriedHintAxisDoesNotRaiseTheAppsHint() {
        let memory = MinSizeMemory()
        diaHint(memory, from: 144)
        let carrier = diaWindow(145)
        memory.prime([carrier])
        // another window of the app takes 300 wide, so the app's hint comes down
        let narrow = diaWindow(146)
        memory.prime([narrow])
        memory.lowerIfAccepted(narrow, actual: CGSize(width: 300, height: 446))

        memory.recordObserved(carrier, target: CGSize(width: 744, height: 413.5),
                              actual: CGSize(width: 744, height: 446),
                              widthConflict: false, heightConflict: true,
                              phase: .candidate)

        let next = diaWindow(147)
        memory.prime([next])
        XCTAssertEqual(memory.minimumSize(for: next), CGSize(width: 300, height: 446),
                       "the 500 the carrier still holds is the old hint, not its own refusal")
    }

    func testTheWindowsOwnRefusalReplacesTheAxisItCarried() {
        let memory = MinSizeMemory()
        diaHint(memory, from: 148)
        let second = diaWindow(149)
        memory.prime([second])
        memory.recordObserved(second, target: CGSize(width: 744, height: 413.5),
                              actual: CGSize(width: 744, height: 446),
                              widthConflict: false, heightConflict: true,
                              phase: .candidate)

        memory.recordObserved(second, target: CGSize(width: 368, height: 835),
                              actual: CGSize(width: 480, height: 835),
                              widthConflict: true, heightConflict: false,
                              phase: .candidate)

        XCTAssertEqual(memory.minimumSize(for: second), CGSize(width: 480, height: 446))
    }

    // MARK: - hint scope (Zed's Open panel)

    private func zedWindow(_ id: CGWindowID) -> HyprWindow {
        let window = makeWindow(id: id)
        window.bundleID = "dev.zed.Zed"
        window.isFilePanel = false
        return window
    }

    /// what the 2026-11-30 log shows: the Open panel refused 744 and stood
    /// at 829, and the main window started from that
    private func zedRefusal(_ memory: MinSizeMemory, from window: HyprWindow) {
        memory.recordObserved(window, target: CGSize(width: 744, height: 413.5),
                              actual: CGSize(width: 829, height: 414),
                              widthConflict: true, heightConflict: false,
                              phase: .candidate)
    }

    func testAnOpenPanelsFloorDoesNotReachTheAppsMainWindow() {
        let memory = MinSizeMemory()
        let panel = zedWindow(160)
        panel.isFilePanel = true
        zedRefusal(memory, from: panel)

        let main = zedWindow(161)
        memory.prime([main])

        XCTAssertEqual(memory.minimumSize(for: panel), CGSize(width: 829, height: 0),
                       "the panel keeps its own floor")
        XCTAssertNil(memory.entry(for: 161), "the main window borrows nothing")
    }

    func testAFilePanelIsKnownByAppKitsIdentifiersOnly() {
        XCTAssertEqual(HyprWindow.filePanelIdentifiers, ["open-panel", "save-panel"])
        // a fake element answers nothing, which reads as no
        XCTAssertFalse(makeWindow(id: 162).isFilePanel)
    }

    func testADeclaredSmallerMinimumCapsTheBorrowedHint() {
        let memory = MinSizeMemory()
        memory.declaredMinimum = { $0 == 164 ? CGSize(width: 360, height: 240) : nil }
        zedRefusal(memory, from: zedWindow(163))

        let main = zedWindow(164)
        memory.prime([main])

        XCTAssertEqual(memory.entry(for: 164),
                       MinSizeMemory.Entry(size: CGSize(width: 360, height: 0), provenance: .appHint),
                       "the window's own 360 wins; the hint said nothing about height")
        XCTAssertEqual(main.observedMinSize, CGSize(width: 360, height: 0))
    }

    func testADeclaredFloorThatArrivesLateCapsAHintAlreadyBorrowed() {
        let memory = MinSizeMemory()
        var declared: CGSize?
        memory.declaredMinimum = { $0 == 166 ? declared : nil }
        zedRefusal(memory, from: zedWindow(165))
        let main = zedWindow(166)
        memory.prime([main])
        XCTAssertEqual(memory.minimumSize(for: main), CGSize(width: 829, height: 0))

        // zed declared 360x240 400 ms after the window appeared
        declared = CGSize(width: 360, height: 240)
        memory.prime([main])

        XCTAssertEqual(memory.minimumSize(for: main), CGSize(width: 360, height: 0))
        XCTAssertEqual(memory.entry(for: 166)?.provenance, .appHint)
        XCTAssertEqual(main.observedMinSize, CGSize(width: 360, height: 0))
    }

    func testADeclaredFloorNeverRaisesTheHint() {
        let memory = MinSizeMemory()
        memory.declaredMinimum = { _ in CGSize(width: 1000, height: 600) }
        zedRefusal(memory, from: zedWindow(167))
        let main = zedWindow(168)
        memory.prime([main])

        XCTAssertEqual(memory.minimumSize(for: main), CGSize(width: 829, height: 0))
    }

    func testAOnePointDeclaredFloorIsNoFloor() {
        let memory = MinSizeMemory()
        memory.declaredMinimum = { _ in CGSize(width: 1, height: 1) }
        zedRefusal(memory, from: zedWindow(169))
        let main = zedWindow(170)
        memory.prime([main])

        XCTAssertEqual(memory.minimumSize(for: main), CGSize(width: 829, height: 0))
    }

    func testADeclaredFloorLeavesTheWindowsOwnEvidenceAlone() {
        let memory = MinSizeMemory()
        memory.declaredMinimum = { _ in CGSize(width: 360, height: 240) }
        let main = zedWindow(171)
        zedRefusal(memory, from: main)
        memory.prime([main])

        XCTAssertEqual(memory.entry(for: 171),
                       MinSizeMemory.Entry(size: CGSize(width: 829, height: 0), provenance: .observed),
                       "a refusal the window made itself is proof; the declared value is not")
    }

    // MARK: - accepted sizes lower the hint (Zed's main window, 659 pt)

    func testAWindowWithNoEntryLowersTheAppsHintToWhatItTook() {
        let memory = MinSizeMemory()
        zedRefusal(memory, from: zedWindow(180))
        // never primed: the 2026-11-30 main window had no entry of its own
        let main = zedWindow(181)

        memory.lowerIfAccepted(main, actual: CGSize(width: 659, height: 900))

        XCTAssertNil(memory.entry(for: 181), "an accept creates no entry")
        let next = zedWindow(182)
        memory.prime([next])
        XCTAssertEqual(memory.minimumSize(for: next), CGSize(width: 659, height: 0))
    }

    func testASeededWindowsAcceptAlsoLowersTheAppsHint() {
        let memory = MinSizeMemory()
        // primed before the hint existed, so its entry is only a guess
        let seeded = zedWindow(184)
        seeded.observedMinSize = CGSize(width: 500, height: 300)
        memory.prime([seeded])
        XCTAssertEqual(memory.entry(for: 184)?.provenance, .seeded)
        zedRefusal(memory, from: zedWindow(183))

        memory.lowerIfAccepted(seeded, actual: CGSize(width: 659, height: 900))

        let next = zedWindow(186)
        memory.prime([next])
        XCTAssertEqual(memory.minimumSize(for: next), CGSize(width: 659, height: 0),
                       "the guess is nobody's evidence, but the size it took is")
        XCTAssertEqual(memory.entry(for: 184)?.provenance, .seeded)
    }

    func testAnAcceptedSizeNeverRaisesTheAppsHint() {
        let memory = MinSizeMemory()
        zedRefusal(memory, from: zedWindow(187))
        let wide = zedWindow(188)

        memory.lowerIfAccepted(wide, actual: CGSize(width: 1200, height: 900))
        // inside the delta is not a smaller size either
        memory.lowerIfAccepted(wide, actual: CGSize(width: 829 - TilingConfig.lowerMinSizeAcceptedDeltaPx,
                                                    height: 900))

        let next = zedWindow(189)
        memory.prime([next])
        XCTAssertEqual(memory.minimumSize(for: next), CGSize(width: 829, height: 0),
                       "the height the hint said nothing about stays unknown too")
    }

    func testAFilePanelsAcceptLeavesTheAppsHintAlone() {
        let memory = MinSizeMemory()
        zedRefusal(memory, from: zedWindow(190))
        let panel = zedWindow(191)
        panel.isFilePanel = true

        memory.lowerIfAccepted(panel, actual: CGSize(width: 600, height: 400))
        memory.prime([panel])
        memory.adoptOwnEvidence(panel, accepted: CGSize(width: 600, height: 400))

        let next = zedWindow(192)
        memory.prime([next])
        XCTAssertEqual(memory.minimumSize(for: next), CGSize(width: 829, height: 0))
        XCTAssertEqual(memory.minimumSize(for: panel), CGSize(width: 600, height: 0),
                       "the panel's own entry still comes down")
    }

    func testAWindowOfAnotherAppDoesNotLowerTheHint() {
        let memory = MinSizeMemory()
        zedRefusal(memory, from: zedWindow(193))

        memory.lowerIfAccepted(outlookWindow(194), actual: CGSize(width: 400, height: 400))

        let next = zedWindow(195)
        memory.prime([next])
        XCTAssertEqual(memory.minimumSize(for: next), CGSize(width: 829, height: 0))
    }
    // MARK: - one fixed size (BetterTouchTool's About window)

    private func bttWindow(_ id: CGWindowID) -> HyprWindow {
        let window = makeWindow(id: id)
        window.bundleID = "com.hegenberg.bettertouchtool-setapp"
        window.isFilePanel = false
        return window
    }

    /// the 2026-11-30 log: About refused 850 and stood at 1015, and that
    /// width became every BTT window's floor
    func testAFixedSizeWindowsRefusalDoesNotBecomeTheAppsHint() {
        let memory = MinSizeMemory()
        memory.declaresFixedSize = { $0 == 64832 }
        let about = bttWindow(64832)
        memory.recordObserved(about, target: CGSize(width: 850, height: 644),
                              actual: CGSize(width: 1015, height: 639),
                              widthConflict: true, heightConflict: false, phase: .candidate)

        let settings = bttWindow(64810)
        memory.prime([settings])
        XCTAssertEqual(memory.minimumSize(for: about), CGSize(width: 1015, height: 0),
                       "the window keeps its own floor")
        XCTAssertNil(memory.entry(for: 64810), "the app's other windows borrow nothing")
    }

    func testAFixedSizeWindowsAcceptLeavesTheAppsHintAlone() {
        let memory = MinSizeMemory()
        memory.declaresFixedSize = { $0 == 64832 }
        memory.recordObserved(bttWindow(64801), target: CGSize(width: 700, height: 644),
                              actual: CGSize(width: 740, height: 644),
                              widthConflict: true, heightConflict: false, phase: .candidate)
        let about = bttWindow(64832)
        memory.prime([about])
        memory.adoptOwnEvidence(about, accepted: CGSize(width: 300, height: 200))

        let next = bttWindow(64833)
        memory.prime([next])
        XCTAssertEqual(memory.minimumSize(for: next), CGSize(width: 740, height: 0))
    }

    // MARK: - provisional floors

    private let orcaTarget = CGSize(width: 1064, height: 1874)

    private func orcaProvisional(_ memory: MinSizeMemory, _ window: HyprWindow) {
        memory.recordObserved(window, target: orcaTarget, actual: CGSize(width: 1096, height: 1429),
                              widthConflict: true, heightConflict: false, phase: .candidate,
                              sharedWithApp: false, provisional: true)
    }

    // Orca at 12:07:13: the unsettled readback teaches the same 1096 floor
    // as before, and the retry's 1064 drops it rather than lowering it
    func testAProvisionalFloorCountsAndAnAcceptBelowItDropsIt() {
        let memory = MinSizeMemory()
        let orca = makeWindow(id: 108863)
        orcaProvisional(memory, orca)
        XCTAssertEqual(memory.minimumSize(for: orca), CGSize(width: 1096, height: 0))
        XCTAssertEqual(memory.entry(for: 108863)?.provenance, .observed)

        memory.lowerIfAccepted(orca, actual: orcaTarget)

        XCTAssertNil(memory.entry(for: 108863))
        XCTAssertEqual(memory.minimumSize(for: orca), .zero)
        XCTAssertNil(orca.observedMinSize)
    }

    func testAProvisionalFloorAcceptedAtItsOwnSizeStays() {
        let memory = MinSizeMemory()
        let orca = makeWindow(id: 108864)
        orcaProvisional(memory, orca)

        memory.lowerIfAccepted(orca, actual: CGSize(width: 1096, height: 1874))
        memory.lowerIfAccepted(orca, actual: CGSize(width: 1090, height: 1874))

        XCTAssertEqual(memory.minimumSize(for: orca), CGSize(width: 1096, height: 0))
    }

    func testASettledFloorAcceptedAtItsOwnSizeStaysAndOnlyLowers() {
        let memory = MinSizeMemory()
        let window = makeWindow(id: 108865)
        memory.recordObserved(window, target: orcaTarget, actual: CGSize(width: 1096, height: 1874),
                              widthConflict: true, heightConflict: false, phase: .candidate)

        memory.lowerIfAccepted(window, actual: CGSize(width: 1096, height: 1874))
        XCTAssertEqual(memory.minimumSize(for: window), CGSize(width: 1096, height: 0))

        memory.lowerIfAccepted(window, actual: orcaTarget)
        XCTAssertEqual(memory.minimumSize(for: window), CGSize(width: 1064, height: 0),
                       "a settled floor lowers to the size taken, as before")
    }

    func testASettledRefusalConfirmsAProvisionalFloor() {
        let memory = MinSizeMemory()
        let window = makeWindow(id: 108866)
        orcaProvisional(memory, window)
        memory.recordObserved(window, target: CGSize(width: 900, height: 1874),
                              actual: CGSize(width: 1080, height: 1874),
                              widthConflict: true, heightConflict: false, phase: .adjusted)
        XCTAssertEqual(memory.minimumSize(for: window), CGSize(width: 1096, height: 0))

        memory.lowerIfAccepted(window, actual: orcaTarget)

        XCTAssertEqual(memory.minimumSize(for: window), CGSize(width: 1064, height: 0),
                       "confirmed, it lowers like any floor instead of dropping")
    }

    func testAProvisionalHeightFloorDropsTheSameWay() {
        let memory = MinSizeMemory()
        let window = makeWindow(id: 108867)
        memory.recordObserved(window, target: CGSize(width: 1064, height: 900),
                              actual: CGSize(width: 700, height: 960),
                              widthConflict: false, heightConflict: true, phase: .candidate,
                              sharedWithApp: false, provisional: true)
        XCTAssertEqual(memory.minimumSize(for: window), CGSize(width: 0, height: 960))

        memory.lowerIfAccepted(window, actual: CGSize(width: 1064, height: 900))

        XCTAssertNil(memory.entry(for: 108867))
    }

    // a provisional raise over the window's own settled floor drops back to
    // that floor, not to nothing
    func testADroppedProvisionalRaiseReturnsToTheSettledFloorUnderIt() {
        let memory = MinSizeMemory()
        let window = makeWindow(id: 108868)
        memory.recordObserved(window, target: CGSize(width: 900, height: 1874),
                              actual: CGSize(width: 1000, height: 1874),
                              widthConflict: true, heightConflict: false, phase: .candidate)
        orcaProvisional(memory, window)
        XCTAssertEqual(memory.minimumSize(for: window), CGSize(width: 1096, height: 0))

        memory.lowerIfAccepted(window, actual: orcaTarget)

        XCTAssertEqual(memory.minimumSize(for: window), CGSize(width: 1000, height: 0))
    }
}
