import PhotoMasterLocalization
import Foundation
import PhotoKitBridge
import Photos

struct LibraryAccessPreparation: Sendable {
    let access: LibraryAccess
    let count: Int
    let preparedAt = Date()
    var canCompareFolder: Bool { (access == .full || access == .limited) && count >= 0 && count <= 200_000 }
    var canScan: Bool { (access == .full || access == .limited) && count > 0 && count <= 200_000 }
    var summary: String {
        switch access {
        case .full, .limited:
            let scope = access == .limited ? AppL10n.text("pebd6b5a5d23c", source: "제한된 접근 · 허용한 항목만 검사합니다.") : AppL10n.text("p87848d50ff8d", source: "전체 접근")
            if count == 0 { return AppL10n.text("p878e0994135f", source: "\(scope) · 접근 가능한 항목이 없습니다. 빈 보관함인지, 사진 접근 범위가 맞는지 확인하세요.") }
            if count > 200_000 { return AppL10n.text("p8b109ae98a76", source: "\(scope) · \(count.formatted())개 항목. 보관함 검사는 200,000개까지 지원합니다.") }
            return AppL10n.text("p4673481135b0", source: "\(scope) · 현재 접근 가능한 항목 \(count.formatted())개")
        case .none: return AppL10n.text("pb46977214d61", source: "사진 접근 권한을 확인해 주세요.")
        case .denied, .restricted: return AppL10n.text("p87c4c78e56ec", source: "사진 접근 불가 · 시스템 설정 → 개인정보 보호 및 보안 → 사진에서 PhotoMaster의 접근 권한을 확인하세요.")
        }
    }
}

enum LibraryScanPhase: Equatable { case idle, preparing, ready, scanning, stopping, stopped, completed, failed }
struct LibraryScanContext: Sendable {
    let id = UUID()
    let access: LibraryAccess
    let startedAt = Date()
}
struct LibraryScanState {
    var phase: LibraryScanPhase = .idle
    private(set) var context: LibraryScanContext?
    mutating func begin(access: LibraryAccess) -> UUID {
        let next = LibraryScanContext(access: access)
        context = next; phase = .scanning
        return next.id
    }
    func accepts(_ id: UUID) -> Bool { context?.id == id && phase == .scanning }
    mutating func stop() { if phase == .scanning || phase == .preparing { phase = .stopping } }
    mutating func invalidate() { phase = .failed; context = nil }
    mutating func finish(_ id: UUID, succeeded: Bool) {
        guard context?.id == id else { return }
        phase = phase == .stopping ? .stopped : (succeeded ? .completed : .failed)
        context = nil
    }
}

/// No selected URL or inferred filesystem identity: PhotoKit supplies the system library.
final class LibraryAvailabilityMonitor: NSObject, PHPhotoLibraryChangeObserver, PHPhotoLibraryAvailabilityObserver, @unchecked Sendable {
    private let changed: @Sendable () -> Void
    init(changed: @escaping @Sendable () -> Void) {
        self.changed = changed
        super.init()
        PHPhotoLibrary.shared().register(self as PHPhotoLibraryChangeObserver)
        PHPhotoLibrary.shared().register(self as PHPhotoLibraryAvailabilityObserver)
    }
    func photoLibraryDidChange(_ changeInstance: PHChange) { changed() }
    func photoLibraryDidBecomeUnavailable(_ photoLibrary: PHPhotoLibrary) { changed() }
    deinit {
        PHPhotoLibrary.shared().unregisterChangeObserver(self)
        PHPhotoLibrary.shared().unregisterAvailabilityObserver(self)
    }
}
