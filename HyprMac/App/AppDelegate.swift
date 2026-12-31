// AppDelegate. Owns the `WindowManager` instance, the stage (onboarding,
// the Access step and the tutorial) and the What's New window an update
// shows.

import Cocoa

/// Application lifecycle delegate.
///
/// At launch: waits for AX permission on the stage when it's missing,
/// starts the `WindowManager`, and decides between onboarding (fresh
/// install only) and What's New (after an update). At quit: stops the
/// manager and restores the Caps Lock remap.
class AppDelegate: NSObject, NSApplicationDelegate {
    var windowManager: WindowManager?
    private var whatsNewController: WhatsNewWindowController?
    private var stage: StageSession?
    private var permissionPollTimer: Timer?
    private var diagnosticOnly = false
    private var dockIconObserver: NSObjectProtocol?
    private var terminateSignalSource: DispatchSourceSignal?
    private var launchedAt: TimeInterval?
    private var launchedAsLoginItem = false

    /// `hyprmac://` links from a status bar or another app. A raw Apple
    /// Event handler, so SwiftUI never sees the URL and opens no window for it.
    func applicationWillFinishLaunching(_ notification: Notification) {
        NSAppleEventManager.shared().setEventHandler(
            self, andSelector: #selector(handleGetURL(_:withReplyEvent:)),
            forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
    }

    // MARK: Dock and menu bar icons

    /// Activation policy for the Show in Dock setting. `.accessory` keeps
    /// HyprMac out of the Dock and ⌘-Tab. Info.plist sets `LSUIElement`, so
    /// launch and every later `open` of the running app start from
    /// `.accessory`. Without it, LaunchServices made the app `.regular`
    /// again each time it was opened.
    static func activationPolicy(showDockIcon: Bool) -> NSApplication.ActivationPolicy {
        showDockIcon ? .regular : .accessory
    }

    /// Apply the setting at launch and whenever it changes. The setting is
    /// read from UserDefaults so this runs before `UserConfig.shared` exists.
    private func installDockIconPolicy() {
        applyDockIconPolicy()
        dockIconObserver = NotificationCenter.default.addObserver(
            forName: .hyprMacDockIconChanged, object: nil, queue: .main) { [weak self] _ in
                self?.applyDockIconPolicy()
                // a policy switch can drop focus; keep Settings in front
                NSApp.activate(ignoringOtherApps: true)
            }
    }

    private func applyDockIconPolicy() {
        let showDockIcon = RuntimeVariant.inheritedBool(forKey: UserConfig.showDockIconKey)
        let wanted = Self.activationPolicy(showDockIcon: showDockIcon)
        let current = NSApp.activationPolicy()
        guard current != wanted else { return }
        hyprLog(.debug, .lifecycle, "activation policy \(current.rawValue) → \(wanted.rawValue) showDockIcon=\(showDockIcon)")
        NSApp.setActivationPolicy(wanted)
    }

    /// HyprMac runs until the user quits it. `MenuBarExtra(isInserted:)`
    /// makes SwiftUI answer true here, so closing the menu bar panel or
    /// Settings quit the app in v0.22.7.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// Opening HyprMac again (Spotlight, Finder, a Dock click) shows
    /// Settings. With both icons hidden, this is the way back in.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        hyprLog(.notice, .lifecycle, Self.reopenMessage(
            sinceLaunch: launchedAt.map { ProcessInfo.processInfo.systemUptime - $0 },
            asLoginItem: launchedAsLoginItem,
            sender: Self.senderName(of: NSAppleEventManager.shared().currentAppleEvent)))
        if !SettingsWindow.show() {
            hyprLog(.notice, .lifecycle, "reopen: no settings opener captured yet")
        }
        return false
    }

    /// The line a reopen logs. macOS turns a second launch request into a
    /// reopen, so two requests at login open Settings with nobody asking
    /// (#135). The age, the login mark and the sender tell the two apart.
    static func reopenMessage(sinceLaunch: TimeInterval?, asLoginItem: Bool, sender: String) -> String {
        let age = sinceLaunch.map { String(format: "%.1f s after launch", $0) } ?? "before launch finished"
        return "reopen: opening Settings, \(age), \(asLoginItem ? "launched as a login item" : "ordinary launch"), sent by \(sender)"
    }

    /// True when macOS marked the launch event as a login item's.
    static func isLoginItemLaunch(_ event: NSAppleEventDescriptor?) -> Bool {
        event?.eventID == AEEventID(kAEOpenApplication)
            && event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == OSType(keyAELaunchedAsLogInItem)
    }

    /// Program name and pid behind an Apple Event. `open` and Finder's
    /// helpers are often gone by the time the event is read.
    private static func senderName(of event: NSAppleEventDescriptor?) -> String {
        guard let pid = event?.attributeDescriptor(forKeyword: AEKeyword(keySenderPIDAttr))?.int32Value else { return "unknown" }
        var path = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return "pid \(pid), name unknown" }
        return "\(URL(fileURLWithPath: String(cString: path)).lastPathComponent) (pid \(pid))"
    }

    @objc private func handleGetURL(_ event: NSAppleEventDescriptor, withReplyEvent reply: NSAppleEventDescriptor) {
        guard let text = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue else { return }
        guard let url = URL(string: text), let command = ExternalCommand.parse(url) else {
            // a typo in another app's config should be findable in the log
            hyprLog(.notice, .lifecycle, "hyprmac:// link not understood: \(text.prefix(200))")
            return
        }
        windowManager?.handleExternalURL(command)
    }

    /// AX permission gate plus the rest of startup. Trusted →
    /// applies the Hypr key remap and starts the manager. Not
    /// trusted → shows the permissions gate and polls until the
    /// grant lands, then starts automatically. No relaunch needed:
    /// TCC flips `AXIsProcessTrusted` live for a running process.
    func applicationDidFinishLaunching(_ notification: Notification) {
        launchedAt = ProcessInfo.processInfo.systemUptime
        launchedAsLoginItem = Self.isLoginItemLaunch(NSAppleEventManager.shared().currentAppleEvent)
        installDockIconPolicy()

        hyprLog(.debug, .lifecycle, "bundle: \(Bundle.main.bundleIdentifier ?? "?")")
        hyprLog(.debug, .lifecycle, "AXIsProcessTrusted=\(AXIsProcessTrusted())")
        hyprLog(.debug, .lifecycle, "Input Monitoring access=\(PhysicalKeyMonitor.accessDescription)")

        #if HYPRMAC_DEBUG_VARIANT
        if CommandLine.arguments.contains("--request-accessibility") {
            diagnosticOnly = true
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
            let trusted = AXIsProcessTrustedWithOptions(options as CFDictionary)
            print("HyprMac accessibility request trusted=\(trusted) bundle=\(Bundle.main.bundleIdentifier ?? "?")")
            fflush(stdout)
            NSApp.terminate(nil)
            return
        }

        if CommandLine.arguments.contains("--check-input-monitoring") {
            diagnosticOnly = true
            print("HyprMac input monitoring access=\(PhysicalKeyMonitor.accessDescription) bundle=\(Bundle.main.bundleIdentifier ?? "?")")
            fflush(stdout)
            NSApp.terminate(nil)
            return
        }

        if CommandLine.arguments.contains("--check-accessibility") {
            diagnosticOnly = true
            let trusted = AXIsProcessTrusted()
            print("HyprMac accessibility trusted=\(trusted) bundle=\(Bundle.main.bundleIdentifier ?? "?")")
            fflush(stdout)
            NSApp.terminate(nil)
            return
        }
        #endif

        #if DEBUG
        if OverlayPreview.isRequested {
            diagnosticOnly = true
            OverlayPreview.run()
            return
        }
        #endif

        // one-shot frame diagnostic. runs before anything starts, so no
        // window manager and no key remap touch the machine.
        #if DEBUG
        if let probe = ProbeFrameArguments.parse(CommandLine.arguments) {
            switch probe {
            case let .success(arguments):
                ProbeFrame.run(arguments)
            case let .failure(reason):
                print("HyprMac --probe-frame: \(reason)")
                fflush(stdout)
                exit(1)
            }
        }
        #endif

        quitCleanlyOnSIGTERM()

        ScreenRecordingAccess.shared.reopenApp = { [weak self] in self?.reopen() }
        if AXIsProcessTrusted() {
            startAfterPermissionGranted()
        } else {
            showAccessStage()
        }
    }

    /// `kill`, launchd and a deploy script all stop HyprMac with SIGTERM.
    /// The default handler ends the process on the spot, so
    /// `applicationWillTerminate` never ran: Caps Lock stayed mapped to F18
    /// and hidden windows stayed parked. Route it through the normal quit.
    /// SIGKILL and a crash still skip it; the next launch or quit removes a
    /// remap they leave behind.
    private func quitCleanlyOnSIGTERM() {
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler {
            hyprLog(.notice, .lifecycle, "SIGTERM — quitting")
            NSApp.terminate(nil)
        }
        source.resume()
        terminateSignalSource = source
    }

    /// The small setup window closed. Its Screen Recording step was the
    /// question, so the start doesn't ask again.
    private func startAfterSetup() {
        permissionPollTimer?.invalidate()
        permissionPollTimer = nil
        guard windowManager == nil else { return }
        hyprLog(.notice, .lifecycle, "setup done — starting")
        startAfterPermissionGranted(asksForScreenRecording: false)
    }

    private func startAfterPermissionGranted(asksForScreenRecording: Bool = true) {
        // bound every synchronous AX round-trip for this process. the
        // macOS default is ~6s per message — one busy app (compiler,
        // hung Electron) parks our main thread that long per call.
        // yabai and AeroSpace both run at 1s.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 1.0)
        // a crash in the tutorial's pause lesson left tiling off; on again
        // before the remap and the window manager read it
        PauseLessonModel.resumeOwnedPause(config: UserConfig.shared)
        // a launch while paused removes the remap, which also clears one a
        // killed copy left behind
        KeyRemapper.applyHyprKey(UserConfig.shared.hyprKey, enabled: UserConfig.shared.enabled)
        startWindowManager(asksForScreenRecording: asksForScreenRecording && stage?.isShowing != true)
    }

    /// Access is missing: poll for the grant once per second and show the
    /// stage. A fresh install gets all of onboarding from Access, and the
    /// grant live-starts HyprMac, with no relaunch. A Mac that's already set
    /// up gets the small setup window, and HyprMac starts when that closes:
    /// tiling any sooner would move windows around and over it.
    private func showAccessStage() {
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            guard AXIsProcessTrusted() else { return }
            guard let self else { return }
            self.permissionPollTimer?.invalidate()
            self.permissionPollTimer = nil
            if self.stage?.accessOnly == true {
                hyprLog(.notice, .lifecycle, "AX permission granted — starting once setup is done")
            } else {
                hyprLog(.notice, .lifecycle, "AX permission granted — starting")
                self.startAfterPermissionGranted()
            }
            self.stage?.noteAccessGranted()
        }
        RunLoop.main.add(timer, forMode: .common)
        permissionPollTimer = timer

        if alreadyOnboarded {
            presentStage(.accessOnly())
        } else {
            presentStage(.onboarding(accessGranted: false, practiceHost: practiceHost))
        }
    }

    /// Construct `WindowManager`, start it when the user has not
    /// disabled HyprMac in config, and run the first-launch /
    /// version-bump welcome decision.
    func startWindowManager(asksForScreenRecording: Bool = true) {
        let config = UserConfig.shared
        windowManager = WindowManager(config: config)
        #if !HYPRMAC_DEBUG_VARIANT
        // the updater saves the desk before a relaunch and asks about fullscreen
        UpdateController.shared.windowManager = { [weak self] in self?.windowManager }
        #endif
        windowManager?.keybindOverlay.onShowTutorial = { [weak self] in
            self?.showTutorial()
        }
        windowManager?.holdsNotices = { [weak self] in self?.stage?.isShowing == true }
        // a tutorial cut short by a crash can leave its practice app's rule
        PracticeSession.removeRules(bundleID: PracticeSession.helperBundleID, from: config)
        // and its saved desk, which is dropped rather than put back
        windowManager?.discardTutorialDesk()
        if config.enabled {
            windowManager?.start(asksForScreenRecording: asksForScreenRecording)
        }
        checkFirstLaunchOrUpdate()
    }

    /// Read once per launch, before this launch writes its own flags.
    private lazy var alreadyOnboarded: Bool = RuntimeVariant.alreadyOnboarded(
        hasSeenOnboarding: RuntimeVariant.inheritedBool(forKey: "hasSeenOnboarding"),
        lastVersion: UserDefaults.standard.string(forKey: "lastSeenVersion"),
        hadConfigFile: UserConfig.shared.hadConfigFileAtLoad)

    private func checkFirstLaunchOrUpdate() {
        let currentVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
        let mode = Self.forcesOnboarding ? .onboarding : Self.forcesWhatsNew ? .whatsNew : RuntimeVariant.shouldShowWelcome(
            alreadyOnboarded: alreadyOnboarded,
            lastVersion: UserDefaults.standard.string(forKey: "lastSeenVersion"),
            currentVersion: currentVersion)

        if let mode {
            // small delay so the tiling engine settles first
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.present(mode)
            }
        }
        // after onboarding the stage's close checks instead
        if mode != .onboarding {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.windowManager?.checkSwipeConflicts()
            }
        } else if UserDefaults.standard.bool(forKey: Self.tutorialAfterReopenKey) {
            // onboarding reopened HyprMac for Screen Recording on its way
            // into the tutorial, or macOS's own Quit & Reopen did
            UserDefaults.standard.removeObject(forKey: Self.tutorialAfterReopenKey)
            showTutorialOnceSettled()
        }
        UserDefaults.standard.set(true, forKey: "hasSeenOnboarding")
        UserDefaults.standard.set(currentVersion, forKey: "lastSeenVersion")
    }

    /// Debug app only: `--force-onboarding` runs onboarding on a Mac that's
    /// set up. Make it yours writes real settings, so back them up first.
    private static var forcesOnboarding: Bool {
        #if HYPRMAC_DEBUG_VARIANT
        return CommandLine.arguments.contains("--force-onboarding")
        #else
        return false
        #endif
    }

    /// Debug app only: `--force-whats-new` shows What's New, which the Debug
    /// app otherwise never does, to check an upgrader's view.
    private static var forcesWhatsNew: Bool {
        #if HYPRMAC_DEBUG_VARIANT
        return CommandLine.arguments.contains("--force-whats-new")
        #else
        return false
        #endif
    }

    private func present(_ mode: WelcomeMode) {
        switch mode {
        case .onboarding:
            // a fresh install without access is on the stage already
            presentStage(.onboarding(accessGranted: true, practiceHost: practiceHost))
        case .whatsNew:
            whatsNewController?.dismiss()
            let controller = WhatsNewWindowController()
            whatsNewController = controller
            controller.show()
        }
    }

    /// The tutorial after a reopen waits for the first tile and the desk
    /// restore. Before that every workspace looks empty, so practice could
    /// take one the user's windows are about to come back to.
    private func showTutorialOnceSettled(waited: TimeInterval = 0) {
        let settled = windowManager?.hasSettledAfterLaunch == true || !UserConfig.shared.enabled
        guard settled || waited >= 10 else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                self?.showTutorialOnceSettled(waited: waited + 0.25)
            }
            return
        }
        hyprLog(.notice, .lifecycle, "tutorial after reopen: opening, \(settled ? "settled" : "gave up waiting") after \(waited) s")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.showTutorial() }
    }

    /// Set while onboarding waits on Screen Recording with the tutorial
    /// picked, so a reopen in between lands in it.
    static let tutorialAfterReopenKey = "openTutorialAfterReopen"

    /// Quit and open again, for a Screen Recording grant the running copy
    /// can't see. The desk is written down first, as for an update, and a
    /// shell waits for this process to end before it opens the app.
    func reopen() {
        windowManager?.saveRelaunchHandoff()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "while /bin/kill -0 \"$1\" 2>/dev/null; do /bin/sleep 0.1; done; /usr/bin/open \"$2\"",
                             "reopen", "\(getpid())", Bundle.main.bundlePath]
        do {
            try process.run()
        } catch {
            hyprLog(.warning, .lifecycle, "reopen: could not start the relaunch shell: \(error)")
            return
        }
        hyprLog(.notice, .lifecycle, "reopen: quitting, \(Bundle.main.bundlePath) opens once this copy is gone")
        NSApp.terminate(nil)
    }

    /// The menu bar, Hypr+K and Settings → General open the tutorial here.
    func showTutorial() {
        hyprLog(.debug, .lifecycle, "tutorial requested")
        // back at the lesson a run was left on, if one was
        presentStage(.tutorial(practiceHost: practiceHost, resume: TutorialResume.load()))
    }

    /// the window manager starts after access, so look it up late
    private var practiceHost: PracticeHost { LatePracticeHost { [weak self] in self?.windowManager } }

    /// The full-screen stage, one at a time.
    private func presentStage(_ session: StageSession) {
        guard stage?.isShowing != true else { return }
        whatsNewController?.dismiss()
        // the user's desk, written when the tutorial starts and put back on
        // every way out, after the practice cleanup
        session.onTutorialStart = { [weak self] in self?.windowManager?.snapshotDeskForTutorial() }
        session.onClose = { [weak self, weak session] in
            if session?.tutorialStarted == true { self?.windowManager?.restoreDeskAfterTutorial() }
            self?.stage = nil
            self?.windowManager?.checkSwipeConflicts()
            if session?.accessOnly == true { self?.startAfterSetup() }
        }
        session.onQuit = { [weak self] in
            self?.permissionPollTimer?.invalidate()
            self?.permissionPollTimer = nil
            NSApp.terminate(nil)
        }
        stage = session
        session.show()
    }

    /// System Settings may have changed a trackpad gesture since the last
    /// look.
    func applicationDidBecomeActive(_ notification: Notification) {
        windowManager?.checkSwipeConflicts()
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard !diagnosticOnly else { return }
        // a lesson left by quitting is where the tutorial opens next time;
        // then the helper, its rules and its workspace go
        stage?.noteLeaving()
        stage?.cleanUp()
        if stage?.tutorialStarted == true { windowManager?.restoreDeskAfterTutorial() }
        windowManager?.stop(keepPauseShortcut: false)
        // restore caps lock to normal when quitting
        KeyRemapper.restoreCapsLock()
    }
}
