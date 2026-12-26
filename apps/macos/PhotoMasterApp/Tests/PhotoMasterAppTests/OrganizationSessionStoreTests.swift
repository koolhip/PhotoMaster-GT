import Foundation
import XCTest
import SQLite3
@testable import PhotoMasterApp

final class OrganizationSessionStoreTests: XCTestCase {
    func testLegacyImportPlanRequiresDuplicateOnlyReview() throws {
        let base=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:base) }
        let root=base.appendingPathComponent("O"),support=base.appendingPathComponent("support")
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        try Data([1]).write(to:root.appendingPathComponent("a.jpg"))
        let store=try OrganizationSessionStore(directory:support)
        var session=try OrganizationSession(roots:[root]); session.plan=try PhotoFolderOrganizer.scan(roots:[root]); session.state = .ready
        try store.save(session)
        var db:OpaquePointer?
        XCTAssertEqual(sqlite3_open(support.appendingPathComponent("organization.sqlite").path,&db),SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db,"UPDATE plans SET payload=json_set(payload,'$.schemaVersion',3)",nil,nil,nil),SQLITE_OK)
        let old=try store.plan(sessionID:session.id)
        XCTAssertTrue(old.rebuildsLegacyReview)
        XCTAssertNil(old.value)
        XCTAssertEqual(try store.files(sessionID:session.id).map(\.path),["a.jpg"])
    }
    func testOnlyLegacyStoredPlanRequiresReviewRebuild() throws {
        let base=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:base) }
        let root=base.appendingPathComponent("O"),support=base.appendingPathComponent("support")
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        try Data([1]).write(to:root.appendingPathComponent("a.jpg"))
        let store=try OrganizationSessionStore(directory:support)
        var session=try OrganizationSession(roots:[root])
        try store.save(session)
        let missing=try store.plan(sessionID:session.id)
        XCTAssertNil(missing.value)
        XCTAssertFalse(missing.rebuildsLegacyReview)
        session.plan=try PhotoFolderOrganizer.scan(roots:[root]); session.state = .ready
        try store.save(session)
        let current=try store.plan(sessionID:session.id)
        XCTAssertEqual(current.value?.files.map(\.path),["a.jpg"])
        XCTAssertFalse(current.rebuildsLegacyReview)
        var db:OpaquePointer?
        XCTAssertEqual(sqlite3_open(support.appendingPathComponent("organization.sqlite").path,&db),SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db,"UPDATE plans SET payload='{\"schemaVersion\":1}'",nil,nil,nil),SQLITE_OK)
        let legacy=try store.plan(sessionID:session.id)
        XCTAssertNil(legacy.value)
        XCTAssertTrue(legacy.rebuildsLegacyReview)
        XCTAssertEqual(try store.files(sessionID:session.id).map(\.path),["a.jpg"])
        XCTAssertEqual(sqlite3_exec(db,"UPDATE plans SET payload='{\"schemaVersion\":99}'",nil,nil,nil),SQLITE_OK)
        XCTAssertThrowsError(try store.plan(sessionID:session.id))
    }

    func testFileCheckpointsKeepLargeReviewWithoutRepeatedHeaderWrites() throws {
        let base=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:base) }
        let root=base.appendingPathComponent("O"),support=base.appendingPathComponent("support")
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        var session=try OrganizationSession(roots:[root])
        session.review.selectedGroups=Set((0..<5000).map { String(format:"%064x",$0) })
        let store=try OrganizationSessionStore(directory:support)
        try store.save(session)
        var audit:OpaquePointer?
        XCTAssertEqual(sqlite3_open(support.appendingPathComponent("organization.sqlite").path,&audit),SQLITE_OK)
        defer { sqlite3_close(audit) }
        XCTAssertEqual(sqlite3_exec(audit,"CREATE TABLE header_writes(value); CREATE TRIGGER observe_header AFTER UPDATE ON sessions BEGIN INSERT INTO header_writes VALUES(1); END;",nil,nil,nil),SQLITE_OK)
        func writes() throws -> Int {
            var query:OpaquePointer?
            guard sqlite3_prepare_v2(audit,"SELECT count(*) FROM header_writes",-1,&query,nil) == SQLITE_OK else { throw OrganizationError.message("audit query failed") }
            defer { sqlite3_finalize(query) }
            XCTAssertEqual(sqlite3_step(query),SQLITE_ROW)
            return Int(sqlite3_column_int(query,0))
        }
        let sink=OrganizationCheckpointWriter(store:store,session:session)
        try sink.phase("hashing")
        let initial=try writes(),handle=try OrganizationRoot(root)
        for i in 0..<200 {
            let name="file-\(i).bin"
            try Data([UInt8(i)]).write(to:root.appendingPathComponent(name))
            try sink.record(handle.snapshot(name,root:0))
        }
        XCTAssertEqual(try store.files(sessionID:session.id).count,200)
        XCTAssertEqual(try writes(),initial,"File checkpoints must not repeatedly serialize an unchanged large review")
        try sink.issue(.init(root:0,path:"unreadable.jpg",kind:.readFailed,detail:"fixture"))
        try sink.flush(state:.scanning)
        XCTAssertEqual(try writes(),initial+1)
        try sink.flush(state:.scanning)
        XCTAssertEqual(try writes(),initial+1)
        try sink.flush(state:.paused)
        XCTAssertEqual(try writes(),initial+2)
        XCTAssertEqual(sqlite3_exec(audit,"DROP TRIGGER observe_header; DROP TABLE header_writes",nil,nil,nil),SQLITE_OK)
        let reopened=try OrganizationSessionStore(directory:support)
        let saved=try XCTUnwrap(reopened.latest(roots:[root]))
        XCTAssertEqual(saved.review,session.review)
        XCTAssertEqual(saved.state,.paused)
        XCTAssertEqual(saved.issues.count,1)
        XCTAssertEqual(try reopened.files(sessionID:session.id).count,200)
    }
    func testCompletedSnapshotForReplacedRootIsPreserved() throws {
        let base=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:base) }
        let o=base.appendingPathComponent("O"),retained=base.appendingPathComponent("old-root")
        try FileManager.default.createDirectory(at:o,withIntermediateDirectories:true)
        var old=try OrganizationSession(roots:[o]); old.state = .ready
        let store=try OrganizationSessionStore(directory:base.appendingPathComponent("support")); try store.save(old)
        try FileManager.default.moveItem(at:o,to:retained)
        try FileManager.default.createDirectory(at:o,withIntermediateDirectories:false)
        var fresh=try OrganizationSession(roots:[o]); fresh.state = .ready; try store.save(fresh)
        XCTAssertEqual(try store.latest(roots:[retained])?.id,old.id)
        XCTAssertEqual(try store.latest(roots:[o])?.id,fresh.id)
    }
    func testCheckpointFlushesCompletedFilesWhileNextFileIsStillBeingRead() throws {
        let base=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:base) }
        let o=base.appendingPathComponent("O")
        try FileManager.default.createDirectory(at:o,withIntermediateDirectories:true)
        try Data([1,2,3]).write(to:o.appendingPathComponent("done.jpg"))
        let session=try OrganizationSession(roots:[o]),store=try OrganizationSessionStore(directory:base.appendingPathComponent("support"))
        try store.save(session)
        let sink=OrganizationCheckpointWriter(store:store,session:session)
        try sink.phase("hashing")
        try sink.record(OrganizationRoot(o).snapshot("done.jpg",root:0))
        XCTAssertEqual(try store.files(sessionID:session.id).count,0)
        Thread.sleep(forTimeInterval:2.1)
        try sink.phase("hashing")
        XCTAssertEqual(try store.files(sessionID:session.id).count,1)
    }
    func testUnknownDatabaseVersionIsPreservedAndRootLockExcludesAnotherOwner() throws {
        let base=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:base) }
        try FileManager.default.createDirectory(at:base,withIntermediateDirectories:true)
        let storeDir=base.appendingPathComponent("support")
        try FileManager.default.createDirectory(at:storeDir,withIntermediateDirectories:false)
        let path=storeDir.appendingPathComponent("organization.sqlite")
        var db:OpaquePointer?; XCTAssertEqual(sqlite3_open(path.path,&db),SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db,"PRAGMA user_version=99; CREATE TABLE future(value);",nil,nil,nil),SQLITE_OK)
        sqlite3_close(db)
        let before=try Data(contentsOf:path)
        XCTAssertThrowsError(try OrganizationSessionStore(directory:storeDir))
        XCTAssertEqual(try Data(contentsOf:path),before)
        let session=try OrganizationSession(roots:[base]),locks=base.appendingPathComponent("locks")
        var owner:OrganizationRootLocks?=try OrganizationRootLocks(session:session,directory:locks)
        XCTAssertThrowsError(try OrganizationRootLocks(session:session,directory:locks))
        withExtendedLifetime(owner) {}; owner=nil
        XCTAssertNoThrow(try OrganizationRootLocks(session:session,directory:locks))
    }
    func testSessionIsFoundByIdentityAfterRootPathChanges() throws {
        let base=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:base) }
        let o=base.appendingPathComponent("O"),renamed=base.appendingPathComponent("renamed")
        try FileManager.default.createDirectory(at:o,withIntermediateDirectories:true)
        let session=try OrganizationSession(roots:[o])
        let store=try OrganizationSessionStore(directory:base.appendingPathComponent("support"))
        try store.save(session)
        try FileManager.default.moveItem(at:o,to:renamed)
        let loaded=try XCTUnwrap(store.latest(roots:[renamed]))
        XCTAssertEqual(loaded.id,session.id)
        XCTAssertEqual(loaded.roots,[renamed])
        XCTAssertTrue(try loaded.accepts([renamed]))
    }
    func testResumeReusesOnlyUnchangedCompletedFilesAndStillValidatesContents() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
        try Data([1,2,3]).write(to: base.appendingPathComponent("same.jpg"))
        try Data([4,5,6]).write(to: base.appendingPathComponent("changed.jpg"))
        let original = try PhotoFolderOrganizer.scan(roots: [base])
        try Data([7,8,9]).write(to: base.appendingPathComponent("changed.jpg"))
        let resumed = try PhotoFolderOrganizer.scan(roots: [base], resume: original.files)
        XCTAssertEqual(resumed.reusedFileCount, 1)
        XCTAssertNotEqual(resumed.files.first { $0.path == "changed.jpg" }?.digest,
                          original.files.first { $0.path == "changed.jpg" }?.digest)
        XCTAssertEqual(resumed.files.count, 2)
        XCTAssertEqual(original.sourceReadBytes,12)
        XCTAssertEqual(resumed.sourceReadBytes,9)
    }
    func testCompletedFileCheckpointAndReviewSurviveReopeningStore() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let o = base.appendingPathComponent("O")
        try FileManager.default.createDirectory(at: o, withIntermediateDirectories: true)
        try Data([1,2,3]).write(to: o.appendingPathComponent("original.jpg"))
        let file = try OrganizationRoot(o).snapshot("original.jpg", root: 0)
        var session = try OrganizationSession(roots: [o])
        session.review.keepers[file.digest] = file.id
        session.state = .paused
        let store = try OrganizationSessionStore(directory: base.appendingPathComponent("support"))
        try store.save(session); try store.checkpoint([file], sessionID: session.id)
        let reopened = try OrganizationSessionStore(directory: base.appendingPathComponent("support"))
        let loaded = try XCTUnwrap(reopened.latest(roots: [o]))
        XCTAssertEqual(loaded.id, session.id)
        XCTAssertEqual(loaded.review.keepers[file.digest], file.id)
        XCTAssertEqual(try reopened.files(sessionID: session.id), [file])
        XCTAssertTrue(try loaded.accepts([o]))
        let replacement = base.appendingPathComponent("replacement")
        try FileManager.default.createDirectory(at: replacement, withIntermediateDirectories: false)
        XCTAssertFalse(try loaded.accepts([replacement]))
    }
}
