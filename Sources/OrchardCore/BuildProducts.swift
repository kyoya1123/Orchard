import Foundation

/// Keeps the app being installed apart from DerivedData, where the worktree's
/// next build may already be replacing it.
struct BuildProducts: Sendable {
    let root: URL

    static let defaultRoot = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Caches/Orchard/Products-v1")

    init(root: URL = BuildProducts.defaultRoot) { self.root = root }

    /// Keyed by destination: one run per destination is enforced, so this
    /// bounds disk use and keeps concurrent runs from sharing a directory.
    func directory(for destination: XcodeDestination) -> URL {
        root.appendingPathComponent(ArtifactStore.key(destination.id), isDirectory: true)
    }

    /// An APFS clone when DerivedData is on the same volume.
    func keep(_ app: RunnableApp, for destination: XcodeDestination) throws -> RunnableApp {
        let directory = directory(for: destination)
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let copy = directory.appendingPathComponent(app.appURL.lastPathComponent)
        try FileManager.default.copyItem(at: app.appURL, to: copy)
        return RunnableApp(appURL: copy, bundleIdentifier: app.bundleIdentifier)
    }

    /// Installation copies the app, so a kept one is only needed until its run
    /// has installed it; a removed destination's would remain forever.
    func pruneStale(keeping destination: XcodeDestination, olderThan age: TimeInterval = 7 * 86400, now: Date = Date()) {
        let keep = directory(for: destination).lastPathComponent
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: root.resolvingSymlinksInPath(), includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]
        )) ?? []
        for entry in entries where entry.lastPathComponent != keep && entry.lastPathComponent.count == 64 {
            guard let modified = try? entry.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  modified < now.addingTimeInterval(-age) else { continue }
            try? FileManager.default.removeItem(at: entry)
        }
    }
}
