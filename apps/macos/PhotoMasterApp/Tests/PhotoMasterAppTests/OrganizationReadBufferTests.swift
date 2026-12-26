import XCTest
import CryptoKit
import Darwin
@testable import PhotoMasterApp

final class OrganizationReadBufferTests:XCTestCase {
    func testBufferChoicesPreserveHashComparisonCopyAndActualReadCount() throws {
        let base=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:base) }
        let o=base.appendingPathComponent("O"),t=base.appendingPathComponent("T")
        for root in [o,t] { try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true) }
        let data=Data((0..<1_100_003).map { UInt8($0%251) })
        try data.write(to:o.appendingPathComponent("a.bin"));try data.write(to:t.appendingPathComponent("b.bin"))
        let expected=SHA256.hash(data:data).map { String(format:"%02x",$0) }.joined()
        for size in [256*1024,1024*1024,4*1024*1024] {
            let recorder=OrganizationPerformanceRecorder(enabled:true)
            let plan=try OrganizationReadPolicy.$chunkBytes.withValue(size) {
                try OrganizationPerformance.$recorder.withValue(recorder) { try PhotoFolderOrganizer.scan(roots:[o,t]) }
            }
            XCTAssertEqual(plan.files.map(\.digest),[expected,expected])
            XCTAssertEqual(plan.duplicateCount,1)
            XCTAssertEqual(recorder.snapshot().values.reduce(Int64(0)) { $0+$1.bytes },Int64(data.count*6))
            let destination=base.appendingPathComponent("destination-\(size)")
            try FileManager.default.createDirectory(at:destination,withIntermediateDirectories:true)
            let copied=try OrganizationReadPolicy.$chunkBytes.withValue(size) { try OrganizationRoot(destination).copy(plan.files[0],from:OrganizationRoot(o),relative:"copied.bin") }
            XCTAssertEqual(copied.digest,expected);XCTAssertEqual(try Data(contentsOf:destination.appendingPathComponent("copied.bin")),data)
        }
    }
    func testMeasuredReadBufferMatrix() throws {
        guard let output=ProcessInfo.processInfo.environment["PM_READ_BUFFER_BENCHMARK"] else { throw XCTSkip("Opt-in read-buffer comparison") }
        let base=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:base) }
        try FileManager.default.createDirectory(at:base,withIntermediateDirectories:true)
        let block=Data(repeating:37,count:1024*1024)
        let path=base.appendingPathComponent("source.bin")
        FileManager.default.createFile(atPath:path.path,contents:nil)
        let handle=try FileHandle(forWritingTo:path)
        for _ in 0..<128 { try handle.write(contentsOf:block) };try handle.close()
        let root=try OrganizationRoot(base)
        var values:[String:[Double]]=[:],hashes=Set<String>()
        var allocations:[String:[Double]]=[:],instrumented:[Double]=[]
        for run in 0..<5 {
            let sizes=run.isMultiple(of:2) ? [256*1024,1024*1024,4*1024*1024] : [4*1024*1024,1024*1024,256*1024]
            for size in sizes {
                let start=ProcessInfo.processInfo.systemUptime
                let snapshot=try OrganizationReadPolicy.$chunkBytes.withValue(size) { try root.snapshot("source.bin",root:0) }
                values["\(size)",default:[]].append((ProcessInfo.processInfo.systemUptime-start)*1000); hashes.insert(snapshot.digest)
                let rawStart=ProcessInfo.processInfo.systemUptime
                hashes.insert(try reusableDigest(root:root,size:size))
                allocations["\(size)",default:[]].append((ProcessInfo.processInfo.systemUptime-rawStart)*1000)
            }
            let meter=OrganizationPerformanceRecorder(enabled:true)
            let meteredStart=ProcessInfo.processInfo.systemUptime
            _=try OrganizationPerformance.$recorder.withValue(meter) { try root.snapshot("source.bin",root:0) }
            instrumented.append((ProcessInfo.processInfo.systemUptime-meteredStart)*1000)
            XCTAssertEqual(meter.snapshot()["read.hash"]?.bytes,128*1024*1024)
        }
        XCTAssertEqual(hashes.count,1)
        try JSONSerialization.data(withJSONObject:["scope":"128MiB opaque file on fixture volume, repeated reads; not HDD photo throughput","milliseconds":values,"reusable_buffer_ms":allocations,"instrumented_1MiB_ms":instrumented],options:[.sortedKeys]).write(to:URL(fileURLWithPath:output))
    }
    private func reusableDigest(root:OrganizationRoot,size:Int) throws -> String {
        let fd=try root.openFile("source.bin"); defer { Darwin.close(fd) }
        var storage=[UInt8](repeating:0,count:size),hash=SHA256()
        try storage.withUnsafeMutableBytes { bytes in
            while true {
                try Task.checkCancellation()
                let count=Darwin.read(fd,bytes.baseAddress,size)
                if count < 0 { if errno == EINTR { continue }; throw POSIXError(.EIO) }
                if count == 0 { break }
                hash.update(bufferPointer:UnsafeRawBufferPointer(start:bytes.baseAddress,count:count))
            }
        }
        return hash.finalize().map { String(format:"%02x",$0) }.joined()
    }
}
