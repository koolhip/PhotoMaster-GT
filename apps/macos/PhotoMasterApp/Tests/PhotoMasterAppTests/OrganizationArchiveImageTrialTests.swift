import Foundation
import Darwin
import XCTest
@testable import PhotoMasterApp

/// Run only from qa/trials/archive_image.py. The harness owns the image and
/// remounts it between fresh XCTest processes to exercise persisted receipts.
final class OrganizationArchiveImageTrialTests: XCTestCase {
    func testArchiveAndResumeOnDisposableAPFSImage() throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["PM_ARCHIVE_TRIAL"], let phase = env["PM_ARCHIVE_PHASE"] else {
            throw XCTSkip("Opt-in isolated APFS image trial")
        }
        let lab = URL(fileURLWithPath:path,isDirectory:true)
        let mount = lab.appendingPathComponent("mounted",isDirectory:true)
        let locations = [lab.appendingPathComponent("O",isDirectory:true),
                     lab.appendingPathComponent("A",isDirectory:true),
                     mount.appendingPathComponent("B",isDirectory:true)]
        let archive = lab.appendingPathComponent("archive",isDirectory:true)
        let state = lab.appendingPathComponent(phase == "readback" ? "readback" : "state",isDirectory:true)
        let fm = FileManager.default
        // Foundation may spell /private/tmp as /tmp. Check each physical
        // component without following links before using canonical URL keys.
        func safeDirectory(_ url: URL) -> Bool {
            var info = stat()
            if lstat(url.path, &info) != 0 { return errno == ENOENT }
            return info.st_mode & S_IFMT == S_IFDIR && (info.st_uid == getuid() || url == mount || url == locations[2])
        }
        guard lab.path.range(of:"^/private/tmp/pm-personal[.][A-Za-z0-9]{6,16}/archive-lab$",options:.regularExpression) != nil,
              ["apply","partial","resume","readback"].contains(phase),
              ([lab.deletingLastPathComponent(), lab, archive, state, mount] + locations).allSatisfy(safeDirectory) else {
            return XCTFail("Only disposable image fixtures are allowed")
        }
        // Canonicalize the always-connected parent once. Resolving the full
        // path of a missing B can turn /tmp back into /private/tmp.
        let stableParent = lab.standardizedFileURL.resolvingSymlinksInPath()
        let roots = ["O", "A", "mounted/B"].map { stableParent.appendingPathComponent($0,isDirectory:true) }
        let volume = try XCTUnwrap(env["PM_ARCHIVE_VOLUME"])
        if phase == "partial" || phase == "readback" {
            guard !fm.fileExists(atPath:roots[2].path) else { return XCTFail("B should be disconnected") }
        } else {
            let info = try mount.resourceValues(forKeys:[.volumeUUIDStringKey,.volumeNameKey])
            guard info.volumeUUIDString?.uppercased() == volume.uppercased(), info.volumeName == env["PM_ARCHIVE_LABEL"],
                  try OrganizationRoot(roots[2]).identity.device != OrganizationRoot(archive).identity.device else {
                return XCTFail("B must be the test image on a distinct volume")
            }
        }
        let manifest = try JSONDecoder().decode([String:String].self,from:Data(contentsOf:lab.appendingPathComponent("truth.json")))
        guard manifest.count == 500, manifest.keys.allSatisfy({ $0.range(of:"^[OAB]/[0-9]{3}\\.png$",options:.regularExpression) != nil }) else {
            return XCTFail("Unexpected image manifest")
        }
        let store = try OrganizationSessionStore(directory:state)
        let receipt: OrganizationOperationReceipt
        switch phase {
        case "readback":
            // The absent disk has no current identity. Both spellings must
            // locate the same completed operation without replaying it.
            let canonical = try XCTUnwrap(store.latestReceipt(roots:roots))
            let raw = try XCTUnwrap(store.latestReceipt(roots:locations))
            XCTAssertEqual(raw.id,canonical.id)
            XCTAssertEqual(raw.volumeIDs[2]?.uppercased(),volume.uppercased())
            XCTAssertEqual(raw.entries.count,250)
            XCTAssertTrue(raw.entries.allSatisfy { $0.state == .restored })
            XCTAssertFalse(raw.restorable)
            try JSONSerialization.data(withJSONObject:["restored":raw.entries.count]).write(
                to:lab.appendingPathComponent("readback.json"),options:.withoutOverwriting)
            return
        case "apply":
            let plan = try PhotoFolderOrganizer.scan(roots:roots)
            XCTAssertEqual(plan.files.count,500)
            XCTAssertEqual(plan.duplicateGroups.count,150)
            XCTAssertTrue(plan.issues.isEmpty)
            var review = OrganizationReviewState()
            let targetOnly = plan.duplicateGroups.filter { !$0.containsOrigin }
            XCTAssertEqual(targetOnly.count,50)
            review.keepers = Dictionary(uniqueKeysWithValues:targetOnly.map { ($0.id,$0.keeper.id) })
            review.confirmedKeepers = review.keepers
            review.comparisonApprovals = review.keepers
            review.selectedGroups = Set(plan.duplicateGroups.map(\.id))
            let actions = try plan.reviewedActions(review,index:nil,readOnly:[0])
            XCTAssertEqual(actions.duplicateCount,250)
            var session = try OrganizationSession(roots:roots)
            session.review = review
            try store.save(session)
            receipt = try PhotoFolderOrganizer.applyTracked(plan,actions:actions,session:session,disposition:.folder,
                store:store,archive:archive,protectedRoots:[roots[0]],archiveID:OrganizationRoot(archive).identity)
        default:
            let prior = try XCTUnwrap(store.latestReceipt(roots:roots))
            guard prior.archive?.path == archive.path, prior.roots.map(\.path) == roots.map(\.path),
                  prior.volumeIDs[2]?.uppercased() == volume.uppercased() else { return XCTFail("Unexpected recorded volume or roots") }
            receipt = try PhotoFolderOrganizer.restoreTracked(prior,store:store,protectedRoots:[roots[0]])
        }
        let completed = receipt.entries.filter { $0.state == .restored }.count
        let waiting = receipt.entries.filter { $0.state == .waiting }.count
        XCTAssertEqual(receipt.entries.count,250)
        XCTAssertEqual(receipt.failed,0)
        XCTAssertEqual(completed,phase == "apply" ? 0 : (phase == "partial" ? 100 : 250))
        XCTAssertEqual(waiting,phase == "partial" ? 150 : 0)
        XCTAssertEqual(receipt.moved,phase == "apply" ? 250 : 0)
        XCTAssertEqual(receipt.restorable,phase != "resume")
        XCTAssertEqual(archive.path,receipt.archive?.path)
        var evidence: [String:Int] = ["restored":completed,"waiting":waiting,"moved":receipt.moved,
                                      "entries":receipt.entries.count,"failed":receipt.failed]
        for (index,root) in roots.enumerated() where phase != "partial" || index != 2 {
            let expected = manifest.keys.filter { $0.hasPrefix(root.lastPathComponent + "/") }
            let pending = Set(receipt.entries.filter { $0.source.root == index && $0.state != .restored }.map { $0.source.path })
            let files = try fm.contentsOfDirectory(atPath:root.path)
            XCTAssertEqual(Set(files),Set(expected.map { String($0.dropFirst(2)) }).subtracting(pending))
            evidence[root.lastPathComponent] = files.count
        }
        let retained = receipt.entries.filter { $0.state != .restored }
        for item in retained {
            let file = try OrganizationRoot(archive).snapshot(item.destination,root:0)
            XCTAssertEqual(file.digest,item.source.digest)
            XCTAssertEqual(file.inode,item.result?.inode)
        }
        evidence["archive"] = retained.count
        try JSONSerialization.data(withJSONObject:evidence,options:[.sortedKeys]).write(
            to:lab.appendingPathComponent(phase + ".json"),options:.withoutOverwriting)
    }
}
