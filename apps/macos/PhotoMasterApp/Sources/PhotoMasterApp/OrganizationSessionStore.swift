import PhotoMasterLocalization
import Foundation
import SQLite3
import CryptoKit
import Darwin

/// App-private snapshots. A cache is never mutation authority: file contents are
/// revalidated by the organizer before publishing a result or changing a file.
final class OrganizationSessionStore: @unchecked Sendable {
    private let db: OpaquePointer
    private let lock = NSRecursiveLock()
    let directory: URL
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private static var failure: OrganizationError { .message(AppL10n.text("pe130f7381027", source: "검사 기록을 저장하거나 읽지 못했습니다. 기록은 보존됩니다.")) }
    init(directory: URL) throws {
        self.directory = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let dir = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { throw Self.failure }
        defer { close(dir) }
        var info = stat()
        guard fstat(dir, &info) == 0, info.st_uid == getuid(), fchmod(dir, 0o700) == 0 else { throw Self.failure }
        guard let resolved = realpath(directory.path, nil) else { throw Self.failure }
        defer { free(resolved) }
        let path = String(cString: resolved) + "/organization.sqlite"
        try Self.preflight(path)
        var handle: OpaquePointer?
        guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }; throw Self.failure
        }
        db = handle
        do {
            let appID = try number("PRAGMA application_id"), version = try number("PRAGMA user_version")
            let tables = try number("SELECT COUNT(*) FROM sqlite_master")
            guard (appID == 0 && version == 0 && tables == 0) || (appID == 0x504d4f53 && version == 1) else { throw OrganizationError.message(AppL10n.text("p5c0333e13470", source: "다른 버전의 검사 기록입니다. 기존 기록을 변경하지 않았습니다.")) }
            let fd = open(path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw Self.failure }
            defer { close(fd) }
            guard fstat(fd, &info) == 0, info.st_uid == getuid(), fchmod(fd, 0o600) == 0 else { throw Self.failure }
            sqlite3_busy_timeout(db, 5000)
            try execute("PRAGMA foreign_keys=ON; PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL;")
            try transaction { try execute("""
            CREATE TABLE IF NOT EXISTS sessions(id TEXT PRIMARY KEY, roots TEXT NOT NULL, created REAL NOT NULL, state TEXT NOT NULL, payload BLOB NOT NULL);
            CREATE INDEX IF NOT EXISTS sessions_roots ON sessions(roots,created DESC);
            CREATE TABLE IF NOT EXISTS plans(session TEXT PRIMARY KEY REFERENCES sessions(id) ON DELETE CASCADE, payload BLOB NOT NULL);
            CREATE TABLE IF NOT EXISTS files(session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE, id TEXT NOT NULL, payload BLOB NOT NULL, PRIMARY KEY(session,id));
            CREATE TABLE IF NOT EXISTS operations(id TEXT PRIMARY KEY, roots TEXT NOT NULL, created REAL NOT NULL, payload BLOB NOT NULL);
            CREATE TABLE IF NOT EXISTS operation_entries(operation TEXT NOT NULL REFERENCES operations(id), id TEXT NOT NULL, payload BLOB NOT NULL, PRIMARY KEY(operation,id));
            PRAGMA application_id=1347243859; PRAGMA user_version=1;
            """)
                try initializePolicy()
            }
        } catch { sqlite3_close(db); throw error }
    }
    deinit { sqlite3_close(db) }
    // The first v2 launch takes a consistent snapshot, including committed WAL
    // frames. Build 5 can reopen its own DB without interpreting the new rows.
    static func personal(directory: URL) throws -> OrganizationSessionStore {
        let manager = FileManager.default
        let base = directory.deletingLastPathComponent().resolvingSymlinksInPath()
        let directory = base.appendingPathComponent(directory.lastPathComponent, isDirectory: true)
        let previous = base.appendingPathComponent("Organization/organization.sqlite")
        let target = directory.appendingPathComponent("organization.sqlite")
        if !manager.fileExists(atPath: target.path), manager.fileExists(atPath: previous.path) {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            // Foundation can display /private/var as /var even after resolving
            // symlinks. SQLite NOFOLLOW needs the actual POSIX path.
            guard let realBase = realpath(base.path,nil) else { throw failure }
            defer { free(realBase) }
            let oldPath = String(cString:realBase) + "/Organization/organization.sqlite"
            let newDirectory = String(cString:realBase) + "/" + directory.lastPathComponent
            var info = stat()
            guard lstat(newDirectory,&info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                  info.st_uid == getuid() else { throw failure }
            // Validate the snapshot below before publishing it. Never update
            // the schema, journal mode, or data in the legacy database.
            var old: OpaquePointer?, fresh: OpaquePointer?
            let temporary = directory.appendingPathComponent("upgrade-\(UUID()).sqlite")
            defer {
                if let old { sqlite3_close(old) }
                if let fresh { sqlite3_close(fresh) }
                try? manager.removeItem(at: temporary)
            }
            guard lstat(oldPath,&info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
                  sqlite3_open_v2(oldPath, &old, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK,
                  sqlite3_open_v2(newDirectory + "/" + temporary.lastPathComponent, &fresh, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK,
                  let backup = sqlite3_backup_init(fresh, "main", old, "main") else { throw failure }
            let result = sqlite3_backup_step(backup, -1)
            // Publish only a self-contained DB. A WAL header without its
            // sidecars cannot be opened read-only on some macOS versions.
            guard sqlite3_backup_finish(backup) == SQLITE_OK, result == SQLITE_DONE,
                  sqlite3_exec(fresh,"PRAGMA journal_mode=DELETE",nil,nil,nil) == SQLITE_OK,
                  sqlite3_close(fresh) == SQLITE_OK else { throw failure }
            fresh = nil
            try preflight(newDirectory + "/" + temporary.lastPathComponent)
            guard link(temporary.path, target.path) == 0 || errno == EEXIST else { throw failure }
        }
        return try OrganizationSessionStore(directory: directory)
    }

    func folderPolicy() throws -> OrganizationFolderPolicy {
        try locked {
            let query = try statement("SELECT payload FROM folder_policy WHERE id=1")
            defer { sqlite3_finalize(query) }
            guard sqlite3_step(query) == SQLITE_ROW else { throw Self.failure }
            return try decode(OrganizationFolderPolicy.self, 0, query)
        }
    }

    func changePolicy(_ change: (inout OrganizationFolderPolicy) throws -> Void) throws -> OrganizationFolderPolicy {
        let lease = try OrganizationPolicyLease(directory: directory)
        defer { withExtendedLifetime(lease) {} }
        return try locked { try transaction {
            var policy = try folderPolicy()
            try change(&policy)
            let query = try statement("UPDATE folder_policy SET payload=? WHERE id=1")
            defer { sqlite3_finalize(query) }
            try blob(policy, 1, query)
            try step(query)
            return policy
        } }
    }

    private func initializePolicy() throws {
        guard try number("SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='folder_policy'") == 0 else { return }
        try execute("CREATE TABLE folder_policy(id INTEGER PRIMARY KEY CHECK(id=1),payload BLOB NOT NULL)")
        // A legacy header is evidence of a previously selected origin, never
        // authorization to move a file. This also handles an offline disk.
        struct Header: Decodable { let roots: [URL]; let rootIDs: [OrganizationRootID]; let volumeIDs: [String?] }
        let previous = try statement("SELECT payload FROM sessions UNION ALL SELECT payload FROM operations")
        defer { sqlite3_finalize(previous) }
        var policy = OrganizationFolderPolicy()
        while true {
            let result = sqlite3_step(previous)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW else { throw Self.failure }
            let header = try decode(Header.self, 0, previous)
            guard let url = header.roots.first, let id = header.rootIDs.first,
                  !policy.origins.contains(where: { $0.url == url && $0.identity == id }) else { continue }
            let archived = OrganizationFolderReference(url:url,identity:id,volume:header.volumeIDs.first ?? nil)
            let live = archived.matches(url) ? try? OrganizationFolderReference(url) : nil
            policy.origins.append(live ?? archived)
        }
        let insert = try statement("INSERT INTO folder_policy VALUES(1,?)")
        defer { sqlite3_finalize(insert) }
        try blob(policy, 1, insert)
        try step(insert)
    }

    private static func preflight(_ path:String) throws {
        var info=stat()
        if lstat(path,&info) != 0 { if errno == ENOENT { return }; throw failure }
        guard info.st_mode & S_IFMT == S_IFREG,info.st_uid == getuid() else { throw failure }
        var handle:OpaquePointer?
        guard sqlite3_open_v2(path,&handle,SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW,nil) == SQLITE_OK,let handle else {
            if let handle { sqlite3_close(handle) }; throw failure
        }
        defer { sqlite3_close(handle) }
        func number(_ sql:String) throws -> Int {
            var p:OpaquePointer?
            guard sqlite3_prepare_v2(handle,sql,-1,&p,nil) == SQLITE_OK,let p else { throw failure }
            defer { sqlite3_finalize(p) }
            guard sqlite3_step(p) == SQLITE_ROW else { throw failure }
            return Int(sqlite3_column_int64(p,0))
        }
        let app=try number("PRAGMA application_id"),version=try number("PRAGMA user_version")
        let tables=try number("SELECT COUNT(*) FROM sqlite_master")
        guard (app == 0 && version == 0 && tables == 0) || (app == 0x504d4f53 && version == 1) else {
            throw OrganizationError.message(AppL10n.text("p5c0333e13470", source: "다른 버전의 검사 기록입니다. 기존 기록을 변경하지 않았습니다."))
        }
    }
    private func locked<T>(_ body: () throws -> T) rethrows -> T { lock.lock(); defer { lock.unlock() }; return try body() }
    private func execute(_ sql: String) throws { guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw Self.failure } }
    private func statement(_ sql: String) throws -> OpaquePointer {
        var p: OpaquePointer?; guard sqlite3_prepare_v2(db, sql, -1, &p, nil) == SQLITE_OK, let p else { throw Self.failure }; return p
    }
    private func text(_ value: String, _ index: Int32, _ p: OpaquePointer) throws { guard sqlite3_bind_text(p, index, value, -1, Self.transient) == SQLITE_OK else { throw Self.failure } }
    private func blob<T: Encodable>(_ value: T, _ index: Int32, _ p: OpaquePointer) throws {
        let data = try JSONEncoder().encode(value)
        guard data.withUnsafeBytes({ sqlite3_bind_blob(p, index, $0.baseAddress, Int32(data.count), Self.transient) }) == SQLITE_OK else { throw Self.failure }
    }
    private func decode<T: Decodable>(_ type: T.Type, _ column: Int32, _ p: OpaquePointer) throws -> T {
        let count = sqlite3_column_bytes(p, column)
        guard count > 0, let bytes = sqlite3_column_blob(p, column) else { throw Self.failure }
        return try JSONDecoder().decode(type, from: Data(bytes: bytes, count: Int(count)))
    }
    private func step(_ p: OpaquePointer) throws { guard sqlite3_step(p) == SQLITE_DONE else { throw Self.failure } }
    private func number(_ sql: String) throws -> Int {
        let p = try statement(sql); defer { sqlite3_finalize(p) }
        guard sqlite3_step(p) == SQLITE_ROW else { throw Self.failure }; return Int(sqlite3_column_int64(p, 0))
    }
    private func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do { let value = try body(); try execute("COMMIT"); return value }
        catch { try? execute("ROLLBACK"); throw error }
    }
    static func key(_ roots: [URL]) -> String { SHA256.hash(data: Data(roots.map { $0.standardizedFileURL.path }.joined(separator: "\0").utf8)).map { String(format:"%02x", $0) }.joined() }
    func save(_ session: OrganizationSession) throws {
        try locked {
            try transaction {
                if session.state == .ready {
                    let q=try statement("SELECT payload FROM sessions WHERE roots=? AND state='ready' AND id<>?"); defer { sqlite3_finalize(q) }
                    try text(Self.key(session.roots),1,q); try text(session.id.uuidString,2,q)
                    var obsolete:[UUID]=[]
                    while true {
                        let status=sqlite3_step(q); if status == SQLITE_DONE { break }; guard status == SQLITE_ROW else { throw Self.failure }
                        let old=try decode(OrganizationSession.self,0,q)
                        if old.volumeIDs.allSatisfy({ $0 != nil }),old.volumeIDs == session.volumeIDs,
                           old.rootIDs.map(\.inode) == session.rootIDs.map(\.inode) { obsolete.append(old.id) }
                    }
                    let d=try statement("DELETE FROM sessions WHERE id=?"); defer { sqlite3_finalize(d) }
                    for id in obsolete { sqlite3_reset(d); sqlite3_clear_bindings(d); try text(id.uuidString,1,d); try step(d) }
                }
                let p = try statement("INSERT INTO sessions VALUES(?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET roots=excluded.roots,state=excluded.state,payload=excluded.payload")
                defer { sqlite3_finalize(p) }
                try text(session.id.uuidString,1,p); try text(Self.key(session.roots),2,p)
                sqlite3_bind_double(p,3,session.created.timeIntervalSince1970)
                var header = session; header.plan = nil
                try text(session.state.rawValue,4,p); try blob(header,5,p); try step(p)
                if let plan = session.plan {
                    let f=try statement("INSERT OR IGNORE INTO files VALUES(?,?,?)"); defer { sqlite3_finalize(f) }
                    for file in plan.files {
                        try autoreleasepool {
                            sqlite3_reset(f); sqlite3_clear_bindings(f)
                            try text(session.id.uuidString,1,f); try text(file.id,2,f); try blob(file,3,f); try step(f)
                        }
                    }
                    let q = try statement("INSERT INTO plans VALUES(?,?) ON CONFLICT(session) DO UPDATE SET payload=excluded.payload"); defer { sqlite3_finalize(q) }
                    try text(session.id.uuidString,1,q); try blob(OrganizationStoredPlan(plan),2,q); try step(q)
                }
            }
        }
    }
    func checkpoint(_ files: [OrganizationFile], sessionID: UUID) throws {
        try locked { try transaction {
            let p = try statement("INSERT INTO files VALUES(?,?,?) ON CONFLICT(session,id) DO UPDATE SET payload=excluded.payload"); defer { sqlite3_finalize(p) }
            for file in files {
                sqlite3_reset(p); sqlite3_clear_bindings(p)
                try text(sessionID.uuidString,1,p); try text(file.id,2,p); try blob(file,3,p); try step(p)
            }
        } }
    }
    func latest(roots: [URL]) throws -> OrganizationSession? {
        try locked {
            let p = try statement("SELECT payload FROM sessions WHERE roots=? AND state<>'applied' ORDER BY created DESC LIMIT 1"); defer { sqlite3_finalize(p) }
            try text(Self.key(roots),1,p)
            let result = sqlite3_step(p)
            if result == SQLITE_ROW { return try decode(OrganizationSession.self,0,p) }
            guard result == SQLITE_DONE else { throw Self.failure }
            let q=try statement("SELECT payload FROM sessions WHERE state<>'applied' ORDER BY created DESC"); defer { sqlite3_finalize(q) }
            while true {
                let state=sqlite3_step(q); if state == SQLITE_DONE { return nil }
                guard state == SQLITE_ROW else { throw Self.failure }
                var saved=try decode(OrganizationSession.self,0,q)
                if (try? saved.accepts(roots)) == true {
                    saved.roots=roots; saved.rootIDs=try roots.map { try OrganizationRoot($0).identity }
                    return saved
                }
            }
        }
    }
    func plan(sessionID: UUID) throws -> (value: PhotoOrganizationPlan?, rebuildsLegacyReview: Bool) {
        try locked {
            let p = try statement("SELECT payload FROM plans WHERE session=?"); defer { sqlite3_finalize(p) }
            try text(sessionID.uuidString,1,p); let result = sqlite3_step(p)
            if result == SQLITE_DONE { return (nil,false) }; guard result == SQLITE_ROW else { throw Self.failure }
            struct Version:Decodable { let schemaVersion:Int? }
            let version=try decode(Version.self,0,p)
            if version.schemaVersion == nil { return (nil,true) }
            // Early compact snapshots carried no immutable evidence binding.
            // Keep their checkpoints, but rebuild review evidence on resume.
            if let schema=version.schemaVersion,(1...3).contains(schema) {
                NSLog("PhotoMaster: older session schema version 1 detected for session %@; rebuilding review evidence on resume", sessionID.uuidString)
                return (nil,true)
            }
            guard version.schemaVersion == OrganizationStoredPlan.currentVersion else { throw OrganizationError.message(AppL10n.text("p7b11e3ed52de", source: "알 수 없는 검사 결과 버전입니다. 기록은 보존됩니다.")) }
            return (try decode(OrganizationStoredPlan.self,0,p).hydrate(files(sessionID:sessionID)),false)
        }
    }
    func files(sessionID: UUID) throws -> [OrganizationFile] {
        try locked {
            let p = try statement("SELECT payload FROM files WHERE session=? ORDER BY id"); defer { sqlite3_finalize(p) }
            try text(sessionID.uuidString,1,p); var output: [OrganizationFile] = []
            while true { let s=sqlite3_step(p); if s == SQLITE_DONE { break }; guard s == SQLITE_ROW else { throw Self.failure }; output.append(try autoreleasepool { try decode(OrganizationFile.self,0,p) }) }
            return output
        }
    }
    func saveReceipt(_ receipt: OrganizationOperationReceipt, entry: OrganizationOperationEntry? = nil) throws {
        try locked { try transaction {
            var header = receipt; header.entries = []
            let p = try statement("INSERT INTO operations VALUES(?,?,?,?) ON CONFLICT(id) DO UPDATE SET roots=excluded.roots,payload=excluded.payload"); defer { sqlite3_finalize(p) }
            try text(receipt.id.uuidString,1,p); try text(Self.key(receipt.roots),2,p); sqlite3_bind_double(p,3,receipt.created.timeIntervalSince1970)
            try blob(header,4,p); try step(p)
            let q = try statement("INSERT INTO operation_entries VALUES(?,?,?) ON CONFLICT(operation,id) DO UPDATE SET payload=excluded.payload"); defer { sqlite3_finalize(q) }
            for value in entry.map({ [$0] }) ?? receipt.entries {
                sqlite3_reset(q); sqlite3_clear_bindings(q)
                try text(receipt.id.uuidString,1,q); try text(value.id,2,q); try blob(value,3,q); try step(q)
            }
        } }
    }
    // Missing mount points cannot be realpath()'d. Foundation may have
    // displayed the same path without /private while the disk was connected.
    // This key can only find a pending receipt. Unlocking still needs volume
    // UUID and inode at the point of use.
    private static func offlineKey(_ location: URL) -> String {
        let path = location.standardizedFileURL.path
        for prefix in ["/private/tmp/", "/private/var/"] where path.hasPrefix(prefix) {
            return String(path.dropFirst("/private".count))
        }
        return path
    }

    func latestReceipt(roots: [URL]) throws -> OrganizationOperationReceipt? {
        try locked {
            guard !roots.isEmpty else { return nil }
            let live = roots.map { try? OrganizationRoot($0).identity }
            let volumes = roots.map { try? URL(fileURLWithPath:$0.path).resourceValues(forKeys:[.volumeUUIDStringKey]).volumeUUIDString }
            let p = try statement("SELECT payload FROM operations ORDER BY created DESC, rowid DESC")
            defer { sqlite3_finalize(p) }
            // Inspect status in SQLite so a completed 400k-file operation does
            // not need to be decoded just to find an earlier unfinished one.
            let pending = try statement("""
                SELECT 1 FROM operation_entries WHERE operation=?
                  AND json_extract(CAST(payload AS TEXT),'$.kind')='moved'
                  AND json_extract(CAST(payload AS TEXT),'$.state') NOT IN ('planned','restored','copied')
                LIMIT 1
                """)
            defer { sqlite3_finalize(pending) }
            var matched: OrganizationOperationReceipt?
            while true {
                let state = sqlite3_step(p)
                if state == SQLITE_DONE { break }
                guard state == SQLITE_ROW else { throw Self.failure }
                var candidate = try decode(OrganizationOperationReceipt.self,0,p)
                guard candidate.roots.count == roots.count, candidate.rootIDs.count == roots.count,
                      candidate.volumeIDs.count == roots.count else { continue }
                // A missing disk can wait at its last known path. For a connected
                // disk the path alone must never override a different identity.
                guard roots.indices.allSatisfy({ i in
                    let samePath = Self.offlineKey(roots[i]) == Self.offlineKey(candidate.roots[i])
                    guard let id = live[i] else { return samePath }
                    guard let volume = candidate.volumeIDs[i] else {
                        return samePath && id == candidate.rootIDs[i]
                    }
                    return volume == volumes[i] && id.inode == candidate.rootIDs[i].inode
                }) else { continue }
                candidate.roots = roots
                for i in roots.indices { if let id = live[i] { candidate.rootIDs[i] = id } }
                if matched == nil { matched = candidate }
                if candidate.hasPendingFolderRecovery { matched = candidate; break }
                guard candidate.disposition == .folder else { continue }
                sqlite3_reset(pending)
                try text(candidate.id.uuidString,1,pending)
                let result = sqlite3_step(pending)
                if result == SQLITE_ROW { matched = candidate; break }
                guard result == SQLITE_DONE else { throw Self.failure }
            }
            guard var value=matched else { return nil }
            let q = try statement("SELECT payload FROM operation_entries WHERE operation=? ORDER BY id"); defer { sqlite3_finalize(q) }
            try text(value.id.uuidString,1,q)
            while true { let s=sqlite3_step(q); if s == SQLITE_DONE { break }; guard s == SQLITE_ROW else { throw Self.failure }; value.entries.append(try decode(OrganizationOperationEntry.self,0,q)) }
            return value
        }
    }
}

/// Lock keys use volume and directory identity, so a mount-point rename does not
/// allow a second process to mutate the same source. Descriptors own lock lifetime.
final class OrganizationRootLocks: @unchecked Sendable {
    private var descriptors: [Int32] = []
    init(session: OrganizationSession, directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions:0o700])
        let keys = session.rootIDs.indices.map { i in
            let root = session.rootIDs[i]
            return "\(session.volumeIDs[i] ?? "device:\(root.device)"):\(root.inode)"
        }.sorted()
        do {
            for key in keys {
                let name = SHA256.hash(data:Data(key.utf8)).map { String(format:"%02x",$0) }.joined()
                let fd = open(directory.appendingPathComponent(name).path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC,0o600)
                guard fd >= 0 else { throw OrganizationError.message(AppL10n.text("pd7f4091ca425", source: "작업 잠금을 만들 수 없습니다.")) }
                guard flock(fd,LOCK_EX | LOCK_NB) == 0 else { close(fd); throw OrganizationError.message(AppL10n.text("pd30fa127d929", source: "같은 폴더를 다른 PhotoMaster 작업에서 사용 중입니다.")) }
                descriptors.append(fd)
            }
        } catch { for fd in descriptors { close(fd) }; descriptors=[]; throw error }
    }
    deinit { for fd in descriptors { flock(fd,LOCK_UN); close(fd) } }
}
