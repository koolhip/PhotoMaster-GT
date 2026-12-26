import XCTest
@testable import PhotoMasterApp

final class OrganizationFolderRecoveryTests:XCTestCase {
    func testInterruptedFolderTrashCanRecoverWithoutPhotoUndoAndRetryConflicts() throws {
        let base=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:base) }
        let source=base.appendingPathComponent("source"),folder=source.appendingPathComponent("copies")
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        try Data([7]).write(to:folder.appendingPathComponent("arrived.png"))
        let root=try OrganizationRoot(source),snapshot=try root.snapshot("copies/arrived.png",root:0)
        var candidate=try XCTUnwrap(OrganizationEmptyFolders.candidates(duplicates:[snapshot],roots:[root]).first)
        candidate.state = .captured
        let session=try OrganizationSession(roots:[source])
        var receipt=OrganizationOperationReceipt(id:UUID(),sessionID:session.id,roots:[source],rootIDs:session.rootIDs,volumeIDs:session.volumeIDs,disposition:.trash)
        receipt.folderCleanup=[candidate];receipt.finished=true
        let store=try OrganizationSessionStore(directory:base.appendingPathComponent("support"))
        try store.saveReceipt(receipt)
        let captured=source.appendingPathComponent(candidate.capturePath)
        try FileManager.default.createDirectory(at:captured.deletingLastPathComponent(),withIntermediateDirectories:true)
        try FileManager.default.moveItem(at:folder,to:captured)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
        try Data([99]).write(to:folder.appendingPathComponent("replacement.png"))
        XCTAssertFalse(receipt.restorable)
        XCTAssertTrue(receipt.hasPendingFolderRecovery)
        let conflict=try PhotoFolderOrganizer.recoverFoldersTracked(receipt,store:store)
        XCTAssertTrue(conflict.hasPendingFolderRecovery)
        XCTAssertEqual(conflict.folderCleanup?.first?.state,.failed)
        XCTAssertEqual(try Data(contentsOf:captured.appendingPathComponent("arrived.png")),Data([7]))
        XCTAssertEqual(try Data(contentsOf:folder.appendingPathComponent("replacement.png")),Data([99]))
        try FileManager.default.moveItem(at:folder,to:base.appendingPathComponent("replacement-preserved"))
        let saved=try XCTUnwrap(store.latestReceipt(roots:[source]))
        let recovered=try PhotoFolderOrganizer.recoverFoldersTracked(saved,store:store)
        XCTAssertFalse(recovered.hasPendingFolderRecovery)
        XCTAssertEqual(recovered.folderCleanup?.first?.state,.recovered)
        XCTAssertEqual(try Data(contentsOf:folder.appendingPathComponent("arrived.png")),Data([7]))
        XCTAssertFalse(FileManager.default.fileExists(atPath:captured.path))
    }
}
