import XCTest
@testable import PhotoMasterApp

@MainActor final class OrganizationNavigationTests:XCTestCase {
    func testFolderSwapPersistsBothSlotsAndRespectsReadOnlyAndBusyStates() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let first = base.appendingPathComponent("A"), second = base.appendingPathComponent("B")
        let suite = "swap-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: base)
        }
        for url in [first, second] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        var choices = [first, second]
        let model = PhotoMasterModel(directoryBookmarks: .init(defaults: defaults),
            supportDirectoryProvider: { base.appendingPathComponent("support") },
            directoryChooser: { choices.removeFirst() })
        model.chooseComparisonFolder(0)
        XCTAssertFalse(model.canSwapFolders)
        model.chooseComparisonFolder(1)
        model.working = true
        model.swapComparisonFolders()
        XCTAssertEqual(model.comparisonFolders, [first, second])
        model.working = false
        model.changeOrganizationSourceType(true)
        model.swapComparisonFolders()
        XCTAssertEqual(model.libraryComparisonFolder, second)
        model.changeOrganizationSourceType(false)
        XCTAssertTrue(model.canSwapFolders)
        model.swapComparisonFolders()
        XCTAssertEqual(model.comparisonFolders, [second, first])
        let reopened = PhotoMasterModel(directoryBookmarks: .init(defaults: defaults),
            supportDirectoryProvider: { base.appendingPathComponent("support") })
        XCTAssertEqual(reopened.comparisonFolders.compactMap { $0?.lastPathComponent }, ["B", "A"])
        XCTAssertEqual(reopened.libraryComparisonFolder?.lastPathComponent, "A")
        await reopened.scanOrganization()
        XCTAssertFalse(reopened.canSwapFolders)
    }

    func testReturnToStartPreservesReceiptCountsAndAllowsRescan() async throws {
        let base=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:base) }
        let o=base.appendingPathComponent("O"),t=base.appendingPathComponent("T")
        for root in [o,t] { try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true); try Data([1]).write(to:root.appendingPathComponent("same.png")) }
        try Data([2]).write(to:t.appendingPathComponent("unique.png"))
        let defaults=try XCTUnwrap(UserDefaults(suiteName:"navigation-\(UUID())"))
        let archive = base.appendingPathComponent("archive", isDirectory: true)
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
        var choices=[o,t,archive]
        let model=PhotoMasterModel(directoryBookmarks:.init(defaults:defaults),supportDirectoryProvider:{base.appendingPathComponent("support")},directoryChooser:{choices.removeFirst()})
        model.chooseComparisonFolder(0); model.chooseComparisonFolder(1)
        model.chooseArchiveFolder()
        XCTAssertNil(model.organization.scannedFileCounts)
        await model.scanOrganization()
        XCTAssertTrue(model.showOrganizationResults)
        XCTAssertEqual(model.organization.scannedFileCounts,[1,2])
        await model.applyOrganization(.folder)
        XCTAssertEqual(model.organization.scannedFileCounts,[1,2],"A cleared plan is not an empty folder")
        XCTAssertEqual(model.organization.receipt?.scannedFileCounts,[1,2])
        let receiptID=model.organization.receipt?.id
        model.returnToOrganizationStart()
        XCTAssertFalse(model.showOrganizationResults)
        XCTAssertEqual(model.comparisonFolders.compactMap{$0},[o,t])
        XCTAssertEqual(model.organization.receipt?.id,receiptID)
        XCTAssertTrue(model.organization.receipt?.restorable == true)
        await model.restoreOrganizationCopies()
        XCTAssertEqual(try Data(contentsOf:t.appendingPathComponent("same.png")),Data([1]))
        await model.scanOrganization()
        XCTAssertTrue(model.showOrganizationResults)
        XCTAssertEqual(model.organization.scannedFileCounts,[1,2])
        model.working=true; model.returnToOrganizationStart()
        XCTAssertTrue(model.showOrganizationResults,"Do not navigate away during mutation")
    }
    func testScannedEmptyFoldersAreDifferentFromUnknownInput() async throws {
        let base=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:base) }
        let o=base.appendingPathComponent("O"),t=base.appendingPathComponent("T")
        for root in [o,t] { try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true) }
        let controller=OrganizationSessionController(engineFactory:{throw OrganizationError.message("unused")},support:{base.appendingPathComponent("support")},helper:nil)
        XCTAssertNil(controller.scannedFileCounts)
        await controller.scan(roots:[o,t])
        XCTAssertEqual(controller.scannedFileCounts,[0,0])
        controller.returnToStart()
        XCTAssertNil(controller.plan)
        XCTAssertFalse(controller.showingResults)
    }
}
