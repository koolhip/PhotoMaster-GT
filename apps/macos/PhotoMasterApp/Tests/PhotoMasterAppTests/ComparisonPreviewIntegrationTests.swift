import XCTest
@testable import PhotoMasterApp

final class ComparisonPreviewIntegrationTests:XCTestCase {
    func testSignedPreviewCachePreservesPNGAndMeasuresFirstAndRepeatLatency() async throws {
        let env=ProcessInfo.processInfo.environment
        guard let cli=env["PM_CLI_EXECUTABLE"],let helper=env["PM_PREVIEW_HELPER"],let photo=env["PM_PREVIEW_PHOTO"],let output=env["PM_PREVIEW_MEASUREMENT"] else { throw XCTSkip("Opt-in signed preview measurement") }
        let source=URL(fileURLWithPath:photo),rootURL=source.deletingLastPathComponent(),root=try OrganizationRoot(rootURL)
        let request=ComparisonPreviewRequest(sessionID:UUID(),root:rootURL,rootIdentity:root.identity,file:try root.snapshot(source.lastPathComponent,root:0),helper:URL(fileURLWithPath:helper))
        let store=ComparisonPreviewStore(render:{ try await ComparisonPreviewStore.render($0,engine:EngineRunner(executableURL:URL(fileURLWithPath:cli))) })
        let recorder=OrganizationPerformanceRecorder(enabled:true)
        var direct:[Double]=[],cached:[Double]=[]
        try await OrganizationPerformance.$recorder.withValue(recorder) {
            for _ in 0..<5 {
                var start=ProcessInfo.processInfo.systemUptime
                let expected=try await ComparisonPreviewStore.render(request,engine:EngineRunner(executableURL:URL(fileURLWithPath:cli)))
                direct.append((ProcessInfo.processInfo.systemUptime-start)*1000)
                start=ProcessInfo.processInfo.systemUptime
                let actual=try await store.data(for:request)
                cached.append((ProcessInfo.processInfo.systemUptime-start)*1000)
                XCTAssertEqual(actual,expected.data)
            }
        }
        XCTAssertEqual(recorder.snapshot()["preview.decode"]?.count,1)
        XCTAssertEqual(recorder.snapshot()["preview.cache.hit"]?.count,4)
        let stats=await store.statistics();XCTAssertLessThanOrEqual(stats.peakRunning,2)
        try JSONSerialization.data(withJSONObject:["scope":"actual signed helper, one generated photo; direct vs cache first/repeat","direct_ms":direct,"store_ms":cached,"cache_hit_verification_bytes":recorder.snapshot()["read.verify"]?.bytes ?? 0,"decoded":1,"cache_hits":4],options:[.sortedKeys]).write(to:URL(fileURLWithPath:output))
    }
}
