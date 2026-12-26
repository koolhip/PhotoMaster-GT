import XCTest
import CryptoKit
@testable import PhotoMasterApp

@MainActor final class ExpandedPhotoTrialTests:XCTestCase {
    struct Oracle:Decodable { let files:[String:String]; let counts:[Int]; let exactCopies:Int }
    func testExpandedUserFixtureThroughModelMoveAndUndo() async throws {
        guard let path=ProcessInfo.processInfo.environment["PM_EXPANDED_PHOTO_TRIAL"] else { throw XCTSkip("Opt-in owned expanded fixture copy") }
        let base=URL(fileURLWithPath:path),o=base.appendingPathComponent("O"),t=base.appendingPathComponent("T")
        let oracle=try JSONDecoder().decode(Oracle.self,from:Data(contentsOf:base.appendingPathComponent("oracle.json")))
        let defaults=try XCTUnwrap(UserDefaults(suiteName:"expanded-\(UUID())")); var choices=[o,t]
        let model=PhotoMasterModel(directoryBookmarks:.init(defaults:defaults),supportDirectoryProvider:{base.appendingPathComponent("support")},directoryChooser:{choices.removeFirst()})
        model.chooseComparisonFolder(0); model.chooseComparisonFolder(1)
        let started=Date()
        await model.scanOrganization()
        let plan=try XCTUnwrap(model.organizationPlan,model.organizationMessage)
        XCTAssertEqual(model.organization.scannedFileCounts,oracle.counts)
        XCTAssertEqual(plan.duplicateCount,oracle.exactCopies)
        // Explicitly retain a real T photo even when identical O copies exist.
        let cross=try XCTUnwrap(plan.duplicateGroups.first { Set($0.files.map(\.root)).count == 2 })
        let target=try XCTUnwrap(cross.files.first{$0.root == 1})
        let archive = base.appendingPathComponent("archive")
        try FileManager.default.createDirectory(at:archive,withIntermediateDirectories:false)
        try model.organization.setArchive(archive)
        model.organization.updateRetainedCopy(target,retained:true)
        let expected = plan.duplicateGroups.filter(\.containsOrigin).flatMap(\.files).filter { $0.root != 0 && $0.id != target.id }.count
        await model.applyOrganization(.folder,trashEmptyFolders:true)
        let receipt=try XCTUnwrap(model.organization.receipt,model.organizationMessage)
        XCTAssertEqual(receipt.moved,expected); XCTAssertEqual(receipt.imports,0); XCTAssertEqual(receipt.failed,0)
        XCTAssertEqual(try Data(contentsOf:t.appendingPathComponent(target.path)).sha256,target.digest)
        let after=try PhotoFolderOrganizer.scan(roots:[o,t])
        XCTAssertEqual(after.files.count,oracle.files.count-expected)
        XCTAssertEqual(after.duplicateCount,oracle.exactCopies-expected)
        await model.restoreOrganizationCopies()
        XCTAssertEqual(model.organization.receipt?.failed,0)
        for (key,hash) in oracle.files {
            XCTAssertEqual(try Data(contentsOf:base.appendingPathComponent(key)).sha256,hash,key)
        }
        let restored=try PhotoFolderOrganizer.scan(roots:[o,t])
        XCTAssertEqual(restored.files.count,oracle.files.count)
        let report:[String:Any]=["input_counts":oracle.counts,"exact_copies":oracle.exactCopies,"moved":receipt.moved,"restored_hashes":oracle.files.count,"kept_after_cleanup":after.files.count,"empty_folders_trashed":receipt.folderCleanup?.filter{$0.state == .trashed}.count ?? 0,"folder_errors":receipt.folderCleanup?.filter{$0.state == .failed}.count ?? 0,"seconds":Date().timeIntervalSince(started)]
        try JSONSerialization.data(withJSONObject:report,options:[.prettyPrinted,.sortedKeys]).write(to:base.appendingPathComponent("result.json"))
    }
}

private extension Data {
    var sha256:String { SHA256.hash(data:self).map{String(format:"%02x",$0)}.joined() }
}
