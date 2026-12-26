import PhotoMasterLocalization
import Foundation
import CryptoKit
import Darwin
import os

struct OrganizationFile: Codable, Sendable, Identifiable, Hashable {
    let root: Int
    let path: String
    let digest: String
    let size: Int64
    let device: Int32
    let inode: UInt64
    let modified: timespecValue
    let changed: timespecValue
    let date: Date
    var id: String { "\(root):\(path)" }
    var label: String { "\(PhotoFolderOrganizer.rootLabel(root)) / \(path)" }
    var displayLabel: String { "\(root == 0 ? OrganizationInputLanguage.current[.reference] : OrganizationInputLanguage.current[.comparison])\(root > 1 ? " \(root)" : "") / \(path)" }
    struct timespecValue: Codable, Sendable, Hashable {
        let seconds: Int
        let nanos: Int
        init(_ value: timespec) { seconds = value.tv_sec; nanos = value.tv_nsec }
    }
}

struct OrganizationGroup: Codable, Sendable, Identifiable {
    let files: [OrganizationFile]
    var id: String { files[0].digest }
    var keeper: OrganizationFile { files[0] }
}

struct OrganizationCandidate: Codable, Sendable, Identifiable {
    let keeper: OrganizationFile
    let duplicate: OrganizationFile
    let reason: String
    var id: String { [keeper.id, duplicate.id].sorted().joined(separator: "|") }
}

struct PhotoOrganizationPlan: Codable, Sendable {
    let roots: [URL]
    let rootIDs: [OrganizationRootID]
    let files: [OrganizationFile]
    let groups: [OrganizationGroup]
    var candidates: [OrganizationCandidate] = []
    var unresolved: [OrganizationFile] = []
    var skippedLibraries: [String] = []
    var issues: [OrganizationIssue] = []
    var listedPaths: [[String]]? = nil
    var reusedFileCount: Int = 0
    var sourceReadBytes: Int64? = nil
    var duplicateGroups: [OrganizationGroup] { groups.filter { $0.files.count > 1 } }
    var duplicateCount: Int { duplicateGroups.reduce(0) { $0 + $1.files.count - 1 } }

    func actions(keepers: [String: String], selectedGroups: Set<String>, selectedCandidates: Set<String>, candidateKeepers: [String: String] = [:], index:OrganizationResultIndex?=nil) throws -> OrganizationActions {
        try Task.checkCancellation()
        if let index,let graph=index.actionIndex {
            return try indexedActions(keepers:keepers,selectedGroups:selectedGroups,selectedCandidates:selectedCandidates,
                                      candidateKeepers:candidateKeepers,index:index,graph:graph)
        }
        var survivors: [String: OrganizationFile] = [:]
        var duplicates: [String: OrganizationFile] = [:]
        var witnesses: [String: OrganizationFile] = [:]
        var chosen: [String: OrganizationFile] = [:]
        var witnessCopies:[String:[String]]=[:]
        var checked=0
        func cancellation() throws { checked+=1; if checked & 255 == 0 { try Task.checkCancellation() } }
        for group in groups {
            try Task.checkCancellation()
            var keeper=group.keeper
            if let requested=keepers[group.id] {
                if let file=index?.file(requested,plan:self),file.digest == group.id { keeper=file }
                else { for file in group.files { try cancellation();if file.id == requested { keeper=file;break } } }
            }
            chosen[group.id] = keeper
            survivors[keeper.id] = keeper
            for file in group.files where file.id != keeper.id {
                try cancellation()
                if selectedGroups.contains(group.id) { duplicates[file.id] = file; witnesses[file.id] = keeper; witnessCopies[keeper.id,default:[]].append(file.id) }
                else { survivors[file.id] = file }
            }
        }
        var approved: [String: OrganizationFile] = [:]
        for candidate in candidates {
            try cancellation()
            guard selectedCandidates.contains(candidate.id) else { continue }
            let reversed = candidateKeepers[candidate.id] == candidate.duplicate.id
            let preferred = reversed ? candidate.duplicate : candidate.keeper
            let other = reversed ? candidate.keeper : candidate.duplicate
            guard let keeper = chosen[preferred.digest], let duplicate = chosen[other.digest],
                  survivors[keeper.id] != nil, survivors[duplicate.id] != nil,
                  approved[duplicate.id] == nil else {
                throw OrganizationError.message(AppL10n.text("p340e187a2a7e", source: "선택이 겹치는 후보: \(candidate.keeper.label) ↔ \(candidate.duplicate.label). 남길 파일을 다시 확인하세요."))
            }
            approved[duplicate.id] = keeper
        }
        for conflicting in approved.values {
            try cancellation()
            if approved[conflicting.id] != nil { throw OrganizationError.message(AppL10n.text("pc97eb80d4dfd", source: "\(conflicting.label)이 사본이면서 다른 사진의 남길 원본으로 선택되어 있습니다. 해당 후보를 다시 확인하세요.")) }
        }
        for (id, keeper) in approved {
            try Task.checkCancellation()
            duplicates[id] = survivors.removeValue(forKey: id)
            for duplicateID in witnessCopies[id] ?? [] { try cancellation(); witnesses[duplicateID] = keeper }
            witnesses[id] = keeper
        }
        try Task.checkCancellation()
        let orderedSurvivors:[OrganizationFile],orderedDuplicates:[OrganizationFile]
        if let index {
            var kept:[OrganizationFile]=[],copies:[OrganizationFile]=[]
            kept.reserveCapacity(survivors.count); copies.reserveCapacity(duplicates.count)
            for i in index.priority {
                try cancellation()
                let id=files[i].id
                if let file=survivors[id] { kept.append(file) }
                if let file=duplicates[id] { copies.append(file) }
            }
            orderedSurvivors=kept; orderedDuplicates=copies
        } else {
            orderedSurvivors=try OrganizationCancellation.sorted(Array(survivors.values),by:Self.preferred)
            orderedDuplicates=try OrganizationCancellation.sorted(Array(duplicates.values),by:Self.preferred)
        }
        let result=try OrganizationActions(survivors:orderedSurvivors,duplicates:orderedDuplicates,witnesses:witnesses,ordered:true)
        try Task.checkCancellation()
        return result
    }

    static func preferred(_ lhs: OrganizationFile, _ rhs: OrganizationFile) -> Bool {
        if lhs.root != rhs.root { return lhs.root < rhs.root }
        if lhs.date != rhs.date { return lhs.date < rhs.date }
        return lhs.path < rhs.path
    }
}

struct OrganizationActions: Sendable {
    private struct Records: Sendable {
        var survivors: [OrganizationFile]
        var duplicates: [OrganizationFile]
        var witnesses: [String: OrganizationFile]
        var duplicateIDs: Set<String>
    }
    private struct Swap: Sendable {
        let files: [OrganizationFile]
        let original: OrganizationFile
        let keeper: OrganizationFile
    }
    // Exact groups are disjoint. Keep one validated replacement per changed
    // digest, relative to an immutable graph. Never chain earlier snapshots.
    private let base: Records
    private let swaps: [String: Swap]
    private let expanded = OSAllocatedUnfairLock<Records?>(initialState:nil)
    let duplicateBytes: Int64
    var duplicateCount: Int { base.duplicates.count }
    // Copying the sparse dictionary is bounded on the main actor. Larger
    // selections are updated by the normal cancellable worker.
    var supportsInlineKeeperChange: Bool { swaps.count < 256 }
    var survivors: [OrganizationFile] { records.survivors }
    var duplicates: [OrganizationFile] { records.duplicates }
    var witnesses: [String: OrganizationFile] { records.witnesses }
    var duplicateIDs: Set<String> { records.duplicateIDs }

    private init(base: Records, swaps: [String: Swap], bytes: Int64) {
        self.base=base; self.swaps=swaps; duplicateBytes=bytes
    }
    init(indexedSurvivors:[OrganizationFile],duplicates:[OrganizationFile],witnesses:[String:OrganizationFile],
         duplicateBytes:Int64,duplicateIDs:Set<String>) {
        self.init(base:.init(survivors:indexedSurvivors,duplicates:duplicates,witnesses:witnesses,
                             duplicateIDs:duplicateIDs),swaps:[:],bytes:duplicateBytes)
    }

    func replacingKeeper(in group: OrganizationGroup, from old: OrganizationFile,
                         to keeper: OrganizationFile) -> Self? {
        let prior=swaps[group.id]
        if let prior {
            guard prior.keeper == old, prior.files == group.files else { return nil }
        }
        let original=prior?.original ?? old
        func contains(_ file:OrganizationFile, in array:[OrganizationFile]) -> Bool {
            var low=0,high=array.count
            while low < high {
                let mid=(low+high)/2
                if PhotoOrganizationPlan.preferred(array[mid],file) { low=mid+1 } else { high=mid }
            }
            return low < array.count && array[low] == file
        }
        guard contains(original,in:base.survivors),
              keeper == original || contains(keeper,in:base.duplicates),
              group.files.allSatisfy({ file in
                  let duplicate=file != original
                  return base.duplicateIDs.contains(file.id) == duplicate &&
                      (duplicate ? base.witnesses[file.id] == original : base.witnesses[file.id] == nil)
              }) else { return nil }
        var updated=swaps
        if keeper == original { updated.removeValue(forKey:group.id) }
        else { updated[group.id]=Swap(files:group.files,original:original,keeper:keeper) }
        return Self(base:base,swaps:updated,bytes:duplicateBytes+old.size-keeper.size)
    }

    // Operations and graph edits consume the full ordered arrays. Expand once
    // per immutable snapshot, including the witnesses of every other copy.
    private var records: Records {
        guard !swaps.isEmpty else { return base }
        return expanded.withLock { cached in
            if let cached { return cached }
            var result=base
            for swap in swaps.values {
                result.duplicateIDs.remove(swap.keeper.id)
                result.duplicateIDs.insert(swap.original.id)
                result.witnesses.removeValue(forKey:swap.keeper.id)
                for file in swap.files where file != swap.keeper {
                    result.witnesses[file.id]=swap.keeper
                }
            }
            result.survivors=base.survivors.map { file in
                guard let swap=swaps[file.digest],swap.original == file else { return file }
                return swap.keeper
            }
            result.duplicates=base.duplicates.map { file in
                guard let swap=swaps[file.digest],swap.keeper == file else { return file }
                return swap.original
            }
            result.survivors.sort(by:PhotoOrganizationPlan.preferred)
            result.duplicates.sort(by:PhotoOrganizationPlan.preferred)
            cached=result
            return result
        }
    }
    init(survivors:[OrganizationFile],duplicates:[OrganizationFile],witnesses:[String:OrganizationFile],ordered:Bool=false) throws {
        var count=0
        func check() throws { count+=1; if count & 255 == 0 { try Task.checkCancellation() } }
        var bytes:Int64=0,copies=Set<String>()
        for file in duplicates { try check(); bytes+=file.size; copies.insert(file.id) }
        self.init(indexedSurvivors:survivors,duplicates:duplicates,witnesses:witnesses,duplicateBytes:bytes,duplicateIDs:copies)
        try Task.checkCancellation()
    }


}

struct OrganizationRootID: Codable, Sendable, Hashable {
    let device: Int32
    let inode: UInt64
}

enum OrganizationError: LocalizedError {
    case message(String)
    case folderAccessDenied(String)
    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        case .folderAccessDenied(let name):
            return AppL10n.text("p4af8fe6e19c0", source: "폴더에 접근할 수 없습니다: \(name)") + " · " + AppL10n.text("p_folder_perm_guide", source: "시스템 설정 → 개인정보 보호 및 보안 → 파일 및 폴더에서 접근 권한을 확인하세요.")
        }
    }
    var isFolderAccessDenied: Bool { if case .folderAccessDenied = self { true } else { false } }
}

enum DuplicateDisposition: String, Codable, Sendable { case keep, folder, trash }

/// Duplicate-only organization never collects unique files into another root.
/// Photos-library contents, symbolic links and changing files are refused.
enum PhotoFolderOrganizer {
    static let duplicateDirectory = "중복사진"
    static let trashDirectoryName = "중복 사진"
    static let managedDuplicateDirectory = "중복 사진"
    static let managedMarkerValue = Data("PhotoMaster duplicate batch v2\n".utf8)
    static let marker = ".photomaster-duplicates"
    static let markerValue = Data("PhotoMaster duplicate folder v1\n".utf8)
    // Match the visual-only organizer traversal in folder_compare.rs. Keep
    // ordinary hidden photo folders visible; these names belong to macOS.
    static func excludesSystemEntry(_ name: String) -> Bool {
        name.hasPrefix("._") || [".ds_store", ".spotlight-v100", ".trashes", ".fseventsd",
                                ".temporaryitems", ".documentrevisions-v100", ".apdisk", ".volumeicon.icns",
                                "desktop.ini", "thumbs.db"]
            .contains(name.lowercased())
    }

    // Preserve the original O/T journal paths. Additional targets must never
    // share a destination, even when their relative paths are identical.
    static func rootLabel(_ index: Int) -> String {
        index == 0 ? "O" : (index == 1 ? "T" : "T\(index)")
    }

    static func independentRoots(_ roots: [URL]) -> Bool {
        var selected = Set<String>()
        for root in roots {
            let path = root.standardizedFileURL.path
            if (roots.count > 1 && path == "/") || !selected.insert(path).inserted { return false }
        }
        for path in selected {
            var parent = (path as NSString).deletingLastPathComponent
            while parent.count > 1 {
                if selected.contains(parent) { return false }
                parent = (parent as NSString).deletingLastPathComponent
            }
        }
        return true
    }

    static func validateRoots(_ roots: [URL]) throws {
        guard !roots.isEmpty else { throw OrganizationError.message(AppL10n.message("p994c084ce32b")) }
        guard independentRoots(roots) else { throw OrganizationError.message(AppL10n.message("targets.overlap")) }
    }

    static func scan(roots selected: [URL], progress: @escaping @Sendable (OrganizationScanUpdate) -> Void = { _ in }, resume: [OrganizationFile] = [], checkpoint: @escaping @Sendable (OrganizationFile) throws -> Void = { _ in }, onIssue: @escaping @Sendable (OrganizationIssue) throws -> Void = { _ in }) throws -> PhotoOrganizationPlan {
        let started=ProcessInfo.processInfo.systemUptime
        let reporter = OrganizationProgressReporter(progress)
        let roots = selected.map { $0.standardizedFileURL.resolvingSymlinksInPath() }
        try validateRoots(roots)
        let handles = try roots.map { try OrganizationRoot($0) }
        guard Set(handles.map(\.identity)).count == handles.count else {
            throw OrganizationError.message(AppL10n.message("targets.overlap"))
        }
        var listings: [[String]] = []
        var totalBytes: Int64 = 0
        var totalFiles = 0
        var skippedLibraries: [String] = []
        var issues: [OrganizationIssue] = []
        reporter.report(.init(phase: "listing", title: AppL10n.text("pc0029a087e59", source: "파일 목록 확인"), current: 0, total: 0))
        for (index, handle) in handles.enumerated() {
            let countBefore = totalFiles
            var bytes: Int64 = 0
            let paths = try handle.listing(skippedLibrary: { path in
                skippedLibraries.append("\(rootLabel(index)) / \(path)")
            }, skippedLink: { path in
                let issue = OrganizationIssue(root: index, path: path, kind: .readFailed, detail: AppL10n.text("p50d39542f9d6", source: "링크 또는 특수 파일 건너뜀: \(path)"), stage: "listing", retryable: false)
                issues.append(issue)
                try onIssue(issue)
            }) { count, size in
                bytes = size
                reporter.report(.init(phase: "listing", title: AppL10n.text("pc0029a087e59", source: "파일 목록 확인"), current: countBefore + count, total: 0))
            }
            guard totalFiles + paths.count <= 400_000 else {
                throw OrganizationError.message(AppL10n.message("pbbb89cc38d8d"))
            }
            listings.append(paths); totalFiles += paths.count; totalBytes += bytes
        }
        var files: [OrganizationFile] = []
        let previous = Dictionary(resume.map { ($0.id, $0) }, uniquingKeysWith: { a,_ in a })
        var reused = 0
        var processed = 0
        var readBytes: Int64 = 0
        var sourceReadBytes:Int64=0
        var stageStarted=ProcessInfo.processInfo.systemUptime
        NSLog("PhotoMaster scan stage listing: seconds=%.3f files=%d",stageStarted-started,totalFiles)
        reporter.report(.init(phase: "hashing", title: AppL10n.text("pd06d12532cd7", source: "동일 파일 검사"), current: 0, total: totalFiles, totalBytes: totalBytes))
        for (index, handle) in handles.enumerated() {
            for path in listings[index] {
                try Task.checkCancellation()
                let file: OrganizationFile
                var actualRead:Int64=0
                do {
                    if let cached = previous["\(index):\(path)"], try handle.matchesMetadata(cached) {
                        file = cached; reused += 1
                    } else {
                        let base = readBytes
                        file = try handle.snapshot(path, root: index) { amount in
                            actualRead=amount
                            reporter.report(.init(phase: "hashing", title: AppL10n.text("pd06d12532cd7", source: "동일 파일 검사"), current: processed, total: totalFiles,
                                                  bytesRead: base + amount, totalBytes: totalBytes, file: "\(rootLabel(index)) / \(path)"))
                        }
                    }
                } catch is CancellationError { throw CancellationError() }
                catch {
                    let issue = OrganizationIssue(root: index, path: path, kind: .readFailed, detail: error.localizedDescription)
                    issues.append(issue); try onIssue(issue); processed += 1
                    sourceReadBytes+=actualRead
                    reporter.report(.init(phase:"hashing",title:AppL10n.text("pd06d12532cd7", source: "동일 파일 검사"),current:processed,total:totalFiles,bytesRead:readBytes,totalBytes:totalBytes,file:issue.label),force:processed == totalFiles)
                    continue
                }
                files.append(file); processed += 1; readBytes += file.size
                sourceReadBytes+=actualRead
                try checkpoint(file)
                reporter.report(.init(phase: "hashing", title: AppL10n.text("pd06d12532cd7", source: "동일 파일 검사"), current: processed, total: totalFiles,
                                      bytesRead: readBytes, totalBytes: totalBytes, file: file.label), force: processed == totalFiles)
            }
        }
        let groups = Dictionary(grouping: files, by: \.digest).values.map {
            OrganizationGroup(files: $0.sorted(by: PhotoOrganizationPlan.preferred))
        }.sorted { $0.keeper.label < $1.keeper.label }
        NSLog("PhotoMaster scan stage hashing: seconds=%.3f bytes=%lld cacheHits=%d",ProcessInfo.processInfo.systemUptime-stageStarted,sourceReadBytes,reused)
        stageStarted=ProcessInfo.processInfo.systemUptime
        let duplicateTotal = groups.reduce(0) { $0 + max(0, $1.files.count - 1) }
        var compared = 0
        let compareBytes = groups.reduce(Int64(0)) { $0 + $1.files.dropFirst().reduce(Int64(0)) { $0 + $1.size } }
        var comparedBytes: Int64 = 0
        reporter.report(.init(phase: "exact", title: AppL10n.text("p64dcbe3afa7b", source: "중복 사본 내용 비교"), current: 0, total: duplicateTotal, totalBytes: compareBytes))
        for group in groups where group.files.count > 1 {
            for file in group.files.dropFirst() {
                guard try equal(group.keeper, file, handles: handles, progress: { bytes in
                    reporter.report(.init(phase: "exact", title: AppL10n.text("p64dcbe3afa7b", source: "중복 사본 내용 비교"), current: compared, total: duplicateTotal,
                                          bytesRead: comparedBytes + bytes, totalBytes: compareBytes, file: file.label))
                }) else {
                    throw OrganizationError.message(AppL10n.text("p252546cb14c5", source: "동일 파일 검증에 실패했습니다. 다시 검사하세요."))
                }
                compared += 1; comparedBytes += file.size
                sourceReadBytes+=file.size*2
                reporter.report(.init(phase: "exact", title: AppL10n.text("p64dcbe3afa7b", source: "중복 사본 내용 비교"), current: compared, total: duplicateTotal,
                                      bytesRead: comparedBytes, totalBytes: compareBytes), force: compared == duplicateTotal)
            }
        }
        NSLog("PhotoMaster scan stage exact: seconds=%.3f bytes=%lld",ProcessInfo.processInfo.systemUptime-stageStarted,comparedBytes*2)
        stageStarted=ProcessInfo.processInfo.systemUptime
        var plan = PhotoOrganizationPlan(roots: roots, rootIDs: handles.map(\.identity), files: files, groups: groups,
                                         skippedLibraries: skippedLibraries, issues: issues, listedPaths: listings, reusedFileCount: reused)
        try validate(plan, handles: handles, progress: progress)
        let finalBytes=files.reduce(Int64(0)) { $0+$1.size }
        plan.sourceReadBytes=sourceReadBytes+finalBytes
        NSLog("PhotoMaster scan stage validation: seconds=%.3f bytes=%lld sourceReadTotal=%lld",ProcessInfo.processInfo.systemUptime-stageStarted,finalBytes,plan.sourceReadBytes ?? 0)
        return plan
    }

    static func addCandidates(_ reports: [(PhotoComparisonReport, Int, Int)], to plan: PhotoOrganizationPlan) -> PhotoOrganizationPlan {
        var updated = plan
        let representatives = Dictionary(uniqueKeysWithValues: plan.groups.flatMap { group in
            group.files.map { ($0.id, group.keeper) }
        })
        var pairs: [String: OrganizationCandidate] = [:]
        var unresolved: [String: OrganizationFile] = [:]
        for (report, source, target) in reports {
            for item in report.items[0] where item.relation != "exact" {
                guard let a = representatives["\(source):\(item.origin_path)"], a.digest == item.origin_sha256 else { continue }
                if item.relation == "review" && item.matches.isEmpty { unresolved[a.id] = a }
                for match in item.matches {
                    guard let b = representatives["\(target):\(match.path)"], b.digest == match.sha256, a.digest != b.digest else { continue }
                    let preferred = [a, b].sorted(by: PhotoOrganizationPlan.preferred)
                    let candidate = OrganizationCandidate(keeper: preferred[0], duplicate: preferred[1], reason: item.explanation)
                    pairs[candidate.id] = candidate
                }
            }
        }
        updated.candidates = pairs.values.sorted { $0.id < $1.id }
        updated.unresolved = unresolved.values.sorted { $0.id < $1.id }
        return updated
    }

    static func validate(_ plan: PhotoOrganizationPlan, handles: [OrganizationRoot]? = nil,
                         progress: @escaping @Sendable (OrganizationScanUpdate) -> Void = { _ in }, phase: String = "validation",
                         verificationFiles:[OrganizationFile]? = nil) throws {
        let reporter = OrganizationProgressReporter(progress)
        reporter.report(.init(phase: phase + "-listing", title: AppL10n.text("p205eb6345db0", source: "폴더 변경 확인"), current: 0, total: 0))
        let handles = try handles ?? plan.roots.map { try OrganizationRoot($0) }
        guard !handles.isEmpty, handles.count == plan.roots.count, handles.count == plan.rootIDs.count,
              (plan.listedPaths?.count ?? handles.count) == handles.count else {
            throw OrganizationError.message(AppL10n.message("pd0da9f471479"))
        }
        for (index, root) in handles.enumerated() {
            try root.check()
            guard root.identity == plan.rootIDs[index],
                  Set(try root.listing()) == Set(plan.listedPaths?[index] ?? plan.files.filter { $0.root == index }.map(\.path)) else {
                throw OrganizationError.message(AppL10n.text("p8a62102b63f8", source: "폴더 내용이 바뀌었습니다. 다시 검사하세요."))
            }
        }
        let files=verificationFiles ?? plan.files
        let totalBytes = files.reduce(Int64(0)) { $0 + $1.size }
        var bytesRead: Int64 = 0
        reporter.report(.init(phase: phase, title: AppL10n.text("p731fffd27d28", source: "파일 변경 재확인"), current: 0, total: files.count, totalBytes: totalBytes))
        for (index, file) in files.enumerated() {
            guard handles.indices.contains(file.root) else { throw OrganizationError.message(AppL10n.message("pd0da9f471479")) }
            try handles[file.root].verify(file, progress: { bytes in
                reporter.report(.init(phase: phase, title: AppL10n.text("p731fffd27d28", source: "파일 변경 재확인"), current: index, total: files.count,
                                      bytesRead: bytesRead + bytes, totalBytes: totalBytes, file: file.label))
            })
            bytesRead += file.size
            reporter.report(.init(phase: phase, title: AppL10n.text("p731fffd27d28", source: "파일 변경 재확인"), current: index + 1, total: files.count,
                                  bytesRead: bytesRead, totalBytes: totalBytes), force: index + 1 == files.count)
        }
    }

    /// Copies and verifies all T survivors in O before any duplicate is moved.
    private static func equal(_ a: OrganizationFile, _ b: OrganizationFile, handles: [OrganizationRoot], progress: (Int64) -> Void = { _ in }) throws -> Bool {
        let left = FileHandle(fileDescriptor: try handles[a.root].openFile(a.path), closeOnDealloc: true)
        let right = FileHandle(fileDescriptor: try handles[b.root].openFile(b.path), closeOnDealloc: true)
        defer { try? left.close(); try? right.close() }
        var bytes: Int64 = 0
        var actualBytes:Int64=0
        defer { OrganizationPerformance.recorder.record("read.compare",bytes:actualBytes) }
        while true {
            let result: Bool? = try autoreleasepool {
                try Task.checkCancellation()
                let l = try left.read(upToCount: OrganizationReadPolicy.boundedChunkBytes) ?? Data()
                actualBytes += Int64(l.count)
                let r = try right.read(upToCount: OrganizationReadPolicy.boundedChunkBytes) ?? Data()
                actualBytes += Int64(r.count)
                bytes += Int64(l.count); progress(bytes)
                if l != r { return false }
                if l.isEmpty { return true }
                return nil
            }
            if let result { return result }
        }
    }
}

/// All reads/creates use directory descriptors and refuse symlink traversal.
final class OrganizationRoot {
    let url: URL
    let fd: Int32
    let identity: OrganizationRootID
    // Installed only on the operation's local descriptors. Scan and interactive
    // review never open bookmarks or inspect directory identities per file.
    var protectedInodes: Set<UInt64>?
    init(_ url: URL) throws {
        self.url = url
        fd = Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            let err = errno
            if err == EACCES || err == EPERM {
                throw OrganizationError.folderAccessDenied(url.lastPathComponent)
            }
            throw OrganizationError.message(AppL10n.text("p4af8fe6e19c0", source: "폴더에 접근할 수 없습니다: \(url.lastPathComponent)"))
        }
        var info = stat()
        guard fstat(fd, &info) == 0 else { Darwin.close(fd); throw Self.failure() }
        identity = OrganizationRootID(device: info.st_dev, inode: info.st_ino)
        do { try check() } catch { Darwin.close(fd); throw error }
    }
    deinit { Darwin.close(fd) }
    static func failure() -> OrganizationError { .message(AppL10n.text("pe0f0fe18452e", source: "파일 처리에 실패했습니다 (\(String(cString: strerror(errno)))). 다시 검사하세요.")) }
    func check() throws {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_dev == identity.device, info.st_ino == identity.inode else {
            throw OrganizationError.message(AppL10n.text("pd24bccbe6af4", source: "선택한 폴더가 바뀌었거나 연결이 끊겼습니다."))
        }
    }
    func parent(_ relative: String, create: Bool = false, forWrite: Bool = false) throws -> (Int32, String) {
        try check()
        let parts = relative.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0") }) else {
            throw OrganizationError.message(AppL10n.text("p03a2df90d53b", source: "잘못된 파일 위치입니다."))
        }
        var directory = dup(fd)
        guard directory >= 0 else { throw Self.failure() }
        do {
            let writing = create || forWrite
            if writing { try checkWritableDirectory(directory) }
            for part in parts.dropLast() {
                if part.lowercased().hasSuffix(".photoslibrary") { throw OrganizationError.message(AppL10n.text("p380052dc82a7", source: "사진 보관함 내부는 일반 폴더로 검사할 수 없습니다. ‘사진 앱 보관함’에서 시스템 사진 보관함 검사 안내를 확인하세요.")) }
                if create, mkdirat(directory, part, 0o700) != 0, errno != EEXIST { throw Self.failure() }
                let next = openat(directory, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                if next < 0, errno == EACCES || errno == EPERM { throw OrganizationError.folderAccessDenied(part) }
                guard next >= 0 else { throw OrganizationError.message(AppL10n.text("p72b1781852fc", source: "파일 경로가 바뀌었거나 링크를 포함합니다.")) }
                Darwin.close(directory); directory = next
                if writing { try checkWritableDirectory(directory) }
            }
            return (directory, parts.last!)
        } catch { Darwin.close(directory); throw error }
    }
    func openFile(_ path: String) throws -> Int32 {
        let (parent, name) = try parent(path); defer { Darwin.close(parent) }
        let file = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { throw Self.failure() }
        var info = stat()
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            Darwin.close(file); throw OrganizationError.message(AppL10n.text("p1a6ca48e847a", source: "일반 파일만 처리할 수 있습니다."))
        }
        return file
    }
    func snapshot(_ path: String, root: Int, progress: (Int64) -> Void = { _ in }) throws -> OrganizationFile {
        let file = FileHandle(fileDescriptor: try openFile(path), closeOnDealloc: true)
        defer { try? file.close() }
        var before = stat(); guard fstat(file.fileDescriptor, &before) == 0 else { throw Self.failure() }
        var hash = SHA256()
        var bytes: Int64 = 0
        defer { OrganizationPerformance.recorder.record("read."+OrganizationPerformance.readPhase,bytes:bytes) }
        while try autoreleasepool(invoking: {
            try Task.checkCancellation()
            guard let data = try file.read(upToCount: OrganizationReadPolicy.boundedChunkBytes), !data.isEmpty else { return false }
            hash.update(data: data)
            bytes += Int64(data.count); progress(bytes)
            return true
        }) {
            // FileHandle's temporary NSData must drain each chunk, even when
            // this synchronous scan runs in a long-lived detached task.
        }
        var after = stat(); guard fstat(file.fileDescriptor, &after) == 0,
            before.st_dev == after.st_dev, before.st_ino == after.st_ino, before.st_size == after.st_size,
            OrganizationFile.timespecValue(before.st_mtimespec) == OrganizationFile.timespecValue(after.st_mtimespec),
            OrganizationFile.timespecValue(before.st_ctimespec) == OrganizationFile.timespecValue(after.st_ctimespec) else {
            throw OrganizationError.message(AppL10n.text("p66a56445f9d8", source: "읽는 동안 파일이 바뀌었습니다. 다시 검사하세요."))
        }
        let date = before.st_birthtimespec.tv_sec > 0 ? before.st_birthtimespec : before.st_mtimespec
        return OrganizationFile(root: root, path: path, digest: hash.finalize().map { String(format: "%02x", $0) }.joined(),
            size: before.st_size, device: before.st_dev, inode: before.st_ino,
            modified: .init(before.st_mtimespec), changed: .init(before.st_ctimespec),
            date: Date(timeIntervalSince1970: Double(date.tv_sec) + Double(date.tv_nsec) / 1e9))
    }
    func matchesMetadata(_ file: OrganizationFile) throws -> Bool {
        let fd = try openFile(file.path); defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw Self.failure() }
        return info.st_dev == file.device && info.st_ino == file.inode && info.st_size == file.size
            && OrganizationFile.timespecValue(info.st_mtimespec) == file.modified
            && OrganizationFile.timespecValue(info.st_ctimespec) == file.changed
    }
    func verify(_ file: OrganizationFile, afterRename: Bool = false, progress: (Int64) -> Void = { _ in }) throws {
        let current = try OrganizationPerformance.$readPhase.withValue("verify") { try snapshot(file.path, root: file.root, progress: progress) }
        guard current.digest == file.digest, current.size == file.size, current.device == file.device,
              current.inode == file.inode, current.modified == file.modified,
              (afterRename || current.changed == file.changed) else {
            throw OrganizationError.message(AppL10n.text("p661d63cdb8d2", source: "검사한 파일이 바뀌었습니다: \(file.label). 다시 검사하세요."))
        }
    }
    func listing(skippedLibrary: (String) -> Void = { _ in }, skippedLink: (String) throws -> Void = { _ in }, progress: (Int, Int64) -> Void = { _, _ in }) throws -> [String] {
        try check()
        var result: [String] = []
        var entries = 0
        var bytes: Int64 = 0
        var excludedEntries = 0
        let managed = (try? markerData()) == PhotoFolderOrganizer.markerValue
        func walk(_ prefix: String, _ depth: Int) throws {
            guard depth <= 256 else { throw OrganizationError.message(AppL10n.text("p68a670bb4753", source: "폴더가 너무 깊습니다.")) }
            let directoryURL = prefix.isEmpty ? url : url.appendingPathComponent(prefix)
            let children: [String]
            do { children = try FileManager.default.contentsOfDirectory(atPath: directoryURL.path).sorted() }
            catch {
                let problem = error as NSError
                if (problem.domain == NSCocoaErrorDomain && problem.code == NSFileReadNoPermissionError) ||
                    (problem.domain == NSPOSIXErrorDomain && [Int(EACCES), Int(EPERM)].contains(problem.code)) {
                    throw OrganizationError.folderAccessDenied(directoryURL.lastPathComponent)
                }
                throw error
            }
            for child in children {
                try Task.checkCancellation()
                entries += 1
                guard entries <= 400_000 else { throw OrganizationError.message(AppL10n.text("pbbb89cc38d8d", source: "폴더를 나누어 검사하세요 (항목 한도 400,000개).")) }
                if PhotoFolderOrganizer.excludesSystemEntry(child) {
                    excludedEntries += 1
                    continue
                }
                if prefix.isEmpty && managed && child == PhotoFolderOrganizer.duplicateDirectory { continue }
                let path = prefix.isEmpty ? child : "\(prefix)/\(child)"
                let (parent, name) = try self.parent(path); defer { Darwin.close(parent) }
                var info = stat()
                guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw OrganizationRoot.failure() }
                switch info.st_mode & S_IFMT {
                case S_IFDIR:
                    if prefix == PhotoFolderOrganizer.managedDuplicateDirectory, (try? batchMarker(path)) == PhotoFolderOrganizer.managedMarkerValue { continue }
                    if child.lowercased().hasSuffix(".photoslibrary") {
                        skippedLibrary(path)
                        NSLog("PhotoMaster folder scan: skipped Photos library package %@", path)
                        continue
                    }
                    try walk(path, depth + 1)
                case S_IFREG:
                    result.append(path); bytes += info.st_size
                    progress(result.count, bytes)
                default:
                    try skippedLink(path)
                    NSLog("PhotoMaster folder scan: skipped link or special file %@", path)
                    continue
                }
            }
        }
        guard !url.path.lowercased().split(separator: "/").contains(where: { $0.hasSuffix(".photoslibrary") }) else {
            throw OrganizationError.message(AppL10n.text("p380052dc82a7", source: "사진 보관함 내부는 일반 폴더로 검사할 수 없습니다. ‘사진 앱 보관함’에서 시스템 사진 보관함 검사 안내를 확인하세요."))
        }
        try walk("", 0)
        guard result.count <= 200_000 else { throw OrganizationError.message(AppL10n.text("p96443ef547f9", source: "폴더마다 파일 200,000개까지 검사할 수 있습니다.")) }
        if excludedEntries > 0 {
            NSLog("PhotoMaster folder scan: excluded %d macOS system entries in %@", excludedEntries, url.path)
        }
        return result
    }
    private func batchMarker(_ path:String) throws -> Data {
        let file=FileHandle(fileDescriptor:try openFile(path+"/"+PhotoFolderOrganizer.marker),closeOnDealloc:true)
        defer { try? file.close() }
        return try file.read(upToCount:128) ?? Data()
    }
    private func markerData() throws -> Data {
        let file = FileHandle(fileDescriptor: try openFile("\(PhotoFolderOrganizer.duplicateDirectory)/\(PhotoFolderOrganizer.marker)"), closeOnDealloc: true)
        return try file.read(upToCount: 128) ?? Data()
    }
    func prepareDuplicateFolder() throws {
        if (try? markerData()) == PhotoFolderOrganizer.markerValue { return }
        let directory = PhotoFolderOrganizer.duplicateDirectory
        guard mkdirat(fd, directory, 0o700) == 0 else {
            throw OrganizationError.message(AppL10n.text("pb6b5558d2e9b", source: "O에 ‘중복사진’ 폴더가 이미 있습니다. 기존 폴더 이름을 바꾼 뒤 다시 검사하세요."))
        }
        let file = FileHandle(fileDescriptor: try create("\(directory)/\(PhotoFolderOrganizer.marker)"), closeOnDealloc: true)
        try file.write(contentsOf: PhotoFolderOrganizer.markerValue); try file.synchronize()
    }
    func create(_ relative: String) throws -> Int32 {
        let (parent, name) = try parent(relative, create: true); defer { Darwin.close(parent) }
        let out = openat(parent, name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard out >= 0 else { throw Self.failure() }
        return out
    }
    func copy(_ source: OrganizationFile, from other: OrganizationRoot, relative: String, destinationRoot:Int = 0,
              exclusive:Bool = false, beforePublish: (OrganizationFile,String) throws -> Void = { _,_ in },
              progress:(String,Int64)->Void = { _,_ in }) throws -> OrganizationFile {
        try other.verify(source,progress:{ progress("source-check",$0) })
        let input = FileHandle(fileDescriptor: try other.openFile(source.path), closeOnDealloc: true)
        defer { try? input.close() }
        let extensionPart = (relative as NSString).pathExtension
        let stem = extensionPart.isEmpty ? relative : String(relative.dropLast(extensionPart.count + 1))
        for suffix in 0..<(exclusive ? 1 : 10_000) {
            let candidate = suffix == 0 ? relative : "\(stem)-\(suffix)\(extensionPart.isEmpty ? "" : "." + extensionPart)"
            let (parent, name) = try parent(candidate, create: true); defer { Darwin.close(parent) }
            var existing = stat()
            if fstatat(parent, name, &existing, AT_SYMLINK_NOFOLLOW) == 0 { continue }
            guard errno == ENOENT else { throw Self.failure() }
            let temporary = ".photomaster-copy-\(UUID().uuidString)"
            let outFD = openat(parent, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard outFD >= 0 else { throw Self.failure() }
            let output = FileHandle(fileDescriptor: outFD, closeOnDealloc: true)
            defer { try? output.close() }
            defer { unlinkat(parent, temporary, 0) }
            var hash = SHA256()
            var copiedBytes:Int64 = 0
            defer { OrganizationPerformance.recorder.record("read.copy",bytes:copiedBytes) }
            while try autoreleasepool(invoking: {
                try Task.checkCancellation()
                guard let data = try input.read(upToCount: OrganizationReadPolicy.boundedChunkBytes), !data.isEmpty else { return false }
                hash.update(data: data); try output.write(contentsOf: data); copiedBytes += Int64(data.count); progress("copy",copiedBytes)
                return true
            }) {}
            guard fcopyfile(input.fileDescriptor, output.fileDescriptor, nil, copyfile_flags_t(COPYFILE_STAT | COPYFILE_XATTR)) == 0 else { throw Self.failure() }
            try output.synchronize(); try output.close()
            let written = try snapshot(parentPath(candidate, name: temporary), root: destinationRoot) { progress("copy-check",$0) }
            guard written.digest == source.digest, written.size == source.size,
                  hash.finalize().map({ String(format: "%02x", $0) }).joined() == source.digest else {
                throw OrganizationError.message(AppL10n.text("p94e3de049e0e", source: "복사한 파일의 검증에 실패했습니다."))
            }
            try other.verify(source,progress:{ progress("source-recheck",$0) }); try check()
            try beforePublish(written.relocated(root:destinationRoot,path:candidate),parentPath(candidate,name:temporary))
            guard renameatx_np(parent, temporary, parent, name, UInt32(RENAME_EXCL)) == 0 else { throw Self.failure() }
            // A successful rename alone cannot authorize removal of the source.
            let published = try snapshot(candidate, root: destinationRoot) { progress("published-check",$0) }
            guard published.device == written.device, published.inode == written.inode,
                  published.size == written.size, published.digest == written.digest,
                  published.modified == written.modified else {
                throw OrganizationError.message(AppL10n.text("p94e3de049e0e", source: "복사한 파일의 검증에 실패했습니다."))
            }
            guard fsync(parent) == 0 else { throw Self.failure() }
            return published
        }
        throw OrganizationError.message(AppL10n.text("p86ef13018a1e", source: "같은 이름의 파일이 너무 많습니다."))
    }
    private func parentPath(_ relative: String, name: String) -> String {
        let parent = (relative as NSString).deletingLastPathComponent
        return parent.isEmpty ? name : "\(parent)/\(name)"
    }
    func move(_ source: OrganizationFile, to destination: OrganizationRoot, relative: String,
              destinationRoot:Int = 0, exclusive:Bool = false, holdingName:String? = nil,
              beforePublish:(OrganizationFile,String) throws -> Void = { _,_ in },
              progress:(String,Int64)->Void = { _,_ in }) throws {
        try verify(source, afterRename: true)
        let (parent, name) = try parent(source.path,forWrite:true); defer { Darwin.close(parent) }
        // A hard link outside the selected root can alias a protected original.
        // Renaming or unlinking that file would also change the shared inode.
        var before = stat()
        guard fstatat(parent, name, &before, AT_SYMLINK_NOFOLLOW) == 0,
              before.st_dev == source.device, before.st_ino == source.inode, before.st_nlink == 1 else {
            throw OrganizationError.message(AppL10n.text("archive.linked", source: "파일이 변경되었거나 다른 위치와 연결되어 있어 이동하지 않았습니다."))
        }
        try destination.check()
        let holding = holdingName ?? ".photomaster-holding-\(UUID().uuidString)"
        guard renameatx_np(parent, name, parent, holding, UInt32(RENAME_EXCL)) == 0 else { throw Self.failure() }
        let heldPath = parentPath(source.path, name: holding)
        do {
            let held = try snapshot(heldPath, root: source.root)
            guard held.digest == source.digest, held.inode == source.inode, held.device == source.device,
                  held.size == source.size, held.modified == source.modified else {
                throw OrganizationError.message(AppL10n.text("pe5f0fbc30698", source: "이동 직전에 파일이 바뀌었습니다."))
            }
            let published = try destination.copy(held, from:self,relative:relative,destinationRoot:destinationRoot,exclusive:exclusive,beforePublish:beforePublish,progress:progress)
            try verify(held)
            var current = stat()
            guard try destination.matchesMetadata(published),
                  fstatat(parent, holding, &current, AT_SYMLINK_NOFOLLOW) == 0,
                  current.st_dev == held.device, current.st_ino == held.inode, current.st_nlink == 1 else {
                throw OrganizationError.message(AppL10n.text("pe5f0fbc30698", source: "이동 직전에 파일이 바뀌었습니다."))
            }
            guard unlinkat(parent, holding, 0) == 0 else { throw Self.failure() }
        } catch {
            // Do not overwrite a replacement at the original location.
            if renameatx_np(parent, holding, parent, name, UInt32(RENAME_EXCL)) != 0 {
                throw OrganizationError.message(AppL10n.text("p0f110f184c74", source: "처리를 멈췄습니다. 원래 위치에 새 파일이 있어 기존 파일은 임시 위치에 남겼습니다: \(url.appendingPathComponent(heldPath).path)"))
            }
            throw error
        }
    }
}

extension OrganizationFile {
    func rebased(device:Int32) -> OrganizationFile {
        .init(root:root,path:path,digest:digest,size:size,device:device,inode:inode,modified:modified,changed:changed,date:date)
    }
    func relocated(root:Int,path:String) -> OrganizationFile {
        .init(root:root,path:path,digest:digest,size:size,device:device,inode:inode,modified:modified,changed:changed,date:date)
    }
}

extension OrganizationRoot {
    func availableDestination(_ relative:String) throws -> String {
        let ext=(relative as NSString).pathExtension
        let stem=ext.isEmpty ? relative : String(relative.dropLast(ext.count+1))
        for suffix in 0..<10_000 {
            let candidate=suffix == 0 ? relative : "\(stem)-\(suffix)\(ext.isEmpty ? "" : "."+ext)"
            let (parent,name)=try parent(candidate,create:true); defer { Darwin.close(parent) }
            var info=stat()
            if fstatat(parent,name,&info,AT_SYMLINK_NOFOLLOW) == 0 { continue }
            guard errno == ENOENT else { throw Self.failure() }
            return candidate
        }
        throw OrganizationError.message(AppL10n.text("p86ef13018a1e", source: "같은 이름의 파일이 너무 많습니다."))
    }
    func prepareManagedBatch() throws -> String {
        let formatter=DateFormatter(); formatter.locale=Locale(identifier:"en_US_POSIX"); formatter.dateFormat="yyyy-MM-dd HH.mm.ss"
        let label=formatter.string(from:Date())
        for suffix in 0..<10_000 {
            let batch=PhotoFolderOrganizer.managedDuplicateDirectory+"/"+label+(suffix == 0 ? "" : " (\(suffix+1))")
            let (parent,name)=try parent(batch,create:true); defer { Darwin.close(parent) }
            if mkdirat(parent,name,0o700) != 0 { if errno == EEXIST { continue }; throw Self.failure() }
            let marker=FileHandle(fileDescriptor:try create(batch+"/"+PhotoFolderOrganizer.marker),closeOnDealloc:true)
            try marker.write(contentsOf:PhotoFolderOrganizer.managedMarkerValue); try marker.synchronize(); try marker.close()
            return batch
        }
        throw OrganizationError.message(AppL10n.text("pe870f3d1bf3a", source: "중복 사진 보관 위치를 만들 수 없습니다."))
    }
    func snapshotIfPresent(_ relative:String,root:Int) throws -> OrganizationFile? {
        let parent:Int32,name:String
        do { (parent,name)=try self.parent(relative) }
        catch { if errno == ENOENT { return nil }; throw error }
        defer { Darwin.close(parent) }
        var info=stat()
        if fstatat(parent,name,&info,AT_SYMLINK_NOFOLLOW) != 0 { if errno == ENOENT { return nil }; throw Self.failure() }
        guard info.st_mode & S_IFMT == S_IFREG else { throw OrganizationError.message(AppL10n.text("p1e5c4759f21e", source: "복구 위치에 링크 또는 다른 항목이 있습니다.")) }
        return try snapshot(relative,root:root)
    }
    func renameCaptured(_ file:OrganizationFile,to relative:String) throws {
        try verify(file,afterRename:true)
        let (fromParent,fromName)=try parent(file.path,forWrite:true); defer { Darwin.close(fromParent) }
        let (toParent,toName)=try parent(relative,create:true); defer { Darwin.close(toParent) }
        guard renameatx_np(fromParent,fromName,toParent,toName,UInt32(RENAME_EXCL)) == 0 else { throw Self.failure() }
    }
    func removeCaptured(_ file:OrganizationFile) throws {
        try verify(file,afterRename:true)
        let (parent,name)=try parent(file.path,forWrite:true); defer { Darwin.close(parent) }
        var info=stat()
        guard fstatat(parent,name,&info,AT_SYMLINK_NOFOLLOW) == 0, info.st_ino == file.inode, info.st_dev == file.device, info.st_nlink == 1,
              unlinkat(parent,name,0) == 0 else { throw Self.failure() }
    }
}
