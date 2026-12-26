import Foundation
import XCTest
@testable import PhotoMasterApp

private final class StreamRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var last = Data()
    func append(_ data: Data) { lock.lock(); defer { lock.unlock() }; count += 1; last = data }
    func snapshot() -> (Int, Data) { lock.lock(); defer { lock.unlock() }; return (count, last) }
}

@MainActor
final class EngineRecordStreamTests: XCTestCase {
    func testCancelledRunnerCannotEnterFinalCommitBoundary() {
        let runner = EngineRunner(executableURL: URL(fileURLWithPath: "/usr/bin/true"))
        runner.cancel()
        var committed = false
        XCTAssertThrowsError(try runner.finishRecords { committed = true })
        XCTAssertFalse(committed)
    }

    func testSplitUTF8AndMultipleLinesAreDeliveredWithoutChangingBytes() throws {
        let recorder = StreamRecorder()
        let stream = EngineRecordStream(consume: recorder.append)
        let first = Data("{\"title\":\"가족 사진\"}".utf8)
        let second = Data("{\"event\":\"complete\"}".utf8)
        let bytes = first + Data([10]) + second + Data([10])
        for byte in bytes { XCTAssertTrue(stream.append(Data([byte]))) }
        try stream.finish()
        XCTAssertEqual(recorder.snapshot().0, 2)
        XCTAssertEqual(recorder.snapshot().1, second)
    }

    func testOversizedEmptyAndUnterminatedRecordsFail() {
        for data in [Data("12345\n".utf8), Data([10]), Data("1234".utf8)] {
            let stream = EngineRecordStream(limit: 4) { _ in }
            _ = stream.append(data)
            XCTAssertThrowsError(try stream.finish())
        }
    }

    func testConsumerFailureStopsFurtherDelivery() {
        let stream = EngineRecordStream { _ in throw EngineError.failed("consumer failed") }
        XCTAssertFalse(stream.append(Data("first\nsecond\n".utf8)))
        XCTAssertFalse(stream.append(Data("later\n".utf8)))
        XCTAssertThrowsError(try stream.finish())
    }

    func testActualPipeCanDeliverMoreThanOld64MiBOutputLimit() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("producer.py")
        try Data("""
        import sys
        line = b'{"fixture":"' + b'x' * (75 * 1024) + b'"}\\n'
        for _ in range(1000):
            sys.stdout.buffer.write(line)
            sys.stderr.buffer.write(b'diagnostic\\n' * 100)
        """.utf8).write(to: script)
        let recorder = StreamRecorder()
        let runner = EngineRunner(executableURL: URL(fileURLWithPath: "/usr/bin/python3"))
        try await runner.runRecords([script.path], onRecord: recorder.append)
        XCTAssertEqual(recorder.snapshot().0, 1000)
        XCTAssertEqual(recorder.snapshot().1.count, 75 * 1024 + 14)
    }
}
