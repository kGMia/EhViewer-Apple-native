//
//  GalleryListView.swift
//  ehviewer apple
//
//  画廊列表视图 — 首页/热门/搜索结果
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

/// Routes full-site searches into MainTabView's persistent Search section.
/// Favorites keeps its own server-side filtering and intentionally does not use this action.
struct GallerySearchNavigationAction {
    /// Move focus into the persistent Search tab without briefly activating
    /// an expendable source-page text field.
    let focusSearch: @MainActor () -> Void
    let search: @MainActor (_ query: String, _ advancedSearch: AdvancedSearchState?) -> Void
    /// Search initiated from gallery metadata (tag/uploader). Keeping this
    /// separate from typed searches lets the Search page offer a route back
    /// to the originating gallery.
    let searchFromGallery: @MainActor (_ query: String, _ gallery: GalleryInfo) -> Void
    let quickSearch: @MainActor (_ record: QuickSearchRecord) -> Void
    var imageSearch: (@MainActor (URL) -> Void)? = nil
}

private struct GallerySearchNavigationActionKey: EnvironmentKey {
    static let defaultValue: GallerySearchNavigationAction? = nil
}

extension EnvironmentValues {
    var gallerySearchNavigationAction: GallerySearchNavigationAction? {
        get { self[GallerySearchNavigationActionKey.self] }
        set { self[GallerySearchNavigationActionKey.self] = newValue }
    }
}

struct GalleryListView: View {
    let mode: ListMode

    private enum PrimaryFeed: String {
        case home
        case popular
        case toplist

        var listMode: ListMode {
            switch self {
            case .home: return .home
            case .popular: return .popular
            case .toplist: return .home
            }
        }

        var localizedTitle: String {
            switch self {
            case .home: return AppLocalization.localized("首页")
            case .popular: return AppLocalization.localized("热门")
            case .toplist: return AppLocalization.localized("排行榜")
            }
        }
    }

    enum ListMode {
        case home
        case subscription
        case popular
        case search(keyword: String)
        case tag(keyword: String)
        case favorites(slot: Int)
    }

    @State private var viewModel = GalleryListViewModel()
    @State private var showAdvancedSearch = false
    @State private var showFeedFilter = false
    @State private var feedFilter = FeedFilterState()
    @State private var imageSearchRoute: NativeImageSearchRoute?
    @State private var advancedSearch = AdvancedSearchState()
    @State private var selectedQuickSearch: QuickSearchRecord?
    @State private var quickSearchModel = QuickSearchViewModel()
    @State private var favoritePickerGallery: GalleryInfo?
    @State private var selectedGallery: GalleryInfo?
    @State private var primaryFeed: PrimaryFeed
    @State private var isSearchFocused = false
    @Environment(\.accessibilityReduceMotion) private var searchReduceMotion
    @Environment(\.contentRouteBackAction) private var contentRouteBackAction
    @Environment(\.gallerySearchNavigationAction) private var gallerySearchNavigationAction
    /// 跳页模式切换 (对齐 Android JumpDateSelector: DATE_PICKER_TYPE / DATE_NODE_TYPE)
    @State private var jumpUseQuickNode = true

    /// 标签导航路径 — iPad 双栏布局中支持标签推入左侧
    @State private var sidebarPath = NavigationPath()
    /// 紧凑单栏 NavigationStack 的详情路径，与 MainTabView.selectedGallery 双向同步
    @State private var compactDetailPath: [GalleryInfo] = []
    @State private var measuredTopSafeArea: CGFloat = 20

    /// 外部选择绑定（嵌入三栏布局时使用）
    private var externalSelection: Binding<GalleryInfo?>?
    /// 紧凑单栏与宽屏分栏共享的画廊选择（不改变单栏 NavigationStack 结构）
    private var compactSelection: Binding<GalleryInfo?>?
    private var isEmbedded: Bool { externalSelection != nil }

    /// 是否作为 push 目标（避免嵌套 NavigationStack）
    private var isPushed: Bool = false

    /// 收藏夹搜索关键字 (对齐 Android FavoritesScene 搜索)
    private var favSearchKeyword: String?
    /// 父容器（例如收藏页）已经提供搜索框时，隐藏列表自己的搜索控件。
    private var showsSearchControls = true
    /// The dedicated Search tab executes queries locally instead of routing back to itself.
    private var isDedicatedSearchPage = false
    /// Monotonic request supplied by MainTabView after the Search tab becomes active.
    private var searchFocusRequest = 0
    /// A new metadata search must also dismiss any GalleryDetailView currently
    /// pushed inside the compact Search tab's private NavigationStack.
    private var searchNavigationResetRequest = 0
    /// 父容器悬浮控件所需的初始滚动避让空间。
    private var externalTopInset: CGFloat = 0
    private var activeCompactSelection: Binding<GalleryInfo?> {
        compactSelection ?? $selectedGallery
    }
    private var selectionBinding: Binding<GalleryInfo?> {
        externalSelection ?? compactSelection ?? $selectedGallery
    }
    /// iPhone Duo 展开态或侧边垂直栏状态下顶部安全区可能为 0，为左上角控件与搜索框补足与边框的呼吸间距。
    private var floatingSearchTopPadding: CGFloat {
        #if os(iOS)
        measuredTopSafeArea < 16 ? 24 : 14
        #else
        8
        #endif
    }
    private var floatingSearchHorizontalPadding: CGFloat {
        #if os(iOS)
        14
        #else
        10
        #endif
    }
    private var floatingSearchExtraTopInset: CGFloat {
        max(0, floatingSearchTopPadding - 8)
    }

    /// List owns row activation (including keyboard navigation). Use stable IDs
    /// so metadata refreshes cannot invalidate the current selection.
    private var feedSelectionID: Binding<Int64?> {
        Binding(
            get: { selectionBinding.wrappedValue?.gid },
            set: { gid in
                // Loading/spacer rows must not dismiss an open detail.
                guard let gid,
                      gid != selectionBinding.wrappedValue?.gid,
                      let gallery = displayedGalleries.first(where: { $0.gid == gid })
                else { return }
                selectionBinding.wrappedValue = gallery
            }
        )
    }

    /// Non-observing scroll position binding: updates the viewModel's
    /// @ObservationIgnored anchor during scroll without invalidating GalleryListView
    /// or GalleryWaterfallView on every row boundary.
    private var nonObservingScrollPosition: Binding<Int64?> {
        Binding(
            get: { viewModel.scrollPosition },
            set: { newValue in
                guard viewModel.scrollPosition != newValue else { return }
                viewModel.scrollPosition = newValue
                if isDedicatedSearchPage {
                    viewModel.scheduleDedicatedSearchPersistence()
                }
            }
        )
    }

    /// 对服务器返回的列表执行本地过滤：屏蔽标签、设置中的排除语言与排除标签命名空间。
    /// 无任何本地过滤规则时直接 O(1) 返回原数组，避免每次视图刷新遍历拷贝列表。
    private var displayedGalleries: [GalleryInfo] {
        let blockedList = AppSettings.shared.blockedTags
        let excludedLanguagesMask = Int(AppSettings.shared.excludedLanguages ?? "0") ?? 0
        let excludedNamespaces = AppSettings.shared.excludedTagNamespaces
        guard !blockedList.isEmpty || excludedLanguagesMask != 0 || excludedNamespaces != 0 else {
            return viewModel.galleries
        }
        let blocked = Set(blockedList)
        return viewModel.galleries.compactMap { gallery in
            if excludedLanguagesMask != 0,
               GalleryFilterPreferences.isGalleryExcludedByLanguage(gallery, mask: excludedLanguagesMask) {
                return nil
            }
            if !blocked.isEmpty, let tags = gallery.simpleTags, !tags.isEmpty {
                guard tags.allSatisfy({ !blocked.contains($0.lowercased()) }) else { return nil }
            }
            if excludedNamespaces != 0, let tags = gallery.simpleTags, !tags.isEmpty {
                var filtered = gallery
                filtered.simpleTags = GalleryFilterPreferences.filteringExcludedNamespaces(from: tags, mask: excludedNamespaces)
                return filtered
            }
            return gallery
        }
    }

    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    /// iPad 侧边栏由 MainTabView 统一管理，GalleryListView 不再创建自己的 SplitView
    private var isRegularWidth: Bool { false }
    #else
    /// macOS 也支持全宽单列表模式
    private var isRegularWidth: Bool { AppSettings.shared.wideScreenListMode == 0 }
    #endif

    init(mode: ListMode) {
        self.mode = mode
        self.externalSelection = nil
        _primaryFeed = State(initialValue: Self.initialPrimaryFeed(for: mode))
    }

    /// 作为导航目标推入时使用，不创建自己的 NavigationStack/SplitView
    init(mode: ListMode, isPushed: Bool) {
        self.mode = mode
        self.isPushed = isPushed
        self.externalSelection = nil
        _primaryFeed = State(initialValue: Self.initialPrimaryFeed(for: mode))
    }

    init(mode: ListMode, selection: Binding<GalleryInfo?>) {
        self.mode = mode
        self.externalSelection = selection
        _primaryFeed = State(initialValue: Self.initialPrimaryFeed(for: mode))
    }

    /// 主栏目由 MainTabView 持有 ViewModel。布局在单栏/双栏间切换或用户
    /// 离开后返回时，不重新解析缓存、发起网络请求或丢失滚动位置。
    init(
        mode: ListMode,
        compactSelection: Binding<GalleryInfo?>? = nil,
        persistentViewModel: GalleryListViewModel
    ) {
        self.mode = mode
        self.externalSelection = nil
        self.compactSelection = compactSelection
        _viewModel = State(initialValue: persistentViewModel)
        _primaryFeed = State(initialValue: Self.initialPrimaryFeed(for: mode))
    }

    init(
        mode: ListMode,
        selection: Binding<GalleryInfo?>,
        persistentViewModel: GalleryListViewModel
    ) {
        self.mode = mode
        self.externalSelection = selection
        _viewModel = State(initialValue: persistentViewModel)
        _primaryFeed = State(initialValue: Self.initialPrimaryFeed(for: mode))
    }

    /// Search tab initializer. The owner keeps both reference-type states alive while the
    /// user switches sections, so results, pagination, filters and scroll position survive.
    init(
        mode: ListMode,
        selection: Binding<GalleryInfo?>,
        persistentViewModel: GalleryListViewModel,
        persistentAdvancedSearch: AdvancedSearchState,
        searchFocusRequest: Int = 0,
        searchNavigationResetRequest: Int = 0
    ) {
        self.mode = mode
        self.externalSelection = selection
        self.isDedicatedSearchPage = true
        self.searchFocusRequest = searchFocusRequest
        self.searchNavigationResetRequest = searchNavigationResetRequest
        _viewModel = State(initialValue: persistentViewModel)
        _advancedSearch = State(initialValue: persistentAdvancedSearch)
        _primaryFeed = State(initialValue: Self.initialPrimaryFeed(for: mode))
    }

    /// Compact Search tab initializer. It preserves the shared search model,
    /// and syncs its pushed detail with MainTabView.selectedGallery so folding
    /// and unfolding preserve the open gallery seamlessly.
    init(
        mode: ListMode,
        compactSelection: Binding<GalleryInfo?>? = nil,
        persistentViewModel: GalleryListViewModel,
        persistentAdvancedSearch: AdvancedSearchState,
        searchFocusRequest: Int = 0,
        searchNavigationResetRequest: Int = 0
    ) {
        self.mode = mode
        self.externalSelection = nil
        self.compactSelection = compactSelection
        self.isDedicatedSearchPage = true
        self.searchFocusRequest = searchFocusRequest
        self.searchNavigationResetRequest = searchNavigationResetRequest
        _viewModel = State(initialValue: persistentViewModel)
        _advancedSearch = State(initialValue: persistentAdvancedSearch)
        _primaryFeed = State(initialValue: Self.initialPrimaryFeed(for: mode))
    }

    /// 收藏搜索模式
    init(
        mode: ListMode,
        searchKeyword: String?,
        showsSearchControls: Bool = true,
        contentTopInset: CGFloat = 0,
        persistentViewModel: GalleryListViewModel? = nil
    ) {
        self.mode = mode
        self.favSearchKeyword = searchKeyword
        self.showsSearchControls = showsSearchControls
        self.externalTopInset = contentTopInset
        self.externalSelection = nil
        if let persistentViewModel {
            _viewModel = State(initialValue: persistentViewModel)
        }
        _primaryFeed = State(initialValue: Self.initialPrimaryFeed(for: mode))
    }

    /// 收藏搜索模式 (嵌入)
    init(
        mode: ListMode,
        selection: Binding<GalleryInfo?>,
        searchKeyword: String?,
        showsSearchControls: Bool = true,
        contentTopInset: CGFloat = 0,
        persistentViewModel: GalleryListViewModel? = nil
    ) {
        self.mode = mode
        self.externalSelection = selection
        self.favSearchKeyword = searchKeyword
        self.showsSearchControls = showsSearchControls
        self.externalTopInset = contentTopInset
        if let persistentViewModel {
            _viewModel = State(initialValue: persistentViewModel)
        }
        _primaryFeed = State(initialValue: Self.initialPrimaryFeed(for: mode))
    }

    private static func initialPrimaryFeed(for mode: ListMode) -> PrimaryFeed {
        if case .popular = mode { return .popular }
        return .home
    }

    private var supportsPrimaryFeedSwitching: Bool {
        switch mode {
        case .home, .popular: return true
        default: return false
        }
    }

    private var selectedBaseMode: ListMode {
        supportsPrimaryFeedSwitching ? primaryFeed.listMode : mode
    }

    /// 当前实际运行模式 — 如果搜索框有内容，则为搜索模式
    /// 但收藏夹模式下搜索应保持在收藏夹内 (对齐 Android: 收藏夹搜索只搜收藏内容)
    private var isShowingTopListInPrimaryFeed: Bool {
        supportsPrimaryFeedSwitching && primaryFeed == .toplist
    }

    private var effectiveMode: ListMode {
        let activeQuery = viewModel.submittedSearchQuery.isEmpty ? viewModel.searchText : viewModel.submittedSearchQuery
        if !activeQuery.isEmpty {
            if case .favorites = selectedBaseMode {
                // 收藏夹下搜索保持在收藏夹模式，搜索关键词通过 searchText 传递给 API
                return selectedBaseMode
            }
            return .search(keyword: activeQuery)
        }
        return selectedBaseMode
    }

    /// EH 的收藏响应有时不提供 pages，但设置中有登录后同步的各收藏夹计数。
    /// 使用该计数作为只读后备，让页码/最后一页在 pages=0 时仍能执行。
    private var maximumJumpPage: Int {
        var pageCount = viewModel.totalPages
        guard case .favorites(let slot) = effectiveMode else { return pageCount }

        let favoriteCount: Int
        if slot >= 0 {
            favoriteCount = AppSettings.shared.favCount(slot)
        } else {
            favoriteCount = (0..<10).reduce(into: 0) { result, index in
                result += AppSettings.shared.favCount(index)
            }
        }
        pageCount = max(pageCount, (favoriteCount + 49) / 50)
        if !viewModel.galleries.isEmpty { pageCount = max(pageCount, 1) }
        return pageCount
    }

    private var isEmptyDedicatedSearch: Bool {
        isDedicatedSearchPage
            && viewModel.submittedSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && viewModel.imageSearchURL == nil
            && viewModel.galleries.isEmpty
            && !viewModel.isLoading
    }

    private var activeSearchQuery: String {
        let submitted = viewModel.submittedSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if !submitted.isEmpty { return submitted }
        switch mode {
        case .search(let kw), .tag(let kw):
            return kw.trimmingCharacters(in: .whitespacesAndNewlines)
        default:
            return ""
        }
    }

    private var searchResultsHeading: String {
        if viewModel.imageSearchURL != nil {
            return AppLocalization.localized("以图搜图的搜索结果")
        }
        let query = activeSearchQuery
        if !query.isEmpty {
            return AppLocalization.format("「%@」的搜索结果", query)
        }
        if advancedSearch.hasActiveFilters {
            return AppLocalization.localized("筛选的搜索结果")
        }
        return AppLocalization.localized("搜索")
    }

    private var isShowingSearchResults: Bool {
        usesNativeSearch && !isEmptyDedicatedSearch
    }

    /// 当前信息流是否支持跳页（热门榜单为单页，不支持跳页）。
    private var supportsPageJump: Bool {
        if case .popular = selectedBaseMode { return false }
        return viewModel.imageSearchURL == nil
    }

    /// 搜索页与标签/关键词搜索结果页使用系统原生 `.searchable` 搜索框与全屏候选列表；
    /// 主页与订阅信息流迁移至原生导航栏与工具栏，不再叠加自定义悬浮顶栏。
    private var usesNativeSearch: Bool {
        if isDedicatedSearchPage { return true }
        if case .tag = mode { return true }
        if case .search = mode { return true }
        return false
    }

    private var usesNativeFeedToolbar: Bool {
        showsSearchControls && !usesNativeSearch
    }

    private var keepsSearchInCurrentPage: Bool {
        if usesNativeSearch { return true }
        if case .favorites = mode { return true }
        return gallerySearchNavigationAction == nil
    }

    private func submitSearch() {
        let query = viewModel.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        isSearchFocused = false
        if keepsSearchInCurrentPage {
            viewModel.searchWithAdvanced(advancedSearch)
        } else {
            gallerySearchNavigationAction?.search(query, advancedSearch)
        }
    }

    private func clearSearchText() {
        if isDedicatedSearchPage {
            viewModel.clearDedicatedSearch()
        } else {
            viewModel.searchText = ""
            viewModel.updateSuggestions()
        }
    }

    private func activateQuickSearch(_ record: QuickSearchRecord) {
        if keepsSearchInCurrentPage {
            viewModel.applyQuickSearch(record)
        } else {
            gallerySearchNavigationAction?.quickSearch(record)
        }
    }



    var body: some View {
        Group {
            if isEmbedded {
                // 嵌入模式: 仅展示列表，由父视图管理导航
                embeddedContent
            } else if isPushed {
                // 被推入导航栈时: 不创建自己的 NavigationStack，避免嵌套
                pushedContent
        } else if isRegularWidth {
            // iPadOS / macOS 独立模式: 双栏布局
            NavigationSplitView {
                NavigationStack(path: $sidebarPath) {
                    sidebarContent
                        .navigationTitle(navigationTitle)
                        .navigationDestination(for: TagSearchDestination.self) { dest in
                            // 标签点击推入的画廊列表 (对齐 Android: onTagClick → 叠加新列表)
                            GalleryListView(mode: .tag(keyword: dest.tag), selection: $selectedGallery)
                        }
                        .navigationDestination(for: UploaderSearchDestination.self) { dest in
                            GalleryListView(mode: .search(keyword: dest.keyword), selection: $selectedGallery)
                        }
                }
                .navigationSplitViewColumnWidth(min: 350, ideal: 400, max: 500)
            } detail: {
                // Detail 部分需要 NavigationStack 才能支持 navigationDestination
                NavigationStack {
                    if let gallery = selectedGallery {
                        GalleryDetailView(gallery: gallery)
                    } else {
                        ContentUnavailableView("选择画廊", systemImage: "photo.stack", description: Text("从左侧列表选择一个画廊"))
                    }
                }
                .environment(\.tagNavigationAction, TagNavigationAction { tag in
                    sidebarPath.append(TagSearchDestination(tag: tag))
                })
                .environment(\.uploaderSearchNavigationAction, UploaderSearchNavigationAction { keyword in
                    sidebarPath.append(UploaderSearchDestination(keyword: keyword))
                })
            }
        } else {
            // iPhone: 单栏布局
            compactContent
        }
        }
        .environment(\.imageSearchPresentationAction, ImageSearchPresentationAction { data in
            isSearchFocused = false
            imageSearchRoute = NativeImageSearchRoute(initialData: data)
        })
        .sheet(item: $imageSearchRoute) { route in
            NativeImageSearchView(initialData: route.initialData) { url in
                imageSearchRoute = nil
                if let action = gallerySearchNavigationAction?.imageSearch {
                    action(url)
                } else {
                    viewModel.loadImageSearch(url)
                }
            }
        }
        .task {
            // 异步执行 ViewModel 初始化 — 避免 .onAppear 同步变更 @Observable 导致 NavigationStack 多次更新
            viewModel.favSearchKeyword = favSearchKeyword
            viewModel.loadSearchHistory()
            if showsSearchControls {
                Task { await quickSearchModel.loadSearches() }
            }
            if isDedicatedSearchPage {
                await viewModel.restoreDedicatedSearchSession(into: advancedSearch)
            }
            if case .tag(let keyword) = mode, viewModel.searchText.isEmpty {
                viewModel.searchText = keyword
            }
            // 安全兜底: 确保数据加载在任何分支下都能触发
            if viewModel.galleries.isEmpty && !viewModel.isLoading && !isEmptyDedicatedSearch {
                viewModel.loadGalleries(mode: selectedBaseMode)
            }
        }
        .task(id: favSearchKeyword) {
            guard case .favorites = mode,
                  viewModel.favSearchKeyword != favSearchKeyword
            else { return }

            // 收藏搜索由父级唯一搜索框驱动；短暂防抖并让 SwiftUI 在
            // 关键字继续变化时自动取消旧任务。
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            viewModel.favSearchKeyword = favSearchKeyword
            await viewModel.refreshAsync(mode: mode)
        }
        .onChange(of: AppSettings.shared.gallerySite) { _, _ in
            if viewModel.imageSearchURL != nil {
                // Image-result URLs belong to the site that accepted the upload.
                // Do not silently reuse one under a different EH/EX selection.
                viewModel.clearDedicatedSearch()
            } else {
                viewModel.refresh(mode: selectedBaseMode)
            }
        }
        .onChange(of: primaryFeed) { _, newFeed in
            guard supportsPrimaryFeedSwitching else { return }
            isSearchFocused = false
            guard newFeed != .toplist else { return }
            viewModel.scrollPosition = nil
            viewModel.refresh(mode: newFeed.listMode)
        }
        .onChange(of: AppSettings.shared.defaultCategories) { _, _ in
            guard supportsFeedFilter, feedFilter.selectedCategories == nil else { return }
            viewModel.refresh(mode: selectedBaseMode)
        }
        .sheet(isPresented: $showFeedFilter) {
            FeedFilterSheet(state: feedFilter) {
                applyCurrentFeedFilter()
            }
            .adaptiveTrailingSheetPlacement()
        }
        .onChange(of: showAdvancedSearch) { _, isShowing in
            if !isShowing {
                // 高级搜索面板关闭时，静默保存参数到 ViewModel (不自动触发搜索)
                // 用户提交搜索或点击搜索按钮时才会使用这些参数
                viewModel.syncAdvancedSettings(advancedSearch)
            }
        }
        .onChange(of: isSearchFocused) { _, focused in
            if focused && !viewModel.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                viewModel.updateSuggestions()
            }
        }
        .onChange(of: viewModel.searchText) { _, newValue in
            if usesNativeSearch {
                if newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    if !viewModel.suggestions.isEmpty {
                        viewModel.updateSuggestions()
                    }
                } else {
                    viewModel.updateSuggestions()
                }
            }
        }
        .task(id: searchFocusRequest) {
            guard isDedicatedSearchPage, searchFocusRequest != 0 else { return }
            guard searchFocusRequest > 0 else {
                isSearchFocused = false
                return
            }
            // Wait until TabView has committed the destination hierarchy;
            // otherwise UIKit immediately resigns the new text field.
            await Task.yield()
            await Task.yield()
            isSearchFocused = true
        }
        .onChange(of: searchFocusRequest, initial: true) { _, request in
            guard isDedicatedSearchPage, request < 0 else { return }
            // Resigning focus must not wait for a `.task` hidden underneath a
            // pushed GalleryDetailView. Otherwise the history/suggestion layer
            // can remain above the newly loaded deep-search results.
            isSearchFocused = false
        }
        .onChange(of: searchNavigationResetRequest) { _, request in
            guard isDedicatedSearchPage, request != 0 else { return }
            withAnimation(.smooth(duration: 0.24)) {
                selectionBinding.wrappedValue = nil
                sidebarPath = NavigationPath()
            }
        }
        .focusedSceneValue(\.browserCommandActions, BrowserCommandActions(
            refresh: { viewModel.refresh(mode: effectiveMode) },
            focusSearch: focusSearchFromCommand,
            toggleDisplayMode: toggleGalleryDisplayMode
        ))
        .sheet(item: $favoritePickerGallery) { gallery in
            FavoriteSlotPicker(
                onSelect: { slot in
                    favoritePickerGallery = nil
                    addFavorite(gallery, to: slot)
                },
                onCancel: { favoritePickerGallery = nil }
            )
            #if os(iOS)
            .presentationDetents([.medium])
            .presentationDragIndicator(.visible)
            #endif
        }
    }

    // iPhone 布局
    private var compactContent: some View {
        NavigationStack(path: $compactDetailPath) {
            VStack(spacing: 0) {
                Group {
                    if viewModel.galleries.isEmpty && viewModel.errorMessage != nil && !viewModel.isLoading {
                        errorView
                    } else {
                        // 离线可用: 始终显示列表结构，加载指示器为内联行，不阻塞界面
                        galleryList
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle(navigationTitle)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.visible, for: .navigationBar)
            #endif
            .modifier(nativeSearchChromeModifier)
            .modifier(nativeFeedChromeModifier)
            .overlay {
                fullScreenSearchCandidatesOverlay
            }
            .task {
                // 在 NavigationStack 挂载完成后再恢复已打开的画廊，避免折叠/展开过渡期内同步写入 path 触发 UIKit 死锁。
                if let initialGallery = activeCompactSelection.wrappedValue,
                   compactDetailPath.last?.gid != initialGallery.gid {
                    compactDetailPath = [initialGallery]
                }
            }
            .onChange(of: compactDetailPath) { oldPath, newPath in
                let topGallery = newPath.last
                if let topGallery {
                    if activeCompactSelection.wrappedValue?.gid != topGallery.gid {
                        activeCompactSelection.wrappedValue = topGallery
                    }
                } else if !oldPath.isEmpty, activeCompactSelection.wrappedValue != nil {
                    activeCompactSelection.wrappedValue = nil
                }
            }
            .onChange(of: activeCompactSelection.wrappedValue?.gid) { _, newGID in
                if let newGallery = activeCompactSelection.wrappedValue, newGID != nil {
                    if compactDetailPath.last?.gid != newGallery.gid {
                        compactDetailPath = [newGallery]
                    }
                } else if !compactDetailPath.isEmpty {
                    compactDetailPath.removeAll()
                }
            }
            .sheet(isPresented: $showAdvancedSearch) {
                AdvancedSearchView(state: advancedSearch)
                    .adaptiveTrailingSheetPlacement()
            }
            .onChange(of: selectedQuickSearch) { _, newValue in
                if let search = newValue {
                    activateQuickSearch(search)
                    selectedQuickSearch = nil
                }
            }
        }
        // ★ 已移除 compactContent 级 .task — 避免与 body .task 重复加载，由 body .task 统一管理
        .sheet(isPresented: $viewModel.showJumpDialog) {
            jumpSheet
        }
        .alert("跳页", isPresented: $viewModel.showGoToDialog) {
            TextField("页码", text: $viewModel.goToPageInput)
                #if os(iOS)
                .keyboardType(.numberPad)
                #endif
            Button("取消", role: .cancel) { viewModel.goToPageInput = "" }
            Button("确定") {
                if let page = Int(viewModel.goToPageInput), page >= 1,
                   page <= maximumJumpPage {
                    viewModel.goToPage(
                        page - 1,
                        mode: effectiveMode,
                        knownTotalPages: maximumJumpPage
                    )
                }
                viewModel.goToPageInput = ""
            }
        } message: {
            Text("输入页码 (1-\(maximumJumpPage))")
        }
    }

    /// 被推入导航栈时的内容 — 不包装 NavigationStack，避免嵌套
    private var pushedContent: some View {
        VStack(spacing: 0) {
            Group {
                if viewModel.galleries.isEmpty && viewModel.errorMessage != nil && !viewModel.isLoading {
                    errorView
                } else {
                    galleryList
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle(navigationTitle)
        .centeredSecondaryNavigationTitle()
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .modifier(nativeSearchChromeModifier)
        .modifier(nativeFeedChromeModifier)
        .overlay {
            fullScreenSearchCandidatesOverlay
        }
        .sheet(isPresented: $showAdvancedSearch) {
            AdvancedSearchView(state: advancedSearch)
                .adaptiveTrailingSheetPlacement()
        }
        .onChange(of: selectedQuickSearch) { _, newValue in
            if let search = newValue {
                activateQuickSearch(search)
                selectedQuickSearch = nil
            }
        }
        .task {
            if viewModel.galleries.isEmpty && !isEmptyDedicatedSearch {
                viewModel.loadGalleries(mode: selectedBaseMode)
            }
        }
        .sheet(isPresented: $viewModel.showJumpDialog) {
            jumpSheet
        }
        .alert("跳页", isPresented: $viewModel.showGoToDialog) {
            TextField("页码", text: $viewModel.goToPageInput)
                #if os(iOS)
                .keyboardType(.numberPad)
                #endif
            Button("取消", role: .cancel) { viewModel.goToPageInput = "" }
            Button("确定") {
                if let page = Int(viewModel.goToPageInput), page >= 1,
                   page <= maximumJumpPage {
                    viewModel.goToPage(
                        page - 1,
                        mode: effectiveMode,
                        knownTotalPages: maximumJumpPage
                    )
                }
                viewModel.goToPageInput = ""
            }
        } message: {
            Text("输入页码 (1-\(maximumJumpPage))")
        }
    }

    private var navigationTitle: String {
        if usesNativeSearch {
            if case .tag = mode { return AppLocalization.localized("标签搜索") }
            return AppLocalization.localized("搜索")
        }
        if supportsPrimaryFeedSwitching {
            #if os(macOS)
            // macOS 首页由工具栏中的原生切换菜单承载当前栏目标题，避免与静态标题重复显示。
            return ""
            #else
            return primaryFeed.localizedTitle
            #endif
        }
        switch selectedBaseMode {
        case .home: return AppLocalization.localized("首页")
        case .subscription: return AppLocalization.localized("订阅")
        case .popular: return AppLocalization.localized("热门")
        case .search: return AppLocalization.localized("搜索")
        case .tag: return AppLocalization.localized("标签搜索")
        case .favorites: return AppLocalization.localized("收藏")
        }
    }

    @ViewBuilder
    private var activeInlineHeaderView: some View {
        if isShowingSearchResults {
            searchResultsBanner
        } else if supportsFeedFilter && feedFilter.hasActiveFilters {
            feedFilterBanner
        }
    }

    private var activeInlineHeaderAnyView: AnyView? {
        if isShowingSearchResults {
            return AnyView(searchResultsBanner)
        }
        if supportsFeedFilter && feedFilter.hasActiveFilters {
            return AnyView(feedFilterBanner)
        }
        return nil
    }

    private var galleryList: some View {
        Group {
            if isShowingTopListInPrimaryFeed {
                TopListView(selection: selectionBinding, overridesNavigationTitle: false)
            } else if isEmptyDedicatedSearch {
                dedicatedSearchLanding
            } else if galleryDisplayMode == .grid {
                navigationWaterfall
            } else {
                standardGalleryList
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationDestination(for: GalleryInfo.self) { gallery in
            GalleryDetailView(gallery: gallery)
                .id(gallery.gid)
        }
    }

    private func openCompactGallery(_ gallery: GalleryInfo) {
        activeCompactSelection.wrappedValue = gallery
        if compactDetailPath.last?.gid != gallery.gid {
            compactDetailPath = [gallery]
        }
    }

    private var navigationWaterfall: some View {
        let showJpn = AppSettings.shared.showJpnTitle
        let fixThumb = AppSettings.shared.fixThumbUrl
        let showRating = AppSettings.shared.showGalleryRating
        let showPages = AppSettings.shared.showGalleryPages
        return GalleryWaterfallView(
            galleries: displayedGalleries,
            topInset: externalTopInset,
            scrollPosition: nonObservingScrollPosition,
            showsContinueReading: {
                if case .home = selectedBaseMode { return true }
                return false
            }(),
            isLoading: viewModel.isLoading,
            hasMore: viewModel.hasMore,
            hasPreviousPage: viewModel.hasPreviousPage,
            scrollRetention: viewModel.scrollRetention,
            headerContent: activeInlineHeaderAnyView,
            onRefresh: { await viewModel.refreshOrLoadPrevious(mode: effectiveMode) },
            onLoadMore: { await viewModel.loadMore(mode: effectiveMode) }
        ) { gallery in
            Button {
                openCompactGallery(gallery)
            } label: {
                GalleryWaterfallCard(
                    gallery: gallery,
                    showJpnTitle: showJpn,
                    fixThumbUrl: fixThumb,
                    showRating: showRating,
                    showPages: showPages,
                    isSelected: false
                )
            }
            .buttonStyle(.plain)
            #if os(iOS)
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                GalleryWatchLaterSwipeButton(gallery: gallery)
                Button {
                    performFavoriteToggle(gallery)
                } label: {
                    Label(AppLocalization.localized(GalleryActionService.shared.isFavorited(gallery) ? "取消收藏" : "收藏"),
                          systemImage: GalleryActionService.shared.isFavorited(gallery) ? "heart.slash" : "heart")
                }
                .tint(.red)
            }
            #endif
        }
    }

    private var standardGalleryList: some View {
        // Perf P0-3: 一次性读取配置，避免每个 Row 重复读 UserDefaults
        let showJpn = AppSettings.shared.showJpnTitle
        let fixThumb = AppSettings.shared.fixThumbUrl
        let showRating = AppSettings.shared.showGalleryRating
        let showPages = AppSettings.shared.showGalleryPages
        return List {
            if externalTopInset > 0 {
                Color.clear
                    .frame(height: externalTopInset)
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }

            if activeInlineHeaderAnyView != nil {
                activeInlineHeaderView
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }

            // Fix F2-1: \u9996\u9875\u9876\u90e8\u663e\u793a\u201c\u7ee7\u7eed\u9605\u8bfb\u201d\u5361\u7247
            if case .home = selectedBaseMode {
                ContinueReadingCard()
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
            }

            if viewModel.hasPreviousPage {
                GalleryPreviousPageButton(isLoading: viewModel.isLoading) {
                    await viewModel.refreshOrLoadPrevious(mode: effectiveMode)
                }
                .listRowSeparator(.hidden)
            }

            // 内联加载指示器 (不阻塞界面，用户可正常操作其他 Tab 和功能)
            if viewModel.isLoading && viewModel.galleries.isEmpty {
                VStack(spacing: 8) {
                    ProgressView()
                    Text("正在加载…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 40)
                .listRowSeparator(.hidden)
            }

            ForEach(displayedGalleries, id: \.gid) { gallery in
                Group {
                    let isFavorited = GalleryActionService.shared.isFavorited(gallery)
                    Button {
                        openCompactGallery(gallery)
                    } label: {
                        GalleryRow(
                            gallery: gallery,
                            showJpnTitle: showJpn,
                            fixThumbUrl: fixThumb,
                            showRating: showRating,
                            showPages: showPages,
                            isSelected: false
                        )
                    }
                    .buttonStyle(.plain)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button {
                            performFavoriteToggle(gallery)
                        } label: {
                            Label(AppLocalization.localized(isFavorited ? "取消收藏" : "收藏"), systemImage: isFavorited ? "heart.slash" : "heart")
                        }
                        .tint(isFavorited ? .gray : .red)

                        GalleryWatchLaterSwipeButton(gallery: gallery)
                    }
                    .listRowInsets(EdgeInsets(top: 10, leading: 0, bottom: 10, trailing: 0))
                    .listRowSeparator(.hidden)
                }
                .id(gallery.gid)
                .modifier(GalleryScrollAnchorRow(retention: viewModel.scrollRetention, id: gallery.gid, isEnabled: viewModel.hasPreviousPage))
            }

            // 加载更多
            if viewModel.hasMore {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding()
                    .task {
                        await viewModel.loadMore(mode: effectiveMode)
                    }
                    .listRowSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        .scrollPosition(id: nonObservingScrollPosition)
        .modifier(GalleryScrollRetentionModifier(
            retention: viewModel.scrollRetention
        ))
        .scrollEdgeEffectStyle(.soft, for: .top)
        #if os(iOS)
        .scrollDismissesKeyboard(.immediately)
        #endif
        .refreshable {
            await viewModel.refreshOrLoadPrevious(mode: effectiveMode)
        }
    }

    // 嵌入模式内容（无导航包装器，用于三栏布局的 content 列）
    private var embeddedContent: some View {
        sidebarContent
            .navigationTitle(navigationTitle)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .modifier(nativeSearchChromeModifier)
            .modifier(nativeFeedChromeModifier)
            .task {
                if viewModel.galleries.isEmpty && !isEmptyDedicatedSearch {
                    viewModel.loadGalleries(mode: selectedBaseMode)
                }
            }
    }

    // iPad/Mac 侧边栏内容
    private var sidebarContent: some View {
        // Perf P0-3: 一次性读取配置
        let showJpn = AppSettings.shared.showJpnTitle
        let fixThumb = AppSettings.shared.fixThumbUrl
        let showRating = AppSettings.shared.showGalleryRating
        let showPages = AppSettings.shared.showGalleryPages
        let waterfallTopInset: CGFloat = externalTopInset
        return VStack(spacing: 0) {
            Group {
                if isShowingTopListInPrimaryFeed {
                    TopListView(selection: selectionBinding, overridesNavigationTitle: false)
                } else if isEmptyDedicatedSearch {
                    dedicatedSearchLanding
                } else if viewModel.galleries.isEmpty && viewModel.errorMessage != nil && !viewModel.isLoading {
                    errorView
                } else if galleryDisplayMode == .grid {
                    GalleryWaterfallView(
                        galleries: displayedGalleries,
                        topInset: waterfallTopInset,
                        scrollPosition: nonObservingScrollPosition,
                        showsContinueReading: false,
                        isLoading: viewModel.isLoading,
                        hasMore: viewModel.hasMore,
                        hasPreviousPage: viewModel.hasPreviousPage,
                        scrollRetention: viewModel.scrollRetention,
                        headerContent: activeInlineHeaderAnyView,
                        onRefresh: { await viewModel.refreshOrLoadPrevious(mode: effectiveMode) },
                        onLoadMore: { await viewModel.loadMore(mode: effectiveMode) }
                    ) { gallery in
                        Button {
                            selectionBinding.wrappedValue = gallery
                        } label: {
                            GalleryWaterfallCard(
                                gallery: gallery,
                                showJpnTitle: showJpn,
                                fixThumbUrl: fixThumb,
                                showRating: showRating,
                                showPages: showPages,
                                isSelected: selectionBinding.wrappedValue?.gid == gallery.gid
                            )
                        }
                        .buttonStyle(.plain)
                        #if os(iOS)
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            GalleryWatchLaterSwipeButton(gallery: gallery)
                            Button {
                                performFavoriteToggle(gallery)
                            } label: {
                                Label(AppLocalization.localized(GalleryActionService.shared.isFavorited(gallery) ? "取消收藏" : "收藏"),
                                      systemImage: GalleryActionService.shared.isFavorited(gallery) ? "heart.slash" : "heart")
                            }
                            .tint(.red)
                        }
                        #endif
                    }
                } else {
                    List(selection: feedSelectionID) {
                        if externalTopInset > 0 {
                            Color.clear
                                .frame(height: externalTopInset)
                                .listRowInsets(EdgeInsets())
                                .listRowSeparator(.hidden)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }

                        if activeInlineHeaderAnyView != nil {
                            activeInlineHeaderView
                                .listRowInsets(EdgeInsets())
                                .listRowBackground(Color.clear)
                                .listRowSeparator(.hidden)
                        }

                        if viewModel.hasPreviousPage {
                            GalleryPreviousPageButton(isLoading: viewModel.isLoading) {
                                await viewModel.refreshOrLoadPrevious(mode: effectiveMode)
                            }
                            .listRowSeparator(.hidden)
                        }

                        // 内联加载指示器 (不阻塞界面)
                        if viewModel.isLoading && viewModel.galleries.isEmpty {
                            VStack(spacing: 8) {
                                ProgressView()
                                Text("正在加载…")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 40)
                            .listRowSeparator(.hidden)
                        }

                        ForEach(displayedGalleries, id: \.gid) { gallery in
                            Group {
                                #if os(macOS)
                                GalleryRow(
                                    gallery: gallery,
                                    showJpnTitle: showJpn,
                                    fixThumbUrl: fixThumb,
                                    showRating: showRating,
                                    showPages: showPages,
                                    isSelected: selectionBinding.wrappedValue?.gid == gallery.gid
                                )
                                .tag(gallery.gid)
                                .listRowBackground(Color.clear)
                                .listRowInsets(EdgeInsets(top: 10, leading: 0, bottom: 10, trailing: 0))
                                .listRowSeparator(.hidden)
                                #else
                                let isFavorited = GalleryActionService.shared.isFavorited(gallery)
                                GalleryRow(
                                    gallery: gallery,
                                    showJpnTitle: showJpn,
                                    fixThumbUrl: fixThumb,
                                    showRating: showRating,
                                    showPages: showPages,
                                    isSelected: selectionBinding.wrappedValue?.gid == gallery.gid
                                )
                                    .tag(gallery.gid)
                                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                        Button {
                                            performFavoriteToggle(gallery)
                                        } label: {
                                            Label(AppLocalization.localized(isFavorited ? "取消收藏" : "收藏"), systemImage: isFavorited ? "heart.slash" : "heart")
                                        }
                                        .tint(isFavorited ? .gray : .red)

                                        GalleryWatchLaterSwipeButton(gallery: gallery)
                                    }
                                    .listRowInsets(EdgeInsets(top: 10, leading: 0, bottom: 10, trailing: 0))
                                    .listRowSeparator(.hidden)
                                #endif
                            }
                            .modifier(GalleryScrollAnchorRow(retention: viewModel.scrollRetention, id: gallery.gid, isEnabled: viewModel.hasPreviousPage))
                        }

                        if viewModel.hasMore {
                            ProgressView()
                                .frame(maxWidth: .infinity)
                                .padding()
                                .task {
                                    await viewModel.loadMore(mode: effectiveMode)
                                }
                        }
                    }
                    .scrollPosition(id: nonObservingScrollPosition)
                    .modifier(GalleryScrollRetentionModifier(
                        retention: viewModel.scrollRetention
                    ))
                    #if os(macOS)
                    // This is the content/feed column, not the app sidebar.
                    // Keep materials on navigation and controls; gallery
                    // content uses an opaque surface for legibility.
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .background(Color(nsColor: .windowBackgroundColor))
                    #else
                    // 在 NavigationSplitView 左侧栏中显式使用 plain 内容列表与纯色背景，
                    // 避免系统继承侧边栏圆角背景与额外水平留白。
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .background(Color(.systemBackground))
                    #endif
                    .scrollEdgeEffectStyle(.soft, for: .top)
                    .refreshable {
                        await viewModel.refreshOrLoadPrevious(mode: effectiveMode)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #if os(macOS)
        .background(Color(nsColor: .windowBackgroundColor))
        #endif
        .overlay {
            fullScreenSearchCandidatesOverlay
        }
        .sheet(isPresented: $showAdvancedSearch) {
            AdvancedSearchView(state: advancedSearch)
                .adaptiveTrailingSheetPlacement()
        }
        .onChange(of: selectedQuickSearch) { _, newValue in
            if let search = newValue {
                activateQuickSearch(search)
                selectedQuickSearch = nil
            }
        }
        .sheet(isPresented: $viewModel.showJumpDialog) {
            jumpSheet
        }
        .alert("跳页", isPresented: $viewModel.showGoToDialog) {
            TextField("页码", text: $viewModel.goToPageInput)
                #if os(iOS)
                .keyboardType(.numberPad)
                #endif
            Button("取消", role: .cancel) { viewModel.goToPageInput = "" }
            Button("确定") {
                if let page = Int(viewModel.goToPageInput), page >= 1,
                   page <= maximumJumpPage {
                    viewModel.goToPage(
                        page - 1,
                        mode: effectiveMode,
                        knownTotalPages: maximumJumpPage
                    )
                }
                viewModel.goToPageInput = ""
            }
        } message: {
            Text("输入页码 (1-\(maximumJumpPage))")
        }
    }

    /// 搜索结果顶部标题（「某某」的搜索结果）与已启用的高级筛选状态胶囊条。
    private var searchResultsBanner: some View {
        let chips = advancedSearch.activeFilterChips
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(searchResultsHeading)
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                Spacer(minLength: 0)
                if !chips.isEmpty {
                    Button("清除筛选") {
                        advancedSearch.reset()
                        viewModel.searchWithAdvanced(advancedSearch)
                    }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Color.accentColor)
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)

            if !chips.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(chips) { chip in
                            Button {
                                advancedSearch.removeFilter(chip.action)
                                viewModel.searchWithAdvanced(advancedSearch)
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: chip.systemImage)
                                        .font(.caption2)
                                    Text(chip.label)
                                        .font(.caption.weight(.medium))
                                        .lineLimit(1)
                                    Image(systemName: "xmark")
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .foregroundStyle(.primary)
                                .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .adaptiveGlassSurface(in: Capsule(), interactive: true, tint: Color.accentColor.opacity(0.18))
                            .accessibilityLabel("移除筛选：\(chip.label)")
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 2)
                }
                .scrollClipDisabled()
            }
        }
        .padding(.top, 8)
        .padding(.bottom, 6)
    }

    private var supportsFeedFilter: Bool {
        guard usesNativeFeedToolbar, !isShowingTopListInPrimaryFeed else { return false }
        switch selectedBaseMode {
        case .home, .subscription: return true
        default: return false
        }
    }

    private func applyCurrentFeedFilter() {
        viewModel.applyFeedFilter(
            languageTag: feedFilter.language.searchTag,
            categories: feedFilter.selectedCategories,
            minRating: feedFilter.minRating,
            mode: selectedBaseMode
        )
    }

    /// 首页与订阅信息流已启用的语言 / 类型 / 评分筛选胶囊条。
    private var feedFilterBanner: some View {
        let chips = feedFilter.activeChips
        return HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(chips) { chip in
                        Button {
                            feedFilter.removeFilter(chip.action)
                            applyCurrentFeedFilter()
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: chip.systemImage)
                                    .font(.caption2)
                                Text(chip.label)
                                    .font(.caption.weight(.medium))
                                    .lineLimit(1)
                                Image(systemName: "xmark")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .foregroundStyle(.primary)
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .adaptiveGlassSurface(in: Capsule(), interactive: true, tint: Color.accentColor.opacity(0.18))
                        .accessibilityLabel("移除筛选：\(chip.label)")
                    }
                }
                .padding(.leading, 16)
                .padding(.vertical, 2)
            }
            .scrollClipDisabled()

            Button("清除筛选") {
                feedFilter.reset()
                applyCurrentFeedFilter()
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(Color.accentColor)
            .buttonStyle(.plain)
            .padding(.trailing, 16)
        }
        .padding(.vertical, 6)
    }

    /// 主页与订阅信息流的原生导航栏工具栏修饰符（对齐 Apple HIG）。
    private var nativeFeedChromeModifier: NativeFeedChromeModifier {
        NativeFeedChromeModifier(
            isEnabled: usesNativeFeedToolbar,
            supportsPrimaryFeedSwitching: supportsPrimaryFeedSwitching,
            selectedFeedTitle: primaryFeed.localizedTitle,
            isHome: primaryFeed == .home,
            isPopular: primaryFeed == .popular,
            isTopList: primaryFeed == .toplist,
            supportsFeedFilter: supportsFeedFilter,
            isFeedFilterActive: feedFilter.hasActiveFilters,
            galleryDisplayMode: galleryDisplayMode,
            supportsPageJump: supportsPageJump,
            canJump: !viewModel.galleries.isEmpty,
            isLoading: viewModel.isLoading,
            reduceMotion: searchReduceMotion,
            backAction: contentRouteBackAction,
            onSelectHome: { primaryFeed = .home },
            onSelectPopular: { primaryFeed = .popular },
            onSelectTopList: { primaryFeed = .toplist },
            onOpenFeedFilter: { showFeedFilter = true },
            onRefresh: { viewModel.refresh(mode: effectiveMode) },
            onToggleDisplayMode: toggleGalleryDisplayMode,
            onJump: {
                if maximumJumpPage > 0 {
                    viewModel.showGoToDialog = true
                } else {
                    viewModel.showJumpDialog = true
                }
            }
        )
    }

    /// 搜索页原生 `.searchable` + 原生工具栏修饰符（对齐 Apple Books / 系统应用）。
    private var nativeSearchChromeModifier: NativeSearchChromeModifier {
        NativeSearchChromeModifier(
            isEnabled: usesNativeSearch,
            searchText: $viewModel.searchText,
            isPresented: $isSearchFocused,
            isAdvancedEnabled: advancedSearch.hasActiveFilters,
            galleryDisplayMode: galleryDisplayMode,
            canJump: !viewModel.galleries.isEmpty && viewModel.imageSearchURL == nil,
            backAction: contentRouteBackAction,
            onSubmit: submitSearch,
            onOpenImageSearch: {
                isSearchFocused = false
                imageSearchRoute = NativeImageSearchRoute(initialData: nil)
            },
            onOpenAdvancedSearch: {
                isSearchFocused = false
                showAdvancedSearch = true
            },
            onToggleDisplayMode: toggleGalleryDisplayMode,
            onJump: {
                if maximumJumpPage > 0 {
                    viewModel.showGoToDialog = true
                } else {
                    viewModel.showJumpDialog = true
                }
            }
        )
    }

    private var fullScreenSearchCandidates: some View {
        SearchRecordsPanelContent(
            vm: quickSearchModel,
            selectedSearch: $selectedQuickSearch,
            searchHistory: viewModel.searchHistory,
            currentSearch: viewModel.currentQuickSearchRecord(),
            searchText: viewModel.searchText,
            suggestions: viewModel.suggestions,
            onSelectHistory: { term in
                viewModel.searchText = term
                submitSearch()
            },
            onDeleteHistory: viewModel.removeSearchHistory,
            onClearHistory: viewModel.clearSearchHistory,
            onSelectSuggestion: { suggestion in
                viewModel.applySuggestion(suggestion)
            },
            onSubmitCurrentSearch: {
                submitSearch()
            },
            onDismiss: { isSearchFocused = false },
            canSaveCurrentSearch: viewModel.imageSearchURL == nil
        )
    }

    @ViewBuilder
    private var fullScreenSearchCandidatesOverlay: some View {
        if usesNativeSearch && isSearchFocused && !isEmptyDedicatedSearch {
            fullScreenSearchCandidates
                .zIndex(5)
        }
    }

    private func focusSearchFromCommand() {
        if keepsSearchInCurrentPage {
            isSearchFocused = true
        } else {
            isSearchFocused = false
            gallerySearchNavigationAction?.focusSearch()
        }
    }

    /// 空搜索页直接展示搜索历史与已保存搜索（排行榜已迁移至首页）。
    private var dedicatedSearchLanding: some View {
        fullScreenSearchCandidates
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var galleryDisplayMode: EhSettings.ListMode {
        AppSettings.shared.listMode
    }

    private func toggleGalleryDisplayMode() {
        isSearchFocused = false
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            AppSettings.shared.listMode = galleryDisplayMode == .list ? .grid : .list
        }
    }

    /// 列表收藏与详情页保持相同语义：“每次询问”会先展示收藏夹，
    /// 已设置默认收藏夹时才直接执行。这样滑动操作不会静默失败。
    private func performFavoriteToggle(_ gallery: GalleryInfo) {
        let service = GalleryActionService.shared
        if !service.isFavorited(gallery), AppSettings.shared.defaultFavSlot == -2 {
            favoritePickerGallery = gallery
            return
        }
        Task { await service.toggleFavorite(gallery) }
    }

    private func addFavorite(_ gallery: GalleryInfo, to slot: Int) {
        Task {
            do {
                if slot == -1 {
                    try await GalleryActionService.shared.addLocalFavorite(gallery: gallery)
                } else {
                    try await GalleryActionService.shared.addFavorite(
                        gid: gallery.gid,
                        token: gallery.token,
                        slot: slot
                    )
                }
                Haptics.success()
            } catch {
                ErrorHandler.shared.handle(error, context: "ListFavorite")
            }
        }
    }

    // MARK: - 跳页 Sheet (对齐 Android JumpDateSelector: 日期 / 快捷节点 双模式)

    /// 快捷跳转节点 (对齐 Android JumpDateSelector DATE_NODE_TYPE)
    private static let jumpNodes: [(label: String, value: String)] = [
        ("1 天", "1d"), ("3 天", "3d"),
        ("1 周", "1w"), ("2 周", "2w"),
        ("1 月", "1m"), ("6 月", "6m"),
        ("1 年", "1y"), ("2 年", "2y"),
    ]
    @State private var selectedJumpNode: String = "1d"

    private var jumpSheet: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    // 模式切换 (对齐 Android JumpDateSelector 的 toggle 按钮)
                    Picker("跳页模式", selection: $jumpUseQuickNode) {
                        Text("快捷跳转").tag(true)
                        Text("日期选择").tag(false)
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal)
                    .padding(.top, 8)

                    if jumpUseQuickNode {
                        // 快捷节点 (对齐 Android JumpDateSelector RadioGroup)
                        VStack(spacing: 12) {
                            Text("选择时间范围快速跳转")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)

                            LazyVGrid(columns: [
                                GridItem(.flexible()),
                                GridItem(.flexible()),
                            ], spacing: 10) {
                                ForEach(Self.jumpNodes, id: \.value) { node in
                                    Button {
                                        selectedJumpNode = node.value
                                    } label: {
                                        Text(node.label)
                                            .font(.body)
                                            .frame(maxWidth: .infinity)
                                            .padding(.vertical, 12)
                                            .background(
                                                selectedJumpNode == node.value
                                                    ? Color.accentColor.opacity(0.15)
                                                    : Color.secondary.opacity(0.08)
                                            )
                                            .foregroundStyle(
                                                selectedJumpNode == node.value
                                                    ? Color.accentColor
                                                    : .primary
                                            )
                                            .clipShape(RoundedRectangle(cornerRadius: 8))
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 8)
                                                    .stroke(
                                                        selectedJumpNode == node.value
                                                            ? Color.accentColor
                                                            : Color.clear,
                                                        lineWidth: 1.5
                                                    )
                                            )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal)
                        }
                    } else {
                        // 日期选择器 (对齐 Android JumpDateSelector DATE_PICKER_TYPE)
                        Text("选择日期跳转到对应时间的画廊")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)

                        DatePicker(
                            "跳转日期",
                            selection: $viewModel.jumpDate,
                            in: ...Date(),
                            displayedComponents: .date
                        )
                        .datePickerStyle(.graphical)
                        .padding(.horizontal)
                    }

                    // 前/后页快捷按钮 (仅收藏模式)
                    if viewModel.isFavoritesMode {
                        HStack(spacing: 16) {
                            if let prevHref = viewModel.prevHref {
                                Button {
                                    viewModel.showJumpDialog = false
                                    viewModel.goToFavoritesHref(prevHref, mode: effectiveMode)
                                } label: {
                                    Label("上一页", systemImage: "chevron.left")
                                }
                                .adaptiveGlassButton()
                            }
                            if let nextHref = viewModel.nextHref {
                                Button {
                                    viewModel.showJumpDialog = false
                                    viewModel.goToFavoritesHref(nextHref, mode: effectiveMode)
                                } label: {
                                    Label("下一页", systemImage: "chevron.right")
                                }
                                .adaptiveGlassButton()
                            }
                        }
                    }
                }
                .padding(.bottom, 16)
            }
            .navigationTitle("跳页")
            .centeredSecondaryNavigationTitle()
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { viewModel.showJumpDialog = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("跳转") {
                        viewModel.showJumpDialog = false
                        if jumpUseQuickNode {
                            viewModel.goToJump("jump=\(selectedJumpNode)", mode: effectiveMode)
                        } else {
                            viewModel.goToDate(viewModel.jumpDate, mode: effectiveMode)
                        }
                    }
                    .adaptiveGlassButton(prominent: true)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private var errorView: some View {
        VStack(spacing: 16) {
            Image(systemName: "wifi.exclamationmark")
                .font(.system(size: 48))
                .foregroundStyle(.secondary)
            Text(viewModel.errorMessage ?? "加载失败")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal)

            // 网络提示
            if let msg = viewModel.errorMessage,
               msg.contains("超时") || msg.contains("timed out") || msg.contains("连接") || msg.contains("域名") || msg.contains("DNS") {
                VStack(alignment: .leading, spacing: 6) {
                    Label("请确认 VPN / 代理已开启", systemImage: "lock.shield")
                    Label("可在设置中尝试开启域名前置", systemImage: "server.rack")
                    Label("检查 DNS 是否被污染", systemImage: "globe")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 32)
            }

            Button("重试") {
                viewModel.loadGalleries(mode: effectiveMode)
            }
            .adaptiveGlassButton()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}


/// 搜索页原生 `.searchable` 与系统工具栏修饰符：对齐 Apple Books / 系统应用的原生搜索交互。
private struct NativeSearchChromeModifier: ViewModifier {
    let isEnabled: Bool
    @Binding var searchText: String
    @Binding var isPresented: Bool
    let isAdvancedEnabled: Bool
    let galleryDisplayMode: EhSettings.ListMode
    let canJump: Bool
    let backAction: ContentRouteBackAction?
    let onSubmit: () -> Void
    let onOpenImageSearch: () -> Void
    let onOpenAdvancedSearch: () -> Void
    let onToggleDisplayMode: () -> Void
    let onJump: () -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        if isEnabled {
            content
                .searchable(
                    text: $searchText,
                    isPresented: $isPresented,
                    prompt: "搜索画廊、标签或上传者"
                )
                .onSubmit(of: .search, onSubmit)
                .toolbar {
                    if let backAction {
                        ToolbarItem(placement: .navigation) {
                            Button(action: backAction.perform) {
                                Label("返回", systemImage: "chevron.left")
                            }
                            .accessibilityIdentifier("gallery.search.back")
                        }
                    }

                    ToolbarItemGroup(placement: .primaryAction) {
                        Button(action: onOpenImageSearch) {
                            Label("以图搜图", systemImage: "photo")
                        }
                        .help("以图搜图")

                        Button(action: onOpenAdvancedSearch) {
                            Label(
                                "高级搜索",
                                systemImage: isAdvancedEnabled ? "slider.horizontal.3" : "line.3.horizontal.decrease.circle"
                            )
                        }
                        .tint(isAdvancedEnabled ? Color.accentColor : nil)
                        .help("高级搜索")

                        #if os(iOS)
                        Menu {
                            Button(action: onToggleDisplayMode) {
                                Label(
                                    AppLocalization.localized(galleryDisplayMode == .list ? "切换到瀑布流" : "切换到列表"),
                                    systemImage: galleryDisplayMode == .list ? "rectangle.grid.2x2" : "list.bullet"
                                )
                            }

                            Button(action: onJump) {
                                Label("跳页", systemImage: "arrow.up.arrow.down")
                            }
                            .disabled(!canJump)
                        } label: {
                            Label("更多", systemImage: "ellipsis.circle")
                        }
                        #else
                        Button(action: onToggleDisplayMode) {
                            Label(
                                AppLocalization.localized(galleryDisplayMode == .list ? "切换到瀑布流" : "切换到列表"),
                                systemImage: galleryDisplayMode == .list ? "rectangle.grid.2x2" : "list.bullet"
                            )
                        }
                        .help(AppLocalization.localized(galleryDisplayMode == .list ? "切换到瀑布流" : "切换到列表"))
                        .accessibilityIdentifier("gallery.display.toggle")

                        Button(action: onJump) {
                            Label("跳页", systemImage: "arrow.up.arrow.down")
                        }
                        .disabled(!canJump)
                        .help("跳页")
                        .accessibilityIdentifier("gallery.search.jump")
                        #endif
                    }
                }
        } else {
            content
        }
    }
}

/// 主页与订阅信息流的原生系统工具栏修饰符（对齐 Apple HIG）。
private struct NativeFeedChromeModifier: ViewModifier {
    let isEnabled: Bool
    let supportsPrimaryFeedSwitching: Bool
    let selectedFeedTitle: String
    let isHome: Bool
    let isPopular: Bool
    let isTopList: Bool
    let supportsFeedFilter: Bool
    let isFeedFilterActive: Bool
    let galleryDisplayMode: EhSettings.ListMode
    let supportsPageJump: Bool
    let canJump: Bool
    let isLoading: Bool
    let reduceMotion: Bool
    let backAction: ContentRouteBackAction?
    let onSelectHome: () -> Void
    let onSelectPopular: () -> Void
    let onSelectTopList: () -> Void
    let onOpenFeedFilter: () -> Void
    let onRefresh: () -> Void
    let onToggleDisplayMode: () -> Void
    let onJump: () -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        if isEnabled {
            content
                .toolbar {
                    if let backAction {
                        ToolbarItem(placement: .navigation) {
                            Button(action: backAction.perform) {
                                Label("返回", systemImage: "chevron.left")
                            }
                            .accessibilityIdentifier("gallery.search.back")
                        }
                    }

                    if supportsPrimaryFeedSwitching {
                        #if os(iOS)
                        ToolbarItem(placement: .principal) {
                            primaryFeedMenu
                        }
                        #else
                        ToolbarItem(placement: .navigation) {
                            macOSPrimaryFeedMenu
                        }
                        #endif
                    }

                    if !isTopList {
                        ToolbarItemGroup(placement: .primaryAction) {
                            #if os(macOS)
                            Button(action: onRefresh) {
                                Label("刷新", systemImage: "arrow.clockwise")
                            }
                            .disabled(isLoading)
                            .help("刷新")
                            #endif

                            if supportsFeedFilter {
                                Button(action: onOpenFeedFilter) {
                                    Label(
                                        "筛选",
                                        systemImage: isFeedFilterActive
                                            ? "line.3.horizontal.decrease.circle.fill"
                                            : "line.3.horizontal.decrease.circle"
                                    )
                                }
                                .tint(isFeedFilterActive ? Color.accentColor : nil)
                                .help("筛选语言、类型与评分")
                                .accessibilityIdentifier("gallery.feed.filter")
                            }

                            Button(action: onToggleDisplayMode) {
                                Label(
                                    AppLocalization.localized(galleryDisplayMode == .list ? "切换到瀑布流" : "切换到列表"),
                                    systemImage: galleryDisplayMode == .list ? "rectangle.grid.2x2" : "list.bullet"
                                )
                                .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                            }
                            .help(AppLocalization.localized(galleryDisplayMode == .list ? "切换到瀑布流" : "切换到列表"))
                            .accessibilityIdentifier("gallery.display.toggle")

                            if supportsPageJump {
                                Button(action: onJump) {
                                    Label("跳页", systemImage: "arrow.up.arrow.down")
                                }
                                .disabled(!canJump)
                                .help("跳页")
                                .accessibilityIdentifier("gallery.search.jump")
                            }
                        }
                    }
                }
        } else {
            content
        }
    }

    @ViewBuilder
    private var primaryFeedMenuItems: some View {
        Button(action: onSelectHome) {
            Label("首页", systemImage: isHome ? "checkmark" : "house")
        }
        Button(action: onSelectPopular) {
            Label("热门", systemImage: isPopular ? "checkmark" : "flame")
        }
        Button(action: onSelectTopList) {
            Label("排行榜", systemImage: isTopList ? "checkmark" : "chart.bar")
        }
    }

    private var primaryFeedMenu: some View {
        Menu {
            primaryFeedMenuItems
        } label: {
            HStack(spacing: 4) {
                Text(selectedFeedTitle)
                    .font(.headline)
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .help("切换首页、热门与排行榜")
        .accessibilityLabel("切换首页、热门与排行榜")
    }

    /// macOS 工具栏中的 Menu 会自动绘制单个系统下拉箭头，无需额外拼接 chevron.down。
    private var macOSPrimaryFeedMenu: some View {
        Menu {
            primaryFeedMenuItems
        } label: {
            Text(selectedFeedTitle)
                .font(.headline)
        }
        .help("切换首页、热门与排行榜")
        .accessibilityLabel("切换首页、热门与排行榜")
    }
}

#Preview {
    GalleryListView(mode: .home)
}
