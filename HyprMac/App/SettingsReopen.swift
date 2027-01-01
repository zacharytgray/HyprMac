// System Settings' "Quit & Reopen" sometimes only quits. This opens HyprMac
// again when that happens.

import Cocoa

/// Makes sure HyprMac comes back after System Settings quits it.
///
/// Turning on Screen Recording offers "Quit & Reopen". Privacy & Security
/// sends the quit, waits about 3 s and then opens the app. Closing System
/// Settings in that time ends the process that was going to, and HyprMac stays
/// closed. So a quit from there starts a shell that outlives HyprMac and
/// opens it only when nothing else has.
enum SettingsReopen {
    /// How long System Settings gets to do it itself. It takes 3.2 s on
    /// macOS 27.2.
    static let grace: TimeInterval = 6
    static let pollInterval: TimeInterval = 0.5

    /// Whether the program at `path` is System Settings or its Privacy &
    /// Security pane, which runs as its own process. They quit another app
    /// only to open it again.
    static func isSystemSettings(_ path: String) -> Bool {
        guard path.hasPrefix("/System/") else { return false }
        return ["System Settings", "SecurityPrivacyExtension"]
            .contains(URL(fileURLWithPath: path).lastPathComponent)
    }

    /// $1 this process, $2 the app, $3 its program as `pgrep` matches it.
    /// Opening a running copy would show Settings, so it looks first.
    static let script = """
    while /bin/kill -0 "$1" 2>/dev/null; do /bin/sleep 0.1; done
    n=0
    while [ "$n" -lt \(Int(grace / pollInterval)) ]; do
      /bin/sleep \(pollInterval)
      /usr/bin/pgrep -f "$3" >/dev/null && exit 0
      n=$((n+1))
    done
    /usr/bin/open "$2"
    """

    /// A `pgrep -f` pattern for a process started from `path`, whatever its
    /// arguments. Anchored, so it can't match the shell that carries it.
    static func pattern(forProgram path: String) -> String {
        "^" + path.map { ".[]()*+?{}|^$\\".contains($0) ? "\\\($0)" : "\($0)" }.joined() + "( |$)"
    }

    static func arguments(pid: pid_t, app: String, program: String) -> [String] {
        ["-c", script, "reopen", "\(pid)", app, pattern(forProgram: program)]
    }

    /// HyprMac is quitting because the program at `sender` asked.
    static func noteQuit(from sender: String?) {
        guard let sender, isSystemSettings(sender), let program = Bundle.main.executablePath else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = arguments(pid: getpid(), app: Bundle.main.bundlePath, program: program)
        do {
            try process.run()
            hyprLog(.notice, .lifecycle, "System Settings quit HyprMac — opening it again in \(Int(grace)) s if it doesn't")
        } catch {
            hyprLog(.warning, .lifecycle, "System Settings quit HyprMac; could not start the reopen shell: \(error)")
        }
    }
}
