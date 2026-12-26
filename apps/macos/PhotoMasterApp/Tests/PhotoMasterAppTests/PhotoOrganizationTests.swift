import Foundation
import XCTest
@testable import PhotoMasterApp

final class PhotoOrganizationTests: XCTestCase {
    private func fixture() throws -> (URL, URL, URL) {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("pm-organize-tests-\(UUID().uuidString)")
        let o = base.appendingPathComponent("O"), t = base.appendingPathComponent("T")
        try FileManager.default.createDirectory(at: o, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: t, withIntermediateDirectories: true)
        return (base, o, t)
    }
    private func write(_ root: URL, _ path: String, _ content: String) throws {
        let file = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(content.utf8).write(to: file)
    }
    private func actions(_ plan: PhotoOrganizationPlan) throws -> OrganizationActions {
        try plan.actions(keepers: [:], selectedGroups: Set(plan.duplicateGroups.map(\.id)), selectedCandidates: [])
    }
    func testUnreadableMacOSSystemFoldersAreExcludedButHiddenPhotosRemain() throws {
        let (base,o,t) = try fixture(); defer { try? FileManager.default.removeItem(at:base) }
        try write(o,"original.jpg","same"); try write(t,"copy.jpg","same")
        try write(o,".hidden/kept.jpg","hidden photo")
        try write(o,"._original.jpg","AppleDouble metadata")
        try write(o,".DS_Store","Finder metadata")
        let names = [".Spotlight-V100", ".Trashes", ".fseventsd", ".TemporaryItems", ".DocumentRevisions-V100"]
        var protected: [URL] = []
        defer {
            for directory in protected {
                try? FileManager.default.setAttributes([.posixPermissions:0o700],ofItemAtPath:directory.path)
            }
        }
        for root in [o,t] {
            for name in names {
                let directory = root.appendingPathComponent(name)
                try write(root,"\(name)/system.jpg","not a photo input")
                protected.append(directory)
                try FileManager.default.setAttributes([.posixPermissions:0],ofItemAtPath:directory.path)
            }
        }
        let plan = try PhotoFolderOrganizer.scan(roots:[o,t])
        XCTAssertEqual(Set(plan.files.map(\.label)),["O / original.jpg","O / .hidden/kept.jpg","T / copy.jpg"])
        XCTAssertEqual(plan.duplicateCount,1)
        try PhotoFolderOrganizer.validate(plan)
    }
    func testUnreadableOrdinaryPhotoFolderStillReportsAnError() throws {
        let (base,o,_) = try fixture(); defer { try? FileManager.default.removeItem(at:base) }
        try write(o,"Photos/photo.jpg","photo")
        let directory = o.appendingPathComponent("Photos")
        defer { try? FileManager.default.setAttributes([.posixPermissions:0o700],ofItemAtPath:directory.path) }
        try FileManager.default.setAttributes([.posixPermissions:0],ofItemAtPath:directory.path)
        XCTAssertThrowsError(try PhotoFolderOrganizer.scan(roots:[o]))
    }
    func testSelectedExternalVolumeReadOnlyListing() throws {
        guard let path = ProcessInfo.processInfo.environment["PM_READ_ONLY_SCAN_ROOT"] else {
            throw XCTSkip("Set PM_READ_ONLY_SCAN_ROOT for an opt-in, read-only external volume listing.")
        }
        let paths = try OrganizationRoot(URL(fileURLWithPath:path)).listing()
        XCTAssertFalse(paths.contains { $0.split(separator:"/").contains { PhotoFolderOrganizer.excludesSystemEntry(String($0)) } })
        print("Read-only external volume listing: \(paths.count) regular files, no photo payload reads or mutations.")
    }
    func testOriginDuplicatesAndRenamedTargetCopiesUseOneKeeperInO() throws {
        let (base,o,t) = try fixture(); defer { try? FileManager.default.removeItem(at: base) }
        try write(o,"keep.jpg","same"); try write(o,"nested/copy.png","same")
        try write(t,"elsewhere/renamed.heic","same"); try write(t,"new.jpg","new")
        try write(t,"nested/new-copy.jpg","new")
        let plan = try PhotoFolderOrganizer.scan(roots: [o,t])
        XCTAssertEqual(plan.duplicateCount,3)
        XCTAssertEqual(plan.groups.first { $0.files.count == 3 }?.keeper.root,0)
        let result = try PhotoFolderOrganizer.apply(plan, actions: actions(plan), disposition: .folder) {_,_ in}
        XCTAssertFalse(result.isEmpty)
        let after = try PhotoFolderOrganizer.scan(roots: [o,t])
        XCTAssertEqual(after.files.filter { $0.root == 0 }.count,1)
        XCTAssertEqual(try Data(contentsOf:t.appendingPathComponent("new.jpg")),Data("new".utf8))
        XCTAssertEqual(try Data(contentsOf:o.appendingPathComponent("keep.jpg")),Data("same".utf8))
        let batch = try FileManager.default.contentsOfDirectory(at: o.appendingPathComponent("중복사진"), includingPropertiesForKeys: nil).first { $0.lastPathComponent != PhotoFolderOrganizer.marker }!
        XCTAssertTrue(FileManager.default.fileExists(atPath:batch.appendingPathComponent("원래위치.jsonl").path))
    }
    func testEmptyOriginAndKeepDispositionDoesNotImportOrRemoveT() throws {
        let (base,o,t) = try fixture(); defer { try? FileManager.default.removeItem(at: base) }
        try write(t,"a.jpg","new"); try write(t,"b.jpg","new")
        let plan = try PhotoFolderOrganizer.scan(roots: [o,t])
        XCTAssertEqual(plan.duplicateCount,1)
        _ = try PhotoFolderOrganizer.apply(plan, actions: actions(plan), disposition: .keep) {_,_ in}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath:o.path).count,0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath:t.path).count,2)
    }
    func testSingleOriginAndUserKeeperOverride() throws {
        let (base,o,_) = try fixture(); defer { try? FileManager.default.removeItem(at: base) }
        try write(o,"a.jpg","same"); try write(o,"b.jpg","same")
        let plan = try PhotoFolderOrganizer.scan(roots:[o]); let group = try XCTUnwrap(plan.duplicateGroups.first)
        let chosen = try plan.actions(keepers:[group.id:"0:b.jpg"], selectedGroups:[group.id], selectedCandidates:[])
        _ = try PhotoFolderOrganizer.apply(plan, actions: chosen, disposition: .folder) {_,_ in}
        XCTAssertFalse(FileManager.default.fileExists(atPath:o.appendingPathComponent("a.jpg").path))
        XCTAssertEqual(try Data(contentsOf:o.appendingPathComponent("b.jpg")),Data("same".utf8))
    }
    func testUniqueNameCollisionDoesNotImportAndKeepsModificationDate() throws {
        let (base,o,t) = try fixture(); defer { try? FileManager.default.removeItem(at: base) }
        try write(o,"same.jpg","original"); try write(t,"same.jpg","new")
        let old = Date(timeIntervalSince1970:1_200_000_000)
        try FileManager.default.setAttributes([.modificationDate:old],ofItemAtPath:t.appendingPathComponent("same.jpg").path)
        let plan = try PhotoFolderOrganizer.scan(roots:[o,t])
        _ = try PhotoFolderOrganizer.apply(plan, actions:actions(plan),disposition:.keep) {_,_ in}
        XCTAssertEqual(try Data(contentsOf:o.appendingPathComponent("same.jpg")),Data("original".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath:o.appendingPathComponent("same-1.jpg").path))
        XCTAssertEqual(try Data(contentsOf:t.appendingPathComponent("same.jpg")),Data("new".utf8))
        let attributes = try FileManager.default.attributesOfItem(atPath:t.appendingPathComponent("same.jpg").path)
        XCTAssertEqual(attributes[.modificationDate] as? Date,old)
    }
    func testChangedSourceOrAddedFileRejectsBeforeAnyImportOrMove() throws {
        for added in [false,true] {
            let (base,o,t) = try fixture(); defer { try? FileManager.default.removeItem(at:base) }
            try write(o,"original.jpg","same"); try write(t,"duplicate.jpg","same"); try write(t,"new.jpg","new")
            let plan = try PhotoFolderOrganizer.scan(roots:[o,t])
            try write(t,added ? "added.jpg" : "duplicate.jpg","changed")
            XCTAssertThrowsError(try PhotoFolderOrganizer.apply(plan,actions:actions(plan),disposition:.folder) {_,_ in})
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath:o.path),["original.jpg"])
            XCTAssertEqual(try Data(contentsOf:t.appendingPathComponent("new.jpg")),Data("new".utf8))
        }
    }
    func testSymlinkOverlapAndPhotosLibraryAreRefused() throws {
        let (base,o,t) = try fixture(); defer { try? FileManager.default.removeItem(at:base) }
        try write(t,"file.jpg","new")
        try FileManager.default.createSymbolicLink(at:o.appendingPathComponent("link"),withDestinationURL:t)
        let planWithLink = try PhotoFolderOrganizer.scan(roots:[o,t])
        XCTAssertEqual(planWithLink.files.map(\.path), ["file.jpg"])
        XCTAssertEqual(planWithLink.issues.map(\.path), ["link"])
        try FileManager.default.removeItem(at:o.appendingPathComponent("link"))
        XCTAssertThrowsError(try PhotoFolderOrganizer.scan(roots:[o,o]))
        let library = o.appendingPathComponent("System.photoslibrary")
        try FileManager.default.createDirectory(at:library,withIntermediateDirectories:true)
        let plan = try PhotoFolderOrganizer.scan(roots:[o])
        XCTAssertTrue(plan.files.isEmpty)
        XCTAssertEqual(plan.skippedLibraries,["O / System.photoslibrary"])
        XCTAssertThrowsError(try PhotoFolderOrganizer.scan(roots:[library]))
    }
    func testSkippedLinkCheckpointFailureIsNotSilenced() throws {
        let (base,o,t) = try fixture(); defer { try? FileManager.default.removeItem(at:base) }
        try FileManager.default.createSymbolicLink(at:o.appendingPathComponent("link"),withDestinationURL:t)
        enum CheckpointFailure: Error { case failed }
        XCTAssertThrowsError(try PhotoFolderOrganizer.scan(roots:[o],onIssue:{ _ in throw CheckpointFailure.failed })) {
            XCTAssertTrue($0 is CheckpointFailure)
        }
    }
    func testEnclosingPhotoFolderSkipsUnreadableLibraryAndKeepsRegularFiles() throws {
        let (base,o,_) = try fixture(); defer { try? FileManager.default.removeItem(at:base) }
        try write(o,"regular.jpg","photo")
        try write(o,"System.photoslibrary/originals/photo.jpg","library resource")
        let library = o.appendingPathComponent("System.photoslibrary")
        defer { try? FileManager.default.setAttributes([.posixPermissions:0o700],ofItemAtPath:library.path) }
        try FileManager.default.setAttributes([.posixPermissions:0],ofItemAtPath:library.path)
        let plan = try PhotoFolderOrganizer.scan(roots:[o])
        XCTAssertEqual(plan.files.map(\.path),["regular.jpg"])
        XCTAssertEqual(plan.skippedLibraries,["O / System.photoslibrary"])
        try PhotoFolderOrganizer.validate(plan)
        XCTAssertThrowsError(try PhotoFolderOrganizer.scan(roots:[library]))
    }
    func testUserCanLeaveExactGroupUntouched() throws {
        let (base,o,_) = try fixture(); defer { try? FileManager.default.removeItem(at:base) }
        try write(o,"a.jpg","same"); try write(o,"b.jpg","same")
        let plan = try PhotoFolderOrganizer.scan(roots:[o])
        let selected = try plan.actions(keepers:[:],selectedGroups:[],selectedCandidates:[])
        XCTAssertTrue(selected.duplicates.isEmpty)
        _ = try PhotoFolderOrganizer.apply(plan,actions:selected,disposition:.folder) {_,_ in}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath:o.path).count,2)
    }
    func testUncheckedCrossRootGroupDoesNotImportAnotherIdenticalCopy() throws {
        let (base,o,t) = try fixture(); defer { try? FileManager.default.removeItem(at:base) }
        try write(o,"original.jpg","same"); try write(t,"duplicate.jpg","same")
        let plan = try PhotoFolderOrganizer.scan(roots:[o,t])
        let selected = try plan.actions(keepers:[:],selectedGroups:[],selectedCandidates:[])
        XCTAssertTrue(selected.duplicates.isEmpty)
        _ = try PhotoFolderOrganizer.apply(plan,actions:selected,disposition:.keep) {_,_ in}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath:o.path),["original.jpg"])
        XCTAssertTrue(FileManager.default.fileExists(atPath:t.appendingPathComponent("duplicate.jpg").path))
    }
    func testVisualCandidatesNeedExplicitApprovalAndNeverMergeTransitively() throws {
        let (base,o,t) = try fixture(); defer { try? FileManager.default.removeItem(at:base) }
        try write(o,"a.jpg","a"); try write(t,"b.jpg","b"); try write(t,"c.jpg","c")
        var plan = try PhotoFolderOrganizer.scan(roots:[o,t])
        let a = plan.files.first {$0.path == "a.jpg"}!, b = plan.files.first {$0.path == "b.jpg"}!, c = plan.files.first {$0.path == "c.jpg"}!
        let ab = OrganizationCandidate(keeper:a,duplicate:b,reason:"review"), bc = OrganizationCandidate(keeper:b,duplicate:c,reason:"review")
        plan.candidates = [ab,bc]
        XCTAssertTrue(try actions(plan).duplicates.isEmpty)
        let selected = try plan.actions(keepers:[:],selectedGroups:[],selectedCandidates:[ab.id])
        XCTAssertEqual(selected.duplicates.map(\.id),[b.id])
        XCTAssertTrue(selected.survivors.contains(c))
        XCTAssertThrowsError(try plan.actions(keepers:[:],selectedGroups:[],selectedCandidates:[ab.id,bc.id]))
        let reverse = try plan.actions(keepers:[:],selectedGroups:[],selectedCandidates:[ab.id],candidateKeepers:[ab.id:b.id])
        XCTAssertEqual(reverse.duplicates.map(\.id),[a.id])
        XCTAssertTrue(reverse.survivors.contains(b))
    }
    func testRootReplacementBlocksMutations() throws {
        let (base,o,t) = try fixture(); defer { try? FileManager.default.removeItem(at:base) }
        try write(o,"original.jpg","same"); try write(t,"new.jpg","new")
        let plan = try PhotoFolderOrganizer.scan(roots:[o,t])
        try FileManager.default.moveItem(at:o,to:base.appendingPathComponent("old-O"))
        try FileManager.default.createDirectory(at:o,withIntermediateDirectories:false)
        try write(o,"original.jpg","same")
        XCTAssertThrowsError(try PhotoFolderOrganizer.apply(plan,actions:actions(plan),disposition:.folder) {_,_ in})
        XCTAssertFalse(FileManager.default.fileExists(atPath:o.appendingPathComponent("new.jpg").path))
    }
    func testCancellationAfterFirstMoveLeavesKeeperAndRemainingCopies() async throws {
        let (base,o,t) = try fixture(); defer { try? FileManager.default.removeItem(at:base) }
        try write(t,"a.jpg","same"); try write(t,"b.jpg","same"); try write(t,"c.jpg","same")
        let plan = try PhotoFolderOrganizer.scan(roots:[o,t]), selected = try actions(plan)
        let task = Task.detached {
            try PhotoFolderOrganizer.apply(plan,actions:selected,disposition:.folder) {_,_ in
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        do { _ = try await task.value; XCTFail("Cancelled operation must not complete") } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(try Data(contentsOf:t.appendingPathComponent("a.jpg")),Data("same".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath:o.appendingPathComponent("a.jpg").path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath:t.path).count,2)
    }
    func testHardLinkedCopiesAreRejectedWithoutChangingAnyName() throws {
        let (base,o,_) = try fixture(); defer { try? FileManager.default.removeItem(at:base) }
        try write(o,"a.jpg","same")
        try FileManager.default.linkItem(at:o.appendingPathComponent("a.jpg"),to:o.appendingPathComponent("b.jpg"))
        try FileManager.default.linkItem(at:o.appendingPathComponent("a.jpg"),to:o.appendingPathComponent("c.jpg"))
        let plan = try PhotoFolderOrganizer.scan(roots:[o])
        XCTAssertThrowsError(try PhotoFolderOrganizer.apply(plan,actions:actions(plan),disposition:.folder) {_,_ in})
        XCTAssertEqual(try Data(contentsOf:o.appendingPathComponent("a.jpg")),Data("same".utf8))
        XCTAssertEqual(try PhotoFolderOrganizer.scan(roots:[o]).files.count,3)
    }
    func testOldestFileDateWinsWithinOriginButOriginWinsAcrossRoots() throws {
        let (base,o,t) = try fixture(); defer { try? FileManager.default.removeItem(at:base) }
        try write(o,"older.jpg","same"); try write(o,"newer.jpg","same"); try write(t,"oldest.jpg","same")
        for (root,path,seconds) in [(o,"older.jpg",1_300_000_000.0),(o,"newer.jpg",1_400_000_000.0),(t,"oldest.jpg",1_200_000_000.0)] {
            let date = Date(timeIntervalSince1970:seconds)
            try FileManager.default.setAttributes([.creationDate:date,.modificationDate:date],ofItemAtPath:root.appendingPathComponent(path).path)
        }
        let plan = try PhotoFolderOrganizer.scan(roots:[o,t])
        XCTAssertEqual(plan.groups.first?.keeper.label,"O / older.jpg")
    }
    func testTrashReceivesOnlyDuplicateBatchAfterKeeperIsPresent() throws {
        let (base,o,t) = try fixture(); defer { try? FileManager.default.removeItem(at:base) }
        try write(t,"a.jpg","same"); try write(t,"b.jpg","same")
        let plan = try PhotoFolderOrganizer.scan(roots:[o,t])
        var trashed: URL?
        let received = base.appendingPathComponent("중복 사진")
        _ = try PhotoFolderOrganizer.apply(plan,actions:actions(plan),disposition:.trash,trash:{batch in
            trashed = batch
            XCTAssertEqual(batch.lastPathComponent,"중복 사진")
            XCTAssertEqual(try Data(contentsOf:t.appendingPathComponent("a.jpg")),Data("same".utf8))
            XCTAssertTrue(FileManager.default.fileExists(atPath:batch.appendingPathComponent("T/b.jpg").path))
            XCTAssertTrue(FileManager.default.fileExists(atPath:batch.appendingPathComponent("원래위치.jsonl").path))
            try FileManager.default.moveItem(at:batch,to:received)
        }) {_,_ in}
        XCTAssertNotNil(trashed)
        XCTAssertFalse(FileManager.default.fileExists(atPath:t.appendingPathComponent("b.jpg").path))
        XCTAssertEqual(try Data(contentsOf:received.appendingPathComponent("T/b.jpg")),Data("same".utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath:received.appendingPathComponent("원래위치.jsonl").path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath:o.appendingPathComponent("중복사진").path),[PhotoFolderOrganizer.marker])
    }
    func testTrashFailurePreservesReadableBatchAndRecoveryJournal() throws {
        let (base,o,t) = try fixture(); defer { try? FileManager.default.removeItem(at:base) }
        try write(o,"a.jpg","same"); try write(t,"b.jpg","same")
        let plan = try PhotoFolderOrganizer.scan(roots:[o,t])
        var retained: URL?
        XCTAssertThrowsError(try PhotoFolderOrganizer.apply(plan,actions:actions(plan),disposition:.trash,trash:{batch in
            retained = batch
            throw CocoaError(.fileWriteNoPermission)
        }) {_,_ in})
        let batch = try XCTUnwrap(retained)
        XCTAssertEqual(batch.lastPathComponent,"중복 사진")
        XCTAssertEqual(try Data(contentsOf:batch.appendingPathComponent("T/b.jpg")),Data("same".utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath:batch.appendingPathComponent("원래위치.jsonl").path))
        XCTAssertEqual(try Data(contentsOf:o.appendingPathComponent("a.jpg")),Data("same".utf8))
    }
}

@MainActor
final class PhotoOrganizationModelTests: XCTestCase {
    func testActualEngineFindsVariantsEvenWhenBothRootsHaveExactDuplicates() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let cli = env["PM_CLI_EXECUTABLE"], let helper = env["PM_COMPARISON_HELPER"], let generator = env["PM_PHOTO_FIXTURE_GENERATOR"] else {
            throw XCTSkip("Actual CLI, signed helper and fixtures required")
        }
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:base) }
        let fixture = Process(); fixture.executableURL = URL(fileURLWithPath:generator); fixture.arguments = [base.path,"6"]
        try fixture.run(); fixture.waitUntilExit(); XCTAssertEqual(fixture.terminationStatus,0)
        let o = base.appendingPathComponent("origin"), t = base.appendingPathComponent("one")
        try FileManager.default.copyItem(at:o.appendingPathComponent("00000.png"),to:o.appendingPathComponent("o-copy.png"))
        try FileManager.default.copyItem(at:t.appendingPathComponent("00000-variant.jpg"),to:t.appendingPathComponent("t-copy.jpg"))
        let suite = "PhotoMaster.organize.model.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName:suite)); defer { defaults.removePersistentDomain(forName:suite) }
        var choices = [o,t]
        let model = PhotoMasterModel(directoryBookmarks:DirectoryBookmarkStore(defaults:defaults),
            engineFactory:{EngineRunner(executableURL:URL(fileURLWithPath:cli))},
            supportDirectoryProvider:{base.appendingPathComponent("support")},directoryChooser:{choices.removeFirst()},
            comparisonHelperURL:URL(fileURLWithPath:helper))
        model.chooseComparisonFolder(0); model.chooseComparisonFolder(1)
        await model.scanOrganization()
        XCTAssertTrue(model.organizationPlan?.candidates.isEmpty == true)
        await model.analyzeOrganizationVisual()
        let plan = try XCTUnwrap(model.organizationPlan,model.organizationMessage)
        XCTAssertEqual(plan.duplicateCount,3) // two duplicate pairs and the sidecar cross-root
        let candidate = try XCTUnwrap(plan.candidates.first { $0.keeper.path == "00000.png" && $0.duplicate.path == "00000-variant.jpg" })
        XCTAssertFalse(model.organizationSelectedCandidates.contains(candidate.id))
        let archive = base.appendingPathComponent("archive")
        try FileManager.default.createDirectory(at:archive,withIntermediateDirectories:false)
        try model.organization.setArchive(archive)
        // A visual approval cannot stand in for a comparison-only decision.
        model.organization.updateCandidate(candidate.id,keeper:candidate.keeper.id,treatAsCopy:true,previewsReady:true)
        XCTAssertFalse(model.organizationSelectedCandidates.contains(candidate.id))
        let comparison = try XCTUnwrap(plan.groups.first { $0.id == candidate.duplicate.digest })
        let kept = try XCTUnwrap(comparison.files.first { $0.path == "t-copy.jpg" })
        model.organization.updateExactKeeper(comparison.id,keeper:kept.id)
        model.organization.updateExactGroup(comparison.id,selected:true)
        await model.applyOrganization(.folder)
        XCTAssertNil(model.organizationPlan); XCTAssertFalse(model.working)
        XCTAssertTrue(model.organization.receipt?.finished == true,model.organizationMessage)
        XCTAssertTrue(FileManager.default.fileExists(atPath:o.appendingPathComponent("00000.png").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath:t.appendingPathComponent("00000-variant.jpg").path))
    }
}
