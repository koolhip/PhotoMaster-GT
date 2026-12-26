import Foundation
import XCTest
import Darwin
@testable import PhotoMasterApp

final class OrganizationScaleTests: XCTestCase {
    func testActualTwoHundredThousandFilesPerRoot() throws {
        guard let output=ProcessInfo.processInfo.environment["PM_ORGANIZATION_SCALE_OUTPUT"] else { throw XCTSkip("Opt-in isolated 200k/400k real-file workload") }
        let base=URL(fileURLWithPath:output).appendingPathComponent("files-\(UUID())")
        let o=base.appendingPathComponent("O"),t=base.appendingPathComponent("T")
        for root in [o,t] { try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true) }
        defer { try? FileManager.default.removeItem(at:base) }
        let created=Date()
        for i in 0..<200_000 {
            var value=UInt64(i).littleEndian
            let data=withUnsafeBytes(of:&value) { Data($0) }
            let name=String(format:"photo-%06d.bin",i)
            try data.write(to:o.appendingPathComponent(name))
            try data.write(to:t.appendingPathComponent(name))
        }
        let singleStart=Date()
        let single=try PhotoFolderOrganizer.scan(roots:[o])
        XCTAssertEqual(single.files.count,200_000); XCTAssertEqual(single.duplicateCount,0)
        let singleSeconds=Date().timeIntervalSince(singleStart)
        let pairStart=Date()
        let pair=try PhotoFolderOrganizer.scan(roots:[o,t])
        XCTAssertEqual(pair.files.count,400_000); XCTAssertEqual(pair.duplicateCount,200_000)
        let pairSeconds=Date().timeIntervalSince(pairStart)
        let selection=OrganizationReviewState(selectedGroups:Set(pair.duplicateGroups.map(\.id)))
        let actionStart=Date()
        let actions=try pair.actions(keepers:[:],selectedGroups:selection.selectedGroups,selectedCandidates:[])
        let actionSeconds=Date().timeIntervalSince(actionStart)
        XCTAssertEqual(actions.duplicates.count,200_000); XCTAssertEqual(actions.survivors.count,200_000)
        let store=try OrganizationSessionStore(directory:base.appendingPathComponent("support"))
        var session=try OrganizationSession(roots:[o,t]); session.plan=pair; session.review=selection; session.state = .ready
        try store.save(session)
        for chunk in stride(from:0,to:pair.files.count,by:100) { try store.checkpoint(Array(pair.files[chunk..<min(chunk+100,pair.files.count)]),sessionID:session.id) }
        XCTAssertEqual(try store.files(sessionID:session.id).count,400_000)
        let index=try OrganizationSearchIndex(plan:pair)
        var samples:[Double]=[]
        for i in 0..<20 {
            let start=Date()
            let page=OrganizationReviewProjection.page(plan:pair,review:selection,actions:actions,category:.duplicates,query:i.isMultiple(of:2) ? "199999" : "",page:0,index:index)
            XCTAssertLessThanOrEqual(page.entries.count,50)
            if i.isMultiple(of:2) { XCTAssertEqual(page.total,1) }
            samples.append(Date().timeIntervalSince(start)*1000)
        }
        samples.sort()
        var usage=rusage(); getrusage(RUSAGE_SELF,&usage)
        let report:[String:Any]=["scope":"actual opaque 8-byte files; not photo decoding or UI latency", "files_per_root":200_000,"single_files":single.files.count,"pair_files":pair.files.count,"generation_seconds":singleStart.timeIntervalSince(created),"single_scan_seconds":singleSeconds,"pair_scan_seconds":pairSeconds,"action_plan_seconds":actionSeconds,"projection_p95_ms":samples[18],"xctest_peak_rss_bytes":usage.ru_maxrss,"exact_copies":actions.duplicates.count,"persisted_file_records":400_000,"plan_payload_version":OrganizationStoredPlan.currentVersion,"normalized_search_index":true]
        try JSONSerialization.data(withJSONObject:report,options:[.prettyPrinted,.sortedKeys]).write(to:URL(fileURLWithPath:output).appendingPathComponent("scale-result.json"))
        print("Organization real-file scale: \(report)")
    }
}
