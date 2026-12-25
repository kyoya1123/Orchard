import Foundation

public struct XcodeProject: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case workspace
        case project
    }

    public let rootURL: URL
    public let fileURL: URL
    public let kind: Kind

    public init(rootURL: URL, fileURL: URL, kind: Kind) {
        self.rootURL = rootURL
        self.fileURL = fileURL
        self.kind = kind
    }

    public var displayName: String {
        fileURL.lastPathComponent
    }

    public var xcodebuildArguments: [String] {
        switch kind {
        case .workspace:
            ["-workspace", fileURL.path]
        case .project:
            ["-project", fileURL.path]
        }
    }
}

public struct XcodeDestination: Codable, Identifiable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case device
        case simulator
    }

    public let id: String
    public let name: String
    public let runtime: String
    public let kind: Kind
    public let modelCode: String

    public init(id: String, name: String, runtime: String, kind: Kind, modelCode: String = "") {
        self.id = id
        self.name = name
        self.runtime = runtime
        self.kind = kind
        self.modelCode = modelCode
    }

    public var displayName: String {
        let prefix = kind == .device ? "Device" : "Simulator"
        return "\(name) (\(prefix), \(runtime))"
    }

    public var xcodebuildDestination: String {
        switch kind {
        case .device:
            "platform=iOS,id=\(id)"
        case .simulator:
            "platform=iOS Simulator,id=\(id)"
        }
    }
}

public struct RunnableApp: Equatable, Sendable {
    public let appURL: URL
    public let bundleIdentifier: String

    public init(appURL: URL, bundleIdentifier: String) {
        self.appURL = appURL
        self.bundleIdentifier = bundleIdentifier
    }
}

public struct XcodeBuildSettings: Sendable {
    public let entries: [[String: String]]

    public init(entries: [[String: String]]) {
        self.entries = entries
    }

    /// The output of `xcodebuild -showBuildSettings -json`.
    public init(json: Data) throws {
        self.init(entries: try JSONDecoder().decode([Entry].self, from: json).map(\.buildSettings))
    }

    private struct Entry: Decodable {
        let buildSettings: [String: String]
    }

    public var firstRunnableApp: RunnableApp? {
        runnableEntries().first.map { entry in
            RunnableApp(
                appURL: URL(fileURLWithPath: entry.targetBuildDirectory).appendingPathComponent(entry.wrapperName),
                bundleIdentifier: entry.bundleIdentifier
            )
        }
    }

    /// The scheme's app, relocated from `BUILD_DIR` into a copy of the build's
    /// `Build/Products` directory. With several apps, the one built by the
    /// scheme's Run target (or else a target named like the scheme) is used, and
    /// none is guessed when neither matches.
    public func runnableApp(inProducts products: URL, scheme: String, launchTarget: String?) -> RunnableApp? {
        let candidates = runnableEntries()
        let chosen = candidates.count == 1
            ? candidates.first
            : candidates.first { $0.entry["TARGET_NAME"] == (launchTarget ?? scheme) }
        guard let entry = chosen,
              let buildDirectory = entry.entry["BUILD_DIR"], !buildDirectory.isEmpty else {
            return nil
        }
        let build = URL(fileURLWithPath: buildDirectory).standardizedFileURL.pathComponents
        let target = URL(fileURLWithPath: entry.targetBuildDirectory).standardizedFileURL.pathComponents
        guard target.count >= build.count, Array(target.prefix(build.count)) == build else {
            return nil
        }
        let directory = target.dropFirst(build.count)
            .reduce(products) { $0.appendingPathComponent($1, isDirectory: true) }
        return RunnableApp(
            appURL: directory.appendingPathComponent(entry.wrapperName),
            bundleIdentifier: entry.bundleIdentifier
        )
    }

    private func runnableEntries() -> [(
        entry: [String: String], targetBuildDirectory: String, wrapperName: String, bundleIdentifier: String
    )] {
        entries.compactMap { entry in
            guard let targetBuildDirectory = entry["TARGET_BUILD_DIR"],
                  let wrapperName = entry["WRAPPER_NAME"],
                  wrapperName.hasSuffix(".app"),
                  let bundleIdentifier = entry["PRODUCT_BUNDLE_IDENTIFIER"],
                  !bundleIdentifier.isEmpty else {
                return nil
            }
            return (entry, targetBuildDirectory, wrapperName, bundleIdentifier)
        }
    }
}
