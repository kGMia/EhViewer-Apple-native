import Foundation
import EhModels
import EhSettings
import EhParser

// MARK: - SpiderQueen (对应 Android SpiderQueen.java)
// 画廊图片加载引擎核心，使用 Swift Actor 保证线程安全
// 原始 Android 版本使用 AsyncTask + Thread 池，此处使用 structured concurrency

public actor SpiderQueen {

    // MARK: - 状态常量 (与 Android 保持一致)

    public static let stateNone    = 0
    public static let stateLoading = 1
    public static let stateFinish  = 2
    public static let stateFailed  = 3

    public enum Mode: Sendable {
        case read      // 阅读模式 (顺序预加载)
        case download  // 下载模式 (全量下载)
    }

    // MARK: - 属性

    public let galleryInfo: GalleryInfo
    public private(set) var spiderInfo: SpiderInfo
    private var mode: Mode
    private var pageStates: [Int]       // 每页的加载状态
    private var imageUrls: [String?]    // 每页的图片 URL
    private var showKey: String?        // showpage API 的 showKey
    private var skipHathKeys: [Int: String] = [:] // 每页的 nl 换源 key
    private var inFlightDetailPages: [Int: Task<Void, Error>] = [:] // 合并并发 pToken 拉取
    private var activeTasks: [Int: Task<Void, Never>] = [:]
    private var activeDownloadTask: Task<Void, Never>?
    private var isDownloadCancelled = false
    /// 测试注入钩子：替代网络页面下载，用于确定性验证批量取消行为
    private let customPageLoader: (@Sendable (Int) async throws -> String)?

    /// 并发下载数 — 从 AppSettings 读取用户设置 (对齐 Android SpiderQueen.mWorkerPool 大小)
    private var maxConcurrent: Int {
        AppSettings.shared.multiThreadDownload
    }

    /// 共享 URLSession — 超时从 AppSettings 读取 (对齐 Android okhttp timeouts)
    private let sharedSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.httpCookieStorage = .shared
        let timeout = TimeInterval(AppSettings.shared.downloadTimeout)
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout * 4
        // 一个长寿命会话复用 HTTP/2/TLS 连接；每台主机的连接上限
        // 与全局图片限流器一致，避免 URLSession 内再排一层无界队列。
        config.httpMaximumConnectionsPerHost = 8
        config.waitsForConnectivity = true
        // 原图会立即落盘到 SpiderDen，不再存一份 URLCache 副本，
        // 可显著降低连续下载时的磁盘写入与缓存污染。
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()

    /// 在全局速率限制下发起网络请求 — 防止跨实例并发失控 (V-09)
    /// 所有 SpiderQueen 实例共享同一个 EhRateLimiter，全局最多 5 个并发图片请求
    private func rateLimitedData(for request: URLRequest) async throws -> (Data, URLResponse) {
        await EhRateLimiter.shared.acquireImageSlot()
        do {
            let result = try await sharedSession.data(for: request)
            await EhRateLimiter.shared.releaseImageSlot()
            return result
        } catch {
            await EhRateLimiter.shared.releaseImageSlot()
            throw error
        }
    }

    /// 图片存储管理器 (对应 Android SpiderDen)
    private let spiderDen: SpiderDen

    /// 回调通知
    public weak var delegate: SpiderDelegate?

    // MARK: - 生命周期

    public init(
        galleryInfo: GalleryInfo,
        spiderInfo: SpiderInfo,
        mode: Mode = .read,
        downloadDir: URL? = nil,
        customPageLoader: (@Sendable (Int) async throws -> String)? = nil
    ) {
        self.galleryInfo = galleryInfo
        self.spiderInfo = spiderInfo
        self.mode = mode
        self.spiderDen = SpiderDen(galleryInfo: galleryInfo, downloadDir: downloadDir, mode: mode == .download ? .download : .read)
        self.customPageLoader = customPageLoader

        let pageCount = galleryInfo.pages
        self.pageStates = Array(repeating: Self.stateNone, count: pageCount)
        self.imageUrls = Array(repeating: nil, count: pageCount)

    }

    // MARK: - 公共接口

    /// 请求加载指定页面 (对应 Android request)
    public func request(index: Int, force: Bool = false) {
        guard index >= 0 && index < pageStates.count else { return }

        if !force && (pageStates[index] == Self.stateLoading || pageStates[index] == Self.stateFinish) {
            return
        }

        pageStates[index] = Self.stateLoading

        // 取消旧任务
        activeTasks[index]?.cancel()

        // 启动新任务
        let task = Task { [weak self] in
            guard let self = self else { return }
            await self.loadPage(index: index)
        }
        activeTasks[index] = task
    }

    /// 批量预加载 (对应 Android preloadPages)
    public func preload(around index: Int, range: Int = 5) {
        let start = max(0, index - 1)
        let end = min(pageStates.count, index + range)

        for i in start..<end {
            request(index: i)
        }
    }

    /// 开始下载模式 (对应 Android setMode(MODE_DOWNLOAD))
    /// 首轮先为所有未完成页面执行一次首次下载，失败页延后至后续重试轮次，
    /// 避免少数超时页在并发槽位内原地退避睡眠，阻塞后续页面的首次下载。
    public func startDownload() async {
        guard !Task.isCancelled else { return }
        mode = .download
        isDownloadCancelled = false
        await spiderDen.setMode(.download)
        guard !Task.isCancelled, !isDownloadCancelled else { return }

        activeDownloadTask?.cancel()
        let task = Task { [weak self] in
            guard let self else { return }
            await self.runBatchDownload()
        }
        activeDownloadTask = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        if activeDownloadTask == task {
            activeDownloadTask = nil
        }
    }

    private func runBatchDownload() async {
        var pendingPages = pageStates.indices.filter { pageStates[$0] != Self.stateFinish }
        guard !pendingPages.isEmpty else { return }

        let maxRetries = 5
        var lastErrors: [Int: Error] = [:]

        for attempt in 0..<maxRetries {
            guard !pendingPages.isEmpty, !isDownloadCancelled, !Task.isCancelled else { break }

            if attempt > 0 {
                showKey = nil
                let userDelay = max(450, AppSettings.shared.downloadDelay)
                let jitterMs = UInt64.random(in: 0...250)
                let delay = (UInt64(userDelay) * UInt64(pow(2.0, Double(min(attempt - 1, 3)))) + jitterMs) * 1_000_000
                try? await Task.sleep(nanoseconds: delay)
                guard !isDownloadCancelled, !Task.isCancelled else { break }
            }

            let passPages = pendingPages
            let concurrency = max(1, maxConcurrent)
            let useReloadKey = attempt > 0
            let summary = await withTaskGroup(of: PageAttemptOutcome.self, returning: PassSummary.self) { group in
                var inFlight = 0
                var cursor = 0
                var failedInPass: [Int] = []
                var passErrors: [Int: Error] = [:]
                var stopDownload = false

                func consume(_ outcome: PageAttemptOutcome) {
                    switch outcome {
                    case .finished:
                        break
                    case .cancelled:
                        stopDownload = true
                    case .stopAll:
                        stopDownload = true
                    case .failed(let pageIndex, let error):
                        passErrors[pageIndex] = error
                        failedInPass.append(pageIndex)
                    }
                }

                while cursor < passPages.count && !stopDownload && !isDownloadCancelled && !Task.isCancelled {
                    if inFlight < concurrency {
                        let pageIndex = passPages[cursor]
                        pageStates[pageIndex] = Self.stateLoading
                        group.addTask { [weak self] in
                            guard let self else { return .cancelled }
                            return await self.loadPageOnce(index: pageIndex, preferReloadKey: useReloadKey)
                        }
                        inFlight += 1
                        cursor += 1
                    } else if let outcome = await group.next() {
                        inFlight -= 1
                        consume(outcome)
                        if stopDownload || isDownloadCancelled || Task.isCancelled {
                            group.cancelAll()
                        }
                    }
                }

                if stopDownload || isDownloadCancelled || Task.isCancelled {
                    group.cancelAll()
                }
                while let outcome = await group.next() {
                    consume(outcome)
                }

                return PassSummary(
                    failedPages: failedInPass,
                    errors: passErrors,
                    stopDownload: stopDownload || isDownloadCancelled || Task.isCancelled
                )
            }

            for (pageIndex, error) in summary.errors {
                lastErrors[pageIndex] = error
            }
            if summary.stopDownload || isDownloadCancelled || Task.isCancelled {
                break
            }
            pendingPages = summary.failedPages
        }

        if isDownloadCancelled || Task.isCancelled {
            for pageIndex in pageStates.indices where pageStates[pageIndex] == Self.stateLoading {
                pageStates[pageIndex] = Self.stateNone
            }
            return
        }

        for pageIndex in pendingPages where pageStates[pageIndex] != Self.stateFinish {
            pageStates[pageIndex] = Self.stateFailed
            await delegate?.onPageFailed(index: pageIndex, error: lastErrors[pageIndex] ?? SpiderError.networkError)
            activeTasks.removeValue(forKey: pageIndex)
        }
    }

    private struct PassSummary: Sendable {
        let failedPages: [Int]
        let errors: [Int: Error]
        let stopDownload: Bool
    }

    /// 获取页面状态
    public func getPageState(_ index: Int) -> Int {
        guard index >= 0 && index < pageStates.count else { return Self.stateNone }
        return pageStates[index]
    }

    /// 获取页面图片 URL (远程或本地)
    public func getImageUrl(_ index: Int) -> String? {
        guard index >= 0 && index < imageUrls.count else { return nil }
        return imageUrls[index]
    }

    /// 获取本地图片文件 URL (用于显示已下载的图片)
    public func getLocalImageUrl(_ index: Int) async -> URL? {
        return await spiderDen.getImageFileURL(index: index)
    }

    /// 读取图片数据 (从缓存或下载目录)
    public func getImageData(_ index: Int) async -> Data? {
        return await spiderDen.read(index: index)
    }

    /// 取消所有任务（包含阅读单页任务、批量下载任务以及并发详情分页拉取任务）
    public func cancelAll() {
        isDownloadCancelled = true
        activeDownloadTask?.cancel()
        activeDownloadTask = nil
        for (_, task) in activeTasks {
            task.cancel()
        }
        activeTasks.removeAll()
        for (_, task) in inFlightDetailPages {
            task.cancel()
        }
        inFlightDetailPages.removeAll()
    }

    /// 设置回调代理
    public func setDelegate(_ delegate: SpiderDelegate?) {
        self.delegate = delegate
    }

    /// 获取当前 SpiderInfo (包含已更新的 pTokenMap)
    public func getSpiderInfo() -> SpiderInfo {
        return spiderInfo
    }

    /// 更新 pToken (用于外部添加)
    public func updatePToken(index: Int, token: String) {
        spiderInfo.pTokenMap[index] = token
    }

    // MARK: - 核心加载管线 (对应 Android SpiderQueen.run)

    private enum PageAttemptOutcome: Sendable {
        case finished
        case cancelled
        case stopAll
        case failed(Int, Error)
    }

    /// 执行单次页面加载尝试（不原地退避等待），便于批量下载调度在首轮优先完成所有可达页面。
    private func loadPageOnce(index: Int, preferReloadKey: Bool = false) async -> PageAttemptOutcome {
        do {
            if isDownloadCancelled { throw CancellationError() }
            try Task.checkCancellation()
            if let customPageLoader {
                let loadedURL = try await customPageLoader(index)
                if isDownloadCancelled { throw CancellationError() }
                try Task.checkCancellation()
                imageUrls[index] = loadedURL
                pageStates[index] = Self.stateFinish
                await delegate?.onPageLoaded(index: index, imageUrl: loadedURL)
                activeTasks.removeValue(forKey: index)
                return .finished
            }
            // 0. 检查是否已在缓存/下载目录中 (快速路径：续传不重复下载)
            if await spiderDen.contain(index: index) {
                pageStates[index] = Self.stateFinish
                if let fileUrl = await spiderDen.getImageFileURL(index: index) {
                    imageUrls[index] = fileUrl.absoluteString
                    await delegate?.onPageLoaded(index: index, imageUrl: fileUrl.absoluteString)
                }
                activeTasks.removeValue(forKey: index)
                return .finished
            }

            // 1. 获取 pToken（并发合并同分页请求）
            let pToken = try await getPToken(for: index)

            // 2. 获取图片 URL（重试轮次携带 nl 换源切换健康 H@H 节点）
            let imageUrl: String
            let originImageUrl: String?
            let nlKey = preferReloadKey ? skipHathKeys[index] : nil
            if showKey == nil || (nlKey != nil && !nlKey!.isEmpty) {
                let result = try await fetchPageHtml(gid: galleryInfo.gid, index: index, pToken: pToken, reloadKey: nlKey)
                if let newShowKey = result.showKey, !newShowKey.isEmpty {
                    showKey = newShowKey
                }
                if let newNL = result.skipHathKey, !newNL.isEmpty {
                    skipHathKeys[index] = newNL
                }
                imageUrl = result.imageUrl
                originImageUrl = result.originImageUrl
            } else {
                let currentShowKey = showKey ?? ""
                let result = try await fetchPageApi(
                    gid: galleryInfo.gid,
                    index: index,
                    pToken: pToken,
                    showKey: currentShowKey
                )
                if let newShowKey = result.showKey, !newShowKey.isEmpty {
                    showKey = newShowKey
                }
                if let newNL = result.skipHathKey, !newNL.isEmpty {
                    skipHathKeys[index] = newNL
                }
                imageUrl = result.imageUrl
                originImageUrl = result.originImageUrl
            }

            // 2.5 如果用户启用了"下载原始图片"且有原图 URL，优先使用
            try Task.checkCancellation()
            let original = AppSettings.shared.downloadOriginImage ? originImageUrl.flatMap { $0.isEmpty ? nil : $0 } : nil
            let finalImageUrl = original ?? imageUrl

            // 3. URL 有效性
            guard !finalImageUrl.isEmpty else {
                throw SpiderError.emptyImageUrl
            }

            // 4. 509 检测
            if finalImageUrl.contains("509.gif") || finalImageUrl.contains("509s.gif") {
                pageStates[index] = Self.stateFailed
                await delegate?.onImageLimitReached()
                activeTasks.removeValue(forKey: index)
                return .stopAll
            }

            // 5. 下载图片并存储
            try await downloadAndStore(imageUrl: finalImageUrl, index: index, original: original != nil)
            try Task.checkCancellation()

            // 6. 保存结果
            imageUrls[index] = finalImageUrl
            pageStates[index] = Self.stateFinish
            await delegate?.onPageLoaded(index: index, imageUrl: finalImageUrl)
            activeTasks.removeValue(forKey: index)
            return .finished
        } catch is CancellationError {
            pageStates[index] = Self.stateNone
            activeTasks.removeValue(forKey: index)
            return .cancelled
        } catch SpiderError.diskFull {
            pageStates[index] = Self.stateFailed
            activeTasks.removeValue(forKey: index)
            return .stopAll
        } catch {
            return .failed(index, error)
        }
    }

    /// 加载单页图片 (阅读模式单页按需加载，最多重试 5 次)
    private func loadPage(index: Int) async {
        let maxRetries = 5
        var lastError: Error?

        for attempt in 0..<maxRetries {
            switch await loadPageOnce(index: index, preferReloadKey: attempt > 0) {
            case .finished, .cancelled, .stopAll:
                return
            case .failed(_, let error):
                lastError = error
                if attempt > 0 { showKey = nil }
                if attempt < maxRetries - 1 {
                    let userDelay = max(450, AppSettings.shared.downloadDelay)
                    let jitterMs = UInt64.random(in: 0...250)
                    let delay = (UInt64(userDelay) * UInt64(pow(2.0, Double(min(attempt, 3)))) + jitterMs) * 1_000_000
                    try? await Task.sleep(nanoseconds: delay)
                }
            }
        }

        pageStates[index] = Self.stateFailed
        await delegate?.onPageFailed(index: index, error: lastError ?? SpiderError.networkError)
        activeTasks.removeValue(forKey: index)
    }

    /// 下载图片并存储到 SpiderDen (对齐 Android: 共享 session 保持 cookies)
    private func downloadAndStore(imageUrl: String, index: Int, original: Bool) async throws {
        guard let url = URL(string: imageUrl) else {
            throw SpiderError.invalidUrl
        }

        // 使用带 cookies 的 session 下载图片
        var request = URLRequest(url: url)
        request.timeoutInterval = TimeInterval(AppSettings.shared.downloadTimeout)
        let (data, response) = try await rateLimitedData(for: request)

        guard let httpResponse = response as? HTTPURLResponse,
              httpResponse.statusCode == 200 else {
            throw SpiderError.networkError
        }

        // 检查数据有效性 (反劫持检测 - 纯文本响应)
        if data.count < 1000 {
            // 检查是否为纯文本（可能被劫持）
            if let text = String(data: data, encoding: .utf8),
               text.contains("<html") || text.contains("<!DOCTYPE") {
                throw SpiderError.antiHijackDetected
            }
        }

        // 从 URL 或 Content-Type 获取扩展名
        let ext = getImageExtension(from: imageUrl, response: httpResponse)

        // 存储到 SpiderDen（先检查磁盘空间）
        if !SpiderDen.hasSufficientDiskSpace(bytes: Int64(data.count) + 10 * 1024 * 1024) {
            // 磁盘满: 通知代理暂停所有下载，不再重试当前页
            await delegate?.onDiskFull()
            throw SpiderError.diskFull
        }

        try Task.checkCancellation()
        let success = await spiderDen.write(data: data, index: index, extension: ext, original: original)
        if !success {
            throw SpiderError.storageFailed
        }
    }

    /// 获取图片扩展名
    private func getImageExtension(from url: String, response: HTTPURLResponse) -> String {
        // 从 URL 提取
        if let urlObj = URL(string: url) {
            let ext = urlObj.pathExtension.lowercased()
            if !ext.isEmpty && SpiderDen.supportedExtensions.contains(".\(ext)") {
                return ".\(ext)"
            }
        }

        // 从 Content-Type 推断
        if let contentType = response.value(forHTTPHeaderField: "Content-Type") {
            if contentType.contains("jpeg") || contentType.contains("jpg") {
                return ".jpg"
            } else if contentType.contains("png") {
                return ".png"
            } else if contentType.contains("gif") {
                return ".gif"
            } else if contentType.contains("webp") {
                return ".webp"
            }
        }

        return ".jpg" // 默认
    }

    // MARK: - pToken 管理

    /// 获取指定页面的 pToken（合并同 20 页详情分页的并发请求，避免多线程重复拉取）
    private func getPToken(for index: Int) async throws -> String {
        if let token = spiderInfo.pTokenMap[index] {
            return token
        }

        let detailPage = index / 20
        if let existingTask = inFlightDetailPages[detailPage] {
            try await existingTask.value
            if let token = spiderInfo.pTokenMap[index] {
                return token
            }
        }

        let task = Task<Void, Error> {
            let site = AppSettings.shared.gallerySite
            let siteUrl = EhURL.host(for: site)
            let urlStr = "\(siteUrl)g/\(self.galleryInfo.gid)/\(self.galleryInfo.token)/\(detailPage > 0 ? "?p=\(detailPage)" : "")"
            guard let url = URL(string: urlStr) else {
                throw SpiderError.invalidUrl
            }

            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.setValue("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36", forHTTPHeaderField: "User-Agent")
            request.setValue(EhURL.referer(for: site), forHTTPHeaderField: "Referer")
            request.timeoutInterval = TimeInterval(AppSettings.shared.downloadTimeout)

            let (data, _) = try await self.rateLimitedData(for: request)
            let html = String(data: data, encoding: .utf8) ?? ""

            let pattern = try! NSRegularExpression(pattern: #"/s/([0-9a-f]+)/\d+-(\d+)"#)
            let matches = pattern.matches(in: html, range: NSRange(html.startIndex..., in: html))
            for m in matches {
                guard let ptRange = Range(m.range(at: 1), in: html),
                      let pnRange = Range(m.range(at: 2), in: html) else { continue }
                let pt = String(html[ptRange])
                let pn = Int(html[pnRange]) ?? 0
                self.updatePToken(index: pn - 1, token: pt)
            }
        }
        inFlightDetailPages[detailPage] = task
        defer { inFlightDetailPages.removeValue(forKey: detailPage) }
        try await task.value

        if let token = spiderInfo.pTokenMap[index] {
            return token
        }
        throw SpiderError.pTokenNotFound
    }

    // MARK: - 网络请求

    /// 通过 GET 获取页面 HTML（首次获取 showKey，或重试时携带 nl 换源）
    private func fetchPageHtml(gid: Int64, index: Int, pToken: String, reloadKey: String? = nil) async throws -> PageResult {
        let site = AppSettings.shared.gallerySite
        let baseUrlString = EhURL.pageUrl(gid: gid, index: index, pToken: pToken, site: site)
        let urlString: String
        if let reloadKey, !reloadKey.isEmpty,
           let encoded = reloadKey.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            urlString = "\(baseUrlString)?nl=\(encoded)"
        } else {
            urlString = baseUrlString
        }
        guard let url = URL(string: urlString) else {
            throw SpiderError.invalidUrl
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(EhURL.referer(for: site), forHTTPHeaderField: "Referer")
        request.setValue("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = TimeInterval(AppSettings.shared.downloadTimeout)

        let (data, response) = try await rateLimitedData(for: request)

        guard let httpResponse = response as? HTTPURLResponse,
              httpResponse.statusCode == 200 else {
            throw SpiderError.networkError
        }

        guard let html = String(data: data, encoding: .utf8) else {
            throw SpiderError.invalidResponseData
        }

        let result = try GalleryPageParser.parse(html)
        return PageResult(
            imageUrl: result.imageUrl,
            showKey: result.showKey,
            skipHathKey: result.skipHathKey,
            originImageUrl: result.originImageUrl
        )
    }

    /// 通过 POST API 获取图片 URL (showpage)
    private func fetchPageApi(gid: Int64, index: Int, pToken: String, showKey: String) async throws -> PageResult {
        let site = AppSettings.shared.gallerySite
        guard let url = URL(string: EhURL.apiUrl(for: site)) else {
            throw SpiderError.invalidUrl
        }

        let jsonBody: [String: Any] = [
            "method": "showpage",
            "gid": gid,
            "page": index + 1,   // 服务端 1-based
            "imgkey": pToken,
            "showkey": showKey
        ]

        let jsonData = try JSONSerialization.data(withJSONObject: jsonBody)

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(EhURL.referer(for: site), forHTTPHeaderField: "Referer")
        request.setValue(EhURL.origin(for: site), forHTTPHeaderField: "Origin")
        request.httpBody = jsonData
        request.timeoutInterval = TimeInterval(AppSettings.shared.downloadTimeout)

        let (data, response) = try await rateLimitedData(for: request)

        guard let httpResponse = response as? HTTPURLResponse,
              httpResponse.statusCode == 200 else {
            throw SpiderError.networkError
        }

        let result = try GalleryPageApiParser.parse(data)
        return PageResult(
            imageUrl: result.imageUrl,
            showKey: result.showKey,
            skipHathKey: result.skipHathKey,
            originImageUrl: result.originImageUrl
        )
    }

    private struct PageResult {
        var imageUrl: String
        var showKey: String?
        var skipHathKey: String?
        var originImageUrl: String?
    }
}

// MARK: - SpiderDelegate

public protocol SpiderDelegate: AnyObject, Sendable {
    func onPageLoaded(index: Int, imageUrl: String) async
    func onPageFailed(index: Int, error: Error) async
    func onImageLimitReached() async
    func onDownloadProgress(downloaded: Int, total: Int) async
    func onDiskFull() async
}

// MARK: - 错误

public enum SpiderError: LocalizedError, Sendable {
    case pTokenNotFound
    case emptyImageUrl
    case imageLimitReached
    case antiHijackDetected
    case invalidUrl
    case networkError
    case invalidResponseData
    case notImplemented
    case storageFailed
    case diskFull

    public var errorDescription: String? {
        switch self {
        case .pTokenNotFound: return "pToken not found"
        case .emptyImageUrl: return "Empty image URL"
        case .imageLimitReached: return "509 Image limit reached"
        case .antiHijackDetected: return "Anti-hijack: pure text response"
        case .invalidUrl: return "Invalid URL"
        case .networkError: return "Network request failed"
        case .invalidResponseData: return "Invalid response data"
        case .notImplemented: return "Not implemented"
        case .storageFailed: return "Failed to save image to disk"
        case .diskFull: return AppLocalization.localized("磁盘空间不足，无法保存图片")
        }
    }
}
