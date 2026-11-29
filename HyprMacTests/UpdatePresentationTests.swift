import XCTest
@testable import HyprMac

final class UpdatePresentationTests: XCTestCase {
    func testVersionLabelShowsBuildOnlyWhenItAddsSomething() {
        XCTAssertEqual(UpdatePresentation.versionLabel(version: "0.26.0", build: "113"), "v0.26.0 (113)")
        XCTAssertEqual(UpdatePresentation.versionLabel(version: "0.26.0", build: nil), "v0.26.0")
        XCTAssertEqual(UpdatePresentation.versionLabel(version: "0.26.0", build: ""), "v0.26.0")
        XCTAssertEqual(UpdatePresentation.versionLabel(version: "0.26.0", build: "0.26.0"), "v0.26.0")
        // a build worked out from the version adds nothing
        XCTAssertEqual(UpdatePresentation.versionLabel(version: "0.29.1", build: "290199"), "v0.29.1")
        XCTAssertEqual(UpdatePresentation.versionLabel(version: "0.30.0-beta.1", build: "300001"), "v0.30.0-beta.1")
        XCTAssertEqual(UpdatePresentation.versionLabel(version: "0.30.0-beta.1", build: "1"), "v0.30.0-beta.1 (1)")
    }

    func testIdleRowIsAPlainCheck() {
        let row = UpdatePresentation.sidebarRow(for: nil, canCheckForUpdates: true)
        XCTAssertEqual(row.title, "Check for Updates")
        XCTAssertNil(row.detail)
        XCTAssertFalse(row.highlighted)
        XCTAssertTrue(row.enabled)
    }

    // sparkle refuses a check while it downloads in the background
    func testBackgroundCheckDisablesTheCheck() {
        let row = UpdatePresentation.sidebarRow(for: nil, canCheckForUpdates: false)
        XCTAssertEqual(row.title, "Check for Updates")
        XCTAssertEqual(row.detail, "Checking…")
        XCTAssertFalse(row.enabled)
    }

    // the session holding a downloaded update keeps canCheckForUpdates false;
    // nothing is checking, so the row must not say so
    func testReadyUpdateReplacesTheCheckAndNeverSaysChecking() {
        for canCheck in [true, false] {
            let row = UpdatePresentation.sidebarRow(for: .ready(version: "0.27.0"), canCheckForUpdates: canCheck)
            XCTAssertEqual(row.title, "Restart to Update")
            XCTAssertEqual(row.detail, "HyprMac 0.27.0 is ready to install")
            XCTAssertTrue(row.highlighted)
            XCTAssertTrue(row.enabled)
        }
    }

    func testAvailableUpdateShowsTheWindowAction() {
        let row = UpdatePresentation.sidebarRow(for: .available(version: "0.27.0"), canCheckForUpdates: true)
        XCTAssertEqual(row.title, "Show Update")
        XCTAssertEqual(row.detail, "HyprMac 0.27.0 is available")
        XCTAssertTrue(row.highlighted)
        XCTAssertTrue(row.enabled)
    }

    // the sidebar row and the menu bar dot's tooltip name the update the same way
    func testDetailMatchesTheMenuBarTooltip() {
        for notice in [UpdateNotice.available(version: "1.0"), .ready(version: "1.0")] {
            XCTAssertEqual(UpdatePresentation.sidebarRow(for: notice, canCheckForUpdates: true).detail,
                           MenuBarPresentation.updateHelp(for: notice))
        }
    }

    // a downloaded update installs without asking Sparkle for a check
    func testCanActivate() {
        XCTAssertTrue(UpdatePresentation.canActivate(notice: nil, canCheckForUpdates: true))
        XCTAssertFalse(UpdatePresentation.canActivate(notice: nil, canCheckForUpdates: false))
        XCTAssertFalse(UpdatePresentation.canActivate(notice: .available(version: "1.0"), canCheckForUpdates: false))
        XCTAssertTrue(UpdatePresentation.canActivate(notice: .ready(version: "1.0"), canCheckForUpdates: false))
    }
}

final class UpdateChannelTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite: String!

    override func setUp() {
        super.setUp()
        suite = "UpdateChannelTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    // the same sum as scripts/release.sh
    func testBuildNumberSortsBetasBelowTheirFinal() {
        XCTAssertEqual(UpdateChannel.buildNumber(for: "0.29.1"), 290199)
        XCTAssertEqual(UpdateChannel.buildNumber(for: "0.30.0-beta.1"), 300001)
        XCTAssertEqual(UpdateChannel.buildNumber(for: "0.30.0-beta.2"), 300002)
        XCTAssertEqual(UpdateChannel.buildNumber(for: "0.30.0"), 300099)
        XCTAssertEqual(UpdateChannel.buildNumber(for: "0.30.1"), 300199)
        XCTAssertEqual(UpdateChannel.buildNumber(for: "0.31.0-beta.1"), 310001)
        XCTAssertEqual(UpdateChannel.buildNumber(for: "1.2.3"), 1020399)
        // above every counted build so far
        XCTAssertGreaterThan(UpdateChannel.buildNumber(for: "0.29.1")!, 117)
        for bad in ["0.30", "0.30.0-beta.0", "0.30.0-beta.99", "0.30.0-beta.01", "0.30.0-rc.1",
                    "0.100.0", "0.30.100", "01.2.3", "0.08.0", "v0.30.0", "0.30.0-beta.1-beta.2", ""] {
            XCTAssertNil(UpdateChannel.buildNumber(for: bad), bad)
        }
    }

    func testBetaVersionsAndTheirBase() {
        XCTAssertTrue(UpdateChannel.isBeta("0.30.0-beta.1"))
        XCTAssertFalse(UpdateChannel.isBeta("0.30.0"))
        XCTAssertFalse(UpdateChannel.isBeta("0.30.0-rc.1"))
        XCTAssertEqual(UpdateChannel.baseVersion("0.30.0-beta.12"), "0.30.0")
        XCTAssertEqual(UpdateChannel.baseVersion("0.30.0"), "0.30.0")
    }

    func testStableBuildStartsOffTheBetaChannel() {
        let channel = UpdateChannel(defaults: defaults, runningVersion: "0.29.1")
        channel.adoptBetaBuild()
        XCTAssertFalse(channel.getsBetaUpdates)
        XCTAssertEqual(channel.allowedChannels, [])
        XCTAssertNil(defaults.object(forKey: UpdateChannel.betaUpdatesKey))
    }

    // the switch reaches Sparkle through allowedChannels, and every change
    // resets its cycle
    func testSwitchSetsTheChannelsAndResetsTheCycle() {
        let channel = UpdateChannel(defaults: defaults, runningVersion: "0.29.1")
        var resets = 0
        channel.onChange = { resets += 1 }
        channel.getsBetaUpdates = true
        XCTAssertEqual(channel.allowedChannels, ["beta"])
        XCTAssertEqual(resets, 1)
        channel.getsBetaUpdates = false
        XCTAssertEqual(channel.allowedChannels, [])
        XCTAssertEqual(resets, 2)
    }

    // installing a beta is the opt-in, and it lasts past the final
    func testBetaBuildCountsAsOnUntilTheUserChanges() {
        let beta = UpdateChannel(defaults: defaults, runningVersion: "0.30.0-beta.1")
        XCTAssertTrue(beta.getsBetaUpdates)
        beta.adoptBetaBuild()
        let final = UpdateChannel(defaults: defaults, runningVersion: "0.30.0")
        XCTAssertTrue(final.getsBetaUpdates)
        XCTAssertEqual(final.allowedChannels, ["beta"])
    }

    // off on a beta keeps the beta, and the next stable picks the Mac up
    func testTurningItOffOnABetaStaysOff() {
        let beta = UpdateChannel(defaults: defaults, runningVersion: "0.30.0-beta.3")
        beta.getsBetaUpdates = false
        beta.adoptBetaBuild()
        XCTAssertFalse(beta.getsBetaUpdates)
        XCTAssertEqual(beta.allowedChannels, [])
        let nextBeta = UpdateChannel(defaults: defaults, runningVersion: "0.30.0-beta.4")
        nextBeta.adoptBetaBuild()
        XCTAssertFalse(nextBeta.getsBetaUpdates)
    }

    func testDownloadStableTurnsBetasOffAndOpensTheLatestStable() {
        let channel = UpdateChannel(defaults: defaults, runningVersion: "0.30.0-beta.2")
        channel.adoptBetaBuild()
        var opened: [URL] = []
        channel.downloadStable { opened.append($0) }
        XCTAssertFalse(channel.getsBetaUpdates)
        XCTAssertEqual(opened.map(\.absoluteString),
                       ["https://github.com/zacharytgray/HyprMac/releases/latest/download/HyprMac.dmg"])
    }

    func testUpdatesCardExplainsBeta() {
        XCTAssertTrue(UpdateSettingsText.footer.hasPrefix("Betas come more often"))
        XCTAssertTrue(UpdateSettingsText.footer.contains("next stable release"))
        XCTAssertTrue(UpdateSettingsText.runningBeta("0.30.0-beta.1").contains("0.30.0-beta.1"))
        // the Experimental card is on in betas, so "beta" finds it too, after the switch
        XCTAssertEqual(SettingsSearchIndex.matches("beta").map(\.title), ["Get beta updates", "Experimental"])
        XCTAssertEqual(SettingsSearchIndex.matches("stable").map(\.title), ["Get beta updates"])
    }
}
