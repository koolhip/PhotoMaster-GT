import Foundation
import PhotoMasterLocalization
import XCTest
@testable import PhotoMasterApp

final class OrganizationUndoPublicationTests:XCTestCase {
    private func fixture(_ body:(URL,URL,URL,OrganizationSessionStore,OrganizationOperationReceipt)throws->Void) throws {
        let base=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:base) }
        let o=base.appendingPathComponent("O"),t=base.appendingPathComponent("T")
        for root in [o,t] { try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true) }
        let sourceURL=t.appendingPathComponent("copy.jpg")
        try Data([1,2,3]).write(to:sourceURL)
        let source=try OrganizationRoot(t).snapshot("copy.jpg",root:1),session=try OrganizationSession(roots:[o,t])
        let batch=try OrganizationRoot(o).prepareManagedBatch(),destination=batch+"/copy.jpg",holding=".photomaster-holding-fixture"
        try FileManager.default.moveItem(at:sourceURL,to:t.appendingPathComponent(holding))
        try FileManager.default.copyItem(at:t.appendingPathComponent(holding),to:o.appendingPathComponent(destination))
        var entry=OrganizationOperationEntry(id:"move:"+source.id,kind:.moved,source:source,destination:destination)
        entry.holdingPath=holding; entry.state = .running
        entry.result=try OrganizationRoot(o).snapshot(destination,root:0)
        var receipt=OrganizationOperationReceipt(id:UUID(),sessionID:session.id,roots:[o,t],rootIDs:session.rootIDs,volumeIDs:session.volumeIDs,disposition:.folder)
        receipt.entries=[entry]; receipt.batch=batch
        let store=try OrganizationSessionStore(directory:base.appendingPathComponent("support")); try store.saveReceipt(receipt)
        try body(base,o,t,store,receipt)
    }
    func testUndoRemovesOnlyOwnedPublishedCopyBeforeReportingRestored() throws {
        try fixture { _,o,t,store,receipt in
            let result=try PhotoFolderOrganizer.restoreTracked(receipt,store:store)
            XCTAssertEqual(result.entries.first?.state,.restored); XCTAssertEqual(result.failed,0)
            XCTAssertEqual(try Data(contentsOf:t.appendingPathComponent("copy.jpg")),Data([1,2,3]))
            XCTAssertFalse(FileManager.default.fileExists(atPath:o.appendingPathComponent(receipt.entries[0].destination).path))
        }
    }
    func testUndoPreservesReplacementAsConflictAndCanRetry() throws {
        try fixture { base,o,t,store,receipt in
            let published=o.appendingPathComponent(receipt.entries[0].destination)
            try FileManager.default.moveItem(at:published,to:base.appendingPathComponent("owned-copy-moved-away.jpg"))
            try Data([99]).write(to:published)
            let conflict=try PhotoFolderOrganizer.restoreTracked(receipt,store:store)
            XCTAssertEqual(conflict.entries.first?.state,.conflict); XCTAssertEqual(conflict.failed,1)
            XCTAssertEqual(try Data(contentsOf:published),Data([99]))
            XCTAssertEqual(try Data(contentsOf:t.appendingPathComponent("copy.jpg")),Data([1,2,3]))
            try FileManager.default.removeItem(at:published)
            let retry=try PhotoFolderOrganizer.restoreTracked(conflict,store:store)
            XCTAssertEqual(retry.entries.first?.state,.restored); XCTAssertEqual(retry.failed,0)
        }
    }
    func testInterruptedUndoReconcilesPublishedCopyAfterOriginalRename() throws {
        try fixture { _,o,t,store,original in
            var receipt=original
            receipt.entries[0].state = .restoring
            receipt.entries[0].restoredResult=receipt.entries[0].source
            try store.saveReceipt(receipt)
            try FileManager.default.moveItem(at:t.appendingPathComponent(try XCTUnwrap(receipt.entries[0].holdingPath)),to:t.appendingPathComponent("copy.jpg"))
            let result=try PhotoFolderOrganizer.restoreTracked(receipt,store:store)
            XCTAssertEqual(result.entries.first?.state,.restored)
            XCTAssertEqual(try Data(contentsOf:t.appendingPathComponent("copy.jpg")),Data([1,2,3]))
            XCTAssertFalse(FileManager.default.fileExists(atPath:o.appendingPathComponent(receipt.entries[0].destination).path))
        }
    }
}
