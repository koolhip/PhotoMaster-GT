import PhotoMasterLocalization
import Foundation
import PhotoKitBridge
import Photos
import Darwin

// A match is one native resource, never an assertion that an entire edited/Live Photo asset is redundant.
enum LibraryFolderCategory: String, CaseIterable, Sendable {
    case inLibrary, folderOnly, similar, unresolved
    var title: String {
        switch self {
        case .inLibrary: AppL10n.text("pd8d258092b76", source: "보관함에 있음")
        case .folderOnly: AppL10n.text("pa99d7e6d3d0e", source: "폴더에만 있음")
        case .similar: AppL10n.text("p8de60f2e227a", source: "비슷한 사진")
        case .unresolved: AppL10n.text("p298859a04696", source: "확인 불가")
        }
    }
}
struct LibraryFolderMatch: Sendable {
    let item: LibraryScanItem
    let resource: LibraryResourceSignature
    var resourceIndex: Int = 0
    var roleLabel: String {
        switch resource.role {
        case 1: AppL10n.text("p9526555a359f", source: "원본 사진")
        case 2: AppL10n.text("p1ebb51749b62", source: "원본 영상")
        case 9: AppL10n.text("p392ced3cdac0", source: "Live Photo 영상")
        case 5, 6: AppL10n.text("peb36205df5e8", source: "편집본")
        case 4: AppL10n.text("p59a2992927bc", source: "대체 사진")
        case 7: AppL10n.text("pa24ddd497eac", source: "편집 정보")
        default: AppL10n.text("pcf10f9dc523b", source: "보관함 리소스")
        }
    }
}
struct LibraryFolderEntry: Identifiable, Sendable {
    let id: String
    let path: String
    let file: OrganizationFile?
    var category: LibraryFolderCategory
    var match: LibraryFolderMatch?
    var candidate: LibraryScanItem?
    var detail: String
    var byteVerified = false
}
struct LibraryFolderComparisonReport: Sendable, Identifiable {
    let id = UUID()
    let library: LibraryScanReport
    let folder: PhotoOrganizationPlan
    var entries: [LibraryFolderEntry]
    let visualAnalyzed: Bool
    let visualSearchLimited: Bool
    private(set) var positions: [LibraryFolderCategory: [Int]] = [:]
    private(set) var byID: [String: Int] = [:]
    init(library: LibraryScanReport, folder: PhotoOrganizationPlan, entries: [LibraryFolderEntry], visualAnalyzed: Bool, visualSearchLimited: Bool = false) {
        self.library=library; self.folder=folder; self.entries=entries; self.visualAnalyzed=visualAnalyzed; self.visualSearchLimited=visualSearchLimited
        reindex()
    }
    mutating func reindex() {
        positions=[:]; byID=[:]
        for (i,entry) in entries.enumerated() { positions[entry.category,default:[]].append(i); byID[entry.id]=i }
    }
    func rows(in category: LibraryFolderCategory) -> [LibraryFolderEntry] { (positions[category] ?? []).map { entries[$0] } }
    func count(_ category: LibraryFolderCategory) -> Int { positions[category]?.count ?? 0 }
    func entry(_ id: String?) -> LibraryFolderEntry? { guard let id, let i=byID[id] else { return nil }; return entries[i] }
    func page(category: LibraryFolderCategory, query: String, page: Int) -> OrganizationReviewProjection {
        let indices=positions[category] ?? []
        let needle=query.decomposedStringWithCanonicalMapping.lowercased()
        let window=OrganizationPageWindow.select(count:indices.count,page:page,unfiltered:query.isEmpty) { i in
            let e=entries[indices[i]]
            return (folder.roots[0].appendingPathComponent(e.path).path+" "+(e.match?.item.filename ?? e.candidate?.filename ?? "")).decomposedStringWithCanonicalMapping.lowercased().contains(needle)
        }
        return .init(entries:window.positions.map { let e=entries[indices[$0]]; return .init(id:e.id,title:(e.path as NSString).lastPathComponent,detail:e.detail) },total:window.total,page:window.page)
    }
    var summary: String { AppL10n.text("pc7b5550c8550", source: "보관함에 있음 \(count(.inLibrary))개 · 폴더에만 있음 \(count(.folderOnly))개 · 비슷한 사진 \(count(.similar))개 · 확인 불가 \(count(.unresolved))개 · 읽기 전용") }
}

enum LibraryFolderComparator {
    struct ContentKey: Hashable { let digest: String; let bytes: UInt64 }
    static func compare(library: LibraryScanReport, folder: PhotoOrganizationPlan,
                        visuals: [String: LibraryVisualSignature] = [:], visualIssues: [String: String] = [:],
                        visualAnalyzed: Bool = false) throws -> LibraryFolderComparisonReport {
        var contents: [ContentKey: LibraryFolderMatch] = [:]
        var buckets: [UInt64: [Int]] = [:]
        var limited=false
        let fullCoverage=library.access == .full && library.inspected == library.items.count && library.items.allSatisfy { $0.resources?.isEmpty == false }
        for (i,item) in library.items.enumerated() {
            if i & 255 == 0 { try Task.checkCancellation() }
            for (resourceIndex,resource) in (item.resources ?? []).enumerated() {
                let key=ContentKey(digest:resource.digest,bytes:resource.bytes)
                if contents[key] == nil { contents[key] = .init(item:item,resource:resource,resourceIndex:resourceIndex) }
            }
            if visualAnalyzed, item.mediaType == 1, let feature=item.visual {
                for key in feature.bucketKeys {
                    if buckets[key,default:[]].count < 128 { buckets[key,default:[]].append(i) } else { limited=true }
                }
            }
        }
        var entries: [LibraryFolderEntry] = []
        for (i,file) in folder.files.enumerated() {
            if i & 255 == 0 { try Task.checkCancellation() }
            let key=ContentKey(digest:file.digest,bytes:UInt64(clamping:file.size))
            if let match=contents[key] {
                entries.append(.init(id:file.id,path:file.path,file:file,category:.inLibrary,match:match,detail:AppL10n.text("pd697fecef72e", source: "\(match.roleLabel)와 파일 내용 일치")))
                continue
            }
            var candidate: LibraryScanItem?
            if let feature=visuals[file.id] {
                var checked=Set<Int>()
                outer: for key in feature.bucketKeys {
                    for j in buckets[key] ?? [] where checked.insert(j).inserted {
                        if let other=library.items[j].visual, feature.resembles(other) { candidate=library.items[j]; break outer }
                    }
                }
            }
            let category: LibraryFolderCategory = candidate != nil ? .similar : (fullCoverage ? .folderOnly : .unresolved)
            var detail = candidate != nil ? AppL10n.text("p76c2ebb8c6b0", source: "내용이 같은 파일은 확인되지 않았습니다 · 사진 비교 필요") : (fullCoverage ? AppL10n.text("p5f04618a665d", source: "검사한 보관함에 같은 내용의 파일이 없습니다") : AppL10n.text("pced32bac9eff", source: "보관함 전체를 읽지 못해 존재 여부를 확정할 수 없습니다"))
            if let issue=visualIssues[file.id] { detail += " · "+issue }
            entries.append(.init(id:file.id,path:file.path,file:file,category:category,candidate:candidate,detail:detail))
        }
        for issue in folder.issues {
            entries.append(.init(id:"issue:"+issue.id,path:issue.path,file:nil,category:.unresolved,detail:issue.detail))
        }
        return .init(library:library,folder:folder,entries:entries,visualAnalyzed:visualAnalyzed,visualSearchLimited:limited)
    }
}

/// Reads through a no-symlink directory handle, and checks both content and identity again at EOF.
final class LibraryFolderFileWitness: @unchecked Sendable {
    private let root: OrganizationRoot
    private let file: OrganizationFile
    private let fd: Int32
    private let lock=NSLock()
    private var valid=true
    init(root url: URL, identity: OrganizationRootID, file: OrganizationFile) throws {
        root=try OrganizationRoot(url)
        guard root.identity == identity else { throw OrganizationError.message(AppL10n.text("pf4ef98e2c510", source: "비교 폴더가 바뀌었습니다. 다시 검사하세요.")) }
        self.file=file; fd=try root.openFile(file.path)
        var info=stat()
        guard fstat(fd,&info) == 0, info.st_dev == file.device, info.st_ino == file.inode,
              info.st_size == file.size, OrganizationFile.timespecValue(info.st_mtimespec) == file.modified,
              OrganizationFile.timespecValue(info.st_ctimespec) == file.changed else { Darwin.close(fd); throw OrganizationError.message(AppL10n.text("p1df7022264bd", source: "비교할 파일이 변경되었습니다.")) }
    }
    deinit { Darwin.close(fd) }
    func accept(_ data: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard valid else { return false }
        valid=data.withUnsafeBytes { source in
            var offset=0
            var buffer=[UInt8](repeating:0,count:min(1024*1024,max(1,data.count)))
            while offset < data.count {
                let count=Darwin.read(fd,&buffer,min(buffer.count,data.count-offset))
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { return false }
                guard buffer.withUnsafeBytes({ memcmp($0.baseAddress!,source.baseAddress!.advanced(by:offset),count) == 0 }) else { return false }
                offset+=count
            }
            return true
        }
        return valid
    }
    func finish() throws {
        lock.lock(); defer { lock.unlock() }
        var byte: UInt8=0
        var n: Int
        repeat { n=Darwin.read(fd,&byte,1) } while n < 0 && errno == EINTR
        guard valid, n == 0 else { throw OrganizationError.message(AppL10n.text("pebcd54d766d1", source: "보관함과 폴더의 실제 파일 내용이 일치하지 않습니다. 다시 검사하세요.")) }
        try root.verify(file)
    }
}
