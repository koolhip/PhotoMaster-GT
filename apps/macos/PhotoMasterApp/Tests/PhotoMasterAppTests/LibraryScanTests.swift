import XCTest
import Photos
@testable import PhotoMasterApp

final class LibraryScanTests: XCTestCase {
    private let photo = LibraryResourceSignature(role: 1, digest: "original", bytes: 100)
    private func item(_ id: String, resources: [LibraryResourceSignature]?, date: TimeInterval = 10,
                      visual: LibraryVisualSignature? = nil, issue: String? = nil, media: Int = 1) -> LibraryScanItem {
        .init(id: id, filename: id + ".jpg", date: Date(timeIntervalSince1970: date), mediaType: media, resources: resources, visual: visual, issue: issue)
    }
    func testExactOnlyClassificationDoesNotProduceVisualCandidates() throws {
        let visual=LibraryVisualSignature(hash:0x12345678,red:100,green:100,blue:100,aspect:1)
        let one=LibraryScanItem(id:"one",filename:"one.jpg",date:nil,mediaType:1,resources:[.init(role:1,digest:"a",bytes:5)],visual:visual,issue:nil)
        let two=LibraryScanItem(id:"two",filename:"two.jpg",date:nil,mediaType:1,resources:[.init(role:1,digest:"b",bytes:5)],visual:visual,issue:nil)
        let report=try LibraryScanClassifier.report([one,two],access:.full,includeVisual:false)
        XCTAssertTrue(report.candidates.isEmpty)
        XCTAssertTrue(report.unresolved.isEmpty)
    }

    func testAllResourcesAndOldestCaptureDateDetermineExactGroup() throws {
        let video = LibraryResourceSignature(role: 9, digest: "motion", bytes: 900)
        let report = try LibraryScanClassifier.report([item("new", resources: [photo, video], date: 20),
            item("old", resources: [video, photo], date: 1)], access: .full)
        XCTAssertEqual(report.duplicateCount, 1)
        XCTAssertEqual(report.groups.first?.files.first?.id, "old")
    }
    func testDifferentLivePhotoVideoOrAdjustmentIsNotExact() throws {
        let motion = LibraryResourceSignature(role: 9, digest: "a", bytes: 900)
        let otherMotion = LibraryResourceSignature(role: 9, digest: "b", bytes: 900)
        let edit = LibraryResourceSignature(role: 7, digest: "edit", bytes: 5)
        let report = try LibraryScanClassifier.report([item("a", resources: [photo, motion]), item("b", resources: [photo, otherMotion]),
            item("c", resources: [photo, motion, edit])], access: .full)
        XCTAssertTrue(report.groups.isEmpty)
    }
    func testMissingAndPartialResourcesNeverBecomeExact() throws {
        let report = try LibraryScanClassifier.report([item("cloud1", resources: nil, issue: "iCloud"),
            item("cloud2", resources: nil, issue: "iCloud"), item("empty", resources: [], issue: "empty")], access: .limited)
        XCTAssertTrue(report.groups.isEmpty)
        XCTAssertEqual(report.unresolved.count, 3)
        XCTAssertEqual(report.access, .limited)
    }
    func testSizeOrNativeRoleDifferenceIsNotExact() throws {
        let report = try LibraryScanClassifier.report([item("a", resources: [photo]),
            item("b", resources: [.init(role: 1, digest: "original", bytes: 101)]),
            item("c", resources: [.init(role: 5, digest: "original", bytes: 100)])], access: .full)
        XCTAssertTrue(report.groups.isEmpty)
    }
    func testSimilarThumbnailIsCandidateAndNotExact() throws {
        let visual = LibraryVisualSignature(hash: 0xabcabcabcabcabcd, red: 100, green: 120, blue: 130, aspect: 1.5)
        let changed = LibraryResourceSignature(role: 1, digest: "changed", bytes: 80)
        let report = try LibraryScanClassifier.report([item("a", resources: [photo], visual: visual),
            item("b", resources: [changed], visual: visual)], access: .full)
        XCTAssertEqual(report.candidates.count, 1)
        XCTAssertTrue(report.groups.isEmpty)
    }
    func testExactGroupIsNotAlsoAVisualCandidate() throws {
        let visual = LibraryVisualSignature(hash: 123, red: 100, green: 100, blue: 100, aspect: 1)
        let report = try LibraryScanClassifier.report([item("a", resources: [photo], visual: visual), item("b", resources: [photo], visual: visual)], access: .full)
        XCTAssertEqual(report.duplicateCount, 1)
        XCTAssertTrue(report.candidates.isEmpty)
    }
    func testColorAspectAndMediaDifferencesRejectCandidates() throws {
        let visual = LibraryVisualSignature(hash: 123, red: 100, green: 100, blue: 100, aspect: 1)
        XCTAssertFalse(visual.resembles(.init(hash: 123, red: 200, green: 100, blue: 100, aspect: 1)))
        XCTAssertFalse(visual.resembles(.init(hash: 123, red: 100, green: 100, blue: 100, aspect: 2)))
        let report = try LibraryScanClassifier.report([item("a", resources: nil, visual: visual), item("video", resources: nil, visual: visual, media: 2)], access: .full)
        XCTAssertTrue(report.candidates.isEmpty)
    }
    func testCrowdedVisualBucketsReportLimitedCoverage() throws {
        let visual = LibraryVisualSignature(hash: 123, red: 100, green: 100, blue: 100, aspect: 1)
        let items = (0..<160).map { item(String($0), resources: nil, visual: visual) }
        let report = try LibraryScanClassifier.report(items, access: .full)
        XCTAssertTrue(report.visualSearchLimited)
        XCTAssertLessThanOrEqual(report.candidates.count, 10_000)
    }
    func testEmptyLibraryFinishesWithNoDuplicates() throws {
        let report = try LibraryScanClassifier.report([], access: .full)
        XCTAssertEqual(report.inspected, 0)
        XCTAssertTrue(report.groups.isEmpty)
    }
    @MainActor func testCancelledClassificationDoesNotPublishReport() async throws {
        let record = item("a", resources: [photo])
        let task = Task { try Task.checkCancellation(); return try LibraryScanClassifier.report([record], access: .full) }
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancelled scan must not publish results") }
        catch is CancellationError { }
    }
}
