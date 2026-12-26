import XCTest
@testable import PhotoMasterApp

final class OrganizationIndexedActionsTests:XCTestCase {
    private func fixture() -> PhotoOrganizationPlan {
        let stamp=OrganizationFile.timespecValue(timespec(tv_sec:1,tv_nsec:0))
        var groups:[OrganizationGroup]=[]
        for group in 0..<16 {
            var members:[OrganizationFile]=[]
            for i in 0..<4 {
                let file=OrganizationFile(root:(group+i)%2,path:"写真-\(group)-\(i).jpg",digest:String(format:"%064x",group),
                    size:Int64(10+group),device:1,inode:UInt64(group*4+i+1),modified:stamp,changed:stamp,
                    date:Date(timeIntervalSince1970:Double(100-i)))
                members.append(file)
            }
            groups.append(.init(files:members.sorted(by:PhotoOrganizationPlan.preferred)))
        }
        let pairs=(0..<15).map { i in OrganizationCandidate(keeper:groups[i].keeper,duplicate:groups[i+1].keeper,reason:"manual fixture") }
        return .init(roots:[URL(fileURLWithPath:"/fixture/O"),URL(fileURLWithPath:"/fixture/T")],
                     rootIDs:[.init(device:1,inode:1),.init(device:1,inode:2)],files:groups.flatMap(\.files),groups:groups,candidates:pairs)
    }
    private func same(_ first:OrganizationActions,_ second:OrganizationActions,file:StaticString=#filePath,line:UInt=#line) {
        XCTAssertEqual(first.survivors,second.survivors,file:file,line:line)
        XCTAssertEqual(first.duplicates,second.duplicates,file:file,line:line)
        XCTAssertEqual(first.witnesses,second.witnesses,file:file,line:line)
        XCTAssertEqual(first.duplicateBytes,second.duplicateBytes,file:file,line:line)
        XCTAssertEqual(first.duplicateIDs,second.duplicateIDs,file:file,line:line)
    }
    func testKeeperUpdatesMatchReferenceAcrossRootsSelectionAndSuccessiveChanges() throws {
        let base=fixture()
        // Include O-only, T-only and singleton groups as well as mixed roots.
        let extra=(0..<3).map { rootCase in
            OrganizationGroup(files:(0..<(rootCase == 2 ? 1:4)).map { i in
                let first=base.files[0]
                return OrganizationFile(root:rootCase == 0 ? 0:1,path:"새 사진-\(rootCase)-\(i).jpg",
                    digest:String(format:"%064x",100+rootCase),size:20,device:1,inode:UInt64(1000+rootCase*4+i),
                    modified:first.modified,changed:first.changed,date:first.date)
            })
        }
        let plan=PhotoOrganizationPlan(roots:base.roots,rootIDs:base.rootIDs,files:base.files+extra.flatMap(\.files),
            groups:base.groups+extra,candidates:base.candidates)
        let index=try OrganizationResultIndex(plan:plan)
        for run in 0..<16 {
            var review=OrganizationReviewState()
            review.keepers=Dictionary(uniqueKeysWithValues:plan.groups.enumerated().map { i,g in (g.id,g.files[(i+run)%g.files.count].id) })
            review.selectedGroups=Set(plan.groups.enumerated().filter { ($0.offset+run)%2 == 0 }.map { $0.element.id })
            var previous=try plan.actions(keepers:review.keepers,selectedGroups:review.selectedGroups,selectedCandidates:[],index:index)
            for group in plan.groups where group.files.count > 1 {
                for keeper in group.files {
                    let old=review.keepers[group.id]!
                    if keeper.id == old { continue }
                    review.keepers[group.id]=keeper.id
                    let updated=try XCTUnwrap(plan.updatingExactKeeper(group.id,from:old,review:review,previous:previous,index:index))
                    same(updated,try plan.actions(keepers:review.keepers,selectedGroups:review.selectedGroups,selectedCandidates:[]))
                    previous=updated
                }
            }
        }
    }
    func testUnexpandedKeeperSwapsRetainEarlierSnapshotsAndUndoAcrossGroups() throws {
        let plan=fixture(), index=try OrganizationResultIndex(plan:plan)
        var review=OrganizationReviewState()
        review.selectedGroups=Set(plan.groups.map(\.id))
        let initial=try plan.actions(keepers:[:],selectedGroups:review.selectedGroups,selectedCandidates:[],index:index)
        var current=initial
        var snapshots:[(OrganizationActions,OrganizationReviewState)]=[]
        for member in [2,3,0] {
            for group in plan.groups {
                let previous=review.keepers[group.id] ?? group.keeper.id
                review.keepers[group.id]=group.files[member].id
                current=try XCTUnwrap(plan.updatingExactKeeper(group.id,from:previous,review:review,
                                                               previous:current,index:index))
                XCTAssertEqual(current.duplicateCount,initial.duplicateCount)
                XCTAssertEqual(current.duplicateBytes,initial.duplicateBytes)
            }
            snapshots.append((current,review))
        }
        same(current,initial)
        for (snapshot,selection) in snapshots.reversed() {
            same(snapshot,try plan.actions(keepers:selection.keepers,selectedGroups:selection.selectedGroups,selectedCandidates:[]))
        }
    }
    func testKeeperUpdateDeclinesVisualApprovalAndInconsistentCache() throws {
        let plan=fixture(),index=try OrganizationResultIndex(plan:plan),group=plan.groups[0]
        var review=OrganizationReviewState()
        review.selectedGroups=Set(plan.groups.map(\.id));review.keepers[group.id]=group.files[1].id
        let previous=try plan.actions(keepers:[:],selectedGroups:review.selectedGroups,selectedCandidates:[],index:index)
        review.selectedCandidates.insert(plan.candidates[0].id)
        XCTAssertNil(try plan.updatingExactKeeper(group.id,from:group.keeper.id,review:review,previous:previous,index:index))
        review.selectedCandidates=[]
        XCTAssertNil(try plan.updatingExactKeeper(group.id,from:group.files[2].id,review:review,previous:previous,index:index))
        XCTAssertNil(try plan.updatingExactKeeper(group.id,from:plan.groups[1].keeper.id,review:review,previous:previous,index:index))
        let unselected=try plan.actions(keepers:[:],selectedGroups:[],selectedCandidates:[],index:index)
        XCTAssertNil(try plan.updatingExactKeeper(group.id,from:group.keeper.id,review:review,previous:unselected,index:index))
        review.selectedGroups=[]
        XCTAssertNil(try plan.updatingExactKeeper(group.id,from:group.keeper.id,review:review,previous:previous,index:index))
    }
    func testKeeperUpdateDeclinesLargeOrIncompleteGraphAndHonorsCancellation() async throws {
        let base=fixture(),stamp=base.files[0]
        let members=(0..<17).map { i in OrganizationFile(root:i%2,path:"member-\(i)",digest:stamp.digest,size:8,
            device:1,inode:UInt64(2000+i),modified:stamp.modified,changed:stamp.changed,date:stamp.date) }
        let group=OrganizationGroup(files:members.sorted(by:PhotoOrganizationPlan.preferred))
        let large=PhotoOrganizationPlan(roots:base.roots,rootIDs:base.rootIDs,files:members,groups:[group],candidates:[])
        var review=OrganizationReviewState();review.selectedGroups=[group.id];review.keepers[group.id]=group.files[1].id
        let previous=try large.actions(keepers:[:],selectedGroups:review.selectedGroups,selectedCandidates:[])
        XCTAssertNil(try large.updatingExactKeeper(group.id,from:group.keeper.id,review:review,previous:previous,index:OrganizationResultIndex(plan:large)))
        let incomplete=PhotoOrganizationPlan(roots:base.roots,rootIDs:base.rootIDs,files:base.files,groups:[base.groups[0]],candidates:[])
        XCTAssertNil(try incomplete.updatingExactKeeper(group.id,from:group.keeper.id,review:review,previous:previous,index:OrganizationResultIndex(plan:incomplete)))
        let index=try OrganizationResultIndex(plan:base),selection=review
        let cancelled=await Task.detached { () -> Bool in
            withUnsafeCurrentTask { $0?.cancel() }
            do { _ = try base.updatingExactKeeper(group.id,from:group.keeper.id,review:selection,previous:previous,index:index);return false }
            catch is CancellationError { return true }
            catch { return false }
        }.value
        XCTAssertTrue(cancelled)
    }
    @MainActor func testControllerKeeperChangesUseCurrentCacheAndDiscardPendingEdits() async throws {
        let plan=fixture(),recorder=OrganizationPerformanceRecorder(enabled:true)
        try await OrganizationPerformance.$recorder.withValue(recorder) {
            let controller=OrganizationSessionController(engineFactory:{throw CancellationError()},
                support:{FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)},helper:nil)
            @MainActor func settle() async throws {
                for _ in 0..<1000 { if !controller.actionsPending { return };try await Task.sleep(for:.milliseconds(2)) }
                XCTFail("Action calculation did not settle")
            }
            controller.plan=plan;controller.review.selectedGroups=Set(plan.groups.map(\.id))
            try await settle()
            let group=plan.groups[0],keeper=group.files.first { $0.root == 1 }!
            controller.updateExactKeeper(group.id,keeper:keeper.id)
            try await settle()
            same(try XCTUnwrap(controller.actionsSnapshot),try plan.actions(keepers:[group.id:keeper.id],selectedGroups:controller.review.selectedGroups,selectedCandidates:[]))
            XCTAssertEqual(recorder.snapshot()["actions.keeper.incremental"]?.count,1)
            let revision=controller.revision
            controller.updateExactKeeper(group.id,keeper:keeper.id)
            controller.updateExactKeeper(group.id,keeper:plan.groups[1].keeper.id)
            XCTAssertEqual(controller.revision,revision)
            let alternate=try XCTUnwrap(group.files.first { $0 != keeper && $0 != group.keeper })
            controller.updateExactKeeper(group.id,keeper:alternate.id)
            XCTAssertFalse(controller.actionsPending)
            XCTAssertEqual(controller.actionsSnapshot?.witnesses[keeper.id],alternate)
            controller.updateExactGroup(group.id,selected:false)
            XCTAssertTrue(controller.actionsPending)
            controller.updateExactKeeper(group.id,keeper:group.keeper.id)
            controller.updateExactGroup(group.id,selected:true)
            try await settle()
            same(try XCTUnwrap(controller.actionsSnapshot),try plan.actions(keepers:[group.id:group.keeper.id],selectedGroups:controller.review.selectedGroups,selectedCandidates:[]))
            // Both settled edits publish inline. The pending edit must not
            // reuse an earlier generation after group selection changed.
            XCTAssertEqual(recorder.snapshot()["actions.keeper.incremental"]?.count,2)
        }
    }
    func testIndexedGraphMatchesReferenceAcrossKeepersSelectionsAndConflictingVisualChains() throws {
        let plan=fixture(),index=try OrganizationResultIndex(plan:plan)
        XCTAssertNotNil(index.actionIndex)
        var successes=0,conflicts=0
        for run in 0..<64 {
            let keepers=Dictionary(uniqueKeysWithValues:plan.groups.enumerated().map { i,group in
                (group.id,group.files[(run+i)%group.files.count].id)
            })
            let groups=Set(plan.groups.enumerated().filter { ($0.offset+run)%3 != 0 }.map { $0.element.id })
            let selected=Set(plan.candidates.enumerated().filter { run%7 == 0 || ($0.offset+run)%5 == 0 }.map { $0.element.id })
            let reversed=Dictionary(uniqueKeysWithValues:plan.candidates.enumerated().filter { ($0.offset+run)%2 == 0 }.map { ($0.element.id,$0.element.duplicate.id) })
            let reference=Result { try plan.actions(keepers:keepers,selectedGroups:groups,selectedCandidates:selected,candidateKeepers:reversed) }
            let indexed=Result { try plan.actions(keepers:keepers,selectedGroups:groups,selectedCandidates:selected,candidateKeepers:reversed,index:index) }
            switch (reference,indexed) {
            case let (.success(first),.success(second)):same(first,second);successes+=1
            case (.failure,.failure):conflicts+=1
            default:XCTFail("Reference and indexed graph disagree for selection \(run)")
            }
        }
        XCTAssertGreaterThan(successes,0);XCTAssertGreaterThan(conflicts,0)
    }
    func testIncompleteGraphUsesReferenceFallback() throws {
        let base=fixture()
        let incomplete=PhotoOrganizationPlan(roots:base.roots,rootIDs:base.rootIDs,files:base.files,
                                            groups:Array(base.groups.dropLast()),candidates:[])
        let index=try OrganizationResultIndex(plan:incomplete)
        XCTAssertNil(index.actionIndex)
        same(try incomplete.actions(keepers:[:],selectedGroups:[],selectedCandidates:[]),
             try incomplete.actions(keepers:[:],selectedGroups:[],selectedCandidates:[],index:index))
    }
    func testSingleGroupUpdatesMatchFullReferenceAcrossKeepersAndSuccessiveEdits() throws {
        let base=fixture(),first=base.files[0]
        let incoming=OrganizationFile(root:1,path:"incoming.bin",digest:String(format:"%064x",999),size:1,
            device:1,inode:10_000,modified:first.modified,changed:first.changed,date:first.date)
        let plan=PhotoOrganizationPlan(roots:base.roots,rootIDs:base.rootIDs,files:base.files+[incoming],
            groups:base.groups+[.init(files:[incoming])],candidates:base.candidates)
        let index=try OrganizationResultIndex(plan:plan)
        for run in 0..<16 {
            var review=OrganizationReviewState()
            review.keepers=Dictionary(uniqueKeysWithValues:base.groups.enumerated().map { i,g in
                (g.id,g.files.filter { $0.root == 0 }[(i+run)%2].id)
            })
            review.selectedGroups=Set(base.groups.enumerated().filter { ($0.offset+run)%2 == 0 }.map { $0.element.id })
            var previous=try plan.actions(keepers:review.keepers,selectedGroups:review.selectedGroups,selectedCandidates:[],index:index)
            XCTAssertTrue(previous.survivors.contains(incoming))
            for group in base.groups {
                let selected = !review.selectedGroups.contains(group.id)
                if selected { review.selectedGroups.insert(group.id) } else { review.selectedGroups.remove(group.id) }
                let updated=try XCTUnwrap(plan.updatingExactGroup(group.id,selected:selected,review:review,previous:previous,index:index))
                same(updated,try plan.actions(keepers:review.keepers,selectedGroups:review.selectedGroups,selectedCandidates:[]))
                previous=updated
            }
        }
    }
    func testSingleGroupUpdateDeclinesVisualApprovalsAndTargetKeepers() throws {
        let plan=fixture(),index=try OrganizationResultIndex(plan:plan),group=plan.groups[0]
        var review=OrganizationReviewState()
        let previous=try plan.actions(keepers:[:],selectedGroups:[],selectedCandidates:[],index:index)
        review.selectedGroups.insert(group.id);review.selectedCandidates.insert(plan.candidates[0].id)
        XCTAssertNil(try plan.updatingExactGroup(group.id,selected:true,review:review,previous:previous,index:index))
        review.selectedCandidates=[];review.keepers[group.id]=group.files.first { $0.root == 1 }!.id
        let updated=try XCTUnwrap(plan.updatingExactGroup(group.id,selected:true,review:review,previous:previous,index:index))
        same(updated,try plan.actions(keepers:review.keepers,selectedGroups:review.selectedGroups,selectedCandidates:[]))
    }
    @MainActor func testControllerUsesCurrentCacheAndCoalescesRapidGroupEdits() async throws {
        let plan=fixture(),recorder=OrganizationPerformanceRecorder(enabled:true)
        try await OrganizationPerformance.$recorder.withValue(recorder) {
            let controller=OrganizationSessionController(engineFactory:{throw CancellationError()},
                support:{FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)},helper:nil)
            controller.plan=plan;controller.review.selectedGroups=Set(plan.groups.map(\.id))
            @MainActor func settle() async {
                for _ in 0..<1000 { if !controller.actionsPending { return };try? await Task.sleep(for:.milliseconds(2)) }
            }
            await settle();XCTAssertFalse(controller.actionsPending)
            let group=plan.groups[0]
            controller.updateExactGroup(group.id,selected:false)
            await settle();XCTAssertFalse(controller.actionsPending)
            same(try XCTUnwrap(controller.actionsSnapshot),try plan.actions(keepers:[:],
                selectedGroups:controller.review.selectedGroups,selectedCandidates:[]))
            XCTAssertEqual(recorder.snapshot()["actions.incremental"]?.count,1)
            controller.updateExactGroup(group.id,selected:true)
            controller.updateExactGroup(group.id,selected:false)
            controller.updateExactGroup(group.id,selected:true)
            await settle();XCTAssertFalse(controller.actionsPending)
            same(try XCTUnwrap(controller.actionsSnapshot),try plan.actions(keepers:[:],
                selectedGroups:Set(plan.groups.map(\.id)),selectedCandidates:[]))
        }
    }
}
