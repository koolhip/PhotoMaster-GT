import Foundation

struct GalaxyTarget {
    let folder: GalaxyFolder
    let item: GalaxyItem
    var path: String { folder.path + "/" + item.name }

    // MTP exposes the name, not Android's MediaStore publication state.
    var isPending: Bool {
        let name = item.name.lowercased()
        return name == ".pending" || name.hasPrefix(".pending-") ||
            name.hasPrefix(".pending.") || name.hasPrefix(".pending_")
    }
}

/// Pixel evidence never authorizes cleanup. Keep only small fingerprints in
/// memory and one privately staged media file at a time.
enum GalaxyMediaMatcher {
    private struct Reference {
        let path: String
        let name: String
        let media: GalaxyMedia
        var hits = [Hit]()
        var conflict: Int?
        var inconclusive = false
        mutating func consider(_ candidate: GalaxyMedia, name other: String, index: Int, limit: Int) throws {
            let sameName = name.caseInsensitiveCompare(other) == .orderedSame
            let knownTime = media.timestamp != nil && candidate.timestamp != nil
            let sameTime = knownTime && media.timestamp == candidate.timestamp
            if knownTime && !sameTime && !sameName { return }
            guard let score = try media.similarity(to: candidate) else {
                if sameTime { inconclusive = true }
                return
            }
            let movie = media.frames.count > 1
            let compatible = !knownTime || sameTime
            let strong = movie
                ? score >= 0.95 && abs(media.duration - candidate.duration) <= 0.05 && (sameTime || sameName)
                : score >= (sameTime ? 0.965 : 0.992) && (sameName || sameTime || score >= 0.999)
            guard compatible, strong else {
                if score >= 0.90 || sameTime || (score < 0 && sameName) { inconclusive = true }
                return
            }
            let hit = Hit(index: index, sameName: sameName, sameTime: sameTime, score: score)
            hits.append(hit)
            // At most limit - 1 other references can take these candidates.
            // Keep memory bounded even for large bursts of identical photos.
            if hits.count >= 2 * limit {
                hits.sort { $0.priority > $1.priority }
                hits.removeLast(hits.count - limit)
            }
        }
    }

    private struct Hit {
        let index: Int
        let sameName: Bool
        let sameTime: Bool
        let score: Double
        var priority: Double { (sameName ? 4 : 0) + (sameTime ? 2 : 0) + score }
    }

    private static func family(_ name: String) -> String {
        (name as NSString).deletingPathExtension.lowercased()
            .replacingOccurrences(of: #"\s*\([0-9]+\)$"#, with: "", options: .regularExpression)
    }

    /// Use random local names, never remote file names. Only the validated
    /// source descriptor or the read-only MTP stream supplies bytes.
    private static func fingerprint(directory: URL, name: String, kind: GalaxyMediaKind, size: Int64,
                                    helper: URL, write: (FileHandle) throws -> Bool) throws -> GalaxyMedia? {
        guard size > 0, size < Int64(UInt32.max) else { return nil }
        let suffix = (name as NSString).pathExtension.lowercased()
        let url = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension(suffix)
        let descriptor = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw GalaxyFailure.changed }
        defer { try? FileManager.default.removeItem(at: url) }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        let complete = try write(file)
        try file.close()
        guard complete else { return nil }
        try Task.checkCancellation()
        return try autoreleasepool {
            switch kind {
            case .image: return GalaxyMedia.image(url)
            case .movie: return try GalaxyMedia.movie(url, helper: helper)
            }
        }
    }

    static func resolve(_ sources: [OrganizationFile], root: OrganizationRoot, candidates: [GalaxyTarget],
                        used: Set<Int>, pendingOnly: Bool = false, reader: GalaxyReading, helper: URL, report: inout GalaxyReport,
                        progress: @Sendable (Int, Int) -> Void) throws {
        guard !sources.isEmpty else { return }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        var available = [GalaxyMediaKind: [Int]]()
        for i in candidates.indices where !used.contains(i) && candidates[i].isPending == pendingOnly {
            if let kind = GalaxyMediaKind(candidates[i].item.name) { available[kind, default: []].append(i) }
        }
        var groups = [GalaxyMediaKind: [OrganizationFile]]()
        for source in sources {
            if let kind = GalaxyMediaKind(source.path), available[kind] != nil {
                groups[kind, default: []].append(source)
            } else {
                report.missing.append(.init(source: source.path, destination: nil))
            }
        }
        var claimed = used
        for kind in [GalaxyMediaKind.image, .movie] {
            guard let group = groups[kind], let pool = available[kind] else { continue }
            // Bound resident frame memory even on large collections.
            for start in stride(from: 0, to: group.count, by: 512) {
                var refs = [Reference]()
                for i in start..<min(group.count, start + 512) {
                    try Task.checkCancellation()
                    let file = group[i]
                    progress(i, group.count)
                    let media = try fingerprint(directory: directory, name: file.path, kind: kind,
                                                size: file.size, helper: helper) { output in
                        let input = FileHandle(fileDescriptor: try root.openFile(file.path), closeOnDealloc: true)
                        defer { try? input.close() }
                        var copied: Int64 = 0
                        while let data = try input.read(upToCount: 1 << 20), !data.isEmpty {
                            try Task.checkCancellation()
                            copied += Int64(data.count)
                            guard copied <= file.size else { throw GalaxyFailure.changed }
                            try output.write(contentsOf: data)
                        }
                        return copied == file.size
                    }
                    guard let media else {
                        report.uncertain.append(.init(source: file.path, destination: nil))
                        continue
                    }
                    refs.append(Reference(path: file.path, name: (file.path as NSString).lastPathComponent, media: media))
                }
                guard !refs.isEmpty else { continue }
                let names = Set(refs.map { family($0.name) })
                var first = [Int](), rest = [Int]()
                for index in pool {
                    if names.contains(family(candidates[index].item.name)) { first.append(index) }
                    else { rest.append(index) }
                }
                var incomplete = false
                var assigned = Set<Int>()
                // Names only order the reads. Before reporting absence, also
                // search other names, including a different file extension.
                for (passNumber, pass) in [first, rest].enumerated() {
                    let lookup = refs.indices.filter { !assigned.contains($0) }
                    if lookup.isEmpty { break }
                    // Only a retry for an already contested image is eligible.
                    // A header cannot establish a match or turn an unreadable
                    // file into a missing copy. Mirror consider's time gate.
                    let canPrefilter = passNumber == 1 && kind == .image &&
                        lookup.allSatisfy { refs[$0].conflict != nil && refs[$0].media.timestamp != nil }
                    let dates = Set(lookup.compactMap { refs[$0].media.timestamp })
                    for (position,index) in pass.enumerated() {
                        try Task.checkCancellation()
                        let target = candidates[index], item = target.item
                        progress(position, pass.count)
                        if canPrefilter, item.size < Int64(UInt32.max),
                           let prefix = try reader.imagePrefix(item, storage: target.folder.storage),
                           let date = autoreleasepool(invoking: { GalaxyMedia.originalTime(inPrefix: prefix) }),
                           !dates.contains(date),
                           !lookup.contains(where: { refs[$0].name.caseInsensitiveCompare(item.name) == .orderedSame }) {
                            continue
                        }
                        guard let media = try fingerprint(directory: directory, name: item.name, kind: kind,
                                                          size: item.size, helper: helper, write: { output in
                            try reader.read(item, storage: target.folder.storage, into: output)
                        }) else {
                            incomplete = true
                            if !report.unreadable.contains(target.path) { report.unreadable.append(target.path) }
                            continue
                        }
                        for j in lookup {
                            try refs[j].consider(media, name: item.name, index: index, limit: lookup.count)
                        }
                    }
                    // Allocate before deciding who needs the next pass. Having
                    // a strong candidate does not mean it was available.
                    let offers = lookup.flatMap { j in refs[j].hits.map { (j, $0) } }
                        .sorted { $0.1.priority > $1.1.priority }
                    for (j, hit) in offers where !assigned.contains(j) {
                        guard claimed.insert(hit.index).inserted else {
                            if refs[j].conflict == nil { refs[j].conflict = hit.index }
                            continue
                        }
                        assigned.insert(j)
                        report.converted.append(.init(source: refs[j].path, destination: candidates[hit.index].path))
                    }
                    for j in lookup { refs[j].hits.removeAll() }
                }
                for (j, ref) in refs.enumerated() where !assigned.contains(j) {
                    if incomplete || ref.inconclusive || ref.conflict != nil {
                        report.uncertain.append(.init(source: ref.path, destination: ref.conflict.map { candidates[$0].path }))
                    } else {
                        report.missing.append(.init(source: ref.path, destination: nil))
                    }
                }
            }
        }
    }
}
