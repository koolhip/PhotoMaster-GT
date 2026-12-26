import XCTest
import PhotoMasterLocalization
import PhotoKitBridge
import Photos
@testable import PhotoMasterApp

final class LibraryTargetUXTests: XCTestCase {


    func testResourceErrorsDistinguishNetworkPermissionAndOffline() {
        XCTAssertEqual(LibraryResourceReadIssue.message(NSError(domain: PHPhotosErrorDomain, code: 3164)), AppL10n.message("pcdbd69662acb"))
        XCTAssertEqual(LibraryResourceReadIssue.message(NSError(domain: PHPhotosErrorDomain, code: 3311)), AppL10n.message("p020193909ba9"))
        XCTAssertEqual(LibraryResourceReadIssue.message(NSError(domain: PHPhotosErrorDomain, code: 3114)), AppL10n.message("peb3bc195c6d1"))
        let unknown = NSError(domain: "test", code: 3164)
        XCTAssertEqual(LibraryResourceReadIssue.message(unknown),
                       AppL10n.message("pd6b7256be51e", arguments: [unknown.localizedDescription]))
    }
    func testFailedResourceBytesRemainInReadTotal() {
        let counter = LibraryReadCounter()
        counter.record(total: 100)
        counter.record(total: 90)
        XCTAssertEqual(counter.total, 100)
        counter.record(total: counter.total + 20)
        XCTAssertEqual(counter.total, 120)
    }
    func testCompletionSeparatesReadFailuresFromVisualProblems() throws {
        let items: [LibraryScanItem] = [
            .init(id: "ok", filename: "ok", date: nil, mediaType: 1, resources: [.init(role: 1, digest: "a", bytes: 1)], visual: nil, issue: "미리보기 실패"),
            .init(id: "bad", filename: "bad", date: nil, mediaType: 1, resources: nil, visual: nil, issue: "읽기 실패")
        ]
        let report = try LibraryScanClassifier.report(items, access: .limited, includeVisual: false)
        XCTAssertEqual(report.verifiedCount, 1)
        XCTAssertTrue(report.completionSummary.contains(AppL10n.message("p982906106c0b", arguments: [1.formatted()])))
        XCTAssertTrue(report.completionSummary.contains(AppL10n.message("p6d82d6368014")))
    }
    func testUnstableEstimateDoesNotShowMisleadingRange() {
        var p = OrganizationScanProgress(update: .init(phase: "library", title: "원본 검사", current: 0, total: 1000), started: 0, phaseStarted: 0)
        p.receive(.init(phase: "library", title: "원본 검사", current: 100, total: 1000), at: 10)
        p.receive(.init(phase: "library", title: "원본 검사", current: 101, total: 1000), at: 20)
        XCTAssertEqual(p.timing(at: 20),
                       AppL10n.message("p59dc0a59440e", arguments: [OrganizationScanProgress.duration(20)]))
        XCTAssertFalse(p.timing(at: 20).contains("–"))
    }
}

final class LibraryRunStateTests: XCTestCase {
    func testPreparationRequiresAccessAndDoesNotTreatZeroAsSuccess() {
        for access in [LibraryAccess.none, .denied, .restricted] {
            XCTAssertFalse(LibraryAccessPreparation(access: access, count: 10).canScan)
        }
        XCTAssertFalse(LibraryAccessPreparation(access: .full, count: 0).canScan)
        XCTAssertTrue(LibraryAccessPreparation(access: .limited, count: 1).canScan)
        XCTAssertTrue(LibraryAccessPreparation(access: .limited, count: 1).summary.contains(AppL10n.message("pebd6b5a5d23c")))
    }
    func testStopWaitsForCompletionAndRejectsLateEvents() {
        var state = LibraryScanState()
        let id = state.begin(access: .full)
        XCTAssertTrue(state.accepts(id))
        state.stop()
        XCTAssertEqual(state.phase, .stopping)
        XCTAssertFalse(state.accepts(id))
        state.finish(id, succeeded: true)
        XCTAssertEqual(state.phase, .stopped)
        let next = state.begin(access: .limited)
        state.finish(id, succeeded: true)
        XCTAssertTrue(state.accepts(next))
        state.finish(next, succeeded: true)
        XCTAssertEqual(state.phase, .completed)
        XCTAssertFalse(state.accepts(next))
    }
    func testInvalidateNeverPublishesSuccess() {
        var state = LibraryScanState()
        let id = state.begin(access: .full)
        state.invalidate()
        state.finish(id, succeeded: true)
        XCTAssertEqual(state.phase, .failed)
        XCTAssertFalse(state.accepts(id))
    }
}

@MainActor final class LibraryPreparationModelTests: XCTestCase {
    func testStopDuringAuthorizationIgnoresLateResponseWithoutReading() async {
        let adapter = PreparationLibrary(); adapter.access = .none; adapter.delayAuthorization = true
        let model = PhotoMasterModel(photoLibrary: adapter, libraryMonitorFactory: { _ in nil })
        model.selectOrganizationLibrary(true)
        let task = Task { await model.preparePhotoLibrary() }
        while adapter.authorizationContinuation == nil { await Task.yield() }
        model.cancel()
        XCTAssertFalse(model.working)
        XCTAssertEqual(model.libraryState.phase, .stopped)
        adapter.authorizationContinuation?.resume(returning: .full)
        await task.value
        XCTAssertNil(model.libraryPreparation)
        XCTAssertEqual(model.libraryState.phase, .stopped)
        XCTAssertEqual(adapter.enumerations, 0)
    }
    func testPreparationOnlyEnumeratesAndNeverExportsOrAnalyzes() async {
        let adapter = PreparationLibrary()
        adapter.access = .none
        let model = PhotoMasterModel(photoLibrary: adapter, libraryMonitorFactory: { _ in nil })
        model.selectOrganizationLibrary(true)
        await model.preparePhotoLibrary()
        XCTAssertEqual(adapter.requests, 1)
        XCTAssertEqual(adapter.enumerations, 1)
        XCTAssertEqual(adapter.payloadRequests, 0)
        XCTAssertEqual(model.libraryPreparation?.count, 2)
        XCTAssertEqual(model.libraryState.phase, .ready)
        XCTAssertFalse(model.working)
        XCTAssertNil(model.libraryScanReport)
    }
    func testDeniedAccessNeverEnumeratesAndUnpreparedScanDoesNotStart() async {
        let adapter = PreparationLibrary(); adapter.access = .denied
        let model = PhotoMasterModel(photoLibrary: adapter, libraryMonitorFactory: { _ in nil })
        await model.preparePhotoLibrary()
        XCTAssertEqual(adapter.enumerations, 0)
        XCTAssertEqual(model.libraryPreparation?.canScan, false)
        await model.scanPhotoLibrary()
        XCTAssertNil(model.libraryState.context)
        XCTAssertNil(model.libraryScanReport)
    }
    func testChangedPermissionBlocksStartAndInvalidationClearsPreparation() async {
        let adapter = PreparationLibrary()
        let model = PhotoMasterModel(photoLibrary: adapter, libraryMonitorFactory: { _ in nil })
        await model.preparePhotoLibrary()
        adapter.access = .limited
        await model.scanPhotoLibrary()
        XCTAssertNil(model.libraryScanReport)
        XCTAssertNil(model.libraryPreparation)
        XCTAssertFalse(model.working)
        await model.preparePhotoLibrary()
        model.invalidateLibraryAccess()
        XCTAssertNil(model.libraryPreparation)
        XCTAssertEqual(model.libraryState.phase, .failed)
    }
    func testDirectPackageSelectionShowsGuidanceWithoutSavingFolderOrReading() {
        let adapter = PreparationLibrary()
        let model = PhotoMasterModel(directoryChooser: { URL(fileURLWithPath: "/tmp/example.photoslibrary") }, photoLibrary: adapter, libraryMonitorFactory: { _ in nil })
        let previous = model.comparisonFolders
        model.chooseComparisonFolder(0)
        XCTAssertTrue(model.libraryScanMode)
        XCTAssertEqual(model.comparisonFolders, previous)
        XCTAssertEqual(adapter.enumerations, 0)
        XCTAssertNil(model.libraryPreparation)
    }
}

@MainActor private final class PreparationLibrary: PhotoLibraryAccessAdapter {
    var access: LibraryAccess = .full
    var requests = 0, enumerations = 0, payloadRequests = 0
    var delayAuthorization = false
    var authorizationContinuation: CheckedContinuation<LibraryAccess, Never>?
    func authorization() -> LibraryAccess { access }
    func requestAuthorization() async -> LibraryAccess {
        requests += 1
        if delayAuthorization { return await withCheckedContinuation { authorizationContinuation = $0 } }
        access = .full; return access
    }
    func assetLocalIdentifiers() throws -> [String] { enumerations += 1; return ["a", "b"] }
}
