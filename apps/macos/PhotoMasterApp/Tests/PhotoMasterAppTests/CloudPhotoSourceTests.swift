import XCTest
import PhotoKitBridge
import PhotoMasterLocalization
@testable import PhotoMasterApp

@MainActor private final class TestCloudLibrary: PhotoLibraryAccessAdapter {
    func authorization() -> LibraryAccess { .full }
    func requestAuthorization() async -> LibraryAccess { .full }
    func assetLocalIdentifiers() throws -> [String] { ["image"] }
}

@MainActor final class CloudPhotoSourceTests: XCTestCase {
    private func fixture() throws -> (URL, DirectoryBookmarkStore) {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let suite = "cloud-sources-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: base)
        }
        for folder in ["Takeout/Google Photos/2026", "Local", "Photos.photoslibrary"] {
            try FileManager.default.createDirectory(at: base.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        return (base, DirectoryBookmarkStore(defaults: defaults))
    }

    func testTakeoutSelectionsAreIndependentAndReferenceOnlyIsReadOnly() async throws {
        let (base, store) = try fixture()
        let local = base.appendingPathComponent("Local", isDirectory: true)
        let export = base.appendingPathComponent("Takeout/Google Photos", isDirectory: true)
        for path in ["A.jpg", "B.jpg", "A.jpg.json", "B.jpg.JSON"] {
            let contents = path.hasSuffix(".jpg") ? "image" : "{}"
            try Data(contents.utf8).write(to: export.appendingPathComponent("2026/" + path))
        }
        var choices: [URL?] = [local, nil, base.appendingPathComponent("Photos.photoslibrary"), export]
        let model = PhotoMasterModel(directoryBookmarks: store,
            supportDirectoryProvider: { base.appendingPathComponent("support") }, directoryChooser: { choices.removeFirst() })
        model.chooseComparisonFolder(0)
        model.changePhotoSource(.googlePhotos)
        XCTAssertFalse(model.canScanFolders)
        model.chooseComparisonFolder(0)
        XCTAssertNil(model.folderOrigin)
        model.chooseComparisonFolder(0)
        XCTAssertNil(model.folderOrigin)
        XCTAssertEqual(model.organizationMessage, AppL10n.message("cloud.invalidFolder"))
        model.chooseComparisonFolder(0)
        XCTAssertEqual(model.folderOrigin, export)
        XCTAssertFalse(model.canSwapFolders)
        await model.scanOrganization()
        let plan = try XCTUnwrap(model.organizationPlan)
        XCTAssertEqual(plan.duplicateCount, 2)
        XCTAssertTrue(model.organizationSelectedGroups.isEmpty)
        let json = try XCTUnwrap(plan.duplicateGroups.first { $0.keeper.path.lowercased().hasSuffix(".json") })
        XCTAssertFalse(model.organizationSelectedGroups.contains(json.id))
        await model.applyOrganization(.folder)
        XCTAssertEqual(model.organization.receipt?.moved ?? 0, 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: export.path), ["2026"])
        for path in ["A.jpg.json", "B.jpg.JSON"] {
            XCTAssertEqual(try Data(contentsOf: export.appendingPathComponent("2026/" + path)), Data("{}".utf8))
        }
        await model.restoreOrganizationCopies()
        for path in ["A.jpg", "B.jpg"] {
            XCTAssertEqual(try Data(contentsOf: export.appendingPathComponent("2026/" + path)), Data("image".utf8))
        }
        model.returnToOrganizationStart()
        model.changePhotoSource(.folders)
        XCTAssertEqual(model.folderOrigin, local)
        XCTAssertNil(model.organization.receipt)
        let reopened = PhotoMasterModel(directoryBookmarks: store,
            supportDirectoryProvider: { base.appendingPathComponent("support") })
        XCTAssertEqual(reopened.folderOrigin, local)
        reopened.changePhotoSource(.googlePhotos)
        XCTAssertEqual(reopened.folderOrigin, export)
    }

    func testGoogleFolderComparisonPreservesTargetAndIsolatesSavedHistory() async throws {
        let (base, store) = try fixture()
        let local = base.appendingPathComponent("Local", isDirectory: true)
        let export = base.appendingPathComponent("Takeout/Google Photos", isDirectory: true)
        let camera = base.appendingPathComponent("Camera", isDirectory: true)
        try FileManager.default.createDirectory(at: camera, withIntermediateDirectories: true)
        for root in [local, camera, export] {
            try Data([1]).write(to: root.appendingPathComponent("same.jpg"))
            try Data("{}".utf8).write(to: root.appendingPathComponent("info.json"))
        }
        var choices = [local, camera, export]
        let model = PhotoMasterModel(directoryBookmarks: store,
            supportDirectoryProvider: { base.appendingPathComponent("support") }, directoryChooser: { choices.removeFirst() })
        model.chooseComparisonFolder(0)
        model.chooseComparisonFolder(1)
        await model.scanOrganization()
        XCTAssertEqual(model.organizationSelectedGroups.count, 2)
        model.returnToOrganizationStart()
        model.changePhotoSource(.googlePhotos)
        XCTAssertNil(model.organization.savedSession)
        XCTAssertFalse(model.canScanFolders)
        model.chooseComparisonFolder(0)
        XCTAssertEqual(model.comparisonFolders[1], camera)
        await model.scanOrganization()
        XCTAssertEqual(model.organizationPlan?.roots.map(\.lastPathComponent), ["Google Photos", "Camera"])
        XCTAssertEqual(model.organizationSelectedGroups.count, 1)
        model.returnToOrganizationStart()
        await model.scanOrganization(resume: true)
        XCTAssertEqual(model.organizationSelectedGroups.count, 1)
        model.returnToOrganizationStart()
        model.changePhotoSource(.folders)
        XCTAssertEqual(model.folderOrigin, local)
        XCTAssertEqual(model.comparisonFolders[1], camera)
        XCTAssertNil(model.organizationPlan)
    }

    func testICloudUsesReadOnlyLibraryAndForwardsExplicitDownloadChoice() async throws {
        let (base, store) = try fixture()
        let export = base.appendingPathComponent("Takeout/Google Photos", isDirectory: true)
        try Data([1]).write(to: export.appendingPathComponent("local.jpg"))
        let folder = try PhotoFolderOrganizer.scan(roots: [export])
        let library = try LibraryScanClassifier.report([], access: .full, includeVisual: false)
        let report = try LibraryFolderComparator.compare(library: library, folder: folder)
        var flags: [Bool] = []
        let model = PhotoMasterModel(directoryBookmarks: store,
            supportDirectoryProvider: { base.appendingPathComponent("support") }, directoryChooser: { export },
            photoLibrary: TestCloudLibrary(), libraryMonitorFactory: { _ in nil },
            libraryFolderScan: { url, network, _ in
                XCTAssertEqual(url, export)
                flags.append(network)
                return report
            })
        model.changePhotoSource(.googlePhotos)
        model.chooseComparisonFolder(0)
        model.changePhotoSource(.iCloud)
        XCTAssertTrue(model.libraryScanMode)
        XCTAssertNil(model.folderOrigin)
        XCTAssertFalse(model.allowICloudDownload)
        model.compareLibraryWithGooglePhotos()
        await model.preparePhotoLibrary()
        model.changePhotoSource(.library)
        model.changePhotoSource(.iCloud)
        XCTAssertTrue(model.libraryReadyForScan)
        await model.scanPhotoLibrary()
        XCTAssertNotNil(model.libraryFolderReport)
        XCTAssertNil(model.organizationPlan)
        model.returnToOrganizationStart()
        model.allowICloudDownload = true
        await model.scanPhotoLibrary()
        XCTAssertEqual(flags, [false, true])
        model.returnToOrganizationStart()
        model.working = true
        model.changePhotoSource(.googlePhotos)
        XCTAssertEqual(model.photoSource, .iCloud)
        model.working = false
        model.changePhotoSource(.googlePhotos)
        XCTAssertFalse(model.canScanFolders, "The export cannot be compared to itself")
        model.clearOrganizationTarget()
        XCTAssertTrue(model.canScanFolders)
    }
}
