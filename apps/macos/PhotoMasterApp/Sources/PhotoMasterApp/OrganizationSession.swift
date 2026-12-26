import Foundation

struct OrganizationIssue: Codable, Sendable, Identifiable {
    enum Kind: String, Codable, Sendable { case readFailed, visualUnsupported, previewFailed, searchLimited, accessRequired }
    let root: Int
    let path: String
    let kind: Kind
    let detail: String
    var stage: String = "hashing"
    var retryable: Bool = true
    var id: String { "\(root):\(path):\(kind.rawValue)" }
    var label: String { "\(PhotoFolderOrganizer.rootLabel(root)) / \(path)" }
    var displayLabel: String { "\(root == 0 ? OrganizationInputLanguage.current[.reference] : OrganizationInputLanguage.current[.comparison])\(root > 1 ? " \(root)" : "") / \(path)" }
}

struct OrganizationReviewState: Codable, Sendable, Equatable {
    var keepers: [String: String] = [:]
    var selectedGroups: Set<String> = []
    var selectedCandidates: Set<String> = []
    var candidateKeepers: [String: String] = [:]
    // A missing field in a legacy session cannot authorize target-only moves.
    var confirmedKeepers: [String: String]?
    var comparisonApprovals: [String: String]?
    var retainedCopies: Set<String>?
}

struct OrganizationSession: Codable, Sendable, Identifiable {
    enum State: String, Codable, Sendable { case scanning, paused, ready, applied, failed }
    let id: UUID
    var roots: [URL]
    var rootIDs: [OrganizationRootID]
    let volumeIDs: [String?]
    var created = Date()
    var phase = "listing"
    var state: State = .scanning
    var review = OrganizationReviewState()
    var protectionRevision: UUID?
    var visualAnalyzed = false
    var issues: [OrganizationIssue] = []
    var plan: PhotoOrganizationPlan?
    init(roots: [URL]) throws {
        id = UUID(); self.roots = roots
        rootIDs = try roots.map { try OrganizationRoot($0).identity }
        volumeIDs = roots.map { try? $0.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString }
    }
    func accepts(_ selected: [URL]) throws -> Bool {
        guard selected.count == roots.count,rootIDs.count == roots.count,volumeIDs.count == roots.count else { return false }
        for i in selected.indices {
            let root = try OrganizationRoot(selected[i])
            let values=try selected[i].resourceValues(forKeys:[.volumeUUIDStringKey,.volumeSupportsPersistentIDsKey])
            let volume=values.volumeUUIDString
            guard let savedVolume = volumeIDs[i], let volume, savedVolume == volume,
                  values.volumeSupportsPersistentIDs == true, root.identity.inode == rootIDs[i].inode else { return false }
        }
        return true
    }
}

typealias OrganizationActionPlan = OrganizationActions

struct OrganizationOperationEntry: Codable, Sendable, Identifiable {
    enum Kind: String, Codable, Sendable { case imported, moved }
    enum State: String, Codable, Sendable { case planned, running, completed, failed, restoring, restored, conflict, waiting, copied }
    let id: String
    let kind: Kind
    let source: OrganizationFile
    var destination: String
    var state: State = .planned
    var result: OrganizationFile?
    var holdingPath: String?
    var restorationHoldingPath: String?
    var restoredResult: OrganizationFile?
    var recoveryFolder: URL?
    var recoveryFolderID: OrganizationRootID?
    var recoveryVolumeID: String?
    var error: String?
}

struct OrganizationOperationReceipt: Codable, Sendable, Identifiable {
    let id: UUID
    let sessionID: UUID
    var roots: [URL]
    var rootIDs: [OrganizationRootID]
    let volumeIDs: [String?]
    let disposition: DuplicateDisposition
    var created = Date()
    var batch: String?
    // Older receipts placed the managed batch under roots[0].
    var archive: URL?
    var archiveID: OrganizationRootID?
    var archiveVolumeID: String?
    var trashURL: URL?
    var finished = false
    var error: String?
    var entries: [OrganizationOperationEntry] = []
    var scannedFileCounts: [Int]?
    var folderCleanup:[OrganizationFolderCleanup]?
    var imports: Int { entries.filter { $0.kind == .imported && $0.state == .completed }.count }
    var moved: Int { entries.filter { $0.kind == .moved && $0.state == .completed }.count }
    var failed: Int { entries.filter { [.failed, .conflict].contains($0.state) }.count }
    var restorable: Bool { disposition == .folder && entries.contains { $0.kind == .moved && [.running, .completed, .failed, .restoring, .conflict, .waiting].contains($0.state) } }
    var hasPendingFolderRecovery:Bool { folderCleanup?.contains { $0.state == .captured || $0.state == .failed } == true }
}
