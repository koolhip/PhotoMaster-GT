import Foundation
import XCTest
@testable import PhotoMasterApp

@MainActor
final class DuplicateOnlyStartupTests: XCTestCase {
    func testStartupDoesNotCreateArchiveCleanupMarker() throws {
        let base=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:base) }
        let suite="PhotoMaster.duplicate-startup.\(UUID().uuidString)"
        let defaults=try XCTUnwrap(UserDefaults(suiteName:suite))
        defer { defaults.removePersistentDomain(forName:suite) }
        let stop=base.appendingPathComponent("STOP-CLEANUP")
        try FileManager.default.createDirectory(at:base,withIntermediateDirectories:true)
        let model=PhotoMasterModel(directoryBookmarks:DirectoryBookmarkStore(defaults:defaults),supportDirectoryProvider:{base})
        XCTAssertFalse(model.working)
        XCTAssertFalse(FileManager.default.fileExists(atPath:stop.path))
    }
}
