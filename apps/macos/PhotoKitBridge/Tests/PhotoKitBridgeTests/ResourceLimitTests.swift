import XCTest
@testable import PhotoKitBridge

final class ResourceLimitTests:XCTestCase {
    func testStreamingWriteRejectsChunkLargerThanAvailableSpace() throws {
        try ResourceExporter.requireAvailableSpace(required:1024,available:1024)
        XCTAssertThrowsError(try ResourceExporter.requireAvailableSpace(required:1025,available:1024)) {
            XCTAssertEqual($0 as? ExportError,.insufficientSpace(required:1025,available:1024))
        }
    }
    func testPreviewResourceByteLimitRejectsOversizedResource() throws {
        XCTAssertThrowsError(try ResourceExporter.requirePreviewByteLimit(current:128*1024*1024-1,chunk:2,maximum:128*1024*1024)) {
            XCTAssertEqual($0 as? ExportError,.resourceTooLarge)
        }
        XCTAssertEqual(try ResourceExporter.requirePreviewByteLimit(current:4,chunk:6,maximum:10),10)
    }
    func testResourceRequestCancellationHandlesBothRegistrationOrders() {
        var after=ResourceRequestCancellationState()
        XCTAssertFalse(after.install(41)); XCTAssertEqual(after.cancel(),41); XCTAssertNil(after.cancel())
        var before=ResourceRequestCancellationState()
        XCTAssertNil(before.cancel()); XCTAssertTrue(before.install(42)); XCTAssertNil(before.requestID)
    }
}
