import Foundation

/// Where and how one project is built. `orchard run` and `orchard xcodebuild`
/// share a worktree's DerivedData, and any difference in these arguments
/// rebuilds everything there, so both get them from here.
struct BuildSession: Sendable {
    let locationArguments: [String]
    let buildSettings: [String]
    /// Only builds in a managed DerivedData have a place for a log.
    let logURL: URL?

    /// Holds the project's DerivedData and a machine-wide build permit while `operation` runs.
    static func run<Value: Sendable>(
        project: XcodeProject,
        waiting: @Sendable (String) -> Void = { _ in },
        checkCancellation: @Sendable () throws -> Void = {},
        log: @Sendable (String) -> Void = { _ in },
        operation: @Sendable (BuildSession) async throws -> Value
    ) async throws -> Value {
        let owner = await managedOwner(of: project)
        let lease: ArtifactLease?
        if let owner {
            let lock = ArtifactStore().root
                .appendingPathComponent("locks/derived-data-\(ArtifactStore.key(owner.projectPath)).lock")
            if let free = try ArtifactLease.tryAcquire(lock) {
                lease = free
            } else {
                waiting("Waiting for another build of this worktree")
                lease = try await ArtifactLease.acquire(lock, shared: false, checkCancellation: checkCancellation)
            }
        } else {
            lease = nil
        }
        defer { lease?.close() }

        return try await SourcePackageCache(managedDerivedData: owner.map { ManagedDerivedData.directory(forProjectPath: $0.projectPath) }).withCache(
            project: project, checkCancellation: checkCancellation, log: log
        ) { packageArguments in
            let permit = try await BuildPermits().acquire(
                waiting: { waiting("Waiting for other builds to finish") }, checkCancellation: checkCancellation
            )
            defer { permit.close() }
            return try await operation(make(owner: owner, packageArguments: packageArguments))
        }
    }

    static func make(owner: ArtifactOwner?, packageArguments: [String],
                     derivedDataRoot: URL = ManagedDerivedData.standardRoot) -> BuildSession {
        guard let owner else {
            return BuildSession(locationArguments: packageArguments, buildSettings: [], logURL: nil)
        }
        let derivedData = ManagedDerivedData.directory(forProjectPath: owner.projectPath, root: derivedDataRoot)
        return BuildSession(
            locationArguments: ["-derivedDataPath", derivedData.path] + packageArguments,
            buildSettings: CompilationCache.buildSettings(worktree: owner.worktreePath, derivedData: derivedData.path),
            logURL: derivedData.appendingPathComponent("Logs/orchard-build.log")
        )
    }

    /// Nil builds in the standard DerivedData without the cache. Without a Git
    /// worktree there is no owner, and the collector could never reclaim the directory.
    static func managedOwner(of project: XcodeProject) async -> ArtifactOwner? {
        guard await CompilationCache.isAvailable() else { return nil }
        return try? await ArtifactOwner.resolve(project)
    }
}
