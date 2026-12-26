import Foundation
import PhotoKitBridge
import Photos

@MainActor
protocol PhotoLibraryAccessAdapter {
    func authorization() -> LibraryAccess
    func requestAuthorization() async -> LibraryAccess
    func assetLocalIdentifiers() throws -> [String]
}

@MainActor
struct PhotoKitLibraryAccessAdapter: PhotoLibraryAccessAdapter {
    func authorization() -> LibraryAccess { PhotoKitEnumerator.authorization() }
    func requestAuthorization() async -> LibraryAccess { await PhotoKitEnumerator.requestAuthorization() }
    func assetLocalIdentifiers() throws -> [String] {
        let access=authorization()
        guard access == .full || access == .limited else { throw PhotoKitBundleError.accessDenied }
        let result=PHAsset.fetchAssets(with:PhotoKitEnumerator.preservationFetchOptions())
        return (0..<result.count).map { result.object(at:$0).localIdentifier }
    }
}
