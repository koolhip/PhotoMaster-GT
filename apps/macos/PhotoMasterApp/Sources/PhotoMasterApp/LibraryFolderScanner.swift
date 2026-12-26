import PhotoMasterLocalization
import Foundation
import Photos
import PhotoKitBridge
import ImageIO

@MainActor enum LibraryFolderScanner {
    static func scan(folder: URL, allowNetwork: Bool, progress: @escaping @Sendable (OrganizationScanUpdate) -> Void) async throws -> LibraryFolderComparisonReport {
        let observer=LibraryChangeFlag()
        PHPhotoLibrary.shared().register(observer)
        defer { PHPhotoLibrary.shared().unregisterChangeObserver(observer) }
        let scope=folder.startAccessingSecurityScopedResource()
        defer { if scope { folder.stopAccessingSecurityScopedResource() } }
        let library=try await PhotosLibraryScanner.scan(allowNetwork:allowNetwork,progress:progress)
        let task=Task.detached(priority:.utility) { try PhotoFolderOrganizer.scan(roots:[folder],progress:progress) }
        let plan=try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        try check(observer,access:library.access)
        let classification=Task.detached(priority:.utility) { try LibraryFolderComparator.compare(library:library,folder:plan) }
        var result=try await withTaskCancellationHandler { try await classification.value } onCancel: { classification.cancel() }
        try await verifyMatches(&result,allowNetwork:allowNetwork,progress:progress)
        try await validateFolder(plan,progress:progress)
        try check(observer,access:library.access)
        return result
    }
    static func visual(report: LibraryFolderComparisonReport, helper: URL, progress: @escaping @Sendable (OrganizationScanUpdate) -> Void) async throws -> LibraryFolderComparisonReport {
        let observer=LibraryChangeFlag()
        PHPhotoLibrary.shared().register(observer)
        defer { PHPhotoLibrary.shared().unregisterChangeObserver(observer) }
        let scope=report.folder.roots[0].startAccessingSecurityScopedResource()
        defer { if scope { report.folder.roots[0].stopAccessingSecurityScopedResource() } }
        try check(observer,access:report.library.access)
        let library=try await PhotosLibraryScanner.analyze(report:report.library,progress:progress)
        var visuals:[String:LibraryVisualSignature]=[:], issues:[String:String]=[:]
        let files=report.entries.filter { $0.category != .inLibrary }.compactMap(\.file)
        for (i,file) in files.enumerated() {
            try Task.checkCancellation()
            progress(.init(phase:"cross-visual",title:AppL10n.text("pa2c19e129dc7", source: "폴더 사진 유사 분석"),current:i,total:files.count,file:file.path))
            do {
                let request=ComparisonPreviewRequest(sessionID:report.id,root:report.folder.roots[0],rootIdentity:report.folder.rootIDs[0],file:file,helper:helper)
                let data=try await ComparisonPreviewStore.shared.data(for:request)
                if let source=CGImageSourceCreateWithData(data as CFData,nil),
                   let props=CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any],
                   let width=props[kCGImagePropertyPixelWidth] as? Int,let height=props[kCGImagePropertyPixelHeight] as? Int,
                   let feature=LibraryVisualSignature.make(data,width:width,height:height) { visuals[file.id]=feature }
                else { issues[file.id]=AppL10n.text("p3f4a4e76f0de", source: "유사 분석 미지원 또는 미리보기 정보 부족") }
            } catch is CancellationError { throw CancellationError() }
            catch { issues[file.id]=AppL10n.text("p23d5505f43ea", source: "유사 분석 미완료: ")+error.localizedDescription }
        }
        let folderVisuals=visuals, folderIssues=issues
        let classification=Task.detached(priority:.utility) { try LibraryFolderComparator.compare(library:library,folder:report.folder,visuals:folderVisuals,visualIssues:folderIssues,visualAnalyzed:true) }
        var result=try await withTaskCancellationHandler { try await classification.value } onCancel: { classification.cancel() }
        // Reuse completed byte comparisons for unchanged exact evidence; final folder and PhotoKit checks still run.
        let verified=Set(report.entries.filter(\.byteVerified).map(\.id))
        for i in result.entries.indices where result.entries[i].category == .inLibrary {
            result.entries[i].byteVerified=verified.contains(result.entries[i].id)
            if !result.entries[i].byteVerified {
                result.entries[i].category = .unresolved
                result.entries[i].detail=AppL10n.text("p37476383f69f", source: "실제 파일 내용 비교가 필요합니다. 다시 검사하세요.")
            }
        }
        result.reindex()
        try await validateFolder(report.folder,progress:progress)
        try check(observer,access:library.access)
        return result
    }
    private static func check(_ observer: LibraryChangeFlag, access: LibraryAccess) throws {
        try Task.checkCancellation()
        guard !observer.hasChanged, PhotoKitEnumerator.authorization() == access else { throw PhotoKitBundleError.assetChanged }
    }
    private static func validateFolder(_ plan: PhotoOrganizationPlan, progress: @escaping @Sendable (OrganizationScanUpdate)->Void) async throws {
        let task=Task.detached(priority:.utility) {
            let root=try OrganizationRoot(plan.roots[0])
            guard root.identity == plan.rootIDs[0] else { throw OrganizationError.message(AppL10n.text("p50babfd356dd", source: "비교 폴더가 바뀌었습니다.")) }
            try PhotoFolderOrganizer.validate(plan,handles:[root],progress:progress)
        }
        try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }
    private static func verifyMatches(_ report: inout LibraryFolderComparisonReport, allowNetwork: Bool, progress: @escaping @Sendable (OrganizationScanUpdate)->Void) async throws {
        let matching=report.entries.indices.filter { report.entries[$0].category == .inLibrary }
        let gate=LibraryProgressGate(progress)
        var completedBytes: Int64 = 0
        let totalBytes = matching.reduce(Int64(0)) { $0 + (report.entries[$1].file?.size ?? 0) }
        for (ordinal,index) in matching.enumerated() {
            try Task.checkCancellation()
            guard let match=report.entries[index].match, let file=report.entries[index].file else { continue }
            let witness=try LibraryFolderFileWitness(root:report.folder.roots[0],identity:report.folder.rootIDs[0],file:file)
            let baseBytes=completedBytes
            let digest=try await digest(match:match,allowNetwork:allowNetwork,progress: { bytes in
                gate.report(.init(phase:"cross-exact",title:AppL10n.text("p40b7ef5dbbea", source: "보관함·폴더 실제 내용 비교"),current:ordinal,total:matching.count,bytesRead:baseBytes+Int64(clamping:bytes),totalBytes:totalBytes,file:file.path))
            },inspect:{ witness.accept($0) })
            let assets=PHAsset.fetchAssets(withLocalIdentifiers:[match.item.id],options:PhotoKitEnumerator.preservationFetchOptions())
            guard let asset=assets.firstObject, asset.modificationDate == match.item.modification,
                  PHAssetResource.assetResources(for:asset).map(PhotoKitEnumerator.describe) == match.item.descriptors else { throw PhotoKitBundleError.assetChanged }
            guard digest.sha256 == match.resource.digest, digest.bytes == match.resource.bytes,
                  asset.modificationDate == match.item.modification else { throw PhotoKitBundleError.assetChanged }
            let task=Task.detached(priority:.utility) { try witness.finish() }
            try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            report.entries[index].byteVerified=true
            completedBytes += file.size
            gate.report(.init(phase:"cross-exact",title:AppL10n.text("p40b7ef5dbbea", source: "보관함·폴더 실제 내용 비교"),current:ordinal+1,total:matching.count,bytesRead:completedBytes,totalBytes:totalBytes))
        }
        progress(.init(phase:"cross-exact",title:AppL10n.text("p40b7ef5dbbea", source: "보관함·폴더 실제 내용 비교"),current:matching.count,total:matching.count,bytesRead:completedBytes,totalBytes:totalBytes))
    }
    private static func digest(match: LibraryFolderMatch, allowNetwork: Bool, progress: @escaping @Sendable (UInt64)->Void, inspect: @escaping @Sendable (Data)->Bool) async throws -> PhotoKitResourceDigest {
        let assets=PHAsset.fetchAssets(withLocalIdentifiers:[match.item.id],options:PhotoKitEnumerator.preservationFetchOptions())
        guard let asset=assets.firstObject, asset.modificationDate == match.item.modification else { throw PhotoKitBundleError.assetChanged }
        let resources=PHAssetResource.assetResources(for:asset)
        guard resources.map(PhotoKitEnumerator.describe) == match.item.descriptors,
              resources.indices.contains(match.resourceIndex), resources[match.resourceIndex].type.rawValue == match.resource.role else { throw PhotoKitBundleError.assetChanged }
        return try await PhotoKitResourceHasher.digest(resources[match.resourceIndex],allowNetwork:allowNetwork,progress:progress,inspect:inspect)
    }

}
