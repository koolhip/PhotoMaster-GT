import Darwin
import Foundation
import PhotoMasterLocalization
@testable import PhotoMasterApp

// Build 5 behavior is only available to tests that create legacy fixtures.
extension PhotoFolderOrganizer {
    /// Failed/partial operations always consume the plan and require a new scan.
    static func apply(_ plan: PhotoOrganizationPlan, actions: OrganizationActions,
                      disposition: DuplicateDisposition, trash: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }, progress: @Sendable (Int, Int) -> Void) throws -> String {
        let roots = try plan.roots.map { try OrganizationRoot($0) }
        _ = try validatedKeepers(plan, actions: actions)
        try validate(plan, handles: roots)
        let total = disposition == .keep ? 0 : actions.duplicates.count
        var done = 0
        var preserved: [String: OrganizationFile] = [:]
        for survivor in actions.survivors {
            try Task.checkCancellation()
            try roots[survivor.root].verify(survivor)
            preserved[survivor.id] = survivor
        }
        guard disposition != .keep, !actions.duplicates.isEmpty else { return AppL10n.text("duplicates.unchanged", source: "사진을 변경하지 않았습니다.") }
        // Keep recovery paths with each batch, including on cancellation/error.
        let operationDirectory = "\(duplicateDirectory)/\(UUID().uuidString)"
        let batch = disposition == .trash ? "\(operationDirectory)/\(trashDirectoryName)" : operationDirectory
        try roots[0].prepareDuplicateFolder()
        let journalPath = AppL10n.text("p7a7e2176eb0b", source: "\(batch)/원래위치.jsonl")
        let journalFD = try roots[0].create(journalPath)
        let journal = FileHandle(fileDescriptor: journalFD, closeOnDealloc: true)
        for duplicate in actions.duplicates {
            try Task.checkCancellation()
            guard let witness = actions.witnesses[duplicate.id], let keeper = preserved[witness.id] else {
                throw OrganizationError.message(AppL10n.text("p20b4c9f9892a", source: "처리 목록을 다시 확인하세요."))
            }
            try roots[keeper.root].verify(keeper, afterRename: true)
            let record = try JSONSerialization.data(withJSONObject: ["source": plan.roots[duplicate.root].path,
                "path": duplicate.path, "sha256": duplicate.digest,
                "destination": "\(rootLabel(duplicate.root))/\(duplicate.path)"])
            try journal.write(contentsOf: record + Data([10])); try journal.synchronize()
            try roots[duplicate.root].move(duplicate, to: roots[0], relative: "\(batch)/\(rootLabel(duplicate.root))/\(duplicate.path)")
            done += 1; progress(done, total)
        }
        try journal.close()
        for keeper in preserved.values { try roots[keeper.root].verify(keeper, afterRename: true) }
        if disposition == .trash {
            try roots[0].check()
            let batchURL = plan.roots[0].appendingPathComponent(batch)
            // macOS Trash preserves this batch and its recovery-path journal.
            try trash(batchURL)
            // Remove only empty staging after Trash accepts the readable folder.
            // Leave partial batches and recovery journals intact on failure.
            if let (parent, name) = try? roots[0].parent(operationDirectory) {
                _ = unlinkat(parent, name, AT_REMOVEDIR)
                Darwin.close(parent)
            }
            return AppL10n.text("duplicates.completed", source: "중복 사본 \(actions.duplicates.count)개를 정리했습니다.")
        }
        return AppL10n.text("duplicates.completed", source: "중복 사본 \(actions.duplicates.count)개를 정리했습니다.")
    }

}
