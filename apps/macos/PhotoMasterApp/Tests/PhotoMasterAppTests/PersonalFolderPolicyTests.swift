import Foundation
import XCTest
import SQLite3
@testable import PhotoMasterApp

@MainActor final class PersonalFolderPolicyTests: XCTestCase {
    private struct Fixture {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
        func folder(_ name: String) throws -> URL {
            let url = base.appendingPathComponent(name,isDirectory:true)
            try FileManager.default.createDirectory(at:url,withIntermediateDirectories:true)
            return url.resolvingSymlinksInPath()
        }
        @MainActor func controller() -> OrganizationSessionController {
            OrganizationSessionController(engineFactory:{ throw CancellationError() },
                                          support:{ base.appendingPathComponent("support") },helper:nil)
        }
        func clean() { try? FileManager.default.removeItem(at:base) }
    }

    func testOriginAndPreviousOriginAreImmutableEvenInMixedGroup() async throws {
        let f = Fixture()
        defer { f.clean() }
        let o = try f.folder("O"), previous = try f.folder("old"), a = try f.folder("A"), b = try f.folder("B")
        for folder in [o,previous,a,b] { try Data([7]).write(to:folder.appendingPathComponent("x.heic")) }
        let archive = try f.folder("archive")
        let first = f.controller()
        try first.protectOrigin(previous)
        try first.protectOrigin(o)
        XCTAssertThrowsError(try first.unprotect(o,current:o))
        XCTAssertThrowsError(try first.setArchive(previous))
        let alias = f.base.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at:alias,withDestinationURL:previous)
        XCTAssertThrowsError(try first.setArchive(alias))
        let c = f.controller()
        try c.setArchive(archive)
        await c.scan(roots:[o,previous,a,b])
        let group = try XCTUnwrap(c.plan?.duplicateGroups.first,c.message)
        XCTAssertEqual(c.actions?.duplicates.map(\.root),[2,3])
        c.updateExactKeeper(group.id,keeper:"3:x.heic")
        XCTAssertNil(c.review.keepers[group.id])
        c.updateRetainedCopy(try XCTUnwrap(group.files.first { $0.root == 3 }),retained:true)
        XCTAssertEqual(c.actions?.duplicates.map(\.root),[2])
        await c.perform(.folder)
        XCTAssertEqual(c.receipt?.moved,1,c.message)
        for folder in [o,previous,b] {
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath:folder.path),["x.heic"])
            XCTAssertEqual(try Data(contentsOf:folder.appendingPathComponent("x.heic")),Data([7]))
        }
        await c.restore()
        XCTAssertEqual(try Data(contentsOf:a.appendingPathComponent("x.heic")),Data([7]))
    }

    func testTargetOnlyNeedsExplicitChoiceAndApprovalAgainAfterChange() async throws {
        let f = Fixture()
        defer { f.clean() }
        let roots = try ["O","A","B"].map(f.folder)
        for target in roots.dropFirst() { try Data([8]).write(to:target.appendingPathComponent("copy.raw")) }
        let c = f.controller()
        await c.scan(roots:roots)
        let group = try XCTUnwrap(c.plan?.duplicateGroups.first,c.message)
        c.updateExactGroup(group.id,selected:true)
        XCTAssertFalse(c.review.selectedGroups.contains(group.id))
        c.review.selectedGroups.insert(group.id)
        XCTAssertEqual(c.actions?.duplicateCount,0,"A bulk selection cannot approve a target-only group")
        c.updateExactGroup(group.id,selected:false)
        c.updateExactKeeper(group.id,keeper:group.keeper.id)
        c.updateExactGroup(group.id,selected:true)
        XCTAssertEqual(c.actions?.duplicateCount,1)
        c.updateExactKeeper(group.id,keeper:"2:copy.raw")
        XCTAssertFalse(c.review.selectedGroups.contains(group.id))
        XCTAssertEqual(c.actions?.duplicateCount,0)
        c.updateExactGroup(group.id,selected:true)
        XCTAssertEqual(c.actions?.duplicates.map(\.root),[1])
        try Data([8]).write(to:roots[1].appendingPathComponent("new.raw"))
        await c.scan(roots:roots,resume:true)
        XCTAssertEqual(c.actions?.duplicateCount,0)
        XCTAssertNil(c.review.confirmedKeepers?[group.id])
        XCTAssertNil(c.review.comparisonApprovals?[group.id])
    }

    func testReplacedArchiveAndConcurrentProtectionRejectPreviouslyReviewedMoves() async throws {
        let f = Fixture()
        defer { f.clean() }
        let roots = try ["O","A"].map(f.folder)
        for r in roots { try Data([9]).write(to:r.appendingPathComponent("x.mov")) }
        let archive = try f.folder("Archive")
        let c = f.controller()
        try c.setArchive(archive)
        await c.scan(roots:roots)
        try FileManager.default.moveItem(at:archive,to:f.base.appendingPathComponent("old-archive"))
        _ = try f.folder("Archive")
        await c.perform(.folder)
        XCTAssertNil(c.receipt)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath:archive.path).isEmpty)
        try c.setArchive(archive)
        let concurrent = f.controller()
        try concurrent.protectOrigin(roots[1])
        await c.perform(.folder)
        XCTAssertNil(c.receipt)
        XCTAssertEqual(try Data(contentsOf:roots[1].appendingPathComponent("x.mov")),Data([9]))
        await c.scan(roots:roots)
        XCTAssertEqual(c.actions?.duplicateCount,0)
    }

    func testLegacySnapshotDoesNotLeakNewWorkDuringRollback() async throws {
        let f = Fixture()
        defer { f.clean() }
        let roots = try ["O","A"].map(f.folder)
        for r in roots { try Data([1]).write(to:r.appendingPathComponent("x.jpg")) }
        let legacy = try OrganizationSessionStore(directory:f.folder("support/Organization"))
        var old = try OrganizationSession(roots:roots)
        old.state = .paused
        try legacy.save(old)
        // Build 5 did not contain a policy table.
        var fixture: OpaquePointer?
        XCTAssertEqual(sqlite3_open(legacy.directory.appendingPathComponent("organization.sqlite").path,&fixture),SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(fixture,"DROP TABLE folder_policy",nil,nil,nil),SQLITE_OK)
        sqlite3_close(fixture)
        let c = f.controller()
        await c.scan(roots:roots,resume:true)
        XCTAssertEqual(c.savedSession?.id,old.id,c.message)
        let group = try XCTUnwrap(c.plan?.duplicateGroups.first)
        c.updateExactGroup(group.id,selected:false)
        await c.scan(roots:roots,resume:true)
        XCTAssertEqual(try legacy.latest(roots:roots)?.state,.paused)
        let other = try OrganizationSession(roots:roots)
        try legacy.save(other)
        let returned = f.controller()
        await returned.scan(roots:roots,resume:true)
        XCTAssertEqual(returned.savedSession?.id,old.id,returned.message)
        XCTAssertFalse(returned.review.selectedGroups.contains(group.id))
        XCTAssertEqual(try legacy.latest(roots:roots)?.id,other.id)
    }

    func testRenamedArchiveReopensOnlyByVolumeAndDirectoryIdentity() async throws {
        let f = Fixture()
        defer { f.clean() }
        let roots = try ["reference","A"].map(f.folder)
        let before = try f.folder("archive")
        let after = f.base.appendingPathComponent("renamed")
        for root in roots { try Data([42]).write(to:root.appendingPathComponent("same.png")) }
        let c = f.controller()
        try c.setArchive(before)
        await c.scan(roots:roots)
        await c.perform(.folder)
        XCTAssertEqual(c.receipt?.moved,1,c.message)
        try FileManager.default.moveItem(at:before,to:after)
        _ = try f.folder("archive")
        try c.setArchive(after)
        await c.restore()
        XCTAssertEqual(c.receipt?.entries.first?.state,.restored,c.message)
        XCTAssertEqual(try Data(contentsOf:roots[1].appendingPathComponent("same.png")),Data([42]))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath:before.path).isEmpty)
    }

    func testRenamedLegacyFolderProtectsDescendantWithoutBookmark() throws {
        let f = Fixture()
        defer { f.clean() }
        let original = try f.folder("original")
        let saved = try OrganizationFolderReference(original)
        let reference = OrganizationFolderReference(url:original,identity:saved.identity,volume:saved.volume)
        let other = f.base.appendingPathComponent("moved")
        try FileManager.default.moveItem(at:original,to:other)
        let child = try f.folder("moved/nested")
        XCTAssertTrue(OrganizationFolderPolicy(origins:[reference]).protects(child))
    }
}

extension PersonalFolderPolicyTests {
    func testUnprotectReleasesOnlyOneConnectedIdentityAtReusedPath() async throws {
        let f = Fixture()
        defer { f.clean() }
        let current = try f.folder("O"), reused = try f.folder("same-name"), other = try f.folder("other-drive")
        let store = try OrganizationSessionStore.personal(directory:f.base.appendingPathComponent("support")
            .appendingPathComponent(OrganizationFolderPolicy.directoryName))
        let connected = try OrganizationFolderReference(reused)
        let offline = OrganizationFolderReference(url:reused,identity:try OrganizationRoot(other).identity,volume:connected.volume)
        _ = try store.changePolicy { value in
            value.origins = [connected,offline]
            value.revision = UUID()
        }
        let controller = f.controller()
        try controller.unprotect(reused,current:current)
        XCTAssertEqual(try store.folderPolicy().origins.map(\.identity),[offline.identity])
        XCTAssertThrowsError(try controller.unprotect(reused,current:current))
        XCTAssertEqual(try store.folderPolicy().origins.map(\.identity),[offline.identity])
    }
}
