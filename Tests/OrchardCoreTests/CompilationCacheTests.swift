import Foundation
@testable import OrchardCore
import XCTest

final class CompilationCacheTests: XCTestCase {
    func testNeedsXcode27() {
        XCTAssertFalse(CompilationCache.supports(xcodeVersion: "Xcode 26.4\nBuild version 17E1"))
        XCTAssertTrue(CompilationCache.supports(xcodeVersion: "Xcode 27.3\nBuild version 27C47"))
        XCTAssertFalse(CompilationCache.supports(xcodeVersion: "xcode-select: error"))
    }

    func testEveryDirectoryThatDiffersBetweenWorktreesIsMapped() {
        let settings = CompilationCache.buildSettings(
            worktree: "/repo/tree a", derivedData: "/dd/App", store: URL(fileURLWithPath: "/store")
        )

        for compiler in ["SWIFT", "CLANG"] {
            XCTAssertTrue(settings.contains(compiler + #"_OTHER_PREFIX_MAPPINGS=/dd/App=/^dd /repo/tree\ a=/^wt"#))
        }
        XCTAssertTrue(settings.contains("COMPILATION_CACHE_CAS_PATH=/store"))
    }
}
