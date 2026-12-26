import PhotoMasterLocalization
import Foundation

/// Bounded JSONL framing. A failed consumer stops receiving records while the
/// pipe can still be drained. Chunk boundaries may split a UTF-8 code point.
final class EngineRecordStream: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private let consume: @Sendable (Data) throws -> Void
    private var pending = Data()
    private var failure: Error?

    init(limit: Int = 64 * 1024 * 1024, consume: @escaping @Sendable (Data) throws -> Void) {
        self.limit = limit
        self.consume = consume
    }

    func append(_ chunk: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard failure == nil else { return false }
        do {
            var start = chunk.startIndex
            while let end = chunk[start...].firstIndex(of: 10) {
                guard end - start <= limit - pending.count else { throw EngineError.failed(AppL10n.text("pc4680170f737", source: "사진 정보 한 기록이 지원 크기를 넘습니다.")) }
                pending.append(chunk[start..<end])
                guard !pending.isEmpty else { throw EngineError.failed(AppL10n.text("pa4ed1c493afb", source: "사진 정보에 빈 기록이 있습니다.")) }
                try consume(pending)
                pending.removeAll(keepingCapacity: true)
                start = chunk.index(after: end)
            }
            guard chunk.endIndex - start <= limit - pending.count else { throw EngineError.failed(AppL10n.text("pc4680170f737", source: "사진 정보 한 기록이 지원 크기를 넘습니다.")) }
            pending.append(chunk[start...])
            return true
        } catch {
            failure = error
            pending.removeAll()
            return false
        }
    }

    func finish() throws {
        lock.lock(); defer { lock.unlock() }
        if let failure { throw failure }
        guard pending.isEmpty else { throw EngineError.failed(AppL10n.text("pe5fe35d794b7", source: "사진 정보의 마지막 기록이 끝나지 않았습니다.")) }
    }
}
