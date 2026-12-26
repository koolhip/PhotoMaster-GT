import PhotoMasterLocalization
import AppKit
import CryptoKit
import Foundation
import PhotoKitBridge
import Photos

struct LibraryResourceSignature: Hashable, Sendable {
    let role: Int
    let digest: String
    let bytes: UInt64
}

struct LibraryVisualSignature: Sendable {
    struct Orientation: Sendable {
        let hash: UInt64
        let aspect: Double
    }
    let hash: UInt64
    let red: Int
    let green: Int
    let blue: Int
    let aspect: Double
    var rotations: [Orientation] = []
    private var orientations: [Orientation] { [.init(hash: hash, aspect: aspect)] + rotations }
    var bucketKeys: [UInt64] {
        Array(Set(orientations.flatMap { value in
            (0..<4).map { band in UInt64(band) << 16 | ((value.hash >> (band * 16)) & 0xffff) }
        })).sorted()
    }
    func resembles(_ other: Self) -> Bool {
        guard abs(red - other.red) <= 24, abs(green - other.green) <= 24,
              abs(blue - other.blue) <= 24 else { return false }
        return orientations.contains { first in other.orientations.contains { second in
            abs(first.aspect - second.aspect) <= 0.05 && (first.hash ^ second.hash).nonzeroBitCount <= 6
        } }
    }
    static func make(_ data: Data, width: Int, height: Int) -> Self? {
        guard let image = NSImage(data: data)?.cgImage(forProposedRect: nil, context: nil, hints: nil), height > 0 else { return nil }
        var pixels = [UInt8](repeating: 0, count: 9 * 8 * 4)
        func render(_ turn: Int) -> Bool { pixels.withUnsafeMutableBytes { raw in
            guard let context = CGContext(data: raw.baseAddress, width: 9, height: 8, bitsPerComponent: 8,
                bytesPerRow: 36, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            context.translateBy(x: 4.5, y: 4)
            context.rotate(by: CGFloat(turn) * .pi / 2)
            let w: CGFloat = turn.isMultiple(of: 2) ? 9 : 8
            let h: CGFloat = turn.isMultiple(of: 2) ? 8 : 9
            context.draw(image, in: CGRect(x: -w / 2, y: -h / 2, width: w, height: h)); return true
        } }
        func grayscale() -> [Int] { (0..<72).map { i in
            let red = Int(pixels[i * 4]) * 299
            let green = Int(pixels[i * 4 + 1]) * 587
            let blue = Int(pixels[i * 4 + 2]) * 114
            return (red + green + blue) / 1000
        } }
        func differenceHash(_ gray: [Int]) -> UInt64 {
            var result: UInt64 = 0
            for y in 0..<8 { for x in 0..<8 { if gray[y * 9 + x] > gray[y * 9 + x + 1] { result |= 1 << (y * 8 + x) } } }
            return result
        }
        guard render(0) else { return nil }
        let gray = grayscale()
        // Flat thumbnails do not provide meaningful visual evidence.
        guard (gray.max() ?? 0) - (gray.min() ?? 0) >= 20 else { return nil }
        func mean(_ channel: Int) -> Int { (0..<72).reduce(0) { $0 + Int(pixels[$1 * 4 + channel]) } / 72 }
        var signature = Self(hash: differenceHash(gray), red: mean(0), green: mean(1), blue: mean(2), aspect: Double(width) / Double(height))
        for turn in 1...3 {
            guard render(turn) else { return nil }
            signature.rotations.append(.init(hash: differenceHash(grayscale()),
                aspect: turn.isMultiple(of: 2) ? signature.aspect : 1 / signature.aspect))
        }
        return signature
    }
}

struct LibraryScanItem: Identifiable, Sendable {
    let id: String
    let filename: String
    let date: Date?
    let mediaType: Int
    let resources: [LibraryResourceSignature]?
    let visual: LibraryVisualSignature?
    let issue: String?
    var modification: Date? = nil
    var descriptors: [ResourceDescriptor] = []
    var bytes: UInt64 { resources?.reduce(0) { $0 + $1.bytes } ?? 0 }
}
struct LibraryDuplicateGroup: Identifiable, Sendable {
    let files: [LibraryScanItem]
    var id: String { files[0].id }
}
struct LibraryCandidatePair: Identifiable, Sendable {
    let first: LibraryScanItem
    let second: LibraryScanItem
    var id: String { first.id + "|" + second.id }
}
struct LibraryScanReport: Sendable {
    let access: LibraryAccess
    let inspected: Int
    let groups: [LibraryDuplicateGroup]
    let candidates: [LibraryCandidatePair]
    let unresolved: [LibraryScanItem]
    let visualSearchLimited: Bool
    var items: [LibraryScanItem] = []
    var visualAnalyzed = false
    var verifiedCount: Int { items.filter { $0.resources?.isEmpty == false }.count }
    var completionSummary: String {
        let failed = inspected - verifiedCount
        let outcome = failed > 0 ? AppL10n.text("p982906106c0b", source: "검사 완료 · 확인하지 못한 항목 \(failed.formatted())개") : AppL10n.text("p45ebb1ae6cf1", source: "검사 완료")
        return AppL10n.text("pb1d0543d8e98", source: "\(outcome) · 검사 대상 \(inspected.formatted())개 · 검증 완료 \(verifiedCount.formatted())개 · \(access == .limited ? AppL10n.text("p6d82d6368014", source: "허용된 항목만 검사") : AppL10n.text("pec02bf8199a1", source: "시스템 사진 보관함")) · \(visualAnalyzed ? AppL10n.text("p06536aa185c9", source: "유사 분석 실행") : AppL10n.text("p4bc842fc6f6a", source: "유사 분석 미실행")) · 읽기 전용")
    }
    var duplicateCount: Int { groups.reduce(0) { $0 + $1.files.count - 1 } }
}

/// Exact means every native resource, including edits and Live Photo video, matches.
enum LibraryScanClassifier {
    static func report(_ items: [LibraryScanItem], access: LibraryAccess, includeVisual: Bool = true) throws -> LibraryScanReport {
        var exact: [[LibraryResourceSignature]: [LibraryScanItem]] = [:]
        var candidates: [LibraryCandidatePair] = []
        var buckets: [UInt64: [LibraryScanItem]] = [:]
        var limited = false
        func key(_ item: LibraryScanItem) -> [LibraryResourceSignature]? {
            guard let values = item.resources, !values.isEmpty else { return nil }
            return values.sorted { ($0.role, $0.digest, $0.bytes) < ($1.role, $1.digest, $1.bytes) }
        }
        for item in items {
            try Task.checkCancellation()
            let signature = key(item)
            if let signature {
                let alreadyIndexed = exact[signature] != nil
                exact[signature, default: []].append(item)
                if alreadyIndexed { continue }
            }
            guard includeVisual, let visual = item.visual else { continue }
            var checked = Set<String>()
            for bucket in visual.bucketKeys {
                for other in buckets[bucket, default: []] where checked.insert(other.id).inserted {
                    if let signature, signature == key(other) { continue }
                    guard item.mediaType == other.mediaType, let otherVisual = other.visual,
                          visual.resembles(otherVisual) else { continue }
                    if candidates.count < 10_000 { candidates.append(.init(first: other, second: item)) }
                    else { limited = true }
                }
                // Index a bounded sample; report incomplete candidate coverage.
                if buckets[bucket, default: []].count < 128 { buckets[bucket, default: []].append(item) }
                else { limited = true }
            }
        }
        let groups = exact.values.filter { $0.count > 1 }.map { files in
            LibraryDuplicateGroup(files: files.sorted { ($0.date ?? .distantFuture, $0.id) < ($1.date ?? .distantFuture, $1.id) })
        }.sorted { $0.id < $1.id }
        return .init(access: access, inspected: items.count, groups: groups, candidates: candidates,
            unresolved: items.filter { $0.issue != nil }, visualSearchLimited: limited, items: items, visualAnalyzed: includeVisual)
    }
}

final class LibraryChangeFlag: NSObject, PHPhotoLibraryChangeObserver, @unchecked Sendable {
    private let lock = NSLock()
    private var changed = false
    func photoLibraryDidChange(_ changeInstance: PHChange) { lock.lock(); changed = true; lock.unlock() }
    var hasChanged: Bool { lock.lock(); defer { lock.unlock() }; return changed }
}

final class LibraryProgressGate: @unchecked Sendable {
    private let lock = NSLock()
    private var last: TimeInterval = -.infinity
    private let callback: @Sendable (OrganizationScanUpdate) -> Void
    init(_ callback: @escaping @Sendable (OrganizationScanUpdate) -> Void) { self.callback = callback }
    func report(_ value: OrganizationScanUpdate) {
        lock.lock()
        let now = ProcessInfo.processInfo.systemUptime
        guard now - last >= 0.25 else { lock.unlock(); return }
        last = now; lock.unlock(); callback(value)
    }
}

enum LibraryResourceReadIssue {
    static func message(_ error: Error) -> String {
        let value = error as NSError
        // Public PHPhotosError values (Photos/PHError.h). Keep unknown errors distinct.
        if value.domain == PHPhotosErrorDomain {
            switch value.code {
            case 3164: return AppL10n.text("pcdbd69662acb", source: "iCloud 원본 다운로드가 필요합니다. 허용을 켠 뒤 원본 읽기를 재시도하세요.")
            case 3310, 3311: return AppL10n.text("p020193909ba9", source: "사진 접근 권한으로 원본을 읽을 수 없습니다. 시스템 설정에서 사진 접근 범위를 확인하세요.")
            case 3114: return AppL10n.text("peb3bc195c6d1", source: "보관함 드라이브가 연결되어 있지 않습니다. 다시 연결한 뒤 검사 준비를 진행하세요.")
            case 3142, 3143: return AppL10n.text("pffca5c63f267", source: "시스템 사진 보관함이 변경되었거나 이동되었습니다. PhotoMaster를 다시 열어 주세요.")
            default: break
            }
        }
        return AppL10n.text("pd6b7256be51e", source: "원본을 완전히 읽지 못했습니다. \(value.localizedDescription)")
    }
}

/// Cumulative received bytes, including resources that ultimately fail verification.
final class LibraryReadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var received: UInt64 = 0
    func record(total: UInt64) { lock.lock(); received = max(received, total); lock.unlock() }
    var total: UInt64 { lock.lock(); defer { lock.unlock() }; return received }
}

/// One request per resource, no payload files or Photos changes.
@MainActor enum PhotosLibraryScanner {
    static func scan(allowNetwork: Bool, includeVisual: Bool = false, previous: [LibraryScanItem] = [], progress: @escaping @Sendable (OrganizationScanUpdate) -> Void) async throws -> LibraryScanReport {
        let access = PhotoKitEnumerator.authorization()
        guard access == .full || access == .limited else { throw PhotoKitBundleError.accessDenied }
        let observer = LibraryChangeFlag()
        PHPhotoLibrary.shared().register(observer)
        defer { PHPhotoLibrary.shared().unregisterChangeObserver(observer) }
        let assets = PHAsset.fetchAssets(with: PhotoKitEnumerator.preservationFetchOptions())
        guard assets.count <= 200_000 else { throw OrganizationError.message(AppL10n.text("pea9ef5a55ac9", source: "사진 보관함은 200,000개 항목까지 검사할 수 있습니다.")) }
        var items: [LibraryScanItem] = []
        let prior=Dictionary(uniqueKeysWithValues:previous.map { ($0.id,$0) })
        let reads = LibraryReadCounter()
        let byteProgress = LibraryProgressGate(progress)
        for index in 0..<assets.count {
            try Task.checkCancellation()
            guard !observer.hasChanged, PhotoKitEnumerator.authorization() == access else { throw PhotoKitBundleError.assetChanged }
            let asset = assets.object(at: index)
            let modified = asset.modificationDate
            let resources = PHAssetResource.assetResources(for: asset)
            let descriptors = resources.map(PhotoKitEnumerator.describe)
            let filename = resources.first?.originalFilename ?? AppL10n.text("pad227c9a0471", source: "사진 \(index + 1)")
            var signatures: [LibraryResourceSignature] = []
            var issues: [String] = []
            if resources.isEmpty || descriptors.contains(where: { !$0.recognized }) { issues.append(AppL10n.text("pca2cafd2aa3b", source: "리소스 구성을 확인할 수 없습니다.")) }
            progress(.init(phase: "library-resources", title: AppL10n.text("pc54ffc230d94", source: "보관함 원본 검사"), current: index, total: assets.count, bytesRead: Int64(clamping: reads.total), file: filename))
            let cached=prior[asset.localIdentifier]
            let reusable=cached?.modification == modified && cached?.descriptors == descriptors && cached?.resources != nil
            if reusable { signatures=cached!.resources! }
            for resource in reusable ? [] : resources {
                do {
                    let priorBytes = reads.total
                    let value = try await PhotoKitResourceHasher.digest(resource, allowNetwork: allowNetwork) { count in
                        reads.record(total: priorBytes + count)
                        byteProgress.report(.init(phase: "library-resources", title: AppL10n.text("pc54ffc230d94", source: "보관함 원본 검사"), current: index, total: assets.count, bytesRead: Int64(clamping: priorBytes + count),
                            file: AppL10n.text("p55211068b243", source: "\(filename) · 읽은 데이터 \(ByteCountFormatter.string(fromByteCount: Int64(clamping: priorBytes + count), countStyle: .file))")))
                    }
                    signatures.append(.init(role: resource.type.rawValue, digest: value.sha256, bytes: value.bytes))
                } catch {
                    try Task.checkCancellation()
                    issues.append(LibraryResourceReadIssue.message(error))
                    break
                }
            }
            var visual: LibraryVisualSignature?
            if includeVisual, asset.mediaType == .image {
                let thumbnail=try await LibraryThumbnail.data(id:asset.localIdentifier)
                visual=autoreleasepool { thumbnail.flatMap { LibraryVisualSignature.make($0,width:asset.pixelWidth,height:asset.pixelHeight) } }
                if visual == nil { issues.append(AppL10n.text("p71ff0c18557a", source: "미리보기 분석 실패: 유사도 확인에 사용할 미리보기가 없습니다.")) }
            }
            guard modified == asset.modificationDate, descriptors == PHAssetResource.assetResources(for: asset).map(PhotoKitEnumerator.describe) else {
                throw PhotoKitBundleError.assetChanged
            }
            items.append(.init(id: asset.localIdentifier, filename: filename, date: asset.creationDate,
                mediaType: asset.mediaType.rawValue, resources: signatures.count == resources.count && !resources.isEmpty && !descriptors.contains(where: { !$0.recognized }) ? signatures : nil,
                visual: asset.mediaType == .image ? visual : nil, issue: issues.isEmpty ? nil : issues.joined(separator: " "), modification: modified, descriptors: descriptors))
            progress(.init(phase: "library-resources", title: AppL10n.text("pc54ffc230d94", source: "보관함 원본 검사"), current: index + 1, total: assets.count, bytesRead: Int64(clamping: reads.total), file: filename))
        }
        progress(.init(phase: "library-grouping", title: AppL10n.text("p151f5ecf3bd9", source: "보관함 중복 결과 정리"), current: 0, total: items.count, bytesRead: Int64(clamping: reads.total)))
        let records = items
        let task = Task.detached(priority: .utility) { try LibraryScanClassifier.report(records, access: access, includeVisual: includeVisual) }
        let report = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        try Task.checkCancellation()
        guard !observer.hasChanged, PhotoKitEnumerator.authorization() == access else { throw PhotoKitBundleError.assetChanged }
        return report
    }
}

private final class LibraryImageRequest: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Data?, Never>?
    private var request: PHImageRequestID?
    private var cancelled = false
    private let manager = PHImageManager.default()
    func start(_ asset: PHAsset, continuation: CheckedContinuation<Data?, Never>) {
        lock.lock()
        if cancelled { lock.unlock(); continuation.resume(returning: nil); return }
        self.continuation = continuation; lock.unlock()
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = false
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .fast
        let id = manager.requestImage(for: asset, targetSize: CGSize(width: 128, height: 96), contentMode: .aspectFit, options: options) { [self] image, info in
            if (info?[PHImageResultIsDegradedKey] as? Bool) == true { return }
            finish(image?.tiffRepresentation)
        }
        lock.lock(); request = id; let cancelNow = cancelled; lock.unlock()
        if cancelNow { manager.cancelImageRequest(id) }
    }
    private func finish(_ data: Data?) {
        lock.lock(); let callback = continuation; continuation = nil; lock.unlock()
        callback?.resume(returning: data)
    }
    func cancel() {
        lock.lock(); cancelled = true; let id = request; lock.unlock()
        if let id { manager.cancelImageRequest(id) }
        finish(nil)
    }
}

@MainActor enum LibraryThumbnail {
    static func data(id: String) async throws -> Data? {
        try Task.checkCancellation()
        await ComparisonPreviewGate.shared.acquire()
        defer { Task { await ComparisonPreviewGate.shared.release() } }
        try Task.checkCancellation()
        let result = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: PhotoKitEnumerator.preservationFetchOptions())
        guard let asset = result.firstObject else { return nil }
        let request = LibraryImageRequest()
        let data = await withTaskCancellationHandler {
            await withCheckedContinuation { request.start(asset, continuation: $0) }
        } onCancel: { request.cancel() }
        try Task.checkCancellation()
        return data
    }
}

extension PhotosLibraryScanner {
    static func analyze(report:LibraryScanReport,progress:@escaping @Sendable (OrganizationScanUpdate)->Void) async throws -> LibraryScanReport {
        guard PhotoKitEnumerator.authorization() == report.access else { throw PhotoKitBundleError.accessDenied }
        let observer=LibraryChangeFlag()
        PHPhotoLibrary.shared().register(observer)
        defer { PHPhotoLibrary.shared().unregisterChangeObserver(observer) }
        let assets=PHAsset.fetchAssets(withLocalIdentifiers:report.items.map(\.id),options:PhotoKitEnumerator.preservationFetchOptions())
        guard assets.count == report.items.count else { throw PhotoKitBundleError.assetChanged }
        let records=Dictionary(uniqueKeysWithValues:report.items.map { ($0.id,$0) })
        var items:[LibraryScanItem]=[]
        enum VisualResult { case missing; case present(LibraryVisualSignature) }
        var features:[[LibraryResourceSignature]:VisualResult]=[:]
        let gate=LibraryProgressGate(progress)
        for index in 0..<assets.count {
            try Task.checkCancellation()
            guard !observer.hasChanged,PhotoKitEnumerator.authorization() == report.access else { throw PhotoKitBundleError.assetChanged }
            let asset=assets.object(at:index)
            guard let record=records[asset.localIdentifier],asset.modificationDate == record.modification,
                  PHAssetResource.assetResources(for:asset).map(PhotoKitEnumerator.describe) == record.descriptors else { throw PhotoKitBundleError.assetChanged }
            var visual:LibraryVisualSignature?
            var issue=record.resources == nil ? record.issue : nil
            if asset.mediaType == .image {
                let key=record.resources?.sorted { ($0.role,$0.digest,$0.bytes) < ($1.role,$1.digest,$1.bytes) }
                if let key,let cached=features[key] {
                    if case .present(let value)=cached { visual=value }
                } else {
                    let data=try await LibraryThumbnail.data(id:record.id)
                    visual=autoreleasepool { data.flatMap { LibraryVisualSignature.make($0,width:asset.pixelWidth,height:asset.pixelHeight) } }
                    if let key { features[key]=visual.map(VisualResult.present) ?? .missing }
                }
                if visual == nil { issue=(issue.map { $0+" " } ?? "")+AppL10n.text("p102dc1a4fc69", source: "미리보기 분석 실패: 유사도를 확인할 이미지가 없습니다.") }
            }
            items.append(.init(id:record.id,filename:record.filename,date:record.date,mediaType:record.mediaType,resources:record.resources,visual:visual,issue:issue,modification:record.modification,descriptors:record.descriptors))
            gate.report(.init(phase:"library-visual",title:AppL10n.text("pe71278194cae", source: "보관함 유사 사진 분석"),current:index+1,total:assets.count,file:record.filename))
        }
        let complete=items
        let task=Task.detached(priority:.utility) { try LibraryScanClassifier.report(complete,access:report.access,includeVisual:true) }
        let result=try await withTaskCancellationHandler { try await task.value } onCancel:{ task.cancel() }
        guard !observer.hasChanged,PhotoKitEnumerator.authorization() == report.access else { throw PhotoKitBundleError.assetChanged }
        return result
    }
}
