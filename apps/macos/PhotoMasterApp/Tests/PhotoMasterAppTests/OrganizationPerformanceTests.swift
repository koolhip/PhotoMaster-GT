import XCTest
@testable import PhotoMasterApp

final class OrganizationPerformanceTests: XCTestCase {
    func testActualReadAccountingIncludesBothComparisonSidesAndFinalValidation() throws {
        let base=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:base) }
        try FileManager.default.createDirectory(at:base,withIntermediateDirectories:true)
        for name in ["a.bin","b.bin"] { try Data([1,2,3,4]).write(to:base.appendingPathComponent(name)) }
        let recorder=OrganizationPerformanceRecorder(enabled:true)
        let plan=try OrganizationPerformance.$recorder.withValue(recorder) { try PhotoFolderOrganizer.scan(roots:[base]) }
        XCTAssertEqual(plan.duplicateCount,1)
        // 8 initial + 8 comparison (4 from each side) + 8 final verification.
        XCTAssertEqual(recorder.snapshot().values.reduce(Int64(0)) { $0+$1.bytes },24)
        XCTAssertEqual(recorder.snapshot()["read.compare"]?.bytes,8)
    }
    func testDisabledMetricsDoNotRetainEventsAndEnabledMetricsRecordFailure() throws {
        let disabled=OrganizationPerformanceRecorder(enabled:false)
        disabled.record("ignored",seconds:1,bytes:12)
        XCTAssertTrue(disabled.snapshot().isEmpty)
        let recorder=OrganizationPerformanceRecorder(enabled:true)
        XCTAssertThrowsError(try OrganizationPerformance.$recorder.withValue(recorder) {
            try OrganizationPerformance.measure("failure") { throw CancellationError() }
        })
        XCTAssertEqual(recorder.snapshot()["failure"]?.errors,1)
        XCTAssertEqual(recorder.snapshot()["failure"]?.count,1)
    }
}
