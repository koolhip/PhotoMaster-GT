import Foundation
import XCTest
import Darwin
@testable import PhotoMasterApp

final class OrganizationOptimizationBenchmarkTests:XCTestCase {
    func testReadOnlyOptimizationBenchmark() throws {
        guard let output=ProcessInfo.processInfo.environment["PM_OPTIMIZATION_BENCHMARK"] else { throw XCTSkip("Opt-in optimization comparison") }
        let count=Int(ProcessInfo.processInfo.environment["PM_BENCHMARK_RECORDS"] ?? "20000") ?? 20000
        let stamp=OrganizationFile.timespecValue(timespec(tv_sec:1,tv_nsec:0))
        let files=(0..<count).map { i in OrganizationFile(root:i%2,path:String(format:"사진-%06d.bin",i),digest:String(format:"%064x",i),size:8,device:1,inode:UInt64(i+1),modified:stamp,changed:stamp,date:Date(timeIntervalSince1970:Double(i))) }
        let pairs=stride(from:0,to:count-1,by:2).map { OrganizationCandidate(keeper:files[$0],duplicate:files[$0+1],reason:"benchmark") }
        let issues=files.filter { $0.root == 1 }.map { OrganizationIssue(root:$0.root,path:$0.path,kind:.visualUnsupported,detail:"benchmark") }
        let plan=PhotoOrganizationPlan(roots:[URL(fileURLWithPath:"/fixture/O"),URL(fileURLWithPath:"/fixture/T")],rootIDs:[.init(device:1,inode:1),.init(device:1,inode:2)],files:files,groups:files.map { .init(files:[$0]) },candidates:pairs,issues:issues)
        let index=try OrganizationSearchIndex(plan:plan)
        var actionMS:[Double]=[],photoMS:[Double]=[],issueMS:[Double]=[],searchMS:[Double]=[]
        var checksum:[String]=[]
        for run in 0..<5 {
            var start=ProcessInfo.processInfo.systemUptime
            #if PM_OPTIMIZED_BENCHMARK
            let actions=try plan.actions(keepers:[:],selectedGroups:[],selectedCandidates:Set(pairs.prefix(100).map(\.id)),index:index)
            #else
            let actions=try plan.actions(keepers:[:],selectedGroups:[],selectedCandidates:Set(pairs.prefix(100).map(\.id)))
            #endif
            actionMS.append((ProcessInfo.processInfo.systemUptime-start)*1000)
            XCTAssertEqual(actions.duplicates.count,100); XCTAssertEqual(actions.survivors.count,count-100)
            for (filter,destination) in [(OrganizationReviewFilter.photos,0),(.issues,1)] {
                start=ProcessInfo.processInfo.systemUptime
                let result=OrganizationReviewProjection.page(plan:plan,review:.init(),actions:actions,category:.candidates,query:"",page:37,index:index,filter:filter)
                let elapsed=(ProcessInfo.processInfo.systemUptime-start)*1000
                if destination == 0 { photoMS.append(elapsed) } else { issueMS.append(elapsed) }
                XCTAssertEqual(result.total,count/2); XCTAssertEqual(result.entries.count,min(50,count/2-result.page*50))
                if run == 0 { checksum+=result.entries.map { $0.id+"="+$0.detail } }
            }
            start=ProcessInfo.processInfo.systemUptime
            let result=OrganizationReviewProjection.page(plan:plan,review:.init(),actions:actions,category:.candidates,query:String(format:"%06d",count-1),page:0,index:index,filter:.photos)
            searchMS.append((ProcessInfo.processInfo.systemUptime-start)*1000); XCTAssertEqual(result.total,1)
            if run == 0 { checksum+=actions.survivors.map(\.id)+actions.duplicates.map(\.id)+result.entries.map(\.id) }
        }
        var usage=rusage(); getrusage(RUSAGE_SELF,&usage)
        let report:[String:Any]=["records":count,"scope":"synthetic model; not physical photo scan or native UI latency","action_ms":actionMS,"photos_ms":photoMS,"issues_ms":issueMS,"search_ms":searchMS,"peak_rss_bytes":usage.ru_maxrss,"result":checksum]
        try JSONSerialization.data(withJSONObject:report,options:[.sortedKeys]).write(to:URL(fileURLWithPath:output))
    }
}
