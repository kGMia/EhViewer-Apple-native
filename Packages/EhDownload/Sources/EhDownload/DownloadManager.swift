import Foundation
import Darwin
import EhModels
import EhDatabase
import EhSpider
#if canImport(UIKit)
import UIKit
#endif

// MARK: - DownloadManager (对应 Android DownloadManager.java)
// 下载队列管理 Actor

public actor DownloadManager {
    public static let shared = DownloadManager()

    // MARK: - 状态常量

    public static let stateInvalid = -1
    public static let stateNone    = 0
    public static let stateWait    = 1
    public static let stateDownload = 2
    public static let stateFinish  = 3
    public static let stateFailed  = 4

    // MARK: - 属性

    private var downloadQueue: [DownloadTask] = []
    private var activeTask: DownloadTask?
    private var activeExecutionTask: Task<Void, Never>?
    private var activeRunID: UUID?
    private var currentSpeedBytesPerSecond: Int64 = 0
    private var isSuspendedForBackground = false
    private let maxConcurrent = 1  // 同一时间只下载一个画廊
    private var isRunning = false
    private let database: EhDatabase
    private let customBaseDirectory: URL?
    private let spiderFactory: (@Sendable (GalleryInfo, SpiderInfo, URL) -> SpiderQueen)?
    /// 数据库加载只执行一次；所有会读写队列的公开入口先等待同一个任务，
    /// 避免冷启动时空队列覆盖恢复结果或新任务被迟到的加载覆盖。
    private var initialLoadTask: Task<[DownloadRecord], Never>?
    private var hasLoadedInitialQueue = false

    /// 下载监听器（用于通知集成）
    public weak var listener: DownloadListener?

    /// 下载目录（统一委托给 SpiderDen 解析）
    public nonisolated var downloadDirectory: URL {
        customBaseDirectory ?? SpiderDen.getDownloadLocation()
    }

    /// 保存由系统目录选择器授予的持久访问权限。新目录只影响之后的下载；
    /// 既有文件不会被隐式移动，避免跨卷移动失败或造成不可逆的数据改写。
    public nonisolated static func setDownloadDirectory(_ url: URL) throws {
        try SpiderDen.setDownloadLocation(url)
    }

    public nonisolated static func resetDownloadDirectory() {
        SpiderDen.resetDownloadLocation()
    }

    private init() {
        self.database = EhDatabase.shared
        self.customBaseDirectory = nil
        self.spiderFactory = nil
        let db = self.database
        initialLoadTask = Task.detached(priority: .userInitiated) {
            do {
                return try db.getAllDownloads()
            } catch {
                print("Failed to load downloads from database: \(error)")
                return []
            }
        }

        // 确保下载目录存在
        var dir = downloadDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // iOS/iPadOS: 排除 iCloud 备份
        #if os(iOS)
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        try? dir.setResourceValues(resourceValues)
        #endif
    }

    /// 供测试注入隔离数据库、目录与 SpiderFactory 使用
    public init(
        database: EhDatabase,
        downloadDirectory: URL,
        spiderFactory: (@Sendable (GalleryInfo, SpiderInfo, URL) -> SpiderQueen)? = nil
    ) {
        self.database = database
        self.customBaseDirectory = downloadDirectory
        self.spiderFactory = spiderFactory
        self.hasLoadedInitialQueue = true
        try? FileManager.default.createDirectory(at: downloadDirectory, withIntermediateDirectories: true)
    }

    private func ensureInitialQueueLoaded() async {
        guard !hasLoadedInitialQueue else { return }
        guard let initialLoadTask else {
            hasLoadedInitialQueue = true
            return
        }

        let records = await initialLoadTask.value
        // Actor 在 await 期间可重入；只允许最先恢复的调用写入一次。
        guard !hasLoadedInitialQueue else { return }
        downloadQueue = records.map { record in
            // 上次进程若在下载中退出，内存中的 Spider 已不存在；恢复为等待
            // 状态，让后台恢复或用户操作可以安全地重新建立任务。
            let restoredState = DownloadTaskLifecycle.recoveredState(from: record.state)
            return DownloadTask(
                gallery: record.galleryInfo,
                label: record.label,
                state: restoredState
            )
        }
        for record in records where record.state == Self.stateDownload {
            try? database.updateDownloadState(gid: record.gid, state: Self.stateWait)
        }
        hasLoadedInitialQueue = true
        self.initialLoadTask = nil
    }

    // MARK: - 公共接口

    /// 添加下载任务 (Fix A-1: 已有 failed/none 状态时自动恢复而非静默忽略)
    public func startDownload(gallery: GalleryInfo, label: String? = nil) async {
        await ensureInitialQueueLoaded()
        guard gallery.gid > 0 else { return }
        isSuspendedForBackground = false
        // 检查是否已在队列中
        if let existingIndex = downloadQueue.firstIndex(where: { $0.gallery.gid == gallery.gid }) {
            let existingState = downloadQueue[existingIndex].state
            if DownloadTaskLifecycle.canResume(from: existingState) {
                // 已暂停或已失败 → 重置为等待并恢复
                downloadQueue[existingIndex].state = Self.stateWait
                try? database.updateDownloadState(gid: gallery.gid, state: Self.stateWait)
                if !isRunning { processQueue() }
            }
            // stateWait / stateDownload / stateFinish → 不重复操作
            return
        }

        let task = DownloadTask(gallery: gallery, label: label)
        downloadQueue.append(task)

        // 持久化到数据库
        let record = gallery.downloadRecord(state: Self.stateWait, label: label)
        try? database.insertDownload(record)

        // 启动队列处理
        if !isRunning {
            processQueue()
        }
    }

    /// 为离线导入（图片文件夹 / ZIP / CBZ）分配不会与 E-Hentai 正数 GID 冲突的本地唯一 GID。
    public func nextOfflineImportGID() async -> Int64 {
        await ensureInitialQueueLoaded()
        let minQueueGID = downloadQueue.map(\.gallery.gid).min() ?? 0
        let minDatabaseGID = (try? database.getAllDownloads().map(\.gid).min()) ?? 0
        let currentMin = min(minQueueGID, minDatabaseGID)
        guard currentMin != .min else { return -Int64.random(in: 1_000_001...Int64.max) }
        return currentMin < -1_000_000 ? currentMin - 1 : -1_000_001
    }

    /// 将已导入到本地下载目录的离线画廊直接登记为已完成任务，便于在下载页与阅读器中离线阅读。
    public func registerImportedGallery(_ gallery: GalleryInfo, label: String? = nil) async throws {
        await ensureInitialQueueLoaded()
        let record = gallery.downloadRecord(state: Self.stateFinish, label: label)
        try database.insertDownload(record)

        var task = DownloadTask(gallery: gallery, label: label, state: Self.stateFinish)
        task.downloadedPages = gallery.pages
        if let existingIndex = downloadQueue.firstIndex(where: { $0.gallery.gid == gallery.gid }) {
            downloadQueue[existingIndex] = task
        } else {
            downloadQueue.insert(task, at: 0)
        }
    }

    /// Persist before publishing; preserve the active task and every task state.
    public func reorderDownloads(moving ids: [Int64], before destination: Int64?) async throws {
        await ensureInitialQueueLoaded()
        try database.reorderDownloads(moving: ids, before: destination)
        let ranks = Dictionary(uniqueKeysWithValues: try database.getAllDownloads()
            .enumerated().map { ($0.element.gid, $0.offset) })
        downloadQueue.sort { ranks[$0.gallery.gid, default: .max] < ranks[$1.gallery.gid, default: .max] }
    }

    /// 从数据库重新同步队列（恢复下载记录后立即刷新内存队列，保留正在运行任务的内存状态）
    public func reloadQueueFromDatabase() async {
        await ensureInitialQueueLoaded()
        guard let records = try? database.getAllDownloads() else { return }
        let existingByGID = Dictionary(uniqueKeysWithValues: downloadQueue.map { ($0.gallery.gid, $0) })
        downloadQueue = records.map { record in
            if let existing = existingByGID[record.gid] {
                return existing
            }
            let restoredState = DownloadTaskLifecycle.recoveredState(from: record.state)
            var task = DownloadTask(gallery: record.galleryInfo, label: record.label, state: restoredState)
            if restoredState == Self.stateFinish {
                task.downloadedPages = record.pages
            }
            return task
        }
    }

    /// 暂停下载（仅影响下载中或等待中的任务，不改写已完成或已失败状态）
    public func pauseDownload(gid: Int64) async {
        await ensureInitialQueueLoaded()
        if let index = downloadQueue.firstIndex(where: { $0.gallery.gid == gid }),
           downloadQueue[index].state == Self.stateDownload || downloadQueue[index].state == Self.stateWait {
            downloadQueue[index].state = Self.stateNone
            try? database.updateDownloadState(gid: gid, state: Self.stateNone)
        }
        if activeTask?.gallery.gid == gid {
            let title = activeTask?.gallery.bestTitle ?? ""
            let spider = activeTask?.spider
            let execTask = activeExecutionTask
            activeTask?.state = Self.stateNone
            activeTask = nil
            activeExecutionTask = nil
            activeRunID = nil
            currentSpeedBytesPerSecond = 0
            isRunning = false
            execTask?.cancel()
            if let spider {
                await spider.cancelAll()
            }
            await listener?.onDownloadPause(gid: gid, title: title)
            processQueue()
        }
    }

    /// 暂停所有下载（磁盘满时紧急调用）
    public func pauseAllDownloads() async {
        await ensureInitialQueueLoaded()
        let pausedGID = activeTask?.gallery.gid
        let pausedTitle = activeTask?.gallery.bestTitle
        let spider = activeTask?.spider
        let execTask = activeExecutionTask
        activeTask = nil
        activeExecutionTask = nil
        activeRunID = nil
        currentSpeedBytesPerSecond = 0
        isRunning = false

        // 暂停队列中所有等待/下载中的任务
        for i in downloadQueue.indices {
            if downloadQueue[i].state == Self.stateWait || downloadQueue[i].state == Self.stateDownload {
                downloadQueue[i].state = Self.stateNone
                try? database.updateDownloadState(gid: downloadQueue[i].gallery.gid, state: Self.stateNone)
            }
        }

        // 真正取消当前活跃批量任务
        execTask?.cancel()
        if let spider {
            await spider.cancelAll()
        }

        if let pausedGID {
            await listener?.onDownloadPause(gid: pausedGID, title: pausedTitle ?? "")
        }
        print("[DownloadManager] ⚠️ 所有下载已暂停")
    }

    /// 恢复下载（仅影响已暂停或失败任务，避免误重置已完成或正在下载的任务）
    public func resumeDownload(gid: Int64) async {
        await ensureInitialQueueLoaded()
        isSuspendedForBackground = false
        if let index = downloadQueue.firstIndex(where: { $0.gallery.gid == gid }),
           DownloadTaskLifecycle.canResume(from: downloadQueue[index].state) {
            downloadQueue[index].state = Self.stateWait
            try? database.updateDownloadState(gid: gid, state: Self.stateWait)
            if !isRunning {
                processQueue()
            }
        }
    }

    /// 删除下载 (可选删除文件)
    public func deleteDownload(gid: Int64, deleteFiles: Bool = false) async {
        await ensureInitialQueueLoaded()
        // 先获取 gallery 信息 (必须在 removeAll 之前)
        guard let task = downloadQueue.first(where: { $0.gallery.gid == gid }) else { return }
        let title = task.gallery.bestTitle
        let pages = task.gallery.pages
        let base = downloadDirectory

        do {
            try database.deleteDownload(gid: gid)
        } catch {
            return
        }
        downloadQueue.removeAll { $0.gallery.gid == gid }
        let wasActive = activeTask?.gallery.gid == gid
        let spider = wasActive ? activeTask?.spider : nil
        if wasActive {
            let execTask = activeExecutionTask
            activeTask = nil
            activeExecutionTask = nil
            activeRunID = nil
            currentSpeedBytesPerSecond = 0
            isRunning = false
            execTask?.cancel()
        }

        // 首次挂起前完成队列与文件操作，避免误删同一 GID 新加入的任务。
        if deleteFiles {
            // 清除 SpiderDen 阅读缓存
            if pages > 0 {
                SpiderDen.clearCache(forGid: gid, pages: pages)
            }

            // 阅读可以回退到无标记的旧目录，但删除必须逐个核对归属。
            let names = Set([Self.galleryDirectoryName(gid: gid, title: title),
                             Self.sanitizeFilename("\(gid)-\(title)")])
            for name in names {
                let dir = base.appendingPathComponent(name, isDirectory: true)
                Self.removeOwnedPages(in: dir, gid: gid, token: task.gallery.token)
            }
        }

        if wasActive {
            await spider?.cancelAll()
            await listener?.onDownloadPause(gid: gid, title: title)
        }
        processQueue()
    }

    /// 获取所有下载任务
    public func getAllTasks() async -> [DownloadTask] {
        await ensureInitialQueueLoaded()
        return downloadQueue
    }

    /// 获取任务状态
    public func getTaskState(gid: Int64) async -> Int {
        await ensureInitialQueueLoaded()
        if activeTask?.gallery.gid == gid {
            return activeTask?.state ?? Self.stateNone
        }
        return downloadQueue.first(where: { $0.gallery.gid == gid })?.state ?? Self.stateInvalid
    }

    /// 更改下载标签 (对齐 Android DownloadManager.changeLabel)
    public func changeLabel(gids: [Int64], label: String?) async {
        await ensureInitialQueueLoaded()
        for gid in gids {
            if let index = downloadQueue.firstIndex(where: { $0.gallery.gid == gid }) {
                downloadQueue[index].label = label
                // 同步到数据库
                if var record = try? database.getDownload(gid: gid) {
                    record.label = label
                    try? database.updateDownload(record)
                }
            }
        }
    }

    /// 获取当前实时下载速度（字节/秒），无活跃任务时返回 0
    public func currentDownloadSpeed() -> Int64 {
        activeTask != nil ? currentSpeedBytesPerSecond : 0
    }

    /// 更新下载进度 (由 SpiderInfoUpdater 调用，同步到队列以便 UI 读取)
    fileprivate func updateDownloadedPages(runID: UUID, gid: Int64, count: Int, speed: Int64) -> Bool {
        guard activeRunID == runID,
              let index = downloadQueue.firstIndex(where: { $0.gallery.gid == gid }) else { return false }
        downloadQueue[index].downloadedPages = count
        currentSpeedBytesPerSecond = max(0, speed)
        return true
    }

    fileprivate func isCurrentRun(_ id: UUID) -> Bool { activeRunID == id }

    fileprivate func pauseForDiskFull(runID: UUID) async -> Bool {
        guard activeRunID == runID else { return false }
        await pauseAllDownloads()
        return true
    }

    /// 设置下载监听器
    public func setListener(_ listener: DownloadListener?) {
        self.listener = listener
    }

    // MARK: - 后台任务支持

    /// 暂停当前活跃下载 (用于后台任务过期时, 保留 stateWait 以便恢复，且不立即重启队列)
    private func expireRun(_ runID: UUID) {
        guard activeRunID == runID else { return }
        pauseActiveIfNeeded()
    }

    public func pauseActiveIfNeeded() {
        isSuspendedForBackground = true
        guard let task = activeTask else { return }
        let execTask = activeExecutionTask
        activeExecutionTask = nil
        activeRunID = nil
        execTask?.cancel()
        if let spider = task.spider {
            Task { await spider.cancelAll() }
        }
        if let index = downloadQueue.firstIndex(where: { $0.gallery.gid == task.gallery.gid }) {
            downloadQueue[index].state = Self.stateWait
            try? database.updateDownloadState(gid: task.gallery.gid, state: Self.stateWait)
        }
        activeTask = nil
        currentSpeedBytesPerSecond = 0
        isRunning = false
        Task { await listener?.onDownloadPause(gid: task.gallery.gid, title: task.gallery.bestTitle) }
    }

    /// 恢复队列处理 (用于前台恢复或 BGProcessingTask 唤醒时)
    public func resumeAllWaiting() async {
        await ensureInitialQueueLoaded()
        isSuspendedForBackground = false
        guard !isRunning else { return }
        if downloadQueue.contains(where: { $0.state == Self.stateWait }) {
            processQueue()
        }
    }

    private var hasActiveOrWaitingWork: Bool {
        activeTask != nil || downloadQueue.contains(where: {
            $0.state == Self.stateWait || $0.state == Self.stateDownload
        })
    }

    /// 检查当前是否有正在执行或等待中的下载任务
    public func hasPendingWork() async -> Bool {
        await ensureInitialQueueLoaded()
        return hasActiveOrWaitingWork
    }

    /// 轮询等待后台下载队列完成；若任务被取消则立即返回
    public func waitForBackgroundCompletion() async {
        while !Task.isCancelled {
            guard hasActiveOrWaitingWork else { break }
            try? await Task.sleep(for: .milliseconds(500))
        }
    }

    // MARK: - 队列处理

    private func processQueue() {
        guard !isSuspendedForBackground else {
            isRunning = false
            return
        }
        guard activeTask == nil else { return }

        // 找到下一个等待中的任务
        guard let nextIndex = downloadQueue.firstIndex(where: { $0.state == Self.stateWait }) else {
            isRunning = false
            return
        }

        let runID = UUID()
        isRunning = true
        downloadQueue[nextIndex].state = Self.stateDownload
        activeTask = downloadQueue[nextIndex]
        activeRunID = runID

        let gid = downloadQueue[nextIndex].gallery.gid
        activeExecutionTask = Task { await executeDownload(gid: gid, runID: runID) }
    }

    private func executeDownload(gid: Int64, runID: UUID) async {
        guard activeRunID == runID,
              downloadQueue.contains(where: { $0.gallery.gid == gid && $0.state == Self.stateDownload }) else {
            return
        }

        // iOS: 申请后台执行时间，并通过 defer 保证所有退出路径均释放 bgTaskId
        #if canImport(UIKit)
        let bgTaskId = await MainActor.run {
            UIApplication.shared.beginBackgroundTask(withName: "EhGalleryDownload") {
                Task { await self.expireRun(runID) }
            }
        }
        defer {
            Task { @MainActor in
                UIApplication.shared.endBackgroundTask(bgTaskId)
            }
        }
        #endif

        guard activeRunID == runID,
              let currentStartIndex = downloadQueue.firstIndex(where: { $0.gallery.gid == gid }),
              downloadQueue[currentStartIndex].state == Self.stateDownload else {
            return
        }

        let gallery = downloadQueue[currentStartIndex].gallery
        let dir = galleryDirectory(gid: gallery.gid, title: gallery.bestTitle)

        // 通知监听器下载开始
        await listener?.onDownloadStart(gid: gallery.gid, title: gallery.bestTitle)
        guard activeRunID == runID,
              downloadQueue.contains(where: { $0.gallery.gid == gid && $0.state == Self.stateDownload }) else {
            return
        }

        // 尝试从 .ehviewer 文件读取已有的 SpiderInfo
        var spiderInfo: SpiderInfo
        if let existing = SpiderInfoFile.read(from: dir) {
            spiderInfo = existing
        } else {
            spiderInfo = SpiderInfo(
                startPage: 0,
                gid: gallery.gid,
                token: gallery.token,
                pages: gallery.pages
            )
            // 保存初始 .ehviewer 文件
            try? SpiderInfoFile.write(spiderInfo, to: dir)
        }

        // 创建 SpiderQueen
        let spider = spiderFactory?(gallery, spiderInfo, dir)
            ?? SpiderQueen(galleryInfo: gallery, spiderInfo: spiderInfo, mode: .download, downloadDir: dir)
        if let currentIndex = downloadQueue.firstIndex(where: { $0.gallery.gid == gid }) {
            downloadQueue[currentIndex].spider = spider
        }
        if activeRunID == runID, activeTask?.gallery.gid == gid {
            activeTask?.spider = spider
        }

        // 设置代理以便更新 .ehviewer 文件和进度通知
        let updater = SpiderInfoUpdater(
            manager: self, runID: runID,
            gid: gallery.gid,
            title: gallery.bestTitle,
            total: gallery.pages,
            listener: listener
        )
        await spider.setDelegate(updater)
        guard activeRunID == runID else { return }
        defer { withExtendedLifetime(updater) {} }

        // 开始下载所有页面 (现在 startDownload() 是真正的 async，会等待全部页面完成)
        await spider.startDownload()

        // 仅在当前 run 仍有效、任务仍在队列中且目录存在时更新 .ehviewer，避免删除或已重跑后旧任务覆盖目录
        let finalInfo = await spider.getSpiderInfo()
        if activeRunID == runID,
           downloadQueue.contains(where: { $0.gallery.gid == gid }),
           FileManager.default.fileExists(atPath: dir.path) {
            try? SpiderInfoFile.write(finalInfo, to: dir)
        }

        // 校验运行身份：若期间被暂停、删除、后台挂起或已被新一轮恢复任务接管，旧运行直接退出
        guard activeRunID == runID,
              let finalIndex = downloadQueue.firstIndex(where: { $0.gallery.gid == gid }),
              downloadQueue[finalIndex].state == Self.stateDownload else {
            return
        }

        // 统计下载结果 (对齐 Android DownloadManager.onFinished)
        var finishedCount = 0
        for i in 0..<gallery.pages {
            let state = await spider.getPageState(i)
            if state == SpiderQueen.stateFinish {
                finishedCount += 1
            }
        }

        // 统计期间 await 可能重入，再次核对 runID 与状态
        guard activeRunID == runID,
              let commitIndex = downloadQueue.firstIndex(where: { $0.gallery.gid == gid }),
              downloadQueue[commitIndex].state == Self.stateDownload else {
            return
        }

        // 下载完成
        let completionState = DownloadTaskLifecycle.completionState(
            finishedPages: finishedCount,
            totalPages: gallery.pages
        )
        let success = completionState == Self.stateFinish
        downloadQueue[commitIndex].state = completionState
        downloadQueue[commitIndex].downloadedPages = finishedCount
        try? database.updateDownloadState(gid: gallery.gid, state: downloadQueue[commitIndex].state)

        // 通知监听器下载完成
        await listener?.onDownloadFinish(gid: gallery.gid, title: gallery.bestTitle, success: success)

        if activeRunID == runID {
            activeTask = nil
            activeExecutionTask = nil
            activeRunID = nil
            currentSpeedBytesPerSecond = 0
        }
        processQueue()
    }

    // MARK: - 文件管理

    // MARK: - 路径统一 (Fix D-1, A-3: 全局唯一真相源，委托给 SpiderDen)

    /// 文件名清理 (移除非法字符) — 委托给 SpiderDen 保持双模块完全一致
    public nonisolated static func sanitizeFilename(_ name: String) -> String {
        SpiderDen.sanitizeFilename(name)
    }

    /// 画廊目录名 — 唯一真相源 (所有路径引用必须通过此方法)
    public nonisolated static func galleryDirectoryName(gid: Int64, title: String) -> String {
        SpiderDen.galleryDirectoryName(gid: gid, title: title)
    }

    /// 画廊下载目录 (对应 Android: gid-sanitized_title)
    public nonisolated func galleryDirectory(gid: Int64, title: String) -> URL {
        SpiderDen.getGalleryDownloadDir(gid: gid, title: title, baseDirectory: downloadDirectory)
    }

    /// 目录与标记都必须是本地实体，不能通过符号链接跨目录操作。
    public nonisolated static func verifiedDownloadInfo(in directory: URL) -> SpiderInfo? {
        let marker = directory.appendingPathComponent(SpiderInfoFile.filename)
        guard let folder = try? directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              folder.isDirectory == true, folder.isSymbolicLink == false,
              let file = try? marker.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              file.isRegularFile == true, file.isSymbolicLink == false,
              let info = SpiderInfoFile.read(from: directory),
              info.gid != 0, info.pages > 0, !info.token.isEmpty,
              (info.gid < 0) == (info.token == "offline"),
              directory.lastPathComponent.hasPrefix("\(info.gid)-") || directory.lastPathComponent == String(info.gid)
        else { return nil }
        return info
    }

    /// 本地导入作品可能是唯一副本，永远不参与冗余清理。
    public nonisolated static func verifiedDownloadGalleryGID(in directory: URL) -> Int64? {
        guard let info = verifiedDownloadInfo(in: directory), info.gid > 0 else { return nil }
        return info.gid
    }

    @discardableResult
    public nonisolated static func removeOwnedPages(in directory: URL, gid: Int64, token: String) -> Bool {
        guard let info = verifiedDownloadInfo(in: directory), info.gid == gid, info.token == token else {
            return false
        }
        let fm = FileManager.default
        do {
            let files = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [
                .isRegularFileKey, .isSymbolicLinkKey
            ])
            for file in files {
                guard let index = SpiderInfoFile.pageIndex(of: file), index < info.pages else { continue }
                guard unlink(file.path) == 0 else { return false }
            }
            guard unlink(directory.appendingPathComponent(SpiderInfoFile.filename).path) == 0 else { return false }
            // rmdir 只删除空目录，即便同时有新文件写入也不递归删除。
            _ = rmdir(directory.path)
            return true
        } catch {
            return false
        }
    }

    /// 图片文件名 (对应 Android: String.format("%08d%s", index+1, ext))
    public nonisolated func imageFilename(index: Int, ext: String = ".jpg") -> String {
        String(format: "%08d%@", index + 1, ext)
    }

    // MARK: - 下载状态真实检查 (Fix D-2, B-1)

    /// 检查画廊是否已完整下载 — 同时验证数据库状态 AND 磁盘文件存在
    public func isGalleryFullyDownloaded(gid: Int64) async -> Bool {
        await ensureInitialQueueLoaded()
        guard let task = downloadQueue.first(where: { $0.gallery.gid == gid }),
              task.state == Self.stateFinish else { return false }
        let dir = galleryDirectory(gid: gid, title: task.gallery.bestTitle)
        return FileManager.default.fileExists(atPath: dir.path)
    }

    /// 获取已下载画廊的目录路径 (由 ReaderViewModel 调用，替代硬编码路径)
    public func getDownloadedGalleryDirectory(gid: Int64) async -> URL? {
        await ensureInitialQueueLoaded()
        guard let task = downloadQueue.first(where: { $0.gallery.gid == gid }) else { return nil }
        return galleryDirectory(gid: gid, title: task.gallery.bestTitle)
    }
}

/// 下载任务生命周期中的纯状态转换。
/// 与文件、数据库和网络无关，因此可以稳定地覆盖异常退出、失败重试和
/// 完成判定，而不需要在单元测试中真正启动 Spider。
public enum DownloadTaskLifecycle: Sendable {
    /// 进程退出后不存在仍可继续工作的 Spider；下载中状态必须恢复为等待。
    public static func recoveredState(from persistedState: Int) -> Int {
        persistedState == DownloadManager.stateDownload
            ? DownloadManager.stateWait
            : persistedState
    }

    /// 用户开始同一画廊时，仅暂停或失败任务可以被恢复；等待、下载中和
    /// 已完成任务保持幂等，避免重复排队。
    public static func canResume(from state: Int) -> Bool {
        state == DownloadManager.stateNone || state == DownloadManager.stateFailed
    }

    public static func completionState(finishedPages: Int, totalPages: Int) -> Int {
        guard totalPages > 0, finishedPages == totalPages else {
            return DownloadManager.stateFailed
        }
        return DownloadManager.stateFinish
    }
}

// MARK: - DownloadTask

public struct DownloadTask: Sendable {
    public let gallery: GalleryInfo
    public var label: String?
    public var state: Int
    public var downloadedPages: Int
    public var spider: SpiderQueen?

    public init(gallery: GalleryInfo, label: String? = nil, state: Int = DownloadManager.stateWait) {
        self.gallery = gallery
        self.label = label
        self.state = state
        self.downloadedPages = 0
    }
}

// MARK: - SpiderInfo 扩展 (简化构造)

extension SpiderInfo {
    init(startPage: Int, gid: Int64, token: String, pages: Int) {
        self.init()
        self.startPage = startPage
        self.gid = gid
        self.token = token
        self.pages = pages
    }
}

// MARK: - SpiderInfoUpdater (用于下载时更新 .ehviewer 文件)

actor SpiderInfoUpdater: SpiderDelegate {
    private weak var manager: DownloadManager?
    private let runID: UUID
    private let gid: Int64
    private let title: String
    private let totalPages: Int
    private weak var listener: DownloadListener?

    private var downloadedCount = 0
    private var startTime: Date = Date()
    private var lastNotifyTime: Date = .distantPast
    private let notifyInterval: TimeInterval = 1.0 // 每秒最多通知一次

    init(manager: DownloadManager, runID: UUID, gid: Int64, title: String, total: Int, listener: DownloadListener?) {
        self.manager = manager
        self.runID = runID
        self.gid = gid
        self.title = title
        self.totalPages = total
        self.listener = listener
        self.startTime = Date()
    }

    func onPageLoaded(index: Int, imageUrl: String) async {
        downloadedCount += 1

        // 计算速度 (字节/秒，这里简化为页数/秒 * 估计大小)
        let elapsed = Date().timeIntervalSince(startTime)
        let pagesPerSecond = elapsed > 0 ? Double(downloadedCount) / elapsed : 0
        let estimatedBytesPerPage: Int64 = 500_000 // 估计每页 500KB
        let speed = Int64(pagesPerSecond * Double(estimatedBytesPerPage))

        // 同步更新 DownloadManager 队列中的进度与实时速度 (便于 UI 读取)
        guard await manager?.updateDownloadedPages(runID: runID, gid: gid, count: downloadedCount, speed: speed) == true else { return }

        // 节流通知
        let now = Date()
        if now.timeIntervalSince(lastNotifyTime) >= notifyInterval {
            lastNotifyTime = now
            await listener?.onDownloadProgress(
                gid: gid,
                title: title,
                downloaded: downloadedCount,
                total: totalPages,
                speed: speed
            )
        }
    }

    func onPageFailed(index: Int, error: Error) async {
        print("[SpiderInfoUpdater] Page \(index) failed: \(error)")
    }

    func onImageLimitReached() async {
        print("[SpiderInfoUpdater] Image limit (509) reached")
        guard await manager?.isCurrentRun(runID) == true else { return }
        await listener?.on509Error()
    }

    func onDiskFull() async {
        print("[SpiderInfoUpdater] ⚠️ 磁盘空间不足，暂停所有下载")
        guard await manager?.pauseForDiskFull(runID: runID) == true else { return }
        await listener?.onDiskFull()
    }

    func onDownloadProgress(downloaded: Int, total: Int) async {
        downloadedCount = downloaded
    }
}

// MARK: - DownloadListener (下载事件监听器)

public protocol DownloadListener: AnyObject, Sendable {
    /// 下载开始
    func onDownloadStart(gid: Int64, title: String) async

    /// 下载进度更新
    func onDownloadProgress(gid: Int64, title: String, downloaded: Int, total: Int, speed: Int64) async

    /// 下载完成
    func onDownloadFinish(gid: Int64, title: String, success: Bool) async

    /// 下载被用户或系统暂停
    func onDownloadPause(gid: Int64, title: String) async

    /// 509错误
    func on509Error() async

    /// 磁盘空间不足
    func onDiskFull() async
}

public extension DownloadListener {
    func onDownloadPause(gid: Int64, title: String) async {}
}
