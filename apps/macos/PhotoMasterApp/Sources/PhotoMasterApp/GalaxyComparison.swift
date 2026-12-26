import Foundation

struct GalaxyReport: Sendable {
    struct Row: Identifiable, Sendable {
        let source: String
        let destination: String?
        var id: String { source }
    }
    var matched = [Row]()
    var converted = [Row]()
    var pending = [Row]()
    var missing = [Row]()
    var uncertain = [Row]()
    var unreadable = [String]()
}

enum GalaxyComparison {
    private struct Key: Hashable { let size: Int64; let digest: String }
    private struct NamedKey: Hashable { let key: Key; let name: String }

    /// Match one physical object at most once. Prefer same-name copies before
    /// assigning renamed copies so a repeated source digest cannot hide a gap.
    static func run(origin: URL, targets: [GalaxyFolder], reader: GalaxyReading,
                    frameHelper: URL = GalaxyMedia.defaultHelper,
                    progress: @Sendable (Int, Int) -> Void = { _,_ in }) throws -> GalaxyReport {
        try Task.checkCancellation()
        guard !targets.isEmpty else { throw GalaxyFailure.empty }
        for (i, target) in targets.enumerated() {
            guard !targets[..<i].contains(where: { $0.contains(target) || target.contains($0) }) else {
                throw GalaxyFailure.overlap
            }
        }
        let access = origin.startAccessingSecurityScopedResource()
        defer { if access { origin.stopAccessingSecurityScopedResource() } }
        let root = try OrganizationRoot(origin.standardizedFileURL.resolvingSymlinksInPath())
        var report = GalaxyReport()
        let skipped: (String) -> Void = { path in report.uncertain.append(.init(source: path, destination: nil)) }
        let paths = try root.listing(skippedLibrary: skipped, skippedLink: skipped)
        guard !paths.isEmpty else { throw GalaxyFailure.empty }
        var sources = [OrganizationFile]()
        var sizes = Set<Int64>()
        for (i, path) in paths.enumerated() {
            try Task.checkCancellation()
            if i % 32 == 0 { progress(i, paths.count) }
            do {
                let file = try root.snapshot(path, root: 0)
                sources.append(file)
                sizes.insert(file.size)
            } catch is CancellationError { throw CancellationError() }
            catch { skipped(path) }
        }
        var pending = targets
        var seen = Set<UInt32>()
        var listings = [(GalaxyFolder, Set<UInt32>)]()
        var candidates = [GalaxyTarget]()
        while let folder = pending.popLast() {
            try Task.checkCancellation()
            guard folder.handles.count <= 256 else { throw GalaxyFailure.changed }
            let items = try reader.children(folder)
            listings.append((folder, Set(items.map(\.id))))
            for file in items {
                guard seen.insert(file.id).inserted, seen.count <= 400_000 else { throw GalaxyFailure.changed }
                if file.folder { pending.append(folder.child(file)) }
                else {
                    candidates.append(.init(folder: folder, item: file))
                }
            }
        }

        var pendingByDigest = [Key:[Int]]()
        var byDigest = [Key:[Int]]()
        var byName = [NamedKey:[Int]]()
        var badSizes = Set<Int64>()
        var pendingBadSizes = Set<Int64>()
        for (i, target) in candidates.enumerated() {
            let folder = target.folder, file = target.item
            // Some devices report 0xffffffff for objects larger than 4 GB.
            guard sizes.contains(file.size) || file.size == Int64(UInt32.max) else { continue }
            try Task.checkCancellation()
            progress(paths.count + i, paths.count + candidates.count)
            let path = folder.path + "/" + file.name
            guard let digest = try reader.digest(file, storage: folder.storage) else {
                // A failed temporary digest cannot disqualify a readable
                // ordinary conversion. Keep the uncertainty for the last pass.
                let affected = file.size == Int64(UInt32.max) ? sizes : [file.size]
                if target.isPending { pendingBadSizes.formUnion(affected) }
                else { badSizes.formUnion(affected) }
                report.unreadable.append(path)
                continue
            }
            let key = Key(size: file.size, digest: digest)
            if target.isPending {
                pendingByDigest[key, default: []].append(i)
                continue
            }
            byDigest[key, default: []].append(i)
            byName[NamedKey(key: key, name: file.name), default: []].append(i)
        }
        var used = Set<Int>()
        var remaining = [(OrganizationFile, Key)]()
        for file in sources {
            try Task.checkCancellation()
            guard try root.matchesMetadata(file) else { throw GalaxyFailure.changed }
            let key = Key(size: file.size, digest: file.digest)
            let named = NamedKey(key: key, name: (file.path as NSString).lastPathComponent)
            if let index = byName[named]?.popLast() {
                used.insert(index)
                report.matched.append(.init(source: file.path, destination: candidates[index].path))
            } else { remaining.append((file, key)) }
        }
        var unresolved = [OrganizationFile]()
        for (file, key) in remaining {
            try Task.checkCancellation()
            while let index = byDigest[key]?.last, used.contains(index) { byDigest[key]?.removeLast() }
            if let index = byDigest[key]?.popLast() {
                used.insert(index)
                report.matched.append(.init(source: file.path, destination: candidates[index].path))
            } else if badSizes.contains(file.size) {
                report.uncertain.append(.init(source: file.path, destination: nil))
            } else {
                unresolved.append(file)
            }
        }
        try GalaxyMediaMatcher.resolve(unresolved, root: root, candidates: candidates, used: used,
                                       reader: reader, helper: frameHelper, report: &report, progress: progress)
        if candidates.contains(where: \.isPending) {
            try checkPending(remaining, candidates: candidates, byDigest: pendingByDigest, badSizes: pendingBadSizes,
                             root: root, reader: reader, helper: frameHelper, report: &report, progress: progress)
        }
        // A partial listing, an unplug or an active copy invalidates the run.
        for (folder, handles) in listings {
            try Task.checkCancellation()
            try reader.verify(folder, handles: handles)
        }
        try root.check()
        guard try root.listing() == paths else { throw GalaxyFailure.changed }
        for file in sources {
            try Task.checkCancellation()
            guard try root.matchesMetadata(file) else { throw GalaxyFailure.changed }
        }
        try Task.checkCancellation()
        return report
    }

    // Only unresolved rows can enter the temporary category. Even identical
    // bytes under a .pending name cannot establish a durable copy.
    private static func checkPending(_ remaining: [(OrganizationFile, Key)], candidates: [GalaxyTarget],
                                     byDigest: [Key:[Int]], badSizes: Set<Int64>, root: OrganizationRoot, reader: GalaxyReading,
                                     helper: URL, report: inout GalaxyReport,
                                     progress: @Sendable (Int, Int) -> Void) throws {
        let unresolved = Set(report.uncertain.map(\.source) + report.missing.map(\.source))
        guard !unresolved.isEmpty else { return }
        var copies = byDigest
        var used = Set<Int>()
        var retry = [OrganizationFile]()
        var review = Set<String>()
        for (file, key) in remaining where unresolved.contains(file.path) {
            try Task.checkCancellation()
            if let index = copies[key]?.popLast() {
                used.insert(index)
                report.pending.append(.init(source: file.path, destination: candidates[index].path))
            } else {
                if byDigest[key] != nil || badSizes.contains(file.size) { review.insert(file.path) }
                retry.append(file)
            }
        }
        var temporary = GalaxyReport()
        try GalaxyMediaMatcher.resolve(retry, root: root, candidates: candidates, used: used, pendingOnly: true,
                                       reader: reader, helper: helper, report: &temporary, progress: progress)
        report.pending += temporary.converted
        let found = Set(report.pending.map(\.source))
        report.uncertain.removeAll { found.contains($0.source) }
        let ambiguous = Dictionary(uniqueKeysWithValues: temporary.uncertain.map { ($0.source, $0) })
        var missing = [GalaxyReport.Row]()
        for row in report.missing where !found.contains(row.source) {
            if let conflict = ambiguous[row.source] { report.uncertain.append(conflict) }
            else if review.contains(row.source) { report.uncertain.append(row) }
            else { missing.append(row) }
        }
        report.missing = missing
        let known = Set(report.unreadable)
        report.unreadable += temporary.unreadable.filter { !known.contains($0) }
    }
}

actor GalaxySession {
    private var reader: GalaxyReader?
    private let executable: URL
    private var frameHelper: URL { executable.deletingLastPathComponent().appendingPathComponent("PhotoMasterGalaxyFrames") }
    init(executable: URL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/PhotoMasterGalaxyReader")) {
        self.executable = executable
    }
    func close() { reader = nil }
    func connect() throws -> (String, [GalaxyFolder]) {
        reader = nil
        let connection = try GalaxyReader(executable: executable)
        let result = try connection.connect()
        reader = connection
        return result
    }
    func folders(in folder: GalaxyFolder) throws -> [GalaxyFolder] {
        guard let reader else { throw GalaxyFailure.offline }
        return try reader.children(folder).filter(\.folder).map(folder.child)
            .sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }
    func compare(origin: URL, targets: [GalaxyFolder],
                 progress: @escaping @Sendable (Int, Int) -> Void) throws -> GalaxyReport {
        guard let reader else { throw GalaxyFailure.offline }
        defer { self.reader = nil }
        return try GalaxyComparison.run(origin: origin, targets: targets, reader: reader, frameHelper: frameHelper, progress: progress)
    }
}
