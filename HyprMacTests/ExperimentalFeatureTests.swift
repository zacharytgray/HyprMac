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

    func testTheResizeSwitchesHaveARowAndASearchEntryEach() {
        XCTAssertEqual(ExperimentalFeature.all, [.tileDivider, .hyprRightDrag])
        XCTAssertEqual(ExperimentalSettings.shared.features, ExperimentalFeature.all)
        for title in ["Experimental", "Resize handle between tiles", "Resize with Hypr and right-drag"] {
            XCTAssertEqual(SettingsSearchIndex.entries.filter { $0.title == title }.count, 1, title)
        }
        XCTAssertFalse(SettingsSearchIndex.entries.contains { $0.title == "Return to the window you left" })
        XCTAssertFalse(SettingsSearchIndex.entries.contains { $0.title == "Swap across monitors" })
    }

    // the 0.30 beta switches are always on now: no row, no search entry,
    // and a value a beta stored changes nothing
    func testRetiredSwitchesAreGone() throws {
        let retired = ["floatFilePanels", "returnToLeftWindow", "swapAcrossMonitors"]
        XCTAssertFalse(ExperimentalFeature.all.contains { retired.contains($0.id) })
        XCTAssertFalse(SettingsSearchIndex.entries.contains { $0.title == "Float Open and Save panels" })
        let (store, defaults) = try settings("0.30.0", features: ExperimentalFeature.all)
        for id in retired { defaults.set(false, forKey: "HyprMacExperimental." + id) }
        for feature in ExperimentalFeature.all {
            XCTAssertFalse(store.isOn(feature), "\(feature.id) keeps its own default")
        }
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
