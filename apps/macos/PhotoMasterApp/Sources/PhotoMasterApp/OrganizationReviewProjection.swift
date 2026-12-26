import PhotoMasterLocalization
import Foundation
import Darwin

/// Both operands are already canonically decomposed and lowercased by the
/// search index. Literal UTF-8 matching avoids repeating Unicode collation for
/// every file. Paths cannot contain NUL; reject it rather than truncating a query.
struct OrganizationSearchNeedle: Sendable {
    private let bytes: [CChar]
    private let valid: Bool
    private let query: String
    init(_ normalized: String) {
        bytes = Array(normalized.utf8CString)
        valid = !normalized.isEmpty && !normalized.utf8.contains(0)
        query = normalized
    }
    func matches(_ normalized: String) -> Bool {
        guard valid else { return false }
        return bytes.withUnsafeBufferPointer { pattern in
            normalized.withCString { text in
                if strlen(text) != normalized.utf8.count { return normalized.contains(query) }
                guard strstr(text, pattern.baseAddress!) != nil else { return false }
                // Preserve grapheme boundaries (accented letters and emoji ZWJ
                // sequences) rather than treating partial UTF-8 matches as hits.
                return normalized.utf8.allSatisfy { $0 < 128 } || normalized.contains(query)
            }
        }
    }
}

struct OrganizationSearchPath: Sendable {
    let root: Int
    let name: String
}

/// Derived positions and strings only. Persisted plans and file payloads stay unchanged.
struct OrganizationResultIndex:Sendable {
    let filePositions:[String:Int]
    let groupPositions:[String:Int]
    let candidatePositions:[String:Int]
    let issuePositions:[String:Int]
    let duplicateGroups:[Int]
    let duplicateCount:Int
    let priority:[Int]
    private let paths:[[String:String]]
    private let issueSearch:[String]
    let groupSearchPaths:[[OrganizationSearchPath]]
    let actionIndex:OrganizationActionIndex?
    init(plan:PhotoOrganizationPlan) throws {
        var files:[String:Int]=[:],names=plan.roots.map { _ in [String:String]() },identifiers:[String]=[]
        files.reserveCapacity(plan.files.count)
        identifiers.reserveCapacity(plan.files.count)
        for (i,file) in plan.files.enumerated() {
            if i & 255 == 0 { try Task.checkCancellation() }
            let id=file.id;files[id]=i;identifiers.append(id)
            names[file.root][file.path]=file.path.decomposedStringWithCanonicalMapping.lowercased()
        }
        filePositions=files; paths=names
        var groups:[String:Int]=[:],candidates:[String:Int]=[:],issues:[String:Int]=[:],duplicatePositions:[Int]=[],normalizedIssues:[String]=[]
        var searchGroups:[[OrganizationSearchPath]]=[],copyCount=0
        searchGroups.reserveCapacity(plan.groups.count)
        for (i,group) in plan.groups.enumerated() {
            if i & 255 == 0 { try Task.checkCancellation() }
            if groups[group.id] == nil { groups[group.id]=i }
            if group.files.count > 1 { duplicatePositions.append(i);copyCount+=group.files.count-1 }
            searchGroups.append(group.files.count > 1 ? group.files.map {
                .init(root:$0.root,name:names[$0.root][$0.path] ?? $0.path.decomposedStringWithCanonicalMapping.lowercased())
            } : [])
        }
        var candidateIDs:[String]=[]
        candidateIDs.reserveCapacity(plan.candidates.count)
        for (i,pair) in plan.candidates.enumerated() {
            if i & 255 == 0 { try Task.checkCancellation() }
            let id=pair.id;candidateIDs.append(id)
            if candidates[id] == nil { candidates[id]=i }
        }
        for (i,issue) in plan.issues.enumerated() {
            if i & 255 == 0 { try Task.checkCancellation() }
            if issues[issue.id] == nil { issues[issue.id]=i }
            normalizedIssues.append((issue.displayLabel+" "+issue.detail+" "+plan.roots[issue.root].appendingPathComponent(issue.path).path).decomposedStringWithCanonicalMapping.lowercased())
        }
        groupPositions=groups;candidatePositions=candidates;issuePositions=issues
        // Surface the groups needing a manual decision first. Preserve order within each section.
        if plan.roots.count > 2 {
            duplicateGroups = duplicatePositions.filter { !plan.groups[$0].containsOrigin } +
                              duplicatePositions.filter { plan.groups[$0].containsOrigin }
        } else { duplicateGroups=duplicatePositions }
        issueSearch=normalizedIssues
        duplicateCount=copyCount
        groupSearchPaths=searchGroups
        let order=try OrganizationCancellation.sorted(Array(plan.files.indices)) { PhotoOrganizationPlan.preferred(plan.files[$0],plan.files[$1]) }
        priority=order
        actionIndex=try OrganizationActionIndex(plan:plan,positions:files,ids:identifiers,priority:order,candidateIDs:candidateIDs)
        try Task.checkCancellation()
    }
    func name(_ file:OrganizationFile) -> String { paths[file.root][file.path] ?? file.path.decomposedStringWithCanonicalMapping.lowercased() }
    func matchesIssue(_ position:Int,needle:OrganizationSearchNeedle) -> Bool { needle.matches(issueSearch[position]) }
    func group(_ id:String?,plan:PhotoOrganizationPlan) -> OrganizationGroup? { guard let id,let i=groupPositions[id] else { return nil }; return plan.groups[i] }
    func candidate(_ id:String?,plan:PhotoOrganizationPlan) -> OrganizationCandidate? { guard let id,let i=candidatePositions[id] else { return nil }; return plan.candidates[i] }
    func file(_ id:String?,plan:PhotoOrganizationPlan) -> OrganizationFile? { guard let id,let i=filePositions[id] else { return nil }; return plan.files[i] }
}
typealias OrganizationSearchIndex=OrganizationResultIndex

enum OrganizationReviewFilter:String,CaseIterable,Sendable {
    case photos,issues
    var title:String { self == .photos ? AppL10n.text("p0e570753f6f8", source: "사진 비교") : AppL10n.text("p9b57f6952ad2", source: "검사 문제") }
}

/// Counts all matches, retaining only the requested and final page positions.
struct OrganizationPageWindow:Sendable {
    let positions:[Int]
    let total:Int
    let page:Int
    static func select(count:Int,page:Int,unfiltered:Bool,matches:(Int)->Bool) -> Self {
        let requested=max(0,page)
        if unfiltered {
            let current=min(requested,max(0,(count-1)/50)),start=current*50
            return .init(positions:Array(start..<min(start+50,count)),total:count,page:current)
        }
        var total=0,visible:[Int]=[],last:[Int]=[]
        visible.reserveCapacity(50); last.reserveCapacity(50)
        for i in 0..<count {
            if i & 255 == 0, Task.isCancelled { return .init(positions:[],total:0,page:0) }
            guard matches(i) else { continue }
            if total/50 == requested { visible.append(i) }
            if total%50 == 0 { last.removeAll(keepingCapacity:true) }
            last.append(i); total+=1
        }
        let current=min(requested,max(0,(total-1)/50))
        return .init(positions:current == requested ? visible : last,total:total,page:current)
    }
}

extension PhotoOrganizationPlan {
    func comparisonFile(_ representative:OrganizationFile,review:OrganizationReviewState,index:OrganizationResultIndex?=nil) -> OrganizationFile {
        let group=index?.group(representative.digest,plan:self) ?? groups.first { $0.id == representative.digest }
        guard let group else { return representative }
        if let file=index?.file(review.keepers[group.id],plan:self),file.digest == group.id { return file }
        return group.files.first { $0.id == review.keepers[group.id] } ?? group.keeper
    }
}

struct OrganizationReviewProjection:Sendable {
    let entries:[PhotoReviewEntry]
    let total:Int
    let page:Int
    static func page(plan:PhotoOrganizationPlan,review:OrganizationReviewState,actions:OrganizationActions?,category:PhotoReviewCategory,query:String,page:Int,index:OrganizationSearchIndex?=nil,filter:OrganizationReviewFilter?=nil) -> Self {
        OrganizationPerformance.measure("projection.compute") {
            let needle=query.decomposedStringWithCanonicalMapping.lowercased()
            let matcher=OrganizationSearchNeedle(needle)
            let spansPath=needle.contains("/")
            let paths=plan.roots.map { $0.path.decomposedStringWithCanonicalMapping.lowercased() }
            let rootMatches=paths.map { !needle.isEmpty && matcher.matches($0) }
            func matchesPath(_ path:String,root:Int) -> Bool {
                if needle.isEmpty || rootMatches[root] { return true }
                if matcher.matches(path) { return true }
                guard spansPath else { return false }
                return matcher.matches(paths[root]+"/"+path) || matcher.matches(PhotoFolderOrganizer.rootLabel(root).lowercased()+" / "+path)
            }
            func matches(_ file:OrganizationFile) -> Bool {
                matchesPath(index?.name(file) ?? file.path.decomposedStringWithCanonicalMapping.lowercased(),root:file.root)
            }
            func project(_ window:OrganizationPageWindow,row:(Int)->PhotoReviewEntry) -> Self {
                let entries=window.positions.map(row)
                OrganizationPerformance.recorder.record("projection.rows",items:entries.count)
                return .init(entries:entries,total:window.total,page:window.page)
            }
            switch category {
            case .duplicates:
                let positions=index?.duplicateGroups ?? plan.groups.indices.filter { plan.groups[$0].files.count > 1 }
                let window=OrganizationPageWindow.select(count:positions.count,page:page,unfiltered:needle.isEmpty) { i in
                    if let index { return index.groupSearchPaths[positions[i]].contains { matchesPath($0.name,root:$0.root) } }
                    return plan.groups[positions[i]].files.contains(where:matches)
                }
                return project(window) { i in
                    let group=plan.groups[positions[i]],keeper=group.files.first { $0.id == review.keepers[group.id] } ?? group.keeper
                    return .init(id:group.id,title:keeper.displayLabel,detail:AppL10n.message(group.containsOrigin ? "personal.exact" : "personal.comparison") + " · " + AppL10n.text("pa95fc615dfd5", source: "동일 파일 \(group.files.count)개 · 사본 \(group.files.count-1)개"),previewFile:keeper)
                }
            case .candidates:
                let photoCount=filter == .issues ? 0 : plan.candidates.count
                let issueCount=filter == .photos ? 0 : plan.issues.count
                let window=OrganizationPageWindow.select(count:photoCount+issueCount,page:page,unfiltered:needle.isEmpty) { i in
                    if i < photoCount { let pair=plan.candidates[i]; return matches(pair.keeper) || matches(pair.duplicate) }
                    let position=i-photoCount,issue=plan.issues[position]
                    return index?.matchesIssue(position,needle:matcher) ?? matcher.matches((issue.displayLabel+" "+issue.detail+" "+plan.roots[issue.root].appendingPathComponent(issue.path).path).decomposedStringWithCanonicalMapping.lowercased())
                }
                return project(window) { i in
                    if i < photoCount {
                        let pair=plan.candidates[i]
                        return .init(id:pair.id,title:pair.duplicate.displayLabel,detail:review.selectedCandidates.contains(pair.id) ? AppL10n.text("p14288e704eaa", source: "선택한 사진만 보관") : AppL10n.text("p9dbd248d59d0", source: "사본 처리 선택 안 됨"),previewFile:pair.duplicate)
                    }
                    let issue=plan.issues[i-photoCount]
                    return .init(id:"issue:"+issue.id,title:issue.displayLabel,detail:issue.kind.title+" · "+(issue.kind == .readFailed || issue.kind == .accessRequired ? AppL10n.text("p2f853e7d9cdf", source: "처리 제외") : AppL10n.text("p1d2d94b99256", source: "내용 검증 결과 유지")))
                }
            case .unresolved:return .init(entries:[],total:0,page:0)
            }
        }
    }
}

extension OrganizationIssue.Kind {
    var title:String {
        switch self {
        case .readFailed:AppL10n.text("p22257350249d", source: "원본 읽기 실패")
        case .visualUnsupported:AppL10n.text("p83b9bc303c64", source: "유사 분석 미지원")
        case .previewFailed:AppL10n.text("p32151ef4e84c", source: "미리보기 분석 실패")
        case .searchLimited:AppL10n.text("pe6c84bca835f", source: "유사 검색 범위 제한")
        case .accessRequired:AppL10n.text("p0144a83b2329", source: "접근 권한 확인 필요")
        }
    }
}
