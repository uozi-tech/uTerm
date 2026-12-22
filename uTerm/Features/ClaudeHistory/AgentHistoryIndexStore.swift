import CryptoKit
import Foundation
import SQLite3

/// 每台主机一份本地 SQLite（WAL 模式）会话索引库，存在 `Caches/AgentHistoryIndex/<sha256>.sqlite`。
///
/// 职责：
/// - 持久化所有工具的会话文件列表、已读元数据（标题、来源、目录、分支、最后一条消息时间、续聊链、额度）以及单调递增的
///   `live_activity_at`；
/// - 打开侧栏第一帧直接按 `effective_activity DESC`（最后一条消息时间与实时活跃时间取大者）读取，彻底消除
///   「按文件系统 mtime 切页、UI 再按消息时间重排」导致的乱序与翻页倒插队；
/// - 增量事务 upsert，不再每次一条元数据读完就整包序列化覆写 JSON；
/// - 库损坏、格式版本升级或不可读时自动删库重建，不影响正常使用。
///
/// 不进 SwiftData / CloudKit，不依赖 AppKit / UIKit，macOS 与 iOS 共用。
nonisolated final class AgentHistoryIndexStore: @unchecked Sendable {
    /// 数据库结构版本（`PRAGMA user_version`）。表结构有不兼容变更、或者哪些会话要列的规则变了时加一，旧库自动重建
    ///（没变的记录不会重读，旧库里存着的 `is_listed` 会一直用下去）。2：不列 Agent 自己起的会话。
    static let schemaVersion: Int32 = 2
    /// 磁盘上最多保留多少台主机的索引库；超出时按最近使用顺序删掉最旧的。
    static let capacity = 8

    static var defaultDirectory: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("AgentHistoryIndex", isDirectory: true)
    }

    struct Snapshot: Sendable {
        var projects: [AgentHistoryProject]
        var availableTools: [AgentHistoryTool]
        var listedFiles: [AgentHistorySessionFile]
        var metadata: [String: AgentHistorySessionMetadata]
        var metadataKeys: [String: AgentHistorySessionFile.CacheKey]
        var liveActivity: [String: Date]
        var shownRows: Int
    }

    let directory: URL?
    private let lock = NSLock()

    init(directory: URL?) {
        self.directory = directory
    }

    func closeAll() {}

    func fileURL(for key: String) -> URL? {
        guard let directory else { return nil }
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(digest + ".sqlite")
    }

    /// 读取该主机的完整索引快照。库不存在、损坏、版本不匹配或键不一致时返回 nil（坏库会被清掉）。
    func load(key: String) -> Snapshot? {
        guard let url = fileURL(for: key), FileManager.default.fileExists(atPath: url.path) else { return nil }
        lock.lock()
        defer { lock.unlock() }
        do {
            let db = try Database(url: url, createIfMissing: false)
            guard let stored = try db.readSnapshot(expectedKey: key) else {
                db.close()
                Self.removeDatabaseFiles(at: url)
                return nil
            }
            db.close()
            return stored
        } catch {
            Self.removeDatabaseFiles(at: url)
            return nil
        }
    }

    /// 把快照增量同步进对应主机的 SQLite 库，同时清理超过 `capacity` 的旧主机库文件。
    func save(writes: [String: Snapshot], keepingKeys keep: [String]) {
        guard let directory, !writes.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (key, snapshot) in writes {
            guard let url = fileURL(for: key) else { continue }
            do {
                let db = try Database(url: url, createIfMissing: true)
                defer { db.close() }
                try db.write(snapshot: snapshot, key: key)
            } catch {
                // 写入失败（例如库损坏）：删掉重来一次。
                Self.removeDatabaseFiles(at: url)
                if let rebuilt = try? Database(url: url, createIfMissing: true) {
                    defer { rebuilt.close() }
                    try? rebuilt.write(snapshot: snapshot, key: key)
                }
            }
        }
        let keepBases = Set(keep.compactMap { fileURL(for: $0)?.lastPathComponent })
        pruneLocked(directory: directory, keepingFileNames: keepBases)
    }

    func removeAll() {
        lock.lock()
        if let directory {
            try? FileManager.default.removeItem(at: directory)
        }
        lock.unlock()
    }

    // MARK: - 内部清理

    private func pruneLocked(directory: URL, keepingFileNames keep: Set<String>) {
        guard !keep.isEmpty else { return }
        let manager = FileManager.default
        let files = (try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in files {
            let name = file.lastPathComponent
            let base: String?
            if name.hasSuffix(".sqlite-wal") {
                base = String(name.dropLast("-wal".count))
            } else if name.hasSuffix(".sqlite-shm") {
                base = String(name.dropLast("-shm".count))
            } else if name.hasSuffix(".sqlite") {
                base = name
            } else {
                base = nil
            }
            if let base, !keep.contains(base) {
                try? manager.removeItem(at: file)
            }
        }
    }

    private static func removeDatabaseFiles(at url: URL) {
        let manager = FileManager.default
        try? manager.removeItem(at: url)
        try? manager.removeItem(at: URL(fileURLWithPath: url.path + "-wal"))
        try? manager.removeItem(at: URL(fileURLWithPath: url.path + "-shm"))
    }
}

// MARK: - 单库 SQLite 读写

nonisolated private extension AgentHistoryIndexStore {
    nonisolated final class Database {
        private var handle: OpaquePointer?
        private static let encoder = JSONEncoder()
        private static let decoder = JSONDecoder()

        init(url: URL, createIfMissing: Bool) throws {
            var flags: Int32 = SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
            if createIfMissing { flags |= SQLITE_OPEN_CREATE }
            #if os(iOS)
            flags |= SQLITE_OPEN_FILEPROTECTION_COMPLETEUNTILFIRSTUSERAUTHENTICATION
            #endif
            var db: OpaquePointer?
            let opened = sqlite3_open_v2(url.path, &db, flags, nil)
            handle = db
            guard opened == SQLITE_OK, db != nil else {
                let err = Self.error(db, opened)
                sqlite3_close_v2(db)
                handle = nil
                throw err
            }
            try exec("PRAGMA busy_timeout = 3000")
            try exec("PRAGMA temp_store = MEMORY")

            if createIfMissing {
                try exec("PRAGMA journal_mode = WAL")
                try exec("PRAGMA synchronous = NORMAL")
            }

            let version = try readUserVersion()
            if version == 0 {
                guard createIfMissing else {
                    throw SQLiteError(code: SQLITE_NOTADB, message: "uninitialized index")
                }
                try createSchema()
            } else if version != AgentHistoryIndexStore.schemaVersion {
                throw SQLiteError(code: SQLITE_SCHEMA, message: "schema mismatch: \(version)")
            }
        }

        deinit {
            close()
        }

        func close() {
            guard let handle else { return }
            sqlite3_close_v2(handle)
            self.handle = nil
        }

        private func readUserVersion() throws -> Int32 {
            var version: Int32 = 0
            try query("PRAGMA user_version") { row in
                version = Int32(row.integer(0))
            }
            return version
        }

        private func createSchema() throws {
            try exec("""
                BEGIN IMMEDIATE;
                CREATE TABLE IF NOT EXISTS host_meta (
                    key TEXT PRIMARY KEY,
                    value TEXT NOT NULL
                );
                CREATE TABLE IF NOT EXISTS projects (
                    tool TEXT NOT NULL,
                    id TEXT NOT NULL,
                    path TEXT NOT NULL,
                    directory TEXT,
                    modified_at REAL,
                    PRIMARY KEY (tool, id)
                );
                CREATE TABLE IF NOT EXISTS sessions (
                    path TEXT PRIMARY KEY,
                    tool TEXT NOT NULL,
                    session_id TEXT NOT NULL,
                    session_id_lower TEXT NOT NULL,
                    project_id TEXT NOT NULL,
                    project_path TEXT NOT NULL,
                    project_dir TEXT,
                    project_mtime REAL,
                    size INTEGER NOT NULL,
                    mtime REAL NOT NULL,
                    has_metadata INTEGER NOT NULL,
                    metadata_size INTEGER,
                    metadata_mtime REAL,
                    title TEXT,
                    is_listed INTEGER,
                    last_dir TEXT,
                    resume_dir TEXT,
                    git_branch TEXT,
                    last_message_at REAL,
                    live_activity_at REAL,
                    effective_activity REAL NOT NULL,
                    continued_in TEXT,
                    rate_limits_json BLOB,
                    rate_limits_at REAL
                );
                CREATE INDEX IF NOT EXISTS idx_sessions_order
                    ON sessions(effective_activity DESC, tool ASC, path ASC);
                CREATE INDEX IF NOT EXISTS idx_sessions_tool_sid
                    ON sessions(tool, session_id_lower);
                CREATE INDEX IF NOT EXISTS idx_sessions_continued
                    ON sessions(tool, continued_in) WHERE continued_in IS NOT NULL;
                PRAGMA user_version = \(AgentHistoryIndexStore.schemaVersion);
                COMMIT;
                """)
        }

        func readSnapshot(expectedKey: String) throws -> Snapshot? {
            var meta: [String: String] = [:]
            try query("SELECT key, value FROM host_meta") { row in
                if let k = row.text(0), let v = row.text(1) { meta[k] = v }
            }
            guard meta["cache_key"] == expectedKey else { return nil }
            let availableTools: [AgentHistoryTool] = (meta["available_tools"] ?? "")
                .split(separator: ",")
                .compactMap { AgentHistoryTool(rawValue: String($0)) }
            let shownRows = Int(meta["shown_rows"] ?? "") ?? 0

            var projects: [AgentHistoryProject] = []
            try query("SELECT tool, id, path, directory, modified_at FROM projects") { row in
                guard let toolRaw = row.text(0), let tool = AgentHistoryTool(rawValue: toolRaw),
                      let id = row.text(1), let path = row.text(2) else { return }
                let directory = row.text(3)
                let modifiedAt = row.optionalDouble(4).map(Date.init(timeIntervalSinceReferenceDate:))
                projects.append(AgentHistoryProject(id: id, path: path, modifiedAt: modifiedAt, directory: directory, tool: tool))
            }
            projects.sort(by: AgentHistoryProject.newestFirst)

            var listedFiles: [AgentHistorySessionFile] = []
            var metadata: [String: AgentHistorySessionMetadata] = [:]
            var metadataKeys: [String: AgentHistorySessionFile.CacheKey] = [:]
            var liveActivity: [String: Date] = [:]

            try query("""
                SELECT path, tool, session_id, project_id, project_path, project_dir, project_mtime,
                       size, mtime, has_metadata, metadata_size, metadata_mtime,
                       title, is_listed, last_dir, resume_dir, git_branch,
                       last_message_at, live_activity_at, continued_in, rate_limits_json, rate_limits_at
                FROM sessions
                ORDER BY effective_activity DESC, tool ASC, path ASC
                """) { row in
                guard let path = row.text(0),
                      let toolRaw = row.text(1), let tool = AgentHistoryTool(rawValue: toolRaw),
                      let sessionID = row.text(2),
                      let projectID = row.text(3),
                      let projectPath = row.text(4) else { return }
                let projectDir = row.text(5)
                let projectMtime = row.optionalDouble(6).map(Date.init(timeIntervalSinceReferenceDate:))
                let size = UInt64(max(0, row.integer(7)))
                let mtime = Date(timeIntervalSinceReferenceDate: row.double(8))
                let project = AgentHistoryProject(id: projectID, path: projectPath, modifiedAt: projectMtime,
                                                  directory: projectDir, tool: tool)
                let file = AgentHistorySessionFile(sessionID: sessionID, project: project, path: path,
                                                   size: size, modifiedAt: mtime)
                listedFiles.append(file)

                if row.integer(9) != 0 {
                    let isListed = row.integer(13) != 0
                    let lastMessageAt = row.optionalDouble(17).map(Date.init(timeIntervalSinceReferenceDate:))
                    let rateLimits: AgentRateLimits? = row.data(20).flatMap { try? Self.decoder.decode(AgentRateLimits.self, from: $0) }
                    let rateLimitsAt = row.optionalDouble(21).map(Date.init(timeIntervalSinceReferenceDate:))
                    metadata[path] = AgentHistorySessionMetadata(
                        title: row.text(12),
                        isListed: isListed,
                        lastDirectory: row.text(14),
                        resumeDirectory: row.text(15),
                        gitBranch: row.text(16),
                        lastActivity: lastMessageAt,
                        continuedIn: row.text(19),
                        rateLimits: rateLimits,
                        rateLimitsAt: rateLimitsAt)
                    if !row.isNull(10), !row.isNull(11) {
                        let mSize = UInt64(max(0, row.integer(10)))
                        let mMtime = Date(timeIntervalSinceReferenceDate: row.double(11))
                        metadataKeys[path] = AgentHistorySessionFile.CacheKey(path: path, size: mSize, modifiedAt: mMtime)
                    }
                }
                if let live = row.optionalDouble(18) {
                    liveActivity[path] = Date(timeIntervalSinceReferenceDate: live)
                }
            }

            return Snapshot(projects: projects, availableTools: availableTools, listedFiles: listedFiles,
                            metadata: metadata, metadataKeys: metadataKeys, liveActivity: liveActivity,
                            shownRows: shownRows)
        }

        func write(snapshot: Snapshot, key: String) throws {
            try exec("BEGIN IMMEDIATE")
            do {
                let upsertMeta = try prepare("INSERT OR REPLACE INTO host_meta (key, value) VALUES (?, ?)")
                try upsertMeta.step([.text("cache_key"), .text(key)])
                try upsertMeta.step([.text("available_tools"), .text(snapshot.availableTools.map(\.rawValue).joined(separator: ","))])
                try upsertMeta.step([.text("shown_rows"), .text(String(snapshot.shownRows))])
                try upsertMeta.step([.text("updated_at"), .text(String(Date().timeIntervalSinceReferenceDate))])

                try exec("DELETE FROM projects")
                let insertProject = try prepare("""
                    INSERT OR REPLACE INTO projects (tool, id, path, directory, modified_at)
                    VALUES (?, ?, ?, ?, ?)
                    """)
                for project in snapshot.projects {
                    try insertProject.step([
                        .text(project.tool.rawValue),
                        .text(project.id),
                        .text(project.path),
                        project.directory.map(Binding.text) ?? .null,
                        project.modifiedAt.map { .double($0.timeIntervalSinceReferenceDate) } ?? .null,
                    ])
                }

                // 找出库里已存在但本次列表不再包含的路径，仅删除已不存在的。
                var existingPaths = Set<String>()
                try query("SELECT path FROM sessions") { row in
                    if let path = row.text(0) { existingPaths.insert(path) }
                }
                let incomingPaths = Set(snapshot.listedFiles.map(\.path))
                let removed = existingPaths.subtracting(incomingPaths)
                if !removed.isEmpty {
                    let deleteStmt = try prepare("DELETE FROM sessions WHERE path = ?")
                    for path in removed { try deleteStmt.step([.text(path)]) }
                }

                let upsertSession = try prepare("""
                    INSERT OR REPLACE INTO sessions (
                        path, tool, session_id, session_id_lower, project_id, project_path, project_dir, project_mtime,
                        size, mtime, has_metadata, metadata_size, metadata_mtime,
                        title, is_listed, last_dir, resume_dir, git_branch,
                        last_message_at, live_activity_at, effective_activity, continued_in, rate_limits_json, rate_limits_at
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """)
                for file in snapshot.listedFiles {
                    let info = snapshot.metadata[file.path]
                    let keyInfo = snapshot.metadataKeys[file.path]
                    let live = snapshot.liveActivity[file.path]
                    let mtimeRef = file.modifiedAt.timeIntervalSinceReferenceDate
                    let baseActivity = info?.lastActivity?.timeIntervalSinceReferenceDate ?? mtimeRef
                    let effective = max(baseActivity, live?.timeIntervalSinceReferenceDate ?? -Double.greatestFiniteMagnitude)
                    let limitsBlob: Data? = info?.rateLimits.flatMap { try? Self.encoder.encode($0) }
                    try upsertSession.step([
                        .text(file.path),
                        .text(file.tool.rawValue),
                        .text(file.sessionID),
                        .text(file.sessionID.lowercased()),
                        .text(file.project.id),
                        .text(file.project.path),
                        file.project.directory.map(Binding.text) ?? .null,
                        file.project.modifiedAt.map { .double($0.timeIntervalSinceReferenceDate) } ?? .null,
                        .integer(Int64(bitPattern: file.size)),
                        .double(mtimeRef),
                        .integer(info != nil ? 1 : 0),
                        keyInfo.map { .integer(Int64(bitPattern: $0.size)) } ?? .null,
                        keyInfo.map { .double($0.modifiedAt.timeIntervalSinceReferenceDate) } ?? .null,
                        info?.title.map(Binding.text) ?? .null,
                        info.map { .integer($0.isListed ? 1 : 0) } ?? .null,
                        info?.lastDirectory.map(Binding.text) ?? .null,
                        info?.resumeDirectory.map(Binding.text) ?? .null,
                        info?.gitBranch.map(Binding.text) ?? .null,
                        info?.lastActivity.map { .double($0.timeIntervalSinceReferenceDate) } ?? .null,
                        live.map { .double($0.timeIntervalSinceReferenceDate) } ?? .null,
                        .double(effective),
                        info?.continuedIn.map(Binding.text) ?? .null,
                        limitsBlob.map(Binding.blob) ?? .null,
                        info?.rateLimitsAt.map { .double($0.timeIntervalSinceReferenceDate) } ?? .null,
                    ])
                }
                try exec("COMMIT")
            } catch {
                try? exec("ROLLBACK")
                throw error
            }
        }

        // MARK: SQLite 底层封装

        nonisolated enum Binding {
            case null
            case text(String)
            case integer(Int64)
            case double(Double)
            case blob(Data)
        }

        nonisolated final class Statement {
            private let statement: OpaquePointer
            private let db: OpaquePointer?

            init(statement: OpaquePointer, db: OpaquePointer?) {
                self.statement = statement
                self.db = db
            }

            deinit {
                sqlite3_finalize(statement)
            }

            func step(_ bindings: [Binding]) throws {
                try run(bindings) { _ in }
            }

            func run(_ bindings: [Binding], row: (Row) throws -> Void) throws {
                sqlite3_reset(statement)
                sqlite3_clear_bindings(statement)
                let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                for (offset, binding) in bindings.enumerated() {
                    let index = Int32(offset + 1)
                    let rc: Int32
                    switch binding {
                    case .null: rc = sqlite3_bind_null(statement, index)
                    case .text(let s): rc = sqlite3_bind_text(statement, index, s, -1, transient)
                    case .integer(let i): rc = sqlite3_bind_int64(statement, index, i)
                    case .double(let d): rc = sqlite3_bind_double(statement, index, d)
                    case .blob(let data):
                        rc = data.withUnsafeBytes {
                            sqlite3_bind_blob(statement, index, $0.baseAddress, Int32($0.count), transient)
                        }
                    }
                    guard rc == SQLITE_OK else { throw Database.error(db, rc) }
                }
                defer { sqlite3_reset(statement) }
                while true {
                    let step = sqlite3_step(statement)
                    if step == SQLITE_DONE { return }
                    guard step == SQLITE_ROW else { throw Database.error(db, step) }
                    try row(Row(statement: statement))
                }
            }
        }

        nonisolated struct Row {
            let statement: OpaquePointer

            func isNull(_ column: Int) -> Bool { sqlite3_column_type(statement, Int32(column)) == SQLITE_NULL }

            func text(_ column: Int) -> String? {
                guard !isNull(column), let pointer = sqlite3_column_text(statement, Int32(column)) else { return nil }
                let count = Int(sqlite3_column_bytes(statement, Int32(column)))
                return String(decoding: UnsafeBufferPointer(start: pointer, count: count), as: UTF8.self)
            }

            func data(_ column: Int) -> Data? {
                guard !isNull(column) else { return nil }
                let pointer = sqlite3_column_blob(statement, Int32(column))
                let count = Int(sqlite3_column_bytes(statement, Int32(column)))
                guard count > 0, let pointer else { return Data() }
                return Data(bytes: pointer, count: count)
            }

            func integer(_ column: Int) -> Int64 { sqlite3_column_int64(statement, Int32(column)) }
            func double(_ column: Int) -> Double { sqlite3_column_double(statement, Int32(column)) }
            func optionalDouble(_ column: Int) -> Double? { isNull(column) ? nil : double(column) }
        }

        private func exec(_ sql: String) throws {
            let rc = sqlite3_exec(handle, sql, nil, nil, nil)
            guard rc == SQLITE_OK else { throw Self.error(handle, rc) }
        }

        private func prepare(_ sql: String) throws -> Statement {
            var stmt: OpaquePointer?
            let rc = sqlite3_prepare_v2(handle, sql, -1, &stmt, nil)
            guard rc == SQLITE_OK, let stmt else { throw Self.error(handle, rc) }
            return Statement(statement: stmt, db: handle)
        }

        private func query(_ sql: String, _ bindings: [Binding] = [], row: (Row) throws -> Void) throws {
            let stmt = try prepare(sql)
            try stmt.run(bindings, row: row)
        }

        private static func error(_ db: OpaquePointer?, _ code: Int32) -> SQLiteError {
            let message = db.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) } ?? String(cString: sqlite3_errstr(code))
            return SQLiteError(code: code, message: message)
        }
    }
}
