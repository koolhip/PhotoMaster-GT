import XCTest
import PhotoMasterLocalization
@testable import PhotoMasterApp

final class OrganizationLibraryNoticeTests: XCTestCase {
    func testLibraryOnlySuppressesEmptySuccessButMixedPreservesResults() {
        let only = OrganizationLibraryNotice.make(filesCount: 0, skippedLibraries: ["O / Photos.photoslibrary"])
        XCTAssertEqual(only?.blocksEmptyResults, true)
        XCTAssertEqual(only?.title, AppL10n.message("pc7d9268dec19"))
        XCTAssertEqual(OrganizationLibraryNotice.make(filesCount: 3, skippedLibraries: ["O / Photos.photoslibrary"])?.blocksEmptyResults, false)
        XCTAssertNil(OrganizationLibraryNotice.make(filesCount: 0, skippedLibraries: []))
    }
    func testLibraryNoticeDoesNotHideUnreadableGeneralFiles() {
        XCTAssertEqual(OrganizationLibraryNotice.make(filesCount: 0, skippedLibraries: ["O / Photos.photoslibrary"], issueCount: 1)?.blocksEmptyResults, false)
    }
}
