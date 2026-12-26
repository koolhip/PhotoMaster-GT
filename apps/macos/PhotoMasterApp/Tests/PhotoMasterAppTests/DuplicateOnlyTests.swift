import Foundation
import XCTest
@testable import PhotoMasterApp

final class DuplicateOnlyTests: XCTestCase {
    private func fixture(_ body: (URL, URL, URL) throws -> Void) throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let o = base.appendingPathComponent("O"), t = base.appendingPathComponent("T")
        for root in [o, t] { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
        try body(base, o, t)
    }

    func testDuplicateOnlyLeavesUniqueTargetUntouched() throws {
        try fixture { base, o, t in
            try Data([1, 2, 3]).write(to: o.appendingPathComponent("original.jpg"))
            try Data([1, 2, 3]).write(to: t.appendingPathComponent("copy.jpg"))
            try Data([7, 8, 9]).write(to: t.appendingPathComponent("unique.jpg"))
            let plan = try PhotoFolderOrganizer.scan(roots: [o, t])
            let actions = try plan.actions(keepers: [:], selectedGroups: Set(plan.duplicateGroups.map(\.id)), selectedCandidates: [])
            let session = try OrganizationSession(roots: [o, t])
            let store = try OrganizationSessionStore(directory: base.appendingPathComponent("support"))
            let receipt = try PhotoFolderOrganizer.applyTracked(plan, actions: actions, session: session, disposition: .folder, store: store, archive: makeTrialArchive(base))
            XCTAssertEqual(receipt.imports, 0)
            XCTAssertEqual(receipt.moved, 1)
            XCTAssertFalse(FileManager.default.fileExists(atPath: o.appendingPathComponent("unique.jpg").path))
            XCTAssertEqual(try Data(contentsOf: t.appendingPathComponent("unique.jpg")), Data([7, 8, 9]))
        }
    }

    func testChoosingTargetInsteadOfReferenceCannotMoveReference() throws {
        try fixture { base, o, t in
            for root in [o, t] { try Data([1, 2, 3]).write(to: root.appendingPathComponent("same.jpg")) }
            let plan = try PhotoFolderOrganizer.scan(roots: [o, t])
            let group = try XCTUnwrap(plan.duplicateGroups.first)
            let keeper = try XCTUnwrap(group.files.first { $0.root == 1 })
            let actions = try plan.actions(keepers: [group.id: keeper.id], selectedGroups: [group.id], selectedCandidates: [])
            XCTAssertThrowsError(try PhotoFolderOrganizer.applyTracked(plan, actions: actions, session: OrganizationSession(roots: [o, t]), disposition: .folder, store: OrganizationSessionStore(directory: base.appendingPathComponent("support")), archive: makeTrialArchive(base)))
            XCTAssertEqual(try Data(contentsOf: t.appendingPathComponent("same.jpg")), Data([1, 2, 3]))
            XCTAssertEqual(try Data(contentsOf: o.appendingPathComponent("same.jpg")), Data([1, 2, 3]))
        }
    }

    func testEmptyOriginDoesNotCollectTarget() throws {
        try fixture { base, o, t in
            try Data([9]).write(to: t.appendingPathComponent("unique.jpg"))
            let plan = try PhotoFolderOrganizer.scan(roots: [o, t])
            let actions = try plan.actions(keepers: [:], selectedGroups: [], selectedCandidates: [])
            _ = try PhotoFolderOrganizer.applyTracked(plan, actions: actions, session: OrganizationSession(roots: [o, t]), disposition: .folder, store: OrganizationSessionStore(directory: base.appendingPathComponent("support")), archive: makeTrialArchive(base))
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: o.path), [])
            XCTAssertEqual(try Data(contentsOf: t.appendingPathComponent("unique.jpg")), Data([9]))
        }
    }

    func testNoSelectionDoesNotMutateFiles() throws {
        try fixture { base, o, t in
            for root in [o, t] { try Data([1, 2, 3]).write(to: root.appendingPathComponent("same.jpg")) }
            try Data([9]).write(to: t.appendingPathComponent("unique.jpg"))
            let plan = try PhotoFolderOrganizer.scan(roots: [o, t])
            let actions = try plan.actions(keepers: [:], selectedGroups: [], selectedCandidates: [])
            _ = try PhotoFolderOrganizer.applyTracked(plan, actions: actions, session: OrganizationSession(roots: [o, t]), disposition: .folder, store: OrganizationSessionStore(directory: base.appendingPathComponent("support")), archive: makeTrialArchive(base))
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: o.path), ["same.jpg"])
            XCTAssertEqual(try Data(contentsOf: t.appendingPathComponent("same.jpg")), Data([1, 2, 3]))
            XCTAssertEqual(try Data(contentsOf: t.appendingPathComponent("unique.jpg")), Data([9]))
        }
    }

    func testChangedTargetKeeperBlocksMove() throws {
        try fixture { base,o,t in
            for root in [o,t] { try Data([1,2,3]).write(to:root.appendingPathComponent("same.jpg")) }
            let plan=try PhotoFolderOrganizer.scan(roots:[o,t]),group=try XCTUnwrap(plan.duplicateGroups.first)
            let keeper=try XCTUnwrap(group.files.first { $0.root == 1 })
            let actions=try plan.actions(keepers:[group.id:keeper.id],selectedGroups:[group.id],selectedCandidates:[])
            try Data([9]).write(to:t.appendingPathComponent("same.jpg"))
            XCTAssertThrowsError(try PhotoFolderOrganizer.applyTracked(plan,actions:actions,session:OrganizationSession(roots:[o,t]),disposition:.folder,store:OrganizationSessionStore(directory:base.appendingPathComponent("support")),archive:makeTrialArchive(base)))
            XCTAssertEqual(try Data(contentsOf:o.appendingPathComponent("same.jpg")),Data([1,2,3]))
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath:o.path),["same.jpg"])
        }
    }

    func testLegacyReceiptNeverDeletesImportedPhoto() throws {
        try fixture { base,o,t in
            for root in [o,t] { try Data([1,2,3]).write(to:root.appendingPathComponent("same.jpg")) }
            for root in [o,t] { try Data([9]).write(to:root.appendingPathComponent("previous-import.jpg")) }
            let plan=try PhotoFolderOrganizer.scan(roots:[o,t])
            let group=try XCTUnwrap(plan.duplicateGroups.first { $0.files.contains { $0.path == "same.jpg" } })
            let actions=try plan.actions(keepers:[:],selectedGroups:[group.id],selectedCandidates:[])
            let store=try OrganizationSessionStore(directory:base.appendingPathComponent("support"))
            var receipt=try PhotoFolderOrganizer.applyTracked(plan,actions:actions,session:OrganizationSession(roots:[o,t]),disposition:.folder,store:store,archive:makeTrialArchive(base))
            let incoming=try OrganizationRoot(t).snapshot("previous-import.jpg",root:1)
            var old=OrganizationOperationEntry(id:"import:"+incoming.id,kind:.imported,source:incoming,destination:incoming.path)
            old.state = .completed; old.result=try OrganizationRoot(o).snapshot(incoming.path,root:0)
            receipt.entries.append(old); try store.saveReceipt(receipt)
            let reopened=try OrganizationSessionStore(directory:base.appendingPathComponent("support"))
            let loaded=try XCTUnwrap(reopened.latestReceipt(roots:[o,t]))
            let undone=try PhotoFolderOrganizer.restoreTracked(loaded,store:reopened)
            XCTAssertEqual(undone.failed,0)
            for root in [o,t] {
                XCTAssertEqual(try Data(contentsOf:root.appendingPathComponent("same.jpg")),Data([1,2,3]))
                XCTAssertEqual(try Data(contentsOf:root.appendingPathComponent("previous-import.jpg")),Data([9]))
            }
        }
    }
}
