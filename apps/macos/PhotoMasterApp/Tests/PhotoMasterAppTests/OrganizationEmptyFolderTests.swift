import XCTest
@testable import PhotoMasterApp

final class OrganizationEmptyFolderTests:XCTestCase {
    func testTrashFailureRestoresDirectoryAndRetainsItsOriginalName() throws {
        let base=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:base) }
        let directory=base.appendingPathComponent("parent/duplicates")
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        let photo=directory.appendingPathComponent("copy.png"); try Data([1]).write(to:photo)
        let root=try OrganizationRoot(base),file=try root.snapshot("parent/duplicates/copy.png",root:0)
        let candidate=try XCTUnwrap(OrganizationEmptyFolders.candidates(duplicates:[file],roots:[root]).first)
        try FileManager.default.removeItem(at:photo)
        XCTAssertThrowsError(try OrganizationEmptyFolders.trash(candidate,root:root,trash:{ url in
            XCTAssertEqual(url.lastPathComponent,"duplicates")
            throw CocoaError(.fileWriteNoPermission)
        }))
        XCTAssertTrue(FileManager.default.fileExists(atPath:directory.path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath:base.path),["parent"])
    }
    func testCapturedDirectoryRecoveryPreservesFilesAndRefusesOverwrite() throws {
        let base=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:base) }
        let directory=base.appendingPathComponent("parent/duplicates")
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        try Data([7]).write(to:directory.appendingPathComponent("arrived.png"))
        let root=try OrganizationRoot(base),file=try root.snapshot("parent/duplicates/arrived.png",root:0)
        let candidate=try XCTUnwrap(OrganizationEmptyFolders.candidates(duplicates:[file],roots:[root]).first)
        let held=base.appendingPathComponent(candidate.capturePath)
        try FileManager.default.createDirectory(at:held.deletingLastPathComponent(),withIntermediateDirectories:true)
        try FileManager.default.moveItem(at:directory,to:held)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:false)
        try Data([99]).write(to:directory.appendingPathComponent("replacement.png"))
        XCTAssertThrowsError(try OrganizationEmptyFolders.recover(candidate,root:root))
        XCTAssertEqual(try Data(contentsOf:held.appendingPathComponent("arrived.png")),Data([7]))
        XCTAssertEqual(try Data(contentsOf:directory.appendingPathComponent("replacement.png")),Data([99]))
        try FileManager.default.moveItem(at:directory,to:base.appendingPathComponent("replacement-kept"))
        try OrganizationEmptyFolders.recover(candidate,root:root)
        XCTAssertEqual(try Data(contentsOf:directory.appendingPathComponent("arrived.png")),Data([7]))
    }
    private func trial(enabled:Bool,extra:String?=nil,afterMove:(@Sendable (URL)throws->Void)?=nil) throws -> (Int,Int) {
        let base=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:base) }
        let o=base.appendingPathComponent("O"),t=base.appendingPathComponent("T"),nested=t.appendingPathComponent("all-copies/child")
        try FileManager.default.createDirectory(at:o,withIntermediateDirectories:true)
        try FileManager.default.createDirectory(at:nested,withIntermediateDirectories:true)
        try FileManager.default.createDirectory(at:t.appendingPathComponent("previously-empty"),withIntermediateDirectories:true)
        try Data([1,2,3]).write(to:o.appendingPathComponent("keeper.png"))
        try Data([1,2,3]).write(to:nested.appendingPathComponent("copy.png"))
        if let extra { try Data([99]).write(to:nested.appendingPathComponent(extra)) }
        let plan=try PhotoFolderOrganizer.scan(roots:[o,t])
        let actions=try plan.actions(keepers:[:],selectedGroups:Set(plan.duplicateGroups.map(\.id)),selectedCandidates:[])
        let store=try OrganizationSessionStore(directory:base.appendingPathComponent("support"))
        let trash=base.appendingPathComponent("trash"); try FileManager.default.createDirectory(at:trash,withIntermediateDirectories:true)
        var trashed=0
        let result=try PhotoFolderOrganizer.applyTracked(plan,actions:actions,session:OrganizationSession(roots:[o,t]),disposition:.folder,store:store,archive:makeTrialArchive(base),trashEmptyFolders:enabled,trash:{ url in
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath:url.path),[],"Only actually empty directories reach Trash")
            let destination=trash.appendingPathComponent(UUID().uuidString)
            try FileManager.default.moveItem(at:url,to:destination); trashed+=1; return destination
        },progress:{done,_ in if done == 1 { try! afterMove?(nested) } })
        XCTAssertEqual(result.moved,1)
        XCTAssertEqual(try Data(contentsOf:o.appendingPathComponent("keeper.png")),Data([1,2,3]))
        XCTAssertTrue(FileManager.default.fileExists(atPath:t.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath:t.appendingPathComponent("previously-empty").path))
        if let extra { XCTAssertEqual(try Data(contentsOf:nested.appendingPathComponent(extra)),Data([99])) }
        // Undo must refuse a newly introduced symlink. Remove only the link
        // installed by this test and restore the owned directory before retry.
        if (try? nested.resourceValues(forKeys:[.isSymbolicLinkKey]).isSymbolicLink) == true {
            let blocked=try PhotoFolderOrganizer.restoreTracked(result,store:store)
            XCTAssertEqual(blocked.failed,1)
            try FileManager.default.removeItem(at:nested)
            try FileManager.default.moveItem(at:nested.deletingLastPathComponent().appendingPathComponent("old-child"),to:nested)
        }
        let restored=try PhotoFolderOrganizer.restoreTracked(result,store:store)
        XCTAssertEqual(restored.failed,0)
        XCTAssertEqual(try Data(contentsOf:nested.appendingPathComponent("copy.png")),Data([1,2,3]))
        return (trashed,result.folderCleanup?.filter{$0.state == .trashed}.count ?? 0)
    }
    func testExplicitOptInTrashesOnlyNewlyEmptyAncestorsAndUndoRecreatesParents() throws {
        let result=try trial(enabled:true)
        XCTAssertEqual(result.0,2); XCTAssertEqual(result.1,2)
    }
    func testDefaultOffLeavesEmptyDirectories() throws { XCTAssertEqual(try trial(enabled:false).0,0) }
    func testHiddenFileOrUnselectedPhotoPreventsFolderTrash() throws {
        for extra in [".DS_Store","unique.png"] { XCTAssertEqual(try trial(enabled:true,extra:extra).0,0) }
    }
    func testNewFileArrivingAfterPhotoMoveIsNotTrashed() throws {
        XCTAssertEqual(try trial(enabled:true,afterMove:{ try Data([7]).write(to:$0.appendingPathComponent("arrived.png")) }).0,0)
    }
    func testReplacementDirectoryIsNotTrashed() throws {
        XCTAssertEqual(try trial(enabled:true,afterMove:{ path in
            try FileManager.default.moveItem(at:path,to:path.deletingLastPathComponent().appendingPathComponent("old-child"))
            try FileManager.default.createDirectory(at:path,withIntermediateDirectories:false)
        }).0,0)
    }
    func testSymlinkReplacementIsNeverFollowed() throws {
        XCTAssertEqual(try trial(enabled:true,afterMove:{ path in
            try FileManager.default.moveItem(at:path,to:path.deletingLastPathComponent().appendingPathComponent("old-child"))
            try FileManager.default.createSymbolicLink(at:path,withDestinationURL:path.deletingLastPathComponent().appendingPathComponent("old-child"))
        }).0,0)
    }
}
