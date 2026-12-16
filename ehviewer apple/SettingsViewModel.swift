//
//  SettingsViewModel.swift
//  ehviewer apple
//
//  设置视图模型 — 登录、缓存、导出与偏好同步
//

import SwiftUI
import EhSettings
import EhAPI
import EhCookie
import EhDownload
import EhDatabase
import EhSpider
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - ViewModel

@MainActor
@Observable
class SettingsViewModel {
    var isLoggedIn = false
    var hasExAccess = false
    var displayName: String?
    var userId: String?
    var showLogoutConfirm = false
    var showLogin = false
    var isSyncingHiddenTags = false
    var hiddenTagSyncResult: String?
    var showAndroidBackupPicker = false
    var isInspectingAndroidBackup = false
    var isImportingAndroidBackup = false
    var androidBackupPreview: AndroidBackupImporter.Preview?
    var androidBackupResultMessage: String?

    var gallerySite: Int = 0 {
        didSet {
            let newSite = EhSite(rawValue: gallerySite) ?? .eHentai
            guard newSite != AppSettings.shared.gallerySite else { return }
            AppSettings.shared.gallerySite = newSite
            GalleryCache.shared.clearAll()
            hiddenTagSyncResult = nil
        }
    }
    var listMode: Int = 0 {
        didSet { AppSettings.shared.listMode = ListMode(rawValue: listMode) ?? .list }
    }
    var showJpnTitle: Bool = false {
        didSet { AppSettings.shared.showJpnTitle = showJpnTitle }
    }
    var showTagTranslations: Bool = true {
        didSet { AppSettings.shared.showTagTranslations = showTagTranslations }
    }
    
    // 标签数据库状态
    var isUpdatingTagDb = false
    var tagDbUpdateSuccess = false
    var tagDbStatus: String {
        let db = EhTagDatabase.shared
        if db.isLoaded {
            if let version = db.version {
                return AppLocalization.format("已加载 (%@)", String(version.prefix(10)))
            }
            return AppLocalization.localized("已加载")
        }
        return AppLocalization.localized("未加载")
    }
    
    func updateTagDatabase() async {
        isUpdatingTagDb = true
        tagDbUpdateSuccess = false
        
        do {
            try await EhTagDatabase.shared.updateDatabase(forceUpdate: true)
            await MainActor.run {
                self.tagDbUpdateSuccess = true
                self.isUpdatingTagDb = false
            }
        } catch {
            debugLog("[SettingsVM] Failed to update tag database: \(error)")
            await MainActor.run {
                self.isUpdatingTagDb = false
            }
        }
    }
    
    var domainFronting: Bool = false {
        didSet { AppSettings.shared.domainFronting = domainFronting }
    }
    var dnsOverHttps: Bool = false {
        didSet { AppSettings.shared.dnsOverHttps = dnsOverHttps }
    }
    var builtInHosts: Bool = false {
        didSet { AppSettings.shared.builtInHosts = builtInHosts }
    }
    var preloadImage: Int = 5 {
        didSet { AppSettings.shared.preloadImage = preloadImage }
    }
    var keepScreenOn: Bool = false {
        didSet { AppSettings.shared.keepScreenOn = keepScreenOn }
    }
    var multiThread: Int = 3 {
        didSet { AppSettings.shared.multiThreadDownload = multiThread }
    }
    var downloadTimeout: Int = 60 {
        didSet { AppSettings.shared.downloadTimeout = downloadTimeout }
    }
    var downloadDelay: Int = 0 {
        didSet { AppSettings.shared.downloadDelay = downloadDelay }
    }
    var autoPageInterval: Int = 5 {
        didSet { AppSettings.shared.autoPageInterval = autoPageInterval }
    }
    var historyInfoSize: Int = 100 {
        didSet { AppSettings.shared.historyInfoSize = historyInfoSize }
    }

    // 日志导出 (连点 5 次版本号触发)
    var versionTapCount = 0
    var showLogExport = false

    // 网络诊断状态
    var isDiagnosing = false
    var diagnosisResult = ""
    var diagnosisSuccess = false

    var diskCacheSize: String = AppLocalization.localized("计算中...")
    var documentCacheSize = "—"
    var thumbnailCacheSize = "—"
    var readerCacheSize = "—"
    var isClearingDiskCache = false
    @ObservationIgnored private var cacheSizeRequest = 0

    func calculateCacheSize() {
        guard !isClearingDiskCache else { return }
        cacheSizeRequest &+= 1
        let request = cacheSizeRequest
        Task { [weak self] in
            async let apiUsage = EhAPI.shared.cacheUsage()
            async let localUsage = Task.detached(priority: .utility) {
                (
                    thumbnails: Int64(URLCache.shared.currentDiskUsage),
                    reader: SpiderDen.readCacheUsage()
                )
            }.value
            let (api, local) = await (apiUsage, localUsage)
            guard let self, self.cacheSizeRequest == request else { return }
            self.updateCacheSize(api: api, thumbnails: local.thumbnails, reader: local.reader)
        }
    }

    private func formattedSize(_ bytes: Int64) -> String {
        let byteFormatter = ByteCountFormatter()
        byteFormatter.allowedUnits = [.useMB, .useGB]
        byteFormatter.countStyle = .file
        return byteFormatter.string(fromByteCount: bytes)
    }

    private func updateCacheSize(
        api: EhAPI.CacheUsage,
        thumbnails: Int64,
        reader: Int64
    ) {
        documentCacheSize = formattedSize(api.documents)
        thumbnailCacheSize = formattedSize(thumbnails + api.images)
        readerCacheSize = formattedSize(reader)
        diskCacheSize = formattedSize(api.total + thumbnails + reader)
    }

    func clearCache() {
        GalleryCache.shared.clearAll()
        ThumbnailMemoryCache.shared.removeAll()
        ReaderViewModel.clearDecodedImageCache()
        performCacheClear {
            await EhAPI.shared.clearNetworkCaches()
            try await Task.detached(priority: .utility) {
                URLCache.shared.removeAllCachedResponses()
                try SpiderDen.clearReadCache()
            }.value
        }
    }

    func clearDocumentCache() {
        GalleryCache.shared.clearAll()
        performCacheClear { await EhAPI.shared.clearDocumentCache() }
    }

    func clearThumbnailCache() {
        ThumbnailMemoryCache.shared.removeAll()
        performCacheClear {
            await EhAPI.shared.clearImageResponseCache()
            await Task.detached(priority: .utility) {
                URLCache.shared.removeAllCachedResponses()
            }.value
        }
    }

    func clearReaderCache() {
        ReaderViewModel.clearDecodedImageCache()
        performCacheClear {
            try await Task.detached(priority: .utility) {
                try SpiderDen.clearReadCache()
            }.value
        }
    }

    private func performCacheClear(_ operation: @escaping @Sendable () async throws -> Void) {
        guard !isClearingDiskCache else { return }
        isClearingDiskCache = true
        cacheSizeRequest &+= 1
        Task { [weak self] in
            do {
                try await operation()
            } catch {
                ErrorHandler.shared.handle(error, context: "ClearReaderCache")
            }
            guard let self else { return }
            self.isClearingDiskCache = false
            self.calculateCacheSize()
        }
    }

    var showDownloadDirectoryPicker = false
    private var downloadLocationRevision = 0

    var downloadPath: String {
        _ = downloadLocationRevision
        return DownloadManager.shared.downloadDirectory.path
    }

    var hasCustomDownloadPath: Bool {
        _ = downloadLocationRevision
        return UserDefaults.standard.data(forKey: "downloadDirectoryBookmark") != nil
            || UserDefaults.standard.string(forKey: "downloadPath")?.isEmpty == false
    }

    #if os(macOS)
    func chooseDownloadPath() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.title = AppLocalization.localized("选择下载目录")
        panel.prompt = AppLocalization.localized("选择")

        if panel.runModal() == .OK, let url = panel.url {
            applyDownloadDirectory(url)
        }
    }
    #endif

    func handleDownloadDirectorySelection(_ result: Result<[URL], Error>) {
        do {
            guard let url = try result.get().first else { return }
            applyDownloadDirectory(url)
        } catch {
            ErrorHandler.shared.handle(error, context: "ChooseDownloadDirectory")
        }
    }

    func resetDownloadPath() {
        Task {
            await DownloadManager.shared.pauseAllDownloads()
            DownloadManager.resetDownloadDirectory()
            downloadLocationRevision &+= 1
        }
    }

    private func applyDownloadDirectory(_ url: URL) {
        Task {
            await DownloadManager.shared.pauseAllDownloads()
            do {
                try DownloadManager.setDownloadDirectory(url)
                downloadLocationRevision &+= 1
            } catch {
                ErrorHandler.shared.handle(error, context: "SetDownloadDirectory")
            }
        }
    }

    init() {
        // 从 AppSettings 加载初始值到 stored properties
        // (didSet 不会在 init 中触发，所以这些赋值不会写回 AppSettings)
        gallerySite = AppSettings.shared.gallerySite.rawValue
        listMode = AppSettings.shared.listMode.rawValue
        showJpnTitle = AppSettings.shared.showJpnTitle
        showTagTranslations = AppSettings.shared.showTagTranslations
        domainFronting = AppSettings.shared.domainFronting
        dnsOverHttps = AppSettings.shared.dnsOverHttps
        builtInHosts = AppSettings.shared.builtInHosts
        preloadImage = AppSettings.shared.preloadImage
        keepScreenOn = AppSettings.shared.keepScreenOn
        multiThread = AppSettings.shared.multiThreadDownload
        downloadTimeout = AppSettings.shared.downloadTimeout
        downloadDelay = AppSettings.shared.downloadDelay
        autoPageInterval = AppSettings.shared.autoPageInterval
        historyInfoSize = AppSettings.shared.historyInfoSize
        
        checkLoginState()
        calculateCacheSize()
    }

    func checkLoginState() {
        let ehCookies = HTTPCookieStorage.shared.cookies(for: URL(string: "https://e-hentai.org")!) ?? []
        isLoggedIn = ehCookies.contains { $0.name == "ipb_member_id" }

        // ExH 访问权限: 只要已登录(有 memberId + passHash)就允许切换到 ExHentai
        // igneous Cookie 只有首次访问 exhentai.org 后才会被种下
        // Android 端同样允许已登录用户自由切换站点
        let exCookies = HTTPCookieStorage.shared.cookies(for: URL(string: "https://exhentai.org")!) ?? []
        let hasIgneous = exCookies.contains { $0.name == "igneous" && !$0.value.isEmpty && $0.value != "mystery" }
        hasExAccess = isLoggedIn || hasIgneous

        // 加载保存的用户信息
        displayName = AppSettings.shared.displayName
        userId = AppSettings.shared.userId

        // 如果没有保存 UID，尝试从 Cookie 读取
        if userId == nil || userId?.isEmpty == true {
            if let memberId = ehCookies.first(where: { $0.name == "ipb_member_id" })?.value {
                userId = memberId
                AppSettings.shared.userId = memberId
            }
        }
    }

    func syncHiddenTags() async {
        guard !isSyncingHiddenTags else { return }
        isSyncingHiddenTags = true
        hiddenTagSyncResult = nil
        defer { isSyncingHiddenTags = false }

        do {
            let list = try await EhAPI.shared.getWatchedList(
                url: EhURL.myTagsUrl(for: AppSettings.shared.gallerySite)
            )
            let hiddenTags = list.userTags.filter(\.hidden).map(\.tagName)
            AppSettings.shared.blockedTags.append(contentsOf: hiddenTags)
            hiddenTagSyncResult = hiddenTags.isEmpty
                ? AppLocalization.localized("没有屏蔽项")
                : AppLocalization.format("已同步 %lld 项", hiddenTags.count)
        } catch {
            hiddenTagSyncResult = AppLocalization.localized("同步失败")
            debugLog("[SettingsVM] 同步我的标签失败: \(error)")
        }
    }

    /// 网络诊断
    func runNetworkDiagnostics() {
        guard !isDiagnosing else { return }
        isDiagnosing = true
        diagnosisResult = ""
        diagnosisSuccess = false

        let selectedSite = AppSettings.shared.gallerySite
        let signedIn = EhCookieManager.shared.isSignedIn
        Task {
            async let ehResult = Self.testEndpoint(host: "e-hentai.org")
            async let exResult = Self.testEndpoint(host: "exhentai.org")
            let (eh, ex) = await (ehResult, exResult)
            guard !Task.isCancelled else { return }

            var results = [
                AppLocalization.format("当前站点：%@", selectedSite == .exHentai ? "ExHentai" : "E-Hentai"),
                signedIn ? AppLocalization.localized("登录 Cookie：有效") : AppLocalization.localized("登录 Cookie：未检测到"),
                eh.message,
                ex.message,
            ]
            if selectedSite == .exHentai, ex.success, ex.responseBytes < 1_000 {
                results.append(AppLocalization.localized("⚠ ExHentai 返回内容异常，可能需要重新登录"))
            }
            diagnosisResult = results.joined(separator: "\n")
            diagnosisSuccess = eh.success && (selectedSite != .exHentai || ex.success)
            isDiagnosing = false
        }
    }

    private struct EndpointDiagnosis: Sendable {
        let success: Bool
        let responseBytes: Int
        let message: String
    }

    /// URLSession performs DNS and TLS work away from the main actor. This
    /// replaces the old synchronous CFHost call that could freeze Settings.
    nonisolated private static func testEndpoint(host: String) async -> EndpointDiagnosis {
        guard let url = URL(string: "https://\(host)/") else {
            return EndpointDiagnosis(success: false, responseBytes: 0, message: "✗ \(host)")
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 12
        configuration.httpCookieStorage = .shared
        configuration.waitsForConnectivity = false
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.setValue(EhRequestBuilder.userAgent, forHTTPHeaderField: "User-Agent")
        let start = ContinuousClock.now
        do {
            let (data, response) = try await session.data(for: request)
            let elapsed = start.duration(to: .now)
            let milliseconds = elapsed.components.seconds * 1_000
                + Int64(elapsed.components.attoseconds / 1_000_000_000_000_000)
            guard let http = response as? HTTPURLResponse else {
                return EndpointDiagnosis(success: false, responseBytes: data.count, message: "✗ \(host) invalid response")
            }
            let success = (200...399).contains(http.statusCode)
            let mark = success ? "✓" : "⚠"
            return EndpointDiagnosis(
                success: success,
                responseBytes: data.count,
                message: "\(mark) \(host) · HTTP \(http.statusCode) · \(milliseconds) ms"
            )
        } catch {
            let codeSuffix: String
            if let urlError = error as? URLError {
                codeSuffix = " (URLError \(urlError.code.rawValue))"
            } else {
                let nsError = error as NSError
                codeSuffix = " (\(nsError.domain) \(nsError.code))"
            }
            return EndpointDiagnosis(
                success: false,
                responseBytes: 0,
                message: "✗ \(host) · \(EhError.localizedMessage(for: error))\(codeSuffix)"
            )
        }
    }

    // MARK: - 下载管理 (对齐 Android)

    // MARK: - 恢复/清理 状态
    var isRestoring = false
    var restoreResultMessage: String?
    var isCleaning = false
    var cleanResultMessage: String?
    var showCleanConfirm = false
    var cleanOrphanCount = 0
    var cleanOrphanSize: String = ""
    var cleanOrphanTotalBytes: Int64 = 0
    var cleanPreviewItems: [DownloadCleanupPreviewItem] = []
    @ObservationIgnored private var pendingOrphanDirs: [(dir: URL, gid: Int64, token: String)] = []

    /// 恢复下载项目 (对齐 Android: RestoreDownloadPreference)
    /// 扫描下载目录中的 .ehviewer 文件，将不在数据库中的画廊重新加入下载记录
    func restoreDownloadItems() {
        guard !isRestoring, !isCleaning else { return }
        isRestoring = true
        restoreResultMessage = nil
        let downloadDir = DownloadManager.shared.downloadDirectory

        Task {
            let outcome: Result<(restored: Int, errors: Int), Error> = await Task.detached(priority: .utility) {
                let fm = FileManager.default
                guard let contents = try? fm.contentsOfDirectory(
                    at: downloadDir, includingPropertiesForKeys: nil,
                    options: [.skipsHiddenFiles]
                ) else {
                    return .failure(NSError(domain: "SettingsViewModel", code: 1, userInfo: [
                        NSLocalizedDescriptionKey: AppLocalization.localized("无法读取下载目录")
                    ]))
                }

                let existingGids: Set<Int64>
                do {
                    let records = try EhDatabase.shared.getAllDownloads()
                    existingGids = Set(records.map { $0.gid })
                } catch {
                    return .failure(NSError(domain: "SettingsViewModel", code: 2, userInfo: [
                        NSLocalizedDescriptionKey: AppLocalization.format("数据库读取失败: %@", error.localizedDescription)
                    ]))
                }

                var restoredCount = 0
                var errorCount = 0

                for dir in contents where dir.hasDirectoryPath {
                    guard let spiderInfo = DownloadManager.verifiedDownloadInfo(in: dir) else { continue }
                    if existingGids.contains(spiderInfo.gid) { continue }

                    let dirName = dir.lastPathComponent
                    let prefix = "\(spiderInfo.gid)-"
                    let title = dirName.hasPrefix(prefix) ? String(dirName.dropFirst(prefix.count)) : dirName

                    let resolved = SpiderDen.getGalleryDownloadDir(
                        gid: spiderInfo.gid, title: title, baseDirectory: downloadDir
                    )
                    let pages = SpiderInfoFile.getDownloadedPages(in: resolved, totalPages: spiderInfo.pages)
                    // 残缺的本地导入无法联网续传，保留原文件并报告恢复失败。
                    if spiderInfo.gid < 0 && pages.count != spiderInfo.pages {
                        errorCount += 1
                        continue
                    }
                    let record = DownloadRecord(
                        gid: spiderInfo.gid,
                        token: spiderInfo.token,
                        title: title,
                        thumb: spiderInfo.gid < 0 ? SpiderInfoFile.getLocalImageURL(in: resolved, pageIndex: 0)?.absoluteString : nil,
                        pages: spiderInfo.pages,
                        state: pages.count == spiderInfo.pages ? DownloadManager.stateFinish : DownloadManager.stateNone,
                        date: Date()
                    )

                    do {
                        try EhDatabase.shared.insertDownload(record)
                        restoredCount += 1
                    } catch {
                        errorCount += 1
                    }
                }

                return .success((restored: restoredCount, errors: errorCount))
            }.value

            switch outcome {
            case .failure(let error):
                self.restoreResultMessage = error.localizedDescription
            case .success(let counts):
                if counts.restored > 0 || counts.errors > 0 {
                    await DownloadManager.shared.reloadQueueFromDatabase()
                    let restored = AppLocalization.format("成功恢复 %lld 个下载项目", counts.restored)
                    self.restoreResultMessage = counts.errors > 0
                        ? restored + AppLocalization.format(" (%lld 个失败)", counts.errors)
                        : restored
                } else {
                    self.restoreResultMessage = AppLocalization.localized("没有需要恢复的下载项目")
                }
            }
            self.isRestoring = false
        }
    }

    /// 清除冗余数据 (对齐 Android: CleanRedundancyPreference)
    /// 仅识别包含合法 `.ehviewer` 元数据且 gid 与目录名前缀一致的孤立下载目录，避免误删自定义目录中的用户文件夹。
    func cleanRedundancy() {
        guard !isCleaning, !isRestoring else { return }
        guard !EhDatabase.shared.isDegraded, !EhDatabase.shared.rebuiltAfterQuarantine else {
            cleanResultMessage = AppLocalization.localized("本地数据库需要恢复，已暂停冗余清理以保护下载文件")
            return
        }
        isCleaning = true
        cleanResultMessage = nil
        pendingOrphanDirs = []
        cleanPreviewItems = []
        cleanOrphanTotalBytes = 0
        let downloadDir = DownloadManager.shared.downloadDirectory

        enum CleanScanOutcome: Sendable {
            case success(
                dirs: [(dir: URL, gid: Int64, token: String)],
                items: [DownloadCleanupPreviewItem],
                totalSize: Int64
            )
            case failure(String)
        }

        Task {
            let outcome: CleanScanOutcome = await Task.detached(priority: .utility) {
                let fm = FileManager.default
                guard let contents = try? fm.contentsOfDirectory(
                    at: downloadDir, includingPropertiesForKeys: [.totalFileAllocatedSizeKey],
                    options: [.skipsHiddenFiles]
                ) else {
                    return .failure(AppLocalization.localized("无法读取下载目录"))
                }

                let dbGids: Set<Int64>
                do {
                    let records = try EhDatabase.shared.getAllDownloads()
                    dbGids = Set(records.map { $0.gid })
                } catch {
                    return .failure(AppLocalization.localized("数据库读取失败"))
                }

                var orphanDirs: [(dir: URL, gid: Int64, token: String)] = []
                var previewItems: [DownloadCleanupPreviewItem] = []
                var totalSize: Int64 = 0
                for dir in contents where dir.hasDirectoryPath {
                    guard let info = DownloadManager.verifiedDownloadInfo(in: dir),
                          info.gid > 0, !dbGids.contains(info.gid),
                          let files = try? fm.contentsOfDirectory(
                              at: dir, includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .fileSizeKey]
                          ) else { continue }
                    var dirSize: Int64 = 0
                    var pageCount = 0
                    for file in files {
                        guard let page = SpiderInfoFile.pageIndex(of: file), page < info.pages else { continue }
                        pageCount += 1
                        let values = try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileSizeKey])
                        dirSize += Int64(values?.totalFileAllocatedSize ?? values?.fileSize ?? 0)
                    }
                    orphanDirs.append((dir, info.gid, info.token))
                    previewItems.append(DownloadCleanupPreviewItem(
                        id: dir.path,
                        title: dir.lastPathComponent,
                        subtitle: AppLocalization.format("%lld 个冗余图片文件", pageCount),
                        sizeBytes: dirSize
                    ))
                    totalSize += dirSize
                }
                return .success(dirs: orphanDirs, items: previewItems, totalSize: totalSize)
            }.value

            switch outcome {
            case .failure(let message):
                self.cleanResultMessage = message
                self.isCleaning = false
            case .success(let dirs, let items, let totalSize):
                if dirs.isEmpty {
                    self.cleanResultMessage = AppLocalization.localized("没有冗余数据")
                    self.isCleaning = false
                } else {
                    let formatter = ByteCountFormatter()
                    formatter.allowedUnits = [.useMB, .useGB]
                    formatter.countStyle = .file
                    self.pendingOrphanDirs = dirs
                    self.cleanPreviewItems = items
                    self.cleanOrphanCount = dirs.count
                    self.cleanOrphanTotalBytes = totalSize
                    self.cleanOrphanSize = formatter.string(fromByteCount: totalSize)
                    self.showCleanConfirm = true
                }
            }
        }
    }

    /// 确认清除冗余数据 — 仅删除经 `.ehviewer` 校验确认的孤立目录
    func confirmCleanRedundancy() {
        let dirsToDelete = pendingOrphanDirs
        pendingOrphanDirs = []
        cleanPreviewItems = []
        cleanOrphanTotalBytes = 0
        showCleanConfirm = false

        Task {
            let deletedCount: Int? = await Task.detached(priority: .utility) {
                guard !EhDatabase.shared.isDegraded, !EhDatabase.shared.rebuiltAfterQuarantine else { return nil }
                var deleted = 0
                for item in dirsToDelete {
                    do {
                        guard item.gid > 0, try EhDatabase.shared.getDownload(gid: item.gid) == nil else { continue }
                    } catch {
                        return nil
                    }
                    if DownloadManager.removeOwnedPages(in: item.dir, gid: item.gid, token: item.token) {
                        deleted += 1
                    }
                }
                return deleted
            }.value

            if let deletedCount {
                self.cleanResultMessage = AppLocalization.format("已清理 %lld 个下载项目", deletedCount)
            } else {
                self.cleanResultMessage = AppLocalization.localized("清除失败")
            }
            self.isCleaning = false
        }
    }

    func cancelClean() {
        pendingOrphanDirs = []
        cleanPreviewItems = []
        cleanOrphanTotalBytes = 0
        showCleanConfirm = false
        isCleaning = false
        cleanResultMessage = nil
    }

    /// 清除内存缓存
    func clearMemoryCache() {
        GalleryCache.shared.clearAll()
        ThumbnailMemoryCache.shared.removeAll()
        ReaderViewModel.clearDecodedImageCache()
    }

    // MARK: - 数据导出/导入 (对齐 Android: ExportDataPreference / ImportDataPreference)

    var showImportPicker = false
    var showExportPicker = false
    var exportDataPayload = Data()

    /// 仅导入导出当前 Apple 平台确实使用的设置。除避免把 Android 遗留项
    /// 再次带回外，也防止任意 JSON 写入应用的其他 UserDefaults 键。
    private static let portableSettingKeys: Set<String> = [
        "gallery_site", "multi_thread_download", "preload_image",
        "download_delay", "download_timeout", "download_origin_image",
        "read_cache_size", "thumbnail_cache_size", "list_mode", "show_jpn_title",
        "show_tag_translations", "show_gallery_comment", "show_gallery_pages",
        "show_gallery_rating", "wide_screen_list_mode", "default_categories",
        "blocked_gallery_tags", "reading_direction", "page_scaling",
        "start_position", "keep_screen_on", "reading_fullscreen",
        "gallery_show_clock", "gallery_show_progress", "gallery_show_battery",
        "show_page_interval", "auto_page_interval", "default_favorite_2",
        "fix_thumb_url", "enable_secure", "security_delay", "history_info_size",
        "app_language", "accent_color", "theme", "launch_page",
    ]

    /// 导出数据: 将 UserDefaults 设置导出为 JSON
    func exportData() {
        let defaults = UserDefaults.standard

        var exportDict: [String: Any] = [:]
        for key in Self.portableSettingKeys {
            if let value = defaults.object(forKey: key) {
                exportDict[key] = value
            }
        }

        // 收藏夹名称
        for i in 0..<10 {
            if let name = defaults.string(forKey: "fav_cat_\(i)") {
                exportDict["fav_cat_\(i)"] = name
            }
        }

        guard let jsonData = try? JSONSerialization.data(withJSONObject: exportDict, options: .prettyPrinted) else {
            return
        }

        exportDataPayload = jsonData
        showExportPicker = true
    }

    /// 导入数据
    func importData() {
        showImportPicker = true
    }

    func handleImport(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result, let url = urls.first else { return }

        guard url.startAccessingSecurityScopedResource() else { return }
        defer { url.stopAccessingSecurityScopedResource() }

        guard let data = try? Data(contentsOf: url),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }

        let defaults = UserDefaults.standard
        for (key, value) in dict {
            let isFavoriteName = (0..<10).contains { key == "fav_cat_\($0)" }
            guard Self.portableSettingKeys.contains(key) || isFavoriteName else { continue }
            defaults.set(value, forKey: key)
        }

        // 重新加载 ViewModel 的存储属性
        gallerySite = AppSettings.shared.gallerySite.rawValue
        listMode = AppSettings.shared.listMode.rawValue
        showJpnTitle = AppSettings.shared.showJpnTitle
        showTagTranslations = AppSettings.shared.showTagTranslations
        domainFronting = AppSettings.shared.domainFronting
        dnsOverHttps = AppSettings.shared.dnsOverHttps
        builtInHosts = AppSettings.shared.builtInHosts
        preloadImage = AppSettings.shared.preloadImage
        keepScreenOn = AppSettings.shared.keepScreenOn
        multiThread = AppSettings.shared.multiThreadDownload
        downloadTimeout = AppSettings.shared.downloadTimeout
        downloadDelay = AppSettings.shared.downloadDelay
        autoPageInterval = AppSettings.shared.autoPageInterval
        historyInfoSize = AppSettings.shared.historyInfoSize
    }

    // MARK: - Android EhViewer SQLite 备份导入

    func handleAndroidBackupSelection(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            ErrorHandler.shared.handle(error, context: "InspectAndroidBackup")
        case .success(let urls):
            guard let url = urls.first, !isInspectingAndroidBackup else { return }
            isInspectingAndroidBackup = true
            androidBackupResultMessage = nil
            Task {
                defer { isInspectingAndroidBackup = false }
                do {
                    let preview = try await Task.detached(priority: .userInitiated) {
                        try AndroidBackupImporter.inspectBackup(at: url)
                    }.value
                    androidBackupPreview = preview
                } catch {
                    ErrorHandler.shared.handle(error, context: "InspectAndroidBackup")
                }
            }
        }
    }

    func confirmAndroidBackupImport(importFavorites: Bool, importHistory: Bool) {
        guard let preview = androidBackupPreview, !isImportingAndroidBackup else { return }
        isImportingAndroidBackup = true
        Task {
            defer { isImportingAndroidBackup = false }
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    try AndroidBackupImporter.applyImport(
                        preview,
                        importFavorites: importFavorites,
                        importHistory: importHistory
                    )
                }.value
                androidBackupPreview = nil
                androidBackupResultMessage = "已导入本地收藏 \(result.importedFavorites) 条、阅读历史 \(result.importedHistory) 条（已跳过重复项 \(result.skippedFavorites + result.skippedHistory) 条）。"
                Haptics.success()
            } catch {
                ErrorHandler.shared.handle(error, context: "ImportAndroidBackup")
            }
        }
    }
}

#Preview {
    SettingsView()
}


nonisolated struct SettingsExportDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    var data: Data

    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
