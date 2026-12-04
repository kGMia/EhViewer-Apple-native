//
//  EhTagDatabase.swift
//  EhCore
//
//  对应 Android EhTagDatabase.java
//  标签翻译数据库 - 将英文标签翻译成中文
//

import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// 标签翻译数据库
/// 支持从 eh-tag-translation 项目下载的数据库文件，使用 SQLite3 + FTS5 磁盘索引以降低常驻内存
public final class EhTagDatabase: @unchecked Sendable {
    public static let shared = EhTagDatabase()

    // MARK: - Namespace 映射 (对应 Android NAMESPACE_TO_PREFIX/PREFIX_TO_NAMESPACE)

    public static let namespaceToPrefix: [String: String] = [
        "rows": "n:",
        "artist": "a:",
        "cosplayer": "cos:",
        "character": "c:",
        "female": "f:",
        "group": "g:",
        "language": "l:",
        "male": "m:",
        "misc": "",
        "mixed": "x:",
        "other": "o:",
        "parody": "p:",
        "reclass": "r:"
    ]

    public static let prefixToNamespace: [String: String] = [
        "n:": "rows",
        "a:": "artist",
        "cos:": "cosplayer",
        "c:": "character",
        "f:": "female",
        "g:": "group",
        "l:": "language",
        "m:": "male",
        "": "misc",
        "x:": "mixed",
        "o:": "other",
        "p:": "parody",
        "r:": "reclass"
    ]

    // MARK: - 线程安全存储 (SQLite3 + NSCache)

    private static let missSentinel = "\u{0}__MISS__"

    /// 保护 SQLite 连接、预编译语句及加载状态的互斥锁
    private let lock = NSLock()

    /// 串行后台 I/O 队列 — 执行启动加载、迁移与 SQLite 编译
    private let ioQueue = DispatchQueue(label: "com.ehviewer.tags.io", qos: .utility)

    /// 热查询缓存 (包含负查询哨兵，避免未命中标签重复查表)
    private let translationCache: NSCache<NSString, NSString> = {
        let cache = NSCache<NSString, NSString>()
        cache.countLimit = 4096
        return cache
    }()

    /// 只读 SQLite 数据库句柄及预编译语句 — 仅在持有 lock 时访问
    private var _db: OpaquePointer?
    private var _stmtGetTranslation: OpaquePointer?
    private var _stmtPrefixSuggest: OpaquePointer?
    private var _stmtFtsSuggest: OpaquePointer?
    private var _stmtFallbackSuggest: OpaquePointer?

    /// 数据库是否已加载 — 通过 lock 读取
    private var _isLoaded = false

    /// 数据库版本 — 通过 lock 读取
    private var _version: String?

    /// 本地启动阶段协调状态 — 通过 lock 访问
    private var _startupFinished = false
    private var _startupContinuations: [CheckedContinuation<Void, Never>] = []

    /// 合并并发更新请求 — 通过 lock 访问
    private var _inFlightUpdate: Task<Void, Error>?

    /// 线程安全读取 isLoaded
    public var isLoaded: Bool { lock.withLock { _isLoaded } }

    /// 线程安全读取 version
    public var version: String? { lock.withLock { _version } }

    /// 缓存目录
    private let customDirectory: URL?
    private var cachesDirectory: URL {
        customDirectory ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
    }

    /// 编译后的 SQLite 数据库路径
    private var sqliteDatabasePath: URL {
        cachesDirectory.appendingPathComponent("eh_tag_translation_v1.sqlite")
    }

    /// 遗留 JSON 数据库路径 (迁移后自动删除)
    private var legacyDatabasePath: URL {
        cachesDirectory.appendingPathComponent("eh_tag_translation.json")
    }

    private init() {
        self.customDirectory = nil
        ioQueue.async { [self] in
            _runLocalStartup()
        }
    }

    /// 仅供单元测试使用的隔离目录构造器（不发起网络请求）
    init(directory: URL, jsonData: Data) throws {
        self.customDirectory = directory
        self._startupFinished = true
        try _compileAndInstallDatabase(from: jsonData)
    }

    deinit {
        lock.withLock {
            _closeDatabaseLocked()
        }
    }

    // MARK: - 公开接口 (线程安全读)

    /// 获取标签翻译 — 线程安全
    /// - Parameter tag: 英文标签 (格式: "namespace:tag" 或 "tag")
    /// - Returns: 中文翻译，如果没有则返回 nil
    public func getTranslation(_ tag: String) -> String? {
        let lowered = tag.lowercased()
        let cacheKey = lowered as NSString
        if let cached = translationCache.object(forKey: cacheKey) {
            let value = cached as String
            return value == Self.missSentinel ? nil : value
        }

        return lock.withLock {
            guard _isLoaded, let stmt = _stmtGetTranslation else { return nil }
            if let cached = translationCache.object(forKey: cacheKey) {
                let value = cached as String
                return value == Self.missSentinel ? nil : value
            }
            let result = _queryTranslationLocked(stmt: stmt, loweredTag: lowered)
            translationCache.setObject((result ?? Self.missSentinel) as NSString, forKey: cacheKey)
            return result
        }
    }

    /// 翻译标签数组 — 线程安全，单次锁定解决所有缓存未命中
    /// - Parameter tags: 英文标签数组
    /// - Returns: 翻译结果数组 (保留原始标签如果没有翻译)
    public func translateTags(_ tags: [String]) -> [String] {
        guard !tags.isEmpty else { return tags }

        var results = tags
        var misses: [(index: Int, lowered: String, cacheKey: NSString)] = []

        for (index, tag) in tags.enumerated() {
            let lowered = tag.lowercased()
            let cacheKey = lowered as NSString
            if let cached = translationCache.object(forKey: cacheKey) {
                let value = cached as String
                if value != Self.missSentinel {
                    results[index] = value
                }
            } else {
                misses.append((index, lowered, cacheKey))
            }
        }

        if misses.isEmpty {
            return results
        }

        lock.withLock {
            guard _isLoaded, let stmt = _stmtGetTranslation else { return }
            for miss in misses {
                if let cached = translationCache.object(forKey: miss.cacheKey) {
                    let value = cached as String
                    if value != Self.missSentinel {
                        results[miss.index] = value
                    }
                    continue
                }
                let result = _queryTranslationLocked(stmt: stmt, loweredTag: miss.lowered)
                translationCache.setObject((result ?? Self.missSentinel) as NSString, forKey: miss.cacheKey)
                if let result {
                    results[miss.index] = result
                }
            }
        }

        return results
    }

    /// 获取带翻译的标签 (英文 + 中文) — 线程安全
    /// - Parameter tag: 英文标签
    /// - Returns: (英文, 中文?) 元组
    public func getTagWithTranslation(_ tag: String) -> (english: String, chinese: String?) {
        (tag, getTranslation(tag))
    }

    /// namespace 转前缀
    public static func namespaceToPrefix(_ namespace: String) -> String? {
        if let prefix = namespaceToPrefix[namespace] {
            return prefix
        }
        // 检查是否已经是前缀格式
        let prefixKey = namespace + ":"
        if prefixToNamespace[prefixKey] != nil {
            return namespace
        }
        return nil
    }

    /// 前缀转 namespace
    public static func prefixToNamespace(_ prefix: String) -> String? {
        prefixToNamespace[prefix]
    }

    /// 搜索标签建议 — SQLite B-Tree 前缀区间 + FTS5 Trigram + 子串兜底
    /// - Parameters:
    ///   - keyword: 搜索关键词 (可以是 "namespace:tag" 格式或纯标签)
    ///   - limit: 返回结果数量上限，默认 40
    /// - Returns: 匹配的标签列表 [(chinese, english)]
    public func suggest(_ keyword: String, limit: Int = 40) -> [(chinese: String, english: String)] {
        guard limit > 0, !keyword.isEmpty else { return [] }
        let lowered = keyword.lowercased()

        return lock.withLock {
            guard _isLoaded,
                  let prefixStmt = _stmtPrefixSuggest,
                  let fallbackStmt = _stmtFallbackSuggest else {
                return []
            }

            var results: [(chinese: String, english: String)] = []
            var seen = Set<String>()

            // Phase 1: 主键/唯一索引区间前缀匹配 (O(log N + K))
            sqlite3_reset(prefixStmt)
            sqlite3_clear_bindings(prefixStmt)
            Self._bindText(prefixStmt, index: 1, value: lowered)
            Self._bindText(prefixStmt, index: 2, value: lowered + "\u{10FFFF}")
            sqlite3_bind_int64(prefixStmt, 3, Int64(limit))
            Self._collectSuggestRows(from: prefixStmt, limit: limit, seen: &seen, results: &results)

            // Phase 2A: FTS5 trigram 全文子串匹配 (关键词 >= 3 字符)
            if results.count < limit, let ftsStmt = _stmtFtsSuggest, lowered.count >= 3 {
                let escaped = "\"" + lowered.replacingOccurrences(of: "\"", with: "\"\"") + "\""
                sqlite3_reset(ftsStmt)
                sqlite3_clear_bindings(ftsStmt)
                Self._bindText(ftsStmt, index: 1, value: escaped)
                sqlite3_bind_int64(ftsStmt, 2, Int64(limit))
                Self._collectSuggestRows(from: ftsStmt, limit: limit, seen: &seen, results: &results)
            }

            // Phase 2B: 子串兜底 (短关键词 < 3 字符如 1-2 字中文，或 FTS 结果不足 limit 时)
            if results.count < limit {
                sqlite3_reset(fallbackStmt)
                sqlite3_clear_bindings(fallbackStmt)
                Self._bindText(fallbackStmt, index: 1, value: lowered)
                sqlite3_bind_int64(fallbackStmt, 2, Int64(limit))
                Self._collectSuggestRows(from: fallbackStmt, limit: limit, seen: &seen, results: &results)
            }

            return results
        }
    }

    /// 将 "namespace:tag" 格式的标签转为搜索关键词格式
    /// (对齐 Android SearchBar.TagSuggestion.rebuildKeyword + wrapTagKeyword)
    /// 例: "artist:some name" → "a:\"some name$\""
    ///     "female:big breasts" → "f:\"big breasts$\""
    ///     "misc:tag" → "tag$"
    public static func rebuildKeyword(_ tag: String) -> String {
        let parts = tag.split(separator: ":", maxSplits: 1)
        guard parts.count == 2 else {
            // 没有 namespace，直接返回 tag$
            let cleaned = tag.trimmingCharacters(in: .whitespaces)
            if cleaned.contains(" ") {
                return "\"\(cleaned)$\""
            }
            return "\(cleaned)$"
        }

        let namespace = String(parts[0]).trimmingCharacters(in: .whitespaces)
        let tagName = String(parts[1]).trimmingCharacters(in: .whitespaces)

        // 获取短前缀
        let prefix = namespaceToPrefix[namespace] ?? "\(namespace):"

        if tagName.contains(" ") {
            return "\(prefix)\"\(tagName)$\""
        } else {
            return "\(prefix)\(tagName)$"
        }
    }

    /// 从搜索文本中提取最后一个未完成的关键词用于搜索建议
    /// (对齐 Android SearchBar.updateSuggestions 的逻辑)
    public static func extractLastKeyword(from text: String) -> (keyword: String, prefix: String)? {
        guard !text.isEmpty else { return nil }

        // 从后往前扫描，找到最后一个未完成的搜索词
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }

        // 如果以 $ 或 " 结尾，说明最后一个 tag 已完成
        if trimmed.hasSuffix("$") || trimmed.hasSuffix("\"") {
            return nil
        }

        // 找最后一个空格后的内容
        if let lastSpaceIndex = trimmed.lastIndex(of: " ") {
            let keyword = String(trimmed[trimmed.index(after: lastSpaceIndex)...])
            let prefixText = String(trimmed[...lastSpaceIndex])
            return keyword.isEmpty ? nil : (keyword, prefixText)
        }

        // 没有空格，整个文本就是关键词
        return (trimmed, "")
    }

    /// 将搜索建议应用到搜索文本中
    /// (对齐 Android SearchBar.TagSuggestion.onClick + replaceCommonSubstring)
    public static func applySuggestion(to text: String, suggestion: String) -> String {
        let rebuilt = rebuildKeyword(suggestion)

        if let extracted = extractLastKeyword(from: text) {
            // 替换掉最后一个未完成的关键词
            let prefix = extracted.prefix.trimmingCharacters(in: .whitespaces)
            if prefix.isEmpty {
                return "\(rebuilt) "
            }
            return "\(prefix) \(rebuilt) "
        }

        // fallback: 直接追加
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            return "\(rebuilt) "
        }
        return "\(trimmed) \(rebuilt) "
    }

    // MARK: - 数据库管理

    /// 检查是否需要更新数据库
    public func needsUpdate() async -> Bool {
        await _awaitStartupIfNeeded()

        guard FileManager.default.fileExists(atPath: sqliteDatabasePath.path) else {
            return true
        }

        // 检查文件修改时间 (超过7天则需要更新)
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: sqliteDatabasePath.path)
            if let modDate = attributes[.modificationDate] as? Date {
                let daysSinceUpdate = Date().timeIntervalSince(modDate) / 86400
                return daysSinceUpdate > 7
            }
        } catch {
            return true
        }

        return false
    }

    /// 下载并更新数据库
    /// - Parameter forceUpdate: 强制更新
    public func updateDatabase(forceUpdate: Bool = false) async throws {
        let needUpdate = await needsUpdate()
        guard forceUpdate || needUpdate else { return }

        if let existingTask = lock.withLock({ _inFlightUpdate }) {
            try await existingTask.value
            return
        }

        let updateTask = Task<Void, Error> {
            try await self._performUpdateDownload()
        }
        lock.withLock {
            _inFlightUpdate = updateTask
        }

        defer {
            lock.withLock {
                _inFlightUpdate = nil
            }
        }

        try await updateTask.value
    }

    // MARK: - 私有方法

    /// 冷启动初始化：优先直接打开已有 SQLite；否则从遗留 JSON 迁移；否则触发网络下载
    private func _runLocalStartup() {
        let fm = FileManager.default
        var loaded = false

        if fm.fileExists(atPath: sqliteDatabasePath.path) {
            if _openAndActivateDatabase() {
                loaded = true
                if fm.fileExists(atPath: legacyDatabasePath.path) {
                    try? fm.removeItem(at: legacyDatabasePath)
                }
            } else {
                try? fm.removeItem(at: sqliteDatabasePath)
            }
        }

        if !loaded && fm.fileExists(atPath: legacyDatabasePath.path) {
            do {
                let legacyData = try Data(contentsOf: legacyDatabasePath)
                try _compileAndInstallDatabase(from: legacyData)
                loaded = isLoaded
                if loaded {
                    try? fm.removeItem(at: legacyDatabasePath)
                }
            } catch {
                print("[EhTagDatabase] Failed to migrate legacy database: \(error)")
            }
        }

        let continuations: [CheckedContinuation<Void, Never>] = lock.withLock {
            _startupFinished = true
            let pending = _startupContinuations
            _startupContinuations.removeAll()
            return pending
        }
        for cont in continuations {
            cont.resume()
        }

        if !loaded {
            print("[EhTagDatabase] Database not found, attempting download...")
            Task { try? await self.updateDatabase(forceUpdate: false) }
        }
    }

    /// 等待本地冷启动打开/迁移完成 (避免 needsUpdate 在迁移过程中误触发重复下载)
    private func _awaitStartupIfNeeded() async {
        let finished = lock.withLock { _startupFinished }
        if finished { return }

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let resumeNow = lock.withLock {
                if _startupFinished { return true }
                _startupContinuations.append(cont)
                return false
            }
            if resumeNow {
                cont.resume()
            }
        }
    }

    /// 从远端镜像下载 JSON 并编译为 SQLite
    private func _performUpdateDownload() async throws {
        // eh-tag-translation 项目的 JSON 数据库 URL
        let databaseUrls = [
            "https://raw.githubusercontent.com/EhTagTranslation/DatabaseReleases/master/db.text.json",
            "https://cdn.jsdelivr.net/gh/EhTagTranslation/DatabaseReleases/db.text.json"
        ]

        var lastError: Error?
        for urlString in databaseUrls {
            guard let url = URL(string: urlString) else { continue }

            do {
                let (data, response) = try await URLSession.shared.data(from: url)

                guard let httpResponse = response as? HTTPURLResponse,
                      httpResponse.statusCode == 200 else {
                    continue
                }

                try await _installDatabaseAsync(from: data)
                return
            } catch {
                lastError = error
                continue
            }
        }

        if let error = lastError {
            throw error
        }
    }

    /// 在串行 I/O 队列上异步执行 SQLite 编译与原子替换
    private func _installDatabaseAsync(from data: Data) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            ioQueue.async { [self] in
                do {
                    try _compileAndInstallDatabase(from: data)
                    cont.resume()
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    /// 编译临时 SQLite 文件，原子替换并重开只读连接
    private func _compileAndInstallDatabase(from data: Data) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: cachesDirectory, withIntermediateDirectories: true)

        let tempURL = cachesDirectory.appendingPathComponent("eh_tag_translation_v1.\(UUID().uuidString).sqlite.tmp")
        defer {
            if fm.fileExists(atPath: tempURL.path) {
                try? fm.removeItem(at: tempURL)
            }
        }

        let tagCount = try _compileSQLite(from: data, to: tempURL)

        let renameResult = tempURL.path.withCString { src in
            sqliteDatabasePath.path.withCString { dst in
                rename(src, dst)
            }
        }
        if renameResult != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        guard _openAndActivateDatabase() else {
            throw SQLiteBuildError.openFailed("Failed to open compiled SQLite database")
        }

        if fm.fileExists(atPath: legacyDatabasePath.path) {
            try? fm.removeItem(at: legacyDatabasePath)
        }

        print("[EhTagDatabase] Loaded \(tagCount) translations into SQLite")
    }

    /// 解析 JSON 数据并写入目标 SQLite 文件
    /// 格式: { "head": {...}, "data": [ { "namespace": "...", "data": { "tag": { "name": "中文名" } } } ] }
    private func _compileSQLite(from data: Data, to outputURL: URL) throws -> Int {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw TagDatabaseError.invalidFormat
        }

        var parsedVersion: String?
        if let head = json["head"] as? [String: Any],
           let committer = head["committer"] as? [String: Any],
           let when = committer["when"] as? String {
            parsedVersion = when
        }

        guard let dataArray = json["data"] as? [[String: Any]] else {
            throw TagDatabaseError.invalidFormat
        }

        var translations: [String: String] = [:]
        for namespaceData in dataArray {
            guard let namespace = namespaceData["namespace"] as? String,
                  let tags = namespaceData["data"] as? [String: Any] else {
                continue
            }

            let prefix = Self.namespaceToPrefix[namespace] ?? ""

            for (tagName, tagInfo) in tags {
                guard let info = tagInfo as? [String: Any],
                      let chineseName = info["name"] as? String else {
                    continue
                }

                let fullTag = prefix.isEmpty
                    ? tagName.lowercased()
                    : "\(namespace):\(tagName)".lowercased()
                translations[fullTag] = chineseName

                if !prefix.isEmpty {
                    let shortTag = "\(prefix)\(tagName)".lowercased()
                    translations[shortTag] = chineseName
                }
            }
        }

        guard !translations.isEmpty else {
            throw TagDatabaseError.invalidFormat
        }

        if FileManager.default.fileExists(atPath: outputURL.path) {
            try FileManager.default.removeItem(at: outputURL)
        }

        var buildDB: OpaquePointer?
        let openFlags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        guard sqlite3_open_v2(outputURL.path, &buildDB, openFlags, nil) == SQLITE_OK,
              let db = buildDB else {
            let message = buildDB.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
            if let buildDB { sqlite3_close(buildDB) }
            throw SQLiteBuildError.openFailed(message)
        }
        var shouldCloseOnError = true
        defer {
            if shouldCloseOnError {
                sqlite3_close(db)
            }
        }

        try Self._execSQL(db, "PRAGMA synchronous = OFF;")
        try Self._execSQL(db, "PRAGMA journal_mode = MEMORY;")
        try Self._execSQL(db, "PRAGMA temp_store = MEMORY;")

        try Self._execSQL(db, "CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT);")
        try Self._execSQL(
            db,
            """
            CREATE TABLE IF NOT EXISTS tags (
                id INTEGER PRIMARY KEY,
                tag TEXT NOT NULL UNIQUE,
                chinese TEXT NOT NULL,
                lc_chinese TEXT NOT NULL
            );
            """
        )

        let ftsSQL = "CREATE VIRTUAL TABLE IF NOT EXISTS tags_fts USING fts5(tag, lc_chinese, content='tags', content_rowid='id', tokenize='trigram');"
        let ftsAvailable = sqlite3_exec(db, ftsSQL, nil, nil, nil) == SQLITE_OK
        if !ftsAvailable {
            print("[EhTagDatabase] FTS5 trigram unavailable, using substring scan fallback")
        }

        try Self._execSQL(db, "BEGIN IMMEDIATE;")

        var insertTagStmt: OpaquePointer?
        var insertFtsStmt: OpaquePointer?
        var insertMetaStmt: OpaquePointer?
        defer {
            if let insertTagStmt { sqlite3_finalize(insertTagStmt) }
            if let insertFtsStmt { sqlite3_finalize(insertFtsStmt) }
            if let insertMetaStmt { sqlite3_finalize(insertMetaStmt) }
        }

        guard sqlite3_prepare_v2(
            db,
            "INSERT INTO tags (id, tag, chinese, lc_chinese) VALUES (?1, ?2, ?3, ?4);",
            -1,
            &insertTagStmt,
            nil
        ) == SQLITE_OK, let tagStmt = insertTagStmt else {
            throw SQLiteBuildError.stepFailed(String(cString: sqlite3_errmsg(db)))
        }

        if ftsAvailable {
            guard sqlite3_prepare_v2(
                db,
                "INSERT INTO tags_fts (rowid, tag, lc_chinese) VALUES (?1, ?2, ?3);",
                -1,
                &insertFtsStmt,
                nil
            ) == SQLITE_OK else {
                throw SQLiteBuildError.stepFailed(String(cString: sqlite3_errmsg(db)))
            }
        }

        guard sqlite3_prepare_v2(
            db,
            "INSERT OR REPLACE INTO meta (key, value) VALUES (?1, ?2);",
            -1,
            &insertMetaStmt,
            nil
        ) == SQLITE_OK, let metaStmt = insertMetaStmt else {
            throw SQLiteBuildError.stepFailed(String(cString: sqlite3_errmsg(db)))
        }

        // 按字典序插入有助于减少 B-Tree 页分裂并缩减文件体积
        let sortedEntries = translations.sorted { $0.key < $1.key }
        var rowId: Int64 = 1

        for (tag, chinese) in sortedEntries {
            let lcChinese = chinese.lowercased()

            sqlite3_reset(tagStmt)
            sqlite3_clear_bindings(tagStmt)
            sqlite3_bind_int64(tagStmt, 1, rowId)
            Self._bindText(tagStmt, index: 2, value: tag)
            Self._bindText(tagStmt, index: 3, value: chinese)
            Self._bindText(tagStmt, index: 4, value: lcChinese)
            guard sqlite3_step(tagStmt) == SQLITE_DONE else {
                throw SQLiteBuildError.stepFailed(String(cString: sqlite3_errmsg(db)))
            }

            if let ftsStmt = insertFtsStmt {
                sqlite3_reset(ftsStmt)
                sqlite3_clear_bindings(ftsStmt)
                sqlite3_bind_int64(ftsStmt, 1, rowId)
                Self._bindText(ftsStmt, index: 2, value: tag)
                Self._bindText(ftsStmt, index: 3, value: lcChinese)
                guard sqlite3_step(ftsStmt) == SQLITE_DONE else {
                    throw SQLiteBuildError.stepFailed(String(cString: sqlite3_errmsg(db)))
                }
            }

            rowId += 1
        }

        try Self._upsertMeta(metaStmt, db: db, key: "count", value: String(sortedEntries.count))
        try Self._upsertMeta(metaStmt, db: db, key: "fts5", value: ftsAvailable ? "1" : "0")
        if let parsedVersion {
            try Self._upsertMeta(metaStmt, db: db, key: "version", value: parsedVersion)
        }

        sqlite3_finalize(tagStmt)
        insertTagStmt = nil
        if let ftsStmt = insertFtsStmt {
            sqlite3_finalize(ftsStmt)
            insertFtsStmt = nil
        }
        sqlite3_finalize(metaStmt)
        insertMetaStmt = nil

        try Self._execSQL(db, "COMMIT;")

        shouldCloseOnError = false
        guard sqlite3_close(db) == SQLITE_OK else {
            throw SQLiteBuildError.stepFailed(String(cString: sqlite3_errmsg(db)))
        }

        return sortedEntries.count
    }

    /// 打开 sqliteDatabasePath、验证 meta 并切换当前只读句柄
    private func _openAndActivateDatabase() -> Bool {
        guard FileManager.default.fileExists(atPath: sqliteDatabasePath.path) else {
            return false
        }

        var newDB: OpaquePointer?
        let openFlags = SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(sqliteDatabasePath.path, &newDB, openFlags, nil) == SQLITE_OK,
              let openedDB = newDB else {
            if let newDB { sqlite3_close(newDB) }
            return false
        }

        var metaStmt: OpaquePointer?
        guard sqlite3_prepare_v2(openedDB, "SELECT key, value FROM meta;", -1, &metaStmt, nil) == SQLITE_OK,
              let metaQuery = metaStmt else {
            sqlite3_close(openedDB)
            return false
        }

        var loadedCount = 0
        var loadedVersion: String?
        var hasFtsMeta = false

        while sqlite3_step(metaQuery) == SQLITE_ROW {
            guard let keyPtr = sqlite3_column_text(metaQuery, 0),
                  let valPtr = sqlite3_column_text(metaQuery, 1) else {
                continue
            }
            let key = String(cString: keyPtr)
            let value = String(cString: valPtr)
            switch key {
            case "count":
                loadedCount = Int(value) ?? 0
            case "version":
                loadedVersion = value
            case "fts5":
                hasFtsMeta = (value == "1")
            default:
                break
            }
        }
        sqlite3_finalize(metaQuery)

        guard loadedCount > 0 else {
            sqlite3_close(openedDB)
            return false
        }

        var stmtGet: OpaquePointer?
        var stmtPrefix: OpaquePointer?
        var stmtFallback: OpaquePointer?
        var stmtFts: OpaquePointer?

        let getOK = sqlite3_prepare_v2(
            openedDB,
            "SELECT chinese FROM tags WHERE tag = ?1 LIMIT 1;",
            -1,
            &stmtGet,
            nil
        ) == SQLITE_OK

        let prefixOK = sqlite3_prepare_v2(
            openedDB,
            "SELECT tag, chinese FROM tags WHERE tag >= ?1 AND tag < ?2 ORDER BY tag LIMIT ?3;",
            -1,
            &stmtPrefix,
            nil
        ) == SQLITE_OK

        let fallbackOK = sqlite3_prepare_v2(
            openedDB,
            "SELECT tag, chinese FROM tags WHERE instr(lc_chinese, ?1) > 0 OR instr(tag, ?1) > 0 LIMIT ?2;",
            -1,
            &stmtFallback,
            nil
        ) == SQLITE_OK

        guard getOK, prefixOK, fallbackOK,
              let preparedGet = stmtGet,
              let preparedPrefix = stmtPrefix,
              let preparedFallback = stmtFallback else {
            if let stmtGet { sqlite3_finalize(stmtGet) }
            if let stmtPrefix { sqlite3_finalize(stmtPrefix) }
            if let stmtFallback { sqlite3_finalize(stmtFallback) }
            sqlite3_close(openedDB)
            return false
        }

        if hasFtsMeta {
            if sqlite3_prepare_v2(
                openedDB,
                "SELECT tag, chinese FROM tags WHERE id IN (SELECT rowid FROM tags_fts WHERE tags_fts MATCH ?1) LIMIT ?2;",
                -1,
                &stmtFts,
                nil
            ) != SQLITE_OK {
                if let stmtFts { sqlite3_finalize(stmtFts) }
                stmtFts = nil
            }
        }

        lock.withLock {
            _closeDatabaseLocked()
            _db = openedDB
            _stmtGetTranslation = preparedGet
            _stmtPrefixSuggest = preparedPrefix
            _stmtFallbackSuggest = preparedFallback
            _stmtFtsSuggest = stmtFts
            _version = loadedVersion
            _isLoaded = true
            translationCache.removeAllObjects()
        }

        return true
    }

    /// 必须在持有 lock 时调用
    private func _closeDatabaseLocked() {
        if let stmt = _stmtGetTranslation {
            sqlite3_finalize(stmt)
            _stmtGetTranslation = nil
        }
        if let stmt = _stmtPrefixSuggest {
            sqlite3_finalize(stmt)
            _stmtPrefixSuggest = nil
        }
        if let stmt = _stmtFtsSuggest {
            sqlite3_finalize(stmt)
            _stmtFtsSuggest = nil
        }
        if let stmt = _stmtFallbackSuggest {
            sqlite3_finalize(stmt)
            _stmtFallbackSuggest = nil
        }
        if let db = _db {
            sqlite3_close(db)
            _db = nil
        }
    }

    /// 必须在持有 lock 时调用
    private func _queryTranslationLocked(stmt: OpaquePointer, loweredTag: String) -> String? {
        sqlite3_reset(stmt)
        sqlite3_clear_bindings(stmt)
        Self._bindText(stmt, index: 1, value: loweredTag)
        defer { sqlite3_reset(stmt) }

        guard sqlite3_step(stmt) == SQLITE_ROW,
              let textPtr = sqlite3_column_text(stmt, 0) else {
            return nil
        }
        return String(cString: textPtr)
    }

    private static func _collectSuggestRows(
        from stmt: OpaquePointer,
        limit: Int,
        seen: inout Set<String>,
        results: inout [(chinese: String, english: String)]
    ) {
        defer { sqlite3_reset(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let tagPtr = sqlite3_column_text(stmt, 0),
               let chiPtr = sqlite3_column_text(stmt, 1) {
                let tag = String(cString: tagPtr)
                let chinese = String(cString: chiPtr)
                if seen.insert(tag).inserted {
                    results.append((chinese: chinese, english: tag))
                    if results.count >= limit { break }
                }
            }
        }
    }

    private static func _bindText(_ stmt: OpaquePointer?, index: Int32, value: String) {
        value.withCString { cStr in
            _ = sqlite3_bind_text(stmt, index, cStr, -1, SQLITE_TRANSIENT)
        }
    }

    private static func _execSQL(_ db: OpaquePointer?, _ sql: String) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let message = errMsg.map { String(cString: $0) } ?? "SQLite error \(rc)"
            if let errMsg { sqlite3_free(errMsg) }
            throw SQLiteBuildError.stepFailed(message)
        }
    }

    private static func _upsertMeta(_ stmt: OpaquePointer, db: OpaquePointer, key: String, value: String) throws {
        sqlite3_reset(stmt)
        sqlite3_clear_bindings(stmt)
        _bindText(stmt, index: 1, value: key)
        _bindText(stmt, index: 2, value: value)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw SQLiteBuildError.stepFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    private enum SQLiteBuildError: Error {
        case openFailed(String)
        case stepFailed(String)
    }
}

// MARK: - 错误

public enum TagDatabaseError: LocalizedError {
    case invalidFormat
    case downloadFailed

    public var errorDescription: String? {
        switch self {
        case .invalidFormat: return "Invalid database format"
        case .downloadFailed: return "Failed to download database"
        }
    }
}

// MARK: - Tag 结构 (用于搜索建议)

public struct TagTranslation: Identifiable, Sendable {
    public let id = UUID()
    public let english: String
    public let chinese: String
    public let namespace: String?

    public init(english: String, chinese: String, namespace: String? = nil) {
        self.english = english
        self.chinese = chinese
        self.namespace = namespace
    }

    /// 显示文本 (中文 + 英文)
    public var displayText: String {
        "\(chinese) (\(english))"
    }
}
