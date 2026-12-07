import Foundation

/// Reads a scheme's Run target from its `.xcscheme`. Schemes Xcode generates
/// on the fly have no file, so a missing answer is expected.
enum XcodeSchemeFile {
    static func launchTarget(project: XcodeProject, scheme: String) -> String? {
        for url in candidateURLs(project: project, scheme: scheme) {
            if let data = try? Data(contentsOf: url), let target = launchTarget(in: data) {
                return target
            }
        }
        return nil
    }

    static func launchTarget(in data: Data) -> String? {
        let delegate = LaunchTargetParser()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.target
    }

    private static func candidateURLs(project: XcodeProject, scheme: String) -> [URL] {
        var containers = [project.fileURL]
        if project.kind == .workspace {
            // A workspace's schemes usually live in the projects beside it.
            let siblings = (try? FileManager.default.contentsOfDirectory(
                at: project.fileURL.deletingLastPathComponent(), includingPropertiesForKeys: nil
            )) ?? []
            containers += siblings.filter { $0.pathExtension == "xcodeproj" }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
        }
        let fileName = "\(scheme).xcscheme"
        return containers.flatMap { container -> [URL] in
            let users = (try? FileManager.default.contentsOfDirectory(
                at: container.appendingPathComponent("xcuserdata"), includingPropertiesForKeys: nil
            )) ?? []
            return [container.appendingPathComponent("xcshareddata/xcschemes/\(fileName)")]
                + users.sorted { $0.lastPathComponent < $1.lastPathComponent }
                    .map { $0.appendingPathComponent("xcschemes/\(fileName)") }
        }
    }
}

private final class LaunchTargetParser: NSObject, XMLParserDelegate {
    private var path: [String] = []
    private(set) var target: String?

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName: String?,
        attributes: [String: String] = [:]
    ) {
        path.append(elementName)
        if target == nil,
           elementName == "BuildableReference",
           path.suffix(3) == ["LaunchAction", "BuildableProductRunnable", "BuildableReference"] {
            target = attributes["BlueprintName"]
            parser.abortParsing()
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName: String?
    ) {
        _ = path.popLast()
    }
}
