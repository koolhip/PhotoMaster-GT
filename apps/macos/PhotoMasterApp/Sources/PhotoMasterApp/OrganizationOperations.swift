import PhotoMasterLocalization
import Foundation

extension PhotoFolderOrganizer {
    // Validate the whole partition before opening a journal or moving a file.
    // Each path must occur exactly once and every witness must survive.
    static func validatedKeepers(_ plan: PhotoOrganizationPlan, actions: OrganizationActions) throws -> [String:OrganizationFile] {
        let invalid = OrganizationError.message(AppL10n.text("pb8bd11ec967c", source: "처리할 파일과 남길 원본의 검증 관계가 맞지 않습니다."))
        var remaining = [String:OrganizationFile]()
        remaining.reserveCapacity(plan.files.count)
        for file in plan.files {
            try Task.checkCancellation()
            guard plan.roots.indices.contains(file.root), remaining.updateValue(file, forKey: file.id) == nil else { throw invalid }
        }
        let duplicates = actions.duplicates, witnesses = actions.witnesses
        guard witnesses.count == duplicates.count else { throw invalid }
        for file in duplicates {
            try Task.checkCancellation()
            guard remaining.removeValue(forKey: file.id) == file else { throw invalid }
        }
        var keepers = [String:OrganizationFile]()
        var visualPairs: Set<Set<String>>?
        for duplicate in duplicates {
            try Task.checkCancellation()
            guard let keeper = witnesses[duplicate.id], remaining[keeper.id] == keeper else { throw invalid }
            if keeper.digest != duplicate.digest {
                // Build the symmetric lookup once, and only for a visual move.
                if visualPairs == nil {
                    var pairs = Set<Set<String>>()
                    for candidate in plan.candidates {
                        try Task.checkCancellation()
                        pairs.insert([candidate.keeper.digest, candidate.duplicate.digest])
                    }
                    visualPairs = pairs
                }
                guard visualPairs?.contains([keeper.digest, duplicate.digest]) == true else { throw invalid }
            }
            keepers[keeper.id] = keeper
        }
        for file in actions.survivors {
            try Task.checkCancellation()
            guard remaining.removeValue(forKey: file.id) == file else { throw invalid }
        }
        guard remaining.isEmpty else { throw invalid }
        return keepers
    }

    static func applyTracked(_ plan:PhotoOrganizationPlan,actions:OrganizationActions,session:OrganizationSession,
                             disposition:DuplicateDisposition,store:OrganizationSessionStore,
                             archive: URL? = nil, protectedRoots: [URL] = [], archiveID: OrganizationRootID? = nil,
                             protectedIdentities: [OrganizationFolderReference] = [],
                             trashEmptyFolders:Bool=false,
                             trash:(URL)throws->URL? = { url in var result:NSURL?; try FileManager.default.trashItem(at:url,resultingItemURL:&result); return result as URL? },
                             scanProgress:@escaping @Sendable (OrganizationScanUpdate)->Void = { _ in },
                             progress:@escaping @Sendable (Int,Int)->Void = { _,_ in }) throws -> OrganizationOperationReceipt {
        let roots=try plan.roots.map { try OrganizationRoot($0) }
        let preserved = try validatedKeepers(plan, actions: actions)
        let archiveRoot: OrganizationRoot?
        if disposition != .keep, actions.duplicateCount > 0 {
            guard let archive, let reference = plan.roots.first else { throw OrganizationArchive.separate }
            guard try session.accepts(plan.roots) else { throw OrganizationArchive.changed }
            let sources = Set(actions.duplicates.map(\.root))
            for index in sources {
                guard index != 0, !OrganizationArchive.overlaps(plan.roots[index], [reference] + protectedRoots) else {
                    throw OrganizationArchive.protected
                }
                try roots[index].protectWrites(protectedIdentities)
            }
            // Refuse the whole plan before any journal or source rename. Probe
            // each parent once and recheck its open descriptors at write time.
            if !protectedIdentities.isEmpty {
                var checked = Set<String>()
                for file in actions.duplicates {
                    try Task.checkCancellation()
                    let parent = (file.path as NSString).deletingLastPathComponent
                    guard checked.insert("\(file.root):" + parent).inserted else { continue }
                    if roots[file.root].protectedParent(of:file.path) { throw OrganizationArchive.protected }
                }
            }
            archiveRoot = try OrganizationArchive.destination(archive, outside:plan.roots + protectedRoots + [store.directory],
                                                              bytes:actions.duplicateBytes, expected:archiveID)
            try archiveRoot?.protectWrites(protectedIdentities)
        } else { archiveRoot = nil }
        let protected = (actions.duplicates + preserved.values).sorted(by: PhotoOrganizationPlan.preferred)
        try validate(plan,handles:roots,progress:scanProgress,phase:"apply-validation",verificationFiles:protected)
        var receipt=OrganizationOperationReceipt(id:UUID(),sessionID:session.id,roots:plan.roots,rootIDs:plan.rootIDs,volumeIDs:session.volumeIDs,disposition:disposition)
        if let archiveRoot {
            receipt.archive = archiveRoot.url
            receipt.archiveID = archiveRoot.identity
            receipt.archiveVolumeID = try OrganizationArchive.volume(archiveRoot)
        }
        var counts = Array(repeating: 0, count: plan.roots.count)
        for file in plan.files { counts[file.root] += 1 }
        receipt.scannedFileCounts = counts
        if trashEmptyFolders,disposition != .keep { receipt.folderCleanup=try OrganizationEmptyFolders.candidates(duplicates:actions.duplicates,roots:roots) }
        if disposition != .keep { receipt.entries += actions.duplicates.map { .init(id:"move:"+$0.id,kind:.moved,source:$0,destination:"") } }
        try store.saveReceipt(receipt)
        let total=receipt.entries.count
        var done=0
        let reporter=OrganizationProgressReporter(scanProgress)
        do {
            guard disposition != .keep,!actions.duplicates.isEmpty else {
                receipt.finished=true; try store.saveReceipt(receipt,entry:nil); return receipt
            }
            guard let archiveRoot else { throw OrganizationArchive.separate }
            let operation=try archiveRoot.prepareManagedBatch()
            let batch=disposition == .trash ? operation+"/"+trashDirectoryName : operation
            receipt.batch=batch; try store.saveReceipt(receipt,entry:nil)
            let journal=FileHandle(fileDescriptor:try archiveRoot.create(batch+"/.photomaster-restore.jsonl"),closeOnDealloc:true)
            defer { try? journal.close() }
            for index in actions.duplicates.indices {
                try Task.checkCancellation()
                let i=index,duplicate=actions.duplicates[index]
                guard let witness=actions.witnesses[duplicate.id],let keeper=preserved[witness.id] else {
                    throw OrganizationError.message(AppL10n.text("p20b4c9f9892a", source: "처리 목록을 다시 확인하세요."))
                }
                try roots[keeper.root].verify(keeper,afterRename:true)
                let target=batch+"/"+rootLabel(duplicate.root)+"/"+duplicate.path
                let holding=".photomaster-holding-"+UUID().uuidString
                let parent=(duplicate.path as NSString).deletingLastPathComponent
                receipt.entries[i].destination=target
                receipt.entries[i].holdingPath=parent.isEmpty ? holding : parent+"/"+holding
                receipt.entries[i].state = .running
                try store.saveReceipt(receipt,entry:receipt.entries[i])
                let data=try JSONEncoder().encode(receipt.entries[i]); try journal.write(contentsOf:data+Data([10])); try journal.synchronize()
                let current=done,entryID=receipt.entries[i].id
                try roots[duplicate.root].move(duplicate,to:archiveRoot,relative:target,exclusive:true,holdingName:holding,beforePublish:{ file,_ in
                    receipt.entries[i].result=file
                    try store.saveReceipt(receipt,entry:receipt.entries[i])
                },progress:{ stage,bytes in
                    reporter.report(.init(phase:"move-"+entryID+"-"+stage,title:AppL10n.text("p1788a0ecc5ae", source: "중복 사본 이동·검증"),current:current,total:total,bytesRead:bytes,totalBytes:duplicate.size,file:duplicate.label))
                })
                receipt.entries[i].state = .completed
                try store.saveReceipt(receipt,entry:receipt.entries[i]); done+=1; progress(done,total)
            }
            try journal.close()
            // Keep the per-move check above. Only the final pass is deduplicated.
            for keeper in preserved.values { try roots[keeper.root].verify(keeper,afterRename:true) }
            if disposition == .trash {
                try archiveRoot.check(); receipt.trashURL=try trash(archiveRoot.url.appendingPathComponent(batch))
            }
            for i in (receipt.folderCleanup ?? []).indices {
                try Task.checkCancellation()
                receipt.folderCleanup?[i].state = .captured
                try store.saveReceipt(receipt,entry:receipt.entries.first)
                let candidate=receipt.folderCleanup![i]
                do {
                    let destination=try OrganizationEmptyFolders.trash(candidate,root:roots[candidate.root],trash:trash)
                    receipt.folderCleanup?[i].trashURL=destination
                    receipt.folderCleanup?[i].state=destination == nil ? .skipped : .trashed
                } catch {
                    receipt.folderCleanup?[i].state = .failed
                    receipt.folderCleanup?[i].error=error.localizedDescription
                }
                try store.saveReceipt(receipt,entry:receipt.entries.first)
            }
            receipt.finished=true; try store.saveReceipt(receipt,entry:nil)
            return receipt
        } catch {
            receipt.error=error.localizedDescription
            if let i=receipt.entries.firstIndex(where:{ $0.state == .running }) {
                receipt.entries[i].state = .failed; receipt.entries[i].error=error.localizedDescription
                try store.saveReceipt(receipt,entry:receipt.entries[i])
            }
            try store.saveReceipt(receipt,entry:nil)
            throw error
        }
    }

    /// Folder staging recovery is independent of photo disposition/undo state.
    static func recoverFoldersTracked(_ original:OrganizationOperationReceipt,store:OrganizationSessionStore,
                                      protectedRoots:[URL] = [], protectedIdentities:[OrganizationFolderReference] = []) throws -> OrganizationOperationReceipt {
        let roots = try OrganizationArchive.restoreDestinations(original)
        for root in roots { try root?.protectWrites(protectedIdentities) }
        var receipt=original
        for i in (receipt.folderCleanup ?? []).indices.reversed() {
            try Task.checkCancellation()
            let folder=receipt.folderCleanup![i]
            if folder.state == .captured || folder.state == .failed {
                do {
                    guard let root = roots[folder.root] else { throw OrganizationArchive.changed }
                    guard !OrganizationArchive.overlaps(root.url, protectedRoots) else { throw OrganizationArchive.protected }
                    try OrganizationEmptyFolders.recover(folder,root:root)
                    receipt.folderCleanup?[i].state = .recovered
                    receipt.folderCleanup?[i].error=nil
                } catch {
                    receipt.folderCleanup?[i].state = .failed
                    receipt.folderCleanup?[i].error=error.localizedDescription
                }
                try store.saveReceipt(receipt,entry:receipt.entries.first)
            }
        }
        return receipt
    }

    static func restoreTracked(_ original:OrganizationOperationReceipt,store:OrganizationSessionStore,
                               protectedRoots:[URL] = [], recoveryFolder:URL? = nil,
                               protectedIdentities:[OrganizationFolderReference] = [],
                               scanProgress:@escaping @Sendable (OrganizationScanUpdate)->Void = { _ in },
                               progress:@escaping @Sendable (Int,Int)->Void = { _,_ in }) throws -> OrganizationOperationReceipt {
        guard original.disposition == .folder else { throw OrganizationError.message(AppL10n.text("pe62aa8c57280", source: "휴지통으로 보낸 사본은 Finder에서 복구하세요.")) }
        let roots = try OrganizationArchive.restoreDestinations(original)
        let archiveRoot = try OrganizationArchive.storage(original)
        try archiveRoot.protectWrites(protectedIdentities)
        for root in roots { try root?.protectWrites(protectedIdentities) }
        let protectedArchive = OrganizationArchive.overlaps(archiveRoot.url, protectedRoots)
        let protectedDestinations = original.roots.map { OrganizationArchive.overlaps($0, protectedRoots) }
        let recovery = try recoveryFolder.map {
            try OrganizationArchive.destination($0, outside:original.roots + protectedRoots + [archiveRoot.url,store.directory], bytes:0)
        }
        try recovery?.protectWrites(protectedIdentities)
        var receipt = original.hasPendingFolderRecovery
            ? try recoverFoldersTracked(original,store:store,protectedRoots:protectedRoots,protectedIdentities:protectedIdentities) : original
        let indices=receipt.entries.indices.filter { receipt.entries[$0].kind == .moved && ![.planned,.restored,.copied].contains(receipt.entries[$0].state) }
        var done=0
        let reporter=OrganizationProgressReporter(scanProgress)
        // A move may have durably published its copy while the original inode
        // is still captured at the source. Undo must reconcile both locations,
        // including after an interrupted undo has already restored the source.
        func reconcilePublishedCopy(_ entry:OrganizationOperationEntry,restored:OrganizationFile,root:OrganizationRoot) throws {
            guard !entry.destination.isEmpty,let published=try archiveRoot.snapshotIfPresent(entry.destination,root:0) else { return }
            guard let expected=entry.result,expected.path == entry.destination,
                  published.inode == expected.inode,published.digest == expected.digest,
                  published.size == expected.size,published.modified == expected.modified,
                  !(entry.source.root == 0 && entry.destination == entry.source.path) else {
                throw OrganizationError.message(AppL10n.text("pf898226867bc", source: "보관한 사본의 식별 정보가 바뀌었습니다."))
            }
            try root.verify(restored,afterRename:true)
            try archiveRoot.removeCaptured(published)
        }
        for i in indices {
            try Task.checkCancellation()
            let entry=receipt.entries[i],source=entry.source
            do {
                if protectedArchive || protectedDestinations[source.root] || entry.recoveryFolder != nil
                    || roots[source.root]?.protectedParent(of:source.path) == true
                    || archiveRoot.protectedParent(of:entry.destination) {
                    if let recovery {
                        try copyProtectedEntry(i, receipt:&receipt, archive:archiveRoot, sourceRoot:roots[source.root], destination:recovery, store:store)
                        done+=1; progress(done,indices.count)
                    } else {
                        receipt.entries[i].state = .waiting
                        receipt.entries[i].error = OrganizationArchive.protected.localizedDescription
                        try store.saveReceipt(receipt,entry:receipt.entries[i])
                    }
                    continue
                }
                guard let root = roots[source.root] else {
                    receipt.entries[i].state = .waiting
                    receipt.entries[i].error = OrganizationArchive.changed.localizedDescription
                    try store.saveReceipt(receipt,entry:receipt.entries[i])
                    continue
                }
                // Reconcile a restore which published its verified destination
                // before the process stopped. Identity, not just equal bytes,
                // proves that this destination belongs to this operation.
                // A failed or cancelled move may already have put the captured
                // file back. Reconcile only the recorded source or our export.
                let expectedSource = entry.restoredResult ?? source
                let existingFile = try root.snapshotIfPresent(source.path,root:source.root)
                if let existing=existingFile, existing.inode == expectedSource.inode, existing.modified == expectedSource.modified,
                   existing.digest == source.digest,existing.size == source.size {
                    if let holding=entry.restorationHoldingPath,let captured=try archiveRoot.snapshotIfPresent(holding,root:0) {
                        guard let expected=entry.result,captured.inode == expected.inode,captured.modified == expected.modified,
                              captured.digest == source.digest,captured.size == source.size else { throw OrganizationError.message(AppL10n.text("pbfe52134ddf4", source: "복구 중인 사본 내용이 바뀌었습니다.")) }
                        try root.verify(existing,afterRename:true)
                        try archiveRoot.removeCaptured(captured)
                    }
                    try reconcilePublishedCopy(entry,restored:existing,root:root)
                    receipt.entries[i].state = .restored; receipt.entries[i].error=nil
                    try store.saveReceipt(receipt,entry:receipt.entries[i]); done+=1; progress(done,indices.count); continue
                }
                if existingFile != nil {
                    throw OrganizationError.message(AppL10n.text("pbf5c92cbdf45", source: "원래 위치에 파일이 있습니다. 덮어쓰지 않았습니다: \(source.label)"))
                }
                // If capture happened but publishing did not, the original
                // inode is still in its recorded holding location.
                if let holding=entry.holdingPath,let captured=try root.snapshotIfPresent(holding,root:source.root),
                   captured.inode == source.inode,captured.digest == source.digest,captured.size == source.size {
                    receipt.entries[i].state = .restoring
                    receipt.entries[i].restoredResult=captured.relocated(root:source.root,path:source.path)
                    try store.saveReceipt(receipt,entry:receipt.entries[i])
                    try root.renameCaptured(captured,to:source.path)
                    try reconcilePublishedCopy(entry,restored:captured.relocated(root:source.root,path:source.path),root:root)
                    receipt.entries[i].state = .restored; receipt.entries[i].error=nil
                    try store.saveReceipt(receipt,entry:receipt.entries[i]); done+=1; progress(done,indices.count); continue
                }
                let capturedPath=try entry.restorationHoldingPath.flatMap { path in
                    try archiveRoot.snapshotIfPresent(path,root:0) == nil ? nil : path
                }
                let backupPath=capturedPath ?? entry.destination
                guard !backupPath.isEmpty,let backup=try archiveRoot.snapshotIfPresent(backupPath,root:0),backup.digest == source.digest,backup.size == source.size else {
                    throw OrganizationError.message(AppL10n.text("p11320ee31742", source: "복원할 사본을 찾거나 내용을 검증하지 못했습니다: \(source.label)"))
                }
                guard let expected=entry.result, expected.path == entry.destination,
                      backup.inode == expected.inode, backup.modified == expected.modified else {
                    throw OrganizationError.message(AppL10n.text("pf898226867bc", source: "보관한 사본의 식별 정보가 바뀌었습니다."))
                }
                receipt.entries[i].state = .restoring
                let current=done,entryID=entry.id
                let readProgress:(String,Int64)->Void = { stage,bytes in
                    reporter.report(.init(phase:"restore-"+entryID+"-"+stage,title:AppL10n.text("pc415cf16a022", source: "사본 복원·검증"),current:current,total:indices.count,bytesRead:bytes,totalBytes:source.size,file:source.label))
                }
                // Reuse a recorded capture after a previous interrupted restore.
                if let existing=entry.restorationHoldingPath,backupPath == existing {
                    try store.saveReceipt(receipt,entry:receipt.entries[i])
                    let restored=try root.copy(backup,from:archiveRoot,relative:source.path,destinationRoot:source.root,exclusive:true,beforePublish:{ file,_ in
                        receipt.entries[i].restoredResult=file; try store.saveReceipt(receipt,entry:receipt.entries[i])
                    },progress:readProgress)
                    try archiveRoot.removeCaptured(backup)
                    receipt.entries[i].restoredResult=restored
                } else {
                    let holding=".photomaster-restoring-"+UUID().uuidString
                    let parent=(backup.path as NSString).deletingLastPathComponent
                    receipt.entries[i].restorationHoldingPath=parent.isEmpty ? holding : parent+"/"+holding
                    try store.saveReceipt(receipt,entry:receipt.entries[i])
                    try archiveRoot.move(backup,to:root,relative:source.path,destinationRoot:source.root,exclusive:true,holdingName:holding,beforePublish:{ file,_ in
                        receipt.entries[i].restoredResult=file; try store.saveReceipt(receipt,entry:receipt.entries[i])
                    },progress:readProgress)
                }
                receipt.entries[i].state = .restored; receipt.entries[i].error=nil
                try store.saveReceipt(receipt,entry:receipt.entries[i]); done+=1; progress(done,indices.count)
            } catch is CancellationError { throw CancellationError() }
            catch {
                receipt.entries[i].state = .conflict; receipt.entries[i].error=error.localizedDescription
                try store.saveReceipt(receipt,entry:receipt.entries[i])
            }
        }
        try store.saveReceipt(receipt,entry:nil)
        return receipt
    }
}
