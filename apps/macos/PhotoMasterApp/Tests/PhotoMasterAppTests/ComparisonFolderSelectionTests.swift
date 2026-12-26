import Foundation
import XCTest
@testable import PhotoMasterApp

@MainActor
final class ComparisonFolderSelectionTests: XCTestCase {
    private struct Fixture {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let suite = "personal-folders-\(UUID())"
        var defaults: UserDefaults { UserDefaults(suiteName: suite)! }
        var store: DirectoryBookmarkStore { .init(defaults: defaults) }

        func folder(_ name: String) throws -> URL {
            let url = base.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }
        @MainActor
        func model(choosing choices: [URL] = []) -> PhotoMasterModel {
            var queue = choices
            return PhotoMasterModel(directoryBookmarks: store,
                supportDirectoryProvider: { base.appendingPathComponent("support", isDirectory: true) },
                directoryChooser: { queue.isEmpty ? nil : queue.removeFirst() })
        }
        func cleanup() {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: base)
        }
    }

    func testMultiSelectionSurvivesRestartAndPhotoKitWithoutChangingOldBookmarks() async throws {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        let o = try fixture.folder("O"), a = try fixture.folder("A"), b = try fixture.folder("B")
        let library = try fixture.folder("libraryTarget")
        let key = "PhotoMaster.comparison.1.bookmark"
        try fixture.store.save(a, for: key)
        try fixture.store.save(o, for: "PhotoMaster.comparison.0.bookmark")
        let previous = try XCTUnwrap(fixture.defaults.data(forKey: key))
        let model = fixture.model(choosing: [library])
        model.appendComparisonFolders([b])
        XCTAssertFalse(model.canSwapFolders)
        model.changePhotoSource(.library)
        model.chooseLibraryComparisonFolder()
        model.changePhotoSource(.folders)
        XCTAssertEqual(model.connectedTargets.map(\.path), [a.path, b.path])
        XCTAssertEqual(fixture.defaults.data(forKey: key), previous)
        // Emulate a change made by build 5 after the new version was closed.
        try fixture.store.save(library, for: key)
        let reopened = fixture.model()
        XCTAssertEqual(reopened.connectedTargets.map(\.path), [a.path, b.path])
        XCTAssertEqual(reopened.libraryComparisonFolder?.path, library.path)
        await reopened.scanOrganization()
        XCTAssertEqual(reopened.organizationPlan?.roots.map(\.path), [o.path, a.path, b.path])
        reopened.removeComparisonFolder(1)
        XCTAssertNil(reopened.organizationPlan)
        XCTAssertEqual(fixture.model().connectedTargets.map(\.path), [b.path])
        reopened.removeComparisonFolder(1)
        XCTAssertEqual(fixture.model().comparisonFolders.map { $0?.path }, [o.path, nil])
        XCTAssertEqual(fixture.store.resolve(key)?.path, library.path)
    }

    func testMissingTargetRequiresExplicitSubsetAndPreservesFullSlotList() async throws {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        let o = try fixture.folder("O"), a = try fixture.folder("A"), b = try fixture.folder("B")
        for folder in [o, a, b] {
            try Data([1, 2]).write(to: folder.appendingPathComponent("same.jpg"))
        }
        let model = fixture.model(choosing: [o])
        model.chooseComparisonFolder(0)
        model.appendComparisonFolders([a, b])
        await model.scanOrganization()
        XCTAssertEqual(model.organization.scannedFileCounts, [1, 1, 1])
        model.returnToOrganizationStart()
        try FileManager.default.removeItem(at: b)
        await model.scanOrganization()
        XCTAssertNil(model.organizationPlan)
        XCTAssertEqual(model.comparisonReconnectNeeded, [false, false, true])
        XCTAssertFalse(model.canScanFolders)
        XCTAssertEqual(model.lastKnownTarget(2)?.path, b.path)
        model.useConnectedTargetsOnly(true)
        await model.scanOrganization()
        XCTAssertEqual(model.organizationPlan?.roots.map(\.path), [o.path, a.path])
        XCTAssertEqual(model.organization.scannedFileCounts, [1, 1])
        let reopened = fixture.model()
        XCTAssertEqual(reopened.comparisonReconnectNeeded, [false, false, true])
        XCTAssertFalse(reopened.connectedTargetsOnly)
        XCTAssertFalse(reopened.canScanFolders)
        XCTAssertEqual(reopened.lastKnownTarget(2)?.path, b.path)
        reopened.removeComparisonFolder(2)
        XCTAssertTrue(reopened.canScanFolders)
    }

    func testInvalidBatchAndBusyEditsLeaveSelectionIntact() throws {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        let o = try fixture.folder("O"), a = try fixture.folder("A"), b = try fixture.folder("B")
        let nested = try fixture.folder("A/nested")
        let alias = fixture.base.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: a)
        let model = fixture.model(choosing: [o])
        model.chooseComparisonFolder(0)
        model.appendComparisonFolders([a])
        for invalid in [o, a, nested, alias] {
            model.appendComparisonFolders([b, invalid])
            XCTAssertEqual(model.connectedTargets, [a])
        }
        model.working = true
        model.removeComparisonFolder(1)
        model.appendComparisonFolders([b])
        XCTAssertEqual(model.connectedTargets, [a])
        model.working = false
        model.appendComparisonFolders([b])
        XCTAssertEqual(model.connectedTargets, [a, b])
    }

    func testReferenceSwapAndExplicitUnprotectionSurviveRelaunch() throws {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        let o = try fixture.folder("O"), a = try fixture.folder("A"), archive = try fixture.folder("archive")
        let model = fixture.model(choosing: [o, a, archive])
        model.chooseComparisonFolder(0)
        model.chooseComparisonFolder(1)
        model.chooseArchiveFolder()
        model.swapComparisonFolders()
        let reopened = fixture.model()
        XCTAssertEqual(reopened.organization.archiveURL?.path, archive.path)
        XCTAssertEqual(Set(reopened.organization.protectedRoots.map(\.path)), [o.path, a.path])
        reopened.unprotectPreviousOrigin(a)
        XCTAssertTrue(reopened.organization.protectedRoots.map(\.path).contains(a.path))
        reopened.unprotectPreviousOrigin(o)
        XCTAssertEqual(fixture.model().organization.protectedRoots.map(\.path), [a.path])
        XCTAssertEqual(fixture.model().connectedTargets.map(\.path), [o.path])
    }

    func testReviewWithoutArchiveThenApproveAndPartiallyRestoreAcrossTwoTargets() async throws {
        let fixture = Fixture()
        defer { fixture.cleanup() }
        let o = try fixture.folder("O"), a = try fixture.folder("A"), b = try fixture.folder("B")
        let archive = try fixture.folder("Archive")
        let exact = Data([1, 2]), shared = Data([3, 4])
        for folder in [o, a, b] { try exact.write(to: folder.appendingPathComponent("same.jpg")) }
        for folder in [a, b] { try shared.write(to: folder.appendingPathComponent("target.jpg")) }

        let model = fixture.model(choosing: [o])
        model.chooseComparisonFolder(0)
        model.appendComparisonFolders([a, b])
        await model.scanOrganization()
        let plan = try XCTUnwrap(model.organizationPlan, model.organizationMessage)
        let reference = try XCTUnwrap(plan.duplicateGroups.first { $0.containsOrigin })
        let target = try XCTUnwrap(plan.duplicateGroups.first { !$0.containsOrigin })
        XCTAssertEqual(model.organizationSelectedGroups, [reference.id])
        XCTAssertEqual(model.organizationActions?.duplicateCount, 2)
        let keeper = try XCTUnwrap(target.files.first { $0.root == 1 })
        model.organization.updateExactKeeper(target.id, keeper: keeper.id)
        model.organization.updateExactGroup(target.id, selected: true)
        await model.applyOrganization(.folder)
        XCTAssertNil(model.organization.receipt)
        XCTAssertTrue(FileManager.default.fileExists(atPath: b.appendingPathComponent("target.jpg").path))
        model.returnToOrganizationStart()

        let reopened = fixture.model(choosing: [archive])
        await reopened.scanOrganization(resume: true)
        XCTAssertEqual(reopened.organizationKeepers[target.id], keeper.id)
        XCTAssertEqual(reopened.organizationSelectedGroups, [reference.id, target.id])
        XCTAssertEqual(reopened.organizationActions?.duplicateCount, 3)
        reopened.chooseArchiveFolder()
        XCTAssertTrue(FileManager.default.fileExists(atPath: b.appendingPathComponent("target.jpg").path))
        await reopened.applyOrganization(.folder)
        let receipt = try XCTUnwrap(reopened.organization.receipt, reopened.organizationMessage)
        XCTAssertEqual(receipt.moved, 3)
        XCTAssertEqual(receipt.entries.map { $0.source.root }.sorted(), [1, 2, 2])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: o.path), ["same.jpg"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: a.path), ["target.jpg"])
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: b.path).isEmpty)

        let disconnected = fixture.base.appendingPathComponent("B-disconnected")
        try FileManager.default.moveItem(at: b, to: disconnected)
        await reopened.restoreOrganizationCopies()
        let partial = try XCTUnwrap(reopened.organization.receipt, reopened.organizationMessage)
        XCTAssertEqual(partial.entries.filter { $0.state == .waiting }.count, 2)
        XCTAssertEqual(partial.entries.filter { $0.state == .restored }.map { $0.source.root }, [1])
        let aID = try XCTUnwrap(partial.entries.first { $0.source.root == 1 }?.restoredResult?.inode)
        try FileManager.default.moveItem(at: disconnected, to: b)
        await reopened.restoreOrganizationCopies()
        let complete = try XCTUnwrap(reopened.organization.receipt, reopened.organizationMessage)
        XCTAssertEqual(complete.entries.filter { $0.state == .restored }.count, 3)
        XCTAssertEqual(complete.entries.first { $0.source.root == 1 }?.restoredResult?.inode, aID)
        for folder in [o, a, b] {
            XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("same.jpg")), exact)
        }
        for folder in [a, b] {
            XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("target.jpg")), shared)
        }
    }
}
