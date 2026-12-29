import Foundation
@testable import OrchardCore
import XCTest

final class XcodeBuildSettingsTests: XCTestCase {
    private func entry(target: String, wrapper: String, bundle: String) -> [String: String] {
        [
            "TARGET_BUILD_DIR": "/dd/Build/Products/Debug-iphonesimulator",
            "TARGET_NAME": target,
            "WRAPPER_NAME": wrapper,
            "PRODUCT_BUNDLE_IDENTIFIER": bundle
        ]
    }

    func testOnlyAppIsUsedWhateverItsTargetIsNamed() {
        let settings = XcodeBuildSettings(entries: [
            entry(target: "Widget", wrapper: "Widget.appex", bundle: "example.widget"),
            entry(target: "Main", wrapper: "App.app", bundle: "example.app")
        ])

        let app = settings.runnableApp(scheme: "Debug", launchTarget: nil)

        XCTAssertEqual(app?.appURL.path, "/dd/Build/Products/Debug-iphonesimulator/App.app")
        XCTAssertEqual(app?.bundleIdentifier, "example.app")
    }

    func testSeveralAppsNeedTheLaunchTargetOrTheSchemesName() {
        let settings = XcodeBuildSettings(entries: [
            entry(target: "Clip", wrapper: "Clip.app", bundle: "example.app.clip"),
            entry(target: "Main", wrapper: "Main.app", bundle: "example.app")
        ])

        XCTAssertEqual(settings.runnableApp(scheme: "Debug", launchTarget: "Main")?.bundleIdentifier, "example.app")
        XCTAssertEqual(settings.runnableApp(scheme: "Main", launchTarget: nil)?.bundleIdentifier, "example.app")
        XCTAssertNil(settings.runnableApp(scheme: "Debug", launchTarget: nil))
        XCTAssertNil(settings.runnableApp(scheme: "Main", launchTarget: "Other"))
    }

    func testSchemeFileGivesLaunchActionRunnableTarget() {
        let scheme = """
        <?xml version="1.0" encoding="UTF-8"?>
        <Scheme>
           <BuildAction>
              <BuildActionEntries>
                 <BuildActionEntry>
                    <BuildableReference BlueprintName = "Clip" BuildableName = "Clip.app"/>
                 </BuildActionEntry>
              </BuildActionEntries>
           </BuildAction>
           <TestAction>
              <MacroExpansion>
                 <BuildableReference BlueprintName = "Clip" BuildableName = "Clip.app"/>
              </MacroExpansion>
           </TestAction>
           <LaunchAction>
              <BuildableProductRunnable runnableDebuggingMode = "0">
                 <BuildableReference BlueprintName = "Main" BuildableName = "Main.app"/>
              </BuildableProductRunnable>
           </LaunchAction>
        </Scheme>
        """

        XCTAssertEqual(XcodeSchemeFile.launchTarget(in: Data(scheme.utf8)), "Main")
    }

    func testSchemeFileIsFoundInSharedData() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("SchemeFileTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let projectURL = directory.appendingPathComponent("App.xcodeproj")
        let schemes = projectURL.appendingPathComponent("xcshareddata/xcschemes")
        try FileManager.default.createDirectory(at: schemes, withIntermediateDirectories: true)
        try Data("""
        <Scheme><LaunchAction><BuildableProductRunnable>\
        <BuildableReference BlueprintName = "Main"/>\
        </BuildableProductRunnable></LaunchAction></Scheme>
        """.utf8).write(to: schemes.appendingPathComponent("Debug.xcscheme"))
        let project = XcodeProject(rootURL: directory, fileURL: projectURL, kind: .project)

        XCTAssertEqual(XcodeSchemeFile.launchTarget(project: project, scheme: "Debug"), "Main")
        XCTAssertNil(XcodeSchemeFile.launchTarget(project: project, scheme: "Missing"))
    }
}
