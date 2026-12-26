import Foundation
import PhotoMasterLocalization
import XCTest
@testable import PhotoMasterApp

private final class ProgressEventBox: @unchecked Sendable {
    private let lock=NSLock()
    private var values:[EngineProgress]=[]
    func append(_ value:EngineProgress) { lock.lock(); values.append(value); lock.unlock() }
    var events:[EngineProgress] { lock.lock(); defer { lock.unlock() }; return values }
}

final class EngineTests:XCTestCase {
    private func script(_ body:String) throws -> URL {
        let path=FileManager.default.temporaryDirectory.appendingPathComponent("pm-engine-\(UUID())")
        try Data(("#!/bin/sh\n"+body).utf8).write(to:path)
        try FileManager.default.setAttributes([.posixPermissions:0o755],ofItemAtPath:path.path)
        return path
    }
    func testProgressDecoderStreamsEventsAndKeepsErrorsSeparate() {
        let decoder=EngineProgressDecoder()
        let events=decoder.append(Data("{\"event\":\"progress\",\"phase\":\"Reading files\",\"current\":2,\"total\":5}\npartial ".utf8))
        XCTAssertEqual(events.map(\.current),[2])
        XCTAssertEqual(events.first?.localizedPhase,AppL10n.message("p4230d4f655fc"))
        _ = decoder.append(Data("error\n".utf8)); XCTAssertEqual(decoder.finish(),"partial error")
    }
    func testEngineOutputBuffersKeepDrainingAfterSizeLimit() {
        let output=EngineOutputBuffer(limit:3); output.append(Data("abcd".utf8)); output.append(Data("more bytes".utf8))
        XCTAssertTrue(output.result().1); XCTAssertTrue(output.result().0.isEmpty)
        let diagnostics=EngineProgressDecoder()
        XCTAssertTrue(diagnostics.append(Data(repeating:0x78,count:1024*1024+1)).isEmpty)
        XCTAssertEqual(diagnostics.finish(),AppL10n.message("p4c8389942a6c"))
    }
    func testEngineRunnerStreamsProgressFromTheChildProcess() async throws {
        let path=try script("printf '%s\\n' '{\"event\":\"progress\",\"phase\":\"Reading files\",\"current\":0,\"total\":3}' '{\"event\":\"progress\",\"phase\":\"Analyzing photos\",\"current\":1,\"total\":3}' >&2\nprintf 'complete\\n'\n")
        defer { try? FileManager.default.removeItem(at:path) }
        let events=ProgressEventBox()
        let output=try await EngineRunner(executableURL:path).run([],onProgress:{events.append($0)})
        XCTAssertEqual(output,"complete\n"); XCTAssertEqual(events.events.map(\.current),[0,1]); XCTAssertEqual(events.events.map(\.total),[3,3])
    }
    func testEngineRunnerDrainsLargeOutputWhileTheChildRuns() async throws {
        let path=try script("/usr/bin/yes x | /usr/bin/head -c 262144\nprintf '%s\\n' '{\"event\":\"progress\",\"phase\":\"Reading files\",\"current\":1,\"total\":1}' >&2\n")
        defer { try? FileManager.default.removeItem(at:path) }
        let runner=EngineRunner(executableURL:path),events=ProgressEventBox()
        let watchdog=Task { try? await Task.sleep(for:.seconds(3)); runner.cancel() }; defer { watchdog.cancel() }
        let output=try await runner.run([],onProgress:{events.append($0)})
        XCTAssertEqual(output.utf8.count,262144); XCTAssertEqual(events.events.map(\.current),[1])
    }
    func testEngineRunnerDrainsLargeErrorOutputBeforeFailure() async throws {
        let path=try script("/usr/bin/yes e | /usr/bin/head -c 262144 >&2\nexit 7\n")
        defer { try? FileManager.default.removeItem(at:path) }
        let runner=EngineRunner(executableURL:path)
        let watchdog=Task { try? await Task.sleep(for:.seconds(3)); runner.cancel() }; defer { watchdog.cancel() }
        do { _ = try await runner.run([]); XCTFail("The child failed") }
        catch { XCTAssertGreaterThan(error.localizedDescription.utf8.count,200000) }
    }
    func testEngineRunnerReportsPipeHeldOpenAfterParentExits() async throws {
        let path=try script("/bin/sleep 5 &\nprintf 'parent complete\\n'\nexit 0\n")
        defer { try? FileManager.default.removeItem(at:path) }
        let started=Date()
        do { _ = try await EngineRunner(executableURL:path).run([]); XCTFail("Unclosed pipe is not completion") }
        catch { XCTAssertTrue(error.localizedDescription.contains(AppL10n.message("p63d827243607"))); XCTAssertLessThan(Date().timeIntervalSince(started),3.5) }
    }
    func testEngineRunnerPausesResumesAndCancelsChildProcess() async throws {
        let counter=FileManager.default.temporaryDirectory.appendingPathComponent("pm-count-\(UUID())")
        let path=try script("while :; do printf x >> '\(counter.path)'; /bin/sleep 0.03; done\n")
        let runner=EngineRunner(executableURL:path)
        defer { runner.cancel(); try? FileManager.default.removeItem(at:counter); try? FileManager.default.removeItem(at:path) }
        let operation=Task { try await runner.run([]) },deadline=Date().addingTimeInterval(3)
        func count() -> Int { ((try? FileManager.default.attributesOfItem(atPath:counter.path)[.size]) as? NSNumber)?.intValue ?? 0 }
        while count() < 5,Date() < deadline { try await Task.sleep(for:.milliseconds(20)) }
        XCTAssertGreaterThanOrEqual(count(),5); XCTAssertTrue(runner.pause())
        try await Task.sleep(for:.milliseconds(100)); let paused=count()
        try await Task.sleep(for:.milliseconds(150)); XCTAssertEqual(count(),paused)
        XCTAssertTrue(runner.resume()); try await Task.sleep(for:.milliseconds(150)); XCTAssertGreaterThan(count(),paused)
        runner.cancel(); do { _ = try await operation.value; XCTFail("Cancelled process succeeded") } catch { }
    }
    func testSupportDirectoryIsPrivateAndRejectsSymlink() throws {
        let base=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:base) }
        let support=try LocalPaths.supportDirectory(applicationSupport:base)
        let attributes=try FileManager.default.attributesOfItem(atPath:support.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue,0o700)
        try FileManager.default.removeItem(at:support)
        let target=base.appendingPathComponent("target"); try FileManager.default.createDirectory(at:target,withIntermediateDirectories:true)
        try FileManager.default.setAttributes([.posixPermissions:0o755],ofItemAtPath:target.path)
        try FileManager.default.createSymbolicLink(at:support,withDestinationURL:target)
        XCTAssertThrowsError(try LocalPaths.supportDirectory(applicationSupport:base))
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath:target.path)[.posixPermissions] as? NSNumber)?.intValue,0o755)
    }
}

final class DirectoryBookmarkStoreTests:XCTestCase {
    func testDirectoryBookmarkSurvivesRenameAndStoreRecreation() throws {
        let base=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:base) }
        try FileManager.default.createDirectory(at:base,withIntermediateDirectories:true)
        let original=base.appendingPathComponent("old"),renamed=base.appendingPathComponent("renamed")
        try FileManager.default.createDirectory(at:original,withIntermediateDirectories:true)
        let suite="PhotoMaster.bookmark.\(UUID())",defaults=try XCTUnwrap(UserDefaults(suiteName:suite))
        defer { defaults.removePersistentDomain(forName:suite) }
        try DirectoryBookmarkStore(defaults:defaults).save(original,for:"test")
        XCTAssertEqual(DirectoryBookmarkStore(defaults:defaults).resolve("test")?.path,original.path)
        try FileManager.default.moveItem(at:original,to:renamed)
        XCTAssertEqual(DirectoryBookmarkStore(defaults:defaults).resolve("test")?.path,renamed.path)
        try FileManager.default.removeItem(at:renamed)
        let store=DirectoryBookmarkStore(defaults:defaults)
        XCTAssertNil(store.resolve("test")); XCTAssertTrue(store.contains("test"))
    }
}
