import PhotoMasterLocalization
import Foundation
import CryptoKit

/// The file rows are the snapshot authority; a plan stores their ordered IDs
/// rather than encoding the same 400k snapshots again inside every group.
struct OrganizationStoredPlan: Codable {
    static let currentVersion=4
    let schemaVersion:Int
    let roots:[URL]
    let rootIDs:[OrganizationRootID]
    let fileIDs:[String]
    let fileProofs:[String]
    let groups:[[String]]
    struct Pair:Codable { let first:String; let second:String; let reason:String }
    let candidates:[Pair]
    let unresolved:[String]
    let skippedLibraries:[String]
    let issues:[OrganizationIssue]
    let listedPaths:[[String]]?
    let reusedFileCount:Int
    let sourceReadBytes:Int64?
    init(_ plan:PhotoOrganizationPlan) {
        schemaVersion=Self.currentVersion; roots=plan.roots; rootIDs=plan.rootIDs
        fileIDs=plan.files.map(\.id); groups=plan.groups.map { $0.files.map(\.id) }
        fileProofs=plan.files.map { Self.proof($0) }
        candidates=plan.candidates.map { .init(first:$0.keeper.id,second:$0.duplicate.id,reason:$0.reason) }
        unresolved=plan.unresolved.map(\.id); skippedLibraries=plan.skippedLibraries; issues=plan.issues
        listedPaths=plan.listedPaths; reusedFileCount=plan.reusedFileCount; sourceReadBytes=plan.sourceReadBytes
    }
    func hydrate(_ records:[OrganizationFile]) throws -> PhotoOrganizationPlan {
        guard schemaVersion == Self.currentVersion,fileIDs.count == fileProofs.count else { throw OrganizationError.message(AppL10n.text("pf5b66404f4ee", source: "알 수 없거나 불완전한 검사 결과 버전입니다. 기록은 보존됩니다.")) }
        let byID=Dictionary(records.map { ($0.id,$0) },uniquingKeysWith:{ a,_ in a })
        let valid=Set(zip(fileIDs,fileProofs).compactMap { id,proof -> String? in
            guard let file=byID[id],Self.proof(file,legacyDevice:schemaVersion == 2) == proof else { return nil }
            return id
        })
        func file(_ id:String) throws -> OrganizationFile {
            guard let value=byID[id] else { throw OrganizationError.message(AppL10n.text("p2897ca677139", source: "검사 파일 기록이 불완전합니다. 새로 검사하세요.")) }
            return value
        }
        guard groups.allSatisfy({ !$0.isEmpty }) else { throw OrganizationError.message(AppL10n.text("p5d9e4f88171f", source: "중복 묶음 기록이 불완전합니다.")) }
        return try PhotoOrganizationPlan(roots:roots,rootIDs:rootIDs,files:fileIDs.filter { valid.contains($0) }.map(file),
            groups:groups.filter { $0.allSatisfy { valid.contains($0) } }.map { .init(files:try $0.map(file)) },
            candidates:candidates.filter { valid.contains($0.first) && valid.contains($0.second) }.map { .init(keeper:try file($0.first),duplicate:try file($0.second),reason:$0.reason) },
            unresolved:unresolved.filter { valid.contains($0) }.map(file),skippedLibraries:skippedLibraries,
            issues:issues.filter { valid.contains("\($0.root):\($0.path)") },listedPaths:listedPaths,
            reusedFileCount:reusedFileCount,sourceReadBytes:sourceReadBytes)
    }
    private static func proof(_ file:OrganizationFile,legacyDevice:Bool = false) -> String {
        // Volume UUID and persistent directory identity are checked by the
        // session before resume. st_dev can legitimately change on remount.
        let prefix="\(file.id)\0\(file.digest)\0\(file.size)\0"+(legacyDevice ? "\(file.device)\0" : "")
        let value=prefix+"\(file.inode)\0\(file.modified.seconds):\(file.modified.nanos)\0\(file.changed.seconds):\(file.changed.nanos)\0\(file.date.timeIntervalSinceReferenceDate.bitPattern)"
        return Data(SHA256.hash(data:Data(value.utf8))).base64EncodedString()
    }
}
