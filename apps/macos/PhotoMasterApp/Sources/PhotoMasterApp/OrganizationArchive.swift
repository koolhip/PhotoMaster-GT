import Foundation
import Darwin
import PhotoMasterLocalization

/// A recorded URL is just a hint. Only the recorded volume and persistent
/// directory identity can authorize use of an existing operation's files.
enum OrganizationArchive {
    static var changed: OrganizationError {
        .message(AppL10n.text("pfe601029435f", source: "원래 저장장치 또는 폴더가 다릅니다. 사본을 변경하지 않았습니다."))
    }
    static var separate: OrganizationError {
        .message(AppL10n.text("archive.separate", source: "검사·보호 폴더와 겹치지 않는 별도 폴더를 지정하세요."))
    }
    static var protected: OrganizationError {
        .message(AppL10n.text("archive.protected", source: "보호된 폴더는 변경할 수 없습니다. 다른 위치로 복사하세요."))
    }

    static func overlaps(_ url: URL, _ restricted: [URL]) -> Bool {
        func components(_ url: URL) -> [String] {
            url.standardizedFileURL.resolvingSymlinksInPath().pathComponents.map { $0.lowercased() }
        }
        let path = components(url)
        return restricted.contains {
            let other = components($0)
            return path.starts(with:other) || other.starts(with:path)
        }
    }

    static func volume(_ root: OrganizationRoot) throws -> String {
        try root.check()
        let values = try URL(fileURLWithPath:root.url.path).resourceValues(
            forKeys:[.volumeUUIDStringKey, .volumeSupportsPersistentIDsKey])
        guard values.volumeSupportsPersistentIDs == true, let id = values.volumeUUIDString else { throw changed }
        return id
    }

    static func destination(_ url: URL, outside restricted: [URL],
                            bytes: Int64, expected: OrganizationRootID? = nil) throws -> OrganizationRoot {
        guard url.isFileURL, !overlaps(url, restricted),
              !url.resolvingSymlinksInPath().pathComponents.contains(where: { $0.lowercased().hasSuffix(".photoslibrary") }) else {
            throw separate
        }
        let root = try OrganizationRoot(url)
        if let expected, root.identity != expected { throw changed }
        guard access(url.path,W_OK) == 0 else { throw OrganizationError.folderAccessDenied(url.lastPathComponent) }
        guard let available = try url.resourceValues(forKeys:[.volumeAvailableCapacityKey]).volumeAvailableCapacity,
              bytes >= 0, Int64(available) >= bytes else {
            throw OrganizationError.message(AppL10n.text("archive.capacity", source: "보관 공간을 확인하세요. 사본을 옮기지 않았습니다."))
        }
        try root.check()
        return root
    }

    static func reopen(_ url: URL, id: OrganizationRootID?, volumeID: String?) throws -> OrganizationRoot {
        let root = try OrganizationRoot(url)
        guard let id, id.inode == root.identity.inode, let volumeID, try volume(root) == volumeID else {
            throw changed
        }
        return root
    }

    static func storage(_ receipt: OrganizationOperationReceipt) throws -> OrganizationRoot {
        if let url = receipt.archive {
            guard !overlaps(url, receipt.roots) else { throw separate }
            return try reopen(url, id:receipt.archiveID, volumeID:receipt.archiveVolumeID)
        }
        guard receipt.archiveID == nil, receipt.archiveVolumeID == nil else { throw changed }
        return try reopen(receipt.roots[0], id:receipt.rootIDs[0], volumeID:receipt.volumeIDs[0])
    }

    // Only new, external archives have this layout. Legacy receipts used a
    // different directory scheme and still require independent identity checks.
    private static func validLayout(_ receipt: OrganizationOperationReceipt) -> Bool {
        guard receipt.archive != nil else {
            return receipt.archiveID == nil && receipt.archiveVolumeID == nil
        }
        guard receipt.archiveID != nil, receipt.archiveVolumeID != nil,
              !(receipt.folderCleanup ?? []).contains(where: { $0.root == 0 }) else { return false }
        for entry in receipt.entries where entry.kind == .moved {
            let source = entry.source
            guard source.root > 0 else { return false }
            if entry.state == .planned { continue }
            guard let batch = receipt.batch, batch.hasPrefix(PhotoFolderOrganizer.managedDuplicateDirectory + "/"),
                  entry.destination == batch + "/" + PhotoFolderOrganizer.rootLabel(source.root) + "/" + source.path,
                  entry.result == nil || entry.result?.path == entry.destination else { return false }
            if let holding = entry.holdingPath,
               !validCapture(holding, for:source.path, prefix:".photomaster-holding-") { return false }
            if let holding = entry.restorationHoldingPath,
               !validCapture(holding, for:entry.destination, prefix:".photomaster-restoring-") { return false }
        }
        return true
    }

    private static func validCapture(_ path: String, for original: String, prefix: String) -> Bool {
        let name = (path as NSString).lastPathComponent
        return (path as NSString).deletingLastPathComponent == (original as NSString).deletingLastPathComponent
            && name.hasPrefix(prefix) && UUID(uuidString:String(name.dropFirst(prefix.count))) != nil
    }

    /// Do not fail the entire restore when one destination disk is disconnected
    /// or was replaced. An unavailable root can never be used for writes.
    static func restoreDestinations(_ receipt: OrganizationOperationReceipt) throws -> [OrganizationRoot?] {
        guard !receipt.roots.isEmpty, PhotoFolderOrganizer.independentRoots(receipt.roots),
              receipt.rootIDs.count == receipt.roots.count, receipt.volumeIDs.count == receipt.roots.count,
              receipt.entries.allSatisfy({ receipt.roots.indices.contains($0.source.root) }),
              (receipt.folderCleanup ?? []).allSatisfy({ receipt.roots.indices.contains($0.root) }), validLayout(receipt) else {
            throw OrganizationError.message(AppL10n.text("p5b66367acc72", source: "이 처리 기록의 폴더 정보를 읽지 못했습니다. 기록과 사본은 보존됩니다."))
        }
        return receipt.roots.indices.map { i in
            try? reopen(receipt.roots[i], id:receipt.rootIDs[i], volumeID:receipt.volumeIDs[i])
        }
    }
}

extension PhotoFolderOrganizer {
    /// Protected restores are exports. Keep the archive even after publication,
    /// and retry only a destination provably published by this operation.
    static func copyProtectedEntry(_ index: Int, receipt: inout OrganizationOperationReceipt,
                                   archive: OrganizationRoot, sourceRoot: OrganizationRoot?, destination: OrganizationRoot,
                                   store: OrganizationSessionStore) throws {
        let entry = receipt.entries[index], source = entry.source
        let path = receipt.id.uuidString + "/" + rootLabel(source.root) + "/" + source.path
        let volumeID = try OrganizationArchive.volume(destination)
        if entry.recoveryFolder != nil {
            guard entry.recoveryVolumeID == volumeID, entry.recoveryFolderID?.inode == destination.identity.inode else {
                throw OrganizationArchive.changed
            }
        }
        let captured = try entry.restorationHoldingPath.flatMap { try archive.snapshotIfPresent($0,root:0) }
        let stored: OrganizationFile, provider: OrganizationRoot
        if let published = try captured ?? archive.snapshotIfPresent(entry.destination,root:0) {
            guard published.digest == source.digest, published.size == source.size,
                  entry.result == nil || (published.inode == entry.result?.inode && published.modified == entry.result?.modified) else {
                throw OrganizationError.message(AppL10n.text("pf898226867bc", source: "보관한 사본의 식별 정보가 바뀌었습니다."))
            }
            stored = published
            provider = archive
        } else {
            // A crash before publication can leave the sole surviving photo in
            // staging. A newly protected root allows a verified copy only.
            guard let sourceRoot, let holding = entry.holdingPath,
                  let held = try sourceRoot.snapshotIfPresent(holding,root:source.root),
                  held.inode == source.inode, held.modified == source.modified,
                  held.digest == source.digest, held.size == source.size else { throw OrganizationArchive.changed }
            stored = held
            provider = sourceRoot
        }
        if let existing = try destination.snapshotIfPresent(path,root:source.root) {
            guard entry.recoveryFolder != nil, let expected = entry.restoredResult, expected.path == path,
                  existing.inode == expected.inode, existing.modified == expected.modified,
                  existing.digest == source.digest, existing.size == source.size else {
                throw OrganizationError.message(AppL10n.text("archive.export.exists", source: "별도 복사 위치에 다른 파일이 있습니다. 덮어쓰지 않았습니다."))
            }
        } else {
            let exported = try destination.copy(stored,from:provider,relative:path,destinationRoot:source.root,exclusive:true,
                beforePublish:{ file,_ in
                    receipt.entries[index].state = .restoring
                    receipt.entries[index].recoveryFolder = destination.url
                    receipt.entries[index].recoveryFolderID = destination.identity
                    receipt.entries[index].recoveryVolumeID = volumeID
                    receipt.entries[index].restoredResult = file
                    try store.saveReceipt(receipt,entry:receipt.entries[index])
                })
            receipt.entries[index].restoredResult = exported
        }
        receipt.entries[index].recoveryFolder = destination.url
        receipt.entries[index].state = .copied
        receipt.entries[index].error = nil
        try store.saveReceipt(receipt,entry:receipt.entries[index])
    }
}

extension OrganizationRoot {
    private struct ProtectedDirectory: LocalizedError {
        var errorDescription: String? { OrganizationArchive.protected.localizedDescription }
    }

    /// Compare volume and persistent inode once per root. Directory traversal
    /// then needs only fstat on descriptors already opened with O_NOFOLLOW.
    func protectWrites(_ origins: [OrganizationFolderReference]) throws {
        guard !origins.isEmpty else { return }
        let current = try OrganizationArchive.volume(self)
        protectedInodes = Set(origins.compactMap { origin in
            guard origin.volume == nil || origin.volume == current else { return nil }
            return origin.identity.inode
        })
    }

    func checkWritableDirectory(_ descriptor: Int32) throws {
        guard let protectedInodes else { return }
        var info = stat()
        guard fstat(descriptor,&info) == 0 else { throw Self.failure() }
        // A nested mount is outside the volume whose identities we checked.
        guard info.st_dev == identity.device else { throw OrganizationArchive.changed }
        guard !protectedInodes.contains(info.st_ino) else { throw ProtectedDirectory() }
    }

    func protectedParent(of path: String) -> Bool {
        guard let protectedInodes, !protectedInodes.isEmpty else { return false }
        do {
            let (directory,_) = try parent(path,forWrite:true)
            close(directory)
        } catch is ProtectedDirectory {
            return true
        } catch {
            // Missing ancestors are recreated only by the guarded write path.
            // All other access errors also get checked again before any write.
        }
        return false
    }
}
