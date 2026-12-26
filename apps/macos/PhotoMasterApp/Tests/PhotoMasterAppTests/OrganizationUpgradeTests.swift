import Foundation
import PhotoMasterLocalization
import XCTest
import SQLite3
@testable import PhotoMasterApp

@MainActor
final class OrganizationUpgradeTests: XCTestCase {
    func testPauseWhileSelectionIsPendingPreventsCleanup() async throws {
        let base=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:base) }
        let o=base.appendingPathComponent("O"),t=base.appendingPathComponent("T"),support=base.appendingPathComponent("support")
        for root in [o,t] {
            try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
            try Data([1,2,3]).write(to:root.appendingPathComponent("same.jpg"))
        }
        let controller=OrganizationSessionController(engineFactory:{ throw OrganizationError.message("unused") },support:{support},helper:nil)
        let archive = base.appendingPathComponent("archive")
        try FileManager.default.createDirectory(at:archive, withIntermediateDirectories:false)
        try controller.setArchive(archive)
        await controller.scan(roots:[o,t])
        let group=try XCTUnwrap(controller.plan?.duplicateGroups.first)
        // Toggle a writable group to keep its recalculation pending during cancellation.
        controller.updateExactGroup(group.id,selected:false)
        controller.updateExactGroup(group.id,selected:true)
        XCTAssertTrue(controller.actionsPending)
        var entered=false
        let operation=Task { entered=true; await controller.perform(.folder) }
        while !entered { await Task.yield() }
        XCTAssertTrue(controller.busy,"Execution owns cancellation even while waiting for its selection calculation")
        controller.pause()
        await operation.value
        XCTAssertNil(controller.receipt)
        for root in [o,t] { XCTAssertEqual(try Data(contentsOf:root.appendingPathComponent("same.jpg")),Data([1,2,3])) }
    }
    func testCurrentCleanupAndUndoMessagesNeverPromiseImport() async throws {
        let base=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:base) }
        let o=base.appendingPathComponent("O"),t=base.appendingPathComponent("T"),support=base.appendingPathComponent("support")
        for root in [o,t] {
            try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
            try Data([1,2,3]).write(to:root.appendingPathComponent("same.jpg"))
        }
        let controller=OrganizationSessionController(engineFactory:{ throw OrganizationError.message("unused") },support:{support},helper:nil)
        let archive = base.appendingPathComponent("archive")
        try FileManager.default.createDirectory(at:archive, withIntermediateDirectories:false)
        try controller.setArchive(archive)
        await controller.scan(roots:[o,t])
        var messages:[String]=[]
        let observation=controller.$message.sink { messages.append($0) }; defer { observation.cancel() }
        await controller.perform(.folder)
        XCTAssertEqual(controller.receipt?.moved,1)
        XCTAssertTrue(messages.contains(AppL10n.message("pa7cf1b702637")))
        XCTAssertFalse(messages.contains(AppL10n.message("p4bf181063a33")))
        await controller.restore()
        XCTAssertEqual(controller.receipt?.entries.first?.state,.restored)
        XCTAssertEqual(controller.message,AppL10n.text("duplicates.undoCompleted", source: "사본 \(1)개를 원래 위치로 돌렸습니다. 오류·충돌 \(0)개."))
    }
    func testPauseWhileReviewSaveIsBlockedPreventsCleanupAttachment() async throws {
        let base=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:base) }
        let o=base.appendingPathComponent("O"),t=base.appendingPathComponent("T"),support=base.appendingPathComponent("support")
        for root in [o,t] {
            try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
            try Data([1,2,3]).write(to:root.appendingPathComponent("same.jpg"))
        }
        let controller=OrganizationSessionController(engineFactory:{ throw OrganizationError.message("unused") },support:{support},helper:nil)
        let archive = base.appendingPathComponent("archive")
        try FileManager.default.createDirectory(at:archive, withIntermediateDirectories:false)
        try controller.setArchive(archive)
        await controller.scan(roots:[o,t])
        let group=try XCTUnwrap(controller.plan?.duplicateGroups.first)
        var db:OpaquePointer?
        XCTAssertEqual(sqlite3_open(support.appendingPathComponent("Organization-v2/organization.sqlite").path,&db),SQLITE_OK)
        defer { sqlite3_exec(db,"ROLLBACK",nil,nil,nil); sqlite3_close(db) }
        sqlite3_busy_timeout(db,2000)
        XCTAssertEqual(sqlite3_exec(db,"BEGIN IMMEDIATE",nil,nil,nil),SQLITE_OK)
        controller.updateExactGroup(group.id,selected:false)
        controller.updateExactGroup(group.id,selected:true)
        let operation=Task { await controller.perform(.folder) }
        let deadline=ContinuousClock.now.advanced(by:.seconds(2))
        while !controller.busy,ContinuousClock.now < deadline { try await Task.sleep(for:.milliseconds(1)) }
        XCTAssertTrue(controller.busy)
        controller.pause()
        XCTAssertTrue(controller.pausing)
        XCTAssertEqual(sqlite3_exec(db,"ROLLBACK",nil,nil,nil),SQLITE_OK)
        await operation.value
        XCTAssertNil(controller.receipt)
        XCTAssertNotNil(controller.plan)
        for root in [o,t] { XCTAssertEqual(try Data(contentsOf:root.appendingPathComponent("same.jpg")),Data([1,2,3])) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath:o.path),["same.jpg"])
    }
    func testLegacyPlanDropsVisualApprovalAndAnalysisFlagOnResume() async throws {
        let base=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:base) }
        let o=base.appendingPathComponent("O"),t=base.appendingPathComponent("T"),support=base.appendingPathComponent("support")
        for root in [o,t] { try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true) }
        try Data([1]).write(to:o.appendingPathComponent("a.jpg")); try Data([2]).write(to:t.appendingPathComponent("b.jpg"))
        var plan=try PhotoFolderOrganizer.scan(roots:[o,t])
        let pair=OrganizationCandidate(keeper:plan.files[0],duplicate:plan.files[1],reason:"old approval")
        plan.candidates=[pair]
        var saved=try OrganizationSession(roots:[o,t]); saved.plan=plan; saved.state = .ready; saved.visualAnalyzed=true; saved.review.selectedCandidates=[pair.id]
        let directory=support.appendingPathComponent("Organization"),store=try OrganizationSessionStore(directory:directory)
        try store.save(saved)
        var db:OpaquePointer?
        XCTAssertEqual(sqlite3_open(directory.appendingPathComponent("organization.sqlite").path,&db),SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db,"UPDATE plans SET payload=json_set(payload,'$.schemaVersion',3)",nil,nil,nil),SQLITE_OK)
        let controller=OrganizationSessionController(engineFactory:{ throw OrganizationError.message("unused") },support:{support},helper:nil)
        await controller.scan(roots:[o,t],resume:true)
        XCTAssertTrue(controller.review.selectedCandidates.isEmpty)
        XCTAssertFalse(controller.visualAnalyzed)
        XCTAssertEqual(controller.savedSession?.visualAnalyzed,false)
        XCTAssertEqual(controller.actions?.duplicates.count,0)
        XCTAssertEqual(try Data(contentsOf:t.appendingPathComponent("b.jpg")),Data([2]))
    }
    func testPermissionRevokedAfterScanStillOffersSettingsWithoutMovingFiles() async throws {
        let base=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:base) }
        let o=base.appendingPathComponent("O"),t=base.appendingPathComponent("T"),support=base.appendingPathComponent("support")
        for root in [o,t] { try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true) }
        for root in [o,t] { try Data([1]).write(to:root.appendingPathComponent("a.jpg")) }
        let controller=OrganizationSessionController(engineFactory:{ throw OrganizationError.message("unused") },support:{support},helper:nil)
        let archive = base.appendingPathComponent("archive")
        try FileManager.default.createDirectory(at:archive, withIntermediateDirectories:false)
        try controller.setArchive(archive)
        await controller.scan(roots:[o,t])
        XCTAssertEqual(controller.plan?.duplicateCount,1)
        defer { try? FileManager.default.setAttributes([.posixPermissions:0o700],ofItemAtPath:o.path) }
        try FileManager.default.setAttributes([.posixPermissions:0],ofItemAtPath:o.path)
        await controller.perform(.folder)
        XCTAssertTrue(controller.folderAccessDenied)
        XCTAssertNil(controller.receipt)
        try FileManager.default.setAttributes([.posixPermissions:0o700],ofItemAtPath:o.path)
        XCTAssertEqual(try Data(contentsOf:o.appendingPathComponent("a.jpg")),Data([1]))
        XCTAssertEqual(try Data(contentsOf:t.appendingPathComponent("a.jpg")),Data([1]))
    }

    func testNestedFolderPermissionDenialOffersRecoveryAndClearsOnRetry() async throws {
        let base=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:base) }
        let o=base.appendingPathComponent("O"),photos=o.appendingPathComponent("Photos"),support=base.appendingPathComponent("support")
        try FileManager.default.createDirectory(at:photos,withIntermediateDirectories:true)
        try Data([1]).write(to:photos.appendingPathComponent("a.jpg"))
        defer { try? FileManager.default.setAttributes([.posixPermissions:0o700],ofItemAtPath:photos.path) }
        try FileManager.default.setAttributes([.posixPermissions:0],ofItemAtPath:photos.path)
        let controller=OrganizationSessionController(engineFactory:{ throw OrganizationError.message("unused") },support:{support},helper:nil)
        await controller.scan(roots:[o])
        XCTAssertNil(controller.plan)
        XCTAssertTrue(controller.folderAccessDenied)
        XCTAssertFalse(controller.message.contains("Message unavailable"))
        try FileManager.default.setAttributes([.posixPermissions:0o700],ofItemAtPath:photos.path)
        await controller.scan(roots:[o])
        XCTAssertEqual(controller.plan?.files.count,1)
        XCTAssertFalse(controller.folderAccessDenied)
    }

    func testPausedCurrentSessionIsNotReportedAsLegacy() async throws {
        let base=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:base) }
        let o=base.appendingPathComponent("O"),support=base.appendingPathComponent("support")
        try FileManager.default.createDirectory(at:o,withIntermediateDirectories:true)
        try Data([1]).write(to:o.appendingPathComponent("a.jpg"))
        let file=try OrganizationRoot(o).snapshot("a.jpg",root:0)
        var saved=try OrganizationSession(roots:[o]); saved.state = .paused
        let store=try OrganizationSessionStore(directory:support.appendingPathComponent("Organization"))
        try store.save(saved); try store.checkpoint([file],sessionID:saved.id)
        let controller=OrganizationSessionController(engineFactory:{ throw OrganizationError.message("unused") },support:{support},helper:nil)
        await controller.scan(roots:[o],resume:true)
        XCTAssertEqual(controller.plan?.reusedFileCount,1)
        XCTAssertEqual(controller.message,AppL10n.message("p49a19bf50bed"))
    }

    func testTrustedRemountKeepsEvidenceButDoesNotImportLegacyApproval() async throws {
        let base=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:base) }
        let o=base.appendingPathComponent("O"),t=base.appendingPathComponent("T"),support=base.appendingPathComponent("support")
        for root in [o,t] { try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true) }
        try Data([1]).write(to:o.appendingPathComponent("a.jpg")); try Data([2]).write(to:t.appendingPathComponent("b.jpg"))
        let current=try PhotoFolderOrganizer.scan(roots:[o,t])
        let oldFiles=current.files.map { $0.rebased(device:-101) }
        let pair=OrganizationCandidate(keeper:oldFiles[0],duplicate:oldFiles[1],reason:"previous approval")
        let groups=oldFiles.map { OrganizationGroup(files:[$0]) }
        let oldIDs=current.rootIDs.map { OrganizationRootID(device:-101,inode:$0.inode) }
        let plan=PhotoOrganizationPlan(roots:[o,t],rootIDs:oldIDs,files:oldFiles,groups:groups,candidates:[pair],listedPaths:current.listedPaths)
        var saved=try OrganizationSession(roots:[o,t]); saved.rootIDs=oldIDs; saved.plan=plan; saved.state = .ready; saved.visualAnalyzed=true; saved.review.selectedCandidates=[pair.id]
        let store=try OrganizationSessionStore(directory:support.appendingPathComponent("Organization")); try store.save(saved)
        let controller=OrganizationSessionController(engineFactory:{ throw OrganizationError.message("unused") },support:{support},helper:nil)
        await controller.scan(roots:[o,t],resume:true)
        XCTAssertEqual(controller.plan?.reusedFileCount,2)
        XCTAssertTrue(controller.review.selectedCandidates.isEmpty)
        XCTAssertEqual(controller.actions?.duplicates.count,0)
        XCTAssertEqual(controller.plan?.sourceReadBytes,2)
    }
    func testInterruptedRehashCannotAttachPriorApprovalToNewContents() async throws {
        let base=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:base) }
        let o=base.appendingPathComponent("O"),t=base.appendingPathComponent("T"),support=base.appendingPathComponent("support")
        for root in [o,t] { try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true) }
        try Data([1]).write(to:o.appendingPathComponent("a.jpg")); try Data([2]).write(to:t.appendingPathComponent("b.jpg"))
        var plan=try PhotoFolderOrganizer.scan(roots:[o,t])
        let pair=OrganizationCandidate(keeper:try XCTUnwrap(plan.files.first { $0.root == 0 }),duplicate:try XCTUnwrap(plan.files.first { $0.root == 1 }),reason:"previously reviewed")
        plan.candidates=[pair]
        var record=try OrganizationSession(roots:[o,t]); record.state = .ready; record.plan=plan; record.visualAnalyzed=true; record.review.selectedCandidates=[pair.id]
        let store=try OrganizationSessionStore(directory:support.appendingPathComponent("Organization"))
        try store.save(record)
        try Data([99]).write(to:t.appendingPathComponent("b.jpg"))
        let changed=try OrganizationRoot(t).snapshot("b.jpg",root:1)
        try store.checkpoint([changed],sessionID:record.id)
        record.plan=nil; record.state = .paused; try store.save(record)
        let restarted=OrganizationSessionController(engineFactory:{ throw OrganizationError.message("unused") },support:{support},helper:nil)
        await restarted.scan(roots:[o,t],resume:true)
        XCTAssertTrue(restarted.review.selectedCandidates.isEmpty)
        XCTAssertTrue(restarted.plan?.candidates.isEmpty == true)
        XCTAssertEqual(restarted.actions?.duplicates.count,0)
        XCTAssertTrue(restarted.actions?.survivors.contains { $0.path == "b.jpg" } == true)
    }
    func testCancelledActionCalculationStopsBeforeBuildingAnOutdatedPlan() async throws {
        let base=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:base) }
        try FileManager.default.createDirectory(at:base,withIntermediateDirectories:false)
        try Data([1]).write(to:base.appendingPathComponent("a.jpg"))
        let plan=try PhotoFolderOrganizer.scan(roots:[base]),gate=DispatchSemaphore(value:0)
        let work=Task.detached { waitForCalculationStart(gate); return try plan.actions(keepers:[:],selectedGroups:[],selectedCandidates:[]) }
        work.cancel(); gate.signal()
        do { _ = try await work.value; XCTFail("Cancelled calculation must not run to completion") }
        catch is CancellationError {} catch { throw error }
    }
    func testControllerRestoresOnlyUnchangedGroupChoicesAfterRestart() async throws {
        let base=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:base) }
        let o=base.appendingPathComponent("O"),t=base.appendingPathComponent("T"),support=base.appendingPathComponent("support")
        for root in [o,t] { try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true) }
        for root in [o,t] { try Data([1,2,3]).write(to:root.appendingPathComponent("a.jpg")); try Data([4,5,6]).write(to:root.appendingPathComponent("b.jpg")) }
        let first=OrganizationSessionController(engineFactory:{ throw OrganizationError.message("unused") },support:{support},helper:nil)
        await first.scan(roots:[o,t])
        let plan=try XCTUnwrap(first.plan)
        let a=try XCTUnwrap(plan.groups.first { $0.keeper.path == "a.jpg" }),b=try XCTUnwrap(plan.groups.first { $0.keeper.path == "b.jpg" })
        first.review.keepers[a.id]="1:a.jpg"
        first.review.selectedGroups.remove(a.id); first.review.selectedGroups.remove(b.id)
        // Resume waits for queued review writes before taking a store snapshot.
        await first.scan(roots:[o,t],resume:true)
        let restarted=OrganizationSessionController(engineFactory:{ throw OrganizationError.message("unused") },support:{support},helper:nil)
        try Data([7,8,9]).write(to:t.appendingPathComponent("b.jpg"))
        await restarted.scan(roots:[o,t],resume:true)
        XCTAssertEqual(restarted.plan?.reusedFileCount,3)
        XCTAssertNil(restarted.review.keepers[a.id], "Protected references always remain keepers")
        XCTAssertFalse(restarted.review.selectedGroups.contains(a.id))
        XCTAssertNil(restarted.review.keepers[b.id])
        XCTAssertEqual(restarted.actions?.duplicates.count,0)
    }
    func testDefaultScanDoesNotInvokeVisualEngineAndKeepsUncertainTargetImport() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let o = base.appendingPathComponent("O"), t = base.appendingPathComponent("T")
        try FileManager.default.createDirectory(at: o, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: t, withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: o.appendingPathComponent("원본.jpg"))
        try Data([1, 2, 3]).write(to: t.appendingPathComponent("사본.jpg"))
        try Data([4, 5, 6]).write(to: t.appendingPathComponent("미확정.raw"))
        let suite = "PhotoMaster.upgrade.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var choices = [o, t]
        var engineCalls = 0
        let model = PhotoMasterModel(directoryBookmarks: DirectoryBookmarkStore(defaults: defaults),
            engineFactory: { engineCalls += 1; throw OrganizationError.message("visual engine must not run") },
            supportDirectoryProvider: { base.appendingPathComponent("support") },
            directoryChooser: { choices.removeFirst() }, comparisonHelperURL: URL(fileURLWithPath: "/usr/bin/false"))
        model.chooseComparisonFolder(0); model.chooseComparisonFolder(1)
        await model.scanOrganization()
        XCTAssertEqual(engineCalls, 0)
        let plan = try XCTUnwrap(model.organizationPlan, model.organizationMessage)
        XCTAssertEqual(plan.duplicateCount, 1)
        XCTAssertTrue(plan.candidates.isEmpty)
        XCTAssertTrue(plan.unresolved.isEmpty)
        XCTAssertTrue(model.organizationActions?.survivors.contains { $0.path == "미확정.raw" } == true)
    }
}


private func waitForCalculationStart(_ gate:DispatchSemaphore) { gate.wait() }
