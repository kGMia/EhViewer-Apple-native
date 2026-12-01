//
//  GalleryDetailViewModel.swift
//  ehviewer apple
//
//  画廊详情视图模型
//

import SwiftUI
import EhModels
import EhDownload
import EhAPI
import EhSettings
import EhDatabase

// MARK: - ViewModel

@MainActor
/// 阅读器启动参数 — 使用 item: 绑定确保每次打开阅读器都创建全新视图
struct ReaderLaunchItem: Identifiable {
    let id = UUID()  // 每次启动生成新 ID，保证 SwiftUI 创建新视图
    let gid: Int64
    let token: String
    let pages: Int
    let previewSet: PreviewSet?
    let initialPage: Int?
}

@MainActor @Observable
class GalleryDetailViewModel {
    var isLoading = false
    var errorMessage: String?
    var tagErrorMessage: String?
    var detail: GalleryDetail?
    var isFavorited = false
    var downloadState: Int = DownloadManager.stateInvalid
    /// 阅读器启动项 — 非 nil 时弹出阅读器 (item: 绑定确保视图完全重建)
    var readerLaunchItem: ReaderLaunchItem? = nil
    var displayRating: Float?
    var isLoadingComments = false
    /// Perf P0-5: 一次性读取阅读进度，避免 body 中读 UserDefaults
    var hasReadingProgress = false
    /// Perf P0-4: 预处理后的评论 (HTML 已剥离，避免 body 中执行 regex)
    var processedComments: [ProcessedComment] = []
    /// 当前站点“我的标签”，用于详情页的低对比度主题色提示。
    var myTagNames: Set<String> = []
    /// 正在提交的标签。Set 同时防止重复点击造成相互抵消的请求。
    var updatingTags: Set<String> = []
    var isUpdatingTags: Bool { !updatingTags.isEmpty }
    /// Fix F3-4: 下载状态轮询任务
    @ObservationIgnored
    var downloadPollingTask: Task<Void, Never>?
    /// 每次详情加载的唯一代次。页面切换会使旧请求失去写入资格，即使底层
    /// URLSession 或解析阶段没有及时响应取消也不会污染新页面。
    @ObservationIgnored
    private var detailLoadGeneration = UUID()

    private static var cachedMyTagSite: EhSite?
    private static var cachedMyTagNames: Set<String> = []
    private static var cachedMyTagDate: Date?

    // MARK: - Processed Comment (Perf P0-4)

    /// 预处理后的评论结构体 — 在 loadDetail 成功后后台计算
    nonisolated struct ProcessedComment: Identifiable, Sendable {
        let id: Int64
        let user: String
        let time: Date
        let score: Int
        let attributedBody: AttributedString
    }

    /// 预编译正则 (避免每次调用都重新编译)
    private static let htmlTagRegex: NSRegularExpression? = {
        try? NSRegularExpression(pattern: "<[^>]+>", options: [])
    }()

    /// 从 HTML 中剥离标签 — 使用预编译正则
    private static func stripHTML(_ html: String) -> String {
        guard let regex = htmlTagRegex else {
            return html.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        }
        let range = NSRange(html.startIndex..., in: html)
        return regex.stringByReplacingMatches(in: html, options: [], range: range, withTemplate: "")
    }

    // 从 GalleryDetail 导出的便捷属性
    var tags: [GalleryTagGroup] { detail?.tags ?? [] }
    var previewSet: PreviewSet? { detail?.previewSet }
    var previewPages: Int { detail?.previewPages ?? 0 }
    var comments: [GalleryComment] { detail?.comments.comments ?? [] }
    var hasMoreComments: Bool { detail?.comments.hasMore ?? false }
    var totalCommentsText: String {
        let count = comments.count
        if hasMoreComments {
            return "\(count)+"
        }
        return "\(count)"
    }
    var language: String? { detail?.language }
    var size: String? { detail?.size }
    var favoriteCount: Int { detail?.favoriteCount ?? 0 }
    var canRate: Bool { detail?.apiUid ?? -1 > 0 && !(detail?.apiKey.isEmpty ?? true) }

    deinit {
        downloadPollingTask?.cancel()
    }

    /// 重置所有状态，准备加载新画廊 (修复 SwiftUI 视图复用导致显示旧数据的问题)
    func reset() {
        detailLoadGeneration = UUID()
        downloadPollingTask?.cancel()
        downloadPollingTask = nil
        isLoading = false
        errorMessage = nil
        tagErrorMessage = nil
        detail = nil
        isFavorited = false
        downloadState = DownloadManager.stateInvalid
        readerLaunchItem = nil
        displayRating = nil
        isLoadingComments = false
        hasReadingProgress = false
        processedComments = []
        myTagNames = []
        updatingTags = []
    }

    func loadMyTags() async {
        let site = AppSettings.shared.gallerySite
        if Self.cachedMyTagSite == site,
           let cachedDate = Self.cachedMyTagDate,
           Date().timeIntervalSince(cachedDate) < 600 {
            myTagNames = Self.cachedMyTagNames
            return
        }

        do {
            let list = try await EhAPI.shared.getWatchedList(url: EhURL.myTagsUrl(for: site))
            let names = Set(list.userTags.compactMap { Self.canonicalTag($0.tagName) })
            // Do not cache an empty parse. It can mean an expired session or a
            // server markup change, and caching it made highlighting appear
            // permanently broken for the remainder of the session.
            if !names.isEmpty {
                Self.cachedMyTagSite = site
                Self.cachedMyTagNames = names
                Self.cachedMyTagDate = Date()
            }
            myTagNames = names
        } catch {
            // 标签高亮是辅助信息；请求失败不应覆盖详情加载错误或阻断页面。
            myTagNames = []
        }
    }

    func isMyTag(_ fullTag: String) -> Bool {
        guard let normalized = Self.canonicalTag(fullTag) else { return false }
        if myTagNames.contains(normalized) { return true }
        let tagOnly = normalized.split(separator: ":", maxSplits: 1).last.map(String.init) ?? normalized
        return myTagNames.contains(tagOnly)
    }

    func tagVoteStatus(_ fullTag: String) -> GalleryTagVoteStatus {
        let components = fullTag.split(separator: ":", maxSplits: 1)
        guard components.count == 2 else { return .none }
        let namespace = String(components[0])
        let tag = String(components[1])
        guard let group = tags.first(where: {
            $0.groupName.localizedCaseInsensitiveCompare(namespace) == .orderedSame
        }) else {
            return .none
        }

        if let metadata = group.metadata[tag] {
            return metadata.vote
        }
        return group.metadata.first(where: {
            $0.key.localizedCaseInsensitiveCompare(tag) == .orderedSame
        })?.value.vote ?? .none
    }

    func isUpdatingTag(_ fullTag: String) -> Bool {
        updatingTags.contains(fullTag.lowercased())
    }

    /// My Tags may expose either a full namespace (`female:tag`) or the search
    /// prefix form (`f:"tag$"`). Convert both into the same representation as
    /// GalleryDetailParser before comparing them.
    static func canonicalTag(_ rawTag: String) -> String? {
        var value = rawTag
            .replacingOccurrences(of: "\u{00a0}", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !value.isEmpty else { return nil }

        let prefixNamespaces = [
            "a": "artist", "cos": "cosplayer", "c": "character",
            "f": "female", "g": "group", "l": "language",
            "m": "male", "x": "mixed", "o": "other",
            "p": "parody", "r": "reclass", "n": "rows"
        ]

        let components = value.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        if components.count == 2 {
            let rawNamespace = String(components[0]).trimmingCharacters(in: .whitespaces)
            let namespace = prefixNamespaces[rawNamespace] ?? rawNamespace
            value = String(components[1])
            value = cleanTagName(value)
            guard !namespace.isEmpty, !value.isEmpty else { return nil }
            return "\(namespace):\(value)"
        }

        value = cleanTagName(value)
        return value.isEmpty ? nil : value
    }

    private static func cleanTagName(_ rawValue: String) -> String {
        var value = rawValue
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        if value.hasSuffix("$") { value.removeLast() }
        value = value.trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
        return value
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    func loadDetail(gid: Int64, token: String) async {
        guard !isLoading else { return }
        let generation = UUID()
        detailLoadGeneration = generation
        let performanceInterval = PerformanceDiagnostics.begin("GalleryDetailLoad")
        defer { performanceInterval.end() }

        isLoading = true
        errorMessage = nil

        // 1) 先查内存缓存 (对标 Android: EhApplication.getGalleryDetailCache().get(gid))
        if let cached = GalleryCache.shared.getDetail(gid: gid) {
            self.detail = cached
            self.isFavorited = cached.isFavorited
            self.displayRating = cached.info.rating
            self.isLoading = false
            checkReadingProgress(gid: gid)
            // Publish the cached page before touching download persistence,
            // local favorite lookup, or compiling the comment-link parser.
            async let dlState = DownloadManager.shared.getTaskState(gid: gid)
            async let hasLocalFav: Bool = Task.detached(priority: .userInitiated) {
                (try? EhDatabase.shared.containsLocalFavorite(gid: gid)) ?? false
            }.value
            async let comments: Void = preprocessComments(cached.comments.comments)
            let (resolvedDownloadState, resolvedLocalFavorite, _) = await (dlState, hasLocalFav, comments)
            guard isCurrentDetailLoad(generation) else { return }
            self.isFavorited = cached.isFavorited || resolvedLocalFavorite
            self.downloadState = resolvedDownloadState
            startDownloadPollingIfNeeded(gid: gid)
            debugLog("Loaded from cache - Comments: \(cached.comments.comments.count), HasMore: \(cached.comments.hasMore)")
            return
        }

        do {
            let site = GalleryActionService.siteBaseURL
            let urlStr = "\(site)g/\(gid)/\(token)/"
            debugLog("Fetching detail from: \(urlStr)")
            let result = try await EhAPI.shared.getGalleryDetail(url: urlStr)
            try Task.checkCancellation()
            guard isCurrentDetailLoad(generation) else { return }

            // 2) 存入缓存 (对标 Android: EhApplication.getGalleryDetailCache().put(result.gid, result))
            GalleryCache.shared.putDetail(result)

            // Make the detail visible immediately. Download state, local
            // favorite lookup and comment transformation are secondary.
            self.detail = result
            self.isFavorited = result.isFavorited
            self.displayRating = result.info.rating
            self.isLoading = false
            checkReadingProgress(gid: gid)

            // 下载状态与本地收藏互不依赖，并行查询以缩短详情首屏等待时间。
            async let dlState = DownloadManager.shared.getTaskState(gid: gid)
            async let hasLocalFav: Bool = Task.detached(priority: .userInitiated) {
                (try? EhDatabase.shared.containsLocalFavorite(gid: gid)) ?? false
            }.value
            async let comments: Void = preprocessComments(result.comments.comments)
            let (resolvedDownloadState, resolvedLocalFavorite, _) = await (dlState, hasLocalFav, comments)
            guard isCurrentDetailLoad(generation) else { return }

            self.isFavorited = result.isFavorited || resolvedLocalFavorite
            self.downloadState = resolvedDownloadState

            // Fix F3-4: 如果当前正在下载，启动轮询任务监听状态变化
            startDownloadPollingIfNeeded(gid: gid)
        } catch {
            guard detailLoadGeneration == generation else { return }
            if error is CancellationError || (error as? URLError)?.code == .cancelled {
                self.isLoading = false
                return
            }
            debugLog("Error loading detail: \(error)")
            self.errorMessage = EhError.localizedMessage(for: error)
            self.isLoading = false
        }
    }

    private func isCurrentDetailLoad(_ generation: UUID) -> Bool {
        detailLoadGeneration == generation && !Task.isCancelled
    }

    /// Fix B-3: 乐观更新 + API 失败回滚
    func addFavorite(gid: Int64, token: String, slot: Int) async {
        self.isFavorited = true  // 乐观更新
        do {
            try await GalleryActionService.shared.addFavorite(gid: gid, token: token, slot: slot)
            Haptics.success()
        } catch {
            self.isFavorited = false  // 回滚
            self.errorMessage = AppLocalization.format("收藏失败: %@", error.localizedDescription)
        }
    }

    /// 添加到本地收藏 (对齐 Android FAV_CAT_LOCAL = -1, EhDB.putLocalFavorite)
    func addLocalFavorite(gallery: GalleryInfo) async {
        isFavorited = true
        do {
            try await GalleryActionService.shared.addLocalFavorite(gallery: gallery)
            Haptics.success()
        } catch {
            isFavorited = false
            errorMessage = AppLocalization.format("本地收藏失败: %@", error.localizedDescription)
        }
    }

    /// Fix B-3: 乐观更新 + API 失败回滚
    func removeFavorite(gid: Int64, token: String) async {
        self.isFavorited = false  // 乐观更新
        do {
            try await GalleryActionService.shared.removeFavorite(gid: gid, token: token)
            Haptics.impact()
        } catch {
            self.isFavorited = true  // 回滚
            self.errorMessage = AppLocalization.format("取消收藏失败: %@", error.localizedDescription)
        }
    }

    // MARK: - Perf P0-4: 预处理评论 HTML

    /// 在 loadDetail 成功后调用 — 后台剥离 HTML 标签，View body 直接读取纯文本
    func preprocessComments(_ rawComments: [GalleryComment]) async {
        let processed = await Task.detached(priority: .utility) {
            rawComments.map { comment in
                ProcessedComment(
                    id: comment.id,
                    user: comment.user,
                    time: comment.time,
                    score: comment.score,
                    attributedBody: GalleryCommentLinks.attributedText(fromHTML: comment.comment)
                )
            }
        }.value
        guard !Task.isCancelled else { return }
        processedComments = processed
    }

    // MARK: - Perf P0-5: 一次性检查阅读进度

    /// 在 loadDetail 成功后调用 — 避免 body 每次重算时读 UserDefaults
    func checkReadingProgress(gid: Int64) {
        let key = "reading_progress_\(gid)"
        hasReadingProgress = UserDefaults.standard.object(forKey: key) != nil
    }

    func startDownload(gallery: GalleryInfo) async {
        await GalleryActionService.shared.startDownload(gallery: gallery)
        let state = await DownloadManager.shared.getTaskState(gid: gallery.gid)
        self.downloadState = state
        // Fix F3-4: 开始下载后启动轮询
        startDownloadPollingIfNeeded(gid: gallery.gid)
    }

    /// Fix F3-4: 当下载状态为进行中/等待时，每 2 秒轮询状态更新
    func startDownloadPollingIfNeeded(gid: Int64) {
        // 只在下载中/等待中状态才轮询
        guard downloadState == DownloadManager.stateDownload || downloadState == DownloadManager.stateWait else {
            downloadPollingTask?.cancel()
            downloadPollingTask = nil
            return
        }
        // 避免重复启动
        guard downloadPollingTask == nil else { return }

        downloadPollingTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let self = self else { break }
                let newState = await DownloadManager.shared.getTaskState(gid: gid)
                self.downloadState = newState
                // 状态不再是“进行中”时停止轮询
                if newState != DownloadManager.stateDownload && newState != DownloadManager.stateWait {
                    break
                }
            }
            self?.downloadPollingTask = nil
        }
    }

    /// 根据 downloadState 返回按钮图标 (对齐 Android 下载状态)
    var downloadIcon: String {
        switch downloadState {
        case DownloadManager.stateDownload, DownloadManager.stateWait:
            return "arrow.down.circle.fill"
        case DownloadManager.stateFinish:
            return "checkmark.circle.fill"
        case DownloadManager.stateFailed:
            return "exclamationmark.circle"
        default:
            return "arrow.down.circle"
        }
    }

    /// 根据 downloadState 返回按钮标题
    var downloadTitle: String {
        switch downloadState {
        case DownloadManager.stateDownload:
            return AppLocalization.localized("下载中")
        case DownloadManager.stateWait:
            return AppLocalization.localized("等待中")
        case DownloadManager.stateFinish:
            return AppLocalization.localized("已下载")
        case DownloadManager.stateFailed:
            return AppLocalization.localized("失败")
        default:
            return AppLocalization.localized("下载")
        }
    }

    func rateGallery(gid: Int64, token: String, rating: Float) async {
        guard let detail = detail, detail.apiUid > 0, !detail.apiKey.isEmpty else { return }

        do {
            let result = try await EhAPI.shared.rateGallery(
                apiUid: detail.apiUid,
                apiKey: detail.apiKey,
                gid: gid,
                token: token,
                rating: rating
            )
            // 如果返回有效评分则使用，否则使用用户选择的评分
            self.displayRating = result.rating > 0 ? Float(result.rating) : rating
        } catch {
            debugLog("Rate gallery failed: \(error)")
        }
    }

    /// 新增标签与既有标签投票共用 EH 的 `taggallery` API。服务端返回完整
    /// tagpane，因此成功后直接替换标签组，可同时同步权重及当前用户的投票状态。
    @discardableResult
    func voteTag(
        _ tags: String,
        vote: Int,
        gid: Int64,
        token: String
    ) async -> Bool {
        let normalizedTags = tags.trimmingCharacters(in: .whitespacesAndNewlines)
        let operationKey = normalizedTags.lowercased()
        guard !operationKey.isEmpty,
              vote == 1 || vote == -1,
              !updatingTags.contains(operationKey)
        else {
            return false
        }

        updatingTags.insert(operationKey)
        tagErrorMessage = nil
        defer { updatingTags.remove(operationKey) }

        do {
            let credentials = try await resolveAPICredentials(gid: gid, token: token)
            let updatedGroups = try await EhAPI.shared.voteTag(
                apiUid: credentials.uid,
                apiKey: credentials.key,
                gid: gid,
                token: token,
                tags: normalizedTags,
                vote: vote
            )

            guard var updatedDetail = detail else { return false }
            updatedDetail.tags = updatedGroups
            detail = updatedDetail
            GalleryCache.shared.putDetail(updatedDetail)
            tagErrorMessage = nil
            Haptics.success()
            return true
        } catch {
            tagErrorMessage = EhError.localizedMessage(for: error)
            return false
        }
    }

    @discardableResult
    func addTags(_ tags: String, gid: Int64, token: String) async -> Bool {
        await voteTag(tags, vote: 1, gid: gid, token: token)
    }

    private func resolveAPICredentials(
        gid: Int64,
        token: String
    ) async throws -> (uid: Int64, key: String) {
        if let detail, detail.apiUid > 0, !detail.apiKey.isEmpty {
            return (detail.apiUid, detail.apiKey)
        }

        // 旧缓存可能来自登录前，缺少页面内的 API 凭证；此时刷新详情，
        // 避免用户必须手动切换页面后才能操作标签。
        let site = AppSettings.shared.gallerySite
        let url = EhURL.galleryDetailUrl(gid: gid, token: token, site: site)
        let refreshed = try await EhAPI.shared.getGalleryDetail(url: url)
        guard refreshed.apiUid > 0, !refreshed.apiKey.isEmpty else {
            throw EhError.parseError("登录凭据不可用，请重新登录后再试")
        }

        detail = refreshed
        GalleryCache.shared.putDetail(refreshed)
        await preprocessComments(refreshed.comments.comments)
        return (refreshed.apiUid, refreshed.apiKey)
    }

    /// 加载全部评论 (带 ?hc=1 参数获取所有评论)
    func loadAllComments(gid: Int64, token: String) async {
        guard !isLoadingComments else { return }

        isLoadingComments = true

        do {
            let site = GalleryActionService.siteBaseURL
            // 添加 hc=1 参数来获取全部评论
            let urlStr = "\(site)g/\(gid)/\(token)/?hc=1"
            let result = try await EhAPI.shared.getGalleryDetail(url: urlStr)

            // 更新详情（主要是评论列表）
            // 保留原有详情，只更新评论部分
            if var currentDetail = self.detail {
                currentDetail.comments = result.comments
                self.detail = currentDetail
                // 更新缓存
                GalleryCache.shared.putDetail(currentDetail)
            }
            await preprocessComments(result.comments.comments)
            self.isLoadingComments = false
        } catch {
            self.isLoadingComments = false
            debugLog("Load all comments failed: \(error)")
        }
    }

    func replaceComments(_ comments: GalleryCommentList) async {
        guard var updatedDetail = detail else { return }
        updatedDetail.comments = comments
        detail = updatedDetail
        await preprocessComments(comments.comments)
        GalleryCache.shared.putDetail(updatedDetail)
    }


}

