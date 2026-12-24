import Foundation

/// The apps that are never read, shown to the model or touched.
public struct ExcludedApps: Sendable {
    private let bundleIDs: Set<String>

    public init(_ bundleIDs: Set<String> = ActionGate.defaultExclusions) {
        self.bundleIDs = Set(bundleIDs.map { $0.lowercased() })
    }

    /// Also true for an app's helpers, whose IDs begin with the app's.
    public func contains(_ bundleID: String) -> Bool {
        let id = bundleID.lowercased()
        // An app that cannot be told counts as excluded.
        return id.allSatisfy(\.isWhitespace) || bundleIDs.contains { id == $0 || id.hasPrefix($0 + ".") }
    }
}

/// An app that could be opened.
public struct AppCandidate: Sendable, Equatable {
    /// Where it was found, and where that leads if it is a link.
    public let path, resolvedPath: String
    public let bundleID: String
    public let names: [String]

    public init(path: String, resolvedPath: String, bundleID: String, names: [String]) {
        self.path = path
        self.resolvedPath = resolvedPath
        self.bundleID = bundleID
        self.names = names
    }
}

public enum AppMatch {
    /// The one app with exactly this name, ignoring case and ".app". Nil if
    /// there is none or more than one, or if Tecc must not open it.
    public static func find(
        _ name: String, among apps: [AppCandidate], excluded: ExcludedApps, home: String
    ) -> AppCandidate? {
        let wanted = plain(name)
        guard !wanted.isEmpty, !wanted.contains(where: { "/:".contains($0) }) else { return nil }
        let matches = apps.filter { $0.names.contains { plain($0) == wanted } }
        // One that must not be opened still makes the name unclear.
        guard Set(matches.map(\.resolvedPath)).count == 1,
              !matches.contains(where: { excluded.contains($0.bundleID) }) else { return nil }
        return matches.first { isInPlace($0, folders(home: home)) }
    }

    /// The one app outside the folders that may be opened too.
    public static let finder = "/System/Library/CoreServices/Finder.app"
    /// Where macOS keeps Safari. The one in /Applications is a hidden link to it.
    private static let safariFolder = "/System/Volumes/Preboot/Cryptexes/App/System/Applications/"

    /// Where apps may be opened from, subfolders included.
    public static func folders(home: String) -> [String] {
        ["/Applications", "/System/Applications", home + "/Applications"]
    }

    private static func plain(_ name: String) -> String {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return name.hasSuffix(".app") ? String(name.dropLast(4)) : name
    }

    private static func isInPlace(_ app: AppCandidate, _ folders: [String]) -> Bool {
        func isInside(_ path: String) -> Bool {
            folders.contains { folder in
                guard path.hasPrefix(folder + "/") else { return false }
                let parts = path.dropFirst(folder.count + 1).lowercased().split(separator: "/")
                // Not the helpers inside another app.
                return parts.last?.hasSuffix(".app") == true && !parts.contains("..")
                    && !parts.dropLast().contains { $0.hasSuffix(".app") }
            }
        }
        if app.bundleID == "com.apple.finder", app.path == finder, app.resolvedPath == finder { return true }
        // Only Apple can change what is in that folder.
        return isInside(app.path) && (isInside(app.resolvedPath)
            || app.resolvedPath.hasPrefix(safariFolder) && app.resolvedPath.hasSuffix(".app")
                && !app.resolvedPath.dropFirst(safariFolder.count).contains("/"))
    }
}
