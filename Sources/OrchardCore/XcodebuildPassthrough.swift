import Foundation

/// Runs a caller's own `xcodebuild` command the way `orchard run` builds.
public enum XcodebuildPassthrough {
    /// Calls `execute` with the complete xcodebuild arguments, holding the
    /// build's locks until it returns.
    public static func run<Value: Sendable>(
        arguments: [String], directory: URL,
        message: @Sendable (String) -> Void,
        execute: @Sendable ([String]) async throws -> Value
    ) async throws -> Value {
        // Without a scheme (`-version`, `-list`, `-exportArchive`) nothing is
        // built, and xcodebuild rejects `-derivedDataPath`.
        guard arguments.contains("-scheme") else { return try await execute(arguments) }
        guard !choosesOwnLocation(arguments), let project = project(in: arguments, directory: directory) else {
            let permit = try await BuildPermits().acquire(waiting: { message("Waiting for other builds to finish\n") })
            defer { permit.close() }
            return try await execute(arguments)
        }
        return try await BuildSession.run(
            project: project, waiting: { message($0 + "\n") }, log: message
        ) { session in
            try await execute(arguments + session.locationArguments + session.buildSettings)
        }
    }

    static func choosesOwnLocation(_ arguments: [String]) -> Bool {
        arguments.contains { ["-derivedDataPath", "-clonedSourcePackagesDirPath"].contains($0) }
    }

    /// The project xcodebuild itself would use: the named one, or the current directory's.
    static func project(in arguments: [String], directory: URL) -> XcodeProject? {
        for (option, kind) in [("-workspace", XcodeProject.Kind.workspace), ("-project", .project)] {
            guard let index = arguments.firstIndex(of: option), index + 1 < arguments.count else { continue }
            let path = arguments[index + 1]
            let file = (path.hasPrefix("/") ? URL(fileURLWithPath: path) : directory.appendingPathComponent(path))
                .standardizedFileURL.resolvingSymlinksInPath()
            return XcodeProject(rootURL: file.deletingLastPathComponent(), fileURL: file, kind: kind)
        }
        guard let project = try? ProjectDetector().detect(from: directory),
              project.rootURL.path == directory.resolvingSymlinksInPath().standardizedFileURL.path else { return nil }
        return project
    }
}
