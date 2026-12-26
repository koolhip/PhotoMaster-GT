import Foundation
import XCTest
import PhotoMasterLocalization
@testable import PhotoMasterApp

final class OrganizationScanProgressTests: XCTestCase {
    func testEstimateUsesRecentThirtySecondsAfterThroughputChanges() throws {
        var progress = OrganizationScanProgress(update: .init(phase: "hashing", title: "검사", current: 0, total: 100), started: 0, phaseStarted: 0)
        progress.receive(.init(phase: "hashing", title: "검사", current: 90, total: 100), at: 10)
        progress.receive(.init(phase: "hashing", title: "검사", current: 95, total: 100), at: 20)
        progress.receive(.init(phase: "hashing", title: "검사", current: 96, total: 100), at: 40)
        XCTAssertEqual(try XCTUnwrap(progress.remaining(at: 40)), 20, accuracy: 0.01)
        let expected = AppL10n.message("p01d426c423e8", arguments: [101, 61].map(OrganizationScanProgress.duration))
        XCTAssertEqual(progress.timing(at: 101), expected)
    }
    func testEstimateUsesBytesIncludingCurrentLargeFile() {
        let update = OrganizationScanUpdate(phase: "hashing", title: "동일 파일 검사", current: 0, total: 2, bytesRead: 20, totalBytes: 100)
        let progress = OrganizationScanProgress(update: update, started: 0, phaseStarted: 0)
        XCTAssertNil(progress.remaining(at: 4))
        XCTAssertEqual(progress.remaining(at: 10), 40)
        let expected = AppL10n.message("p8cbef856b4ec", arguments: [10, 40].map(OrganizationScanProgress.duration))
        XCTAssertEqual(progress.timing(at: 10), expected)
    }
    func testUnknownTotalAndNoMeasuredWorkDoNotInventETA() {
        let listing = OrganizationScanProgress(update: .init(phase: "listing", title: "파일 목록", current: 100, total: 0), started: 0, phaseStarted: 0)
        XCTAssertNil(listing.remaining(at: 600))
        let unread = OrganizationScanProgress(update: .init(phase: "hashing", title: "검사", current: 0, total: 100), started: 0, phaseStarted: 0)
        XCTAssertNil(unread.remaining(at: 600))
    }
    func testPhaseChangesResetEstimateButKeepWholeRunElapsedTime() {
        var progress = OrganizationScanProgress(update: .init(phase: "hashing", title: "검사", current: 20, total: 100), started: 0, phaseStarted: 0)
        XCTAssertEqual(progress.remaining(at: 10), 40)
        progress.receive(.init(phase: "visual", title: "사진 분석", current: 1, total: 100), at: 20)
        XCTAssertEqual(progress.started, 0)
        XCTAssertEqual(progress.phaseStarted, 20)
        XCTAssertNil(progress.remaining(at: 21))
        progress.receive(.init(phase: "visual", title: "사진 분석", current: 100, total: 100), at: 30)
        XCTAssertNil(progress.remaining(at: 30))
        let expected = AppL10n.message("pd35555deacbb", arguments: [30].map(OrganizationScanProgress.duration))
        XCTAssertEqual(progress.timing(at: 30), expected)
    }
    func testSnapshotReportsChunksBeforeFileIsComplete() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pm-progress-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data(repeating: 7, count: 3 * 1024 * 1024).write(to: folder.appendingPathComponent("large.mov"))
        let root = try OrganizationRoot(folder)
        var amounts: [Int64] = []
        let file = try root.snapshot("large.mov", root: 0) { amounts.append($0) }
        XCTAssertEqual(amounts, [1048576, 2097152, 3145728])
        XCTAssertEqual(file.size, amounts.last)
    }
    func testScanReportsHashCompareAndRevalidationWithCorrectTotals() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pm-progress-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data([1, 2, 3]).write(to: folder.appendingPathComponent("one.jpg"))
        try Data([1, 2, 3]).write(to: folder.appendingPathComponent("copy.jpg"))
        let recorder = ProgressRecorder()
        let plan = try PhotoFolderOrganizer.scan(roots: [folder]) { recorder.append($0) }
        XCTAssertEqual(plan.duplicateCount, 1)
        let events = recorder.events
        XCTAssertTrue(events.contains { $0.phase == "listing" })
        let hashing = try XCTUnwrap(events.last { $0.phase == "hashing" })
        XCTAssertEqual(hashing.current, 2); XCTAssertEqual(hashing.total, 2)
        XCTAssertEqual(hashing.bytesRead, 6); XCTAssertEqual(hashing.totalBytes, 6)
        let exact = try XCTUnwrap(events.last { $0.phase == "exact" })
        XCTAssertEqual(exact.current, 1); XCTAssertEqual(exact.bytesRead, 3)
        let verification = try XCTUnwrap(events.last { $0.phase == "validation" })
        XCTAssertEqual(verification.current, 2); XCTAssertEqual(verification.bytesRead, 6)
    }
    func testReporterThrottlesRepeatedEventsButDeliversTransitionsAndCompletion() {
        let recorder = ProgressRecorder()
        let reporter = OrganizationProgressReporter { recorder.append($0) }
        for _ in 0..<100 {
            reporter.report(.init(phase: "one", title: "검사", current: 0, total: 100))
        }
        reporter.report(.init(phase: "two", title: "재확인", current: 0, total: 100))
        reporter.report(.init(phase: "two", title: "재확인", current: 100, total: 100), force: true)
        XCTAssertEqual(recorder.events.count, 3)
    }
}

private final class ProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [OrganizationScanUpdate] = []
    var events: [OrganizationScanUpdate] { lock.lock(); defer { lock.unlock() }; return stored }
    func append(_ update: OrganizationScanUpdate) { lock.lock(); defer { lock.unlock() }; stored.append(update) }
}
