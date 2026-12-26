import Foundation
import XCTest
@testable import PhotoMasterApp

final class OrganizationReviewProjectionTests: XCTestCase {
    func testSearchFindsDuplicateBeyondFirstPage() throws {
        let base=FileManager.default.temporaryDirectory.appendingPathComponent("064-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:base) }
        let o=base.appendingPathComponent("O"),t=base.appendingPathComponent("T")
        for root in [o,t] { try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true) }
        for i in 0..<65 { for root in [o,t] { try Data([UInt8(i)]).write(to:root.appendingPathComponent(String(format:"사진-%03d.jpg",i))) } }
        let plan=try PhotoFolderOrganizer.scan(roots:[o,t])
        let actions=try plan.actions(keepers:[:],selectedGroups:[],selectedCandidates:[])
        // A numeric query can match the temporary root as well as a file.
        let rootMatch=OrganizationReviewProjection.page(plan:plan,review:.init(),actions:actions,category:.duplicates,query:"064",page:0)
        XCTAssertEqual(rootMatch.total,65)
        let query="사진-064"
        let projection=OrganizationReviewProjection.page(plan:plan,review:.init(),actions:actions,category:.duplicates,query:query,page:0)
        XCTAssertEqual(projection.total,1)
        XCTAssertEqual(projection.entries.map(\.title),["\(OrganizationInputLanguage.current[.reference]) / 사진-064.jpg"])
        let first=OrganizationReviewProjection.page(plan:plan,review:.init(),actions:actions,category:.duplicates,query:"",page:0)
        XCTAssertEqual(first.entries.count,50); XCTAssertEqual(first.total,65)
        let second=OrganizationReviewProjection.page(plan:plan,review:.init(),actions:actions,category:.duplicates,query:"",page:1)
        XCTAssertEqual(second.entries.count,15)
        let index=try OrganizationSearchIndex(plan:plan)
        let indexed=OrganizationReviewProjection.page(plan:plan,review:.init(),actions:actions,category:.duplicates,query:query,page:0,index:index)
        XCTAssertEqual(indexed.total,1)
        XCTAssertEqual(indexed.entries.map(\.id),projection.entries.map(\.id))
        XCTAssertTrue(Set(first.entries.map(\.id)).isDisjoint(with:Set(second.entries.map(\.id))))
    }
}
