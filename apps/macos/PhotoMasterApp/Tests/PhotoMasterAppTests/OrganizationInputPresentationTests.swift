import XCTest
import PhotoMasterLocalization
@testable import PhotoMasterApp

final class OrganizationInputPresentationTests: XCTestCase {
    func testSelectedTargetsDefineActualOperationAndButton() {
        let libraryOnly=OrganizationInputPresentation(library:true,origin:nil,target:nil,prepared:true,language:.init(preferredLanguages:["ko"]))
        XCTAssertEqual(libraryOnly.operation,.libraryOnly)
        XCTAssertEqual(libraryOnly.startTitle,"기준 사진 안에서 중복 찾기")
        let cross=OrganizationInputPresentation(library:true,origin:nil,target:"최근 사진",prepared:true,language:.init(preferredLanguages:["ko"]))
        XCTAssertEqual(cross.operation,.libraryFolder)
        XCTAssertEqual(cross.startTitle,"사진 비교하기")
        XCTAssertTrue(cross.summary.contains("최근 사진"))
        let folders=OrganizationInputPresentation(library:false,origin:"all",target:"최근 사진",prepared:false,language:.init(preferredLanguages:["ko"]))
        XCTAssertEqual(folders.operation,.folderPair)
        XCTAssertEqual(folders.startTitle,"사진 비교하기")
        XCTAssertEqual(OrganizationInputPresentation(library:false,origin:"all",target:nil,prepared:false,language:.init(preferredLanguages:["ko"])).startTitle,"기준 사진 안에서 중복 찾기")
        XCTAssertEqual(OrganizationInputPresentation(library:false,origin:nil,target:nil,prepared:false,language:.init(preferredLanguages:["ko"])).summary,"기준 사진 폴더를 선택하세요.")
    }
    func testLibraryConnectionIsSeparateFromStartingScan() {
        let before=OrganizationInputPresentation(library:true,origin:nil,target:"사진",prepared:false,language:.init(preferredLanguages:["ko"]))
        XCTAssertEqual(before.primaryTitle,"먼저 보관함 접근 확인")
        let ready=OrganizationInputPresentation(library:true,origin:nil,target:"사진",prepared:true,language:.init(preferredLanguages:["ko"]))
        XCTAssertEqual(ready.primaryTitle,ready.startTitle)
    }
}

@MainActor final class OrganizationInputSelectionTests: XCTestCase {
    func testChangingOriginTypePreservesTheVisibleTarget() throws {
        let base=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let target=base.appendingPathComponent("T",isDirectory:true)
        try FileManager.default.createDirectory(at:target,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:base) }
        let suite="pm-input-\(UUID())"
        let defaults=UserDefaults(suiteName:suite)!
        defer { defaults.removePersistentDomain(forName:suite) }
        let model=PhotoMasterModel(directoryBookmarks:.init(defaults:defaults),
            supportDirectoryProvider:{base.appendingPathComponent("support")},directoryChooser:{target})
        model.chooseComparisonFolder(1)
        model.changeOrganizationSourceType(true)
        XCTAssertTrue(model.libraryScanMode)
        XCTAssertEqual(model.libraryComparisonFolder,target)
        XCTAssertNil(model.libraryPreparation)
        XCTAssertFalse(model.working)
        model.changeOrganizationSourceType(false)
        XCTAssertFalse(model.libraryScanMode)
        XCTAssertEqual(model.comparisonFolders[1],target)
        model.changeOrganizationSourceType(true)
        model.chooseLibraryComparisonFolder()
        let reopened=PhotoMasterModel(directoryBookmarks:.init(defaults:defaults),
            supportDirectoryProvider:{base.appendingPathComponent("support")})
        XCTAssertEqual(reopened.comparisonFolders[1],target)
        XCTAssertEqual(reopened.libraryComparisonFolder,target)
        XCTAssertFalse(reopened.working)
        model.changeOrganizationSourceType(false)
        model.clearOrganizationTarget()
        model.changeOrganizationSourceType(true)
        XCTAssertNil(model.libraryComparisonFolder)
        XCTAssertNil(defaults.data(forKey:"PhotoMaster.libraryComparison.bookmark"))
        XCTAssertNil(defaults.data(forKey:"PhotoMaster.comparison.1.bookmark"))
    }

    func testDisconnectedTargetIsNotSilentlyDroppedWhenChangingOrigin() {
        let suite="pm-input-\(UUID())"
        let defaults=UserDefaults(suiteName:suite)!
        defer { defaults.removePersistentDomain(forName:suite) }
        let invalid=Data([0,1,2])
        defaults.set(invalid,forKey:"PhotoMaster.comparison.1.bookmark")
        let model=PhotoMasterModel(directoryBookmarks:.init(defaults:defaults))
        model.changeOrganizationSourceType(true)
        XCTAssertFalse(model.libraryScanMode)
        XCTAssertTrue(model.comparisonReconnectNeeded[1])
        XCTAssertEqual(defaults.data(forKey:"PhotoMaster.comparison.1.bookmark"),invalid)
        XCTAssertEqual(model.organizationMessage, AppL10n.message("p04e6c23faa9f"))
    }

    func testLibraryPackageCannotBecomeTargetOrChangeOriginKind() {
        let model=PhotoMasterModel(directoryChooser:{URL(fileURLWithPath:"/tmp/selected.photoslibrary")})
        let before=model.comparisonFolders[1]
        model.chooseComparisonFolder(1)
        XCTAssertFalse(model.libraryScanMode)
        XCTAssertEqual(model.comparisonFolders[1],before)
        XCTAssertEqual(model.organizationMessage, AppL10n.message("p5d3bc3732851"))
        XCTAssertFalse(model.working)
    }
}
