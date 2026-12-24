import AppKit
import TeccCore

/// Opens apps by name for the model.
struct AppControl: Sendable {
    private static let longestWait = Duration.seconds(5)

    let excluded: ExcludedApps
    let latch: StopLatch
    let recorder: RunRecorder?
    /// Whether anything may be done now.
    let mayAct: @Sendable () async -> Bool

    /// True once the app is in front.
    func open(_ name: String) async -> Bool {
        guard let app = Self.find(name, excluded: excluded),
              await mayAct(), !latch.isStopped, !Task.isCancelled else { return false }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.promptsUserIfNeeded = false
        let mark = recorder?.actionBegins(opensApp: true)
        var isOpened = false
        defer { if let mark { recorder?.actionEnded(mark, wasSent: isOpened) } }
        guard let running = try? await NSWorkspace.shared.openApplication(
            at: URL(filePath: app.path), configuration: configuration
        ) else { return false }
        isOpened = true

        let clock = ContinuousClock()
        let end = clock.now + Self.longestWait
        while clock.now < end, !Task.isCancelled {
            if latch.isStopped { return false }
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == running.processIdentifier { return true }
            if await latch.waitForStop(upTo: .milliseconds(50)) { return false }
        }
        return false
    }

    /// Only looks.
    static func find(_ name: String, excluded: ExcludedApps) -> AppCandidate? {
        let home = NSHomeDirectory()
        return AppMatch.find(name, among: apps(home: home), excluded: excluded, home: home)
    }

    /// Everything that is running or installed, also what must not be opened,
    /// so that a name which fits several apps is noticed.
    private static func apps(home: String) -> [AppCandidate] {
        let running = NSWorkspace.shared.runningApplications.compactMap { app in
            app.activationPolicy == .prohibited ? nil : app.bundleURL.map { candidate($0, extraName: app.localizedName) }
        }
        let installed = AppMatch.folders(home: home).flatMap { folder in
            let files = FileManager.default.enumerator(
                at: URL(filePath: folder), includingPropertiesForKeys: nil,
                // Not .skipsHiddenFiles: the link to Safari is hidden.
                options: .skipsPackageDescendants
            )
            return (files?.compactMap { $0 as? URL } ?? []).filter { $0.pathExtension.lowercased() == "app" }
        }
        return (installed + [URL(filePath: AppMatch.finder)]).map { candidate($0) } + running
    }

    private static func candidate(_ url: URL, extraName: String? = nil) -> AppCandidate {
        let bundle = Bundle(url: url)
        let names = [
            url.lastPathComponent, FileManager.default.displayName(atPath: url.path), extraName,
            bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String,
            bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String,
        ]
        return AppCandidate(
            path: url.path, resolvedPath: url.resolvingSymlinksInPath().path,
            bundleID: bundle?.bundleIdentifier ?? "", names: names.compactMap { $0 }
        )
    }
}
