import AppKit
import XCTest
import Combine
@testable import HyprMac

final class ExperimentalFeatureTests: XCTestCase {
    private let flag = ExperimentalFeature(id: "testFlag", title: "Test flag",
                                           summary: "Only for tests.", icon: "flask",
                                           introducedIn: "0.30")

    private func settings(_ version: String, features: [ExperimentalFeature]? = nil) throws -> (ExperimentalSettings, UserDefaults) {
        let suite = "ExperimentalFeatureTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return (ExperimentalSettings(features: features ?? [flag], defaults: defaults, runningVersion: version), defaults)
    }

    // owner call 4: on in betas, off in the first stable, then on
    func testDefaultFollowsTheBuild() {
        let on = { ExperimentalSettings.defaultIsOn(self.flag, runningVersion: $0) }
        XCTAssertTrue(on("0.30.0-beta.1"))
        XCTAssertTrue(on("0.30.0-beta.12"))
        XCTAssertFalse(on("0.30.0"), "first stable")
        XCTAssertFalse(on("0.30.1"), "a hotfix of the first stable")
        XCTAssertTrue(on("0.31.0-beta.1"))
        XCTAssertTrue(on("0.31.0"))
        XCTAssertTrue(on("1.0.0"))
        XCTAssertFalse(on("0.29.0"), "older than the switch")
        XCTAssertFalse(on("?"))
        XCTAssertFalse(on(""))
    }

    func testNothingIsStoredUntilTheUserFlipsTheSwitch() throws {
        let (store, defaults) = try settings("0.30.0-beta.1")
        XCTAssertTrue(store.isOn(flag))
        XCTAssertNil(defaults.object(forKey: flag.defaultsKey))

        store.set(flag, on: false)
        XCTAssertEqual(defaults.object(forKey: flag.defaultsKey) as? Bool, false)
        XCTAssertFalse(store.isOn(flag))
    }

    // a choice outlives the move from beta to stable, and the default doesn't
    func testAChoiceBeatsTheDefault() throws {
        let (beta, defaults) = try settings("0.30.0-beta.3")
        let stable = ExperimentalSettings(features: [flag], defaults: defaults, runningVersion: "0.30.0")
        XCTAssertFalse(stable.isOn(flag))
        beta.set(flag, on: true)
        XCTAssertTrue(stable.isOn(flag))
        XCTAssertEqual(flag.defaultsKey, "HyprMacExperimental.testFlag")
    }

    func testSwitchNotifiesTheCard() throws {
        let (store, _) = try settings("0.30.0")
        var changes = 0
        let sink = store.objectWillChange.sink { changes += 1 }
        store.set(flag, on: true)
        XCTAssertEqual(changes, 1)
        sink.cancel()
    }

    func testTagNamesTheVersion() {
        XCTAssertEqual(flag.tag, "New in 0.30")
    }

    // no flags: the card hides and search doesn't point at it
    func testAnEmptyRegistryHidesTheCard() {
        XCTAssertTrue(SettingsSearchIndex.experimentalEntries([]).isEmpty)
    }

    // the registered flags show on the card and in search
    func testTheRegistryFeedsTheCardAndSearch() {
        XCTAssertTrue(ExperimentalFeature.all.contains(.returnToLeftWindow))
        XCTAssertTrue(ExperimentalFeature.all.contains(.swapAcrossMonitors))
        XCTAssertTrue(ExperimentalFeature.all.contains(.floatFilePanels))
        XCTAssertEqual(ExperimentalSettings.shared.features, ExperimentalFeature.all)
        XCTAssertTrue(SettingsSearchIndex.entries.contains { $0.title == "Experimental" })
        XCTAssertTrue(SettingsSearchIndex.entries.contains { $0.title == "Return to the window you left" })
        XCTAssertTrue(SettingsSearchIndex.entries.contains { $0.title == "Swap across monitors" })
        XCTAssertTrue(SettingsSearchIndex.entries.contains { $0.title == "Float Open and Save panels" })
    }

    // the id is part of the stored key: never rename it once shipped
    func testReturnToLeftWindowKeepsItsKey() {
        XCTAssertEqual(ExperimentalFeature.returnToLeftWindow.defaultsKey,
                       "HyprMacExperimental.returnToLeftWindow")
    }

    func testSwapAcrossMonitorsKeepsItsKeyAndIcon() {
        XCTAssertEqual(ExperimentalFeature.swapAcrossMonitors.defaultsKey,
                       "HyprMacExperimental.swapAcrossMonitors")
        XCTAssertNotNil(NSImage(systemSymbolName: ExperimentalFeature.swapAcrossMonitors.icon,
                                accessibilityDescription: nil))
    }

    // on in the beta that brings it, off in the 0.30 stable: the edge stays a wall
    func testSwapAcrossMonitorsFollowsTheBuild() throws {
        let feature = ExperimentalFeature.swapAcrossMonitors
        let (beta, defaults) = try settings("0.30.0-beta.1", features: [feature])
        XCTAssertTrue(beta.isOn(feature))
        let stable = ExperimentalSettings(features: [feature], defaults: defaults, runningVersion: "0.30.0")
        XCTAssertFalse(stable.isOn(feature))
    }

    func testFloatFilePanelsKeepsItsKeyAndIcon() {
        XCTAssertEqual(ExperimentalFeature.floatFilePanels.defaultsKey,
                       "HyprMacExperimental.floatFilePanels")
        XCTAssertNotNil(NSImage(systemSymbolName: ExperimentalFeature.floatFilePanels.icon,
                                accessibilityDescription: nil))
    }

    // on in the beta that brings it, off in the 0.30 stable: panels tile as before
    func testFloatFilePanelsFollowsTheBuild() throws {
        let feature = ExperimentalFeature.floatFilePanels
        let (beta, defaults) = try settings("0.30.0-beta.2", features: [feature])
        XCTAssertTrue(beta.isOn(feature))
        let stable = ExperimentalSettings(features: [feature], defaults: defaults, runningVersion: "0.30.0")
        XCTAssertFalse(stable.isOn(feature))
        XCTAssertTrue(ExperimentalSettings(features: [feature], defaults: defaults,
                                           runningVersion: "0.31.0").isOn(feature))
    }

    func testEveryRegisteredFlagIsWellFormed() {
        let all = ExperimentalFeature.all + [flag]
        XCTAssertEqual(Set(all.map(\.id)).count, all.count, "ids are unique")
        for feature in all {
            XCTAssertFalse(feature.title.isEmpty)
            XCTAssertTrue(feature.summary.hasSuffix("."), "\(feature.id) summary is one sentence")
            XCTAssertFalse(feature.summary.dropLast().contains(". "), "\(feature.id) summary is one sentence")
            XCTAssertNotNil(ExperimentalSettings.minorVersion(of: feature.introducedIn), "\(feature.id) introducedIn")
            XCTAssertEqual(feature.introducedIn.split(separator: ".").count, 2, "\(feature.id) introducedIn is major.minor")
        }
    }

    func testSearchFindsTheCardAndEachSwitch() {
        let entries = SettingsSearchIndex.experimentalEntries([flag])
        XCTAssertEqual(entries.map(\.title), ["Experimental", "Test flag"])
        XCTAssertTrue(entries.allSatisfy { $0.section == .advanced })
        XCTAssertTrue(entries[1].keywords.contains("experimental"))
    }
}
