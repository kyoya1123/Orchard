import Foundation
@testable import OrchardCore
import XCTest

final class CompilationCacheTests: XCTestCase {
    private let store = URL(fileURLWithPath: "/tmp/store")

    func testSettingsShareOneStoreWithoutNamingASlot() {
        let settings = CompilationCache.slotBuildSettings(xcodeVersion: "Xcode 27.3\nBuild version 27C47", store: store)

        XCTAssertTrue(settings.contains("COMPILATION_CACHE_ENABLE_CACHING=YES"))
        XCTAssertTrue(settings.contains("COMPILATION_CACHE_CAS_PATH=/tmp/store"))
        for compiler in ["SWIFT", "CLANG"] {
            XCTAssertTrue(settings.contains("\(compiler)_ENABLE_PREFIX_MAPPING=YES"))
            XCTAssertTrue(settings.contains("\(compiler)_ENABLE_PROJECT_PREFIX_MAPPING=YES"))
            XCTAssertTrue(settings.contains {
                $0.hasPrefix("\(compiler)_OTHER_PREFIX_MAPPINGS=$(DERIVED_DATA_DIR)=/^dd ")
            })
        }
    }

    func testOlderOrUnknownXcodeBuildsWithoutTheCache() {
        for version in ["Xcode 26.4\nBuild version 26E1", "", "xcode-select: error"] {
            XCTAssertEqual(CompilationCache.slotBuildSettings(xcodeVersion: version, store: store), [])
        }
    }

    func testDisabledByZero() async {
        let settings = await CompilationCache.slotBuildSettings(environment: ["ORCHARD_COMPILATION_CACHE": "0"])
        XCTAssertEqual(settings, [])
    }

    func testXcslotArgumentsPlaceSettingsBeforeTheBuildAction() {
        let builder = XcslotBuilder(
            executableURL: URL(fileURLWithPath: "/bin/xcslot"), productsRoot: URL(fileURLWithPath: "/tmp/products")
        )
        let project = XcodeProject(
            rootURL: URL(fileURLWithPath: "/tmp/repo"),
            fileURL: URL(fileURLWithPath: "/tmp/repo/App.xcodeproj"),
            kind: .project
        )
        let destination = XcodeDestination(id: "UDID-1", name: "iPhone", runtime: "iOS 27", kind: .simulator)

        let arguments = builder.arguments(
            project: project, scheme: "App", destination: destination, buildSettings: ["A=1", "B=2"]
        )

        XCTAssertEqual(Array(arguments.suffix(3)), ["A=1", "B=2", "build"])
    }

    func testPassthroughKeepsXcslotOptionsAheadOfTheSettings() {
        let xcslot = URL(fileURLWithPath: "/bin/xcslot")
        let command = XcodebuildPassthrough.make(
            arguments: ["--products-to", "out", "-scheme", "App", "build"], xcslot: xcslot, buildSettings: ["A=1"]
        )

        XCTAssertEqual(command.executableURL, xcslot)
        XCTAssertEqual(command.arguments, ["xcodebuild", "--products-to", "out", "-scheme", "App", "build", "A=1"])
    }

    func testPassthroughWithoutXcslotLeavesXcodeDerivedDataSettingsAlone() {
        let command = XcodebuildPassthrough.make(arguments: ["-scheme", "App"], xcslot: nil, buildSettings: ["A=1"])

        XCTAssertEqual(command.executableURL.path, "/usr/bin/xcodebuild")
        XCTAssertEqual(command.arguments, ["-scheme", "App"])
    }
}
