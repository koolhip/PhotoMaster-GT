import Foundation
import Photos

public enum LibraryAccess: String, Sendable {
    case none, limited, full, denied, restricted
}

public struct ResourceDescriptor: Equatable, Sendable {
    public let nativeRole: Int
    public let filename: String
    public let uniformTypeIdentifier: String
    public let recognized: Bool

    public init(nativeRole: Int, filename: String, uniformTypeIdentifier: String, recognized: Bool) {
        self.nativeRole = nativeRole
        self.filename = filename
        self.uniformTypeIdentifier = uniformTypeIdentifier
        self.recognized = recognized
    }
}

public struct AssetDescriptor: Sendable {
    public let localIdentifier: String
    public let modifiedAt: Date?
    public let resources: [ResourceDescriptor]
}

public enum BundleAssessor {
    public static func accessChanged(before: LibraryAccess, after: LibraryAccess) -> Bool {
        before != after
    }

    public static func cleanupBlocked(before: [ResourceDescriptor], after: [ResourceDescriptor]) -> Bool {
        if before.isEmpty || before.contains(where: { !$0.recognized }) { return true }
        return before != after
    }
}

public enum PhotoKitEnumerator {
    public static func preservationFetchOptions() -> PHFetchOptions {
        let options=PHFetchOptions()
        options.includeHiddenAssets=true
        options.includeAllBurstAssets=true
        return options
    }
    public static func authorization() -> LibraryAccess {
        switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
        case .authorized: .full
        case .limited: .limited
        case .denied: .denied
        case .restricted: .restricted
        case .notDetermined: .none
        @unknown default: .none
        }
    }

    public static func requestAuthorization() async -> LibraryAccess {
        _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        return authorization()
    }

    public static func page(offset: Int, limit: Int) -> [AssetDescriptor] {
        guard authorization() == .full || authorization() == .limited,
              offset >= 0, limit > 0 else { return [] }
        let result = PHAsset.fetchAssets(with: preservationFetchOptions())
        guard offset < result.count else { return [] }
        let end = offset + min(result.count - offset, min(limit, 500))
        return (offset..<end).map { index in
            let asset = result.object(at: index)
            return AssetDescriptor(
                localIdentifier: asset.localIdentifier,
                modifiedAt: asset.modificationDate,
                resources: PHAssetResource.assetResources(for: asset).map(describe)
            )
        }
    }

    public static func describe(_ resource: PHAssetResource) -> ResourceDescriptor {
        let known: Set<Int> = [
            PHAssetResourceType.photo.rawValue,
            PHAssetResourceType.video.rawValue,
            PHAssetResourceType.audio.rawValue,
            PHAssetResourceType.pairedVideo.rawValue,
            PHAssetResourceType.adjustmentData.rawValue,
            PHAssetResourceType.alternatePhoto.rawValue,
            PHAssetResourceType.fullSizePhoto.rawValue,
            PHAssetResourceType.fullSizeVideo.rawValue,
            PHAssetResourceType.adjustmentBasePhoto.rawValue,
            PHAssetResourceType.adjustmentBasePairedVideo.rawValue,
            PHAssetResourceType.fullSizePairedVideo.rawValue,
            PHAssetResourceType.adjustmentBaseVideo.rawValue,
        ]
        return ResourceDescriptor(
            nativeRole: resource.type.rawValue,
            filename: resource.originalFilename,
            uniformTypeIdentifier: resource.uniformTypeIdentifier,
            recognized: known.contains(resource.type.rawValue)
        )
    }
}
