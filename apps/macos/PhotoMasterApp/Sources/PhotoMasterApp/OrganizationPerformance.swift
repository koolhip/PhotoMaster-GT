import Foundation

/// Optional aggregate development evidence. No paths or image payloads are logged.
final class OrganizationPerformanceRecorder: @unchecked Sendable {
    struct Metric: Codable, Sendable {
        var count=0
        var bytes:Int64=0
        var seconds:Double=0
        var errors=0
        var items=0
    }
    let enabled:Bool
    private let lock=NSLock()
    private var metrics:[String:Metric]=[:]
    private var lastFlush:TimeInterval = -.infinity
    private let output:URL?
    private let identity=UUID().uuidString
    init(enabled:Bool,output:URL?=nil) { self.enabled=enabled; self.output=output }
    func record(_ name:String,seconds:Double=0,bytes:Int64=0,error:Bool=false,items:Int=0,force:Bool=false) {
        guard enabled else { return }
        lock.lock(); defer { lock.unlock() }
        var value=metrics[name] ?? Metric()
        value.count+=1; value.items+=items; value.bytes+=bytes; value.seconds+=seconds; if error { value.errors+=1 }
        metrics[name]=value
        let now=ProcessInfo.processInfo.systemUptime
        guard let output, force || now-lastFlush >= 1 else { return }
        lastFlush=now
        struct Event:Codable { let recorder:String; let pid:Int32; let uptime:Double; let metrics:[String:Metric] }
        guard let data=try? JSONEncoder().encode(Event(recorder:identity,pid:ProcessInfo.processInfo.processIdentifier,uptime:now,metrics:metrics)) else { return }
        if !FileManager.default.fileExists(atPath:output.path) { _=FileManager.default.createFile(atPath:output.path,contents:nil,attributes:[.posixPermissions:0o600]) }
        if let file=try? FileHandle(forWritingTo:output) { defer { try? file.close() }; do { try file.seekToEnd(); try file.write(contentsOf:data+Data([10])) } catch {} }
    }
    func snapshot() -> [String:Metric] { lock.lock(); defer { lock.unlock() }; return metrics }
}

enum OrganizationPerformance {
    @TaskLocal static var recorder:OrganizationPerformanceRecorder = {
        let path=ProcessInfo.processInfo.environment["PM_PERFORMANCE_LOG"] ?? Bundle.main.object(forInfoDictionaryKey:"PMPerformanceLog") as? String
        return OrganizationPerformanceRecorder(enabled:path != nil,output:path.map { URL(fileURLWithPath:$0) })
    }()
    @TaskLocal static var readPhase="hash"
    static func measure<T>(_ name:String,_ work:()throws->T) rethrows -> T {
        guard recorder.enabled else { return try work() }
        let start=ProcessInfo.processInfo.systemUptime
        do { let value=try work(); recorder.record(name,seconds:ProcessInfo.processInfo.systemUptime-start,force:true); return value }
        catch { recorder.record(name,seconds:ProcessInfo.processInfo.systemUptime-start,error:true,force:true); throw error }
    }
}
