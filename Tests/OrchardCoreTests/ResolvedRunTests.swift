import OrchardCore
import XCTest

final class ResolvedRunTests: XCTestCase {
    func testJSONRoundTripKeepsEveryField() throws {
        let root = URL(fileURLWithPath: "/tmp/日本語 と空白/worktree", isDirectory: true)
        let resolved = ResolvedRun(
            worktree: WorktreeContext(
                project: XcodeProject(rootURL: root, fileURL: root.appendingPathComponent("App.xcworkspace"), kind: .workspace),
                gitInfo: GitInfo(rootURL: root, branchName: "feature/a\"b", lastModified: Date(timeIntervalSince1970: 1_700_000_000.5))
            ),
            scheme: "Prod Debug",
            destination: XcodeDestination(id: "U", name: "Test’s iPhone 📱", runtime: "27.0", kind: .device, modelCode: "iPhone18,1")
        )
        XCTAssertEqual(try ResolvedRun(json: resolved.json()), resolved)
    }

    func testJSONRoundTripWithoutGit() throws {
        let root = URL(fileURLWithPath: "/tmp/p", isDirectory: true)
        let resolved = ResolvedRun(
            worktree: WorktreeContext(
                project: XcodeProject(rootURL: root, fileURL: root.appendingPathComponent("P.xcodeproj"), kind: .project),
                gitInfo: nil
            ),
            scheme: "App",
            destination: XcodeDestination(id: "U", name: "main", runtime: "iOS 27", kind: .simulator)
        )
        XCTAssertEqual(try ResolvedRun(json: resolved.json()), resolved)
    }
}
