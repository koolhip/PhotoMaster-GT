import Foundation
import Darwin
import CryptoKit
import PhotoMasterLocalization

enum GalaxyFailure: Error, Equatable {
    case offline, multiple, changed, unavailable, empty, overlap

    var message: String {
        switch self {
        case .offline: AppL10n.message("galaxy.connect")
        case .multiple: AppL10n.message("galaxy.multiple")
        case .changed: AppL10n.message("galaxy.changed")
        case .unavailable: AppL10n.message("galaxy.unavailable")
        case .empty: AppL10n.message("galaxy.empty")
        case .overlap: AppL10n.message("targets.overlap")
        }
    }
}

struct GalaxyFolder: Hashable, Sendable {
    let storage: UInt32
    let handles: [UInt32]
    let path: String
    var handle: UInt32 { handles.last ?? .max }
    func contains(_ other: Self) -> Bool {
        storage == other.storage && other.handles.starts(with: handles)
    }
    func child(_ item: GalaxyItem) -> Self {
        Self(storage: storage, handles: handles + [item.id], path: path + "/" + item.name)
    }
}

struct GalaxyItem: Sendable {
    let id: UInt32
    let name: String
    let folder: Bool
    let size: Int64
}

// No write, delete, device path or shell-command interface.
protocol GalaxyReading {
    func children(_ folder: GalaxyFolder) throws -> [GalaxyItem]
    func digest(_ item: GalaxyItem, storage: UInt32) throws -> String?
    func imagePrefix(_ item: GalaxyItem, storage: UInt32) throws -> Data?
    func read(_ item: GalaxyItem, storage: UInt32, into output: FileHandle) throws -> Bool
    func verify(_ folder: GalaxyFolder, handles: Set<UInt32>) throws
}

extension GalaxyReading {
    func imagePrefix(_ item: GalaxyItem, storage: UInt32) throws -> Data? { nil }
}

/// Owned exclusively by GalaxySession. One process keeps object IDs scoped to
/// one USB connection. A broken connection always invalidates the selection.
final class GalaxyReader: GalaxyReading {
    private struct Reply: Decodable {
        let kind: String
        let name: String?
        let id: UInt32?
        let size: Int64?
        let digest: String?
        let prefixBytes: Int?
    }
    private var prefixBytes = 0
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var buffer = Data()
    private var chunk = [UInt8](repeating: 0, count: 32768)
    private let decoder = JSONDecoder()
    private let diagnostics: FileHandle?
    private var verifiedFolders = 0

    init(executable: URL, environment: [String:String] = ProcessInfo.processInfo.environment,
         standardError: FileHandle = .standardError) throws {
        guard FileManager.default.isExecutableFile(atPath: executable.path) else { throw GalaxyFailure.unavailable }
        diagnostics = environment["PM_GALAXY_QA_DIAGNOSTICS"] == "1" ? standardError : nil
        process.executableURL = executable
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { throw GalaxyFailure.unavailable }
        try process.run()
    }

    deinit {
        try? input.fileHandleForWriting.close()
        try? output.fileHandleForReading.close()
        let child = process
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
            if child.isRunning { child.terminate() }
        }
    }

    private func reply() throws -> Reply {
        var deadline = ContinuousClock.now + .seconds(60)
        while true {
            try Task.checkCancellation()
            if let end = buffer.firstIndex(of: 10) {
                let line = buffer[..<end]
                buffer.removeSubrange(...end)
                let response = try decoder.decode(Reply.self, from: line)
                if response.kind == "progress" { deadline = .now + .seconds(60); continue }
                return response
            }
            guard buffer.count < 65536, ContinuousClock.now < deadline else { throw GalaxyFailure.changed }
            try refill()
        }
    }

    private func refill() throws {
        let handle = output.fileHandleForReading
        var descriptor = pollfd(fd: handle.fileDescriptor, events: Int16(POLLIN), revents: 0)
        let ready = poll(&descriptor, 1, 100)
        if ready == 0 || (ready < 0 && errno == EINTR) { return }
        // A synchronous Foundation read may wait to fill the entire request.
        // Read just the bytes ready on this interactive pipe.
        guard ready > 0 else { throw GalaxyFailure.changed }
        let count = chunk.withUnsafeMutableBytes { Darwin.read(descriptor.fd, $0.baseAddress, $0.count) }
        if count < 0 && errno == EINTR { return }
        guard count > 0 else { throw GalaxyFailure.changed }
        buffer.append(contentsOf: chunk.prefix(count))
    }

    func read(_ item: GalaxyItem, storage: UInt32, into sink: FileHandle) throws -> Bool {
        try request("R", storage, item.id)
        return try receive(expected: item.size) { try sink.write(contentsOf: $0) }
    }

    func imagePrefix(_ item: GalaxyItem, storage: UInt32) throws -> Data? {
        guard prefixBytes > 0, item.size > prefixBytes else { return nil }
        try request("P", storage, item.id)
        var data = Data(capacity: prefixBytes)
        let complete = try receive(expected: Int64(prefixBytes)) { data.append($0) }
        return complete ? data : nil
    }

    // Binary chunks follow a length-prefixed reply. Do not parse payload as
    // JSON, trust names as paths, or accept a short or interrupted transfer.
    private func receive(expected: Int64, write: (Data) throws -> Void) throws -> Bool {
        var received: Int64 = 0
        var hash = SHA256()
        while true {
            let row = try reply()
            if row.kind == "unreadable" { return false }
            if row.kind == "digest" {
                let hex = hash.finalize().map { String(format: "%02x", $0) }.joined()
                guard received == expected, received == row.size, hex == row.digest else { throw GalaxyFailure.changed }
                return true
            }
            guard row.kind == "bytes", let size = row.size, size > 0,
                  size <= expected - received else { throw GalaxyFailure.changed }
            var left = Int(size)
            var deadline = ContinuousClock.now + .seconds(60)
            while left > 0 {
                try Task.checkCancellation()
                guard ContinuousClock.now < deadline else { throw GalaxyFailure.changed }
                if buffer.isEmpty { try refill(); continue }
                let piece = buffer.prefix(left)
                try write(piece)
                hash.update(data: piece)
                left -= piece.count
                buffer.removeFirst(piece.count)
                deadline = .now + .seconds(60)
            }
            received += size
        }
    }

    func connect() throws -> (String, [GalaxyFolder]) {
        let first = try reply()
        if first.kind == "multiple" { throw GalaxyFailure.multiple }
        guard first.kind == "phone", let model = first.name else { throw GalaxyFailure.offline }
        if let bytes = first.prefixBytes, (1...196_608).contains(bytes) { prefixBytes = bytes }
        var roots = [GalaxyFolder]()
        while true {
            let row = try reply()
            if row.kind == "end", !roots.isEmpty { return (model, roots) }
            guard row.kind == "storage", let name = row.name, let id = row.id, id > 0,
                  !roots.contains(where: { $0.storage == id }), roots.count < 64 else { throw GalaxyFailure.offline }
            roots.append(.init(storage: id, handles: [], path: name))
        }
    }

    private func request(_ op: String, _ storage: UInt32, _ handle: UInt32) throws {
        try Task.checkCancellation()
        guard process.isRunning else { throw GalaxyFailure.changed }
        try input.fileHandleForWriting.write(contentsOf: Data("\(op) \(storage) \(handle)\n".utf8))
    }

    func children(_ folder: GalaxyFolder) throws -> [GalaxyItem] {
        try request("L", folder.storage, folder.handle)
        var items = [GalaxyItem]()
        var ids = Set<UInt32>()
        while true {
            let row = try reply()
            if row.kind == "end" { return items }
            guard ["folder", "file"].contains(row.kind), let id = row.id, id > 0, id != .max,
                  ids.insert(id).inserted, !folder.handles.contains(id), items.count < 400_000,
                  let size = row.size, size >= 0, let name = row.name, !name.isEmpty,
                  ![".", ".."].contains(name), !name.contains("/") else { throw GalaxyFailure.changed }
            items.append(.init(id: id, name: name, folder: row.kind == "folder", size: size))
        }
    }

    func digest(_ item: GalaxyItem, storage: UInt32) throws -> String? {
        try request("H", storage, item.id)
        let row = try reply()
        if row.kind == "unreadable" { return nil }
        guard row.kind == "digest", row.size == item.size, let value = row.digest,
              value.utf8.count == 64, value.allSatisfy(\.isHexDigit) else { throw GalaxyFailure.changed }
        return value
    }

    func verify(_ folder: GalaxyFolder, handles: Set<UInt32>) throws {
        var remaining = handles
        var received = 0
        var reason = "response_failure"
        do {
            try request("V", folder.storage, folder.handle)
            while true {
                let row = try reply()
                if row.kind == "end" {
                    guard remaining.isEmpty else {
                        reason = "missing"
                        throw GalaxyFailure.changed
                    }
                    verifiedFolders += 1
                    return
                }
                guard row.kind == "handle", let id = row.id, id > 0, id != .max else { throw GalaxyFailure.changed }
                received += 1
                guard remaining.remove(id) != nil else {
                    reason = handles.contains(id) ? "duplicate" : "added"
                    throw GalaxyFailure.changed
                }
            }
        } catch {
            // Never log device-supplied text, paths, handles or error descriptions.
            if let diagnostics, !(error is CancellationError) {
                let line = "galaxy stage=verify folders_verified=\(verifiedFolders) expected=\(handles.count) received=\(received) remaining=\(remaining.count) reason=\(reason)\n"
                try? diagnostics.write(contentsOf: Data(line.utf8))
            }
            throw error
        }
    }
}
