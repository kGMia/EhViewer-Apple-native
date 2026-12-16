//
//  SpiderDen.swift
//  EhSpider
//
//  对应 Android SpiderDen.java
//  负责画廊图片的磁盘缓存和下载目录管理
//

import Foundation
import Darwin
import EhModels
import EhSettings

// MARK: - SpiderDen (画廊图片存储管理)

public actor SpiderDen {

    // MARK: - 常量

    /// 支持的图片扩展名
    public static let supportedExtensions = [".jpg", ".png", ".gif", ".webp", ".jpeg"]

    /// 默认缓存大小 (320MB)
    private static let defaultCacheSize = 320 * 1024 * 1024

    // MARK: - 属性

    private let gid: Int64
    private let downloadDir: URL
    private var mode: SpiderMode = .read

    /// 简单的文件缓存（用于阅读模式）
    /// Publication of the shared cache is protected by this lock.
    private static let _readCacheLock = NSLock()
    private static nonisolated(unsafe) var _readCache: SimpleDiskCache?

    /// 线程安全的 readCache 访问器
    static var readCache: SimpleDiskCache? {
        _readCacheLock.lock()
        defer { _readCacheLock.unlock() }
        return _readCache
    }

    // MARK: - 初始化

    /// 初始化缓存系统 (应在 App 启动时调用)
    public static func initialize() {
        _readCacheLock.lock()
        defer { _readCacheLock.unlock() }
        guard _readCache == nil else { return }

        let cacheDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
            .appendingPathComponent("spider_image")

        // 创建缓存目录
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)

        // 读取缓存大小配置 (40-640MB)
        let cacheSizeMB = min(max(AppSettings.shared.readCacheSize, 40), 640)
        let cacheSize = cacheSizeMB * 1024 * 1024

        _readCache = SimpleDiskCache(directory: cacheDir, maxSize: cacheSize)
    }

    /// Apply a settings change without recreating the cache or restarting.
    public static func updateReadCacheLimit(megabytes: Int) {
        readCache?.updateLimit(maxSize: min(max(megabytes, 40), 640) * 1024 * 1024)
    }

    /// 清除指定画廊的所有缓存图片 (删除画廊时调用, 避免缓存泄漏)
    public static func clearCache(forGid gid: Int64, pages: Int) {
        guard let cache = readCache else { return }
        for i in 0..<pages {
            cache.remove(key: "image_\(gid)_\(i)")
            cache.remove(key: "original_\(gid)_\(i)")
        }
    }

    // MARK: - Reader cache access

    /// Returns compressed source bytes from the bounded reader cache.
    public static func cachedImageData(gid: Int64, page: Int, original: Bool = false) -> Data? {
        readCache?.getData(forKey: "\(original ? "original" : "image")_\(gid)_\(page)")
    }

    /// Stores compressed source bytes in Caches rather than the permanent
    /// download directory. SimpleDiskCache applies the user's capacity limit.
    @discardableResult
    public static func cacheImageData(_ data: Data, gid: Int64, page: Int, original: Bool = false) -> Bool {
        guard !data.isEmpty else { return false }
        return readCache?.set(data, forKey: "\(original ? "original" : "image")_\(gid)_\(page)") ?? false
    }

    public static func readCacheUsage() -> Int64 {
        if let cache = readCache { return cache.usage() }
        let directory = FileManager.default.urls(
            for: .cachesDirectory,
            in: .userDomainMask
        ).first?.appendingPathComponent("spider_image")
        guard let directory,
              let enumerator = FileManager.default.enumerator(
                at: directory,
                includingPropertiesForKeys: [.fileSizeKey]
              ) else { return 0 }

        var total: Int64 = 0
        for case let url as URL in enumerator {
            total += Int64(
                (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            )
        }
        return total
    }

    /// 串行清理阅读磁盘缓存并向上抛出首个删除错误，避免静默失败；
    /// 即使阅读器尚未初始化缓存对象，也会直接清理 `Caches/spider_image` 目录。
    public static func clearReadCache() throws {
        if let cache = readCache {
            try cache.removeAll()
            return
        }
        try _readCacheLock.withLock {
            if let cache = _readCache {
                try cache.removeAll()
                return
            }
            guard let directory = FileManager.default.urls(
                for: .cachesDirectory,
                in: .userDomainMask
            ).first?.appendingPathComponent("spider_image"),
                  FileManager.default.fileExists(atPath: directory.path) else {
                return
            }
            let files = try FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil
            )
            var firstError: Error?
            for file in files {
                do {
                    try FileManager.default.removeItem(at: file)
                } catch {
                    if firstError == nil { firstError = error }
                }
            }
            if let firstError { throw firstError }
        }
    }

    public init(galleryInfo: GalleryInfo, downloadDir: URL? = nil, mode: SpiderMode = .read) {
        self.mode = mode
        self.gid = galleryInfo.gid
        self.downloadDir = downloadDir ?? Self.getGalleryDownloadDir(galleryInfo: galleryInfo)
    }

    // MARK: - 下载目录管理（全应用唯一真相源）

    /// 文件名清理 (移除非法字符并截断标题至 128 字符)
    public static func sanitizeFilename(_ name: String) -> String {
        let illegal = CharacterSet(charactersIn: "/\\:*?\"<>|")
        let sanitized = name.components(separatedBy: illegal).joined(separator: "_")
        let trimmed = sanitized.prefix(128)
        return String(trimmed).trimmingCharacters(in: .whitespaces)
    }

    /// 画廊目录名 — 全局唯一命名算法：`{gid}-{sanitizeFilename(title)}`
    public static func galleryDirectoryName(gid: Int64, title: String) -> String {
        let sanitized = sanitizeFilename(title)
        return "\(gid)-\(sanitized)"
    }

    /// 获取画廊下载目录 (对应 Android getGalleryDownloadDir)
    /// 统一使用 `galleryDirectoryName(gid:title:)`；若磁盘上仅存在旧版整体截断目录则兼容复用。
    public static func getGalleryDownloadDir(galleryInfo: GalleryInfo) -> URL {
        getGalleryDownloadDir(gid: galleryInfo.gid, title: galleryInfo.bestTitle)
    }

    public static func getGalleryDownloadDir(gid: Int64, title: String, baseDirectory: URL? = nil) -> URL {
        let baseDir = baseDirectory ?? getDownloadLocation()
        let canonical = baseDir.appendingPathComponent(galleryDirectoryName(gid: gid, title: title))
        let legacyName = sanitizeFilename("\(gid)-\(title)")
        let legacyURL = legacyName != canonical.lastPathComponent
            ? baseDir.appendingPathComponent(legacyName)
            : nil

        if FileManager.default.fileExists(atPath: canonical.path) {
            if let legacyURL,
               FileManager.default.fileExists(atPath: legacyURL.path),
               !directoryContainsImageFiles(canonical),
               directoryContainsImageFiles(legacyURL) {
                return legacyURL
            }
            return canonical
        }
        if let legacyURL, FileManager.default.fileExists(atPath: legacyURL.path) {
            return legacyURL
        }
        return canonical
    }

    private static func directoryContainsImageFiles(_ dir: URL) -> Bool {
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return false
        }
        return contents.contains { SpiderInfoFile.pageIndex(of: $0) != nil }
    }

    /// 获取下载根目录（统一解析安全作用域书签与自定义路径）
    public static func getDownloadLocation() -> URL {
        if let custom = SpiderDownloadDirectoryResolver.shared.resolve() {
            return custom
        }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        return docs.appendingPathComponent("download")
    }

    /// 保存由系统目录选择器授予的持久访问权限。
    public static func setDownloadLocation(_ url: URL) throws {
        let didAccess = url.startAccessingSecurityScopedResource()
        defer { if didAccess { url.stopAccessingSecurityScopedResource() } }

        #if os(macOS)
        let bookmark = try url.bookmarkData(
            options: .withSecurityScope,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        #else
        let bookmark = try url.bookmarkData(
            options: .minimalBookmark,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        #endif
        UserDefaults.standard.set(bookmark, forKey: SpiderDownloadDirectoryResolver.bookmarkKey)
        UserDefaults.standard.set(url.path, forKey: "downloadPath")
        SpiderDownloadDirectoryResolver.shared.invalidate()
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    public static func resetDownloadLocation() {
        UserDefaults.standard.removeObject(forKey: SpiderDownloadDirectoryResolver.bookmarkKey)
        UserDefaults.standard.removeObject(forKey: "downloadPath")
        SpiderDownloadDirectoryResolver.shared.invalidate()
    }

    // MARK: - 模式设置

    public func setMode(_ mode: SpiderMode) {
        self.mode = mode

        if mode == .download {
            ensureDownloadDir()
        }
    }

    public func getMode() -> SpiderMode {
        mode
    }

    /// 确保下载目录存在
    @discardableResult
    private func ensureDownloadDir() -> Bool {
        do {
            try FileManager.default.createDirectory(at: downloadDir, withIntermediateDirectories: true)
            return true
        } catch {
            print("[SpiderDen] Failed to create download dir: \(error)")
            return false
        }
    }

    /// 检查是否就绪
    public func isReady() -> Bool {
        switch mode {
        case .read:
            return Self.readCache != nil
        case .download:
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: downloadDir.path, isDirectory: &isDir) && isDir.boolValue
        }
    }

    /// 获取下载目录
    public func getDownloadDir() -> URL? {
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: downloadDir.path, isDirectory: &isDir) && isDir.boolValue {
            return downloadDir
        }
        return nil
    }

    // MARK: - 图片文件名

    /// 生成图片文件名 (对应 Android generateImageFilename)
    /// 格式: 00000001.jpg (8位数字 + 扩展名)
    public static func generateImageFilename(index: Int, extension ext: String) -> String {
        String(format: "%08d%@", index + 1, ext)
    }

    /// 在目录中查找图片文件 (对应 Android findImageFile)
    public static func findImageFile(in dir: URL, index: Int) -> URL? {
        for ext in supportedExtensions {
            let filename = generateImageFilename(index: index, extension: ext)
            let file = dir.appendingPathComponent(filename)
            if FileManager.default.fileExists(atPath: file.path) {
                return file
            }
        }
        return nil
    }

    // MARK: - 缓存键

    /// 生成缓存键 (区分缩放图与原图，避免开启原图下载时误用缩放缓存)
    private func cacheKey(for index: Int, original: Bool = false) -> String {
        "\(original ? "original" : "image")_\(gid)_\(index)"
    }

    // MARK: - 检查图片是否存在

    /// 检查缓存中是否包含图片
    private func containInCache(index: Int, original: Bool = false) -> Bool {
        guard let cache = Self.readCache else { return false }
        return cache.contains(key: cacheKey(for: index, original: original))
    }

    /// 检查下载目录中是否包含图片
    private func containInDownloadDir(index: Int) -> Bool {
        guard let dir = getDownloadDir() else { return false }
        return Self.findImageFile(in: dir, index: index) != nil
    }

    /// 检查是否包含图片 (对应 Android contain)
    public func contain(index: Int, preferOriginal: Bool = AppSettings.shared.downloadOriginImage) -> Bool {
        switch mode {
        case .read:
            return containInCache(index: index, original: preferOriginal)
                || (!preferOriginal && containInCache(index: index, original: true))
                || containInDownloadDir(index: index)
        case .download:
            guard !Task.isCancelled else { return false }
            if let file = Self.findImageFile(in: downloadDir, index: index),
               !preferOriginal || Self.isOriginal(file) {
                return true
            }
            return copyFromCacheToDownloadDir(index: index, preferOriginal: preferOriginal)
        }
    }

    // MARK: - 缓存到下载目录复制

    /// 从缓存复制到下载目录 (对应 Android copyFromCacheToDownloadDir)
    /// 当开启原图下载时，仅允许复用 `original_` 缓存；若只有缩放缓存则返回 false 以重新拉取原图。
    @discardableResult
    private func copyFromCacheToDownloadDir(index: Int, preferOriginal: Bool) -> Bool {
        guard let cache = Self.readCache else { return false }

        let data: Data?
        if preferOriginal {
            data = cache.getData(forKey: cacheKey(for: index, original: true))
        } else {
            data = cache.getData(forKey: cacheKey(for: index, original: false))
        }
        guard let data else { return false }

        // 检测图片格式
        let ext = detectImageExtension(data: data) ?? ".jpg"

        return writeToDownloadDir(data: data, index: index, extension: ext, original: preferOriginal)
    }

    // 标记跟随文件本身。旧页或不支持扩展属性的卷按画质未知处理。
    private static let originalAttribute = "org.ehviewer.original"

    private static func isOriginal(_ file: URL) -> Bool {
        var value: UInt8 = 0
        return getxattr(file.path, originalAttribute, &value, 1, 0, XATTR_NOFOLLOW) == 1 && value == 1
    }

    /// 检测图片格式
    private func detectImageExtension(data: Data) -> String? {
        guard data.count >= 4 else { return nil }

        let bytes = [UInt8](data.prefix(4))

        // JPEG: FF D8 FF
        if bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF {
            return ".jpg"
        }
        // PNG: 89 50 4E 47
        if bytes[0] == 0x89 && bytes[1] == 0x50 && bytes[2] == 0x4E && bytes[3] == 0x47 {
            return ".png"
        }
        // GIF: 47 49 46 38
        if bytes[0] == 0x47 && bytes[1] == 0x49 && bytes[2] == 0x46 && bytes[3] == 0x38 {
            return ".gif"
        }
        // WebP: 52 49 46 46 (RIFF)
        if bytes[0] == 0x52 && bytes[1] == 0x49 && bytes[2] == 0x46 && bytes[3] == 0x46 {
            return ".webp"
        }

        return nil
    }

    // MARK: - 删除图片

    /// 从缓存中删除
    @discardableResult
    private func removeFromCache(index: Int) -> Bool {
        Self.readCache?.remove(key: cacheKey(for: index)) ?? false
    }

    /// 从下载目录删除
    @discardableResult
    private func removeFromDownloadDir(index: Int) -> Bool {
        guard let dir = getDownloadDir() else { return false }

        var result = false
        for ext in Self.supportedExtensions {
            let filename = Self.generateImageFilename(index: index, extension: ext)
            let file = dir.appendingPathComponent(filename)
            do {
                try FileManager.default.removeItem(at: file)
                result = true
            } catch {
                // 文件可能不存在，忽略错误
            }
        }
        return result
    }

    /// 删除图片 (对应 Android remove)
    @discardableResult
    public func remove(index: Int) -> Bool {
        var result = removeFromCache(index: index)
        result = removeFromDownloadDir(index: index) || result
        return result
    }

    // MARK: - 写入图片

    /// 写入图片数据 (对应 Android openOutputStreamPipe)
    @discardableResult
    public func write(data: Data, index: Int, extension ext: String? = nil, original: Bool = false) -> Bool {
        let actualExt = fixExtension(ext ?? ".jpg")

        switch mode {
        case .read:
            // 优先写入下载目录（如果已下载），否则写入缓存
            if containInDownloadDir(index: index) {
                return writeToDownloadDir(data: data, index: index, extension: actualExt, original: original)
            } else {
                return writeToCache(data: data, index: index)
            }
        case .download:
            return writeToDownloadDir(data: data, index: index, extension: actualExt, original: original)
        }
    }

    private func writeToCache(data: Data, index: Int) -> Bool {
        Self.readCache?.set(data, forKey: cacheKey(for: index)) ?? false
    }

    private func writeToDownloadDir(data: Data, index: Int, extension ext: String, original: Bool) -> Bool {
        guard !Task.isCancelled, !data.isEmpty, ensureDownloadDir() else { return false }

        // 磁盘空间预检查: 至少需要 数据大小 + 10MB 余量
        let requiredBytes = Int64(data.count) + 10 * 1024 * 1024
        if !Self.hasSufficientDiskSpace(bytes: requiredBytes) {
            print("[SpiderDen] ⚠️ 磁盘空间不足，需要 \(requiredBytes / 1024 / 1024)MB，跳过写入")
            return false
        }

        let filename = Self.generateImageFilename(index: index, extension: ext)
        let file = downloadDir.appendingPathComponent(filename)

        do {
            let previous = Self.findImageFile(in: downloadDir, index: index)
            try Task.checkCancellation()
            try data.write(to: file, options: .atomic)
            if original {
                var value: UInt8 = 1
                _ = setxattr(file.path, Self.originalAttribute, &value, 1, 0, XATTR_NOFOLLOW)
            } else {
                _ = removexattr(file.path, Self.originalAttribute, XATTR_NOFOLLOW)
            }
            // 原图和缩放图可能扩展名不同。新页成功落盘后才移除旧页。
            if let previous, previous != file, SpiderInfoFile.pageIndex(of: previous) == index {
                _ = unlink(previous.path)
            }
            return true
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileWriteOutOfSpaceError {
            print("[SpiderDen] ❌ 磁盘已满，无法写入页面 \(index)")
            return false
        } catch {
            print("[SpiderDen] Failed to write to download dir: \(error)")
            return false
        }
    }

    /// 检查磁盘可用空间是否足够
    public static func hasSufficientDiskSpace(bytes: Int64 = 50 * 1024 * 1024) -> Bool {
        do {
            let attrs = try FileManager.default.attributesOfFileSystem(
                forPath: NSHomeDirectory()
            )
            if let freeSize = attrs[.systemFreeSize] as? Int64 {
                return freeSize >= bytes
            }
        } catch {}
        return true // 无法检查时乐观处理
    }

    /// 获取磁盘可用空间 (bytes)
    public static func availableDiskSpace() -> Int64? {
        do {
            let attrs = try FileManager.default.attributesOfFileSystem(
                forPath: NSHomeDirectory()
            )
            return attrs[.systemFreeSize] as? Int64
        } catch {
            return nil
        }
    }

    /// 修正扩展名
    private func fixExtension(_ ext: String) -> String {
        if Self.supportedExtensions.contains(ext) {
            return ext
        }
        return Self.supportedExtensions[0] // 默认 .jpg
    }

    // MARK: - 读取图片

    /// 读取图片数据 (对应 Android openInputStreamPipe)
    public func read(index: Int) -> Data? {
        switch mode {
        case .read:
            // 优先从下载目录读取，然后从缓存
            if let data = readFromDownloadDir(index: index) {
                return data
            }
            return readFromCache(index: index)
        case .download:
            return readFromDownloadDir(index: index)
        }
    }

    private func readFromCache(index: Int) -> Data? {
        Self.readCache?.getData(forKey: cacheKey(for: index))
    }

    private func readFromDownloadDir(index: Int) -> Data? {
        guard let dir = getDownloadDir(),
              let file = Self.findImageFile(in: dir, index: index) else {
            return nil
        }
        return try? Data(contentsOf: file)
    }

    /// 获取图片文件URL (用于显示)
    public func getImageFileURL(index: Int) -> URL? {
        if let dir = getDownloadDir(),
           let file = Self.findImageFile(in: dir, index: index) {
            return file
        }
        return nil
    }

}

/// URL bookmark 解析与 security-scope 生命周期集中在一个加锁对象中。
/// `getDownloadLocation()` 是同步热路径，不能依赖 actor hop。
private final class SpiderDownloadDirectoryResolver: @unchecked Sendable {
    static let shared = SpiderDownloadDirectoryResolver()
    static let bookmarkKey = "downloadDirectoryBookmark"

    private let lock = NSLock()
    private var cachedBookmark: Data?
    private var cachedURL: URL?
    private var holdsSecurityScope = false
    private var hasResolved = false

    func resolve() -> URL? {
        let bookmark = UserDefaults.standard.data(forKey: Self.bookmarkKey)
        lock.lock()
        defer { lock.unlock() }

        if hasResolved, bookmark == cachedBookmark {
            return cachedURL
        }
        releaseCachedScope()
        cachedBookmark = bookmark
        hasResolved = true

        guard let bookmark else {
            if let path = UserDefaults.standard.string(forKey: "downloadPath"), !path.isEmpty {
                let url = URL(fileURLWithPath: path, isDirectory: true)
                cachedURL = url
                return url
            }
            return nil
        }

        do {
            var isStale = false
            #if os(macOS)
            let url = try URL(
                resolvingBookmarkData: bookmark,
                options: .withSecurityScope,
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
            #else
            let url = try URL(
                resolvingBookmarkData: bookmark,
                options: [],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
            #endif
            holdsSecurityScope = url.startAccessingSecurityScopedResource()
            cachedURL = url
            return url
        } catch {
            cachedURL = nil
            return nil
        }
    }

    func invalidate() {
        lock.lock()
        releaseCachedScope()
        cachedBookmark = nil
        hasResolved = false
        lock.unlock()
    }

    private func releaseCachedScope() {
        if holdsSecurityScope, let cachedURL {
            cachedURL.stopAccessingSecurityScopedResource()
        }
        holdsSecurityScope = false
        cachedURL = nil
    }
}

// MARK: - SpiderMode

public enum SpiderMode: Sendable {
    case read      // 阅读模式 - 使用缓存
    case download  // 下载模式 - 写入文件
}

// MARK: - SimpleDiskCache (简单磁盘缓存)

/// 简单的LRU磁盘缓存
/// 对应 Android SimpleDiskCache
/// 审计修复 C-1: 所有文件系统操作统一在 queue 上执行，消除数据竞争
final class SimpleDiskCache: @unchecked Sendable {
    private let directory: URL
    // Accessed only on queue. Count once at startup and update on writes;
    // directory enumeration is needed again only when actually evicting files.
    private var maxSize: Int
    private var totalSize = 0
    private let queue = DispatchQueue(label: "com.ehviewer.spider.cache", qos: .utility)

    init(directory: URL, maxSize: Int) {
        self.directory = directory
        self.maxSize = maxSize

        // 异步清理过大的缓存
        queue.async { [weak self] in
            self?.trimToSize()
        }
    }

    func contains(key: String) -> Bool {
        queue.sync {
            let file = fileURL(for: key)
            return FileManager.default.fileExists(atPath: file.path)
        }
    }

    func getData(forKey key: String) -> Data? {
        queue.sync {
            let file = fileURL(for: key)
            guard FileManager.default.fileExists(atPath: file.path) else { return nil }

            // 更新访问时间 (LRU)
            try? FileManager.default.setAttributes(
                [.modificationDate: Date()],
                ofItemAtPath: file.path
            )

            return try? Data(contentsOf: file)
        }
    }

    @discardableResult
    func set(_ data: Data, forKey key: String) -> Bool {
        queue.sync {
            let file = fileURL(for: key)
            do {
                let previousSize = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                try data.write(to: file, options: .atomic)
                totalSize = max(0, totalSize - previousSize) + data.count
                if totalSize > maxSize {
                    trimToSize()
                }
                return true
            } catch {
                return false
            }
        }
    }

    func updateLimit(maxSize: Int) {
        queue.async { [self] in
            self.maxSize = maxSize
            if totalSize > maxSize { trimToSize() }
        }
    }

    func usage() -> Int64 {
        queue.sync { Int64(totalSize) }
    }

    @discardableResult
    func remove(key: String) -> Bool {
        queue.sync {
            let file = fileURL(for: key)
            do {
                let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                try FileManager.default.removeItem(at: file)
                totalSize = max(0, totalSize - size)
                return true
            } catch {
                return false
            }
        }
    }

    func removeAll() throws {
        try queue.sync {
            defer { trimToSize() }
            guard FileManager.default.fileExists(atPath: directory.path) else { return }
            let files = try FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil
            )
            var firstError: Error?
            for file in files {
                do {
                    try FileManager.default.removeItem(at: file)
                } catch {
                    if firstError == nil { firstError = error }
                }
            }
            if let firstError { throw firstError }
        }
    }

    private func fileURL(for key: String) -> URL {
        // Keep existing standard-image filenames; do not truncate longer keys
        // (original-image keys include a distinct prefix and the complete page).
        let hash = key.data(using: .utf8)?.base64EncodedString()
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "+", with: "-")
            ?? key
        return directory.appendingPathComponent(String(hash))
    }

    /// 清理缓存至目标大小
    private func trimToSize() {
        do {
            let files = try FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]
            )

            // 计算总大小
            var measuredSize = 0
            var fileInfos: [(url: URL, size: Int, date: Date)] = []

            for file in files {
                let attributes = try file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                let size = attributes.fileSize ?? 0
                let date = attributes.contentModificationDate ?? .distantPast
                measuredSize += size
                fileInfos.append((file, size, date))
            }

            // 如果超过最大大小，删除最旧的文件
            totalSize = measuredSize
            if totalSize > maxSize {
                // 按修改时间排序（最旧的在前）
                fileInfos.sort { $0.date < $1.date }

                let targetSize = maxSize * 3 / 4  // 清理到 75%
                var currentSize = totalSize

                for info in fileInfos {
                    if currentSize <= targetSize { break }
                    do {
                        try FileManager.default.removeItem(at: info.url)
                        currentSize -= info.size
                    } catch {
                        // Failed deletions still occupy the cache budget.
                        continue
                    }
                }
                totalSize = currentSize
            }
        } catch {
            print("[SimpleDiskCache] Failed to trim cache: \(error)")
        }
    }
}
