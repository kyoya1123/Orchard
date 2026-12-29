import Foundation

/// Build settings that let every slot and repository share compiler results
/// through one content-addressed store. Prefix mapping keeps absolute paths out
/// of the cache keys, so a file compiled in one slot is a hit in another.
enum CompilationCache {
    /// Xcode's own default for builds in the standard DerivedData location, so
    /// plain `xcodebuild` builds with caching enabled share the same store.
    static let defaultStore = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Developer/Xcode/DerivedData/CompilationCache.noindex")

    /// Without a limit the store grows with every branch built.
    static let sizeLimit = "20G"

    // Prefix mapping build settings first shipped in Xcode 27. Caching without
    // them would store results that no other directory can reuse.
    static let minimumXcodeVersion = 27

    static func slotBuildSettings(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) async -> [String] {
        guard isEnabled(environment: environment),
              let version = try? await ProcessRunner.run(
                  executableURL: URL(fileURLWithPath: "/usr/bin/xcodebuild"),
                  arguments: ["-version"], currentDirectoryURL: nil
              ) else { return [] }
        return slotBuildSettings(xcodeVersion: version, store: defaultStore)
    }

    static func isEnabled(environment: [String: String]) -> Bool {
        environment["ORCHARD_COMPILATION_CACHE"] != "0"
    }

    static func slotBuildSettings(xcodeVersion: String, store: URL) -> [String] {
        guard let major = majorVersion(of: xcodeVersion), major >= minimumXcodeVersion else { return [] }
        // The slot is only known once xcslot picks it, and its root may be a
        // symlink while compilers see real paths. DERIVED_DATA_DIR is already
        // resolved, and xcslot keeps the sources next to it in `src`.
        let mappings = "$(DERIVED_DATA_DIR)=/^dd $(DERIVED_DATA_DIR:dir:standardizepath)/src=/^wt"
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

    /// The first line of `xcodebuild -version` is `Xcode <version>`.
    static func majorVersion(of output: String) -> Int? {
        guard let line = output.split(separator: "\n").first, line.hasPrefix("Xcode ") else { return nil }
        return line.dropFirst("Xcode ".count).split(separator: ".").first.flatMap { Int($0) }
    }
}
