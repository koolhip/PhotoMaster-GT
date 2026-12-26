import Foundation
import XCTest
@testable import PhotoMasterApp

@MainActor
final class GalaxyDeviceTests: XCTestCase {
    func testReadOnlyDeviceComparison() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let helper = env["PM_GALAXY_QA_READER"], let source = env["PM_GALAXY_QA_SOURCE"],
              let output = env["PM_GALAXY_QA_OUTPUT"], let model = env["PM_GALAXY_QA_MODEL"] else {
            throw XCTSkip("Opt-in read-only Galaxy device check")
        }
        let session = GalaxySession(executable: URL(fileURLWithPath: helper))
        let (device, roots) = try await session.connect()
        guard device == model, roots.count == 1 else { return XCTFail("Unexpected device or storage") }
        let folders = try await session.folders(in: roots[0])
        let selected = folders.filter { ["DCIM","Pictures","Movies","Download"].contains(($0.path as NSString).lastPathComponent) }
        guard selected.count == 4 else { return XCTFail("Unexpected folder set") }
        let origin = URL(fileURLWithPath: source)
        let start = ProcessInfo.processInfo.systemUptime
        let result = try await session.compare(origin: origin, targets: selected) { _,_ in }
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        let groups = ["exact": result.matched, "converted": result.converted,
                      "pending": result.pending, "missing": result.missing, "review": result.uncertain]
        let rows = groups.flatMap { $0.value }
        XCTAssertEqual(rows.count, Set(rows.map(\.source)).count)
        let hits = result.matched + result.converted + result.pending
        XCTAssertEqual(Set(hits.compactMap(\.destination)).count, hits.count)
        let summary: [String:Any] = [
            "seconds":elapsed, "errors":result.unreadable,
            "groups":groups.mapValues { $0.map { [$0.source,$0.destination ?? ""] } }]
        try JSONSerialization.data(withJSONObject: summary).write(to: URL(fileURLWithPath: output), options: .withoutOverwriting)
        print("Galaxy device check", groups.mapValues(\.count), result.unreadable.count, elapsed)
    }
}
