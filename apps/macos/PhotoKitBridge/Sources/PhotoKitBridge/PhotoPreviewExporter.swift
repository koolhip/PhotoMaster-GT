import PhotoMasterLocalization
import Foundation
import Photos
import UniformTypeIdentifiers

public enum PhotoPreviewExportError: LocalizedError {
    case accessDenied
    case assetUnavailable
    case imageResourceUnavailable

    public var errorDescription: String? {
        switch self {
        case .accessDenied: AppL10n.text("p6c01144ca448", source: "사진 보관함 읽기 권한이 없습니다.")
        case .assetUnavailable: AppL10n.text("pf428f84cb0b0", source: "Photos에서 선택한 항목을 찾을 수 없습니다.")
        case .imageResourceUnavailable: AppL10n.text("p3ed2fbd922f7", source: "선택한 항목에 로컬 미리보기용 사진 리소스가 없습니다.")
        }
    }
}

/// Copies one user-selected Photos image resource to a bounded local temporary file.
/// The caller controls whether PhotoKit may fetch an iCloud-only resource.
public enum PhotoKitPreviewExporter {
    public static let maximumPreviewBytes: UInt64 = 128 * 1024 * 1024

    public static func exportSelectedImage(
        localIdentifier: String,
        allowNetwork: Bool,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> URL {
        let access = PhotoKitEnumerator.authorization()
        guard access == .full || access == .limited else { throw PhotoPreviewExportError.accessDenied }
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil)
        guard assets.count == 1 else { throw PhotoPreviewExportError.assetUnavailable }
        let resources = PHAssetResource.assetResources(for: assets.object(at: 0))
        let imageResources = resources.filter {
            guard let type = UTType($0.uniformTypeIdentifier) else { return false }
            return type.conforms(to: .image)
        }
        let resource = imageResources.first(where: { $0.type == .fullSizePhoto })
            ?? imageResources.first(where: { $0.type == .photo })
        guard let resource else { throw PhotoPreviewExportError.imageResourceUnavailable }
        let candidateExtension = URL(fileURLWithPath: resource.originalFilename).pathExtension
        let safeExtension = candidateExtension.range(
            of: "^[A-Za-z0-9]{1,10}$", options: .regularExpression) == nil
            ? "image" : candidateExtension.lowercased()
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("photomaster-photo-preview-\(UUID().uuidString.lowercased()).\(safeExtension)")
        try await ResourceExporter.export(resource, to: destination,
                                          allowNetwork: allowNetwork,
                                          maximumByteCount: maximumPreviewBytes,
                                          progress: progress)
        return destination
    }
}
