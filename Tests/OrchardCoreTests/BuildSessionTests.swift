import Foundation
@testable import OrchardCore
import XCTest

final class BuildSessionTests: XCTestCase, @unchecked Sendable {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BuildSessionTests-\(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
    }

    private func owner(_ worktree: String) -> ArtifactOwner {
        ArtifactOwner(projectPath: worktree + "/App.xcodeproj", worktreePath: worktree, repositoryPath: "/repo")
    }

    func testWorktreesGetTheirOwnDerivedDataInTheStandardRoot() {
        let root = directory!
        let packages = ["-clonedSourcePackagesDirPath", "/packages"]
        let first = BuildSession.make(owner: owner("/repo/a"), packageArguments: packages, derivedDataRoot: root)
        let second = BuildSession.make(owner: owner("/repo/b"), packageArguments: packages, derivedDataRoot: root)

        XCTAssertNotEqual(first.locationArguments[1], second.locationArguments[1])
        XCTAssertTrue(first.locationArguments[1].hasPrefix(root.path + "/"))
        XCTAssertEqual(Array(first.locationArguments.dropFirst(2)), packages)
        XCTAssertFalse(first.buildSettings.isEmpty)
    }

    func testWithoutAnOwnerXcodesOwnDerivedDataIsLeftUntouched() {
        let session = BuildSession.make(owner: nil, packageArguments: ["-clonedSourcePackagesDirPath", "/packages"])

        XCTAssertEqual(session.locationArguments, ["-clonedSourcePackagesDirPath", "/packages"])
        XCTAssertEqual(session.buildSettings, [])
    }

    func testPassthroughResolvesTheProjectLikeXcodebuild() throws {
        let nested = directory.appendingPathComponent("ios")
        for path in ["App.xcodeproj", "ios/Other.xcworkspace"] {
            try FileManager.default.createDirectory(at: directory.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        let empty = directory.appendingPathComponent("docs")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)

        XCTAssertEqual(XcodebuildPassthrough.project(in: ["-scheme", "App"], directory: directory)?.fileURL.lastPathComponent, "App.xcodeproj")
        XCTAssertEqual(
            XcodebuildPassthrough.project(in: ["-workspace", "ios/Other.xcworkspace"], directory: directory)?.rootURL.path,
            nested.resolvingSymlinksInPath().path
        )
        XCTAssertNil(XcodebuildPassthrough.project(in: ["-scheme", "App"], directory: empty))
    }

    func testCommandsThatBuildNothingPassThroughUnchanged() async throws {
        let arguments = try await XcodebuildPassthrough.run(
            arguments: ["-version"], directory: directory, message: { _ in }, execute: { $0 }
        )
        XCTAssertEqual(arguments, ["-version"])
    }

    func testPermitsCapConcurrentBuildsAndAreReusable() async throws {
        let permits = BuildPermits(directory: directory, limit: 2)
        let first = try await permits.acquire()
        let second = try await permits.acquire()
        struct Cancelled: Error {}
        nonisolated(unsafe) var waited = false
        do {
            _ = try await permits.acquire(waiting: { waited = true }, checkCancellation: { if waited { throw Cancelled() } })
            XCTFail("A third build must wait")
        } catch is Cancelled {}

        first.close()
        let third = try await permits.acquire()
        second.close()
        third.close()
    }

    func testKeptAppSurvivesTheNextBuildAndReplacesThePreviousOne() throws {
        let built = directory.appendingPathComponent("dd/App.app")
        try FileManager.default.createDirectory(at: built, withIntermediateDirectories: true)
        let binary = built.appendingPathComponent("App")
        let products = BuildProducts(root: directory.appendingPathComponent("products"))
        let destination = XcodeDestination(id: "UDID", name: "iPhone", runtime: "", kind: .simulator)
        let app = RunnableApp(appURL: built, bundleIdentifier: "example.app")

        try Data("one".utf8).write(to: binary)
        let kept = try products.keep(app, for: destination)
        try Data("two".utf8).write(to: binary)
        XCTAssertEqual(try String(contentsOf: kept.appURL.appendingPathComponent("App"), encoding: .utf8), "one")

        let next = try products.keep(app, for: destination)
        XCTAssertEqual(next, kept)
        XCTAssertEqual(try String(contentsOf: kept.appURL.appendingPathComponent("App"), encoding: .utf8), "two")
    }
}
