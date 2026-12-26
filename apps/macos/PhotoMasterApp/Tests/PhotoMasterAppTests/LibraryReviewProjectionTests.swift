import XCTest
@testable import PhotoMasterApp

final class LibraryReviewProjectionTests:XCTestCase {
    func testReadOnlyLibraryPagingAndSearchConstructAtMostFiftyRows() {
        let items=(0..<101).map { LibraryScanItem(id:"\($0)",filename:String(format:"사진-%03d.jpg",$0),date:nil,mediaType:1,resources:nil,visual:nil,issue:"read failed") }
        let report=LibraryScanReport(access:.full,inspected:101,groups:[],candidates:[],unresolved:items,visualSearchLimited:false)
        let page=LibraryReviewProjection.page(report:report,category:.candidates,filter:.issues,query:"",page:1)
        XCTAssertEqual(page.total,101); XCTAssertEqual(page.entries.count,50)
        XCTAssertEqual(page.entries.first?.title,"사진-050.jpg")
        let last=LibraryReviewProjection.page(report:report,category:.candidates,filter:.issues,query:"100",page:99)
        XCTAssertEqual(last.total,1); XCTAssertEqual(last.page,0); XCTAssertEqual(last.entries.map(\.id),["issue:100"])
    }
}
