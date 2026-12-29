import Foundation

/// Runs a caller's own `xcodebuild` command the way `orchard run` builds.
/// Both land in the same slots, and a slot rebuilds everything whenever its
/// build settings change, so they must agree on the cache settings.
public struct XcodebuildPassthrough: Equatable, Sendable {
    public let executableURL: URL
    public let arguments: [String]

    public static func resolve(arguments: [String], directory: URL) async -> XcodebuildPassthrough {
        guard let xcslot = XcslotBuilder.locate(), await XcslotBuilder.isInsideGitWorkTree(directory) else {
            return make(arguments: arguments, xcslot: nil, buildSettings: [])
        }
        return make(arguments: arguments, xcslot: xcslot, buildSettings: await CompilationCache.slotBuildSettings())
    }

    static func make(arguments: [String], xcslot: URL?, buildSettings: [String]) -> XcodebuildPassthrough {
        guard let xcslot else {
            return XcodebuildPassthrough(executableURL: URL(fileURLWithPath: "/usr/bin/xcodebuild"), arguments: arguments)
        }
        // xcslot only reads its own options (`--products-to`) ahead of the first
        // xcodebuild argument, so the settings go last.
        return XcodebuildPassthrough(executableURL: xcslot, arguments: ["xcodebuild"] + arguments + buildSettings)
    }
}
