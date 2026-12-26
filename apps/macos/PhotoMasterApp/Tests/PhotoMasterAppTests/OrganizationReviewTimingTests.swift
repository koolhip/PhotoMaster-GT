import XCTest
@testable import PhotoMasterApp

final class OrganizationReviewTimingTests:XCTestCase {
    func testIdleTimeAndStaleCompletionAreNotReportedAsInteractionLatency() {
        var clock=OrganizationInteractionLatency()
        XCTAssertNil(clock.finish(token:0,at:30))
        let first=clock.begin(at:30)
        XCTAssertEqual(clock.finish(token:first,at:30.01) ?? -1,0.01,accuracy:0.00001)
        XCTAssertNil(clock.finish(token:first,at:90))
        let old=clock.begin(at:90),new=clock.begin(at:91)
        XCTAssertNil(clock.finish(token:old,at:91.1))
        XCTAssertEqual(clock.finish(token:new,at:91.2) ?? -1,0.2,accuracy:0.00001)
    }
    func testCancelledPrioritySortStopsWithin256Comparisons() async throws {
        let started=DispatchSemaphore(value:0),resume=DispatchSemaphore(value:0),counter=ComparisonCounter()
        let job=Task.detached {
            try OrganizationCancellation.sorted(Array((0..<10000).reversed())) { a,b in
                if counter.next() == 1 { started.signal();resume.wait() }
                return a < b
            }
        }
        await withCheckedContinuation { continuation in DispatchQueue.global().async { started.wait();continuation.resume() } };job.cancel();resume.signal()
        do { _=try await job.value;XCTFail("Cancelled sort must stop") } catch is CancellationError {}
        XCTAssertLessThanOrEqual(counter.count,256)
    }
}
private final class ComparisonCounter:@unchecked Sendable {
    private let lock=NSLock();private var value=0
    func next()->Int { lock.lock();defer { lock.unlock() };value+=1;return value }
    var count:Int { lock.lock();defer { lock.unlock() };return value }
}
