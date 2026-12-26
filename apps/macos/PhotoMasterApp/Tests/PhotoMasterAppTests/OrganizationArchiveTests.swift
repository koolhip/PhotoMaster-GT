import Foundation
import XCTest
@testable import PhotoMasterApp

func makeTrialArchive(_ base: URL) throws -> URL {
    let archive = base.appendingPathComponent("archive", isDirectory:true)
    try FileManager.default.createDirectory(at:archive, withIntermediateDirectories:true)
    return archive
}

final class OrganizationArchiveTests: XCTestCase {
    private let fm = FileManager.default
    private let shared = Data([3,4,5]), targetOnly = Data([7,8,9])

    private func fixture(_ body: (URL,[URL],URL,OrganizationSessionStore,PhotoOrganizationPlan,OrganizationActions) throws -> Void) throws {
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory:true)
        defer { try? fm.removeItem(at:base) }
        let roots = ["O","A","B"].map { base.appendingPathComponent($0,isDirectory:true) }
        for root in roots {
            try fm.createDirectory(at:root,withIntermediateDirectories:true)
            try shared.write(to:root.appendingPathComponent("shared.heic"))
        }
        for root in roots.dropFirst() {
            try targetOnly.write(to:root.appendingPathComponent("movie.mov"))
        }
        let archive = try makeTrialArchive(base)
        let store = try OrganizationSessionStore(directory:base.appendingPathComponent("state"))
        let plan = try PhotoFolderOrganizer.scan(roots:roots)
        let group = try XCTUnwrap(plan.duplicateGroups.first { $0.keeper.path == "movie.mov" })
        let actions = try plan.actions(keepers:[group.id:group.keeper.id],
                                       selectedGroups:Set(plan.duplicateGroups.map(\.id)),selectedCandidates:[])
        try body(base,roots,archive,store,plan,actions)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath:roots[0].path),["shared.heic"])
        XCTAssertEqual(try Data(contentsOf:roots[0].appendingPathComponent("shared.heic")),shared)
    }

    func testArchiveRequiredAndProtectedOrOverlappingSourcesNeverMove() throws {
        try fixture { base, roots, archive, store, plan, actions in
            let session = try OrganizationSession(roots:roots)
            let alias = base.appendingPathComponent("alias")
            try fm.createSymbolicLink(at:alias,withDestinationURL:roots[0])
            for destination: URL? in [nil,roots[0],roots[1],base,alias,store.directory] {
                XCTAssertThrowsError(try PhotoFolderOrganizer.applyTracked(plan,actions:actions,session:session,
                    disposition:.folder,store:store,archive:destination))
            }
            XCTAssertThrowsError(try PhotoFolderOrganizer.applyTracked(plan,actions:actions,session:session,
                disposition:.folder,store:store,archive:archive,protectedRoots:[roots[1]]))
            XCTAssertThrowsError(try PhotoFolderOrganizer.applyTracked(plan,actions:actions,session:session,
                disposition:.trash,store:store,archive:archive,protectedRoots:[roots[2]],trash:{ _ in XCTFail(); return nil }))
            let expected = try OrganizationRoot(archive).identity
            try fm.moveItem(at:archive,to:base.appendingPathComponent("disconnected"))
            try fm.createDirectory(at:archive,withIntermediateDirectories:false)
            XCTAssertThrowsError(try PhotoFolderOrganizer.applyTracked(plan,actions:actions,session:session,
                disposition:.folder,store:store,archive:archive,archiveID:expected))
            XCTAssertNil(try store.latestReceipt(roots:roots))
            XCTAssertEqual(try fm.contentsOfDirectory(atPath:archive.path),[])
            for root in roots.dropFirst() {
                XCTAssertEqual(try Data(contentsOf:root.appendingPathComponent("shared.heic")),shared)
            }
        }
    }

    func testPartialRestoreAfterRestartSkipsCompletedDiskAndRejectsReplacementDisk() throws {
        try fixture { base, roots, archive, store, plan, actions in
            let receipt = try PhotoFolderOrganizer.applyTracked(plan,actions:actions,session:OrganizationSession(roots:roots),
                disposition:.folder,store:store,archive:archive,protectedRoots:[roots[0]])
            XCTAssertEqual(receipt.moved,3)
            XCTAssertEqual(Set(receipt.entries.map(\.destination)).count,3)
            for entry in receipt.entries {
                XCTAssertEqual(try Data(contentsOf:archive.appendingPathComponent(entry.destination)),
                               entry.source.path == "movie.mov" ? targetOnly : shared)
            }
            let detached = base.appendingPathComponent("detached")
            try fm.moveItem(at:roots[2],to:detached)
            let partial = try PhotoFolderOrganizer.restoreTracked(receipt,store:store,protectedRoots:[roots[0]])
            XCTAssertEqual(partial.entries.filter { $0.state == .restored }.count,1)
            XCTAssertEqual(partial.entries.filter { $0.state == .waiting }.count,2)
            XCTAssertTrue(partial.restorable)
            try fm.createDirectory(at:roots[2],withIntermediateDirectories:false)
            let mismatch = try PhotoFolderOrganizer.restoreTracked(partial,store:store,protectedRoots:[roots[0]])
            XCTAssertEqual(mismatch.entries.filter { $0.state == .waiting }.count,2)
            XCTAssertEqual(try fm.contentsOfDirectory(atPath:roots[2].path),[])
            try fm.removeItem(at:roots[2])
            try fm.moveItem(at:detached,to:roots[2])
            let changed = Data([255])
            try changed.write(to:roots[1].appendingPathComponent("shared.heic"))
            let reopened = try OrganizationSessionStore(directory:store.directory)
            let saved = try XCTUnwrap(reopened.latestReceipt(roots:roots))
            let result = try PhotoFolderOrganizer.restoreTracked(saved,store:reopened,protectedRoots:[roots[0]])
            XCTAssertEqual(result.entries.filter { $0.state == .restored }.count,3)
            XCTAssertFalse(result.restorable)
            XCTAssertEqual(try Data(contentsOf:roots[1].appendingPathComponent("shared.heic")),changed)
            XCTAssertEqual(try Data(contentsOf:roots[2].appendingPathComponent("shared.heic")),shared)
            XCTAssertEqual(try Data(contentsOf:roots[2].appendingPathComponent("movie.mov")),targetOnly)
        }
    }

    func testProtectedRestoreExportsOnlyAndKeepsVerifiedArchive() throws {
        try fixture { base, roots, archive, store, plan, actions in
            let receipt = try PhotoFolderOrganizer.applyTracked(plan,actions:actions,session:OrganizationSession(roots:roots),
                disposition:.folder,store:store,archive:archive)
            let protected = [roots[0],roots[2]]
            let partial = try PhotoFolderOrganizer.restoreTracked(receipt,store:store,protectedRoots:protected)
            XCTAssertEqual(partial.entries.filter { $0.state == .waiting }.count,2)
            XCTAssertThrowsError(try PhotoFolderOrganizer.restoreTracked(partial,store:store,protectedRoots:protected,recoveryFolder:roots[2]))
            let exports = base.appendingPathComponent("exports")
            try fm.createDirectory(at:exports,withIntermediateDirectories:false)
            let copied = try PhotoFolderOrganizer.restoreTracked(partial,store:store,protectedRoots:protected,recoveryFolder:exports)
            XCTAssertFalse(copied.restorable)
            XCTAssertEqual(copied.entries.filter { $0.state == .copied }.count,2)
            for entry in copied.entries where entry.source.root == 2 {
                let export = try XCTUnwrap(entry.restoredResult)
                XCTAssertEqual(try Data(contentsOf:exports.appendingPathComponent(export.path)),
                               try Data(contentsOf:archive.appendingPathComponent(entry.destination)))
            }
            XCTAssertEqual(try fm.contentsOfDirectory(atPath:roots[2].path),[])
            let reopened = try XCTUnwrap(store.latestReceipt(roots:roots))
            XCTAssertEqual(reopened.entries.filter { $0.state == .copied }.count,2)
        }
    }

    func testArchiveIdentityAndContentChangesStopRestore() throws {
        try fixture { base, roots, archive, store, plan, actions in
            let receipt = try PhotoFolderOrganizer.applyTracked(plan,actions:actions,session:OrganizationSession(roots:roots),
                disposition:.folder,store:store,archive:archive)
            let savedArchive = base.appendingPathComponent("originalArchive")
            try fm.moveItem(at:archive,to:savedArchive)
            try fm.copyItem(at:savedArchive,to:archive)
            XCTAssertThrowsError(try PhotoFolderOrganizer.restoreTracked(receipt,store:store))
            try fm.removeItem(at:archive)
            try fm.moveItem(at:savedArchive,to:archive)
            let entry = try XCTUnwrap(receipt.entries.first)
            let source = roots[entry.source.root].appendingPathComponent(entry.source.path)
            let file = archive.appendingPathComponent(entry.destination)
            try Data([75]).write(to:file)
            let result = try PhotoFolderOrganizer.restoreTracked(receipt,store:store)
            XCTAssertEqual(result.failed,1)
            XCTAssertFalse(fm.fileExists(atPath:source.path))
            XCTAssertEqual(try Data(contentsOf:file),Data([75]))
        }
    }
}

extension OrganizationArchiveTests {
    func testLegacyArchiveInsideProtectedReferenceIsOnlyReadDuringExport() throws {
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at:base) }
        let reference = base.appendingPathComponent("O"), target = base.appendingPathComponent("T")
        let export = base.appendingPathComponent("export")
        for directory in [reference,target,export] {
            try fm.createDirectory(at:directory,withIntermediateDirectories:true)
        }
        let session = try OrganizationSession(roots:[reference,target])
        let store = try OrganizationSessionStore(directory:base.appendingPathComponent("state"))
        let sourceURL = target.appendingPathComponent("copy.jpg")
        try shared.write(to:sourceURL)
        let source = try OrganizationRoot(target).snapshot("copy.jpg",root:1)
        let legacy = try OrganizationRoot(reference)
        let batch = try legacy.prepareManagedBatch(), path = batch + "/copy.jpg"
        let backup = reference.appendingPathComponent(path)
        try fm.moveItem(at:sourceURL,to:backup)
        var entry = OrganizationOperationEntry(id:"move:"+source.id,kind:.moved,source:source,destination:path)
        entry.state = .completed
        entry.result = try legacy.snapshot(path,root:0)
        var receipt = OrganizationOperationReceipt(id:UUID(),sessionID:session.id,roots:session.roots,
            rootIDs:session.rootIDs,volumeIDs:session.volumeIDs,disposition:.folder)
        receipt.entries = [entry]
        receipt.batch = batch
        try store.saveReceipt(receipt)
        let blocked = try PhotoFolderOrganizer.restoreTracked(receipt,store:store,protectedRoots:[reference])
        XCTAssertTrue(blocked.restorable)
        XCTAssertFalse(fm.fileExists(atPath:sourceURL.path))
        let exported = try PhotoFolderOrganizer.restoreTracked(blocked,store:store,protectedRoots:[reference],recoveryFolder:export)
        XCTAssertEqual(exported.entries.first?.state,.copied)
        let copy = try XCTUnwrap(exported.entries.first?.restoredResult)
        XCTAssertEqual(try Data(contentsOf:export.appendingPathComponent(copy.path)),shared)
        XCTAssertEqual(try legacy.snapshot(path,root:0),entry.result)
        XCTAssertFalse(fm.fileExists(atPath:sourceURL.path))
    }

    func testHardLinkedReferenceIsNotRenamedAndRejectedMoveCanBeReconciled() throws {
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at:base) }
        let roots = ["O","T"].map { base.appendingPathComponent($0) }
        for root in roots { try fm.createDirectory(at:root,withIntermediateDirectories:true) }
        let first = roots[0].appendingPathComponent("linked.jpg"), second = roots[1].appendingPathComponent("linked.jpg")
        try shared.write(to:first)
        try fm.linkItem(at:first,to:second)
        let plan = try PhotoFolderOrganizer.scan(roots:roots)
        let actions = try plan.actions(keepers:[:], selectedGroups:Set(plan.duplicateGroups.map(\.id)), selectedCandidates:[])
        let store = try OrganizationSessionStore(directory:base.appendingPathComponent("state"))
        let original = try OrganizationRoot(roots[0]).snapshot("linked.jpg",root:0)
        XCTAssertThrowsError(try PhotoFolderOrganizer.applyTracked(plan,actions:actions,session:OrganizationSession(roots:roots),
            disposition:.folder,store:store,archive:makeTrialArchive(base)))
        let recorded = try XCTUnwrap(store.latestReceipt(roots:roots))
        let reconciled = try PhotoFolderOrganizer.restoreTracked(recorded,store:store,protectedRoots:[roots[0]])
        XCTAssertEqual(reconciled.failed,0)
        XCTAssertFalse(reconciled.restorable)
        XCTAssertEqual(try OrganizationRoot(roots[0]).snapshot("linked.jpg",root:0),original)
        XCTAssertEqual(try Data(contentsOf:second),shared)
    }
}

extension OrganizationArchiveTests {
    func testInvalidReceiptDoesNotRedirectArchiveOrMoveFilesIntoReference() throws {
        try fixture { _, roots, archive, store, plan, actions in
            let original = try PhotoFolderOrganizer.applyTracked(plan,actions:actions,
                session:OrganizationSession(roots:roots),disposition:.folder,store:store,archive:archive)
            var redirected = original
            redirected.entries[0].destination = "unrelated-file.jpg"
            XCTAssertThrowsError(try PhotoFolderOrganizer.restoreTracked(redirected,store:store))
            var tampered = original
            let source = original.entries[0].source.relocated(root:0,path:"injected.jpg")
            tampered.entries[0] = OrganizationOperationEntry(id:"move:"+source.id,kind:.moved,source:source,
                destination:original.entries[0].destination,state:.completed,result:original.entries[0].result)
            XCTAssertThrowsError(try PhotoFolderOrganizer.restoreTracked(tampered,store:store))
            XCTAssertFalse(fm.fileExists(atPath:roots[0].appendingPathComponent("injected.jpg").path))
            for entry in original.entries {
                XCTAssertFalse(fm.fileExists(atPath:roots[entry.source.root].appendingPathComponent(entry.source.path).path))
                XCTAssertTrue(fm.fileExists(atPath:archive.appendingPathComponent(entry.destination).path))
            }
            let restored = try PhotoFolderOrganizer.restoreTracked(original,store:store)
            XCTAssertEqual(restored.entries.filter { $0.state == .restored }.count,3)
        }
    }
}

extension OrganizationArchiveTests {
    // Migrated offline origins have persistent identities but no bookmark.
    private func offlineOrigin(_ directory: URL, base: URL) throws -> OrganizationFolderReference {
        let live = try OrganizationRoot(directory)
        return .init(url:base.appendingPathComponent("previous-location"),identity:live.identity,
                     volume:try OrganizationArchive.volume(live))
    }

    func testRenamedProtectedChildBlocksTheEntirePlanBeforeFirstWrite() throws {
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at:base) }
        let reference = base.appendingPathComponent("O"), target = base.appendingPathComponent("A")
        let old = base.appendingPathComponent("previous-location")
        for folder in [reference,target,old] { try fm.createDirectory(at:folder,withIntermediateDirectories:true) }
        let identity = try offlineOrigin(old,base:base)
        try shared.write(to:reference.appendingPathComponent("keep.jpg"))
        try shared.write(to:target.appendingPathComponent("first.jpg"))
        let renamed = target.appendingPathComponent("renamed")
        try fm.moveItem(at:old,to:renamed)
        let nested = renamed.appendingPathComponent("album")
        try fm.createDirectory(at:nested,withIntermediateDirectories:true)
        try shared.write(to:nested.appendingPathComponent("protected.jpg"))
        let store = try OrganizationSessionStore(directory:base.appendingPathComponent("state"))
        let plan = try PhotoFolderOrganizer.scan(roots:[reference,target])
        let actions = try plan.actions(keepers:[:],selectedGroups:Set(plan.duplicateGroups.map(\.id)),selectedCandidates:[])
        let archive = try makeTrialArchive(base)
        XCTAssertEqual(actions.duplicateCount,2)
        XCTAssertThrowsError(try PhotoFolderOrganizer.applyTracked(plan,actions:actions,session:OrganizationSession(roots:plan.roots),
            disposition:.folder,store:store,archive:archive,protectedRoots:[identity.url],
            protectedIdentities:[identity],trashEmptyFolders:true))
        XCTAssertNil(try store.latestReceipt(roots:plan.roots))
        XCTAssertTrue(try fm.contentsOfDirectory(atPath:archive.path).isEmpty)
        XCTAssertEqual(try Data(contentsOf:target.appendingPathComponent("first.jpg")),shared)
        XCTAssertEqual(try Data(contentsOf:nested.appendingPathComponent("protected.jpg")),shared)
    }

    func testProtectedChildCannotReceiveManagedBatches() throws {
        try fixture { base,roots,archive,store,plan,actions in
            let nested = archive.appendingPathComponent(PhotoFolderOrganizer.managedDuplicateDirectory)
            try fm.createDirectory(at:nested,withIntermediateDirectories:false)
            let identity = try offlineOrigin(nested,base:base)
            XCTAssertThrowsError(try PhotoFolderOrganizer.applyTracked(plan,actions:actions,session:OrganizationSession(roots:roots),
                disposition:.folder,store:store,archive:archive,protectedIdentities:[identity]))
            XCTAssertTrue(try fm.contentsOfDirectory(atPath:nested.path).isEmpty)
            for root in roots.dropFirst() {
                XCTAssertEqual(try Data(contentsOf:root.appendingPathComponent("shared.heic")),shared)
                XCTAssertEqual(try Data(contentsOf:root.appendingPathComponent("movie.mov")),targetOnly)
            }
        }
    }

    func testNestedProtectedRestoreExportsOutsideBothProtectedPaths() throws {
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at:base) }
        let reference = base.appendingPathComponent("O"), target = base.appendingPathComponent("T")
        let photo = target.appendingPathComponent("album/sub/copy.jpg")
        let export = base.appendingPathComponent("export")
        for folder in [reference, photo.deletingLastPathComponent(), export] {
            try fm.createDirectory(at:folder,withIntermediateDirectories:true)
        }
        try shared.write(to:reference.appendingPathComponent("original.jpg"))
        try shared.write(to:photo)
        let store = try OrganizationSessionStore(directory:base.appendingPathComponent("state"))
        let plan = try PhotoFolderOrganizer.scan(roots:[reference,target])
        let actions = try plan.actions(keepers:[:],selectedGroups:Set(plan.duplicateGroups.map(\.id)),selectedCandidates:[])
        let archive = try makeTrialArchive(base)
        let receipt = try PhotoFolderOrganizer.applyTracked(plan,actions:actions,session:OrganizationSession(roots:plan.roots),
            disposition:.folder,store:store,archive:archive)
        let sourceProtection = try offlineOrigin(target.appendingPathComponent("album"),base:base)
        let pending = try PhotoFolderOrganizer.restoreTracked(receipt,store:store,protectedIdentities:[sourceProtection])
        XCTAssertEqual(pending.entries.first?.state,.waiting)
        let protectedExport = export.appendingPathComponent(receipt.id.uuidString)
        try fm.createDirectory(at:protectedExport,withIntermediateDirectories:true)
        let protections = [sourceProtection,try offlineOrigin(protectedExport,base:base)]
        let blocked = try PhotoFolderOrganizer.restoreTracked(pending,store:store,recoveryFolder:export,protectedIdentities:protections)
        XCTAssertEqual(blocked.entries.first?.state,.conflict)
        XCTAssertTrue(try fm.contentsOfDirectory(atPath:protectedExport.path).isEmpty)
        let safe = base.appendingPathComponent("safe-export")
        try fm.createDirectory(at:safe,withIntermediateDirectories:false)
        let result = try PhotoFolderOrganizer.restoreTracked(blocked,store:store,recoveryFolder:safe,protectedIdentities:protections)
        XCTAssertEqual(result.entries.first?.state,.copied)
        XCTAssertFalse(fm.fileExists(atPath:photo.path))
        let copy = try XCTUnwrap(result.entries.first?.restoredResult)
        XCTAssertEqual(try Data(contentsOf:safe.appendingPathComponent(copy.path)),shared)
        XCTAssertEqual(try Data(contentsOf:archive.appendingPathComponent(receipt.entries[0].destination)),shared)
    }
}
