import XCTest
import Darwin
@testable import PhotoMasterApp

final class OrganizationReadOnlyScanBenchmarkTests:XCTestCase {
    func testReadOnlyFolderMeasurement() throws {
        let env=ProcessInfo.processInfo.environment
        guard let path=env["PM_OPTIMIZATION_SCAN_ROOT"],let output=env["PM_OPTIMIZATION_SCAN_OUTPUT"] else { throw XCTSkip("Opt-in read-only scan measurement") }
        let roots: [URL]
        if let path2 = env["PM_OPTIMIZATION_SCAN_ROOT_TARGET"], !path2.isEmpty {
            roots = [URL(fileURLWithPath:path), URL(fileURLWithPath:path2)]
        } else {
            roots = [URL(fileURLWithPath:path)]
        }
        let started=ProcessInfo.processInfo.systemUptime
        let plan=try PhotoFolderOrganizer.scan(roots:roots,progress:{ update in
            print("READ_ONLY_PROGRESS phase=\(update.phase) files=\(update.current)/\(update.total) bytes=\(update.bytesRead)/\(update.totalBytes)")
        })
        var usage=rusage();getrusage(RUSAGE_SELF,&usage)
        let report:[String:Any]=["scope":"read-only exact folder scan; no visual analysis or user-file mutation","roots":roots.map(\.path),"seconds":ProcessInfo.processInfo.systemUptime-started,"files":plan.files.count,"duplicate_count":plan.duplicateCount,"issues":plan.issues.map { $0.id },"source_read_bytes":plan.sourceReadBytes ?? 0,"peak_xctest_rss_bytes":usage.ru_maxrss,"groups":plan.groups.filter { $0.files.count > 1 }.map { $0.files.map(\.id) }]
        try JSONSerialization.data(withJSONObject:report,options:[.sortedKeys]).write(to:URL(fileURLWithPath:output))
    }
}
