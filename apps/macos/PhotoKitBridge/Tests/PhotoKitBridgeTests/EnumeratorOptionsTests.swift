import XCTest
@testable import PhotoKitBridge

final class EnumeratorOptionsTests: XCTestCase {
    func testPreservationFetchOptionsIncludeHiddenAndAllBurstAssets() {
        let options = PhotoKitEnumerator.preservationFetchOptions()
        XCTAssertTrue(options.includeHiddenAssets)
        XCTAssertTrue(options.includeAllBurstAssets)
    }

    func testPreservationFetchOptionsReturnFreshInstanceEachCall() {
        let first = PhotoKitEnumerator.preservationFetchOptions()
        first.includeHiddenAssets = false
        first.includeAllBurstAssets = false

        let second = PhotoKitEnumerator.preservationFetchOptions()
        XCTAssertTrue(second.includeHiddenAssets)
        XCTAssertTrue(second.includeAllBurstAssets)
    }
}
