import CryptoKit
import Foundation
import Photos

public struct PhotoKitResourceDigest: Equatable, Sendable {
    public let sha256: String
    public let bytes: UInt64
}

/// PhotoKit delivers chunks; never retain or export the entire original.
final class ResourceDigestAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var hash = SHA256()
    private var bytes: UInt64 = 0
    private var inspectionPassed = true
    func append(_ data: Data, inspect: (@Sendable (Data) -> Bool)? = nil) -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        if let inspect, !inspect(data) { inspectionPassed = false }
        hash.update(data: data); bytes += UInt64(data.count)
        return bytes
    }
    var inspectedSuccessfully: Bool { lock.lock(); defer { lock.unlock() }; return inspectionPassed }
    func finish() -> PhotoKitResourceDigest {
        lock.lock(); defer { lock.unlock() }
        return .init(sha256: hash.finalize().map { String(format: "%02x", $0) }.joined(), bytes: bytes)
    }
}

public enum PhotoKitResourceHasher {
    public static func digest(_ resource: PHAssetResource, allowNetwork: Bool,
                              progress: @escaping @Sendable (UInt64) -> Void = { _ in },
                              inspect: (@Sendable (Data) -> Bool)? = nil) async throws -> PhotoKitResourceDigest {
        try Task.checkCancellation()
        let manager = PHAssetResourceManager.default()
        let cancellation = ResourceRequestCancellation(manager: manager)
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = allowNetwork
        let accumulator = ResourceDigestAccumulator()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let request = manager.requestData(for: resource, options: options) { data in
                    guard !cancellation.isCancelled else { return }
                    progress(accumulator.append(data, inspect: inspect))
                } completionHandler: { error in
                    if cancellation.isCancelled { continuation.resume(throwing: CancellationError()) }
                    else if let error { continuation.resume(throwing: error) }
                    else { continuation.resume() }
                }
                cancellation.install(request)
            }
        } onCancel: { cancellation.cancel() }
        try Task.checkCancellation()
        let value = accumulator.finish()
        guard value.bytes > 0, accumulator.inspectedSuccessfully else { throw ExportError.incomplete }
        return value
    }
}
