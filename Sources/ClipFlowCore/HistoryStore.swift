import Foundation
import CryptoKit
import CSQLite
import Darwin
import UniformTypeIdentifiers

public struct HistoryImageResource: Sendable {
    public let url: URL
    public let fingerprint: String
    public let isRTFD: Bool
}

public struct CompletedRichTextImages: Sendable {
    public let snapshot: PasteboardSnapshot
    public let imageCount: Int
    public init(snapshot: PasteboardSnapshot, imageCount: Int) { self.snapshot = snapshot; self.imageCount = imageCount }
}

public struct HistoryRecord: Identifiable, Codable, Sendable {
    public let id: UUID
    public let fingerprint: String
    public let copiedAt: Date
    public let sourceBundleID: String?
    public let snapshot: PasteboardSnapshot
    public init(id: UUID, fingerprint: String, copiedAt: Date, sourceBundleID: String?, snapshot: PasteboardSnapshot) {
        self.id = id; self.fingerprint = fingerprint; self.copiedAt = copiedAt
        self.sourceBundleID = sourceBundleID; self.snapshot = snapshot
    }
}

public struct HistoryStorageStats: Codable, Sendable {
    public let recordCount: Int
    public let blobCount: Int
    public let blobBytes: Int64
    public let databaseBytes: Int64
    public var totalBytes: Int64 { blobBytes + databaseBytes }
}

public enum HistoryStoreError: Error, LocalizedError, Equatable {
    case unsupportedSchema(Int)
    case incompatibleDatabase
    case database(operation: String, code: Int32)
    case fileIO(operation: String)
    case invalidSnapshot
    case snapshotTooLarge
    case invalidLimit
    case corruptIndex
    case missingBlob
    case corruptBlob
    case sortSequenceExhausted

    public var errorDescription: String? {
        switch self {
        case let .unsupportedSchema(version):
            return "历史数据库版本 \(version) 不受此版本支持；原数据库未迁移或覆盖。"
        case .incompatibleDatabase: return "该存储位置已有其他数据库，已拒绝覆盖。"
        case let .database(operation, code): return "历史数据库\(operation)失败（SQLite \(code)），请检查磁盘和存储位置。"
        case let .fileIO(operation): return "历史数据文件\(operation)失败；未静默删除历史。"
        case .invalidSnapshot: return "该剪贴板快照为空、敏感或结构无效，未保存。"
        case .snapshotTooLarge: return "快照超过本版本可物化的 64 MiB 限制，未保存部分内容。"
        case .invalidLimit: return "历史读取条数不能为负数。"
        case .corruptIndex: return "历史索引或数据描述损坏；原文件已保留，请先备份存储目录。"
        case .missingBlob: return "历史引用的数据文件缺失；原索引已保留，请恢复备份。"
        case .corruptBlob: return "历史数据文件长度或校验不符；原文件已保留，请恢复备份。"
        case .sortSequenceExhausted: return "历史排序序号已耗尽，已停止写入。"
        }
    }
}

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

private final class HistoryStatement {
    private let database: OpaquePointer
    private let statement: OpaquePointer

    init(database: OpaquePointer, sql: String) throws {
        self.database = database
        var result: OpaquePointer?
        let code = sqlite3_prepare_v2(database, sql, -1, &result, nil)
        guard code == SQLITE_OK, let result else {
            if let result { sqlite3_finalize(result) }
            throw HistoryStoreError.database(operation: "准备查询", code: code)
        }
        statement = result
    }
    deinit { sqlite3_finalize(statement) }

    func bind(_ value: String?, at index: Int32) throws {
        let code: Int32
        if let value {
            guard value.utf8.count <= Int(Int32.max) else { throw HistoryStoreError.invalidSnapshot }
            code = value.utf8CString.withUnsafeBufferPointer {
                sqlite3_bind_text(statement, index, $0.baseAddress, Int32($0.count - 1), sqliteTransient)
            }
        } else { code = sqlite3_bind_null(statement, index) }
        guard code == SQLITE_OK else { throw HistoryStoreError.database(operation: "绑定参数", code: code) }
    }
    func bind(_ value: Int64, at index: Int32) throws {
        let code = sqlite3_bind_int64(statement, index, value)
        guard code == SQLITE_OK else { throw HistoryStoreError.database(operation: "绑定参数", code: code) }
    }
    func bind(_ value: Double, at index: Int32) throws {
        let code = sqlite3_bind_double(statement, index, value)
        guard code == SQLITE_OK else { throw HistoryStoreError.database(operation: "绑定参数", code: code) }
    }
    @discardableResult func next() throws -> Bool {
        let code = sqlite3_step(statement)
        if code == SQLITE_ROW { return true }
        if code == SQLITE_DONE { return false }
        throw HistoryStoreError.database(operation: "执行查询", code: code)
    }
    func text(at index: Int32) throws -> String {
        guard sqlite3_column_type(statement, index) == SQLITE_TEXT,
              let bytes = sqlite3_column_text(statement, index),
              let value = String(bytes: UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(statement, index))), encoding: .utf8)
        else { throw HistoryStoreError.corruptIndex }
        return value
    }
    func optionalText(at index: Int32) throws -> String? {
        if sqlite3_column_type(statement, index) == SQLITE_NULL { return nil }
        return try text(at: index)
    }
    func integer(at index: Int32) throws -> Int64 {
        guard sqlite3_column_type(statement, index) == SQLITE_INTEGER else { throw HistoryStoreError.corruptIndex }
        return sqlite3_column_int64(statement, index)
    }
    func number(at index: Int32) throws -> Double {
        let type = sqlite3_column_type(statement, index)
        guard type == SQLITE_FLOAT || type == SQLITE_INTEGER else { throw HistoryStoreError.corruptIndex }
        let value = sqlite3_column_double(statement, index)
        guard value.isFinite else { throw HistoryStoreError.corruptIndex }
        return value
    }
}

private final class HistoryDatabase {
    let handle: OpaquePointer

    init(url: URL) throws {
        var opened: OpaquePointer?
        let code = sqlite3_open_v2(url.path, &opened, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        guard code == SQLITE_OK, let opened else {
            if let opened { sqlite3_close_v2(opened) }
            throw HistoryStoreError.database(operation: "打开", code: code)
        }
        handle = opened
        sqlite3_busy_timeout(handle, 5_000)
    }
    deinit { sqlite3_close_v2(handle) }

    func execute(_ sql: String) throws {
        var message: UnsafeMutablePointer<CChar>?
        let code = sqlite3_exec(handle, sql, nil, nil, &message)
        if let message { sqlite3_free(message) }
        guard code == SQLITE_OK else { throw HistoryStoreError.database(operation: "事务或配置", code: code) }
    }
    func prepare(_ sql: String) throws -> HistoryStatement { try HistoryStatement(database: handle, sql: sql) }

    func scalarInteger(_ sql: String) throws -> Int64 {
        let query = try prepare(sql)
        guard try query.next() else { throw HistoryStoreError.corruptIndex }
        return try query.integer(at: 0)
    }
    func scalarText(_ sql: String) throws -> String {
        let query = try prepare(sql)
        guard try query.next() else { throw HistoryStoreError.corruptIndex }
        return try query.text(at: 0)
    }

    func transaction<T>(_ work: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let result = try work()
            try execute("COMMIT")
            return result
        } catch {
            // Covers COMMIT failures too. sqlite3_exec errors never include bound payloads.
            try? execute("ROLLBACK")
            throw error
        }
    }
}

private struct HistoryManifest: Codable {
    let version: Int
    let items: [Item]
    struct Item: Codable { let representations: [Representation] }
    struct Representation: Codable {
        let type: String
        let hash: String
        let length: Int
    }
}

/// SQLite metadata and immutable, content-addressed binary files. No age/capacity
/// eviction is performed. Failed writes may leave unreferenced blobs; they are kept
/// for safe recovery rather than automatically deleting files after a crash.
/// delete/clear remove records, but intentionally retain blob files in M1. This is
/// logical deletion, not secure erasure; the UI must disclose that distinction.
public actor HistoryStore {
    private static let schemaVersion = 6
    private static let applicationID: Int64 = 0x43464C57
    private static let maximumSnapshotBytes = 64 * 1024 * 1024
    private let directory: URL
    private let blobDirectory: URL
    private let databaseURL: URL
    private let database: HistoryDatabase
    private var beforeCommitHookForTesting: (@Sendable () -> Void)?

    public init(directory: URL) throws {
        guard directory.isFileURL else { throw HistoryStoreError.fileIO(operation: "创建目录") }
        self.directory = directory.standardizedFileURL
        blobDirectory = self.directory.appendingPathComponent("blobs", isDirectory: true)
        databaseURL = self.directory.appendingPathComponent("history.sqlite3")
        do {
            try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try FileManager.default.createDirectory(at: blobDirectory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: self.directory.path)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blobDirectory.path)
        } catch { throw HistoryStoreError.fileIO(operation: "创建受保护目录") }
        let opened = try HistoryDatabase(url: databaseURL)
        database = opened
        let version = Int(try opened.scalarInteger("PRAGMA user_version"))
        guard version <= Self.schemaVersion else { throw HistoryStoreError.unsupportedSchema(version) }
        let application = try opened.scalarInteger("PRAGMA application_id")
        if version == 0 {
            let tableCount = try opened.scalarInteger("SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'")
            guard tableCount == 0, application == 0 else {
                throw HistoryStoreError.incompatibleDatabase
            }
        } else {
            guard (1...Self.schemaVersion).contains(version) else { throw HistoryStoreError.unsupportedSchema(version) }
            guard application == Self.applicationID else { throw HistoryStoreError.incompatibleDatabase }
        }
        // Validate ownership/version before changing the existing database's journal mode.
        guard try opened.scalarText("PRAGMA journal_mode=WAL").lowercased() == "wal" else {
            throw HistoryStoreError.database(operation: "启用 WAL", code: SQLITE_ERROR)
        }
        try opened.execute("PRAGMA synchronous=FULL")
        try opened.execute("PRAGMA foreign_keys=ON")
        if version == 0 {
            try opened.transaction {
                try opened.execute("CREATE TABLE history (id TEXT PRIMARY KEY NOT NULL, fingerprint TEXT UNIQUE NOT NULL, copied_at REAL NOT NULL, source_bundle_id TEXT, sort_index INTEGER UNIQUE NOT NULL CHECK(sort_index > 0), manifest TEXT NOT NULL)")
                try opened.execute("CREATE TABLE store_state (key TEXT PRIMARY KEY NOT NULL, value INTEGER NOT NULL)")
                try opened.execute("INSERT INTO store_state(key,value) VALUES('sort_sequence',0)")
                try opened.execute("PRAGMA application_id=\(Self.applicationID)")
                try opened.execute("PRAGMA user_version=1")
            }
        }
        if version < 2 {
            try opened.transaction {
                try opened.execute("ALTER TABLE history ADD COLUMN pinned_rank INTEGER NOT NULL DEFAULT 0")
                try opened.execute("PRAGMA user_version=2")
            }
        }
        if version < 3 {
            try opened.transaction {
                let pins = try opened.prepare("SELECT id FROM history WHERE pinned_rank>0 ORDER BY pinned_rank ASC,sort_index ASC")
                var identifiers: [String] = []
                while try pins.next() { identifiers.append(try pins.text(at: 0)) }
                var sequence = try opened.scalarInteger("SELECT value FROM store_state WHERE key='sort_sequence'")
                guard sequence <= Int64.max - Int64(identifiers.count) else { throw HistoryStoreError.sortSequenceExhausted }
                for id in identifiers {
                    sequence += 1
                    let move = try opened.prepare("UPDATE history SET sort_index=? WHERE id=?")
                    try move.bind(sequence, at: 1)
                    try move.bind(id, at: 2)
                    _ = try move.next()
                }
                let advance = try opened.prepare("UPDATE store_state SET value=? WHERE key='sort_sequence'")
                try advance.bind(sequence, at: 1)
                _ = try advance.next()
                try opened.execute("UPDATE history SET pinned_rank=0")
                try opened.execute("PRAGMA user_version=3")
            }
        }
        if version < 4 {
            try opened.transaction {
                try opened.execute("CREATE TABLE prepared_history (history_id TEXT PRIMARY KEY NOT NULL REFERENCES history(id) ON DELETE CASCADE,source_fingerprint TEXT NOT NULL,fingerprint TEXT NOT NULL,manifest TEXT NOT NULL,image_count INTEGER NOT NULL CHECK(image_count>0))")
                try opened.execute("PRAGMA user_version=4")
            }
        }
        if version < 5 {
            try opened.transaction {
                try opened.execute("ALTER TABLE history ADD COLUMN content_key TEXT")
                try opened.execute("CREATE INDEX history_content_key ON history(content_key)")
                try opened.execute("PRAGMA user_version=5")
            }
        }
        if version < 6 {
            try opened.transaction {
                // A restart between the database commit and saving fixed slots in
                // UserDefaults must still resolve the old fixed record IDs.
                try opened.execute("CREATE TABLE IF NOT EXISTS fixed_record_alias (old_id TEXT PRIMARY KEY NOT NULL, record_id TEXT NOT NULL REFERENCES history(id) ON DELETE CASCADE)")
                try opened.execute("PRAGMA user_version=6")
            }
        }
        guard try opened.scalarText("PRAGMA quick_check") == "ok" else { throw HistoryStoreError.corruptIndex }
        do { try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: databaseURL.path) }
        catch { throw HistoryStoreError.fileIO(operation: "设置索引权限") }
    }

    /// nil loads/validates the whole history; production can request just the newest 12.
    /// Any missing/corrupt payload aborts the read and preserves the original database.
    /// IDs only: selecting slots must not materialize all historical image blobs.
    public func newestIDs(limit: Int, excludingContentKeys: Set<String> = []) throws -> [UUID] {
        guard limit >= 0 else { throw HistoryStoreError.invalidLimit }
        let excluded = excludingContentKeys.sorted()
        let whereClause = excluded.isEmpty ? "" : " WHERE content_key IS NULL OR content_key NOT IN (" + Array(repeating: "?", count: excluded.count).joined(separator: ",") + ")"
        let query = try database.prepare("SELECT id FROM history" + whereClause + " ORDER BY sort_index DESC LIMIT \(limit)")
        for (index, key) in excluded.enumerated() { try query.bind(key, at: Int32(index + 1)) }
        var ids: [UUID] = []
        while try query.next() {
            guard let id = UUID(uuidString: try query.text(at: 0)) else { throw HistoryStoreError.corruptIndex }
            ids.append(id)
        }
        return ids
    }

    /// Locate an existing record without loading other records or image payloads.
    public func pageOffset(containing id: UUID, pageSize: Int = 50) throws -> Int? {
        guard pageSize > 0 else { throw HistoryStoreError.invalidLimit }
        let query = try database.prepare("SELECT (SELECT COUNT(*) FROM history newer WHERE newer.sort_index > current.sort_index) FROM history current WHERE current.id=?")
        try query.bind(id.uuidString,at:1)
        guard try query.next() else { return nil }
        return Int(try query.integer(at:0))/pageSize*pageSize
    }

    public func load(limit: Int? = nil, id: UUID? = nil, offset: Int = 0) throws -> [HistoryRecord] {
        if let limit, limit < 0 { throw HistoryStoreError.invalidLimit }
        if limit == 0 { return [] }
        var sql = "SELECT id,fingerprint,copied_at,source_bundle_id,manifest FROM history"
        if id != nil { sql += " WHERE id=?" }
        sql += " ORDER BY sort_index DESC"
        if let limit { sql += " LIMIT \(limit) OFFSET \(max(0,offset))" }
        let query = try database.prepare(sql)
        if let id { try query.bind(id.uuidString, at: 1) }
        var records: [HistoryRecord] = []
        while try query.next() {
            guard let id = UUID(uuidString: try query.text(at: 0)) else { throw HistoryStoreError.corruptIndex }
            let fingerprint = try query.text(at: 1)
            guard Self.validHash(fingerprint) else { throw HistoryStoreError.corruptIndex }
            let copiedAt = Date(timeIntervalSince1970: try query.number(at: 2))
            let source = try query.optionalText(at: 3)
            let manifestText = try query.text(at: 4)
            let manifest: HistoryManifest
            do { manifest = try JSONDecoder().decode(HistoryManifest.self, from: Data(manifestText.utf8)) }
            catch { throw HistoryStoreError.corruptIndex }
            let snapshot = try materialize(manifest)
            guard snapshot.fingerprint == fingerprint else { throw HistoryStoreError.corruptIndex }
            records.append(HistoryRecord(id: id, fingerprint: fingerprint, copiedAt: copiedAt,
                                         sourceBundleID: source, snapshot: snapshot))
        }
        return records
    }

    // Internal test seam only: no environment switch and no public production option.
    // A separately compiled test process can pause after payload fsync/SQL writes,
    // then be SIGKILLed before the transaction helper issues COMMIT.
    func setBeforeCommitHookForTesting(_ hook: (@Sendable () -> Void)?) {
        beforeCommitHookForTesting = hook
    }

    @discardableResult
    public func record(snapshot: PasteboardSnapshot, sourceBundleID: String? = nil, captureID: UUID? = nil, replacingID: UUID? = nil) throws -> HistoryRecord {
        let manifest = try makeManifest(snapshot)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let manifestText: String
        do { manifestText = String(decoding: try encoder.encode(manifest), as: UTF8.self) }
        catch { throw HistoryStoreError.invalidSnapshot }
        let fingerprint = snapshot.fingerprint
        let contentKey = snapshot.contentIdentity
        let now = Date()
        return try database.transaction {
            let sequenceQuery = try database.prepare("SELECT value FROM store_state WHERE key='sort_sequence'")
            guard try sequenceQuery.next() else { throw HistoryStoreError.corruptIndex }
            let previous = try sequenceQuery.integer(at: 0)
            guard previous >= 0, previous < Int64.max else { throw HistoryStoreError.sortSequenceExhausted }
            let sequence = previous + 1
            let existing = try database.prepare("SELECT id FROM history WHERE content_key=? OR fingerprint=? ORDER BY sort_index DESC LIMIT 1")
            try existing.bind(contentKey, at: 1)
            try existing.bind(fingerprint, at: 2)
            let id: UUID
            if try existing.next() {
                guard let existingID = UUID(uuidString: try existing.text(at: 0)) else { throw HistoryStoreError.corruptIndex }
                id = existingID
            } else if let replacingID, try exists(replacingID) { id = replacingID }
            else { id = captureID ?? UUID() }
            // Durable payload first, metadata references only after every blob is valid.
            // A crash before COMMIT can leave orphans, never a deliberately committed
            // index pointing at a payload that has not been atomically written/synced.
            for item in snapshot.items {
                for data in item.representations.values { try persistBlob(data) }
            }
            if let replacingID, replacingID != id {
                let remove = try database.prepare("DELETE FROM history WHERE id=?")
                try remove.bind(replacingID.uuidString, at: 1); _ = try remove.next()
            }
            let rebase = try database.prepare("UPDATE prepared_history SET source_fingerprint=? WHERE history_id=? AND (SELECT content_key FROM history WHERE id=?)=?")
            try rebase.bind(fingerprint, at: 1); try rebase.bind(id.uuidString, at: 2)
            try rebase.bind(id.uuidString, at: 3); try rebase.bind(contentKey, at: 4); _ = try rebase.next()
            let invalidate = try database.prepare("DELETE FROM prepared_history WHERE history_id=? AND source_fingerprint<>?")
            try invalidate.bind(id.uuidString, at: 1); try invalidate.bind(fingerprint, at: 2); _ = try invalidate.next()
            let write = try database.prepare("INSERT INTO history(id,fingerprint,copied_at,source_bundle_id,sort_index,manifest,content_key) VALUES(?,?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET fingerprint=excluded.fingerprint,copied_at=excluded.copied_at,source_bundle_id=excluded.source_bundle_id,sort_index=excluded.sort_index,manifest=excluded.manifest,content_key=excluded.content_key")
            try write.bind(id.uuidString, at: 1)
            try write.bind(fingerprint, at: 2)
            try write.bind(now.timeIntervalSince1970, at: 3)
            try write.bind(sourceBundleID, at: 4)
            try write.bind(sequence, at: 5)
            try write.bind(manifestText, at: 6)
            try write.bind(contentKey, at: 7)
            _ = try write.next()
            let advance = try database.prepare("UPDATE store_state SET value=? WHERE key='sort_sequence'")
            try advance.bind(sequence, at: 1)
            _ = try advance.next()
            beforeCommitHookForTesting?()
            return HistoryRecord(id: id, fingerprint: fingerprint, copiedAt: now,
                                 sourceBundleID: sourceBundleID, snapshot: snapshot)
        }
    }

    private func exists(_ id: UUID) throws -> Bool {
        let query = try database.prepare("SELECT id FROM history WHERE id=?")
        try query.bind(id.uuidString, at: 1)
        return try query.next()
    }

    /// Backfill old records once, then merge duplicates in one transaction. Blobs
    /// remain untouched for recovery. Return aliases so fixed slots keep working.
    public func consolidateDuplicates(protecting protected: Set<UUID> = []) throws -> [UUID: UUID] {
        let needsRevision = try database.scalarInteger("SELECT COUNT(*) FROM store_state WHERE key='identity_revision' AND value >= 2") == 0
        // Only the keys of these older snapshots could differ in this revision.
        // Avoid decoding a user's entire image history on every app update.
        let candidates = """
            content_key IS NULL OR (? AND (
                instr(manifest,'com.apple.flat-rtfd')>0 OR instr(manifest,'com.bytedance.doubaoime.cross-device-clipboard.remote')>0 OR (
                    (instr(manifest,'public.rtf')>0 OR instr(manifest,'public.html')>0 OR instr(manifest,'com.adobe.pdf')>0)
                    AND (instr(manifest,'public.png')>0 OR instr(manifest,'public.tiff')>0 OR instr(manifest,'public.jpeg')>0
                         OR instr(manifest,'public.heic')>0 OR instr(manifest,'org.webmproject.webp')>0)
                )
            ))
            """
        let query = try database.prepare("SELECT id FROM history WHERE " + candidates)
        try query.bind(Int64(needsRevision ? 1 : 0), at: 1)
        var missing: [UUID] = []
        while try query.next() {
            guard let id = UUID(uuidString: try query.text(at: 0)) else { throw HistoryStoreError.corruptIndex }
            missing.append(id)
        }
        let hasDuplicates = try database.scalarInteger("SELECT EXISTS(SELECT 1 FROM history GROUP BY content_key HAVING COUNT(*)>1)")
        if !missing.isEmpty || hasDuplicates != 0 {
            let folder = directory.appendingPathComponent("DeduplicationBackups", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let path = folder.appendingPathComponent(UUID().uuidString + ".sqlite3").path.replacingOccurrences(of: "'", with: "''")
            try database.execute("VACUUM INTO '\(path)'")
        }
        return try database.transaction {
            for id in missing {
                try autoreleasepool {
                    guard let record = try load(limit: 1, id: id).first else { return }
                    let update = try database.prepare("UPDATE history SET content_key=? WHERE id=?")
                    try update.bind(record.snapshot.contentIdentity, at: 1)
                    try update.bind(id.uuidString, at: 2)
                    _ = try update.next()
                }
            }
            let groups = try database.prepare("SELECT content_key FROM history GROUP BY content_key HAVING COUNT(*)>1")
            var keys: [String] = []
            while try groups.next() { keys.append(try groups.text(at: 0)) }
            var aliases: [UUID: UUID] = [:]
            for key in keys {
                let rows = try database.prepare("SELECT id,sort_index,copied_at FROM history WHERE content_key=? ORDER BY sort_index DESC")
                try rows.bind(key, at: 1)
                var ids: [UUID] = []; var newest: Int64 = 0; var date: Double = 0
                while try rows.next() {
                    guard let id = UUID(uuidString: try rows.text(at: 0)) else { throw HistoryStoreError.corruptIndex }
                    if ids.isEmpty { newest = try rows.integer(at: 1); date = try rows.number(at: 2) }
                    ids.append(id)
                }
                guard let winner = ids.first(where: protected.contains) ?? ids.first else { continue }
                // Preserve completed image bytes when the newest equivalent copy
                // had not downloaded them yet. No new remote access is required.
                let transfer = try database.prepare("INSERT INTO prepared_history(history_id,source_fingerprint,fingerprint,manifest,image_count) SELECT ?, (SELECT fingerprint FROM history WHERE id=?), p.fingerprint,p.manifest,p.image_count FROM prepared_history p JOIN history h ON p.history_id=h.id AND p.source_fingerprint=h.fingerprint WHERE h.content_key=? ORDER BY h.sort_index DESC LIMIT 1 ON CONFLICT(history_id) DO NOTHING")
                try transfer.bind(winner.uuidString, at: 1); try transfer.bind(winner.uuidString, at: 2); try transfer.bind(key, at: 3); _ = try transfer.next()
                for id in ids where id != winner {
                    let redirect = try database.prepare("UPDATE fixed_record_alias SET record_id=? WHERE record_id=?")
                    try redirect.bind(winner.uuidString, at: 1)
                    try redirect.bind(id.uuidString, at: 2)
                    _ = try redirect.next()
                    if protected.contains(id) {
                        let remember = try database.prepare("INSERT OR REPLACE INTO fixed_record_alias(old_id,record_id) VALUES(?,?)")
                        try remember.bind(id.uuidString, at: 1)
                        try remember.bind(winner.uuidString, at: 2)
                        _ = try remember.next()
                    }
                    let remove = try database.prepare("DELETE FROM history WHERE id=?")
                    try remove.bind(id.uuidString, at: 1); _ = try remove.next(); aliases[id] = winner
                }
                let update = try database.prepare("UPDATE history SET sort_index=?,copied_at=? WHERE id=?")
                try update.bind(newest, at: 1); try update.bind(date, at: 2); try update.bind(winner.uuidString, at: 3); _ = try update.next()
            }
            if needsRevision {
                try database.execute("INSERT OR REPLACE INTO store_state(key,value) VALUES('identity_revision',2)")
            }
            let previous = try database.prepare("SELECT old_id,record_id FROM fixed_record_alias")
            while try previous.next() {
                guard let old = UUID(uuidString: try previous.text(at: 0)),
                      let winner = UUID(uuidString: try previous.text(at: 1)) else { throw HistoryStoreError.corruptIndex }
                if protected.contains(old) { aliases[old] = winner }
            }
            return aliases
        }
    }

    public func summaries(query: String = "", kind: String = "", offset: Int = 0, limit: Int = 50) throws -> [HistorySummary] {
        try scanSummaries(query: query, kind: kind, offset: offset, limit: limit,
                          from: nil, until: nil, countAll: false).rows
    }

    public func summaryPage(query: String = "", kind: String = "", offset: Int = 0,
                            from: Double? = nil, until: Double? = nil)
    throws -> (rows: [HistorySummary], total: Int, offset: Int) {
        if query.isEmpty && kind.isEmpty {
            let count = try database.prepare("SELECT COUNT(*) FROM history WHERE copied_at >= ? AND copied_at < ?")
            try count.bind(from ?? -Double.greatestFiniteMagnitude, at: 1)
            try count.bind(until ?? Double.greatestFiniteMagnitude, at: 2)
            guard try count.next() else { throw HistoryStoreError.corruptIndex }
            let total = Int(try count.integer(at: 0))
            let page = min(max(0, offset) / 20 * 20, max(0, total - 1) / 20 * 20)
            let result = try scanSummaries(query: query, kind: kind, offset: page, limit: 20,
                                           from: from, until: until, countAll: false)
            return (result.rows, total, page)
        }
        return try scanSummaries(query: query, kind: kind, offset: max(0, offset) / 20 * 20, limit: 20,
                          from: from, until: until, countAll: true)
    }

    private func scanSummaries(query: String, kind: String, offset: Int, limit: Int,
                               from: Double?, until: Double?, countAll: Bool)
    throws -> (rows: [HistorySummary], total: Int, offset: Int) {
        let fastPage = query.isEmpty && kind.isEmpty && !countAll
        let sqlPage = fastPage ? " LIMIT ? OFFSET ?" : ""
        let rows = try database.prepare("SELECT id,copied_at,manifest,COALESCE((SELECT image_count FROM prepared_history WHERE history_id=history.id AND source_fingerprint=history.fingerprint),0) FROM history WHERE copied_at >= ? AND copied_at < ? ORDER BY sort_index DESC" + sqlPage)
        try rows.bind(from ?? -Double.greatestFiniteMagnitude, at: 1)
        try rows.bind(until ?? Double.greatestFiniteMagnitude, at: 2)
        let start = fastPage ? 0 : max(0, offset)
        let size = min(100, max(1, limit))
        if fastPage {
            try rows.bind(Int64(size), at: 3)
            try rows.bind(Int64(max(0, offset)), at: 4)
        }
        var result: [HistorySummary] = []
        var total = 0
        while try rows.next() {
            guard let id = UUID(uuidString: try rows.text(at: 0)),
                  let manifest = try? JSONDecoder().decode(HistoryManifest.self, from: Data(try rows.text(at: 2).utf8)) else { throw HistoryStoreError.corruptIndex }
            let types = manifest.items.flatMap { $0.representations.map(\.type) }
            let partial = try presentationSnapshot(manifest)
            let category = PasteboardSnapshot.contentKind(types: types, fileURLs: partial.fileURLs)
            if !kind.isEmpty && category != kind { continue }
            let preview = category == "image" ? "图片" : category == "file" ? partial.fileURLs.map(\.lastPathComponent).joined(separator: "、") : (partial.plainText ?? ["pdf":"PDF 文档", "rich":"富文本", "custom":"自定义格式"][category] ?? category)
            if !query.isEmpty && !preview.localizedCaseInsensitiveContains(query) && !(partial.plainText ?? "").localizedCaseInsensitiveContains(query) && !types.joined(separator: " ").localizedCaseInsensitiveContains(query) { continue }
            let index = total
            total += 1
            if index < start {
                guard countAll else { continue }
                if index % size == 0 { result.removeAll(keepingCapacity: true) }
            } else if index == start {
                result.removeAll(keepingCapacity: true)
            } else if index - start >= size {
                continue
            }
            let excerpt = preview.count > 500 ? String(preview.prefix(500)) + "…" : preview
            result.append(HistorySummary(id: id, preview: excerpt, kind: category, pinned: false, copiedAt: try rows.number(at: 1), types: types, files: category == "file" ? partial.fileURLs.map(HistoryFilePresentation.init) : [], readyImageCount: Int(try rows.integer(at: 3))))
            if !countAll && result.count == size { break }
        }
        let resolvedOffset = countAll ? min(start, max(0, total - 1) / size * size) : start
        return (result, total, resolvedOffset)
    }

    private func presentationSnapshot(_ manifest: HistoryManifest) throws -> PasteboardSnapshot {
        var smallItems: [PasteboardItemSnapshot] = []
        for item in manifest.items {
            var representations: [String: Data] = [:]
            for ref in item.representations where ["public.utf8-plain-text", "public.file-url", "NSFilenamesPboardType", "net.daringfireball.markdown", "public.markdown", "text/markdown"].contains(ref.type) {
                guard Self.validHash(ref.hash) else { throw HistoryStoreError.corruptIndex }
                let url = blobDirectory.appendingPathComponent(ref.hash)
                let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey])
                guard values.isSymbolicLink != true else { throw HistoryStoreError.corruptBlob }
                let file = try FileHandle(forReadingFrom: url)
                defer { try? file.close() }
                let readLimit = ["public.file-url", "NSFilenamesPboardType"].contains(ref.type) ? min(ref.length, 2 * 1024 * 1024) : 4096
                let bytes = try file.read(upToCount: readLimit) ?? Data()
                if ["public.utf8-plain-text", "net.daringfireball.markdown", "public.markdown", "text/markdown"].contains(ref.type) {
                    representations[ref.type] = Data(String(decoding:bytes,as:UTF8.self).utf8)
                } else { representations[ref.type] = bytes }
            }
            smallItems.append(.init(representations: representations))
        }
        return PasteboardSnapshot(items: smallItems)
    }


    /// Derived image bytes are separate from the source fingerprint and copy order.
    /// A late download never resurrects a deleted record or moves newer copies down.
    @discardableResult
    public func savePreparedSnapshot(id: UUID, sourceFingerprint: String,
                                     result: CompletedRichTextImages) throws -> Bool {
        guard (1...12).contains(result.imageCount) else { throw HistoryStoreError.invalidSnapshot }
        let manifest = try makeManifest(result.snapshot)
        let encoded = try JSONEncoder().encode(manifest)
        return try database.transaction {
            let source = try database.prepare("SELECT fingerprint FROM history WHERE id=?")
            try source.bind(id.uuidString, at: 1)
            guard try source.next(), try source.text(at: 0) == sourceFingerprint else { return false }
            for item in result.snapshot.items {
                for bytes in item.representations.values { try persistBlob(bytes) }
            }
            let save = try database.prepare("INSERT INTO prepared_history(history_id,source_fingerprint,fingerprint,manifest,image_count) VALUES(?,?,?,?,?) ON CONFLICT(history_id) DO UPDATE SET source_fingerprint=excluded.source_fingerprint,fingerprint=excluded.fingerprint,manifest=excluded.manifest,image_count=excluded.image_count")
            try save.bind(id.uuidString, at: 1)
            try save.bind(sourceFingerprint, at: 2)
            try save.bind(result.snapshot.fingerprint, at: 3)
            try save.bind(String(decoding: encoded, as: UTF8.self), at: 4)
            try save.bind(Int64(result.imageCount), at: 5)
            _ = try save.next()
            return true
        }
    }

    public func preparedSnapshot(id: UUID, sourceFingerprint: String? = nil) throws -> PasteboardSnapshot? {
        let query = try database.prepare("SELECT prepared_history.fingerprint,prepared_history.manifest,source_fingerprint FROM prepared_history JOIN history ON history.id=history_id AND history.fingerprint=source_fingerprint WHERE history_id=?")
        try query.bind(id.uuidString, at: 1)
        guard try query.next() else { return nil }
        if let sourceFingerprint, try query.text(at: 2) != sourceFingerprint { return nil }
        let fingerprint = try query.text(at: 0)
        guard let manifest = try? JSONDecoder().decode(HistoryManifest.self, from: Data(try query.text(at: 1).utf8)) else { throw HistoryStoreError.corruptIndex }
        let snapshot = try materialize(manifest)
        guard snapshot.fingerprint == fingerprint else { throw HistoryStoreError.corruptIndex }
        return snapshot
    }

    /// Only trusted local blob URLs leave this actor; the preview worker reads
    /// them independently so image decoding cannot stall clipboard transactions.
    public func imagePreviewResources(id: UUID) throws -> [HistoryImageResource] {
        let query = try database.prepare("SELECT COALESCE((SELECT prepared_history.manifest FROM prepared_history WHERE history_id=history.id AND source_fingerprint=history.fingerprint),history.manifest) FROM history WHERE id=?")
        try query.bind(id.uuidString, at: 1)
        guard try query.next() else { return [] }
        guard let manifest = try? JSONDecoder().decode(HistoryManifest.self, from: Data(try query.text(at: 0).utf8)), manifest.version == 1 else { throw HistoryStoreError.corruptIndex }
        let partial = try presentationSnapshot(manifest)
        let types = manifest.items.flatMap { $0.representations.map(\.type) }
        guard PasteboardSnapshot.contentKind(types: types, fileURLs: partial.fileURLs) != "file" else { return [] }
        var result: [HistoryImageResource] = []
        for item in manifest.items {
            // Prefer a single native image per pasteboard item, avoiding duplicate
            // TIFF/PNG representations of the same photograph.
            let image = item.representations.first { $0.type == "public.png" } ?? item.representations.first { UTType($0.type)?.conforms(to: .image) == true }
            let rich = item.representations.first { $0.type == "com.apple.flat-rtfd" }
            guard let ref = rich ?? image else {
                // Older versions retained image-file references without pixels.
                // Preview only readable local image files; never fetch a URL.
                if let file = item.representations.first(where: { $0.type == "public.file-url" }),
                   Self.validHash(file.hash), file.length <= 64 * 1024,
                   let bytes = try? Data(contentsOf: blobDirectory.appendingPathComponent(file.hash)),
                   let text = String(data: bytes, encoding: .utf8), let raw = URL(string: text), raw.isFileURL {
                    let resolved = (raw as NSURL).filePathURL ?? raw
                    if UTType(filenameExtension: resolved.pathExtension)?.conforms(to: .image) == true,
                       let attrs = try? resolved.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                       attrs.isRegularFile == true, let length = attrs.fileSize, length <= Self.maximumSnapshotBytes {
                        result.append(.init(url: resolved, fingerprint: file.hash + ":\(length):\(attrs.contentModificationDate?.timeIntervalSince1970 ?? 0)", isRTFD: false))
                    }
                }
                continue
            }
            guard Self.validHash(ref.hash), (0...Self.maximumSnapshotBytes).contains(ref.length) else { throw HistoryStoreError.corruptIndex }
            let url = blobDirectory.appendingPathComponent(ref.hash)
            let attrs = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard attrs?.isRegularFile == true, attrs?.isSymbolicLink != true, attrs?.fileSize == ref.length else { throw HistoryStoreError.missingBlob }
            result.append(.init(url: url, fingerprint: ref.hash, isRTFD: rich != nil))
        }
        return result
    }

    public func setPinned(id: UUID, pinned: Bool) throws {
        if pinned { try moveToFront(id: id) }
    }

    public func moveToFront(id: UUID) throws {
        try database.transaction {
            let existing = try database.prepare("SELECT id FROM history WHERE id=?")
            try existing.bind(id.uuidString, at: 1)
            guard try existing.next() else { return }
            let previous = try database.scalarInteger("SELECT value FROM store_state WHERE key='sort_sequence'")
            guard previous < Int64.max else { throw HistoryStoreError.sortSequenceExhausted }
            let sequence = previous + 1
            let statement = try database.prepare("UPDATE history SET sort_index=?,pinned_rank=0 WHERE id=?")
            try statement.bind(sequence, at: 1)
            try statement.bind(id.uuidString, at: 2)
            _ = try statement.next()
            let advance = try database.prepare("UPDATE store_state SET value=? WHERE key='sort_sequence'")
            try advance.bind(sequence, at: 1)
            _ = try advance.next()
        }
    }

    public func pinnedIDs() throws -> Set<UUID> {
        let query = try database.prepare("SELECT id FROM history WHERE pinned_rank>0")
        var result = Set<UUID>()
        while try query.next() { if let id = UUID(uuidString: try query.text(at: 0)) { result.insert(id) } }
        return result
    }

    public func delete(id: UUID) throws {
        try database.transaction {
            let statement = try database.prepare("DELETE FROM history WHERE id=?")
            try statement.bind(id.uuidString, at: 1)
            _ = try statement.next()
        }
    }

    /// Logical deletion only in M1. Immutable blobs and SQLite free pages are retained.
    public func clear() throws { try database.transaction { try database.execute("DELETE FROM history") } }

    /// Fixed records count toward the cap but cannot be evicted. Blob garbage
    /// collection is deliberately separate; this limits visible history records.
    @discardableResult public func enforceLimit(_ limit: Int, protecting: Set<UUID>, backup: Bool = false) throws -> Int {
        guard [0,100,500,1000,5000].contains(limit) else { throw HistoryStoreError.invalidLimit }
        guard limit > 0 else { return 0 }
        let ids = try newestIDs(limit: Int.max)
        let protected = Set(ids).intersection(protecting)
        let keep = max(0,limit-protected.count)
        let remove = Array(ids.filter { !protected.contains($0) }.dropFirst(keep))
        guard !remove.isEmpty else { return 0 }
        if backup {
            let folder=directory.appendingPathComponent("RetentionBackups",isDirectory:true)
            try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
            let path=folder.appendingPathComponent(UUID().uuidString+".sqlite3").path.replacingOccurrences(of:"'",with:"''")
            try database.execute("VACUUM INTO '\(path)'")
        }
        try database.transaction {
            for id in remove {
                let statement=try database.prepare("DELETE FROM history WHERE id=?")
                try statement.bind(id.uuidString,at:1); _ = try statement.next()
            }
        }
        return remove.count
    }


    public func stats() throws -> HistoryStorageStats {
        let count = try database.prepare("SELECT COUNT(*) FROM history")
        guard try count.next() else { throw HistoryStoreError.corruptIndex }
        let recordCount = Int(try count.integer(at: 0))
        var blobCount = 0
        var blobBytes: Int64 = 0
        do {
            let urls = try FileManager.default.contentsOfDirectory(at: blobDirectory, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey])
            for url in urls where Self.validHash(url.lastPathComponent) {
                let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                if values.isRegularFile == true {
                    blobCount += 1
                    blobBytes += Int64(values.fileSize ?? 0)
                }
            }
            var databaseBytes: Int64 = 0
            for suffix in ["", "-wal", "-shm"] {
                let file = URL(fileURLWithPath: databaseURL.path + suffix)
                if FileManager.default.fileExists(atPath: file.path) {
                    databaseBytes += Int64(try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
                }
            }
            return HistoryStorageStats(recordCount: recordCount, blobCount: blobCount,
                                       blobBytes: blobBytes, databaseBytes: databaseBytes)
        } catch { throw HistoryStoreError.fileIO(operation: "统计占用") }
    }

    private func makeManifest(_ snapshot: PasteboardSnapshot) throws -> HistoryManifest {
        guard !snapshot.items.isEmpty else { throw HistoryStoreError.invalidSnapshot }
        var total = 0
        let items = try snapshot.items.map { item -> HistoryManifest.Item in
            guard !item.representations.isEmpty else { throw HistoryStoreError.invalidSnapshot }
            let representations = try item.representations.keys.sorted().map { type -> HistoryManifest.Representation in
                let normalized = type.lowercased()
                guard !type.isEmpty, !normalized.contains("password"),
                      !["org.nspasteboard.concealedtype", "org.nspasteboard.transienttype", "org.nspasteboard.autogeneratedtype", "de.petermaurer.transientpasteboardtype", "com.agilebits.onepassword"].contains(normalized),
                      !normalized.hasPrefix("com.apple.pasteboard.promised-"),
                      normalized != "apple files promise pasteboard type" else { throw HistoryStoreError.invalidSnapshot }
                let data = item.representations[type]!
                guard data.count <= Self.maximumSnapshotBytes - total else { throw HistoryStoreError.snapshotTooLarge }
                total += data.count
                return .init(type: type, hash: Self.hash(data), length: data.count)
            }
            return .init(representations: representations)
        }
        return HistoryManifest(version: 1, items: items)
    }

    private func materialize(_ manifest: HistoryManifest) throws -> PasteboardSnapshot {
        guard manifest.version == 1, !manifest.items.isEmpty else { throw HistoryStoreError.corruptIndex }
        var total = 0
        let items = try manifest.items.map { item -> PasteboardItemSnapshot in
            guard !item.representations.isEmpty else { throw HistoryStoreError.corruptIndex }
            var representations: [String: Data] = [:]
            for reference in item.representations {
                guard !reference.type.isEmpty, representations[reference.type] == nil,
                      Self.validHash(reference.hash), reference.length >= 0 else { throw HistoryStoreError.corruptIndex }
                guard reference.length <= Self.maximumSnapshotBytes - total else { throw HistoryStoreError.snapshotTooLarge }
                total += reference.length
                let url = blobDirectory.appendingPathComponent(reference.hash)
                guard FileManager.default.fileExists(atPath: url.path) else { throw HistoryStoreError.missingBlob }
                let data: Data
                do {
                    let attributes = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                    guard attributes.isRegularFile == true, attributes.isSymbolicLink != true,
                          attributes.fileSize == reference.length else { throw HistoryStoreError.corruptBlob }
                    data = try Data(contentsOf: url)
                } catch let error as HistoryStoreError { throw error }
                catch { throw HistoryStoreError.fileIO(operation: "读取") }
                guard data.count == reference.length, Self.hash(data) == reference.hash else { throw HistoryStoreError.corruptBlob }
                representations[reference.type] = data
            }
            return PasteboardItemSnapshot(representations: representations)
        }
        return PasteboardSnapshot(items: items)
    }

    private func persistBlob(_ data: Data) throws {
        let hash = Self.hash(data)
        let url = blobDirectory.appendingPathComponent(hash)
        if FileManager.default.fileExists(atPath: url.path) {
            let saved: Data
            do {
                let attributes = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                guard attributes.isRegularFile == true, attributes.isSymbolicLink != true,
                      attributes.fileSize == data.count else { throw HistoryStoreError.corruptBlob }
                saved = try Data(contentsOf: url)
            } catch let error as HistoryStoreError { throw error }
            catch { throw HistoryStoreError.fileIO(operation: "检查已有数据") }
            guard saved.count == data.count, Self.hash(saved) == hash else { throw HistoryStoreError.corruptBlob }
            return
        }
        do {
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            let file = try FileHandle(forWritingTo: url)
            do { try file.synchronize(); try file.close() }
            catch { try? file.close(); throw error }
            let descriptor = open(blobDirectory.path, O_RDONLY)
            guard descriptor >= 0 else { throw HistoryStoreError.fileIO(operation: "同步数据目录") }
            defer { close(descriptor) }
            guard fsync(descriptor) == 0 else { throw HistoryStoreError.fileIO(operation: "同步数据目录") }
        } catch let error as HistoryStoreError { throw error }
        catch { throw HistoryStoreError.fileIO(operation: "原子写入和同步") }
    }

    private static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    private static func validHash(_ hash: String) -> Bool {
        hash.utf8.count == 64 && hash.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

public struct HistorySummary: Codable, Sendable {
    public let id: UUID
    public let preview: String
    public let kind: String
    public let pinned: Bool
    public let copiedAt: Double
    public let types: [String]
    public let files: [HistoryFilePresentation]
    public let readyImageCount: Int
}
