import XCTest
import PhotoMasterLocalization
import CryptoKit
import ImageIO
import PhotoKitBridge
@testable import PhotoMasterApp

final class LibraryFolderComparisonTests: XCTestCase {
    private func fixture() throws -> (URL, PhotoOrganizationPlan) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("same".utf8).write(to: root.appendingPathComponent("같은 사진.jpg"))
        try Data("new".utf8).write(to: root.appendingPathComponent("새 사진.jpg"))
        return (root, try PhotoFolderOrganizer.scan(roots: [root]))
    }
    private func library(_ file: OrganizationFile, access: LibraryAccess = .full, broken: Bool = false) throws -> LibraryScanReport {
        var items = [LibraryScanItem(id:"asset", filename:"다른 이름.jpg", date:nil, mediaType:1,
            resources:[.init(role:1,digest:file.digest,bytes:UInt64(file.size))],visual:nil,issue:nil)]
        if broken { items.append(.init(id:"offline",filename:"iCloud.jpg",date:nil,mediaType:1,resources:nil,visual:nil,issue:"읽기 실패")) }
        return try LibraryScanClassifier.report(items, access:access, includeVisual:false)
    }
    func testExactResourceAndFolderOnlyAreDisjoint() throws {
        let (root, folder) = try fixture(); defer { try? FileManager.default.removeItem(at:root) }
        let file = try XCTUnwrap(folder.files.first { $0.path == "같은 사진.jpg" })
        let report = try LibraryFolderComparator.compare(library:library(file), folder:folder)
        XCTAssertEqual(report.rows(in:.inLibrary).count,1)
        XCTAssertEqual(report.rows(in:.folderOnly).count,1)
        XCTAssertEqual(report.rows(in:.unresolved).count,0)
        XCTAssertEqual(report.entries.first { $0.file?.id == file.id }?.match?.item.id,"asset")
    }
    func testLimitedOrUnreadableLibraryCannotProveFolderOnly() throws {
        let (root, folder) = try fixture(); defer { try? FileManager.default.removeItem(at:root) }
        let file=folder.files[0]
        for report in [try library(file,access:.limited),try library(file,broken:true)] {
            let result=try LibraryFolderComparator.compare(library:report,folder:folder)
            XCTAssertEqual(result.rows(in:.inLibrary).count,1)
            XCTAssertEqual(result.rows(in:.folderOnly).count,0)
            XCTAssertEqual(result.rows(in:.unresolved).count,1)
        }
    }
    func testSearchUsesAllResultsAndOnlyBuildsFiftyRows() throws {
        let (root, initial)=try fixture(); defer { try? FileManager.default.removeItem(at:root) }
        for n in 0..<55 { try Data("file-\(n)".utf8).write(to:root.appendingPathComponent("photo-\(n).jpg")) }
        let folder=try PhotoFolderOrganizer.scan(roots:[root])
        let report=try LibraryFolderComparator.compare(library:library(initial.files[0]),folder:folder)
        XCTAssertEqual(report.page(category:.folderOnly,query:"",page:0).entries.count,50)
        XCTAssertEqual(report.page(category:.folderOnly,query:"photo-54",page:99).total,1)
        XCTAssertEqual(report.page(category:.folderOnly,query:"photo-54",page:99).page,0)
    }
    func testVisualCandidateDoesNotBecomeExactAndUnsupportedRemainsVisible() throws {
        let (root, folder)=try fixture(); defer { try? FileManager.default.removeItem(at:root) }
        let file=folder.files[0], feature=LibraryVisualSignature(hash:0x123456,red:90,green:100,blue:110,aspect:1.5)
        let item=LibraryScanItem(id:"visual",filename:"보정.jpg",date:nil,mediaType:1,resources:[.init(role:1,digest:"other",bytes:10)],visual:feature,issue:nil)
        let lib=try LibraryScanClassifier.report([item],access:.full,includeVisual:true)
        let report=try LibraryFolderComparator.compare(library:lib,folder:folder,visuals:[file.id:feature],visualIssues:[folder.files[1].id:"미리보기 미지원"],visualAnalyzed:true)
        XCTAssertEqual(report.rows(in:.similar).count,1)
        XCTAssertEqual(report.rows(in:.inLibrary).count,0)
        XCTAssertEqual(report.entries.first { $0.file?.id == folder.files[1].id }?.category,.folderOnly)
        XCTAssertTrue(report.entries.first { $0.file?.id == folder.files[1].id }?.detail.contains("미지원") == true)
    }

    func testCompositeLivePhotoResourceMatchDoesNotAssertAssetEquivalence() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try Data("still_image_bytes".utf8).write(to: root.appendingPathComponent("still.jpg"))
        try Data("paired_motion_bytes".utf8).write(to: root.appendingPathComponent("motion.mov"))
        try Data("unrelated_photo_bytes".utf8).write(to: root.appendingPathComponent("unrelated.jpg"))

        let folder = try PhotoFolderOrganizer.scan(roots: [root])
        let stillFile = try XCTUnwrap(folder.files.first { $0.path == "still.jpg" })
        let motionFile = try XCTUnwrap(folder.files.first { $0.path == "motion.mov" })
        let unrelatedFile = try XCTUnwrap(folder.files.first { $0.path == "unrelated.jpg" })

        let livePhotoItem = LibraryScanItem(
            id: "live-asset-1",
            filename: "LivePhoto.jpg",
            date: Date(timeIntervalSince1970: 100),
            mediaType: 1,
            resources: [
                LibraryResourceSignature(role: 1, digest: stillFile.digest, bytes: UInt64(stillFile.size)),
                LibraryResourceSignature(role: 9, digest: motionFile.digest, bytes: UInt64(motionFile.size))
            ],
            visual: nil,
            issue: nil
        )

        let library = try LibraryScanClassifier.report([livePhotoItem], access: .full, includeVisual: false)
        let report = try LibraryFolderComparator.compare(library: library, folder: folder)

        // Verify still photo matches role 1 "원본 사진"
        let stillEntry = try XCTUnwrap(report.entries.first { $0.file?.id == stillFile.id })
        XCTAssertEqual(stillEntry.category, .inLibrary)
        XCTAssertEqual(stillEntry.match?.resource.role, 1)
        XCTAssertEqual(stillEntry.match?.roleLabel, AppL10n.message("p9526555a359f"))
        XCTAssertEqual(stillEntry.match?.item.id, "live-asset-1")

        // Verify paired video matches role 9 "Live Photo 영상"
        let motionEntry = try XCTUnwrap(report.entries.first { $0.file?.id == motionFile.id })
        XCTAssertEqual(motionEntry.category, .inLibrary)
        XCTAssertEqual(motionEntry.match?.resource.role, 9)
        XCTAssertEqual(motionEntry.match?.roleLabel, AppL10n.message("p392ced3cdac0"))
        XCTAssertEqual(motionEntry.match?.item.id, "live-asset-1")

        // Verify unrelated file is folderOnly
        let unrelatedEntry = try XCTUnwrap(report.entries.first { $0.file?.id == unrelatedFile.id })
        XCTAssertEqual(unrelatedEntry.category, .folderOnly)

        XCTAssertEqual(report.count(.inLibrary), 2)
        XCTAssertEqual(report.count(.folderOnly), 1)
        XCTAssertEqual(report.count(.unresolved), 0)
    }

    func testEditedAndAlternateResourceRolesDistinguishOriginalAndRenderedVersions() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try Data("raw_original_bytes".utf8).write(to: root.appendingPathComponent("raw.cr3"))
        try Data("alternate_jpeg_bytes".utf8).write(to: root.appendingPathComponent("alt.jpg"))
        try Data("rendered_edit_bytes".utf8).write(to: root.appendingPathComponent("edit.jpg"))
        try Data("adjustment_metadata_bytes".utf8).write(to: root.appendingPathComponent("adj.plist"))

        let folder = try PhotoFolderOrganizer.scan(roots: [root])
        let rawFile = try XCTUnwrap(folder.files.first { $0.path == "raw.cr3" })
        let altFile = try XCTUnwrap(folder.files.first { $0.path == "alt.jpg" })
        let editFile = try XCTUnwrap(folder.files.first { $0.path == "edit.jpg" })
        let adjFile = try XCTUnwrap(folder.files.first { $0.path == "adj.plist" })

        let compositeItem = LibraryScanItem(
            id: "composite-asset",
            filename: "RAW_Asset.cr3",
            date: Date(timeIntervalSince1970: 200),
            mediaType: 1,
            resources: [
                LibraryResourceSignature(role: 1, digest: rawFile.digest, bytes: UInt64(rawFile.size)),
                LibraryResourceSignature(role: 4, digest: altFile.digest, bytes: UInt64(altFile.size)),
                LibraryResourceSignature(role: 5, digest: editFile.digest, bytes: UInt64(editFile.size)),
                LibraryResourceSignature(role: 7, digest: adjFile.digest, bytes: UInt64(adjFile.size))
            ],
            visual: nil,
            issue: nil
        )

        let library = try LibraryScanClassifier.report([compositeItem], access: .full, includeVisual: false)
        let report = try LibraryFolderComparator.compare(library: library, folder: folder)

        let rawEntry = try XCTUnwrap(report.entries.first { $0.file?.id == rawFile.id })
        XCTAssertEqual(rawEntry.match?.roleLabel, AppL10n.message("p9526555a359f"))
        XCTAssertEqual(rawEntry.match?.resource.role, 1)

        let altEntry = try XCTUnwrap(report.entries.first { $0.file?.id == altFile.id })
        XCTAssertEqual(altEntry.match?.roleLabel, AppL10n.message("p59a2992927bc"))
        XCTAssertEqual(altEntry.match?.resource.role, 4)

        let editEntry = try XCTUnwrap(report.entries.first { $0.file?.id == editFile.id })
        XCTAssertEqual(editEntry.match?.roleLabel, AppL10n.message("peb36205df5e8"))
        XCTAssertEqual(editEntry.match?.resource.role, 5)

        let adjEntry = try XCTUnwrap(report.entries.first { $0.file?.id == adjFile.id })
        XCTAssertEqual(adjEntry.match?.roleLabel, AppL10n.message("pa24ddd497eac"))
        XCTAssertEqual(adjEntry.match?.resource.role, 7)

        XCTAssertEqual(report.count(.inLibrary), 4)
        XCTAssertEqual(report.count(.folderOnly), 0)
        XCTAssertEqual(report.count(.unresolved), 0)
    }

    func testUnreadableAssetOrLimitedAccessMarksAllNonMatchesAsUnresolved() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try Data("matched_photo_bytes".utf8).write(to: root.appendingPathComponent("matched.jpg"))
        try Data("missing_photo_1_bytes".utf8).write(to: root.appendingPathComponent("missing1.jpg"))
        try Data("missing_photo_2_bytes".utf8).write(to: root.appendingPathComponent("missing2.jpg"))

        let folder = try PhotoFolderOrganizer.scan(roots: [root])
        let matchedFile = try XCTUnwrap(folder.files.first { $0.path == "matched.jpg" })
        let missingFile1 = try XCTUnwrap(folder.files.first { $0.path == "missing1.jpg" })
        let missingFile2 = try XCTUnwrap(folder.files.first { $0.path == "missing2.jpg" })

        let validItem = LibraryScanItem(
            id: "valid-item",
            filename: "valid.jpg",
            date: Date(timeIntervalSince1970: 300),
            mediaType: 1,
            resources: [
                LibraryResourceSignature(role: 1, digest: matchedFile.digest, bytes: UInt64(matchedFile.size))
            ],
            visual: nil,
            issue: nil
        )

        let brokenItem = LibraryScanItem(
            id: "broken-item",
            filename: "broken.jpg",
            date: Date(timeIntervalSince1970: 300),
            mediaType: 1,
            resources: nil,
            visual: nil,
            issue: "iCloud 원본 다운로드 실패"
        )

        // Case A: Full access, but one asset failed reading resources -> fullCoverage is false
        let brokenLibrary = try LibraryScanClassifier.report([validItem, brokenItem], access: .full, includeVisual: false)
        let reportBroken = try LibraryFolderComparator.compare(library: brokenLibrary, folder: folder)

        XCTAssertEqual(reportBroken.count(.inLibrary), 1)
        XCTAssertEqual(reportBroken.entries.first { $0.file?.id == matchedFile.id }?.category, .inLibrary)
        XCTAssertEqual(reportBroken.count(.folderOnly), 0, "FolderOnly cannot be claimed when library has unreadable assets")
        XCTAssertEqual(reportBroken.count(.unresolved), 2)
        XCTAssertEqual(reportBroken.entries.first { $0.file?.id == missingFile1.id }?.category, .unresolved)
        XCTAssertEqual(reportBroken.entries.first { $0.file?.id == missingFile2.id }?.category, .unresolved)

        // Case B: Limited access -> fullCoverage is false
        let limitedLibrary = try LibraryScanClassifier.report([validItem], access: .limited, includeVisual: false)
        let reportLimited = try LibraryFolderComparator.compare(library: limitedLibrary, folder: folder)

        XCTAssertEqual(reportLimited.count(.inLibrary), 1)
        XCTAssertEqual(reportLimited.entries.first { $0.file?.id == matchedFile.id }?.category, .inLibrary)
        XCTAssertEqual(reportLimited.count(.folderOnly), 0, "FolderOnly cannot be claimed under limited library access")
        XCTAssertEqual(reportLimited.count(.unresolved), 2)
        XCTAssertEqual(reportLimited.entries.first { $0.file?.id == missingFile1.id }?.category, .unresolved)
        XCTAssertEqual(reportLimited.entries.first { $0.file?.id == missingFile2.id }?.category, .unresolved)
    }
}

final class LibraryFolderWitnessTests: XCTestCase {
    func testByteComparisonHandlesDifferentChunkBoundariesAndRefusesMismatch() throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        try Data("abcdef".utf8).write(to:root.appendingPathComponent("file.jpg"))
        let plan=try PhotoFolderOrganizer.scan(roots:[root]), file=plan.files[0]
        let witness=try LibraryFolderFileWitness(root:root,identity:plan.rootIDs[0],file:file)
        XCTAssertTrue(witness.accept(Data("ab".utf8)))
        XCTAssertTrue(witness.accept(Data("cdef".utf8)))
        XCTAssertNoThrow(try witness.finish())
        let mismatch=try LibraryFolderFileWitness(root:root,identity:plan.rootIDs[0],file:file)
        XCTAssertFalse(mismatch.accept(Data("abcXef".utf8)))
        XCTAssertThrowsError(try mismatch.finish())
        let short=try LibraryFolderFileWitness(root:root,identity:plan.rootIDs[0],file:file)
        XCTAssertTrue(short.accept(Data("abc".utf8)))
        XCTAssertThrowsError(try short.finish())
    }
    func testFileReplacementAfterComparisonIsRefused() throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        let url=root.appendingPathComponent("file.jpg")
        try Data("same".utf8).write(to:url)
        let plan=try PhotoFolderOrganizer.scan(roots:[root]), file=plan.files[0]
        let witness=try LibraryFolderFileWitness(root:root,identity:plan.rootIDs[0],file:file)
        XCTAssertTrue(witness.accept(Data("same".utf8)))
        try Data("same".utf8).write(to:url,options:.atomic)
        XCTAssertThrowsError(try witness.finish())
    }
}

@MainActor final class LibraryFolderModelTests: XCTestCase {
    func testEmptyFullyAccessibleLibraryCanBeComparedWithFolder() {
        XCTAssertTrue(LibraryAccessPreparation(access:.full,count:0).canCompareFolder)
        XCTAssertFalse(LibraryAccessPreparation(access:.denied,count:0).canCompareFolder)
    }
    func testSourceValidationFailureInvalidatesPreviousComparison() async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        let file=root.appendingPathComponent("trial.jpg")
        try Data("trial".utf8).write(to:file)
        let folder=try PhotoFolderOrganizer.scan(roots:[root])
        let library=try LibraryScanClassifier.report([],access:.full,includeVisual:false)
        let report=try LibraryFolderComparator.compare(library:library,folder:folder)
        let suite="pm-cross-\(UUID())"
        let defaults=UserDefaults(suiteName:suite)!
        defer { defaults.removePersistentDomain(forName:suite) }
        var visualCalled=false
        var verificationError: String?
        let model=PhotoMasterModel(directoryBookmarks:.init(defaults:defaults),
            supportDirectoryProvider:{root.appendingPathComponent("support")},directoryChooser:{root},photoLibrary:CrossLibraryAdapter(),libraryMonitorFactory:{ _ in nil },
            libraryFolderScan:{ _,_,_ in report },libraryFolderVisual:{ input,_,_ in
                visualCalled=true
                let handle=try OrganizationRoot(root)
                do {
                    try handle.verify(input.folder.files[0])
                } catch {
                    verificationError = error.localizedDescription
                    throw error
                }
                return input
            })
        model.selectOrganizationLibrary(true); model.chooseLibraryComparisonFolder()
        await model.preparePhotoLibrary(); await model.scanPhotoLibrary()
        XCTAssertNotNil(model.libraryFolderReport)
        try Data("changed".utf8).write(to:file)
        await model.analyzeLibraryFolderVisual()
        XCTAssertTrue(visualCalled)
        XCTAssertNil(model.libraryFolderReport)
        XCTAssertEqual(model.libraryState.phase,.failed)
        let detail = try XCTUnwrap(verificationError)
        XCTAssertEqual(model.organizationMessage, AppL10n.message("pe6c6df4d03a2", arguments: [detail]))
    }
    func testChosenFolderUsesCrossScannerAndStopDiscardsLateResult() async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        try Data("trial".utf8).write(to:root.appendingPathComponent("trial.jpg"))
        let folder=try PhotoFolderOrganizer.scan(roots:[root])
        let library=try LibraryScanClassifier.report([],access:.full,includeVisual:false)
        let report=try LibraryFolderComparator.compare(library:library,folder:folder)
        let adapter=CrossLibraryAdapter()
        var continuation:CheckedContinuation<LibraryFolderComparisonReport,Error>?
        let suite="pm-cross-\(UUID())"
        let defaults=UserDefaults(suiteName:suite)!
        defer { defaults.removePersistentDomain(forName:suite) }
        let model=PhotoMasterModel(directoryBookmarks:.init(defaults:defaults),
            supportDirectoryProvider:{root.appendingPathComponent("support")},directoryChooser:{root},photoLibrary:adapter,libraryMonitorFactory:{ _ in nil },
            libraryFolderScan:{ url,network,_ in
                XCTAssertEqual(url,root); XCTAssertFalse(network)
                return try await withCheckedThrowingContinuation { continuation=$0 }
            })
        model.selectOrganizationLibrary(true); model.chooseLibraryComparisonFolder()
        await model.preparePhotoLibrary()
        let task=Task { await model.scanPhotoLibrary() }
        while continuation == nil { await Task.yield() }
        model.cancel()
        XCTAssertTrue(model.working)
        XCTAssertEqual(model.libraryState.phase,.stopping)
        continuation?.resume(returning:report)
        await task.value
        XCTAssertNil(model.libraryFolderReport)
        XCTAssertNil(model.libraryScanReport)
        XCTAssertEqual(model.libraryState.phase,.stopped)
        XCTAssertFalse(model.working)
    }
}
@MainActor private final class CrossLibraryAdapter: PhotoLibraryAccessAdapter {
    func authorization()->LibraryAccess { .full }
    func requestAuthorization() async -> LibraryAccess { .full }
    func assetLocalIdentifiers() throws -> [String] { ["trial"] }
}

final class LibraryFolderFiftyImageTests: XCTestCase {
    func testCrossComparisonWithPristineSyntheticResourcesAndFolderFiles() throws {
        guard let path=ProcessInfo.processInfo.environment["PM_ORGANIZER_50_TRIAL"] else { throw XCTSkip("Opt-in 50 synthetic images; no user Photos library access") }
        let base=URL(fileURLWithPath:path), o=base.appendingPathComponent("O"), t=base.appendingPathComponent("T")
        let libraryFolder=try PhotoFolderOrganizer.scan(roots:[o]), target=try PhotoFolderOrganizer.scan(roots:[t])
        XCTAssertEqual(libraryFolder.files.count+target.files.count,50)
        let items=libraryFolder.files.map { file in LibraryScanItem(id:file.path,filename:file.path,date:file.date,mediaType:1,resources:[.init(role:1,digest:file.digest,bytes:UInt64(file.size))],visual:nil,issue:nil) }
        let library=try LibraryScanClassifier.report(items,access:.full,includeVisual:false)
        let report=try LibraryFolderComparator.compare(library:library,folder:target)
        let digests=Set(libraryFolder.files.map(\.digest))
        let expectedMatches=target.files.filter { digests.contains($0.digest) }
        XCTAssertEqual(report.count(.inLibrary),expectedMatches.count)
        XCTAssertEqual(report.count(.folderOnly),target.files.count-expectedMatches.count)
        XCTAssertEqual(report.count(.unresolved),0)
        for entry in report.rows(in:.inLibrary) {
            let file=try XCTUnwrap(entry.file), match=try XCTUnwrap(entry.match)
            let data=try Data(contentsOf:o.appendingPathComponent(match.item.id))
            let witness=try LibraryFolderFileWitness(root:t,identity:target.rootIDs[0],file:file)
            for start in stride(from:0,to:data.count,by:127) { XCTAssertTrue(witness.accept(data.subdata(in:start..<min(data.count,start+127)))) }
            try witness.finish()
        }
        let limited=try LibraryScanClassifier.report(items,access:.limited,includeVisual:false)
        let partial=try LibraryFolderComparator.compare(library:limited,folder:target)
        XCTAssertEqual(partial.count(.inLibrary),expectedMatches.count)
        XCTAssertEqual(partial.count(.folderOnly),0)
        XCTAssertEqual(partial.count(.unresolved),target.files.count-expectedMatches.count)
        print("CROSS_50 syntheticLibraryResources=\(items.count) folderFiles=\(target.files.count) exactByteCompared=\(expectedMatches.count) folderOnly=\(report.count(.folderOnly)) limitedUnknown=\(partial.count(.unresolved)); nativePhotoKitAccess=false")
    }
}

@MainActor final class LibraryFolderVisualTrialTests: XCTestCase {
    func testCrossVisualFeaturesWithActualSignedPreviewHelper() async throws {
        let env=ProcessInfo.processInfo.environment
        guard let path=env["PM_ORGANIZER_50_TRIAL"],let cli=env["PM_CLI_EXECUTABLE"],let helper=env["PM_PREVIEW_HELPER"] else { throw XCTSkip("Synthetic cross visual trial requires signed preview helper") }
        let base=URL(fileURLWithPath:path),o=base.appendingPathComponent("O"),t=base.appendingPathComponent("T")
        let original=try PhotoFolderOrganizer.scan(roots:[o]),target=try PhotoFolderOrganizer.scan(roots:[t])
        var items:[LibraryScanItem]=[]
        for file in original.files {
            let data=try Data(contentsOf:o.appendingPathComponent(file.path))
            let source=try XCTUnwrap(CGImageSourceCreateWithData(data as CFData,nil))
            let props=try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any])
            let width=try XCTUnwrap(props[kCGImagePropertyPixelWidth] as? Int),height=try XCTUnwrap(props[kCGImagePropertyPixelHeight] as? Int)
            let feature=LibraryVisualSignature.make(data,width:width,height:height)
            items.append(.init(id:file.path,filename:file.path,date:file.date,mediaType:1,resources:[.init(role:1,digest:file.digest,bytes:UInt64(file.size))],visual:feature,issue:nil))
        }
        let library=try LibraryScanClassifier.report(items,access:.full,includeVisual:true)
        var visuals:[String:LibraryVisualSignature]=[:]
        let session=UUID()
        for file in target.files {
            let request=ComparisonPreviewRequest(sessionID:session,root:t,rootIdentity:target.rootIDs[0],file:file,helper:URL(fileURLWithPath:helper))
            let payload=try await ComparisonPreviewStore.render(request,engine:EngineRunner(executableURL:URL(fileURLWithPath:cli)))
            let source=try XCTUnwrap(CGImageSourceCreateWithData(payload.data as CFData,nil))
            let props=try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any])
            let width=try XCTUnwrap(props[kCGImagePropertyPixelWidth] as? Int),height=try XCTUnwrap(props[kCGImagePropertyPixelHeight] as? Int)
            visuals[file.id]=LibraryVisualSignature.make(payload.data,width:width,height:height)
        }
        let result=try LibraryFolderComparator.compare(library:library,folder:target,visuals:visuals,visualAnalyzed:true)
        XCTAssertEqual(result.count(.inLibrary),5)
        XCTAssertGreaterThan(result.count(.similar),0)
        XCTAssertEqual(result.entries.count,25)
        print("CROSS_VISUAL_50 exact=\(result.count(.inLibrary)) similar=\(result.count(.similar)) folderOnly=\(result.count(.folderOnly)); signedFolderPreviewHelper=true nativePhotoKitAccess=false")
    }
}
