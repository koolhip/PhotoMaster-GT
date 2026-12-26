import Darwin
import Foundation
import PhotoMasterLocalization

/// A bookmark follows a renamed directory. Keep the original path as a guard
/// too, including while a removable disk is offline.
struct OrganizationFolderReference: Codable, Sendable {
    let url: URL
    let identity: OrganizationRootID
    let volume: String?
    let bookmark: Data?

    init(url: URL, identity: OrganizationRootID, volume: String?) {
        self.url = url
        self.identity = identity
        self.volume = volume
        bookmark = nil
    }

    init(_ location: URL) throws {
        let resolved = location.standardizedFileURL.resolvingSymlinksInPath()
        guard location.isFileURL, resolved.path != "/" else { throw OrganizationFolderPolicy.invalid }
        let root = try OrganizationRoot(resolved)
        url = resolved
        identity = root.identity
        volume = try resolved.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        bookmark = try resolved.bookmarkData()
        try root.check()
    }

    func matches(_ location: URL) -> Bool {
        guard let root = try? OrganizationRoot(location), root.identity.inode == identity.inode else { return false }
        if let volume {
            return (try? location.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString) == volume
        }
        return root.identity == identity
    }

    var resolved: URL {
        var stale = false
        guard let bookmark, let value = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                                                 relativeTo: nil, bookmarkDataIsStale: &stale),
              matches(value) else { return url }
        return value.standardizedFileURL.resolvingSymlinksInPath()
    }
}

struct OrganizationFolderPolicy: Codable, Sendable {
    static let directoryName = "Organization-v2"
    static var invalid: OrganizationError { .message(AppL10n.message("personal.unsafeFolder")) }
    var origins: [OrganizationFolderReference] = []
    var archive: OrganizationFolderReference?
    var revision = UUID()

    var paths: [URL] { origins.map(\.resolved) }
    var protectedPaths: [URL] { Array(Set(paths + origins.map(\.url))) }

    func protects(_ url: URL) -> Bool {
        if OrganizationArchive.overlaps(url,protectedPaths) { return true }
        // Legacy or offline records may have no usable bookmark. Check the
        // identity of each ancestor as well as the selected directory.
        var cursor = url.standardizedFileURL.resolvingSymlinksInPath()
        while cursor.path != "/" && !cursor.path.isEmpty {
            if origins.contains(where: { $0.matches(cursor) }) { return true }
            let parent = cursor.deletingLastPathComponent()
            guard parent.path != cursor.path else { break }
            cursor = parent
        }
        return false
    }

    func restrictedPaths(in locations: [URL]) -> [URL] {
        Array(Set(protectedPaths + locations.filter(protects)))
    }

    func reconnect(_ receipt: OrganizationOperationReceipt) -> OrganizationOperationReceipt {
        guard receipt.archive != nil, let archive, let archiveID = receipt.archiveID,
              let volume = receipt.archiveVolumeID, archive.volume == volume,
              archive.identity.inode == archiveID.inode, archive.matches(archive.resolved) else { return receipt }
        var result = receipt
        result.archive = archive.resolved
        return result
    }

    func readOnlyIndices(_ roots: [URL]) -> Set<Int> {
        Set(roots.indices.filter { $0 == 0 || protects(roots[$0]) })
    }

    func checkedArchive(for roots: [URL], directory: URL) throws -> (URL, OrganizationRootID) {
        guard let archive else { throw OrganizationError.message(AppL10n.message("personal.chooseArchive")) }
        let url = archive.resolved
        guard archive.volume != nil, archive.matches(url), !protects(url),
              !OrganizationArchive.overlaps(url,[directory] + roots),
              !url.pathComponents.contains(where: { $0.lowercased().hasSuffix(".photoslibrary") }),
              FileManager.default.isWritableFile(atPath: url.path) else { throw Self.invalid }
        return (url, try OrganizationRoot(url).identity)
    }
}

extension OrganizationGroup {
    var containsOrigin: Bool { files.contains { $0.root == 0 } }
}

// A short-lived lock for edits and a lease held throughout each mutation.
// Other instances may scan while a second window is reviewing a selection.
final class OrganizationPolicyLease {
    private let descriptor: Int32
    init(directory: URL) throws {
        let path = directory.appendingPathComponent("protection.lock").path
        let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw OrganizationFolderPolicy.invalid }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw OrganizationError.message(AppL10n.message("pd30fa127d929"))
        }
        descriptor = fd
    }
    deinit { close(descriptor) }
}

extension PhotoOrganizationPlan {
    // Pure plan fixtures can be used by the low-level graph tests. The Mac
    // workflow supplies a nonempty set containing at least the current origin.
    func reviewedActions(_ review: OrganizationReviewState, index: OrganizationResultIndex?,
                         readOnly: Set<Int>) throws -> OrganizationActions {
        guard !readOnly.isEmpty else {
            return try actions(keepers:review.keepers, selectedGroups:review.selectedGroups,
                               selectedCandidates:review.selectedCandidates, candidateKeepers:review.candidateKeepers, index:index)
        }
        var selected = Set<String>()
        selected.reserveCapacity(review.selectedGroups.count)
        var keepers = review.keepers
        for group in groups where group.files.count > 1 {
            try Task.checkCancellation()
            if group.containsOrigin {
                keepers.removeValue(forKey: group.id)
                if review.selectedGroups.contains(group.id) { selected.insert(group.id) }
            } else if review.selectedGroups.contains(group.id),
                      let chosen = review.confirmedKeepers?[group.id],
                      chosen == keepers[group.id], review.comparisonApprovals?[group.id] == chosen,
                      group.files.contains(where: { $0.id == chosen }) {
                selected.insert(group.id)
            }
        }
        let result = try actions(keepers:keepers, selectedGroups:selected,
                                 selectedCandidates:review.selectedCandidates, candidateKeepers:review.candidateKeepers, index:index)
        guard readOnly.count > 1 || review.retainedCopies?.isEmpty == false ||
              !review.selectedCandidates.isEmpty || groups.contains(where: { $0.files.count > 1 && $0.files[1].root == 0 })
        else { return result }
        // Preserve every protected copy, even in mixed groups with ordinary
        // targets. Never convert an exact-group approval into a visual one.
        let lookup = result.witnesses
        var kept = result.survivors, moves: [OrganizationFile] = [], witnesses = [String:OrganizationFile]()
        for file in result.duplicates {
            try Task.checkCancellation()
            guard let witness = lookup[file.id] else { throw OrganizationFolderPolicy.invalid }
            if readOnly.contains(file.root) || review.retainedCopies?.contains(file.id) == true {
                kept.append(file)
            } else {
                if file.digest != witness.digest {
                    let group = index?.group(file.digest,plan:self) ?? groups.first { $0.id == file.digest }
                    guard group?.files.count == 1 else { throw OrganizationFolderPolicy.invalid }
                }
                moves.append(file)
                witnesses[file.id] = witness
            }
        }
        return try OrganizationActions(survivors:kept,duplicates:moves,witnesses:witnesses)
    }
}

extension OrganizationOperationReceipt {
    var recoverySummary: String {
        AppL10n.message("personal.recovery",arguments:[.restored,.waiting,.copied].map { (state: OrganizationOperationEntry.State) in
            String(entries.filter { $0.state == state }.count)
        })
    }
}
