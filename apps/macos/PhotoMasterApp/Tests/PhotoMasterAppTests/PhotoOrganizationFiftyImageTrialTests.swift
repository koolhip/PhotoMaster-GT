import Foundation
import CryptoKit
import XCTest
@testable import PhotoMasterApp

/// Opt-in reproducible trial: never reads the user's photo folders.
@MainActor
final class PhotoOrganizationFiftyImageTrialTests: XCTestCase {
    struct Truth: Decodable {
        struct File: Decodable { let root: String; let path: String; let lineage: Int; let kind: String; let sha256: String }
        let input_images: Int
        let files: [File]
    }
    func testFiftySyntheticImagesThroughActualAppModel() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let input = env["PM_ORGANIZER_50_TRIAL"], let cli = env["PM_CLI_EXECUTABLE"], let helper = env["PM_COMPARISON_HELPER"] else {
            throw XCTSkip("Opt-in 50-image trial directory and final bundle CLI/helper required")
        }
        let trial = URL(fileURLWithPath:input)
        let truth = try JSONDecoder().decode(Truth.self,from:Data(contentsOf:trial.appendingPathComponent("truth.json")))
        XCTAssertEqual(truth.input_images,50); XCTAssertEqual(truth.files.count,50)
        let run = trial.appendingPathComponent("run-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at:run,withIntermediateDirectories:false)
        let o = run.appendingPathComponent("O"), t = run.appendingPathComponent("T")
        try FileManager.default.copyItem(at:trial.appendingPathComponent("O"),to:o)
        try FileManager.default.copyItem(at:trial.appendingPathComponent("T"),to:t)
        // Copies inherit source birth dates on macOS. Give synthetic originals and
        // their later copies distinct ages before testing the oldest-file policy.
        for entry in truth.files {
            let isCopy = entry.kind.contains("exact-copy")
            let date = Date(timeIntervalSince1970: isCopy ? 1_735_689_600 : 1_577_836_800)
            let file = (entry.root == "O" ? o : t).appendingPathComponent(entry.path)
            try FileManager.default.setAttributes([.creationDate:date,.modificationDate:date],ofItemAtPath:file.path)
        }
        let suite = "PhotoMaster.fifty.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName:suite)); defer { defaults.removePersistentDomain(forName:suite) }
        var choices = [o,t]
        let model = PhotoMasterModel(directoryBookmarks:DirectoryBookmarkStore(defaults:defaults),
            engineFactory:{EngineRunner(executableURL:URL(fileURLWithPath:cli))},
            supportDirectoryProvider:{run.appendingPathComponent("support")},directoryChooser:{choices.removeFirst()},
            comparisonHelperURL:URL(fileURLWithPath:helper))
        model.chooseComparisonFolder(0); model.chooseComparisonFolder(1)
        let archive = run.appendingPathComponent("archive")
        try FileManager.default.createDirectory(at:archive,withIntermediateDirectories:false)
        try model.organization.setArchive(archive)
        let started = Date()
        await model.scanOrganization()
        XCTAssertTrue(model.organizationPlan?.candidates.isEmpty == true)
        await model.analyzeOrganizationVisual()
        let scanSeconds = Date().timeIntervalSince(started)
        let plan = try XCTUnwrap(model.organizationPlan,model.organizationMessage)
        XCTAssertEqual(plan.files.count,50); XCTAssertEqual(plan.duplicateCount,12)
        XCTAssertTrue(model.organizationSelectedCandidates.isEmpty)
        let byID = Dictionary(uniqueKeysWithValues:truth.files.map { ("\($0.root == "O" ? 0 : 1):\($0.path)",$0) })
        XCTAssertEqual(model.organizationActions?.duplicateCount,5)
        for group in plan.duplicateGroups where !group.containsOrigin {
            model.organization.updateExactKeeper(group.id,keeper:group.keeper.id)
            model.organization.updateExactGroup(group.id,selected:true)
        }
        var found: [String] = []
        var missing: [String] = []
        for variant in truth.files.filter({$0.kind == "rotated-resized-recompressed"}) {
            if let candidate = plan.candidates.first(where:{
                $0.duplicate.id == "1:\(variant.path)" && byID[$0.keeper.id]?.lineage == variant.lineage && $0.keeper.root == 0
            }) {
                model.organizationSelectedCandidates.insert(candidate.id)
                found.append(variant.path)
            } else { missing.append(variant.path) }
        }
        // Approve only known variants from fixture truth. Edited controls stay unapproved.
        let reviewedActions = try XCTUnwrap(model.organizationActions)
        XCTAssertEqual(reviewedActions.duplicates.count,7+found.count)
        XCTAssertFalse(reviewedActions.duplicates.contains { byID[$0.id]?.kind == "local-edit-control" })
        let candidateRows = plan.candidates.map { candidate -> [String:Any] in
            ["keeper":candidate.keeper.label,"duplicate":candidate.duplicate.label,"reason":candidate.reason,
             "same_lineage":byID[candidate.keeper.id]?.lineage == byID[candidate.duplicate.id]?.lineage,
             "approved_from_fixture_truth":model.organizationSelectedCandidates.contains(candidate.id)]
        }
        let applyStarted = Date()
        await model.applyOrganization(.folder)
        let applySeconds = Date().timeIntervalSince(applyStarted)
        XCTAssertNil(model.organizationPlan)
        XCTAssertEqual(model.organization.receipt?.moved,reviewedActions.duplicates.count)
        let after = try PhotoFolderOrganizer.scan(roots:[o,t])
        XCTAssertEqual(after.files.filter {$0.root == 0}.count,25)
        XCTAssertEqual(after.files.filter {$0.root == 1}.count,18-found.count)
        let receipt=try XCTUnwrap(model.organization.receipt)
        let batch=archive.appendingPathComponent(try XCTUnwrap(receipt.batch))
        XCTAssertEqual(receipt.entries.filter { $0.kind == .moved && $0.state == .completed }.count,7+found.count)
        var verified = 0
        for entry in truth.files {
            let original = (entry.root == "O" ? o : t).appendingPathComponent(entry.path)
            let moved = batch.appendingPathComponent(entry.root).appendingPathComponent(entry.path)
            let location = FileManager.default.fileExists(atPath:original.path) ? original : moved
            let data = try Data(contentsOf:location)
            XCTAssertEqual(SHA256.hash(data:data).map {String(format:"%02x",$0)}.joined(),entry.sha256,entry.path)
            verified += 1
            if entry.kind == "original" || entry.kind == "new-original" || entry.kind == "local-edit-control" {
                XCTAssertTrue(FileManager.default.fileExists(atPath:original.path),"Must retain \(entry.root)/\(entry.path)")
            }
        }
        let result: [String:Any] = ["input_images":50,"O_before":25,"T_before":25,
            "exact_extra_copies":plan.duplicateCount,"candidate_pairs":plan.candidates.count,
            "known_variants_found":found.sorted(),"known_variants_missing":missing.sorted(),
            "imported_to_O":0,"moved_duplicates":reviewedActions.duplicates.count,
            "O_after_excluding_duplicate_folder":after.files.filter {$0.root == 0}.count,
            "T_after":after.files.filter {$0.root == 1}.count,"original_input_checksums_verified":verified,
            "edited_controls_preserved":3,"scan_seconds":scanSeconds,"apply_seconds":applySeconds,
            "run_directory":run.path,"duplicate_batch":batch.path,"model_message":model.organizationMessage,
            "candidate_details":candidateRows,"uses_synthetic_images_only":true]
        try JSONSerialization.data(withJSONObject:result,options:[.prettyPrinted,.sortedKeys]).write(to:trial.appendingPathComponent("result.json"))
    }
}
