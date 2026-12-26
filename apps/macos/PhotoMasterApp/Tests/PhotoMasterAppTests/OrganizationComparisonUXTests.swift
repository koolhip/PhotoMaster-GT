import XCTest
import PhotoMasterLocalization
@testable import PhotoMasterApp

@MainActor final class OrganizationComparisonUXTests: XCTestCase {
    private func fixture() throws -> (URL, PhotoOrganizationPlan) {
        let base=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let roots=[base.appendingPathComponent("O"),base.appendingPathComponent("T")]
        for root in roots { try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true) }
        for (index,root) in roots.enumerated() {
            for n in 0..<2 { try Data([UInt8(index*2+n)]).write(to:root.appendingPathComponent("사진-\(n).jpg")) }
        }
        var plan=try PhotoFolderOrganizer.scan(roots:roots)
        plan.candidates=[OrganizationCandidate(keeper:plan.files[0],duplicate:plan.files[2],reason:"test")]
        plan.issues=[.init(root:1,path:"하위/읽지못함.jpg",kind:.readFailed,detail:"읽기 실패")]
        return (base,plan)
    }
    func testNewApprovalRequiresTwoPreviewsAndKeeperUpdateIsAtomic() throws {
        let (base,plan)=try fixture(); defer { try? FileManager.default.removeItem(at:base) }
        let c=OrganizationSessionController(engineFactory:{ throw OrganizationError.message("unused") },support:{base.appendingPathComponent("support")},helper:nil)
        c.plan=plan; let pair=plan.candidates[0],revision=c.revision
        c.updateCandidate(pair.id,keeper:pair.duplicate.id,treatAsCopy:true,previewsReady:false)
        XCTAssertEqual(c.revision,revision); XCTAssertTrue(c.review.selectedCandidates.isEmpty)
        c.updateCandidate(pair.id,keeper:pair.duplicate.id,treatAsCopy:true,previewsReady:true)
        XCTAssertEqual(c.revision,revision+1)
        XCTAssertEqual(c.review.candidateKeepers[pair.id],pair.duplicate.id)
        XCTAssertEqual(c.actions?.duplicates.map(\.id),[pair.keeper.id])
        c.updateCandidate(pair.id,keeper:pair.duplicate.id,treatAsCopy:false,previewsReady:false)
        XCTAssertTrue(c.review.selectedCandidates.isEmpty)
        XCTAssertEqual(c.actions?.survivors.count,4)
        c.updateCandidate(pair.id,keeper:"missing",treatAsCopy:true,previewsReady:true)
        XCTAssertTrue(c.review.selectedCandidates.isEmpty)
    }
    func testKeepingBothRetainsOriginalFilesForAllRootPairings() throws {
        let (base,initial)=try fixture(); defer { try? FileManager.default.removeItem(at:base) }
        for ids in [(0,1),(2,3),(0,2)] {
            var plan=initial
            let pair=OrganizationCandidate(keeper:plan.files[ids.0],duplicate:plan.files[ids.1],reason:"test")
            plan.candidates=[pair]
            let c=OrganizationSessionController(engineFactory:{ throw OrganizationError.message("unused") },support:{base.appendingPathComponent("support")},helper:nil)
            c.plan=plan
            XCTAssertEqual(c.actions?.survivors.count,4)
            for keeper in [pair.keeper,pair.duplicate] {
                c.updateCandidate(pair.id,keeper:keeper.id,treatAsCopy:true,previewsReady:true)
                XCTAssertEqual(c.actions?.duplicates.count,1)
                XCTAssertFalse(c.actions?.duplicates.contains { $0.id == keeper.id } ?? true)
                c.updateCandidate(pair.id,keeper:keeper.id,treatAsCopy:false,previewsReady:false)
                XCTAssertEqual(c.actions?.survivors.count,4)
            }
        }
    }
    func testComparisonShowsActualExactKeeperNotTheAnalysisRepresentative() throws {
        let (base,initial)=try fixture(); defer { try? FileManager.default.removeItem(at:base) }
        let original=initial.files[0]
        try FileManager.default.copyItem(at:initial.roots[0].appendingPathComponent(original.path),to:initial.roots[0].appendingPathComponent("다른-원본.jpg"))
        let plan=try PhotoFolderOrganizer.scan(roots:initial.roots)
        let group=try XCTUnwrap(plan.groups.first { $0.files.count == 2 })
        let replacement=try XCTUnwrap(group.files.first { $0.id != original.id })
        var review=OrganizationReviewState(); review.keepers[group.id]=replacement.id; review.selectedGroups=[group.id]
        let actual=plan.comparisonFile(original,review:review)
        let actions=try plan.actions(keepers:review.keepers,selectedGroups:review.selectedGroups,selectedCandidates:[])
        XCTAssertEqual(actual.id,replacement.id)
        XCTAssertTrue(actions.duplicates.contains { $0.id == original.id })
        XCTAssertFalse(actions.duplicates.contains { $0.id == actual.id })
    }

    func testIssuesAndComparisonsFilterAndSearchEntireIssuePath() throws {
        let (base,plan)=try fixture(); defer { try? FileManager.default.removeItem(at:base) }
        let actions=try plan.actions(keepers:[:],selectedGroups:[],selectedCandidates:[])
        let photos=OrganizationReviewProjection.page(plan:plan,review:.init(),actions:actions,category:.candidates,query:"",page:0,filter:.photos)
        XCTAssertEqual(photos.total,1); XCTAssertEqual(photos.entries.first?.id,plan.candidates[0].id)
        let issues=OrganizationReviewProjection.page(plan:plan,review:.init(),actions:actions,category:.candidates,query:plan.roots[1].path+"/하위",page:0,filter:.issues)
        XCTAssertEqual(issues.total,1); XCTAssertTrue(issues.entries[0].detail.contains(AppL10n.message("p2f853e7d9cdf")))
    }
}
