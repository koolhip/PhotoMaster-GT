import Foundation
import Darwin
import XCTest
@testable import PhotoMasterApp

final class PhotoOrganizationMemoryTests: XCTestCase {
    func testRepeatedSnapshotsDoNotRetainAllReadBytes() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pm-hash-memory-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data(repeating: 120, count: 4 * 1024 * 1024).write(to: folder.appendingPathComponent("photo.bin"))
        let root = try OrganizationRoot(folder)
        let expected = try root.snapshot("photo.bin", root: 0).digest
        var before = rusage(); getrusage(RUSAGE_SELF, &before)
        for _ in 0..<96 {
            XCTAssertEqual(try root.snapshot("photo.bin", root: 0).digest, expected)
        }
        var after = rusage(); getrusage(RUSAGE_SELF, &after)
        print("Repeated snapshot peak-RSS increase: \(after.ru_maxrss - before.ru_maxrss) bytes (384 MiB read)")
        // On macOS ru_maxrss is bytes. Previously ~384 MiB of temporary NSData
        // accumulated here; bounded reads should stay well below that amount.
        XCTAssertLessThan(after.ru_maxrss - before.ru_maxrss, 96 * 1024 * 1024)
    }
}
