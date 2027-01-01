// Window corner radius for the focus border and dim overlay.
//
// macOS apps render their corners themselves and there's no public AX
// attribute to read the actual radius. Per-bundle override tables and
// dynamic probing both produced inconsistent results across apps, so
// we use one user-configurable global radius. Its default remains keyed
// to the macOS version so existing installations keep their appearance.
// The value aligns dim cut-outs with optional borders. Hypr key marks
// have their own stylistic roundness setting.

import Cocoa

enum WindowCornerRadius {

    /// Current effective radius: an explicit user override, or the
    /// OS-version-dependent default when no override is persisted.
    static var global: CGFloat { UserConfig.shared.windowCornerRadius }

    /// Resolve the radius for `wid`: the same global value for every window
    /// but a standard alert on macOS 27, whose corners the system draws at
    /// one known radius (`AlertHosts`).
    static func resolve(for wid: CGWindowID) -> CGFloat {
        AlertHosts.shared.host(of: wid) == nil ? global : AlertHosts.cornerRadius
    }
}
