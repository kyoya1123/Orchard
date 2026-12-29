import Foundation

/// Build settings that let every worktree and repository share compiler results
/// through one content-addressed store. Prefix mapping keeps absolute paths out
/// of the cache keys, so a file compiled in one worktree is a hit in another.
enum CompilationCache {
    /// Xcode's own default for builds in the standard DerivedData location, so
    /// plain `xcodebuild` builds with caching enabled share the same store.
    static let defaultStore = ManagedDerivedData.standardRoot.appendingPathComponent("CompilationCache.noindex")

    /// Without a limit the store grows with every branch built.
    static let sizeLimit = "20G"

    // Prefix mapping build settings first shipped in Xcode 27. Caching without
    // them would store results that no other directory can reuse.
    static let minimumXcodeVersion = 27

    static func isAvailable(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) async -> Bool {
        guard environment["ORCHARD_COMPILATION_CACHE"] != "0",
              let version = try? await ProcessRunner.run(
                  executableURL: URL(fileURLWithPath: "/usr/bin/xcodebuild"),
                  arguments: ["-version"], currentDirectoryURL: nil
              ) else { return false }
        return supports(xcodeVersion: version)
    }

    static func supports(xcodeVersion: String) -> Bool {
        majorVersion(of: xcodeVersion).map { $0 >= minimumXcodeVersion } ?? false
    }

    /// Compile commands name files in the worktree and in DerivedData (packages,
    /// generated headers and module maps). Leaving either unmapped makes every
    /// file that sees it a miss in other worktrees.
    static func buildSettings(worktree: String, derivedData: String, store: URL = defaultStore) -> [String] {
        let mappings = [escaped("\(derivedData)=/^dd"), escaped("\(worktree)=/^wt")].joined(separator: " ")
        return [
            "COMPILATION_CACHE_ENABLE_CACHING=YES",
            "COMPILATION_CACHE_CAS_PATH=\(store.path)",
            "COMPILATION_CACHE_LIMIT_SIZE=\(sizeLimit)"
        ] + ["SWIFT", "CLANG"].flatMap { compiler in
            [
                "\(compiler)_ENABLE_PREFIX_MAPPING=YES",
                "\(compiler)_ENABLE_PROJECT_PREFIX_MAPPING=YES",
                "\(compiler)_OTHER_PREFIX_MAPPINGS=\(mappings)"
            ]
        }
    }

    /// Build setting lists split on spaces and honor backslash escapes.
    private static func escaped(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: " ", with: "\\ ")
    }

    /// The first line of `xcodebuild -version` is `Xcode <version>`.
    static func majorVersion(of output: String) -> Int? {
        guard let line = output.split(separator: "\n").first, line.hasPrefix("Xcode ") else { return nil }
        return line.dropFirst("Xcode ".count).split(separator: ".").first.flatMap { Int($0) }
    }
}
