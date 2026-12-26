import XCTest
import AppKit
@testable import PhotoMasterApp

final class ComparisonPreviewStoreTests:XCTestCase {
    private func fixture(_ count:Int=3) throws -> (URL,[ComparisonPreviewRequest]) {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        let session=UUID(),handle=try OrganizationRoot(root)
        var requests:[ComparisonPreviewRequest]=[]
        for i in 0..<count {
            try Data([UInt8(i+1)]).write(to:root.appendingPathComponent("\(i).png"))
            requests.append(.init(sessionID:session,root:root,rootIdentity:handle.identity,file:try handle.snapshot("\(i).png",root:0),helper:URL(fileURLWithPath:"/fixture/helper")))
        }
        return (root,requests)
    }
    func testSameRequestSharesWorkAndCacheHitRejectsChangedSource() async throws {
        let (root,requests)=try fixture();defer { try? FileManager.default.removeItem(at:root) }
        let probe=PreviewProbe(),store=ComparisonPreviewStore(render:{ try await probe.render($0) })
        let first=Task { try await store.data(for:requests[0]) },second=Task { try await store.data(for:requests[0]) }
        try await wait { await probe.startedCount() == 1 }
        await probe.release("0.png")
        let firstData=try await first.value,secondData=try await second.value
        XCTAssertEqual(firstData,Data([1]));XCTAssertEqual(secondData,Data([1]))
        let cached=try await store.data(for:requests[0]);XCTAssertEqual(cached,Data([1]))
        let started=await probe.startedCount();XCTAssertEqual(started,1)
        try Data([99]).write(to:root.appendingPathComponent("0.png"))
        do { _=try await store.data(for:requests[0]);XCTFail("Cached preview must reject changed source") } catch {}
        let empty=await store.statistics();XCTAssertEqual(empty.cached,0)
    }
    func testCancelledQueuedRequestIsRemovedAndRunningSlotsWaitForExit() async throws {
        let (root,requests)=try fixture();defer { try? FileManager.default.removeItem(at:root) }
        let probe=PreviewProbe(),store=ComparisonPreviewStore(render:{ try await probe.render($0) })
        let a=Task { try await store.data(for:requests[0]) },b=Task { try await store.data(for:requests[1]) }
        try await wait { await probe.startedCount() == 2 }
        let queued=Task { try await store.data(for:requests[2]) }
        try await wait { await store.statistics().queued == 1 };queued.cancel()
        try await wait { await store.statistics().queued == 0 }
        a.cancel()
        let replacement=Task { try await store.data(for:requests[2]) }
        try await wait { await store.statistics().queued == 1 }
        let started=await probe.startedCount();XCTAssertEqual(started,2)
        await probe.release("0.png")
        try await wait { await probe.startedCount() == 3 }
        await probe.release("1.png");await probe.release("2.png")
        _=try await b.value;_=try await replacement.value
        do { _=try await a.value;XCTFail("Cancelled consumer must fail") } catch is CancellationError {}
        do { _=try await queued.value;XCTFail("Queued cancellation must fail") } catch is CancellationError {}
        let final=await store.statistics();XCTAssertLessThanOrEqual(final.peakRunning,2)
    }
    func testLRUEvictionAndSessionRemoval() async throws {
        let (root,requests)=try fixture();defer { try? FileManager.default.removeItem(at:root) }
        let store=ComparisonPreviewStore(maximumCount:2,maximumCost:4,render:{ _ in .init(data:Data([1]),cost:2) })
        for request in requests { _=try await store.data(for:request) }
        let filled=await store.statistics();XCTAssertEqual(filled.cached,2);XCTAssertEqual(filled.cost,4)
        await store.removeSession(requests[0].sessionID)
        let empty=await store.statistics();XCTAssertEqual(empty.cached,0)
    }
    private func wait(_ ready:()async->Bool) async throws {
        for _ in 0..<400 { if await ready() { return };try await Task.sleep(for:.milliseconds(5)) }
        XCTFail("Preview state did not reach expected boundary");throw CancellationError()
    }
}

private actor PreviewProbe {
    private var started=0
    private var pending:[String:CheckedContinuation<ComparisonPreviewPayload,Error>]=[:]
    func render(_ request:ComparisonPreviewRequest) async throws -> ComparisonPreviewPayload {
        started+=1
        return try await withCheckedThrowingContinuation { pending[request.file.path]=$0 }
    }
    func startedCount()->Int { started }
    func release(_ path:String) { pending.removeValue(forKey:path)?.resume(returning:.init(data:Data([1]),cost:2)) }
}
