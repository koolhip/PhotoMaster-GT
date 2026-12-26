import XCTest
import CryptoKit
@testable import PhotoMasterApp

final class ExternalSSDTrialTests:XCTestCase {
    private struct Expected:Decodable { let sha256:String;let bytes:Int }
    func testDisposableImageOrganizerMoveAndRestoreOnExternalSSD() throws {
        let env=ProcessInfo.processInfo.environment
        guard let trial=env["PM_EXTERNAL_SSD_TRIAL"] ?? env["PM_EXTERNAL_SSD_500_TRIAL"],
              let manifest=env["PM_EXTERNAL_SSD_MANIFEST"] ?? env["PM_EXTERNAL_SSD_500_MANIFEST"],
              let report=env["PM_EXTERNAL_SSD_RESULT"] ?? env["PM_EXTERNAL_SSD_500_RESULT"] else {
            throw XCTSkip("Opt-in generated external SSD fixture; never use personal photos")
        }
        let truth=try JSONDecoder().decode([String:Expected].self,from:Data(contentsOf:URL(fileURLWithPath:manifest)))
        let count=truth.count,copies=count/5,survivors=count-copies
        guard [500,50_000].contains(count) else { return XCTFail("Use a supported generated fixture size") }
        let root=URL(fileURLWithPath:trial).standardizedFileURL
        guard root.path.hasPrefix("/Volumes/"),root.lastPathComponent.hasPrefix("PhotoMaster-Test-\(count)-"),
              root.resolvingSymlinksInPath() == root else { return XCTFail("Use this trial's generated external root") }
        let source=root.appendingPathComponent("랜덤 이미지 \(count)")
        let work=root.appendingPathComponent("organizer-mutable-"+UUID().uuidString)
        let support=root.appendingPathComponent("organizer-state-"+UUID().uuidString)
        for relative in truth.keys {
            guard !relative.hasPrefix("/"),!relative.split(separator:"/").contains("..") else { return XCTFail("Invalid fixture path") }
        }
        func verify(_ directory:URL) throws {
            for (relative,expected) in truth {
                let data=try Data(contentsOf:directory.appendingPathComponent(relative))
                XCTAssertEqual(data.count,expected.bytes,relative)
                XCTAssertEqual(SHA256.hash(data:data).map { String(format:"%02x",$0) }.joined(),expected.sha256,relative)
            }
        }
        try verify(source)
        XCTAssertFalse(FileManager.default.fileExists(atPath:work.path))
        try FileManager.default.copyItem(at:source,to:work)
        let reference = root.appendingPathComponent("organizer-reference-"+UUID().uuidString)
        let archive = root.appendingPathComponent("organizer-archive-"+UUID().uuidString)
        for folder in [reference,archive] {
            try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
        }
        let started=ProcessInfo.processInfo.systemUptime
        let plan=try PhotoFolderOrganizer.scan(roots:[reference,work])
        XCTAssertEqual(plan.files.count,count);XCTAssertEqual(plan.duplicateCount,copies);XCTAssertTrue(plan.issues.isEmpty)
        let review=Set(plan.duplicateGroups.map(\.id))
        let actions=try plan.actions(keepers:[:],selectedGroups:review,selectedCandidates:[])
        XCTAssertEqual(actions.duplicates.count,copies);XCTAssertEqual(actions.survivors.count,survivors)
        let session=try OrganizationSession(roots:[reference,work]),store=try OrganizationSessionStore(directory:support)
        try store.save(session)
        let receipt=try PhotoFolderOrganizer.applyTracked(plan,actions:actions,session:session,disposition:.folder,store:store,archive:archive)
        XCTAssertEqual(receipt.moved,copies);XCTAssertEqual(receipt.failed,0);XCTAssertEqual(receipt.imports,0)
        let afterMove=try PhotoFolderOrganizer.scan(roots:[reference,work])
        XCTAssertEqual(afterMove.files.count,survivors);XCTAssertEqual(afterMove.duplicateCount,0)
        let restored=try PhotoFolderOrganizer.restoreTracked(receipt,store:store)
        XCTAssertEqual(restored.failed,0);XCTAssertEqual(restored.entries.filter { $0.state == .restored }.count,copies)
        try verify(work);try verify(source)
        let afterRestore=try PhotoFolderOrganizer.scan(roots:[reference,work])
        XCTAssertEqual(afterRestore.files.count,count);XCTAssertEqual(afterRestore.duplicateCount,copies)
        let result:[String:Any]=["scope":"disposable copied fixture on physical external SSD; original \(count) images retained",
            "working_copy":work.path,"state":support.path,"source_files":count,"exact_copies_moved":receipt.moved,
            "active_files_after_move":afterMove.files.count,"copies_restored":restored.entries.filter { $0.state == .restored }.count,
            "active_files_after_restore":afterRestore.files.count,"source_and_working_bytes_match":true,
            "seconds":ProcessInfo.processInfo.systemUptime-started]
        try JSONSerialization.data(withJSONObject:result,options:[.sortedKeys,.prettyPrinted]).write(to:URL(fileURLWithPath:report),options:.withoutOverwriting)
    }
}
