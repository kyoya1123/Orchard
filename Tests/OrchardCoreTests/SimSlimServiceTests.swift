import XCTest
@testable import OrchardCore

final class SimSlimServiceTests: XCTestCase {
    func testMissingMarkerNeedsSlim() {
        XCTAssertTrue(SimSlimService.needsSlim(markerContents: nil, except: ["store"]))
    }

    func testMatchingMarkerIsAlreadySlim() {
        let contents = SimSlimService.markerContents(except: ["widgets", "store"])
        XCTAssertEqual(contents, "except=store,widgets")
        XCTAssertFalse(SimSlimService.needsSlim(markerContents: contents + "\n", except: ["store", "widgets"]))
    }

    func testChangedCategoriesNeedSlim() {
        XCTAssertTrue(SimSlimService.needsSlim(markerContents: "except=store,widgets", except: ["store"]))
        XCTAssertTrue(SimSlimService.needsSlim(markerContents: "except=store", except: []))
    }

    func testEmptyLegacyMarkerCountsAsStoreAndWidgets() {
        XCTAssertFalse(SimSlimService.needsSlim(markerContents: "", except: ["store", "widgets"]))
        XCTAssertTrue(SimSlimService.needsSlim(markerContents: "", except: ["store"]))
    }

    func testNoExceptionsDoNotReadBackAsLegacy() {
        let contents = SimSlimService.markerContents(except: [])
        XCTAssertFalse(SimSlimService.needsSlim(markerContents: contents, except: []))
        XCTAssertTrue(SimSlimService.needsSlim(markerContents: contents, except: ["store", "widgets"]))
    }
}
