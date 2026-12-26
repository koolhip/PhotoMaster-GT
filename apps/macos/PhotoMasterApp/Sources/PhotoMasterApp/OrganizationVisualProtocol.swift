import PhotoMasterLocalization
import Foundation
import CryptoKit
import Darwin

struct OrganizationVisualInventory: Encodable {
    let schema_version = 1
    let session_id: String
    let roots: [String]
    let root_ids: [OrganizationRootID]
    let files: [OrganizationFile]
    init(sessionID: UUID, plan: PhotoOrganizationPlan) {
        session_id=sessionID.uuidString; roots=plan.roots.map(\.path); root_ids=plan.rootIDs; files=plan.files
    }

    /// Keep the existing v1 JSON contract without materializing a 400k-entry
    /// JSONEncoder object graph and its complete Data on top of the live plan.
    func write(to output:URL) throws -> String {
        try Task.checkCancellation()
        let fd=Darwin.open(output.path,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW,0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO) }
        let handle=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        var succeeded=false
        defer { try? handle.close();if !succeeded { try? FileManager.default.removeItem(at:output) } }
        let encoder=JSONEncoder(),limit=256*1024
        var buffer=Data(),hash=SHA256()
        buffer.reserveCapacity(limit)
        func flush() throws {
            guard !buffer.isEmpty else { return }
            try handle.write(contentsOf:buffer);hash.update(data:buffer)
            buffer.removeAll(keepingCapacity:true)
        }
        func append(_ data:Data) throws {
            buffer.append(data);if buffer.count >= limit { try flush() }
        }
        try append(Data("{\"schema_version\":".utf8));try append(encoder.encode(schema_version))
        try append(Data(",\"session_id\":".utf8));try append(encoder.encode(session_id))
        try append(Data(",\"roots\":".utf8));try append(encoder.encode(roots))
        try append(Data(",\"root_ids\":".utf8));try append(encoder.encode(root_ids))
        try append(Data(",\"files\":[".utf8))
        for (i,file) in files.enumerated() {
            if i & 255 == 0 { try Task.checkCancellation() }
            if i > 0 { try append(Data([44])) }
            let data=try autoreleasepool { try encoder.encode(file) }
            try append(data)
        }
        try append(Data("]}".utf8));try flush();try Task.checkCancellation()
        let checksum=hash.finalize().map { String(format:"%02x",$0) }.joined()
        succeeded=true
        return checksum
    }
}

/// Nothing is published until a matching, successful terminal record is seen.
final class OrganizationVisualAccumulator: @unchecked Sendable {
    private let lock=NSLock()
    private let sessionID: String
    private let expectedFiles: Int
    private var begun=false, completed=false
    private var pairs: [(String,String,String)]=[]
    private var issues: [OrganizationIssue]=[]
    private(set) var decoded=0, cacheHits=0
    init(sessionID:UUID,files:Int) { self.sessionID=sessionID.uuidString; expectedFiles=files }
    func append(_ data:Data) throws {
        lock.lock(); defer { lock.unlock() }
        guard let record=try JSONSerialization.jsonObject(with:data) as? [String:Any],
              record["schema_version"] as? Int == 1, record["session_id"] as? String == sessionID,
              let event=record["event"] as? String, !completed else { throw OrganizationError.message(AppL10n.text("p6616f6728a9d", source: "사진 분석기 응답 버전 또는 세션이 맞지 않습니다.")) }
        switch event {
        case "begin":
            guard !begun, record["source_files"] as? Int == expectedFiles else { throw OrganizationError.message(AppL10n.text("p9480e140445a", source: "사진 분석 목록이 맞지 않습니다.")) }
            begun=true
        case "candidate":
            guard begun, pairs.count < 10_000, let a=record["first"] as? String, let b=record["second"] as? String,
                  a != b, let reason=record["reason"] as? String else { throw OrganizationError.message(AppL10n.text("p69b79abab239", source: "사진 후보 응답을 확인할 수 없습니다.")) }
            pairs.append((a,b,reason))
        case "issue":
            guard begun, issues.count < 400_000, let root=record["root"] as? Int, root >= 0,
                  let path=record["path"] as? String, let kind=record["kind"] as? String,
                  let code=OrganizationIssue.Kind(rawValue:kind), let detail=record["detail"] as? String else {
                throw OrganizationError.message(AppL10n.text("pfc92ffaf240b", source: "사진 분석 오류 기록을 확인할 수 없습니다."))
            }
            issues.append(.init(root:root,path:path,kind:code,detail:detail,stage:"visual",retryable:code != .visualUnsupported))
        case "complete":
            guard begun, record["source_files"] as? Int == expectedFiles, record["candidate_pairs"] as? Int == pairs.count,
                  record["source_hash_reads"] as? Int == 0, let decoded=record["decoded_images"] as? Int, decoded >= 0,
                  let hits=record["cache_hits"] as? Int, hits >= 0 else { throw OrganizationError.message(AppL10n.text("p476106d66ed1", source: "사진 분석 완료 기록을 확인할 수 없습니다.")) }
            completed=true; self.decoded=decoded; cacheHits=hits
        default: throw OrganizationError.message(AppL10n.text("p7a6ae3448019", source: "지원하지 않는 사진 분석 응답입니다."))
        }
    }
    func finish(plan:PhotoOrganizationPlan) throws -> PhotoOrganizationPlan {
        lock.lock(); defer { lock.unlock() }
        guard begun,completed else { throw OrganizationError.message(AppL10n.text("p47dd51b48867", source: "사진 분석이 완료되지 않았습니다. 정확 검사 결과는 유지됩니다.")) }
        let files=Dictionary(uniqueKeysWithValues:plan.files.map { ($0.id,$0) })
        let representatives=Dictionary(uniqueKeysWithValues:plan.groups.map { ($0.id,$0.keeper) })
        var result=plan, candidates:[String:OrganizationCandidate]=[:]
        for (first,second,reason) in pairs {
            guard let a=files[first],let b=files[second],let x=representatives[a.digest],let y=representatives[b.digest],x.digest != y.digest else {
                throw OrganizationError.message(AppL10n.text("p3f0635c68cf3", source: "검사 목록 밖의 사진 후보가 응답에 포함됐습니다."))
            }
            let preferred=[x,y].sorted(by:PhotoOrganizationPlan.preferred)
            let candidate=OrganizationCandidate(keeper:preferred[0],duplicate:preferred[1],reason:reason)
            candidates[candidate.id]=candidate
        }
        for issue in issues where !plan.roots.indices.contains(issue.root) || files["\(issue.root):\(issue.path)"] == nil { throw OrganizationError.message(AppL10n.text("p741f6a65cb3c", source: "검사 목록 밖의 분석 오류입니다.")) }
        result.candidates=candidates.values.sorted { $0.id < $1.id }
        result.issues=plan.issues.filter { $0.stage != "visual" } + Dictionary(issues.map { ($0.id,$0) },uniquingKeysWith:{ _,b in b }).values.sorted { $0.id < $1.id }
        result.unresolved=result.issues.compactMap { files["\($0.root):\($0.path)"] }
        return result
    }
}
