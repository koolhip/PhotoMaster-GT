import XCTest
import CryptoKit
@testable import PhotoKitBridge

final class ResourceDigestTests: XCTestCase {
    func testChunkBoundariesDoNotChangeDigest() {
        let value = Data((0..<8192).map { UInt8($0 % 251) })
        let chunks = ResourceDigestAccumulator()
        for offset in stride(from: 0, to: value.count, by: 127) { _ = chunks.append(value.subdata(in: offset..<min(value.count, offset + 127))) }
        let whole = ResourceDigestAccumulator(); _ = whole.append(value)
        XCTAssertEqual(chunks.finish(), whole.finish())
        XCTAssertEqual(chunks.finish().bytes, 8192)
        XCTAssertEqual(chunks.finish().sha256, SHA256.hash(data: value).map { String(format: "%02x", $0) }.joined())
    }
    func testRepeatedChunksStreamWithoutRetainingPayload() {
        let value = Data(repeating: 17, count: 1024 * 1024)
        let stream = ResourceDigestAccumulator()
        var expected = SHA256()
        for _ in 0..<64 { _ = stream.append(value); expected.update(data: value) }
        XCTAssertEqual(stream.finish().bytes, 64 * 1024 * 1024)
        XCTAssertEqual(stream.finish().sha256, expected.finalize().map { String(format: "%02x", $0) }.joined())
    }
}

extension ResourceDigestTests {
    func testContentInspectionFailureRemainsStickyWithoutChangingDigest() {
        let value=Data("verified-resource".utf8)
        let stream=ResourceDigestAccumulator()
        _=stream.append(value,inspect:{ _ in false })
        _=stream.append(value,inspect:{ _ in true })
        XCTAssertFalse(stream.inspectedSuccessfully)
        XCTAssertEqual(stream.finish().bytes,UInt64(value.count*2))
        var hash=SHA256(); hash.update(data:value); hash.update(data:value)
        XCTAssertEqual(stream.finish().sha256,hash.finalize().map { String(format:"%02x",$0) }.joined())
    }
}
