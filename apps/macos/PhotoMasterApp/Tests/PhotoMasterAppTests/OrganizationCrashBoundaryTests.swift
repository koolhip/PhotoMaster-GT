import Foundation
import XCTest
import Darwin
@testable import PhotoMasterApp

final class OrganizationCrashBoundaryTests:XCTestCase {
    func testAbruptProcessExitDoesNotLoseInputsOrOverwriteRestoreDestinations() throws {
        guard ProcessInfo.processInfo.environment["PM_ORGANIZATION_CRASH_TESTS"] == "1" else { throw XCTSkip("Opt-in process exit injection on disposable copies") }
        for boundary in ["move-copy","move-published-check","restore-copy","restore-published-check"] {
            let base=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at:base) }
            let o=base.appendingPathComponent("O"),t=base.appendingPathComponent("T")
            for root in [o,t] { try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true) }
            let original=Data(repeating:17,count:2*1024*1024),fresh=Data(repeating:29,count:2*1024*1024)
            for root in [o,t] { try original.write(to:root.appendingPathComponent("same.jpg")) }
            try original.write(to:t.appendingPathComponent("second.jpg"))
            try fresh.write(to:t.appendingPathComponent("new.jpg"))
            let child=Process(); child.executableURL=URL(fileURLWithPath:"/usr/bin/xcrun")
            child.arguments=["xctest","-XCTest","PhotoMasterAppTests.OrganizationCrashBoundaryTests/testCrashWorker",Bundle(for:Self.self).bundleURL.path]
            var env=ProcessInfo.processInfo.environment
            env["PM_ORGANIZATION_CRASH_ROOT"]=base.path; env["PM_ORGANIZATION_CRASH_BOUNDARY"]=boundary
            child.environment=env
            let output=Pipe(); child.standardOutput=output; child.standardError=output
            try child.run(); child.waitUntilExit()
            let details=String(data:output.fileHandleForReading.readDataToEndOfFile(),encoding:.utf8) ?? ""
            XCTAssertEqual(child.terminationStatus,77,"\(boundary): \(details)")
            let store=try OrganizationSessionStore(directory:base.appendingPathComponent("support"))
            let receipt=try XCTUnwrap(store.latestReceipt(roots:[o,t]),boundary)
            if receipt.restorable {
                let restored=try PhotoFolderOrganizer.restoreTracked(receipt,store:store)
                XCTAssertEqual(restored.failed,0,boundary)
            }
            XCTAssertEqual(try Data(contentsOf:o.appendingPathComponent("same.jpg")),original,boundary)
            XCTAssertEqual(try Data(contentsOf:t.appendingPathComponent("same.jpg")),original,boundary)
            XCTAssertEqual(try Data(contentsOf:t.appendingPathComponent("second.jpg")),original,boundary)
            XCTAssertEqual(try Data(contentsOf:t.appendingPathComponent("new.jpg")),fresh,boundary)
            XCTAssertFalse(FileManager.default.fileExists(atPath:o.appendingPathComponent("new.jpg").path),boundary)
            let photos=[o,t,base.appendingPathComponent("archive")].flatMap { root in
                (FileManager.default.enumerator(at:root,includingPropertiesForKeys:nil)?.allObjects as? [URL] ?? []).filter { $0.pathExtension == "jpg" }.map { $0.resolvingSymlinksInPath().path }
            }
            let expected=[o.appendingPathComponent("same.jpg"),t.appendingPathComponent("same.jpg"),t.appendingPathComponent("second.jpg"),t.appendingPathComponent("new.jpg")].map { $0.resolvingSymlinksInPath().path }
            XCTAssertEqual(Set(photos),Set(expected),"No published copies may be stranded after successful undo: \(boundary)")
        }
    }
    func testCrashWorker() throws {
        let env=ProcessInfo.processInfo.environment
        guard let path=env["PM_ORGANIZATION_CRASH_ROOT"],let boundary=env["PM_ORGANIZATION_CRASH_BOUNDARY"] else { throw XCTSkip("Isolated child only") }
        let base=URL(fileURLWithPath:path),o=base.appendingPathComponent("O"),t=base.appendingPathComponent("T")
        let store=try OrganizationSessionStore(directory:base.appendingPathComponent("support")),session=try OrganizationSession(roots:[o,t])
        try store.save(session)
        let plan=try PhotoFolderOrganizer.scan(roots:[o,t])
        let actions=try plan.actions(keepers:[:],selectedGroups:Set(plan.duplicateGroups.map(\.id)),selectedCandidates:[])
        let injection:@Sendable(OrganizationScanUpdate)->Void = { update in
            let pieces=boundary.split(separator:"-",maxSplits:1).map(String.init)
            if update.phase.hasPrefix(pieces[0]+"-"),update.phase.hasSuffix("-"+pieces[1]) { _exit(77) }
        }
        let receipt=try PhotoFolderOrganizer.applyTracked(plan,actions:actions,session:session,disposition:.folder,store:store,archive:makeTrialArchive(base),scanProgress:injection)
        if boundary.hasPrefix("restore-") { _ = try PhotoFolderOrganizer.restoreTracked(receipt,store:store,scanProgress:injection) }
        XCTFail("Crash boundary was not reached: \(boundary)")
    }
}
