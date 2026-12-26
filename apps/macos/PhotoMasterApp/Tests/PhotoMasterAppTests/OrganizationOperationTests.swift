import Foundation
import XCTest
@testable import PhotoMasterApp

final class OrganizationOperationTests: XCTestCase {
    func testSamePathAcrossThreeComparisonFoldersRestoresEachCopy() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let roots = ["O","T","T2","T3"].map { base.appendingPathComponent($0) }
        let data = Data([1,2,3,4])
        for root in roots {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try data.write(to: root.appendingPathComponent("same.jpg"))
        }
        let plan = try PhotoFolderOrganizer.scan(roots: roots)
        let actions = try plan.actions(keepers: [:], selectedGroups: Set(plan.duplicateGroups.map(\.id)), selectedCandidates: [])
        let store = try OrganizationSessionStore(directory: base.appendingPathComponent("support"))
        let session = try OrganizationSession(roots: roots)
        try store.save(session)
        let recorder = OrganizationPerformanceRecorder(enabled: true)
        let receipt = try OrganizationPerformance.$recorder.withValue(recorder) {
            try PhotoFolderOrganizer.applyTracked(plan, actions: actions, session: session, disposition: .folder, store: store, archive: makeTrialArchive(base), progress: { done, total in
                if done == total {
                    recorder.record("moves.finished", bytes: recorder.snapshot()["read.verify"]?.bytes ?? 0)
                }
            })
        }
        let metrics = recorder.snapshot()
        let beforeFinal = try XCTUnwrap(metrics["moves.finished"]?.bytes)
        let afterFinal = try XCTUnwrap(metrics["read.verify"]?.bytes)
        XCTAssertEqual(afterFinal - beforeFinal, Int64(data.count), "One final check per distinct keeper")
        XCTAssertEqual(receipt.moved, 3)
        XCTAssertEqual(Set(receipt.entries.compactMap(\.destination)).count, 3)
        XCTAssertEqual(try Data(contentsOf: roots[0].appendingPathComponent("same.jpg")), data)
        let restored = try PhotoFolderOrganizer.restoreTracked(receipt, store: store)
        XCTAssertEqual(restored.entries.filter { $0.state == .restored }.count, 3)
        for root in roots { XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("same.jpg")), data) }
    }

    func testRepeatedMoveIsRejectedBeforeAnyFilesAreMoved() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let roots = ["O", "T"].map { base.appendingPathComponent($0) }
        for root in roots {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try Data([1,2,3]).write(to: root.appendingPathComponent("copy.bin"))
        }
        let plan = try PhotoFolderOrganizer.scan(roots: roots)
        let group = try XCTUnwrap(plan.duplicateGroups.first)
        let copy = try XCTUnwrap(group.files.last)
        let malformed = try OrganizationActions(survivors: [group.keeper], duplicates: [copy, copy],
                                                witnesses: [copy.id: group.keeper])
        let store = try OrganizationSessionStore(directory: base.appendingPathComponent("support"))
        let session = try OrganizationSession(roots: roots)
        try store.save(session)
        XCTAssertThrowsError(try PhotoFolderOrganizer.applyTracked(plan, actions: malformed, session: session,
                                                                   disposition: .folder, store: store, archive: makeTrialArchive(base)))
        for root in roots {
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["copy.bin"])
        }
    }

    func testIncrementalTargetKeeperPreservesBytesAndRestoresOriginalPath() throws {
        let base=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:base) }
        let reference=base.appendingPathComponent("O"),o=base.appendingPathComponent("A"),t=base.appendingPathComponent("B")
        for root in [reference,o,t] { try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true) }
        let bytes=Data((0..<4096).map { UInt8($0%251) })
        let original=o.appendingPathComponent("원본.bin"),target=t.appendingPathComponent("유지할 사진.bin")
        try bytes.write(to:original);try bytes.write(to:target)
        let plan=try PhotoFolderOrganizer.scan(roots:[reference,o,t]),index=try OrganizationResultIndex(plan:plan)
        let group=try XCTUnwrap(plan.duplicateGroups.first),keeper=try XCTUnwrap(group.files.first { $0.root == 2 })
        var review=OrganizationReviewState();review.selectedGroups=[group.id]
        let previous=try plan.actions(keepers:[:],selectedGroups:review.selectedGroups,selectedCandidates:[],index:index)
        review.keepers[group.id]=keeper.id
        let actions=try XCTUnwrap(plan.updatingExactKeeper(group.id,from:group.keeper.id,review:review,previous:previous,index:index))
        XCTAssertEqual(actions.duplicates.map(\.root),[1])
        XCTAssertEqual(actions.witnesses["1:원본.bin"],keeper)
        let session=try OrganizationSession(roots:[reference,o,t]),store=try OrganizationSessionStore(directory:base.appendingPathComponent("support"))
        try store.save(session)
        let receipt=try PhotoFolderOrganizer.applyTracked(plan,actions:actions,session:session,disposition:.folder,store:store,archive:makeTrialArchive(base))
        XCTAssertEqual(receipt.failed,0);XCTAssertEqual(receipt.imports,0);XCTAssertEqual(receipt.moved,1)
        XCTAssertEqual(try Data(contentsOf:target),bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath:o.appendingPathComponent(keeper.path).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath:original.path))
        let restored=try PhotoFolderOrganizer.restoreTracked(receipt,store:store)
        XCTAssertEqual(restored.failed,0);XCTAssertEqual(restored.entries.filter { $0.state == .restored }.count,1)
        XCTAssertEqual(try Data(contentsOf:original),bytes);XCTAssertEqual(try Data(contentsOf:target),bytes)
    }

    func testRestoreCanRetryAfterDestinationPermissionFailure() throws {
        let base=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let o=base.appendingPathComponent("O"),t=base.appendingPathComponent("T")
        defer { try? FileManager.default.setAttributes([.posixPermissions:0o700],ofItemAtPath:t.path); try? FileManager.default.removeItem(at:base) }
        for root in [o,t] { try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true) }
        for root in [o,t] { try Data([1,2,3]).write(to:root.appendingPathComponent("same.jpg")) }
        let plan=try PhotoFolderOrganizer.scan(roots:[o,t])
        let actions=try plan.actions(keepers:[:],selectedGroups:Set(plan.duplicateGroups.map(\.id)),selectedCandidates:[])
        let session=try OrganizationSession(roots:[o,t])
        let store=try OrganizationSessionStore(directory:base.appendingPathComponent("support"))
        try store.save(session)
        let receipt=try PhotoFolderOrganizer.applyTracked(plan,actions:actions,session:session,disposition:.folder,store:store,archive:makeTrialArchive(base))
        try FileManager.default.setAttributes([.posixPermissions:0o500],ofItemAtPath:t.path)
        let failed=try PhotoFolderOrganizer.restoreTracked(receipt,store:store)
        XCTAssertEqual(failed.failed,1)
        try FileManager.default.setAttributes([.posixPermissions:0o700],ofItemAtPath:t.path)
        let retried=try PhotoFolderOrganizer.restoreTracked(failed,store:store)
        XCTAssertEqual(retried.entries.filter { $0.state == .restored }.count,1)
        XCTAssertEqual(try Data(contentsOf:t.appendingPathComponent("same.jpg")),Data([1,2,3]))
    }
    func testMoveReceiptAndRestoreProtectConflictAndRetainImportedPhotos() throws {
        let base=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:base) }
        let o=base.appendingPathComponent("O"),t=base.appendingPathComponent("T")
        for root in [o,t] { try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true) }
        try Data([1,2,3]).write(to:o.appendingPathComponent("original.jpg"))
        try Data([1,2,3]).write(to:t.appendingPathComponent("copy.jpg"))
        try Data([7,8,9]).write(to:t.appendingPathComponent("new.jpg"))
        let plan=try PhotoFolderOrganizer.scan(roots:[o,t])
        let actions=try plan.actions(keepers:[:],selectedGroups:Set(plan.duplicateGroups.map(\.id)),selectedCandidates:[])
        let session=try OrganizationSession(roots:[o,t])
        let store=try OrganizationSessionStore(directory:base.appendingPathComponent("support"))
        try store.save(session)
        let receipt=try PhotoFolderOrganizer.applyTracked(plan,actions:actions,session:session,disposition:.folder,store:store,archive:makeTrialArchive(base))
        XCTAssertEqual(receipt.imports,0); XCTAssertEqual(receipt.moved,1)
        XCTAssertTrue(receipt.batch?.hasPrefix("중복 사진/") == true)
        XCTAssertFalse(FileManager.default.fileExists(atPath:t.appendingPathComponent("copy.jpg").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath:o.appendingPathComponent("new.jpg").path))
        XCTAssertEqual(try Data(contentsOf:t.appendingPathComponent("new.jpg")),Data([7,8,9]))
        try Data([99]).write(to:t.appendingPathComponent("copy.jpg"))
        let conflict=try PhotoFolderOrganizer.restoreTracked(receipt,store:store)
        XCTAssertEqual(conflict.failed,1)
        XCTAssertEqual(try Data(contentsOf:t.appendingPathComponent("copy.jpg")),Data([99]))
        try FileManager.default.removeItem(at:t.appendingPathComponent("copy.jpg"))
        let restored=try PhotoFolderOrganizer.restoreTracked(conflict,store:store)
        XCTAssertEqual(restored.entries.filter { $0.state == .restored }.count,1)
        XCTAssertEqual(try Data(contentsOf:t.appendingPathComponent("copy.jpg")),Data([1,2,3]))
        XCTAssertFalse(FileManager.default.fileExists(atPath:o.appendingPathComponent("new.jpg").path))
        let reopened=try OrganizationSessionStore(directory:base.appendingPathComponent("support"))
        XCTAssertEqual(try reopened.latestReceipt(roots:[o,t])?.entries.filter { $0.state == .restored }.count,1)
        let after=try PhotoFolderOrganizer.scan(roots:[o,t])
        XCTAssertFalse(after.files.contains { $0.path.hasPrefix("중복 사진/") })
    }
}
