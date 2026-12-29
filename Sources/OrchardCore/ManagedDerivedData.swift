import Foundation

/// DerivedData directories that only Orchard builds in. The cache settings would
/// make Xcode and Orchard rebuild each other's products in Xcode's own directory.
/// They sit in the standard root so they follow it to another volume.
enum ManagedDerivedData {
    static let standardRoot = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Developer/Xcode/DerivedData")

    /// Losing one costs a build that is served from the compilation cache, so
    /// only the most recently used are worth their gigabytes.
    static let limit = 10

    /// Derived from the project path so the collector can find the owner without
    /// `info.plist`, which xcodebuild does not always write.
    static func name(forProjectPath path: String) -> String {
        let project = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        return "Orchard-\(project)-\(ArtifactStore.key(path).prefix(16))"
    }

    static func packageTemplates(root: URL = standardRoot) -> URL {
        root.resolvingSymlinksInPath().appendingPathComponent("OrchardSourcePackages.noindex", isDirectory: true)
    }

    /// Resolved because compilers report real paths, which prefix mapping must match.
    static func directory(forProjectPath path: String, root: URL = standardRoot) -> URL {
        root.resolvingSymlinksInPath().appendingPathComponent(name(forProjectPath: path), isDirectory: true)
    }
}
