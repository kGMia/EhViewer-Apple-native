import Darwin
import Dispatch
import Foundation
import GRDB
import EhModels

/// GRDB 的 `DatabasePool` 内部通过 `DispatchSemaphore` 管理连接池（`Pool.swift`）。
/// 由于 `DispatchSemaphore` 无所有权概念、系统无法自动做 QoS 优先级继承，若后台 `.utility` /
/// `.background` 线程直接持连接池信号量，会导致等待连接池的 `.userInitiated` 线程触发
/// Priority Inversion。此包装在低于 `.userInitiated` 的调用线程进入连接池期间临时拉齐 QoS。
private struct QoSAlignedDatabaseAccess: Sendable {
    let writer: any DatabaseWriter
    private let elevationQueue = DispatchQueue(
        label: "com.ehviewer.database.qos-floor",
        qos: .userInitiated,
        attributes: .concurrent
    )

    private func withPoolQoSFloor<T>(_ operation: () throws -> T) throws -> T {
        if qos_class_self().rawValue < QOS_CLASS_USER_INITIATED.rawValue {
            return try withoutActuallyEscaping(operation) { escapableOp in
                nonisolated(unsafe) let op = escapableOp
                nonisolated(unsafe) var result: Result<T, Error>?
                let item = DispatchWorkItem(qos: .userInitiated, flags: .enforceQoS) {
                    result = Result { try op() }
                }
                elevationQueue.sync(execute: item)
                return try result!.get()
            }
        }
        return try operation()
    }

    func read<T>(_ value: (Database) throws -> T) throws -> T {
        try withPoolQoSFloor {
            try writer.read(value)
        }
    }

    func write<T>(_ updates: (Database) throws -> T) throws -> T {
        try withPoolQoSFloor {
            try writer.write(updates)
        }
    }

    func barrierWriteWithoutTransaction<T>(_ updates: (Database) throws -> T) throws -> T {
        try withPoolQoSFloor {
            try writer.barrierWriteWithoutTransaction(updates)
        }
    }

    func backup(to destDb: any DatabaseWriter) throws {
        try withPoolQoSFloor {
            try writer.backup(to: destDb)
        }
    }
}

// MARK: - 数据库管理器 (对应 Android EhDB.java + GreenDAO)
// 使用 GRDB.swift 替代 Android GreenDAO

public final class EhDatabase: Sendable {
    /// 安全隔离损坏的数据库文件：通过同卷原子移动至带时间戳的备份目录，
    /// 绝不在备份/移动失败时删除原数据库文件。
    /// 返回备份目录 URL；若移动失败返回 nil（原文件保持完整不动）。
    @discardableResult
    public static func safelyQuarantineDatabaseFiles(
        at dbPath: String,
        backupParentDirectory: URL? = nil,
        fileManager: FileManager = .default
    ) -> URL? {
        let dbURL = URL(fileURLWithPath: dbPath)
        let parentDir = backupParentDirectory ?? dbURL.deletingLastPathComponent()
        let fileName = dbURL.lastPathComponent
        let suffixes = ["", "-wal", "-shm"]
        let existingSuffixes = suffixes.filter { fileManager.fileExists(atPath: dbPath + $0) }
        guard !existingSuffixes.isEmpty else { return nil }

        let timestamp = Int(Date().timeIntervalSince1970)
        let backupDir = parentDir.appendingPathComponent(
            "\(fileName).corrupted_backup_\(timestamp)_\(UUID().uuidString.prefix(6))",
            isDirectory: true
        )
        do {
            try fileManager.createDirectory(at: backupDir, withIntermediateDirectories: true)
        } catch {
            print("[EhDatabase] ⚠️ 创建数据库备份目录失败，保留原数据库并进入降级模式: \(error)")
            return nil
        }

        var movedPairs: [(source: URL, dest: URL)] = []
        do {
            for suffix in existingSuffixes {
                let src = URL(fileURLWithPath: dbPath + suffix)
                let dst = backupDir.appendingPathComponent(fileName + suffix)
                try fileManager.moveItem(at: src, to: dst)
                movedPairs.append((src, dst))
            }
            return backupDir
        } catch {
            // 回滚任何已移动的文件，保证原库状态完整；若回滚失败则保留备份目录绝不删除
            var allRolledBack = true
            for pair in movedPairs.reversed() {
                do {
                    try fileManager.moveItem(at: pair.dest, to: pair.source)
                } catch {
                    allRolledBack = false
                    print("[EhDatabase] ⚠️ 回滚数据库文件失败，已保留在备份目录中以防数据丢失: \(pair.dest.lastPathComponent) - \(error)")
                }
            }
            if allRolledBack {
                let remaining = (try? fileManager.contentsOfDirectory(atPath: backupDir.path)) ?? []
                if remaining.isEmpty {
                    try? fileManager.removeItem(at: backupDir)
                }
            }
            print("[EhDatabase] ⚠️ 数据库隔离备份失败，已尝试回滚并保留原文件: \(error)")
            return nil
        }
    }

    public static let shared: EhDatabase = {
        do {
            return try EhDatabase()
        } catch {
            // 数据库初始化失败时先原子隔离备份，仅在隔离确认成功后才尝试重建
            print("[EhDatabase] 初始化失败: \(error)，尝试安全隔离备份...")
            let docsDir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            let dbPath = docsDir.appendingPathComponent("eh.sqlite").path

            // 锁竞争、权限及迁移错误不能触发空库重建。
            let code = (error as? DatabaseError)?.resultCode
            if (code == .SQLITE_CORRUPT || code == .SQLITE_NOTADB),
               let backupDir = safelyQuarantineDatabaseFiles(at: dbPath) {
                print("[EhDatabase] 已安全隔离原数据库至 \(backupDir.lastPathComponent)")
                do {
                    return try EhDatabase(rebuiltAfterQuarantine: true)
                } catch {
                    print("[EhDatabase] ⚠️ 重建仍失败: \(error)，使用内存数据库降级运行")
                }
            } else {
                print("[EhDatabase] ⚠️ 无法安全备份原数据库，跳过重建并直接进入内存降级模式以保护用户数据")
            }

            do {
                return try EhDatabase(inMemory: true)
            } catch {
                // 内存数据库也失败的唯一可能是 migrate 代码本身有 bug
                fatalError("[EhDatabase] 内存数据库初始化失败，这是代码 bug: \(error)")
            }
        }
    }()

    /// 标记是否处于降级模式（内存数据库，重启后数据丢失）
    public let isDegraded: Bool
    public let rebuiltAfterQuarantine: Bool

    private let dbQueue: QoSAlignedDatabaseAccess

    init(inMemory: Bool = false, customPath: String? = nil, rebuiltAfterQuarantine: Bool = false) throws {
        self.isDegraded = inMemory
        self.rebuiltAfterQuarantine = rebuiltAfterQuarantine

        var config = Configuration()
        config.qos = .userInitiated
        config.maximumReaderCount = 8

        #if DEBUG
        config.prepareDatabase { db in
            db.trace { print("SQL: \($0)") }
        }
        #endif

        let rawWriter: any DatabaseWriter
        if inMemory {
            rawWriter = try DatabaseQueue(configuration: config)
        } else {
            let dbPath = customPath ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)
                .first!.appendingPathComponent("eh.sqlite").path
            // DatabasePool 自动启用 WAL 模式并提供并发只读连接池 + 串行写入连接
            rawWriter = try DatabasePool(path: dbPath, configuration: config)
        }
        dbQueue = QoSAlignedDatabaseAccess(writer: rawWriter)
        try migrator.migrate(rawWriter)
    }

    // MARK: - Schema 迁移

    private var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()

        migrator.registerMigration("v1") { db in
            // 下载记录表 (对应 Android DownloadsDao)
            try db.create(table: "download") { t in
                t.primaryKey("gid", .integer)
                t.column("token", .text).notNull()
                t.column("title", .text).notNull()
                t.column("titleJpn", .text)
                t.column("thumb", .text)
                t.column("category", .integer).notNull().defaults(to: 0)
                t.column("posted", .text)
                t.column("uploader", .text)
                t.column("rating", .real).defaults(to: 0)
                t.column("simpleLanguage", .text)
                t.column("pages", .integer).defaults(to: 0)
                t.column("state", .integer).notNull().defaults(to: 0)
                t.column("legacy", .integer).notNull().defaults(to: 0)
                t.column("date", .integer).notNull()
                t.column("label", .text)
            }

            // 下载标签表 (对应 Android DownloadLabelDao)
            try db.create(table: "downloadLabel") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("label", .text).notNull().unique()
                t.column("date", .integer).notNull()
            }

            // 浏览历史表 (对应 Android HistoryDao)
            try db.create(table: "history") { t in
                t.primaryKey("gid", .integer)
                t.column("token", .text).notNull()
                t.column("title", .text).notNull()
                t.column("titleJpn", .text)
                t.column("thumb", .text)
                t.column("category", .integer).notNull().defaults(to: 0)
                t.column("posted", .text)
                t.column("uploader", .text)
                t.column("rating", .real).defaults(to: 0)
                t.column("simpleLanguage", .text)
                t.column("pages", .integer).defaults(to: 0)
                t.column("mode", .integer).notNull().defaults(to: 0)
                t.column("date", .integer).notNull()
            }

            // 本地收藏表 (对应 Android LocalFavoritesDao)
            try db.create(table: "localFavorite") { t in
                t.primaryKey("gid", .integer)
                t.column("token", .text).notNull()
                t.column("title", .text).notNull()
                t.column("titleJpn", .text)
                t.column("thumb", .text)
                t.column("category", .integer).notNull().defaults(to: 0)
                t.column("posted", .text)
                t.column("uploader", .text)
                t.column("rating", .real).defaults(to: 0)
                t.column("simpleLanguage", .text)
                t.column("pages", .integer).defaults(to: 0)
                t.column("date", .integer).notNull()
            }

            // 快速搜索表 (对应 Android QuickSearchDao)
            try db.create(table: "quickSearch") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("name", .text)
                t.column("mode", .integer).notNull()
                t.column("category", .integer).notNull()
                t.column("keyword", .text)
                t.column("advanceSearch", .integer).notNull().defaults(to: 0)
                t.column("minRating", .integer).notNull().defaults(to: 0)
                t.column("pageFrom", .integer).notNull().defaults(to: 0)
                t.column("pageTo", .integer).notNull().defaults(to: 0)
                t.column("date", .integer).notNull()
            }

            // 过滤器表 (对应 Android FilterDao)
            try db.create(table: "filter") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("mode", .integer).notNull()
                t.column("text", .text)
                t.column("enable", .boolean).notNull().defaults(to: true)
                t.column("date", .integer).notNull()
            }
        }

        migrator.registerMigration("v2") { db in
            // 黑名单表 (对应 Android BlackListDao)
            try db.create(table: "blackList") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("badgayname", .text).notNull().indexed()
                t.column("reason", .text)
                t.column("angrywith", .text)
                t.column("addTime", .text)
                t.column("mode", .integer)
            }

            // 阅读书签表 (对应 Android BookmarksBao)
            try db.create(table: "bookmark") { t in
                t.primaryKey("gid", .integer)
                t.column("token", .text).notNull()
                t.column("title", .text).notNull()
                t.column("titleJpn", .text)
                t.column("thumb", .text)
                t.column("category", .integer).notNull().defaults(to: 0)
                t.column("posted", .text)
                t.column("uploader", .text)
                t.column("rating", .real).defaults(to: 0)
                t.column("simpleLanguage", .text)
                t.column("pages", .integer).defaults(to: 0)
                t.column("page", .integer).notNull().defaults(to: 0)
                t.column("date", .integer).notNull()
            }

            // 下载目录名映射表 (对应 Android DownloadDirnameDao)
            try db.create(table: "downloadDirname") { t in
                t.primaryKey("gid", .integer)
                t.column("dirname", .text).notNull()
            }

            // 画廊标签缓存表 (对应 Android GalleryTagsDao)
            try db.create(table: "galleryTags") { t in
                t.primaryKey("gid", .integer)
                t.column("rows", .text)
                t.column("artist", .text)
                t.column("cosplayer", .text)
                t.column("character", .text)
                t.column("female", .text)
                t.column("group", .text)
                t.column("language", .text)
                t.column("male", .text)
                t.column("misc", .text)
                t.column("mixed", .text)
                t.column("other", .text)
                t.column("parody", .text)
                t.column("reclass", .text)
                t.column("createTime", .datetime)
                t.column("updateTime", .datetime)
            }
        }

        migrator.registerMigration("v3-watch-later") { db in
            // 稍后再看完全保存在本机。独立于收藏，避免同步、登录状态或
            // 收藏夹变更影响用户临时保存的阅读队列。
            try db.create(table: "watchLater") { t in
                t.primaryKey("gid", .integer)
                t.column("token", .text).notNull()
                t.column("title", .text).notNull()
                t.column("titleJpn", .text)
                t.column("thumb", .text)
                t.column("category", .integer).notNull().defaults(to: 0)
                t.column("posted", .text)
                t.column("uploader", .text)
                t.column("rating", .real).defaults(to: 0)
                t.column("simpleLanguage", .text)
                t.column("pages", .integer).defaults(to: 0)
                t.column("date", .integer).notNull()
            }
        }

        migrator.registerMigration("v4-favorite-metadata-index") { db in
            try db.create(table: "favoriteMetadataIndex") { t in
                t.column("site", .integer).notNull()
                t.column("gid", .integer).notNull()
                t.column("token", .text).notNull()
                t.column("title", .text).notNull()
                t.column("titleJpn", .text)
                t.column("thumb", .text)
                t.column("category", .integer).notNull().defaults(to: 0)
                t.column("posted", .text)
                t.column("uploader", .text)
                t.column("rating", .real).notNull().defaults(to: 0)
                t.column("simpleLanguage", .text)
                t.column("pages", .integer).notNull().defaults(to: 0)
                t.column("tagsJSON", .text)
                t.column("favoriteSlot", .integer).notNull().defaults(to: -1)
                t.column("serverOrder", .integer).notNull()
                t.column("syncID", .text).notNull()
                t.column("syncedAt", .datetime).notNull()
                t.primaryKey(["site", "gid"])
            }
            try db.create(
                index: "favoriteMetadataIndex_site_slot_order",
                on: "favoriteMetadataIndex",
                columns: ["site", "favoriteSlot", "serverOrder"]
            )
            try db.create(
                index: "favoriteMetadataIndex_site_rating",
                on: "favoriteMetadataIndex",
                columns: ["site", "rating"]
            )
        }

        migrator.registerMigration("v5-favorite-thumbnail-dimensions") { db in
            try db.alter(table: "favoriteMetadataIndex") { t in
                t.add(column: "thumbWidth", .integer)
                t.add(column: "thumbHeight", .integer)
            }
        }

        migrator.registerMigration("v6-local-manual-order") { db in
            for table in ["quickSearch", "download"] {
                try db.alter(table: table) { t in t.add(column: "sortIndex", .integer) }
            }
        }

        migrator.registerMigration("v7-sync-tombstones") { db in
            try db.create(table: "syncTombstone", ifNotExists: true) { t in
                t.primaryKey("entityKey", .text)
                t.column("deletedAt", .double).notNull()
            }
        }

        migrator.registerMigration("v8-favorite-index-owner") { db in
            try db.create(table: "favoriteIndexOwner") { t in
                t.primaryKey("id", .integer)
                t.column("account", .text).notNull()
                t.column("session", .text).notNull()
            }
        }

        return migrator
    }

    // MARK: - 同步墓碑

    public static let historyClearedTombstoneKey = "hist_cleared_at"

    public static func historyTombstoneKey(gid: Int64) -> String { "hist:\(gid)" }
    public static func localFavoriteTombstoneKey(gid: Int64) -> String { "fav:\(gid)" }
    public static func watchLaterTombstoneKey(gid: Int64) -> String { "wl:\(gid)" }
    public static func bookmarkTombstoneKey(gid: Int64) -> String { "bm:\(gid)" }

    public static func quickSearchTombstoneKey(_ record: QuickSearchRecord) -> String {
        "qs:\(record.name ?? "")|\(record.mode)|\(record.category)|\(record.keyword ?? "")|\(record.advanceSearch)|\(record.minRating)|\(record.pageFrom)|\(record.pageTo)"
    }

    public static func filterTombstoneKey(_ record: FilterRecord) -> String {
        "flt:\(record.mode)|\(record.text ?? "")"
    }

    private static func upsertTombstone(
        db: Database,
        key: String,
        deletedAt: TimeInterval = Date().timeIntervalSince1970
    ) throws {
        try db.execute(
            sql: """
            INSERT INTO syncTombstone (entityKey, deletedAt) VALUES (?, ?)
            ON CONFLICT(entityKey) DO UPDATE SET deletedAt = MAX(syncTombstone.deletedAt, excluded.deletedAt)
            """,
            arguments: [key, deletedAt]
        )
    }

    private static func deleteTombstone(db: Database, key: String) throws {
        try db.execute(sql: "DELETE FROM syncTombstone WHERE entityKey = ?", arguments: [key])
    }

    public func getAllSyncTombstones() throws -> [String: TimeInterval] {
        try dbQueue.read { db in
            let rows = try Row.fetchAll(db, sql: "SELECT entityKey, deletedAt FROM syncTombstone")
            var result: [String: TimeInterval] = [:]
            result.reserveCapacity(rows.count)
            for row in rows {
                let key: String = row["entityKey"]
                let deletedAt: TimeInterval = row["deletedAt"]
                result[key] = deletedAt
            }
            return result
        }
    }

    public func deleteSyncTombstones(_ keys: [String]) throws {
        guard !keys.isEmpty else { return }
        try dbQueue.write { db in
            for key in keys {
                try Self.deleteTombstone(db: db, key: key)
            }
        }
    }

    public func mergeSyncTombstones(
        _ remote: [String: TimeInterval],
        retentionSeconds: TimeInterval = 90 * 86400,
        isKeyEnabled: (String) -> Bool = { _ in true }
    ) throws -> [String: TimeInterval] {
        let cutoff = Date().timeIntervalSince1970 - retentionSeconds
        return try dbQueue.write { db in
            let rows = try Row.fetchAll(db, sql: "SELECT entityKey, deletedAt FROM syncTombstone")
            var localRetained: [String: TimeInterval] = [:]
            var snapshotTombstones: [String: TimeInterval] = [:]
            localRetained.reserveCapacity(rows.count + remote.count)
            snapshotTombstones.reserveCapacity(rows.count + remote.count)

            for row in rows {
                let key: String = row["entityKey"]
                let deletedAt: TimeInterval = row["deletedAt"]
                guard deletedAt >= cutoff else { continue }
                localRetained[key] = max(localRetained[key] ?? 0, deletedAt)
                if isKeyEnabled(key) {
                    snapshotTombstones[key] = max(snapshotTombstones[key] ?? 0, deletedAt)
                }
            }
            for (key, deletedAt) in remote where deletedAt >= cutoff {
                snapshotTombstones[key] = max(snapshotTombstones[key] ?? 0, deletedAt)
                if isKeyEnabled(key) {
                    localRetained[key] = max(localRetained[key] ?? 0, deletedAt)
                }
            }

            try db.execute(sql: "DELETE FROM syncTombstone")
            for (key, deletedAt) in localRetained {
                try db.execute(
                    sql: "INSERT INTO syncTombstone (entityKey, deletedAt) VALUES (?, ?)",
                    arguments: [key, deletedAt]
                )
            }
            return snapshotTombstones
        }
    }

    public func purgeRecordsMatchingSyncTombstones(
        historyGIDs: [Int64],
        localFavoriteGIDs: [Int64],
        watchLaterGIDs: [Int64],
        bookmarkGIDs: [Int64],
        quickSearchIDs: [Int64],
        filterIDs: [Int64]
    ) throws {
        guard !historyGIDs.isEmpty
            || !localFavoriteGIDs.isEmpty
            || !watchLaterGIDs.isEmpty
            || !bookmarkGIDs.isEmpty
            || !quickSearchIDs.isEmpty
            || !filterIDs.isEmpty else { return }

        try dbQueue.write { db in
            for gid in historyGIDs {
                _ = try HistoryRecord.deleteOne(db, key: gid)
            }
            for gid in localFavoriteGIDs {
                _ = try LocalFavoriteRecord.deleteOne(db, key: gid)
            }
            for gid in watchLaterGIDs {
                _ = try WatchLaterRecord.deleteOne(db, key: gid)
            }
            for gid in bookmarkGIDs {
                _ = try BookmarkRecord.deleteOne(db, key: gid)
            }
            for id in quickSearchIDs {
                _ = try QuickSearchRecord.deleteOne(db, key: id)
            }
            for id in filterIDs {
                _ = try FilterRecord.deleteOne(db, key: id)
            }
        }
    }

    public func reorderDownloads(moving ids: [Int64], before destination: Int64?) throws {
        try reorder(table: "download", key: "gid", moving: ids, before: destination)
    }

    public func reorderQuickSearches(moving ids: [Int64], before destination: Int64?) throws {
        try reorder(table: "quickSearch", key: "id", moving: ids, before: destination)
    }

    private func reorder(table: String, key: String, moving ids: [Int64], before destination: Int64?) throws {
        // Identifiers are internal constants; all external values use bindings.
        try dbQueue.write { db in
            let current = try Int64.fetchAll(db, sql:
                "SELECT \(key) FROM \(table) ORDER BY sortIndex IS NULL, sortIndex, date DESC, \(key) DESC")
            let sources = Set(ids)
            guard !sources.isEmpty, sources.isSubset(of: Set(current)),
                  destination.map({ current.contains($0) && !sources.contains($0) }) ?? true else { return }
            let moved = current.filter { sources.contains($0) }
            var result = current.filter { !sources.contains($0) }
            let index = destination.flatMap { result.firstIndex(of: $0) } ?? result.count
            result.insert(contentsOf: moved, at: index)
            guard result != current else { return }
            for (position, id) in result.enumerated() {
                try db.execute(sql: "UPDATE \(table) SET sortIndex = ? WHERE \(key) = ?", arguments: [position, id])
            }
        }
    }

    // MARK: - 下载操作

    public func insertDownload(_ info: DownloadRecord) throws {
        try dbQueue.write { db in
            try info.insert(db)
        }
    }

    public func getAllDownloads() throws -> [DownloadRecord] {
        try dbQueue.read { db in
            try DownloadRecord.fetchAll(db, sql: "SELECT * FROM download ORDER BY sortIndex IS NULL, sortIndex, date DESC, gid DESC")
        }
    }

    public func getDownload(gid: Int64) throws -> DownloadRecord? {
        try dbQueue.read { db in
            try DownloadRecord.fetchOne(db, key: gid)
        }
    }

    public func updateDownloadState(gid: Int64, state: Int) throws {
        try dbQueue.write { db in
            if var record = try DownloadRecord.fetchOne(db, key: gid) {
                record.state = state
                try record.update(db)
            }
        }
    }

    public func deleteDownload(gid: Int64) throws {
        try dbQueue.write { db in
            _ = try DownloadRecord.deleteOne(db, key: gid)
        }
    }

    // MARK: - 历史记录操作

    public func insertHistory(_ record: HistoryRecord) throws {
        try dbQueue.write { db in
            try record.save(db)  // INSERT OR REPLACE
            try Self.deleteTombstone(db: db, key: Self.historyTombstoneKey(gid: record.gid))
        }
    }

    public func getAllHistory(limit: Int = 100) throws -> [HistoryRecord] {
        try dbQueue.read { db in
            try HistoryRecord.order(Column("date").desc).limit(limit).fetchAll(db)
        }
    }

    public func deleteHistory(gid: Int64) throws {
        try dbQueue.write { db in
            _ = try HistoryRecord.deleteOne(db, key: gid)
            try Self.upsertTombstone(db: db, key: Self.historyTombstoneKey(gid: gid))
        }
    }

    public func clearHistory() throws {
        try dbQueue.write { db in
            _ = try HistoryRecord.deleteAll(db)
            try Self.upsertTombstone(db: db, key: Self.historyClearedTombstoneKey)
        }
    }

    /// 限制历史记录数量 (对齐 Android Settings.getHistoryInfoSize() / EhDB.trimHistory)
    public func trimHistory(maxCount: Int) throws {
        try dbQueue.write { db in
            let total = try HistoryRecord.fetchCount(db)
            if total > maxCount {
                // 删除最旧的多余记录
                let excess = total - maxCount
                let oldest = try HistoryRecord
                    .order(Column("date").asc)
                    .limit(excess)
                    .fetchAll(db)
                for record in oldest {
                    _ = try HistoryRecord.deleteOne(db, key: record.gid)
                }
            }
        }
    }

    // MARK: - 本地收藏操作

    public func insertLocalFavorite(_ record: LocalFavoriteRecord) throws {
        try dbQueue.write { db in
            try record.save(db)
            try Self.deleteTombstone(db: db, key: Self.localFavoriteTombstoneKey(gid: record.gid))
        }
    }

    public func getAllLocalFavorites() throws -> [LocalFavoriteRecord] {
        try dbQueue.read { db in
            try LocalFavoriteRecord.order(Column("date").desc).fetchAll(db)
        }
    }

    public func deleteLocalFavorite(gid: Int64) throws {
        try dbQueue.write { db in
            _ = try LocalFavoriteRecord.deleteOne(db, key: gid)
            try Self.upsertTombstone(db: db, key: Self.localFavoriteTombstoneKey(gid: gid))
        }
    }

    /// 返回当前已存在的本地收藏 GID 集合，用于备份导入预览与防覆盖去重。
    public func existingLocalFavoriteGIDs() throws -> Set<Int64> {
        try dbQueue.read { db in
            let gids = try Int64.fetchAll(db, sql: "SELECT gid FROM localFavorite")
            return Set(gids)
        }
    }

    /// 返回当前已存在的阅读历史 GID 集合，用于备份导入预览与防覆盖去重。
    public func existingHistoryGIDs() throws -> Set<Int64> {
        try dbQueue.read { db in
            let gids = try Int64.fetchAll(db, sql: "SELECT gid FROM history")
            return Set(gids)
        }
    }

    /// 单向导入本地收藏：仅写入尚不存在的 GID，绝不覆盖已有记录。
    public func importLocalFavoritesIgnoringExisting(_ records: [LocalFavoriteRecord]) throws -> Int {
        guard !records.isEmpty else { return 0 }
        return try dbQueue.write { db in
            let existing = Set(try Int64.fetchAll(db, sql: "SELECT gid FROM localFavorite"))
            var seen = existing
            var inserted = 0
            for record in records where seen.insert(record.gid).inserted {
                try record.insert(db)
                inserted += 1
            }
            return inserted
        }
    }

    /// 单向导入阅读历史：仅写入尚不存在的 GID，绝不覆盖已有记录。
    public func importHistoryIgnoringExisting(_ records: [HistoryRecord]) throws -> Int {
        guard !records.isEmpty else { return 0 }
        return try dbQueue.write { db in
            let existing = Set(try Int64.fetchAll(db, sql: "SELECT gid FROM history"))
            var seen = existing
            var inserted = 0
            for record in records where seen.insert(record.gid).inserted {
                try record.insert(db)
                inserted += 1
            }
            return inserted
        }
    }

    // MARK: - 云收藏元数据索引

    /// 在一个事务中清除旧账号、绑定新账号并使旧的分页写入失效。
    public func openFavoriteIndex(account: String) throws -> UUID {
        try dbQueue.write { db in
            let previous = try String.fetchOne(db, sql: "SELECT account FROM favoriteIndexOwner WHERE id = 1")
            if previous != account {
                _ = try FavoriteMetadataRecord.deleteAll(db)
            }
            let session = UUID()
            try db.execute(sql: "INSERT OR REPLACE INTO favoriteIndexOwner (id, account, session) VALUES (1, ?, ?)",
                           arguments: [account, session.uuidString])
            return session
        }
    }

    private static func checkFavoriteSession(_ session: UUID, in db: Database) throws {
        let owner = try String.fetchOne(db, sql: "SELECT session FROM favoriteIndexOwner WHERE id = 1")
        guard owner == session.uuidString else { throw CancellationError() }
    }

    public func saveFavoriteMetadataPage(_ records: [FavoriteMetadataRecord], session: UUID) throws {
        guard !records.isEmpty else { return }
        try dbQueue.write { db in
            try Self.checkFavoriteSession(session, in: db)
            for record in records { try record.save(db) }
        }
    }

    public func finishFavoriteMetadataSync(site: Int, syncID: String, session: UUID) throws {
        try dbQueue.write { db in
            try Self.checkFavoriteSession(session, in: db)
            _ = try FavoriteMetadataRecord
                .filter(Column("site") == site && Column("syncID") != syncID)
                .deleteAll(db)
        }
    }

    public func clearAllFavoriteMetadata() throws {
        try dbQueue.write { db in
            _ = try FavoriteMetadataRecord.deleteAll(db)
            try db.execute(sql: "DELETE FROM favoriteIndexOwner")
        }
    }

    public func favoriteMetadataCount(site: Int, session: UUID) throws -> Int {
        try dbQueue.read { db in
            try Self.checkFavoriteSession(session, in: db)
            return try FavoriteMetadataRecord.filter(Column("site") == site).fetchCount(db)
        }
    }

    public func fetchFavoriteMetadata(
        site: Int,
        slot: Int? = nil,
        query: String = "",
        sort: FavoriteMetadataSort = .serverOrder,
        session: UUID
    ) throws -> [FavoriteMetadataRecord] {
        try dbQueue.read { db in
            try Self.checkFavoriteSession(session, in: db)
            var request = FavoriteMetadataRecord.filter(Column("site") == site)
            if let slot, slot >= 0 {
                request = request.filter(Column("favoriteSlot") == slot)
            }
            let normalizedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
            if !normalizedQuery.isEmpty {
                let pattern = "%\(normalizedQuery)%"
                request = request.filter(
                    Column("title").like(pattern)
                        || Column("titleJpn").like(pattern)
                        || Column("uploader").like(pattern)
                        || Column("tagsJSON").like(pattern)
                )
            }
            switch sort {
            case .serverOrder, .addedAt:
                request = request.order(Column("serverOrder").asc)
            case .uploadedAt:
                request = request.order(Column("posted").desc, Column("serverOrder").asc)
            case .rating:
                request = request.order(Column("rating").desc, Column("serverOrder").asc)
            }
            return try request.fetchAll(db)
        }
    }

    // MARK: - 稍后再看

    public func saveToWatchLater(_ record: WatchLaterRecord) throws {
        try dbQueue.write { db in
            try record.save(db)
            try Self.deleteTombstone(db: db, key: Self.watchLaterTombstoneKey(gid: record.gid))
        }
    }

    public func getAllWatchLater() throws -> [WatchLaterRecord] {
        try dbQueue.read { db in
            try WatchLaterRecord.order(Column("date").desc).fetchAll(db)
        }
    }

    public func containsWatchLater(gid: Int64) throws -> Bool {
        try dbQueue.read { db in
            try WatchLaterRecord.fetchOne(db, key: gid) != nil
        }
    }

    public func deleteWatchLater(gid: Int64) throws {
        try dbQueue.write { db in
            _ = try WatchLaterRecord.deleteOne(db, key: gid)
            try Self.upsertTombstone(db: db, key: Self.watchLaterTombstoneKey(gid: gid))
        }
    }

    public func clearWatchLater() throws {
        try dbQueue.write { db in
            let gids = try Int64.fetchAll(db, sql: "SELECT gid FROM watchLater")
            _ = try WatchLaterRecord.deleteAll(db)
            let now = Date().timeIntervalSince1970
            for gid in gids {
                try Self.upsertTombstone(db: db, key: Self.watchLaterTombstoneKey(gid: gid), deletedAt: now)
            }
        }
    }

    // MARK: - 快速搜索操作

    public func getAllQuickSearches() throws -> [QuickSearchRecord] {
        try dbQueue.read { db in
            try QuickSearchRecord.fetchAll(db, sql: "SELECT * FROM quickSearch ORDER BY sortIndex IS NULL, sortIndex, date DESC, id DESC")
        }
    }

    public func insertQuickSearch(_ record: QuickSearchRecord) throws {
        try dbQueue.write { db in
            try record.insert(db)
            try Self.deleteTombstone(db: db, key: Self.quickSearchTombstoneKey(record))
        }
    }

    public func deleteQuickSearch(id: Int64) throws {
        try dbQueue.write { db in
            if let record = try QuickSearchRecord.fetchOne(db, key: id) {
                try Self.upsertTombstone(db: db, key: Self.quickSearchTombstoneKey(record))
            }
            _ = try QuickSearchRecord.deleteOne(db, key: id)
        }
    }

    // MARK: - 下载标签操作

    public func getAllDownloadLabels() throws -> [DownloadLabelRecord] {
        try dbQueue.read { db in
            try DownloadLabelRecord.order(Column("date").asc).fetchAll(db)
        }
    }

    public func insertDownloadLabel(_ label: String) throws {
        try dbQueue.write { db in
            let record = DownloadLabelRecord(label: label, date: Date())
            try record.insert(db)
        }
    }

    // MARK: - 过滤器操作

    public func getAllFilters() throws -> [FilterRecord] {
        try dbQueue.read { db in
            try FilterRecord.fetchAll(db)
        }
    }

    public func insertFilter(_ record: FilterRecord) throws {
        try dbQueue.write { db in
            try record.insert(db)
            try Self.deleteTombstone(db: db, key: Self.filterTombstoneKey(record))
        }
    }

    public func deleteFilter(id: Int64) throws {
        try dbQueue.write { db in
            if let record = try FilterRecord.fetchOne(db, key: id) {
                try Self.upsertTombstone(db: db, key: Self.filterTombstoneKey(record))
            }
            _ = try FilterRecord.deleteOne(db, key: id)
        }
    }

    public func triggerFilter(id: Int64) throws {
        try dbQueue.write { db in
            if var record = try FilterRecord.fetchOne(db, key: id) {
                record.enable.toggle()
                try record.update(db)
            }
        }
    }

    // MARK: - 下载标签操作 (补全)

    public func updateDownloadLabel(_ record: DownloadLabelRecord) throws {
        try dbQueue.write { db in
            try record.update(db)
        }
    }

    public func deleteDownloadLabel(id: Int64) throws {
        try dbQueue.write { db in
            _ = try DownloadLabelRecord.deleteOne(db, key: id)
        }
    }

    // MARK: - 快速搜索操作 (补全)

    public func updateQuickSearch(_ record: QuickSearchRecord) throws {
        try dbQueue.write { db in
            try record.update(db)
            try Self.deleteTombstone(db: db, key: Self.quickSearchTombstoneKey(record))
        }
    }

    public func insertQuickSearchList(_ records: [QuickSearchRecord]) throws {
        try dbQueue.write { db in
            for record in records {
                try record.insert(db)
                try Self.deleteTombstone(db: db, key: Self.quickSearchTombstoneKey(record))
            }
        }
    }

    // MARK: - 下载操作 (补全)

    public func deleteAllDownloads() throws {
        try dbQueue.write { db in
            _ = try DownloadRecord.deleteAll(db)
        }
    }

    public func updateDownload(_ record: DownloadRecord) throws {
        try dbQueue.write { db in
            try record.update(db)
        }
    }

    // MARK: - 本地收藏操作 (补全)

    public func containsLocalFavorite(gid: Int64) throws -> Bool {
        try dbQueue.read { db in
            try LocalFavoriteRecord.fetchOne(db, key: gid) != nil
        }
    }

    public func searchLocalFavorites(query: String) throws -> [LocalFavoriteRecord] {
        try dbQueue.read { db in
            try LocalFavoriteRecord
                .filter(Column("title").like("%\(query)%") || Column("titleJpn").like("%\(query)%"))
                .order(Column("date").desc)
                .fetchAll(db)
        }
    }

    public func getLocalFavorite(gid: Int64) throws -> LocalFavoriteRecord? {
        try dbQueue.read { db in
            try LocalFavoriteRecord.fetchOne(db, key: gid)
        }
    }

    // MARK: - 历史记录操作 (补全)

    public func countHistory() throws -> Int {
        try dbQueue.read { db in
            try HistoryRecord.fetchCount(db)
        }
    }

    public func searchHistory(query: String) throws -> [HistoryRecord] {
        try dbQueue.read { db in
            try HistoryRecord
                .filter(Column("title").like("%\(query)%") || Column("titleJpn").like("%\(query)%"))
                .order(Column("date").desc)
                .fetchAll(db)
        }
    }

    // MARK: - 黑名单操作

    public func getAllBlackList() throws -> [BlackListRecord] {
        try dbQueue.read { db in
            try BlackListRecord.fetchAll(db)
        }
    }

    public func inBlackList(name: String) throws -> Bool {
        try dbQueue.read { db in
            try BlackListRecord.filter(Column("badgayname") == name).fetchCount(db) > 0
        }
    }

    public func insertBlackList(_ record: BlackListRecord) throws {
        try dbQueue.write { db in
            try record.insert(db)
        }
    }

    public func deleteBlackList(id: Int64) throws {
        try dbQueue.write { db in
            _ = try BlackListRecord.deleteOne(db, key: id)
        }
    }

    // MARK: - 阅读书签操作

    public func getAllBookmarks() throws -> [BookmarkRecord] {
        try dbQueue.read { db in
            try BookmarkRecord.order(Column("date").desc).fetchAll(db)
        }
    }

    public func getBookmark(gid: Int64) throws -> BookmarkRecord? {
        try dbQueue.read { db in
            try BookmarkRecord.fetchOne(db, key: gid)
        }
    }

    public func insertBookmark(_ record: BookmarkRecord) throws {
        try dbQueue.write { db in
            try record.save(db)
            try Self.deleteTombstone(db: db, key: Self.bookmarkTombstoneKey(gid: record.gid))
        }
    }

    public func deleteBookmark(gid: Int64) throws {
        try dbQueue.write { db in
            _ = try BookmarkRecord.deleteOne(db, key: gid)
            try Self.upsertTombstone(db: db, key: Self.bookmarkTombstoneKey(gid: gid))
        }
    }

    // MARK: - 下载目录名映射操作

    public func getDownloadDirname(gid: Int64) throws -> String? {
        try dbQueue.read { db in
            try DownloadDirnameRecord.fetchOne(db, key: gid)?.dirname
        }
    }

    public func putDownloadDirname(gid: Int64, dirname: String) throws {
        try dbQueue.write { db in
            let record = DownloadDirnameRecord(gid: gid, dirname: dirname)
            try record.save(db)
        }
    }

    public func removeDownloadDirname(gid: Int64) throws {
        try dbQueue.write { db in
            _ = try DownloadDirnameRecord.deleteOne(db, key: gid)
        }
    }

    public func clearDownloadDirnames() throws {
        try dbQueue.write { db in
            _ = try DownloadDirnameRecord.deleteAll(db)
        }
    }

    // MARK: - 画廊标签缓存操作

    public func getGalleryTags(gid: Int64) throws -> GalleryTagsRecord? {
        try dbQueue.read { db in
            try GalleryTagsRecord.fetchOne(db, key: gid)
        }
    }

    public func insertGalleryTags(_ record: GalleryTagsRecord) throws {
        try dbQueue.write { db in
            try record.save(db)
        }
    }

    public func deleteGalleryTags(gid: Int64) throws {
        try dbQueue.write { db in
            _ = try GalleryTagsRecord.deleteOne(db, key: gid)
        }
    }

    // MARK: - 数据导入/导出

    public func exportDatabase(to url: URL) throws -> Bool {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try dbQueue.backup(to: DatabaseQueue(path: url.path))
        return true
    }

    public func importDatabase(from url: URL) throws {
        let srcQueue = try DatabaseQueue(path: url.path)
        let batchSize = 500

        // 分批导入各表, 避免一次性加载全部记录导致 OOM (V-06 修复)
        try batchSave(DownloadRecord.self, from: srcQueue, batchSize: batchSize)
        try batchSave(HistoryRecord.self, from: srcQueue, batchSize: batchSize)
        try batchSave(LocalFavoriteRecord.self, from: srcQueue, batchSize: batchSize)
        // QuickSearch/Filter 使用 insert (生成新 autoincrement ID)
        try batchInsert(QuickSearchRecord.self, from: srcQueue, batchSize: batchSize)
        try batchInsert(FilterRecord.self, from: srcQueue, batchSize: batchSize)
    }

    /// 分批导入 (save = INSERT OR REPLACE)
    private func batchSave<T: FetchableRecord & PersistableRecord>(
        _ type: T.Type, from source: DatabaseQueue, batchSize: Int
    ) throws {
        var offset = 0
        while true {
            let batch: [T] = try source.read { db in
                try T.limit(batchSize, offset: offset).fetchAll(db)
            }
            guard !batch.isEmpty else { break }
            try dbQueue.write { db in
                for record in batch {
                    try record.save(db)
                }
            }
            if batch.count < batchSize { break }
            offset += batchSize
        }
    }

    /// 分批导入 (insert = 新建记录, 用于 autoincrement 表)
    private func batchInsert<T: FetchableRecord & PersistableRecord>(
        _ type: T.Type, from source: DatabaseQueue, batchSize: Int
    ) throws {
        var offset = 0
        while true {
            let batch: [T] = try source.read { db in
                try T.limit(batchSize, offset: offset).fetchAll(db)
            }
            guard !batch.isEmpty else { break }
            try dbQueue.write { db in
                for record in batch {
                    try record.insert(db)
                }
            }
            if batch.count < batchSize { break }
            offset += batchSize
        }
    }

    // MARK: - 数据库维护 (V-05 修复: 定期 VACUUM)

    /// 执行数据库维护 (integrity_check + VACUUM + WAL checkpoint)
    /// 调用时机: 每 7 天一次, 由 App 启动时检查
    public func performMaintenanceIfNeeded() {
        guard !isDegraded else { return } // 内存数据库无需维护

        let key = "eh_lastDatabaseMaintenance"
        let lastDate = UserDefaults.standard.object(forKey: key) as? Date ?? .distantPast
        let interval: TimeInterval = 7 * 24 * 3600 // 7 天
        guard Date().timeIntervalSince(lastDate) > interval else { return }

        do {
            // 先执行完整性检查，防止在损坏的数据库上 VACUUM 扩大损坏
            let integrityOk: Bool = try dbQueue.read { db in
                // quick_check 比 integrity_check 快，足以检测大多数损坏
                let result = try String.fetchOne(db, sql: "PRAGMA quick_check")
                return result == "ok"
            }

            guard integrityOk else {
                print("[EhDatabase] ⚠️ quick_check 失败，数据库可能损坏，跳过 VACUUM")
                return
            }

            // VACUUM 必须在事务外执行，使用 barrierWriteWithoutTransaction 确保与并发读互斥
            try dbQueue.barrierWriteWithoutTransaction { db in
                // 先 checkpoint WAL 文件, 减少 VACUUM 耗时
                try db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)")
                // VACUUM: 重建数据库文件, 回收碎片空间
                try db.execute(sql: "VACUUM")
            }
            UserDefaults.standard.set(Date(), forKey: key)
            print("[EhDatabase] ✅ Maintenance completed: VACUUM + WAL checkpoint")
        } catch {
            print("[EhDatabase] ⚠️ Maintenance failed: \(error)")
        }
    }

    // MARK: - 响应式观测 (GRDB ValueObservation)

    /// 实时观测浏览历史变更（按访问时间倒序，限制条数）。
    public func observeHistory(limit: Int) -> AsyncThrowingStream<[HistoryRecord], Error> {
        observe { db in
            try HistoryRecord.order(Column("date").desc).limit(limit).fetchAll(db)
        }
    }

    /// 实时观测“稍后再看”列表变更（按加入时间倒序）。
    public func observeWatchLater() -> AsyncThrowingStream<[WatchLaterRecord], Error> {
        observe { db in
            try WatchLaterRecord.order(Column("date").desc).fetchAll(db)
        }
    }

    /// 实时观测本地收藏列表变更（按收藏时间倒序）。
    public func observeLocalFavorites() -> AsyncThrowingStream<[LocalFavoriteRecord], Error> {
        observe { db in
            try LocalFavoriteRecord.order(Column("date").desc).fetchAll(db)
        }
    }

    /// 将 GRDB ValueObservation 封装为标准 Swift Concurrency AsyncThrowingStream，
    /// 使上层 UI 模块无需直接依赖 GRDB，并在消费任务取消时自动停止数据库监听。
    private func observe<T: Sendable>(
        _ fetch: @escaping @Sendable (Database) throws -> T
    ) -> AsyncThrowingStream<T, Error> {
        let dbWriter = dbQueue.writer
        return AsyncThrowingStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            // 必须以与 DatabasePool.qos (.userInitiated) 一致的优先级运行并归还连接池信号量，
            // 避免 Pool.swift 中 DispatchSemaphore 因低优先级线程释放信号量触发优先级反转告警。
            let task = Task.detached(priority: .userInitiated) {
                let observation = ValueObservation.tracking(fetch)
                do {
                    for try await value in observation.values(
                        in: dbWriter,
                        scheduling: .async(onQueue: .global(qos: .userInitiated)),
                        bufferingPolicy: .bufferingNewest(1)
                    ) {
                        guard !Task.isCancelled else { break }
                        continuation.yield(value)
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }
}

// MARK: - GRDB 记录类型

public struct DownloadRecord: Codable, FetchableRecord, PersistableRecord, Sendable {
    public static let databaseTableName = "download"

    public var sortIndex: Int? = nil

    public var gid: Int64
    public var token: String
    public var title: String
    public var titleJpn: String?
    public var thumb: String?
    public var category: Int
    public var posted: String?
    public var uploader: String?
    public var rating: Float
    public var simpleLanguage: String?
    public var pages: Int
    public var state: Int
    public var legacy: Int
    public var date: Date
    public var label: String?

    public init(gid: Int64, token: String, title: String, titleJpn: String? = nil,
                thumb: String? = nil, category: Int = 0, posted: String? = nil,
                uploader: String? = nil, rating: Float = 0, simpleLanguage: String? = nil,
                pages: Int = 0, state: Int = 0, label: String? = nil, date: Date = .init()) {
        self.gid = gid; self.token = token; self.title = title
        self.titleJpn = titleJpn; self.thumb = thumb
        self.category = category; self.posted = posted
        self.uploader = uploader; self.rating = rating
        self.simpleLanguage = simpleLanguage; self.pages = pages
        self.state = state; self.legacy = 0; self.date = date
        self.label = label
    }
}

public struct HistoryRecord: Codable, FetchableRecord, PersistableRecord, Sendable {
    public static let databaseTableName = "history"

    public var gid: Int64
    public var token: String
    public var title: String
    public var titleJpn: String?
    public var thumb: String?
    public var category: Int
    public var posted: String?
    public var uploader: String?
    public var rating: Float
    public var simpleLanguage: String?
    public var pages: Int
    public var mode: Int
    public var date: Date

    public init(gid: Int64, token: String, title: String, titleJpn: String? = nil,
                thumb: String? = nil, category: Int = 0, posted: String? = nil,
                uploader: String? = nil, rating: Float = 0, simpleLanguage: String? = nil,
                pages: Int = 0, mode: Int = 0, date: Date = .init()) {
        self.gid = gid; self.token = token; self.title = title
        self.titleJpn = titleJpn; self.thumb = thumb
        self.category = category; self.posted = posted
        self.uploader = uploader; self.rating = rating
        self.simpleLanguage = simpleLanguage; self.pages = pages
        self.mode = mode; self.date = date
    }
}

public struct LocalFavoriteRecord: Codable, FetchableRecord, PersistableRecord, Sendable {
    public static let databaseTableName = "localFavorite"

    public var gid: Int64
    public var token: String
    public var title: String
    public var titleJpn: String?
    public var thumb: String?
    public var category: Int
    public var posted: String?
    public var uploader: String?
    public var rating: Float
    public var simpleLanguage: String?
    public var pages: Int
    public var date: Date

    public init(gid: Int64, token: String, title: String, category: Int = 0,
                pages: Int = 0, date: Date = .init()) {
        self.gid = gid; self.token = token; self.title = title
        self.category = category; self.pages = pages; self.date = date; self.rating = 0
    }
}

public enum FavoriteMetadataSort: String, Codable, Sendable, CaseIterable {
    case serverOrder
    case uploadedAt
    case addedAt
    case rating
}

/// Complete local metadata mirror of cloud favorites. `syncID` makes page-wise
/// background updates crash-safe: old rows are removed only after every cursor
/// page has been stored successfully.
public struct FavoriteMetadataRecord: Codable, FetchableRecord, PersistableRecord, Sendable {
    public static let databaseTableName = "favoriteMetadataIndex"

    public var site: Int
    public var gid: Int64
    public var token: String
    public var title: String
    public var titleJpn: String?
    public var thumb: String?
    public var thumbWidth: Int?
    public var thumbHeight: Int?
    public var category: Int
    public var posted: String?
    public var uploader: String?
    public var rating: Float
    public var simpleLanguage: String?
    public var pages: Int
    public var tagsJSON: String?
    public var favoriteSlot: Int
    public var serverOrder: Int
    public var syncID: String
    public var syncedAt: Date

    public init(
        site: Int,
        gid: Int64,
        token: String,
        title: String,
        titleJpn: String? = nil,
        thumb: String? = nil,
        thumbWidth: Int? = nil,
        thumbHeight: Int? = nil,
        category: Int = 0,
        posted: String? = nil,
        uploader: String? = nil,
        rating: Float = 0,
        simpleLanguage: String? = nil,
        pages: Int = 0,
        tagsJSON: String? = nil,
        favoriteSlot: Int = -1,
        serverOrder: Int,
        syncID: String,
        syncedAt: Date = Date()
    ) {
        self.site = site
        self.gid = gid
        self.token = token
        self.title = title
        self.titleJpn = titleJpn
        self.thumb = thumb
        self.thumbWidth = thumbWidth
        self.thumbHeight = thumbHeight
        self.category = category
        self.posted = posted
        self.uploader = uploader
        self.rating = rating
        self.simpleLanguage = simpleLanguage
        self.pages = pages
        self.tagsJSON = tagsJSON
        self.favoriteSlot = favoriteSlot
        self.serverOrder = serverOrder
        self.syncID = syncID
        self.syncedAt = syncedAt
    }
}

public struct WatchLaterRecord: Codable, FetchableRecord, PersistableRecord, Sendable {
    public static let databaseTableName = "watchLater"

    public var gid: Int64
    public var token: String
    public var title: String
    public var titleJpn: String?
    public var thumb: String?
    public var category: Int
    public var posted: String?
    public var uploader: String?
    public var rating: Float
    public var simpleLanguage: String?
    public var pages: Int
    public var date: Date

    public init(
        gid: Int64, token: String, title: String, titleJpn: String? = nil,
        thumb: String? = nil, category: Int = 0, posted: String? = nil,
        uploader: String? = nil, rating: Float = 0, simpleLanguage: String? = nil,
        pages: Int = 0, date: Date = .init()
    ) {
        self.gid = gid
        self.token = token
        self.title = title
        self.titleJpn = titleJpn
        self.thumb = thumb
        self.category = category
        self.posted = posted
        self.uploader = uploader
        self.rating = rating
        self.simpleLanguage = simpleLanguage
        self.pages = pages
        self.date = date
    }
}

public struct QuickSearchRecord: Codable, FetchableRecord, PersistableRecord, Sendable, Identifiable, Equatable {
    public static let databaseTableName = "quickSearch"

    public var sortIndex: Int? = nil

    public var id: Int64?
    public var name: String?
    public var mode: Int
    public var category: Int
    public var keyword: String?
    public var advanceSearch: Int
    public var minRating: Int
    public var pageFrom: Int
    public var pageTo: Int
    public var date: Date

    public init(name: String? = nil, mode: Int = 0, category: Int = 0, keyword: String? = nil,
                date: Date = .init()) {
        self.name = name; self.mode = mode; self.category = category; self.keyword = keyword
        self.advanceSearch = 0; self.minRating = 0; self.pageFrom = 0; self.pageTo = 0; self.date = date
    }
}

public struct DownloadLabelRecord: Codable, FetchableRecord, PersistableRecord, Sendable {
    public static let databaseTableName = "downloadLabel"

    public var id: Int64?
    public var label: String
    public var date: Date

    public init(label: String, date: Date = .init()) {
        self.label = label; self.date = date
    }
}

public struct FilterRecord: Codable, FetchableRecord, PersistableRecord, Sendable {
    public static let databaseTableName = "filter"

    public var id: Int64?
    public var mode: Int
    public var text: String?
    public var enable: Bool
    public var date: Date

    public init(mode: Int, text: String? = nil, enable: Bool = true, date: Date = .init()) {
        self.mode = mode; self.text = text; self.enable = enable; self.date = date
    }
}

// MARK: - 黑名单记录

public struct BlackListRecord: Codable, FetchableRecord, PersistableRecord, Sendable {
    public static let databaseTableName = "blackList"

    public var id: Int64?
    public var badgayname: String
    public var reason: String?
    public var angrywith: String?
    public var addTime: String?
    public var mode: Int?

    public init(badgayname: String, reason: String? = nil, angrywith: String? = nil,
                addTime: String? = nil, mode: Int? = nil) {
        self.badgayname = badgayname; self.reason = reason
        self.angrywith = angrywith; self.addTime = addTime; self.mode = mode
    }
}

// MARK: - 阅读书签记录

public struct BookmarkRecord: Codable, FetchableRecord, PersistableRecord, Sendable {
    public static let databaseTableName = "bookmark"

    public var gid: Int64
    public var token: String
    public var title: String
    public var titleJpn: String?
    public var thumb: String?
    public var category: Int
    public var posted: String?
    public var uploader: String?
    public var rating: Float
    public var simpleLanguage: String?
    public var pages: Int
    public var page: Int
    public var date: Date

    public init(gid: Int64, token: String, title: String, page: Int = 0,
                category: Int = 0, pages: Int = 0, date: Date = .init()) {
        self.gid = gid; self.token = token; self.title = title
        self.category = category; self.pages = pages; self.page = page
        self.date = date; self.rating = 0
    }
}

// MARK: - 下载目录名记录

public struct DownloadDirnameRecord: Codable, FetchableRecord, PersistableRecord, Sendable {
    public static let databaseTableName = "downloadDirname"

    public var gid: Int64
    public var dirname: String

    public init(gid: Int64, dirname: String) {
        self.gid = gid; self.dirname = dirname
    }
}

// MARK: - 画廊标签缓存记录

public struct GalleryTagsRecord: Codable, FetchableRecord, PersistableRecord, Sendable {
    public static let databaseTableName = "galleryTags"

    public var gid: Int64
    public var rows: String?
    public var artist: String?
    public var cosplayer: String?
    public var character: String?
    public var female: String?
    public var group: String?
    public var language: String?
    public var male: String?
    public var misc: String?
    public var mixed: String?
    public var other: String?
    public var parody: String?
    public var reclass: String?
    public var createTime: Date?
    public var updateTime: Date?

    public init(gid: Int64) {
        self.gid = gid
    }
}
