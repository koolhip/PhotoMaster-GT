import PhotoMasterLocalization
import Darwin
import Foundation

enum EngineArguments {
    static func renderPreview(source:URL,helper:URL,output:URL) -> [String] {
        ["render-preview","--source",source.path,"--helper",helper.path,"--output",output.path]
    }
}

struct EngineProgress: Decodable, Sendable {
    let event: String
    let phase: String
    let current: Int
    let total: Int
    let partsCurrent: Int?
    let partsTotal: Int?
    enum CodingKeys: String, CodingKey {
        case event, phase, current, total
        case partsCurrent = "parts_current"
        case partsTotal = "parts_total"
    }
    var localizedPhase: String {
        switch phase {
        case "Reading files": AppL10n.text("p4230d4f655fc", source: "파일 읽기")
        case "Analyzing photos": AppL10n.text("pef392c3d76b2", source: "사진 분석")
        case "Checking candidates": AppL10n.text("pc3bf6a28c36d", source: "후보 확인")
        case "Revalidating comparison": AppL10n.text("p731fffd27d28", source: "파일 변경 재확인")
        default: AppL10n.text("p0eb58787f8d6", source: "작업 진행 중")
        }
    }
    var localizedProgressUnit: String { AppL10n.text("pa57ab05712bf", source: "개") }
}

final class EngineProgressDecoder: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = Data()
    private var errorOutput = Data()
    private var oversized = false
    private let maximumDiagnosticBytes = 1024 * 1024
    func append(_ data: Data) -> [EngineProgress] {
        lock.lock(); defer { lock.unlock() }
        guard !oversized else { return [] }
        guard data.count <= maximumDiagnosticBytes, pending.count <= maximumDiagnosticBytes - data.count else {
            oversized=true; pending.removeAll(); errorOutput.removeAll(); return []
        }
        pending.append(data)
        var events: [EngineProgress] = []
        while let newline=pending.firstIndex(of:0x0a) {
            let line=Data(pending[..<newline]); pending.removeSubrange(...newline)
            if let event=try? JSONDecoder().decode(EngineProgress.self,from:line),event.event == "progress" { events.append(event) }
            else {
                guard line.count < maximumDiagnosticBytes,errorOutput.count <= maximumDiagnosticBytes-line.count-1 else {
                    oversized=true; errorOutput.removeAll(); return events
                }
                errorOutput.append(line); errorOutput.append(0x0a)
            }
        }
        return events
    }
    func finish() -> String {
        lock.lock(); defer { lock.unlock() }
        if oversized { return AppL10n.text("p4c8389942a6c", source: "엔진 진단 출력이 너무 큽니다.") }
        if !pending.isEmpty {
            if errorOutput.count > maximumDiagnosticBytes-pending.count { return AppL10n.text("p4c8389942a6c", source: "엔진 진단 출력이 너무 큽니다.") }
            errorOutput.append(pending); pending.removeAll()
        }
        return String(decoding:errorOutput,as:UTF8.self).trimmingCharacters(in:.whitespacesAndNewlines)
    }
}

final class EngineOutputBuffer: @unchecked Sendable {
    private let lock=NSLock()
    private var bytes=Data()
    private var oversized=false
    private let limit:Int
    init(limit:Int) { self.limit=limit }
    func append(_ chunk:Data) {
        lock.lock(); defer { lock.unlock() }
        guard !oversized else { return }
        guard chunk.count <= limit,bytes.count <= limit-chunk.count else { oversized=true; bytes.removeAll(); return }
        bytes.append(chunk)
    }
    func result() -> (Data,Bool) { lock.lock(); defer { lock.unlock() }; return (bytes,oversized) }
}

final class EnginePipeExitState: @unchecked Sendable {
    private let lock=NSLock()
    private var exitedAt:TimeInterval?
    private var incomplete=false
    func markExited() { lock.lock(); exitedAt=ProcessInfo.processInfo.systemUptime; lock.unlock() }
    func shouldStop(lastActivity:TimeInterval) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let exitedAt else { return false }
        let now=ProcessInfo.processInfo.systemUptime
        return now-max(exitedAt,lastActivity) >= 1.5 || now-exitedAt >= 5
    }
    func markIncomplete() { lock.lock(); incomplete=true; lock.unlock() }
    var isIncomplete:Bool { lock.lock(); defer { lock.unlock() }; return incomplete }
}

final class EngineRunner: @unchecked Sendable {
    private let executable:URL
    private let lock=NSLock()
    private var current:Process?
    private var cancelled=false
    private var paused=false
    init() throws {
        let resources=Bundle.main.resourceURL?.appendingPathComponent("bin/pm-compare")
        let beside=Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("pm-compare")
        guard let candidate=[resources,beside].compactMap({$0}).first(where:{FileManager.default.isExecutableFile(atPath:$0.path)}) else { throw EngineError.unavailable }
        executable=candidate
    }
    init(executableURL:URL) { executable=executableURL }
    private static func drain(_ handle:FileHandle,exitState:EnginePipeExitState,onData:(Data)->Void) -> Bool {
        let descriptor=handle.fileDescriptor,flags=fcntl(handle.fileDescriptor,F_GETFL)
        guard flags >= 0,fcntl(descriptor,F_SETFL,flags|O_NONBLOCK) >= 0 else { return false }
        var interest=pollfd(fd:descriptor,events:Int16(POLLIN|POLLHUP),revents:0)
        var buffer=[UInt8](repeating:0,count:64*1024),lastActivity=ProcessInfo.processInfo.systemUptime
        while true {
            if exitState.shouldStop(lastActivity:lastActivity) { return false }
            interest.revents=0
            let ready=Darwin.poll(&interest,1,200)
            if ready == 0 { continue }
            if ready < 0 { if errno == EINTR { continue }; return false }
            if interest.revents & Int16(POLLNVAL) != 0 { return false }
            let count=buffer.withUnsafeMutableBytes { Darwin.read(descriptor,$0.baseAddress,$0.count) }
            if count == 0 { return true }
            if count < 0 { if errno == EINTR || errno == EAGAIN { continue }; return false }
            lastActivity=ProcessInfo.processInfo.systemUptime; onData(Data(buffer.prefix(count)))
        }
    }
    func runRecords(_ arguments:[String],onRecord:@escaping @Sendable (Data)throws->Void) async throws {
        try await withTaskCancellationHandler { _ = try await run(arguments,onRecord:onRecord) } onCancel:{self.cancel()}
    }
    func finishRecords<T>(_ commit:()throws->T) throws -> T {
        lock.lock(); defer { lock.unlock() }
        guard !cancelled else { throw CancellationError() }; return try commit()
    }
    func run(_ arguments:[String],environment:[String:String]?=nil,onProgress:(@Sendable (EngineProgress)->Void)?=nil,
             onRecord:(@Sendable (Data)throws->Void)?=nil) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            let process=Process(); process.executableURL=executable; process.arguments=arguments
            if let environment { process.environment=environment }
            let output=Pipe(),errors=Pipe(); process.standardOutput=output; process.standardError=errors
            let progressDecoder=EngineProgressDecoder(),stdoutBuffer=EngineOutputBuffer(limit:64*1024*1024)
            let recordStream=onRecord.map { EngineRecordStream(consume:$0) },stderrBuffer=EngineOutputBuffer(limit:1024*1024)
            let readers=DispatchGroup(),pipeExit=EnginePipeExitState(); readers.enter(); readers.enter()
            process.terminationHandler = { [self] finished in
                pipeExit.markExited(); readers.wait()
                let (stdout,stdoutOversized)=stdoutBuffer.result(),(stderrBytes,stderrOversized)=stderrBuffer.result()
                let stderr=onProgress == nil ? (stderrOversized ? AppL10n.text("p4c8389942a6c", source: "엔진 진단 출력이 너무 큽니다.") : String(decoding:stderrBytes,as:UTF8.self)) : progressDecoder.finish()
                lock.lock(); current=nil; paused=false; let wasCancelled=cancelled; lock.unlock()
                let recordFailure:Error?=recordStream.flatMap { do { try $0.finish(); return nil } catch { return error } }
                if wasCancelled && recordStream != nil { continuation.resume(throwing:CancellationError()) }
                else if let recordFailure { continuation.resume(throwing:recordFailure) }
                else if pipeExit.isIncomplete { continuation.resume(throwing:EngineError.failed(AppL10n.text("p63d827243607", source: "엔진 출력 파이프가 작업 종료 뒤에도 닫히지 않았습니다. 작업 상태를 다시 확인하세요."))) }
                else if finished.terminationStatus == 0 {
                    if stdoutOversized { continuation.resume(throwing:EngineError.failed(AppL10n.text("p9e476aef1161", source: "엔진 결과 출력이 너무 큽니다."))) }
                    else { continuation.resume(returning:String(decoding:stdout,as:UTF8.self)) }
                } else {
                    let text=stderr.trimmingCharacters(in:.whitespacesAndNewlines)
                    continuation.resume(throwing:EngineError.failed(text.isEmpty ? AppL10n.text("p746e496a5f8e", source: "작업을 완료하지 못했습니다.") : text))
                }
            }
            lock.lock(); let alreadyCancelled=cancelled; if !alreadyCancelled { current=process }; lock.unlock()
            if alreadyCancelled { continuation.resume(throwing:CancellationError()); return }
            do {
                try process.run(); try? output.fileHandleForWriting.close(); try? errors.fileHandleForWriting.close()
                DispatchQueue.global(qos:.utility).async {
                    defer { readers.leave() }
                    if !Self.drain(output.fileHandleForReading,exitState:pipeExit,onData:{ chunk in
                        if let recordStream { if !recordStream.append(chunk),process.isRunning { process.terminate() } }
                        else { stdoutBuffer.append(chunk) }
                    }) { pipeExit.markIncomplete() }
                }
                DispatchQueue.global(qos:.utility).async {
                    defer { readers.leave() }
                    if !Self.drain(errors.fileHandleForReading,exitState:pipeExit,onData:{ chunk in
                        if let onProgress { for event in progressDecoder.append(chunk) { onProgress(event) } }
                        else { stderrBuffer.append(chunk) }
                    }) { pipeExit.markIncomplete() }
                }
                lock.lock(); let stopAfterLaunch=cancelled,pauseAfterLaunch=paused; lock.unlock()
                if process.isRunning {
                    if stopAfterLaunch { process.terminate() }
                    else if pauseAfterLaunch { _ = kill(process.processIdentifier,SIGSTOP) }
                }
            } catch {
                readers.leave(); readers.leave(); lock.lock(); current=nil; lock.unlock(); continuation.resume(throwing:error)
            }
        }
    }
    @discardableResult func pause() -> Bool {
        lock.lock(); guard !cancelled else { lock.unlock(); return false }
        paused=true; let process=current; lock.unlock()
        guard let process else { return false }; guard process.isRunning else { return true }
        return kill(process.processIdentifier,SIGSTOP) == 0
    }
    @discardableResult func resume() -> Bool {
        lock.lock(); paused=false; let process=current; lock.unlock()
        guard let process,process.isRunning else { return true }; return kill(process.processIdentifier,SIGCONT) == 0
    }
    func cancel() {
        lock.lock(); cancelled=true; paused=false; let process=current; lock.unlock()
        guard let process,process.isRunning else { return }
        _ = kill(process.processIdentifier,SIGCONT); process.terminate()
    }
}

enum LocalPaths {
    static func supportDirectory(applicationSupport:URL?=nil) throws -> URL {
        let base:URL
        if let applicationSupport { base=applicationSupport }
        else { base=try FileManager.default.url(for:.applicationSupportDirectory,in:.userDomainMask,appropriateFor:nil,create:true) }
        let directory=base.appendingPathComponent("PhotoMaster",isDirectory:true)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        let descriptor=open(directory.path,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC)
        guard descriptor >= 0 else { throw EngineError.failed(AppL10n.text("p02ea84e2bc8f", source: "로컬 저장 위치가 안전한 폴더가 아닙니다.")) }
        defer { close(descriptor) }
        var info=stat()
        guard fstat(descriptor,&info) == 0,(info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR),info.st_uid == getuid(),fchmod(descriptor,mode_t(0o700)) == 0 else {
            throw EngineError.failed(AppL10n.text("p84477e4090de", source: "로컬 저장 위치를 소유자 전용으로 보호하지 못했습니다."))
        }
        return directory
    }
}
