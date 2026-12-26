import XCTest
@testable import PhotoMasterApp

@MainActor final class OrganizationActionOptimizationTests:XCTestCase {
    func testFirstKeeperChangeAfterScanUsesPreparedPlan() async throws {
        let base=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:base) }
        let folders=["origin","target","second"].map { base.appendingPathComponent($0) }
        for folder in folders {
            try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
            if folder != folders[0] { try Data([1,2,3]).write(to:folder.appendingPathComponent("a.png")) }
        }
        let recorder=OrganizationPerformanceRecorder(enabled:true)
        try await OrganizationPerformance.$recorder.withValue(recorder) {
            let c=OrganizationSessionController(engineFactory:{ throw CancellationError() },
                support:{base.appendingPathComponent("support")},helper:nil)
            await c.scan(roots:folders)
            let group=try XCTUnwrap(c.plan?.duplicateGroups.first)
            let next=try XCTUnwrap(group.files.first { $0.id != group.keeper.id })
            XCTAssertNotNil(c.searchIndex)
            XCTAssertFalse(c.actionsPending)
            XCTAssertEqual(c.actionsSnapshot?.duplicates,[])
            c.updateExactKeeper(group.id,keeper:next.id)
            XCTAssertFalse(c.actionsPending)
            XCTAssertEqual(c.review.confirmedKeepers?[group.id],next.id)
            XCTAssertEqual(c.actionsSnapshot?.duplicates,[])
            XCTAssertNil(c.review.comparisonApprovals?[group.id])
            XCTAssertEqual(recorder.snapshot()["ui.actions.publish"]?.count,2)
        }
    }
    private func fixture() throws -> (URL,PhotoOrganizationPlan) {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let o=root.appendingPathComponent("O"),t=root.appendingPathComponent("T")
        for folder in [o,t] { try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true) }
        try Data([1]).write(to:o.appendingPathComponent("a.jpg")); try Data([2]).write(to:t.appendingPathComponent("b.jpg"))
        var plan=try PhotoFolderOrganizer.scan(roots:[o,t]); plan.candidates=[.init(keeper:plan.files[0],duplicate:plan.files[1],reason:"test")]
        return (root,plan)
    }
    func testNoOpReviewAssignmentDoesNotInvalidateCurrentPlan() throws {
        let (base,plan)=try fixture(); defer { try? FileManager.default.removeItem(at:base) }
        let c=OrganizationSessionController(engineFactory:{ throw CancellationError() },support:{base},helper:nil)
        c.plan=plan; let revision=c.revision
        c.review=c.review
        XCTAssertEqual(c.revision,revision)
        let pair=plan.candidates[0]
        c.updateCandidate(pair.id,keeper:pair.keeper.id,treatAsCopy:false,previewsReady:false)
        XCTAssertEqual(c.revision,revision)
    }
    func testRapidChoicesComputeOnlyFinalSelectionAndNeverPublishOlderPlan() async throws {
        let (base,plan)=try fixture(); defer { try? FileManager.default.removeItem(at:base) }
        let c=OrganizationSessionController(engineFactory:{ throw CancellationError() },support:{base},helper:nil)
        c.plan=plan
        let pair=plan.candidates[0],recorder=OrganizationPerformanceRecorder(enabled:true)
        await OrganizationPerformance.$recorder.withValue(recorder) {
            for i in 0..<100 { c.updateCandidate(pair.id,keeper:i.isMultiple(of:2) ? pair.keeper.id : pair.duplicate.id,treatAsCopy:true,previewsReady:true) }
            XCTAssertTrue(c.actionsPending)
            for _ in 0..<400 { if !c.actionsPending { break }; try? await Task.sleep(for:.milliseconds(5)) }
        }
        XCTAssertFalse(c.actionsPending)
        XCTAssertEqual(c.review.candidateKeepers[pair.id],pair.duplicate.id)
        XCTAssertEqual(c.actionsSnapshot?.duplicates.map(\.id),[pair.keeper.id])
        XCTAssertEqual(recorder.snapshot()["actions.compute"]?.count,1)
    }
}
