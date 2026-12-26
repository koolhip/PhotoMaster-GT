import PhotoMasterLocalization
import Foundation

struct PhotoComparisonReport: Sendable {
    struct Counts: Decodable, Sendable {
        let exact: Int
        let transformed: Int
        let review: Int
        let absent: Int
        var total: Int { exact + transformed + review + absent }
    }
    struct Evidence: Decodable, Sendable {
        let accepted: Bool
        let transform: Int
        let hamming: Int
        let ssim: Double
        let minimum_ssim: Double
        let color_error: Double
        let maximum_local_error: Double
    }
    struct Match: Decodable, Sendable {
        let path: String
        let sha256: String
        let reason: String
        let detail: Evidence?
    }
    struct Item: Decodable, Sendable, Identifiable {
        let event: String
        let copy_index: Int
        let origin_path: String
        let origin_sha256: String
        let relation: String
        let matches: [Match]
        let locations_total: Int
        let reason: String
        var id: String { "\(copy_index):\(origin_path)" }
        var label: String {
            switch relation {
            case "exact": AppL10n.text("pa6a4049c9149", source: "동일 파일")
            case "transformed": AppL10n.text("p669983a0488d", source: "변형 후보")
            case "review": AppL10n.text("p84dd6e381dca", source: "확인 필요")
            default: AppL10n.text("p72ea3d64ace5", source: "없음")
            }
        }
        var explanation: String {
            switch reason {
            case "full_bytes_equal": AppL10n.text("p569979f994ef", source: "이름과 위치에 관계없이 파일 전체의 바이트가 같습니다.")
            case "visual_candidate_not_identity": AppL10n.text("p77ed52f25711", source: "회전·축소·재압축한 버전일 수 있습니다. 원본 전체의 동일성을 보장하지 않습니다.")
            case "candidate_search_limit": AppL10n.text("p42a40e57b9b8", source: "후보 검색 제한에 도달하여 확인을 마치지 못했습니다.")
            case "local_or_color_difference": AppL10n.text("p915215db80f9", source: "색상 또는 일부 영역의 차이가 있어 확인이 필요합니다.")
            case "comparison_analysis_incomplete": AppL10n.text("p8486897b4b24", source: "대조군에 분석하지 못한 사진이 있어 없다고 확정할 수 없습니다.")
            case "insufficient_image_features": AppL10n.text("p720922953104", source: "사진의 특징이 적거나 크기가 작아 구별하기 어렵습니다.")
            case "image_analysis_unavailable": AppL10n.text("p26e8da97e582", source: "사진 분석기를 사용할 수 없습니다. 정확한 파일 비교만 수행했습니다.")
            case "unsupported_or_invalid_image", "encoded_image_limit", "image_worker_timeout": AppL10n.text("p16dc14a8840d", source: "이 사진의 형식·크기 또는 처리 제한 때문에 사진 분석을 완료하지 못했습니다.")
            default: relation == "review" ? AppL10n.text("p4121876818c7", source: "사진 분석을 완전히 확인하지 못했습니다. 직접 확인해 주세요.") : AppL10n.text("p6964ac0b3b5e", source: "지원하는 비교에서 일치 파일이나 사진 후보를 찾지 못했습니다.")
            }
        }
    }
    struct Summary: Decodable, Sendable {
        let event: String
        let schema_version: Int
        let algorithm_version: String
        let preprocessing_version: String
        let source_files: Int
        let source_bytes: String
        let copies: [Counts]
        let cache_hits: Int
        let decoded_images: Int
    }
    let summary: Summary
    let items: [[Item]]
    var source_files: Int { summary.source_files }
    var source_bytes: String { summary.source_bytes }
    var copies: [Counts] { summary.copies }
    var duplicateGroups: [[Item]] {
        Dictionary(grouping: items[0].filter { $0.relation == "exact" }, by: \.origin_sha256)
            .values.map { $0.sorted { $0.origin_path < $1.origin_path } }
            .sorted { $0[0].origin_path < $1[0].origin_path }
    }
    var extraDuplicateFiles: Int { duplicateGroups.reduce(0) { $0 + max(0, $1.count - 1) } }
}

/// Provisional streamed items stay off the visible model until the process has
/// exited successfully and cancellation has lost the final commit boundary.
final class PhotoComparisonAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [[PhotoComparisonReport.Item]] = [[], []]
    private var paths: [Set<String>] = [[], []]
    private var evidenceCount = 0
    private var summary: PhotoComparisonReport.Summary?
    private let decoder = JSONDecoder()
    private let singleFolder: Bool
    init(singleFolder: Bool = false) { self.singleFolder = singleFolder }
    private static func path(_ value: String) -> Bool {
        !value.isEmpty && !value.hasPrefix("/") && !value.contains("\0") &&
        value.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }
    private static func digest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    func append(_ data: Data) throws {
        lock.lock(); defer { lock.unlock() }
        struct Header: Decodable { let event: String }
        guard summary == nil else { throw EngineError.failed(AppL10n.text("p4f0cad6ade84", source: "완료 뒤에 비교 기록이 있습니다.")) }
        switch try decoder.decode(Header.self, from: data).event {
        case "item":
            let item = try decoder.decode(PhotoComparisonReport.Item.self, from: data)
            guard (0..<(singleFolder ? 1 : 2)).contains(item.copy_index), Self.path(item.origin_path), Self.digest(item.origin_sha256),
                  ["exact", "transformed", "review", "absent"].contains(item.relation),
                  item.matches.count <= 64,
                  (!singleFolder || item.matches.allSatisfy({ $0.path != item.origin_path })), item.locations_total >= item.matches.count,
                  item.locations_total <= 100_000,
                  item.matches.allSatisfy({ Self.path($0.path) && Self.digest($0.sha256) &&
                    ($0.detail.map { (0..<8).contains($0.transform) && (0...64).contains($0.hamming) &&
                        $0.ssim.isFinite && (-1...1).contains($0.ssim) && $0.minimum_ssim.isFinite &&
                        (-1...1).contains($0.minimum_ssim) && (0...1).contains($0.color_error) &&
                        (0...1).contains($0.maximum_local_error) } ?? true) }),
                  item.relation != "exact" || (!item.matches.isEmpty && item.matches.allSatisfy { $0.reason == "full_bytes_equal" && $0.detail == nil }),
                  item.relation != "transformed" || item.matches.contains(where: { $0.detail?.accepted == true }),
                  item.relation != "absent" || item.matches.isEmpty,
                  items[item.copy_index].count < 100_000,
                  paths[item.copy_index].insert(item.origin_path).inserted else {
                throw EngineError.failed(AppL10n.text("p648e4b70fa69", source: "사진 비교 기록을 확인할 수 없습니다."))
            }
            evidenceCount += item.matches.count
            guard evidenceCount <= 1_000_000 else { throw EngineError.failed(AppL10n.text("p294773c81211", source: "비교 상세 기록이 너무 많습니다. 폴더를 나누어 비교하세요.")) }
            items[item.copy_index].append(item)
        case "complete":
            let result = try decoder.decode(PhotoComparisonReport.Summary.self, from: data)
            guard result.schema_version == 1, result.algorithm_version == (singleFolder ? "photo-duplicates-v1" : "photo-relations-v1"),
                  !result.preprocessing_version.isEmpty, (1...100_000).contains(result.source_files),
                  UInt64(result.source_bytes) != nil, result.copies.count == (singleFolder ? 1 : 2),
                  (0...300_000).contains(result.cache_hits), (0...300_000).contains(result.decoded_images),
                  (singleFolder || paths[0] == paths[1]) else { throw EngineError.failed(AppL10n.text("p94388610e48e", source: "사진 비교 완료 기록을 확인할 수 없습니다.")) }
            for index in 0..<result.copies.count {
                let counts = result.copies[index]
                guard [counts.exact, counts.transformed, counts.review, counts.absent].allSatisfy({ (0...result.source_files).contains($0) }),
                      counts.total == result.source_files, items[index].count == result.source_files,
                      items[index].filter({ $0.relation == "exact" }).count == counts.exact,
                      items[index].filter({ $0.relation == "transformed" }).count == counts.transformed,
                      items[index].filter({ $0.relation == "review" }).count == counts.review,
                      items[index].filter({ $0.relation == "absent" }).count == counts.absent else {
                    throw EngineError.failed(AppL10n.text("p994953a0c306", source: "사진 비교 집계가 기록과 다릅니다."))
                }
            }
            summary = result
        default: throw EngineError.failed(AppL10n.text("p0352bce7868b", source: "알 수 없는 사진 비교 기록입니다."))
        }
    }
    func finish() throws -> PhotoComparisonReport {
        lock.lock(); defer { lock.unlock() }
        guard let summary else { throw EngineError.failed(AppL10n.text("pb745636e41e4", source: "사진 비교가 끝나지 않았습니다.")) }
        return PhotoComparisonReport(summary: summary, items: items)
    }
}
