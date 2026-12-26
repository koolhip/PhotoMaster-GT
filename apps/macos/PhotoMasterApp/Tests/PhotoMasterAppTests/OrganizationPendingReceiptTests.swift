import Foundation
import XCTest
@testable import PhotoMasterApp

final class OrganizationPendingReceiptTests: XCTestCase {
    func testEarlierPendingReceiptSurvivesNewerCompletedBatchAndChecksDiskIdentity() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: base) }
        let roots = ["O", "A", "B"].map { base.appendingPathComponent($0, isDirectory: true) }
        for root in roots { try fm.createDirectory(at: root, withIntermediateDirectories: true) }
        let folder = base.appendingPathComponent("state")
        let store = try OrganizationSessionStore(directory: folder)
        let session = try OrganizationSession(roots: roots)
        let b = roots[2]
        try Data([1]).write(to: b.appendingPathComponent("same.jpg"))
        let file = try OrganizationRoot(b).snapshot("same.jpg", root: 2)

        func receipt(_ time: TimeInterval, _ state: OrganizationOperationEntry.State) -> OrganizationOperationReceipt {
            var value = OrganizationOperationReceipt(id: UUID(), sessionID: session.id, roots: roots,
                rootIDs: session.rootIDs, volumeIDs: session.volumeIDs, disposition: .folder)
            value.created = Date(timeIntervalSinceReferenceDate: time)
            value.finished = true
            value.entries = [.init(id: "copy", kind: .moved, source: file, destination: "same.jpg", state: state)]
            return value
        }

        var oldest = receipt(1, .waiting)
        var unfinished = receipt(2, .completed)
        let latest = receipt(3, .restored)
        for batch in [oldest, unfinished, latest] { try store.saveReceipt(batch) }
        let reopened = try OrganizationSessionStore(directory: folder)
        XCTAssertEqual(try reopened.latestReceipt(roots: roots)?.id, unfinished.id)
        unfinished.entries[0].state = .copied
        try reopened.saveReceipt(unfinished)
        let detached = base.appendingPathComponent("B-offline", isDirectory: true)
        try fm.moveItem(at: b, to: detached)
        XCTAssertEqual(try reopened.latestReceipt(roots: roots)?.id, oldest.id)
        let alias = b.path.hasPrefix("/private/") ? String(b.path.dropFirst(8)) : "/private" + b.path
        let alternate = [roots[0],roots[1],URL(fileURLWithPath:alias,isDirectory:true)]
        XCTAssertEqual(try reopened.latestReceipt(roots:alternate)?.id,oldest.id)
        try fm.createDirectory(at: b, withIntermediateDirectories: false)
        XCTAssertNil(try reopened.latestReceipt(roots: roots), "A replacement directory cannot inherit earlier operations")
        let remounted = [roots[0], roots[1], detached]
        let remaining = try XCTUnwrap(reopened.latestReceipt(roots: remounted))
        XCTAssertEqual(remaining.id, oldest.id)
        XCTAssertEqual(remaining.roots[2].path, detached.path)
        XCTAssertTrue(remaining.restorable)
        oldest.entries[0].state = .restored
        try reopened.saveReceipt(oldest)
        XCTAssertEqual(try reopened.latestReceipt(roots: remounted)?.id, latest.id)
    }
}
