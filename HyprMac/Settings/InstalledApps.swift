// The apps on this Mac, for the workspace icon picker.

import Foundation

struct InstalledApp: Equatable, Identifiable {
    let bundleID: String
    let name: String
    var id: String { bundleID }

    static var folders: [URL] {
        ["/Applications", "/System/Applications", "/System/Library/CoreServices/Applications",
         NSHomeDirectory() + "/Applications"].map { URL(fileURLWithPath: $0, isDirectory: true) }
    }
    private static let finder = URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app")

    /// Every app in `folders` and one folder below, like Utilities, sorted by
    /// name. Reads each app's Info.plist, so not for the main thread.
    static func all(in folders: [URL] = folders, extra: [URL] = [finder]) -> [InstalledApp] {
        func contents(_ folder: URL) -> [URL] {
            (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey],
                                                          options: .skipsHiddenFiles)) ?? []
        }
        var urls = extra
        for item in folders.flatMap(contents) {
            if item.pathExtension == "app" {
                urls.append(item)
            } else if (try? item.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                urls += contents(item).filter { $0.pathExtension == "app" }
            }
        }
        var seen: Set<String> = []
        return urls.compactMap { url in
            guard let bundleID = Bundle(url: url)?.bundleIdentifier, seen.insert(bundleID).inserted else { return nil }
            let shown = FileManager.default.displayName(atPath: url.path)
            return InstalledApp(bundleID: bundleID, name: shown.hasSuffix(".app") ? String(shown.dropLast(4)) : shown)
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    static func matches(_ apps: [InstalledApp], query: String) -> [InstalledApp] {
        let query = query.trimmingCharacters(in: .whitespaces)
        return query.isEmpty ? apps : apps.filter { $0.name.localizedCaseInsensitiveContains(query) }
    }
}
