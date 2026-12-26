import PhotoMasterLocalization
import Foundation
import Photos

public enum ExportError: Error, LocalizedError, Equatable {
    case incomplete
    case cancelled
    case capacityUnavailable
    case insufficientSpace(required: UInt64, available: UInt64)
    case resourceTooLarge

    public var errorDescription: String? {
        switch self {
        case .incomplete: AppL10n.text("pa48386f046d0", source: "사진 원본 리소스를 완전히 내보내지 못했습니다.")
        case .cancelled: AppL10n.text("pce2ed1e16d0e", source: "사진 내보내기를 취소했습니다.")
        case .capacityUnavailable: AppL10n.text("p2608f74f8258", source: "기기의 남은 저장 공간을 확인할 수 없습니다.")
        case let .insufficientSpace(required, available):
            AppL10n.text("p32e5fb4bf26c", source: "사진을 계속 저장할 공간이 부족합니다. 이번 데이터 \(required)바이트, 남은 공간 \(available)바이트입니다.")
        case .resourceTooLarge: AppL10n.text("p2a0efa27e195", source: "사진 리소스가 미리보기 크기 제한을 초과했습니다.")
        }
    }
}

struct ResourceRequestCancellationState {
    private(set) var cancelled = false
    private(set) var requestID: PHAssetResourceDataRequestID?

    mutating func install(_ requestID: PHAssetResourceDataRequestID) -> Bool {
        guard !cancelled else { return true }
        self.requestID = requestID
        return false
    }

    mutating func cancel() -> PHAssetResourceDataRequestID? {
        guard !cancelled else { return nil }
        cancelled = true
        defer { requestID = nil }
        return requestID
    }
}

final class ResourceRequestCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private let manager: PHAssetResourceManager
    private var state = ResourceRequestCancellationState()

    init(manager: PHAssetResourceManager) {
        self.manager = manager
    }

    func install(_ requestID: PHAssetResourceDataRequestID) {
        lock.lock()
        let cancelImmediately = state.install(requestID)
        lock.unlock()
        if cancelImmediately { manager.cancelDataRequest(requestID) }
    }

    func cancel() {
        lock.lock()
        let requestID = state.cancel()
        lock.unlock()
        if let requestID { manager.cancelDataRequest(requestID) }
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return state.cancelled
    }
}

/// Exports one native resource without decoding or changing the Photos library.
/// Call from a worker task; returned files still require Rust hash/readback and Manifest commit.
public enum ResourceExporter {
    static func requireAvailableSpace(required: UInt64, available: UInt64) throws {
        guard required <= available else {
            throw ExportError.insufficientSpace(required: required, available: available)
        }
    }

    static func requirePreviewByteLimit(current: UInt64, chunk: UInt64,
                                        maximum: UInt64) throws -> UInt64 {
        let (next, overflow) = current.addingReportingOverflow(chunk)
        guard !overflow, next <= maximum else { throw ExportError.resourceTooLarge }
        return next
    }

    public static func export(
        _ resource: PHAssetResource,
        to destination: URL,
        allowNetwork: Bool,
        maximumByteCount: UInt64? = nil,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws {
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = allowNetwork
        options.progressHandler = progress
        let manager = PHAssetResourceManager.default()
        let cancellation = ResourceRequestCancellation(manager: manager)
        let parent = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let temporary = parent.appendingPathComponent(UUID().uuidString + ".partial")
        guard FileManager.default.createFile(atPath: temporary.path, contents: nil,
                                             attributes: [.posixPermissions: 0o600]) else {
            throw ExportError.incomplete
        }
        // Install cleanup before opening the handle: opening can fail too.
        defer { try? FileManager.default.removeItem(at: temporary) }
        let handle = try FileHandle(forWritingTo: temporary)
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    let lock = NSLock()
                    var writeError: Error?
                    var receivedByteCount: UInt64 = 0
                    let requestID = manager.requestData(for: resource, options: options) { data in
                        lock.lock()
                        guard writeError == nil else {
                            lock.unlock()
                            return
                        }
                        do {
                            let attributes = try FileManager.default.attributesOfFileSystem(forPath: parent.path)
                            guard let available = (attributes[.systemFreeSize] as? NSNumber)?.uint64Value else {
                                throw ExportError.capacityUnavailable
                            }
                            let chunkSize = UInt64(data.count)
                            let nextByteCount = try requirePreviewByteLimit(
                                current: receivedByteCount, chunk: chunkSize,
                                maximum: maximumByteCount ?? UInt64.max)
                            try requireAvailableSpace(required: chunkSize, available: available)
                            try handle.write(contentsOf: data)
                            receivedByteCount = nextByteCount
                            lock.unlock()
                        } catch {
                            writeError = error
                            lock.unlock()
                            cancellation.cancel()
                        }
                    } completionHandler: { error in
                        lock.lock()
                        let writeError = writeError
                        lock.unlock()
                        if let writeError {
                            continuation.resume(throwing: writeError)
                        } else if cancellation.isCancelled {
                            continuation.resume(throwing: CancellationError())
                        } else if let error {
                            continuation.resume(throwing: error)
                        } else {
                            continuation.resume()
                        }
                    }
                    cancellation.install(requestID)
                }
            } onCancel: {
                cancellation.cancel()
            }
            try Task.checkCancellation()
            try handle.synchronize()
            try handle.close()
            guard !FileManager.default.fileExists(atPath: destination.path) else {
                throw ExportError.incomplete
            }
            try FileManager.default.moveItem(at: temporary, to: destination)
        } catch {
            try? handle.close()
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }
}
