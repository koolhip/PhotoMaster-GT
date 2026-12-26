import PhotoMasterLocalization
import Foundation
import ImageIO

struct ComparisonPreviewRequest:Sendable, Hashable {
    let sessionID:UUID
    let root:URL
    let rootIdentity:OrganizationRootID
    let file:OrganizationFile
    let helper:URL
    struct Key:Hashable,Sendable {
        let session:UUID
        let root:String
        let rootDevice:Int32
        let rootInode:UInt64
        let file:OrganizationFile
        let renderer:String
    }
    // The preview store resolves the renderer stamp on its actor. A SwiftUI
    // task identity uses the immutable request without hitting the filesystem.
    var key:Key {
        let stamp=(try? helper.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate)?.timeIntervalSince1970 ?? 0
        return .init(session:sessionID,root:root.path,rootDevice:rootIdentity.device,rootInode:rootIdentity.inode,file:file,
                     renderer:"png512-v2:\(helper.path):\(stamp):\(ProcessInfo.processInfo.operatingSystemVersionString)")
    }
}
struct ComparisonPreviewPayload:Sendable { let data:Data; let cost:Int }

/// One bounded queue for current previews. Slots include cancellation/child exit.
actor ComparisonPreviewStore {
    static let shared=ComparisonPreviewStore()
    typealias Renderer=@Sendable (ComparisonPreviewRequest) async throws -> ComparisonPreviewPayload
    struct Statistics:Sendable { let cached:Int;let cost:Int;let queued:Int;let running:Int;let peakRunning:Int }
    private struct Cached { let payload:ComparisonPreviewPayload;var access:UInt64 }
    private struct Flight {
        let id:UUID
        let request:ComparisonPreviewRequest
        let key:ComparisonPreviewRequest.Key
        let recorder:OrganizationPerformanceRecorder
        var subscribers:[UUID:CheckedContinuation<Data,Error>]
        var job:Task<Void,Never>?
        var running=false
    }
    private let render:Renderer
    private let maximumCount:Int
    private let maximumCost:Int
    private var cache:[ComparisonPreviewRequest.Key:Cached]=[:]
    private var totalCost=0,tick:UInt64=0
    private var flights:[UUID:Flight]=[:]
    private var byKey:[ComparisonPreviewRequest.Key:UUID]=[:]
    private var subscriptions:[UUID:UUID]=[:]
    private var queue:[UUID]=[]
    private var running=0,peakRunning=0
    init(maximumCount:Int=32,maximumCost:Int=64*1024*1024,render:@escaping Renderer=ComparisonPreviewStore.render) {
        self.maximumCount=maximumCount;self.maximumCost=maximumCost;self.render=render
    }
    func statistics()->Statistics { .init(cached:cache.count,cost:totalCost,queued:queue.count,running:running,peakRunning:peakRunning) }
    func data(for request:ComparisonPreviewRequest) async throws -> Data {
        _=ComparisonPreviewMemoryPressure.shared
        let subscriber=UUID(),key=request.key,recorder=OrganizationPerformance.recorder
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled { continuation.resume(throwing:CancellationError());return }
                if let id=byKey[key],var flight=flights[id] {
                    flight.subscribers[subscriber]=continuation;flights[id]=flight;subscriptions[subscriber]=id
                    recorder.record("preview.shared")
                } else {
                    let id=UUID()
                    flights[id]=Flight(id:id,request:request,key:key,recorder:recorder,subscribers:[subscriber:continuation])
                    byKey[key]=id;subscriptions[subscriber]=id;queue.append(id)
                }
                startAvailable()
            }
        } onCancel: { Task { await self.cancel(subscriber) } }
    }
    private func cancel(_ subscriber:UUID) {
        guard let id=subscriptions.removeValue(forKey:subscriber),var flight=flights[id],let continuation=flight.subscribers.removeValue(forKey:subscriber) else { return }
        continuation.resume(throwing:CancellationError())
        if flight.subscribers.isEmpty {
            if byKey[flight.key] == id { byKey.removeValue(forKey:flight.key) }
            if flight.running {
                flight.job?.cancel();flights[id]=flight
            } else {
                queue.removeAll { $0 == id };flights.removeValue(forKey:id)
                flight.recorder.record("preview.cancel.queued")
            }
        } else { flights[id]=flight }
    }
    private func startAvailable() {
        while running < 2,!queue.isEmpty {
            let id=queue.removeFirst()
            guard var flight=flights[id],!flight.subscribers.isEmpty else { continue }
            running+=1;peakRunning=max(peakRunning,running);flight.running=true
            let request=flight.request,key=flight.key,renderer=render,recorder=flight.recorder
            tick+=1
            let cached=cache[key]?.payload
            if var item=cache[key] { item.access=tick;cache[key]=item }
            flight.job=Task {
                let started=ProcessInfo.processInfo.systemUptime
                let result:Result<ComparisonPreviewPayload,Error>
                do {
                    let payload=try await OrganizationPerformance.$recorder.withValue(recorder) {
                        try await Self.verify(request,hash:cached != nil)
                        try Task.checkCancellation()
                        let payload:ComparisonPreviewPayload
                        if let cached { recorder.record("preview.cache.hit");payload=cached }
                        else {
                            let decode=ProcessInfo.processInfo.systemUptime
                            payload=try await renderer(request)
                            recorder.record("preview.decode",seconds:ProcessInfo.processInfo.systemUptime-decode,force:true)
                            try await Self.verify(request,hash:false)
                        }
                        try Task.checkCancellation()
                        return payload
                    }
                    result = .success(payload)
                } catch { result = .failure(error) }
                finish(id,result:result)
                recorder.record("preview.total",seconds:ProcessInfo.processInfo.systemUptime-started,force:true)
            }
            flights[id]=flight
        }
    }
    private func finish(_ id:UUID,result:Result<ComparisonPreviewPayload,Error>) {
        guard let flight=flights.removeValue(forKey:id) else { return }
        if byKey[flight.key] == id { byKey.removeValue(forKey:flight.key) }
        running-=1
        switch result {
        case .success(let payload):
            if !flight.subscribers.isEmpty { insert(payload,key:flight.key) }
            for (subscriber,continuation) in flight.subscribers { subscriptions.removeValue(forKey:subscriber);continuation.resume(returning:payload.data) }
        case .failure(let error):
            removeCached(flight.key)
            for (subscriber,continuation) in flight.subscribers { subscriptions.removeValue(forKey:subscriber);continuation.resume(throwing:error) }
            flight.recorder.record("preview.failure",error:true)
        }
        startAvailable()
    }
    private func insert(_ payload:ComparisonPreviewPayload,key:ComparisonPreviewRequest.Key) {
        guard payload.cost >= 0,payload.cost <= maximumCost,maximumCount > 0 else { return }
        removeCached(key);tick+=1;cache[key]=Cached(payload:payload,access:tick);totalCost+=payload.cost
        while cache.count > maximumCount || totalCost > maximumCost {
            guard let oldest=cache.min(by:{ $0.value.access < $1.value.access })?.key else { break }
            removeCached(oldest)
        }
    }
    private func removeCached(_ key:ComparisonPreviewRequest.Key) { if let old=cache.removeValue(forKey:key) { totalCost-=old.payload.cost } }
    func clearCache() { cache.removeAll();totalCost=0 }
    func removeSession(_ session:UUID) {
        for key in Array(cache.keys) where key.session == session { removeCached(key) }
        let subscribers=flights.values.filter { $0.key.session == session }.flatMap { $0.subscribers.keys }
        for id in subscribers { cancel(id) }
    }
    private static func verify(_ request:ComparisonPreviewRequest,hash:Bool) async throws {
        let recorder=OrganizationPerformance.recorder
        let job=Task.detached(priority:.userInitiated) {
            try OrganizationPerformance.$recorder.withValue(recorder) {
                try OrganizationPerformance.measure("preview.verify") {
                    try Task.checkCancellation()
                    let access=request.root.startAccessingSecurityScopedResource()
                    defer { if access { request.root.stopAccessingSecurityScopedResource() } }
                    let root=try OrganizationRoot(request.root)
                    guard root.identity == request.rootIdentity else { throw OrganizationError.message(AppL10n.text("p95ebd2f8fcda", source: "미리보기 폴더가 바뀌었습니다. 다시 검사하세요.")) }
                    if hash { try root.verify(request.file) }
                    else if try !root.matchesMetadata(request.file) { throw OrganizationError.message(AppL10n.text("p73c9707f9f64", source: "사진이 바뀌었습니다. 다시 검사하세요.")) }
                }
            }
        }
        try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
    }
    static func render(_ request:ComparisonPreviewRequest) async throws -> ComparisonPreviewPayload {
        try await render(request,engine:EngineRunner())
    }
    static func render(_ request:ComparisonPreviewRequest,engine:EngineRunner) async throws -> ComparisonPreviewPayload {
        try Task.checkCancellation()
        let access=request.root.startAccessingSecurityScopedResource()
        let output=FileManager.default.temporaryDirectory.appendingPathComponent("photo-comparison-\(UUID()).png")
        defer { if access { request.root.stopAccessingSecurityScopedResource() };try? FileManager.default.removeItem(at:output) }
        _=try await withTaskCancellationHandler {
            try await engine.run(EngineArguments.renderPreview(source:request.root.appendingPathComponent(request.file.path),helper:request.helper,output:output))
        } onCancel: { engine.cancel() }
        try Task.checkCancellation()
        let data=try Data(contentsOf:output)
        guard data.count <= 8*1024*1024,data.starts(with:[0x89,0x50,0x4e,0x47,0x0d,0x0a,0x1a,0x0a]),
              let source=CGImageSourceCreateWithData(data as CFData,nil),
              let properties=CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any],
              let width=(properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height=(properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0,height > 0,width <= 512,height <= 512 else { throw OrganizationError.message(AppL10n.text("p9ae360e66700", source: "미리보기를 확인할 수 없습니다.")) }
        return .init(data:data,cost:data.count+width*height*4)
    }
}

/// Clear cached payloads under pressure without opening or decoding new photos.
private final class ComparisonPreviewMemoryPressure: @unchecked Sendable {
    static let shared=ComparisonPreviewMemoryPressure()
    private let source:DispatchSourceMemoryPressure
    private init() {
        source=DispatchSource.makeMemoryPressureSource(eventMask:[.warning,.critical],queue:.global(qos:.utility))
        source.setEventHandler { Task { await ComparisonPreviewStore.shared.clearCache() } }
        source.resume()
    }
}
