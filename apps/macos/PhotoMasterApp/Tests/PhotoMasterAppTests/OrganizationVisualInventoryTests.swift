import XCTest
import CryptoKit
@testable import PhotoMasterApp

final class OrganizationVisualInventoryTests:XCTestCase {
    private func fixture(repetitions:Int=1) throws -> (URL,OrganizationVisualInventory) {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source=root.appendingPathComponent("source")
        try FileManager.default.createDirectory(at:source,withIntermediateDirectories:true)
        try Data([1,2,0,4]).write(to:source.appendingPathComponent("사진 \"quoted\"\nname.bin"))
        let plan=try PhotoFolderOrganizer.scan(roots:[source])
        // Repeated snapshots exercise only the writer, never the engine.
        let expanded=PhotoOrganizationPlan(roots:plan.roots,rootIDs:plan.rootIDs,
            files:Array(repeating:plan.files[0],count:repetitions),groups:plan.groups)
        return (root,.init(sessionID:UUID(),plan:expanded))
    }
    func testStreamPreservesV1FieldsAndHashAndRefusesOverwrite() throws {
        let (root,inventory)=try fixture();defer { try? FileManager.default.removeItem(at:root) }
        let output=root.appendingPathComponent("inventory.json")
        let checksum=try inventory.write(to:output),data=try Data(contentsOf:output)
        XCTAssertEqual(checksum,SHA256.hash(data:data).map { String(format:"%02x",$0) }.joined())
        let expected=try JSONSerialization.jsonObject(with:JSONEncoder().encode(inventory)) as! NSDictionary
        let actual=try JSONSerialization.jsonObject(with:data) as! NSDictionary
        XCTAssertEqual(actual,expected)
        let attributes=try FileManager.default.attributesOfItem(atPath:output.path)
        XCTAssertEqual((attributes[.posixPermissions] as! NSNumber).intValue & 0o777,0o600)
        XCTAssertThrowsError(try inventory.write(to:output))
        XCTAssertEqual(try Data(contentsOf:output),data)
    }
    func testCancelledWriterDoesNotPublishAnInventory() async throws {
        let (root,inventory)=try fixture();defer { try? FileManager.default.removeItem(at:root) }
        let output=root.appendingPathComponent("cancelled.json")
        let work=Task.detached {
            while !Task.isCancelled { await Task.yield() }
            return try inventory.write(to:output)
        }
        work.cancel()
        do { _ = try await work.value;XCTFail("Cancelled inventory succeeded") }
        catch is CancellationError {}
        XCTAssertFalse(FileManager.default.fileExists(atPath:output.path))
    }
    func testCancellationRemovesAlreadyCreatedPartialInventory() async throws {
        let (root,inventory)=try fixture(repetitions:20_000)
        defer { try? FileManager.default.removeItem(at:root) }
        let output=root.appendingPathComponent("partial.json")
        let work=Task.detached { try inventory.write(to:output) }
        for _ in 0..<1000 {
            if FileManager.default.fileExists(atPath:output.path) { break }
            try await Task.sleep(for:.milliseconds(1))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath:output.path))
        work.cancel()
        do { _ = try await work.value;XCTFail("Cancelled inventory succeeded") }
        catch is CancellationError {}
        XCTAssertFalse(FileManager.default.fileExists(atPath:output.path))
    }
}
