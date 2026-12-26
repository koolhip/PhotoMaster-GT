import Foundation
import XCTest
@testable import PhotoMasterApp

final class PhotoComparisonReportTests: XCTestCase {
    private let digest = String(repeating: "a", count: 64)
    private func item(_ copy: Int, path: String = "photo.png", relation: String = "exact") throws -> Data {
        try JSONSerialization.data(withJSONObject: ["event":"item", "copy_index":copy,
            "origin_path":path,"origin_sha256":digest,"relation":relation,
            "matches":relation == "exact" ? [["path":"renamed.png","sha256":digest,"reason":"full_bytes_equal"]] : [],
            "locations_total":relation == "exact" ? 1 : 0,"reason":"full_bytes_equal"])
    }
    private func summary(exact: Int = 1) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["event":"complete","schema_version":1,
            "algorithm_version":"photo-relations-v1","preprocessing_version":"test-v1",
            "source_files":1,"source_bytes":"100","cache_hits":0,"decoded_images":0,
            "copies":Array(repeating:["exact":exact,"transformed":0,"review":0,"absent":0],count:2)])
    }
    func testProvisionalItemsRequireCompleteAndBothMatchingInventories() throws {
        let records = PhotoComparisonAccumulator()
        try records.append(item(0))
        XCTAssertThrowsError(try records.finish())
        XCTAssertThrowsError(try records.append(summary()))
        try records.append(item(1))
        try records.append(summary())
        XCTAssertEqual(try records.finish().copies[0].exact, 1)
        XCTAssertThrowsError(try records.append(item(0)))
    }
    func testRejectsDuplicatePathsTraversalIncorrectCountsAndUnknownRelations() throws {
        for path in ["../photo", "/absolute", "a//b", "a/./b"] {
            XCTAssertThrowsError(try PhotoComparisonAccumulator().append(item(0,path:path)))
        }
        let duplicate = PhotoComparisonAccumulator(); try duplicate.append(item(0))
        XCTAssertThrowsError(try duplicate.append(item(0)))
        XCTAssertThrowsError(try PhotoComparisonAccumulator().append(item(0,relation:"identity_probability")))
        let records = PhotoComparisonAccumulator(); try records.append(item(0));try records.append(item(1))
        XCTAssertThrowsError(try records.append(summary(exact:0)))
    }
    func testCancelledRunnerDoesNotPublishACompletedStream() throws {
        let records = PhotoComparisonAccumulator();try records.append(item(0));try records.append(item(1));try records.append(summary())
        let engine = EngineRunner(executableURL: URL(fileURLWithPath:"/usr/bin/true"));engine.cancel()
        XCTAssertThrowsError(try engine.finishRecords { try records.finish() })
    }
}
