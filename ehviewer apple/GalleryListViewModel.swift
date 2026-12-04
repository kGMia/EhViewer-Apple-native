//
//  GalleryListViewModel.swift
//  ehviewer apple
//
//  画廊列表视图模型 — 分页、搜索、缓存与跳页协调
//

import SwiftUI
import EhModels
import EhAPI
import EhSettings
import EhDatabase
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - ViewModel

@MainActor
@Observable
class GalleryListViewModel {
    var galleries: [GalleryInfo] = []
    var isLoading = false
    var errorMessage: String?
    var searchText = ""
    /// 已提交并正在展示结果的搜索关键词；与草稿态 searchText 分离，避免点击取消搜索清空输入框时导致结果标题消失。
    var submittedSearchQuery = ""
    /// Native scroll views update this anchor as the visible result changes.
    /// Marked @ObservationIgnored so normal scrolling never invalidates
    /// GalleryListView or GalleryWaterfallView on every row boundary.
    @ObservationIgnored
    var scrollPosition: Int64?
    private var pagination = GalleryPaginationState()
    var hasMore: Bool { pagination.hasMore }
    var hasPreviousPage: Bool { pagination.prevHref != nil }
    let scrollRetention = GalleryScrollRetention()
    var totalPages: Int { pagination.totalPages }
    var showGoToDialog = false // 跳页对话框 (页码模式，仅 TopList 使用)
    var goToPageInput: String = "" // 跳页输入
    var showJumpDialog = false // 跳页对话框 (日期模式，对齐 Android GoToDialog)
    var jumpDate = Date() // 跳页日期

    /// searchnav 模式下的导航链接，由统一分页状态持有。
    var prevHref: String? { pagination.prevHref }
    var nextHref: String? { pagination.nextHref }
    var lastHref: String? { pagination.lastHref }
    var nextPage: Int? { pagination.nextPage }
    /// 是否为收藏模式 (使用 seek 跳页而非整数页码)
    var isFavoritesMode: Bool {
        if case .favorites = currentMode { return true }
        return false
    }

    /// 收藏夹搜索关键字 (由 FavoritesView 传入)
    var favSearchKeyword: String?

    // MARK: - 搜索历史 (对齐 Android SearchBar 搜索历史)
    var searchHistory: [String] = []

    private static let searchHistoryKey = "ehSearchHistory"
    /// Only five rows are shown by QuickSearchView, but retaining a larger
    /// history lets older entries move into view as the visible ones are
    /// deleted. The bounded store prevents UserDefaults from growing forever.
    private static let maxStoredHistoryCount = 50

    func loadSearchHistory() {
        let stored = UserDefaults.standard.stringArray(forKey: Self.searchHistoryKey) ?? []
        searchHistory = Array(stored.prefix(Self.maxStoredHistoryCount))
        if stored.count > Self.maxStoredHistoryCount {
            UserDefaults.standard.set(searchHistory, forKey: Self.searchHistoryKey)
        }
    }

    func addSearchToHistory(_ text: String) {
        guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        var history = UserDefaults.standard.stringArray(forKey: Self.searchHistoryKey) ?? []
        history.removeAll { $0 == text }
        history.insert(text, at: 0)
        if history.count > Self.maxStoredHistoryCount {
            history = Array(history.prefix(Self.maxStoredHistoryCount))
        }
        UserDefaults.standard.set(history, forKey: Self.searchHistoryKey)
        searchHistory = history
    }

    func removeSearchHistory(_ text: String) {
        var history = UserDefaults.standard.stringArray(forKey: Self.searchHistoryKey) ?? []
        history.removeAll { $0 == text }
        UserDefaults.standard.set(history, forKey: Self.searchHistoryKey)
        searchHistory = history
    }

    func clearSearchHistory() {
        UserDefaults.standard.removeObject(forKey: Self.searchHistoryKey)
        searchHistory = []
    }

    // MARK: - 搜索建议 (对齐 Android SearchBar.updateSuggestions)
    var suggestions: [(chinese: String, english: String)] = []
    private var suggestionTask: Task<Void, Never>?

    /// 更新搜索建议 (对齐 Android SearchBar.updateSuggestions)
    func updateSuggestions() {
        suggestionTask?.cancel()
        suggestionTask = Task { @MainActor in
            // 防抖 200ms
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard !Task.isCancelled else { return }

            guard let extracted = EhTagDatabase.extractLastKeyword(from: searchText) else {
                suggestions = []
                return
            }
            let keyword = extracted.keyword
            // 中文/子串候选可能线性扫描整个标签库。放到 utility 任务，避免
            // 它与键盘、搜索面板或页面切换动画争用主线程。
            let excludedNS = AppSettings.shared.excludedTagNamespaces
            let results = await Task.detached(priority: .utility) {
                let raw = EhTagDatabase.shared.suggest(keyword, limit: excludedNS == 0 ? 8 : 24)
                guard excludedNS != 0 else { return raw }
                let filtered = raw.filter { item in
                    !GalleryFilterPreferences.isTagInExcludedNamespace(item.english, mask: excludedNS)
                }
                return Array(filtered.prefix(8))
            }.value
            guard !Task.isCancelled else { return }
            suggestions = results
        }
    }

    /// 应用搜索建议到搜索文本
    func applySuggestion(_ suggestion: String) {
        searchText = EhTagDatabase.applySuggestion(to: searchText, suggestion: suggestion)
        suggestions = []
    }

    private var currentCacheKey: String?
    private var currentMode: GalleryListView.ListMode?
    private(set) var imageSearchURL: URL?
    /// 与 EhPanda cancellable Effect 相同的语义：新的导航/搜索请求会取消旧请求，
    /// 防止较慢的旧响应覆盖用户刚选择的新页面。
    private var requestTask: Task<Void, Never>?
    private var replacementGeneration = UUID()
    /// 收藏列表使用服务器生成的游标而非稳定页码。缓存已经走过的游标，
    /// 让重复跳页不必每次都从第一页重新请求，同时不触发界面观察更新。
    @ObservationIgnored
    private var favoriteCursorURLs: [String: [Int: String]] = [:]
    /// 高级搜索参数 (对齐 Android AdvanceSearchTable 状态持久化)
    private var currentAdvanceSearch: Int = -1
    private var currentMinRating: Int = -1
    private var currentPageFrom: Int = -1
    private var currentPageTo: Int = -1
    private var currentCategory: Int = 0
    private var currentSearchMode: SearchMode = .normal
    /// 首页与订阅信息流的轻量筛选参数（语言、类型、最低评分）
    var feedFilterLanguageTag: String? = nil
    var feedFilterCategories: Int? = nil
    var feedFilterMinRating: Int = 0
    @ObservationIgnored
    private var persistsDedicatedSearchSession = false
    @ObservationIgnored
    private var didRestoreDedicatedSearchSession = false
    @ObservationIgnored
    private var searchPersistenceTask: Task<Void, Never>?
    @ObservationIgnored
    private var searchRestorationTask: Task<Void, Never>?
    /// In-memory navigation history for searches opened from a result's tag,
    /// uploader, or another metadata link. Keeping complete snapshots (including
    /// opaque EH cursors and the visible anchor) makes Back restore the prior
    /// result set immediately instead of issuing a new request.
    private var dedicatedSearchBackStack: [DedicatedSearchSession] = []
    /// Changes only when a previous result layer is restored. Views use this
    /// generation to re-apply the saved visible anchor after lazy layout.
    var dedicatedSearchRestorationGeneration = 0
    private(set) var dedicatedSearchRestorationAnchor: Int64?

    private nonisolated struct DedicatedSearchSession: Codable, Sendable {
        let site: Int
        let search: QuickSearchRecord
        let galleries: [GalleryInfo]
        let scrollPosition: Int64?
        let pagination: GalleryPaginationState.Snapshot
        let savedAt: Date
        let imageSearchURL: URL?
    }

    private nonisolated static let dedicatedSearchSessionKey = "ehDedicatedSearchSession.v1"

    var canRestorePreviousDedicatedSearch: Bool {
        !dedicatedSearchBackStack.isEmpty
    }

    /// Save the currently visible Search page before following a metadata link.
    /// Consecutive requests for the same query do not create duplicate levels.
    func pushDedicatedSearchStateIfNeeded(replacingWith rawQuery: String) {
        let currentKeyword = (submittedSearchQuery.isEmpty ? searchText : submittedSearchQuery)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let nextKeyword = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !currentKeyword.isEmpty,
              currentKeyword.localizedCaseInsensitiveCompare(nextKeyword) != .orderedSame
        else { return }

        dedicatedSearchBackStack.append(makeDedicatedSearchSession())
        if dedicatedSearchBackStack.count > 20 {
            dedicatedSearchBackStack.removeFirst(dedicatedSearchBackStack.count - 20)
        }
    }

    func discardDedicatedSearchNavigationHistory() {
        dedicatedSearchBackStack.removeAll(keepingCapacity: true)
        dedicatedSearchRestorationAnchor = nil
    }

    @discardableResult
    func restorePreviousDedicatedSearch(into advancedState: AdvancedSearchState) -> Bool {
        guard let session = dedicatedSearchBackStack.popLast() else { return false }
        replacementGeneration = UUID()
        scrollRetention.request = nil
        requestTask?.cancel()
        suggestionTask?.cancel()
        searchRestorationTask?.cancel()
        applyDedicatedSearchSession(session, into: advancedState)
        dedicatedSearchRestorationAnchor = session.scrollPosition
        dedicatedSearchRestorationGeneration &+= 1
        let restorationGeneration = dedicatedSearchRestorationGeneration
        let restorationAnchor = session.scrollPosition
        // Re-applying the anchor on the next layout pass is sufficient; forcing
        // a new identity on the entire list decoded all visible thumbnails and
        // was the main source of stutter during Back.
        scrollPosition = nil
        searchRestorationTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard let self,
                  !Task.isCancelled,
                  self.dedicatedSearchRestorationGeneration == restorationGeneration
            else { return }
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                self.scrollPosition = restorationAnchor
            }
        }
        isLoading = false
        errorMessage = nil
        scheduleDedicatedSearchPersistence()
        return true
    }

    /// Restore the persistent Search tab once per scene-owned model. Results and
    /// opaque EH cursors are restored together, so returning to Search does not
    /// silently restart from page one or lose bidirectional pagination.
    func restoreDedicatedSearchSession(into advancedState: AdvancedSearchState) async {
        persistsDedicatedSearchSession = true
        guard !didRestoreDedicatedSearchSession else { return }
        didRestoreDedicatedSearchSession = true
        guard searchText.isEmpty, galleries.isEmpty else { return }

        let session: DedicatedSearchSession? = await Task.detached(priority: .utility) { () -> DedicatedSearchSession? in
            guard let data = UserDefaults.standard.data(forKey: Self.dedicatedSearchSessionKey) else { return nil }
            return try? JSONDecoder().decode(DedicatedSearchSession.self, from: data)
        }.value

        // Search may have been used while the saved result was decoding.
        guard searchText.isEmpty, galleries.isEmpty,
              let session,
              session.site == AppSettings.shared.gallerySite.rawValue,
              let keyword = session.search.keyword,
              !keyword.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines).isEmpty
        else { return }

        applyDedicatedSearchSession(session, into: advancedState)
    }

    func scheduleDedicatedSearchPersistence() {
        guard persistsDedicatedSearchSession else { return }
        searchPersistenceTask?.cancel()
        searchPersistenceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            self?.persistDedicatedSearchSession()
        }
    }

    private func persistDedicatedSearchSession() {
        guard persistsDedicatedSearchSession else { return }
        let keyword = (submittedSearchQuery.isEmpty ? searchText : submittedSearchQuery)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else {
            UserDefaults.standard.removeObject(forKey: Self.dedicatedSearchSessionKey)
            return
        }
        let session = makeDedicatedSearchSession()
        guard let data = try? JSONEncoder().encode(session) else { return }
        UserDefaults.standard.set(data, forKey: Self.dedicatedSearchSessionKey)
    }

    private func makeDedicatedSearchSession() -> DedicatedSearchSession {
        DedicatedSearchSession(
            site: AppSettings.shared.gallerySite.rawValue,
            search: currentQuickSearchRecord(),
            galleries: galleries,
            scrollPosition: scrollPosition,
            pagination: pagination.snapshot,
            savedAt: Date(),
            imageSearchURL: imageSearchURL
        )
    }

    private func applyDedicatedSearchSession(
        _ session: DedicatedSearchSession,
        into advancedState: AdvancedSearchState
    ) {
        guard let keyword = session.search.keyword else { return }
        searchText = keyword
        submittedSearchQuery = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        galleries = session.galleries
        scrollPosition = session.scrollPosition
        currentMode = .search(keyword: keyword)
        advancedState.copyValues(from: session.search)
        syncAdvancedSettings(advancedState)
        imageSearchURL = session.imageSearchURL
        pagination.restore(session.pagination, galleries: galleries)
        GalleryCache.shared.putMetadata(galleries)
    }

    func loadGalleries(mode: GalleryListView.ListMode) {
        guard !isLoading else {
            return
        }

        currentMode = mode
        switch mode {
        case .home, .subscription:
            currentCategory = resolvedFeedCategory
        case .search(let kw), .tag(let kw):
            let trimmed = kw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                submittedSearchQuery = trimmed
            }
        default:
            break
        }

        // 先查缓存 (空结果不视为有效缓存 — 可能是之前网络失败)
        let cacheKey = resolvedCacheKey(for: mode, page: 0)
        if let cached = GalleryCache.shared.getListResult(forKey: cacheKey),
           !cached.galleries.isEmpty,
           cached.galleries.allSatisfy({ !GalleryCache.shared.needsMetadataHydration($0) }) {
            galleries = GalleryCache.shared.mergeCachedMetadata(into: cached.galleries)
            pagination.restore(
                nextPage: cached.nextPage,
                nextHref: cached.nextHref,
                firstHref: cached.firstHref,
                lastHref: cached.lastHref,
                totalPages: cached.totalPages ?? 0,
                hasMore: cached.hasMore
            )
            _ = pagination.merge(cached.galleries, replacing: true)
            currentCacheKey = cacheKey
            return
        }

        isLoading = true
        errorMessage = nil
        pagination.reset()
        currentCacheKey = cacheKey

        startReplacingRequest {
            await self.fetchFirstPageWithTimeout(mode: mode)
        }
    }

    func refresh(mode: GalleryListView.ListMode) {
        // 刷新时清除当前 mode 的缓存
        if let key = currentCacheKey {
            GalleryCache.shared.removeListResult(forKey: key)
        }
        // 不清除 galleries — loadGalleries/fetchPage 成功后会替换
        // 避免列表被清空后触发 ProgressView，导致 .refreshable 任务被 SwiftUI 取消
        isLoading = false  // 重置状态，确保 loadGalleries 不会被 guard 拦截
        loadGalleries(mode: mode)
    }

    /// 异步刷新 — 用于 .refreshable ，等待网络请求完成后才结束下拉动画
    func refreshAsync(mode: GalleryListView.ListMode) async {
        if let key = currentCacheKey {
            GalleryCache.shared.removeListResult(forKey: key)
        }
        // 取消旧的替换请求并推进代次，避免刷新期间旧响应覆盖新列表。
        replacementGeneration = UUID()
        scrollRetention.request = nil
        requestTask?.cancel()
        requestTask = nil
        // 不清除 galleries、不设置 isLoading = true
        // — 保持旧数据可见，防止 SwiftUI 将 galleryList 替换为 ProgressView
        //   从而取消 .refreshable 的结构化并发任务
        currentMode = mode
        errorMessage = nil
        pagination.reset()
        let cacheKey = resolvedCacheKey(for: mode, page: 0)
        currentCacheKey = cacheKey
        await fetchPage(mode: mode, page: 0)
    }

    func search() {
        imageSearchURL = nil
        let keyword = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return }
        submittedSearchQuery = keyword
        scrollPosition = nil
        addSearchToHistory(keyword)
        galleries = []
        isLoading = true
        errorMessage = nil
        pagination.reset()
        // 清除高级搜索参数
        currentAdvanceSearch = -1
        currentMinRating = -1
        currentPageFrom = -1
        currentPageTo = -1
        currentCategory = AppSettings.shared.defaultCategories
        currentSearchMode = .normal

        startReplacingRequest {
            await self.fetchPage(mode: .search(keyword: keyword), page: 0)
        }
        scheduleDedicatedSearchPersistence()
    }

    func clearDedicatedSearch() {
        imageSearchURL = nil
        suggestionTask?.cancel()
        replacementGeneration = UUID()
        scrollRetention.request = nil
        requestTask?.cancel()
        searchRestorationTask?.cancel()
        searchText = ""
        submittedSearchQuery = ""
        galleries = []
        suggestions = []
        isLoading = false
        errorMessage = nil
        scrollPosition = nil
        pagination.reset()
        currentCacheKey = nil
        currentMode = .search(keyword: "")
        dedicatedSearchBackStack.removeAll(keepingCapacity: true)
        dedicatedSearchRestorationAnchor = nil
        UserDefaults.standard.removeObject(forKey: Self.dedicatedSearchSessionKey)
    }

    /// 带高级搜索参数的搜索 (对齐 Android AdvanceSearchTable → ListUrlBuilder)
    func searchWithAdvanced(_ state: AdvancedSearchState) {
        imageSearchURL = nil
        scrollPosition = nil
        let trimmedInput = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveKeyword = trimmedInput.isEmpty ? submittedSearchQuery : trimmedInput
        submittedSearchQuery = effectiveKeyword
        if !effectiveKeyword.isEmpty { addSearchToHistory(effectiveKeyword) }
        currentAdvanceSearch = state.advanceSearchValue
        currentMinRating = state.minRatingValue
        currentPageFrom = state.pageFromValue
        currentPageTo = state.pageToValue
        let defaultCats = AppSettings.shared.defaultCategories
        currentCategory = state.categoryValue > 0
            ? state.categoryValue
            : (defaultCats == EhCategory.all.rawValue ? 0 : defaultCats)
        currentSearchMode = state.searchMode

        // 没有关键字时，按分类过滤首页 (对齐 Android: 无关键字也能按分类搜索)
        if effectiveKeyword.isEmpty {
            galleries = []
            isLoading = true
            errorMessage = nil
            pagination.reset()
            startReplacingRequest {
                await self.fetchPage(mode: .home, page: 0)
            }
            return
        }

        galleries = []
        isLoading = true
        errorMessage = nil
        pagination.reset()
        startReplacingRequest {
            await self.fetchPage(mode: .search(keyword: effectiveKeyword), page: 0)
        }
        scheduleDedicatedSearchPersistence()
    }

    /// 高级搜索面板关闭后自动应用设置 (对齐 Android GalleryListScene.onApplySearch)
    func applyAdvancedSettings(_ state: AdvancedSearchState, initialMode: GalleryListView.ListMode) {
        imageSearchURL = nil
        syncAdvancedSettings(state)

        // 清除缓存，强制使用新参数重新加载
        if let key = currentCacheKey {
            GalleryCache.shared.removeListResult(forKey: key)
        }

        // 有活跃搜索关键字时，重新执行搜索
        if !searchText.isEmpty {
            galleries = []
            isLoading = true
            errorMessage = nil
            pagination.reset()
            let keyword = searchText
            startReplacingRequest {
                await self.fetchPage(mode: .search(keyword: keyword), page: 0)
            }
            return
        }

        // 首页模式: 用分类重新加载
        if case .home = initialMode {
            galleries = []
            isLoading = true
            errorMessage = nil
            pagination.reset()
            startReplacingRequest {
                await self.fetchPage(mode: .home, page: 0)
            }
        }
    }

    /// 静默同步高级搜索参数到 ViewModel (不触发搜索)
    func syncAdvancedSettings(_ state: AdvancedSearchState) {
        currentCategory = state.categoryValue
        currentSearchMode = state.searchMode
        currentAdvanceSearch = state.advanceSearchValue
        currentMinRating = state.minRatingValue
        currentPageFrom = state.pageFromValue
        currentPageTo = state.pageToValue
    }

    func currentQuickSearchRecord() -> QuickSearchRecord {
        let trimmedInput = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        var record = QuickSearchRecord(
            name: nil,
            mode: currentSearchMode.listMode,
            category: currentCategory,
            keyword: trimmedInput.isEmpty ? submittedSearchQuery : trimmedInput
        )
        record.advanceSearch = currentAdvanceSearch
        record.minRating = currentMinRating
        record.pageFrom = currentPageFrom
        record.pageTo = currentPageTo
        return record
    }

    func applyQuickSearch(_ search: QuickSearchRecord) {
        imageSearchURL = nil
        guard let keyword = search.keyword, !keyword.isEmpty else { return }
        searchText = keyword
        submittedSearchQuery = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        galleries = []
        isLoading = true
        errorMessage = nil
        pagination.reset()
        currentMode = .search(keyword: keyword)
        currentCategory = search.category
        let hasAdvancedFilters = search.advanceSearch > 0
            || search.minRating > 0
            || search.pageFrom > 0
            || search.pageTo > 0
        currentAdvanceSearch = hasAdvancedFilters ? search.advanceSearch : -1
        currentMinRating = search.minRating > 0 ? search.minRating : -1
        currentPageFrom = search.pageFrom > 0 ? search.pageFrom : -1
        currentPageTo = search.pageTo > 0 ? search.pageTo : -1
        switch search.mode {
        case ListUrlBuilder.Mode.subscription.rawValue:
            currentSearchMode = .subscription
        case ListUrlBuilder.Mode.uploader.rawValue:
            currentSearchMode = .uploader
        case ListUrlBuilder.Mode.tag.rawValue:
            currentSearchMode = .tag
        default:
            currentSearchMode = .normal
        }

        // 快速搜索与普通搜索共用同一条分页管线，确保筛选条件在后续页面保持一致。
        startReplacingRequest {
            await self.fetchPage(mode: .search(keyword: keyword), page: 0)
        }
        scheduleDedicatedSearchPersistence()
    }

    func loadMore(mode: GalleryListView.ListMode) async {
        guard !isLoading, let request = pagination.nextRequest else { return }

        switch request {
        case .href(let nextHref):
            await fetchCursorPage(nextHref)
        case .page(let targetPage):
            isLoading = true
            await fetchPage(mode: mode, page: targetPage)
        }
    }

    private func fetchCursorPage(_ href: String) async {
        let generation = replacementGeneration
        isLoading = true
        errorMessage = nil

        do {
            let result = try await EhAPI.shared.getGalleryList(url: resolvedListHref(href))
            try Task.checkCancellation()
            guard replacementGeneration == generation else { return }

            let pageGalleries = try await enrichedGalleries(result.galleries)
            try Task.checkCancellation()
            guard replacementGeneration == generation else { return }

            let appendedGalleries = pagination.merge(pageGalleries, replacing: false)
            galleries.append(contentsOf: appendedGalleries)
            let loadedPage = pagination.lastLoadedPage + 1
            pagination.consume(
                nextPage: result.nextPage,
                firstHref: result.firstHref,
                prevHref: result.prevHref,
                nextHref: result.nextHref,
                lastHref: result.lastHref,
                totalPages: result.pages,
                loadedPage: loadedPage,
                appendedCount: appendedGalleries.count,
                replacing: false
            )
            isLoading = false
            scheduleDedicatedSearchPersistence()
        } catch {
            guard replacementGeneration == generation else { return }
            if error is CancellationError || (error as? URLError)?.code == .cancelled {
                return
            }
            errorMessage = EhError.localizedMessage(for: error)
            isLoading = false
            scheduleDedicatedSearchPersistence()
        }
    }

    /// 下拉刷新在存在服务器 `prev` 游标时切换到上一页；首屏仍执行普通刷新。
    /// 该逻辑对收藏、普通搜索和标签搜索共用，因此可以连续向前翻页。
    func refreshOrLoadPrevious(mode: GalleryListView.ListMode) async {
        if let previousHref = pagination.prevHref {
            await fetchPreviousPage(previousHref)
        } else {
            await refreshAsync(mode: mode)
        }
    }

    private func fetchPreviousPage(_ href: String) async {
        guard !isLoading else { return }
        let generation = replacementGeneration
        isLoading = true
        defer { if replacementGeneration == generation { isLoading = false } }
        errorMessage = nil
        let targetPage = max(pagination.firstLoadedPage - 1, 0)

        do {
            let result = try await EhAPI.shared.getGalleryList(url: resolvedListHref(href))
            try Task.checkCancellation()
            let pageGalleries = try await enrichedGalleries(result.galleries)
            try Task.checkCancellation()
            guard replacementGeneration == generation else { return }
            let prependedGalleries = pagination.merge(pageGalleries, replacing: false)
            let retainedAnchor = scrollRetention.capture()
            if !prependedGalleries.isEmpty {
                galleries.insert(contentsOf: prependedGalleries, at: 0)
            }
            pagination.consumePrepending(
                firstHref: result.firstHref,
                prevHref: result.prevHref,
                totalPages: result.pages,
                loadedPage: targetPage,
                prependedCount: prependedGalleries.count
            )
            if !prependedGalleries.isEmpty, let retainedAnchor {
                scrollRetention.request = .init(anchor: retainedAnchor)
            }
            scheduleDedicatedSearchPersistence()
        } catch {
            guard replacementGeneration == generation else { return }
            if error is CancellationError || (error as? URLError)?.code == .cancelled { return }
            errorMessage = EhError.localizedMessage(for: error)
        }
    }

    private func resolvedListHref(_ href: String) -> String {
        if let url = URL(string: href), url.scheme != nil {
            return url.absoluteString
        }
        let base = URL(string: EhURL.host(for: AppSettings.shared.gallerySite))
        return URL(string: href, relativeTo: base)?.absoluteURL.absoluteString ?? href
    }
    
    /// 跳转到指定页 (对齐 Android ContentHelper.goTo(page), 仅 TopList 使用)
    func goToPage(
        _ page: Int,
        mode: GalleryListView.ListMode,
        knownTotalPages: Int? = nil
    ) {
        if case .favorites = mode {
            goToFavoritesPage(page, mode: mode, knownTotalPages: knownTotalPages)
            return
        }
        let availablePages = max(totalPages, knownTotalPages ?? 0)
        guard page >= 0 && page < availablePages else { return }
        
        galleries = []
        isLoading = true
        errorMessage = nil
        pagination.reset()
        currentMode = mode
        
        startReplacingRequest {
            await self.fetchPage(mode: mode, page: page)
        }
    }

    /// 收藏页的 `searchnav` 返回不透明 next/prev URL，`?page=N` 会被部分
    /// EH 节点忽略。沿服务器游标前进到目标页，才能保证跳转真正发生。
    func goToFavoritesPage(
        _ page: Int,
        mode: GalleryListView.ListMode,
        knownTotalPages: Int? = nil
    ) {
        guard case .favorites = mode, page >= 0 else { return }
        if let knownTotalPages, knownTotalPages > 0, page >= knownTotalPages { return }
        beginFavoritesTraversal(mode: mode, targetPage: page, seeksLastPage: false)
    }

    func goToLastFavoritesPage(
        mode: GalleryListView.ListMode,
        knownTotalPages: Int? = nil
    ) {
        guard case .favorites = mode else { return }
        beginFavoritesTraversal(
            mode: mode,
            targetPage: nil,
            seeksLastPage: true,
            knownTotalPages: knownTotalPages
        )
    }

    private func beginFavoritesTraversal(
        mode: GalleryListView.ListMode,
        targetPage: Int?,
        seeksLastPage: Bool,
        knownTotalPages: Int? = nil
    ) {
        let directLastURL = seeksLastPage ? pagination.lastHref.map(resolvedListHref) : nil
        galleries = []
        isLoading = true
        errorMessage = nil
        pagination.reset()
        currentMode = mode
        scrollPosition = nil

        startReplacingRequest {
            await self.traverseFavorites(
                mode: mode,
                targetPage: targetPage,
                seeksLastPage: seeksLastPage,
                directLastURL: directLastURL,
                knownTotalPages: knownTotalPages
            )
        }
    }

    private func traverseFavorites(
        mode: GalleryListView.ListMode,
        targetPage: Int?,
        seeksLastPage: Bool,
        directLastURL: String?,
        knownTotalPages: Int?
    ) async {
        guard case .favorites(let slot) = mode else { return }

        let site = AppSettings.shared.gallerySite
        let normalizedKeyword = favSearchKeyword?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cacheKey = "\(site)-\(slot)-\(normalizedKeyword ?? "")"
        let firstURL = FavListUrlBuilder(
            favCat: slot,
            keyword: normalizedKeyword,
            index: 0
        ).build(site: site)

        var cachedURLs = favoriteCursorURLs[cacheKey] ?? [0: firstURL]
        cachedURLs[0] = firstURL

        let desiredPage = targetPage ?? Int.max

        // 部分 EH 节点仍接受 `page=N`。先进行一次可验证的直达请求：
        // 目标页应当包含 prev 游标；若节点忽略 page 参数并返回首屏，则
        // 不采用该结果，继续走下方可靠的 searchnav 游标链。
        if !seeksLastPage,
           let targetPage,
           targetPage > 0,
           cachedURLs[targetPage] == nil {
            let optimisticURL = FavListUrlBuilder(
                favCat: slot,
                keyword: normalizedKeyword,
                index: targetPage
            ).build(site: site)
            do {
                var directResult = try await EhAPI.shared.getGalleryList(url: optimisticURL)
                try Task.checkCancellation()
                if directResult.prevHref != nil {
                    if let previousURL = directResult.prevHref.map(resolvedListHref) {
                        cachedURLs[targetPage - 1] = previousURL
                    }
                    if let nextURL = directResult.nextHref.map(resolvedListHref) {
                        cachedURLs[targetPage + 1] = nextURL
                    }
                    directResult.galleries = try await enrichedGalleries(directResult.galleries)
                    favoriteCursorURLs[cacheKey] = cachedURLs
                    applyReplacement(directResult, loadedPage: targetPage)
                    isLoading = false
                    return
                }
            } catch is CancellationError {
                return
            } catch let error as URLError where error.code == .cancelled {
                return
            } catch {
                // 节点不支持数字页或临时失败时，继续使用可靠的游标遍历。
            }
        }

        let cachedStart = cachedURLs.keys
            .filter { $0 <= desiredPage }
            .max() ?? 0
        var pageIndex = directLastURL == nil ? cachedStart : max((knownTotalPages ?? 1) - 1, 0)
        var pageURL = directLastURL ?? cachedURLs[cachedStart] ?? firstURL
        // 防止异常节点循环返回同一个游标。
        var visitedURLs: Set<String> = []

        do {
            while pageIndex < 2_000, visitedURLs.insert(pageURL).inserted {
                try Task.checkCancellation()
                var result = try await EhAPI.shared.getGalleryList(url: pageURL)
                try Task.checkCancellation()

                let nextURL = result.nextHref.map(resolvedListHref)
                if let nextURL {
                    cachedURLs[pageIndex + 1] = nextURL
                }

                if seeksLastPage,
                   nextURL != nil,
                   let lastURL = result.lastHref.map(resolvedListHref),
                   !visitedURLs.contains(lastURL) {
                    pageIndex = max((knownTotalPages ?? pageIndex + 2) - 1, pageIndex + 1)
                    pageURL = lastURL
                    continue
                }

                let reachedRequestedPage = !seeksLastPage && pageIndex >= desiredPage
                let reachedLastPage = nextURL == nil
                if reachedRequestedPage || reachedLastPage {
                    result.galleries = try await enrichedGalleries(result.galleries)
                    favoriteCursorURLs[cacheKey] = cachedURLs
                    applyReplacement(result, loadedPage: pageIndex)
                    isLoading = false
                    return
                }

                guard let nextURL else { break }
                pageIndex += 1
                pageURL = nextURL
            }

            throw URLError(.cannotParseResponse)
        } catch {
            if error is CancellationError || (error as? URLError)?.code == .cancelled {
                return
            }
            isLoading = false
            errorMessage = EhError.localizedMessage(for: error)
        }
    }

    /// 通用日期跳转 (对齐 Android GoToDialog: 所有模式统一使用日期选择器)
    func goToDate(_ date: Date, mode: GalleryListView.ListMode) {
        if case .favorites = mode {
            // 收藏模式: ?seek=YYYY-MM-DD
            goToFavoritesDate(date, mode: mode)
        } else {
            // 普通模式: ?next=UNIX_TIMESTAMP (对齐 Android: 日期转时间戳跳转)
            goToNormalDate(date, mode: mode)
        }
    }

    /// 普通画廊按日期跳转 (对齐 Android GoToDialog 普通模式: ?next=TIMESTAMP)
    private func goToNormalDate(_ date: Date, mode: GalleryListView.ListMode) {
        galleries = []
        isLoading = true
        errorMessage = nil
        pagination.reset()
        currentMode = mode
        
        startReplacingRequest {
            await self.fetchNormalSeek(date: date, mode: mode)
        }
    }

    /// 收藏跳转到指定日期 (对齐 Android FavoritesScene: ?seek=YYYY-MM-DD)
    func goToFavoritesDate(_ date: Date, mode: GalleryListView.ListMode) {
        guard case .favorites(let slot) = mode else { return }
        
        galleries = []
        isLoading = true
        errorMessage = nil
        pagination.reset()
        currentMode = mode
        
        startReplacingRequest {
            await self.fetchFavoritesSeek(slot: slot, date: date)
        }
    }

    /// 收藏通过 URL 导航 (prev/next 链接)
    func goToFavoritesHref(_ href: String, mode: GalleryListView.ListMode) {
        let loadedPage: Int
        if href == pagination.prevHref {
            loadedPage = max(pagination.firstLoadedPage - 1, 0)
        } else if href == pagination.nextHref {
            loadedPage = pagination.lastLoadedPage + 1
        } else {
            loadedPage = 0
        }
        galleries = []
        isLoading = true
        errorMessage = nil
        currentMode = mode
        
        startReplacingRequest {
            do {
                let result = try await EhAPI.shared.getGalleryList(url: href)
                try Task.checkCancellation()
                self.applyReplacement(result, loadedPage: loadedPage)
                self.isLoading = false
            } catch {
                if error is CancellationError || (error as? URLError)?.code == .cancelled {
                    return
                }
                self.errorMessage = EhError.localizedMessage(for: error)
                self.isLoading = false
            }
        }
    }

    /// 快捷跳转 (对齐 Android jumpHrefBuild + onTimeSelected)
    /// appendParam 为 "jump=1d" / "seek=2024-01-15" 之类的 URL 追加参数
    func goToJump(_ appendParam: String, mode: GalleryListView.ListMode) {
        galleries = []
        isLoading = true
        errorMessage = nil
        currentMode = mode

        startReplacingRequest {
            let jumpUrl = self.buildJumpUrl(appendParam, mode: mode)
            do {
                let result = try await EhAPI.shared.getGalleryList(url: jumpUrl)
                try Task.checkCancellation()
                self.applyReplacement(result)
                self.isLoading = false
            } catch {
                if error is CancellationError || (error as? URLError)?.code == .cancelled {
                    return
                }
                self.errorMessage = EhError.localizedMessage(for: error)
                self.isLoading = false
            }
        }
    }

    /// 构建跳转 URL (对齐 Android ListUrlBuilder.jumpHrefBuild)
    /// 如果有 nextHref，修改它；否则从当前模式构建基础 URL
    private func buildJumpUrl(_ appendParam: String, mode: GalleryListView.ListMode) -> String {
        var baseUrl: String

        if let href = nextHref, !href.isEmpty {
            baseUrl = href
        } else {
            let site = AppSettings.shared.gallerySite
            switch mode {
            case .home:
                var builder = ListUrlBuilder()
                builder.mode = .normal
                builder.category = currentCategory
                baseUrl = builder.build(site: site)
            case .subscription:
                var builder = ListUrlBuilder()
                builder.mode = .subscription
                builder.category = currentCategory
                baseUrl = builder.build(site: site)
            case .search(let keyword):
                var builder = ListUrlBuilder()
                builder.mode = ListUrlBuilder.Mode(rawValue: currentSearchMode.listMode) ?? .normal
                builder.keyword = keyword
                builder.advanceSearch = currentAdvanceSearch
                builder.minRating = currentMinRating
                builder.pageFrom = currentPageFrom
                builder.pageTo = currentPageTo
                builder.category = currentCategory
                baseUrl = builder.build(site: site)
            case .tag(let keyword):
                let encoded = keyword.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? keyword
                baseUrl = "\(EhURL.host(for: site))tag/\(encoded)"
            case .favorites(let slot):
                if slot < 0 {
                    baseUrl = EhURL.favoritesUrl(for: site)
                } else {
                    baseUrl = "\(EhURL.favoritesUrl(for: site))?favcat=\(slot)"
                }
            case .popular:
                baseUrl = EhURL.popularUrl(for: site)
            }
        }

        // 移除已有的 seek/jump 参数 (对齐 Android jumpHrefBuild 正则替换逻辑)
        baseUrl = baseUrl.replacingOccurrences(
            of: "seek=\\d+-\\d+-\\d+",
            with: "",
            options: .regularExpression
        )
        baseUrl = baseUrl.replacingOccurrences(
            of: "jump=\\d[ymwd]",
            with: "",
            options: .regularExpression
        )
        // 清除残留分隔符
        baseUrl = baseUrl.replacingOccurrences(of: "&&", with: "&")
        baseUrl = baseUrl.replacingOccurrences(of: "?&", with: "?")
        while baseUrl.hasSuffix("?") || baseUrl.hasSuffix("&") {
            baseUrl.removeLast()
        }

        // 追加新参数
        let separator = baseUrl.contains("?") ? "&" : "?"
        return "\(baseUrl)\(separator)\(appendParam)"
    }

    /// 普通画廊按日期跳转 (对齐 Android: ?next=UNIX_TIMESTAMP)
    private func fetchNormalSeek(date: Date, mode: GalleryListView.ListMode) async {
        let site = AppSettings.shared.gallerySite
        let timestamp = Int(date.timeIntervalSince1970)

        // 基于当前模式构建 URL，附加 &next=TIMESTAMP
        var baseUrl: String
        switch mode {
        case .home:
            var builder = ListUrlBuilder()
            builder.mode = .normal
            builder.category = currentCategory
            baseUrl = builder.build(site: site)
        case .subscription:
            return
        case .search(let keyword):
            var builder = ListUrlBuilder()
            builder.mode = ListUrlBuilder.Mode(rawValue: currentSearchMode.listMode) ?? .normal
            builder.keyword = keyword
            builder.advanceSearch = currentAdvanceSearch
            builder.minRating = currentMinRating
            builder.pageFrom = currentPageFrom
            builder.pageTo = currentPageTo
            builder.category = currentCategory
            baseUrl = builder.build(site: site)
        case .tag(let keyword):
            let encoded = keyword.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? keyword
            baseUrl = "\(EhURL.host(for: site))tag/\(encoded)"
        default:
            // popular 等模式不支持日期跳转
            return
        }

        // 附加 next=TIMESTAMP 参数
        let separator = baseUrl.contains("?") ? "&" : "?"
        let seekUrl = "\(baseUrl)\(separator)next=\(timestamp)"

        do {
            let result = try await EhAPI.shared.getGalleryList(url: seekUrl)
            try Task.checkCancellation()
            self.applyReplacement(result)
            self.isLoading = false
            scheduleDedicatedSearchPersistence()
        } catch {
            if error is CancellationError || (error as? URLError)?.code == .cancelled {
                return
            }
            self.errorMessage = EhError.localizedMessage(for: error)
            self.isLoading = false
        }
    }

    /// 按日期跳转收藏 (对齐 Android: ?seek=YYYY-MM-DD)
    private func fetchFavoritesSeek(slot: Int, date: Date) async {
        let site = AppSettings.shared.gallerySite
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        let dateStr = formatter.string(from: date)
        
        var favUrl: String
        if slot < 0 {
            favUrl = "\(EhURL.favoritesUrl(for: site))?seek=\(dateStr)"
        } else {
            favUrl = "\(EhURL.favoritesUrl(for: site))?favcat=\(slot)&seek=\(dateStr)"
        }
        
        if let keyword = favSearchKeyword, !keyword.isEmpty {
            let encoded = keyword.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? keyword
            favUrl += "&f_search=\(encoded)"
        }
        
        do {
            let result = try await EhAPI.shared.getGalleryList(url: favUrl)
            try Task.checkCancellation()
            self.applyReplacement(result)
            self.isLoading = false
        } catch {
            if error is CancellationError || (error as? URLError)?.code == .cancelled {
                return
            }
            self.errorMessage = EhError.localizedMessage(for: error)
            self.isLoading = false
        }
    }

    func loadImageSearch(_ url: URL) {
        guard EhAPI.imageSearchResultURL(url.absoluteString, relativeTo: url, site: AppSettings.shared.gallerySite) != nil else { return }
        cancelRequests()
        imageSearchURL = url
        searchText = AppLocalization.localized("以图搜图")
        submittedSearchQuery = ""
        galleries = []
        scrollPosition = nil
        pagination.reset()
        errorMessage = nil
        isLoading = true
        currentMode = .search(keyword: searchText)
        startReplacingRequest { await self.fetchPage(mode: .search(keyword: self.searchText), page: 0) }
    }

    private func applyReplacement(_ result: GalleryListResult, loadedPage: Int = 0) {
        let replacement = pagination.merge(result.galleries, replacing: true)
        galleries = replacement
        pagination.consume(
            nextPage: result.nextPage,
            firstHref: result.firstHref,
            prevHref: result.prevHref,
            nextHref: result.nextHref,
            lastHref: result.lastHref,
            totalPages: result.pages,
            loadedPage: loadedPage,
            appendedCount: replacement.count,
            replacing: true
        )
    }

    private func startReplacingRequest(
        _ operation: @escaping @MainActor () async -> Void
    ) {
        replacementGeneration = UUID()
        scrollRetention.request = nil
        requestTask?.cancel()
        requestTask = Task {
            await operation()
        }
    }

    func cancelRequests() {
        suggestionTask?.cancel()
        replacementGeneration = UUID()
        scrollRetention.request = nil
        requestTask?.cancel()
        suggestionTask = nil
        requestTask = nil
        isLoading = false
    }

    /// 使用结构化任务竞争网络请求与超时；取消父任务时两者会一起取消，
    /// 不再遗留一个稍后回写界面状态的孤立 timeout Task。
    private func fetchFirstPageWithTimeout(mode: GalleryListView.ListMode) async {
        let didTimeout = await withTaskGroup(of: Bool.self, returning: Bool.self) { group in
            group.addTask {
                await self.fetchPage(mode: mode, page: 0)
                return false
            }
            group.addTask {
                do {
                    try await Task.sleep(for: .seconds(35))
                    return !Task.isCancelled
                } catch {
                    return false
                }
            }

            let firstResult = await group.next() ?? false
            group.cancelAll()
            return firstResult
        }

        if didTimeout, isLoading, galleries.isEmpty {
            isLoading = false
            errorMessage = AppLocalization.localized("网络请求超时，请检查网络连接或 VPN 设置后重试")
        }
    }

    private func fetchPage(mode: GalleryListView.ListMode, page: Int) async {
        let generation = replacementGeneration
        let performanceInterval = PerformanceDiagnostics.begin("GalleryListFetch")
        defer { performanceInterval.end() }

        do {
            let site = AppSettings.shared.gallerySite
            let host = EhURL.host(for: site)
            let urlString: String

            switch mode {
            case .home:
                var builder = ListUrlBuilder()
                builder.mode = .normal
                builder.pageIndex = page
                builder.category = resolvedFeedCategory
                builder.keyword = feedFilterLanguageTag
                if feedFilterMinRating >= 2 {
                    builder.advanceSearch = ListUrlBuilder.AdvanceSearch.default.rawValue
                    builder.minRating = feedFilterMinRating
                }
                urlString = builder.build(site: site)
            case .subscription:
                var builder = ListUrlBuilder()
                builder.mode = .subscription
                builder.pageIndex = page
                builder.category = resolvedFeedCategory
                builder.keyword = feedFilterLanguageTag
                if feedFilterMinRating >= 2 {
                    builder.advanceSearch = ListUrlBuilder.AdvanceSearch.default.rawValue
                    builder.minRating = feedFilterMinRating
                }
                urlString = builder.build(site: site)
            case .popular:
                urlString = EhURL.popularUrl(for: site)
            case .search(let keyword):
                if let imageSearchURL {
                    var components = URLComponents(url: imageSearchURL, resolvingAgainstBaseURL: true)!
                    if page > 0 {
                        var items = components.queryItems ?? []
                        items.removeAll { $0.name == "page" }
                        items.append(URLQueryItem(name: "page", value: String(page)))
                        components.queryItems = items
                    }
                    urlString = components.url!.absoluteString
                    break
                }
                var builder = ListUrlBuilder()
                builder.mode = ListUrlBuilder.Mode(rawValue: currentSearchMode.listMode) ?? .normal
                builder.keyword = keyword
                builder.pageIndex = page
                builder.advanceSearch = currentAdvanceSearch
                builder.minRating = currentMinRating
                builder.pageFrom = currentPageFrom
                builder.pageTo = currentPageTo
                builder.category = currentCategory
                urlString = builder.build(site: site)
            case .tag(let keyword):
                let encoded = keyword.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? keyword
                if page > 0 {
                    urlString = "\(host)tag/\(encoded)/\(page)"
                } else {
                    urlString = "\(host)tag/\(encoded)"
                }
            case .favorites(let slot):
                // slot -1 = 全部收藏, 0-9 = 指定收藏夹 (对齐 Android FavoritesScene)
                var favUrl: String
                if slot < 0 {
                    favUrl = "\(EhURL.favoritesUrl(for: site))?page=\(page)"
                } else {
                    favUrl = "\(EhURL.favoritesUrl(for: site))?favcat=\(slot)&page=\(page)"
                }
                // 收藏搜索 (对齐 Android FavoritesScene.onGetFavoritesSuccess)
                if let keyword = favSearchKeyword, !keyword.isEmpty {
                    let encoded = keyword.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? keyword
                    favUrl += "&f_search=\(encoded)"
                }
                urlString = favUrl
            }

            // EhAPI builds several URL sessions and disk caches on first use.
            // Resolve the singleton on a utility executor so a cold first
            // request suspends the main actor instead of constructing it there.
            let api = await Task.detached(priority: .utility) { EhAPI.shared }.value
            let result = try await api.getGalleryList(url: urlString)
            try Task.checkCancellation()
            guard replacementGeneration == generation else { return }

            let pageGalleries = try await enrichedGalleries(result.galleries)
            try Task.checkCancellation()
            guard replacementGeneration == generation else { return }

            let appendedGalleries = pagination.merge(pageGalleries, replacing: page == 0)

            if page == 0 {
                self.galleries = appendedGalleries
            } else {
                self.galleries.append(contentsOf: appendedGalleries)
            }
            pagination.consume(
                nextPage: result.nextPage,
                firstHref: result.firstHref,
                prevHref: result.prevHref,
                nextHref: result.nextHref,
                lastHref: result.lastHref,
                totalPages: result.pages,
                loadedPage: page,
                appendedCount: appendedGalleries.count,
                replacing: page == 0
            )
            self.isLoading = false
            scheduleDedicatedSearchPersistence()

            // 缓存第一页结果
            if page == 0 {
                let cacheKey = resolvedCacheKey(for: mode, page: 0)
                GalleryCache.shared.putListResult(
                    CachedGalleryListResult(
                        galleries: self.galleries,
                        hasMore: self.hasMore,
                        nextPage: result.nextPage,
                        nextHref: result.nextHref,
                        firstHref: result.firstHref,
                        lastHref: result.lastHref,
                        totalPages: self.totalPages
                    ),
                    forKey: cacheKey
                )
            }

        } catch {
            guard replacementGeneration == generation else { return }
            if error is CancellationError || (error as? URLError)?.code == .cancelled {
                return
            }
            self.isLoading = false
            self.errorMessage = EhError.localizedMessage(for: error)
        }
    }

    /// 列表 HTML 信息不完整时，优先复用内存元数据，再按需通过 gdata
    /// 补全语言、作者和标签。补全失败不阻塞列表，取消则继续向上传递。
    private func enrichedGalleries(_ galleries: [GalleryInfo]) async throws -> [GalleryInfo] {
        var result = GalleryCache.shared.mergeCachedMetadata(into: galleries)
        var missing = result.filter { GalleryCache.shared.needsMetadataHydration($0) }

        if !missing.isEmpty {
            do {
                try await EhAPI.shared.fillGalleryListByApi(galleries: &missing)
                try Task.checkCancellation()
                GalleryCache.shared.putMetadata(missing, markHydrated: true)
                let hydratedByGID = Dictionary(
                    uniqueKeysWithValues: missing.map { ($0.gid, $0) }
                )
                result = result.map { hydratedByGID[$0.gid] ?? $0 }
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as URLError where error.code == .cancelled {
                throw CancellationError()
            } catch {
                debugLog("Gallery metadata hydration failed: \(error)")
            }
        }

        GalleryCache.shared.putMetadata(result)
        return result
    }

    private var resolvedFeedCategory: Int {
        let raw = feedFilterCategories ?? AppSettings.shared.defaultCategories
        return raw == EhCategory.all.rawValue ? 0 : raw
    }

    func applyFeedFilter(languageTag: String?, categories: Int?, minRating: Int, mode: GalleryListView.ListMode) {
        feedFilterLanguageTag = languageTag
        feedFilterCategories = categories
        feedFilterMinRating = minRating
        scrollPosition = nil
        refresh(mode: mode)
    }

    /// 生成缓存 key
    private func resolvedCacheKey(for mode: GalleryListView.ListMode, page: Int) -> String {
        if let imageSearchURL { return "image:\(imageSearchURL.absoluteString):\(page)" }
        let site = AppSettings.shared.gallerySite.rawValue
        switch mode {
        case .home:
            return "\(site):home:\(resolvedFeedCategory):\(feedFilterLanguageTag ?? ""):\(feedFilterMinRating):\(page)"
        case .subscription:
            return "\(site):subscription:\(resolvedFeedCategory):\(feedFilterLanguageTag ?? ""):\(feedFilterMinRating):\(page)"
        case .popular:
            return "\(site):popular:\(page)"
        case .search(let kw):
            return "\(site):search:\(kw):\(currentCategory):\(currentAdvanceSearch):\(currentMinRating):\(page)"
        case .tag(let kw):
            return "\(site):tag:\(kw):\(page)"
        case .favorites(let slot):
            return "\(site):fav:\(slot):\(page)"
        }
    }

}

/// 统一解析设置页「搜索过滤」中的排除标签命名空间与排除语言规则。
enum GalleryFilterPreferences {
    private nonisolated static let namespaceBitMap: [(bit: Int, name: String)] = [
        (1, "reclass"), (2, "language"), (4, "parody"), (8, "character"),
        (16, "group"), (32, "artist"), (64, "male"), (128, "female"),
        (256, "mixed"), (512, "cosplayer"), (1024, "other"), (2048, "temp"),
    ]

    private nonisolated static let excludedLanguageEntries: [(tag: String, code: String?)] = [
        ("japanese", "JA"), ("english", "EN"), ("chinese", "ZH"), ("dutch", "NL"),
        ("french", "FR"), ("german", "DE"), ("hungarian", "HU"), ("italian", "IT"),
        ("korean", "KO"), ("polish", "PL"), ("portuguese", "PT"), ("russian", "RU"),
        ("spanish", "ES"), ("thai", "TH"), ("vietnamese", "VI"), ("n/a", nil), ("other", nil),
    ]

    nonisolated static func isTagInExcludedNamespace(_ tag: String, mask: Int) -> Bool {
        guard mask != 0 else { return false }
        let parts = tag.split(separator: ":", maxSplits: 1)
        guard parts.count == 2 else { return false }
        let ns = parts[0].lowercased()
        for entry in namespaceBitMap where (mask & entry.bit) != 0 {
            if ns == entry.name { return true }
        }
        return false
    }

    nonisolated static func filteringExcludedNamespaces(from tags: [String], mask: Int) -> [String] {
        guard mask != 0 else { return tags }
        return tags.filter { !isTagInExcludedNamespace($0, mask: mask) }
    }

    nonisolated static func isGalleryExcludedByLanguage(_ gallery: GalleryInfo, excludedLanguagesRaw: String?) -> Bool {
        guard let raw = excludedLanguagesRaw, let mask = Int(raw), mask != 0 else { return false }
        return isGalleryExcludedByLanguage(gallery, mask: mask)
    }

    nonisolated static func isGalleryExcludedByLanguage(_ gallery: GalleryInfo, mask: Int) -> Bool {
        guard mask != 0 else { return false }
        let simpleLang = gallery.simpleLanguage?.uppercased()

        if let simpleLang {
            for (index, entry) in excludedLanguageEntries.enumerated() where (mask & (1 << index)) != 0 {
                if let code = entry.code, simpleLang == code {
                    return true
                }
            }
        }

        guard let rawTags = gallery.simpleTags, !rawTags.isEmpty else { return false }
        var hasExplicitLanguageTag = false
        for rawTag in rawTags {
            let tag = rawTag.lowercased()
            guard tag.hasPrefix("language:") else { continue }
            if tag != "language:translated" && tag != "language:rewrite" {
                hasExplicitLanguageTag = true
            }
            for (index, entry) in excludedLanguageEntries.enumerated() where (mask & (1 << index)) != 0 {
                if tag == "language:\(entry.tag)" {
                    return true
                }
                if entry.tag == "n/a" && tag == "language:speechless" {
                    return true
                }
            }
        }
        if (mask & 1) != 0 && !hasExplicitLanguageTag && simpleLang == nil {
            return true
        }
        return false
    }
}

#if os(iOS)
// iOS already has secondarySystemBackground
#else
extension NSColor {
    static var secondarySystemBackground: NSColor { .controlBackgroundColor }
}
#endif

