import Foundation

public struct XcodeService: Sendable {
    public init() {}

    public func schemes(project: XcodeProject) async throws -> [String] {
        let derivedData = await BuildSession.managedOwner(of: project)
            .map { ManagedDerivedData.directory(forProjectPath: $0.projectPath) }
        // `-list` rejects `-derivedDataPath` and leaves a log directory per worktree
        // in the standard root, without the `info.plist` the collector needs.
        let location = derivedData.map { ["-IDECustomDerivedDataLocation=\($0.path)"] } ?? []
        let output = try await SourcePackageCache(managedDerivedData: derivedData).withCache(project: project) { packageArguments in
            try await ProcessRunner.run(
                executableURL: URL(fileURLWithPath: "/usr/bin/xcodebuild"),
                arguments: project.xcodebuildArguments + packageArguments + location + ["-list", "-json"],
                currentDirectoryURL: project.rootURL
            )
        }

        let data = Data(output.utf8)
        let decoded = try JSONDecoder().decode(XcodeListResponse.self, from: data)
        let schemes = decoded.project?.schemes ?? decoded.workspace?.schemes ?? []
        return schemes.sorted()
    }

    public func destinations() async throws -> [XcodeDestination] {
        let output = try await ProcessRunner.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/xcrun"),
            arguments: ["xcdevice", "list", "--timeout", "5"],
            currentDirectoryURL: nil
        )

        let data = Data(output.utf8)
        let decoded = try JSONDecoder().decode([XCDevice].self, from: data)

        return decoded
            .filter { $0.available && !$0.ignored && $0.supportedDestinationKind != nil }
            .map { device in
                XcodeDestination(
                    id: device.identifier,
                    name: device.name,
                    runtime: device.operatingSystemVersion,
                    kind: device.supportedDestinationKind ?? .simulator,
                    modelCode: device.modelCode ?? ""
                )
            }
            .sorted {
                if $0.kind != $1.kind {
                    return $0.kind == .device
                }

                if $0.name == $1.name {
                    return $0.runtime > $1.runtime
                }

                return $0.name < $1.name
            }
    }
}

private struct XcodeListResponse: Decodable {
    let project: XcodeListContainer?
    let workspace: XcodeListContainer?
}

private struct XcodeListContainer: Decodable {
    let schemes: [String]?
}

private struct XCDevice: Decodable {
    let name: String
    let identifier: String
    let operatingSystemVersion: String
    let available: Bool
    let ignored: Bool
    let simulator: Bool
    let platform: String
    let modelCode: String?

    var supportedDestinationKind: XcodeDestination.Kind? {
        switch platform {
        case "com.apple.platform.iphoneos":
            simulator ? nil : .device
        case "com.apple.platform.iphonesimulator":
            simulator ? .simulator : nil
        default:
            nil
        }
    }
}
