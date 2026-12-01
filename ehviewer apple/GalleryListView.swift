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

        var listMode: ListMode {
            switch self {
            case .home: return .home
            case .popular: return .popular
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
    @State private var imageSearchRoute: NativeImageSearchRoute?
    @State private var advancedSearch = AdvancedSearchState()
    @State private var selectedQuickSearch: QuickSearchRecord?
    @State private var quickSearchModel = QuickSearchViewModel()
    @State private var favoritePickerGallery: GalleryInfo?
    @State private var searchPanelKeyboardCommand: SearchPanelKeyboardCommand?
    @State private var selectedGallery: GalleryInfo?
    @State private var primaryFeed: PrimaryFeed
    @FocusState private var isSearchFocused: Bool
    @State private var searchTrailingWidth: CGFloat = 38
    @State private var searchFieldFrame: CGRect = .zero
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

    /// 对服务器返回了 simpleTags 的列表执行本地屏蔽；没有标签摘要的
    /// 列表样式保持原样，避免在信息不足时误删画廊。
    private var displayedGalleries: [GalleryInfo] {
        let blocked = Set(AppSettings.shared.blockedTags)
        let visible = viewModel.galleries.filter { gallery in
            guard !blocked.isEmpty,
                  let tags = gallery.simpleTags,
                  !tags.isEmpty
            else { return true }
            return tags.allSatisfy { !blocked.contains($0.lowercased()) }
        }
        return visible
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
    private var effectiveMode: ListMode {
        if !viewModel.searchText.isEmpty {
            if case .favorites = selectedBaseMode {
                // 收藏夹下搜索保持在收藏夹模式，搜索关键词通过 searchText 传递给 API
                return selectedBaseMode
            }
            return .search(keyword: viewModel.searchText)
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
            && viewModel.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && viewModel.galleries.isEmpty
    }

    private var keepsSearchInCurrentPage: Bool {
        if isDedicatedSearchPage { return true }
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
            viewModel.scrollPosition = nil
            viewModel.refresh(mode: newFeed.listMode)
        }
        .onChange(of: showAdvancedSearch) { _, isShowing in
            if !isShowing {
                // 高级搜索面板关闭时，静默保存参数到 ViewModel (不自动触发搜索)
                // 用户提交搜索或点击搜索按钮时才会使用这些参数
                viewModel.syncAdvancedSettings(advancedSearch)
            }
        }
        .onChange(of: isSearchFocused) { _, focused in
            if focused {
                viewModel.updateSuggestions()
            }
        }
        .onChange(of: viewModel.scrollPosition) { _, _ in
            if isDedicatedSearchPage {
                viewModel.scheduleDedicatedSearchPersistence()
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
            searchPanelKeyboardCommand = nil
        }
        .onChange(of: searchNavigationResetRequest, initial: true) { _, request in
            guard isDedicatedSearchPage, request != 0 else { return }
            // `task(id:)` may be deferred while NavigationStack is presenting
            // a detail destination. An observation callback is delivered to
            // the mounted root immediately, so the new result set can never
            // remain hidden behind the gallery that initiated it.
            withAnimation(.smooth(duration: 0.24)) {
                // In an embedded wide layout the visible detail is owned by
                // MainTabView, not this view's private state. Reset through the
                // effective binding so both compact and split layouts pop it.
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
            }
            .navigationTitle(navigationTitle)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
            .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.top } action: { top in
                if abs(measuredTopSafeArea - top) > 0.5 {
                    measuredTopSafeArea = top
                }
            }
            #endif
            .overlay(alignment: .top) {
                ZStack(alignment: .top) {
                    searchDismissBackdrop(topInset: 54 + floatingSearchExtraTopInset)
                    floatingSearchControls
                        .padding(.horizontal, floatingSearchHorizontalPadding)
                        .padding(.top, floatingSearchTopPadding)
                        .zIndex(3)
                    searchAuxiliaryOverlay
                        .padding(.top, 52 + floatingSearchExtraTopInset)
                        .zIndex(4)
                }
                .coordinateSpace(name: "gallerySearchOverlay")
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
        }
        .navigationTitle(navigationTitle)
        .centeredSecondaryNavigationTitle()
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .overlay(alignment: .top) {
            ZStack(alignment: .top) {
                searchDismissBackdrop(topInset: 54)
                floatingSearchControls
                    .padding(.horizontal, floatingSearchHorizontalPadding)
                    .padding(.top, 8)
                    .zIndex(3)
                searchAuxiliaryOverlay
                    .padding(.top, 58)
                    .zIndex(4)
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
        switch selectedBaseMode {
        case .home: return AppSettings.shared.gallerySite == .exHentai ? "ExHentai" : "E-Hentai"
        case .subscription: return AppLocalization.localized("订阅")
        case .popular: return AppLocalization.localized("热门")
        case .search(let kw): return kw.isEmpty
            ? AppLocalization.localized("搜索")
            : AppLocalization.format("搜索: %@", kw)
        case .tag: return AppLocalization.localized("标签搜索")  // 对齐 Android: 标签关键字显示在搜索框而非标题
        case .favorites: return AppLocalization.localized("收藏")
        }
    }

    private var galleryList: some View {
        Group {
            if isEmptyDedicatedSearch {
                dedicatedSearchLanding
            } else if galleryDisplayMode == .grid {
                navigationWaterfall
            } else {
                standardGalleryList
            }
        }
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
            topInset: (showsSearchControls ? 72 + floatingSearchExtraTopInset : 0) + externalTopInset,
            scrollPosition: $viewModel.scrollPosition,
            showsContinueReading: {
                if case .home = selectedBaseMode { return true }
                return false
            }(),
            isLoading: viewModel.isLoading,
            hasMore: viewModel.hasMore,
            hasPreviousPage: viewModel.hasPreviousPage,
            scrollRetention: viewModel.scrollRetention,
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
            if showsSearchControls || externalTopInset > 0 {
                Color.clear
                    .frame(height: (showsSearchControls ? 72 + floatingSearchExtraTopInset : 0) + externalTopInset)
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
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
                .modifier(GalleryScrollAnchorRow(retention: viewModel.scrollRetention, id: gallery.gid))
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
        .scrollPosition(id: $viewModel.scrollPosition)
        .modifier(GalleryScrollRetentionModifier(
            retention: viewModel.scrollRetention
        ))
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
        let waterfallTopInset: CGFloat = (showsSearchControls ? 72 + floatingSearchExtraTopInset : 0) + externalTopInset
        return VStack(spacing: 0) {
            Group {
                if isEmptyDedicatedSearch {
                    dedicatedSearchLanding
                } else if viewModel.galleries.isEmpty && viewModel.errorMessage != nil && !viewModel.isLoading {
                    errorView
                } else if galleryDisplayMode == .grid {
                    GalleryWaterfallView(
                        galleries: displayedGalleries,
                        topInset: waterfallTopInset,
                        scrollPosition: $viewModel.scrollPosition,
                        showsContinueReading: false,
                        isLoading: viewModel.isLoading,
                        hasMore: viewModel.hasMore,
                        hasPreviousPage: viewModel.hasPreviousPage,
                        scrollRetention: viewModel.scrollRetention,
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
                        // A real row is used instead of contentMargins because
                        // List may ignore scroll-content top margins. It
                        // keeps the first gallery clear of the floating search
                        // controls and naturally scrolls away with the feed.
                        if showsSearchControls || externalTopInset > 0 {
                            Color.clear
                                .frame(height: (showsSearchControls ? 72 + floatingSearchExtraTopInset : 0) + externalTopInset)
                                .listRowInsets(EdgeInsets())
                                .listRowSeparator(.hidden)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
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
                            .modifier(GalleryScrollAnchorRow(retention: viewModel.scrollRetention, id: gallery.gid))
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
                    .scrollPosition(id: $viewModel.scrollPosition)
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
        }
        #if os(macOS)
        .background(Color(nsColor: .windowBackgroundColor))
        #else
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.top } action: { top in
            if abs(measuredTopSafeArea - top) > 0.5 {
                measuredTopSafeArea = top
            }
        }
        #endif
        .overlay(alignment: .top) {
            if showsSearchControls {
                ZStack(alignment: .top) {
                    searchDismissBackdrop(topInset: 54 + floatingSearchExtraTopInset)
                        .zIndex(1)

                    floatingSearchControls
                        .padding(.horizontal, floatingSearchHorizontalPadding)
                        .padding(.top, floatingSearchTopPadding)
                        .zIndex(3)

                    searchAuxiliaryOverlay
                        .padding(.top, 52 + floatingSearchExtraTopInset)
                        .zIndex(4)
                }
                .coordinateSpace(name: "gallerySearchOverlay")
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

    /// Search and feed navigation float over the scrolling content on every
    /// platform. Liquid Glass keeps the field visually separate without
    /// introducing a fixed header band.
    private var floatingSearchControls: some View {
        GlassEffectContainer(spacing: 8) {
        HStack(spacing: 8) {
            if let contentRouteBackAction {
                Button(action: contentRouteBackAction.perform) {
                    Image(systemName: "chevron.left")
                        .frame(width: 38, height: 38)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .circle)
                .help("返回")
                .accessibilityIdentifier("gallery.search.back")
            }

            if supportsPrimaryFeedSwitching && !isSearchFocused {
                Menu {
                    Button {
                        primaryFeed = .home
                    } label: {
                        Label("首页", systemImage: primaryFeed == .home ? "checkmark" : "house")
                    }

                    Button {
                        primaryFeed = .popular
                    } label: {
                        Label("热门", systemImage: primaryFeed == .popular ? "checkmark" : "flame")
                    }
                } label: {
                    Image(systemName: primaryFeed == .home ? "house" : "flame")
                        .frame(width: 38, height: 38)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .circle)
                .help(AppLocalization.localized(primaryFeed == .home ? "切换到热门" : "切换到首页"))
                .accessibilityLabel("切换首页与热门")
            }

            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                searchFieldControl

                Button {
                    isSearchFocused = false
                    imageSearchRoute = NativeImageSearchRoute(initialData: nil)
                } label: {
                    Image(systemName: "photo")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 26, height: 30)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("以图搜图")
                .accessibilityLabel("以图搜图")

                Button {
                    if viewModel.searchText.isEmpty {
                        isSearchFocused = false
                        showAdvancedSearch = true
                    } else {
                        clearSearchText()
                    }
                } label: {
                    Image(systemName: viewModel.searchText.isEmpty
                          ? (advancedSearch.isEnabled ? "slider.horizontal.3" : "line.3.horizontal.decrease.circle")
                          : "xmark.circle.fill")
                        .symbolRenderingMode(.hierarchical)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(
                            viewModel.searchText.isEmpty && advancedSearch.isEnabled
                                ? Color.accentColor
                                : Color.secondary
                        )
                        .frame(width: 26, height: 30)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(AppLocalization.localized(viewModel.searchText.isEmpty ? "高级搜索" : "清除搜索"))
                .accessibilityLabel(AppLocalization.localized(viewModel.searchText.isEmpty ? "高级搜索" : "清除搜索"))
            }
            .padding(.horizontal, 12)
            #if os(macOS)
            .frame(height: 38)
            #else
            .frame(height: 40)
            #endif
            .frame(maxWidth: .infinity)
            .contentShape(Capsule())
            .onTapGesture { focusSearchFromCommand() }
            .glassEffect(.regular.interactive(), in: .capsule)
            .overlay(
                Capsule().stroke(
                    isSearchFocused ? Color.accentColor.opacity(0.55) : Color.clear,
                    lineWidth: 1.5
                )
            )
            .onGeometryChange(for: CGRect.self) { proxy in
                proxy.frame(in: .named("gallerySearchOverlay"))
            } action: { frame in
                if abs(frame.width - searchFieldFrame.width) > 1 || abs(frame.minX - searchFieldFrame.minX) > 1 {
                    searchFieldFrame = frame
                }
            }

            Button {
                if isSearchFocused {
                    isSearchFocused = false
                } else {
                    toggleGalleryDisplayMode()
                }
            } label: {
                Image(systemName: isSearchFocused ? "xmark" :
                        (galleryDisplayMode == .list ? "rectangle.grid.2x2" : "list.bullet"))
                    .contentTransition(searchReduceMotion ? .identity : .symbolEffect(.replace))
                    .frame(width: 38, height: 38)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .circle)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: {
                searchTrailingWidth = $0
            }
            .help(AppLocalization.localized(isSearchFocused ? "结束搜索输入" :
                    (galleryDisplayMode == .list ? "切换到瀑布流" : "切换到列表")))
            .accessibilityLabel(AppLocalization.localized(isSearchFocused ? "结束搜索输入" :
                    (galleryDisplayMode == .list ? "切换到瀑布流" : "切换到列表")))
            .accessibilityIdentifier(isSearchFocused ? "gallery.search.dismiss" : "gallery.display.toggle")

            if !isSearchFocused {
                Button {
                    if maximumJumpPage > 0 {
                        viewModel.showGoToDialog = true
                    } else {
                        viewModel.showJumpDialog = true
                    }
                } label: {
                    Image(systemName: "arrow.up.arrow.down")
                        .frame(width: 38, height: 38)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .circle)
                .disabled(viewModel.galleries.isEmpty || viewModel.imageSearchURL != nil)
                .help("跳页")
                .accessibilityIdentifier("gallery.search.jump")
                .transition(searchReduceMotion ? .opacity : .scale(scale: 0.85).combined(with: .opacity))
            }
        }
        }
        .animation(searchReduceMotion ? nil : .spring(duration: 0.36, bounce: 0.24), value: isSearchFocused)
    }

    private func searchRecordsPanel(maximumHeight: CGFloat) -> some View {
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
            onSelectSuggestion: { suggestion in
                viewModel.applySuggestion(suggestion)
            },
            onSubmitCurrentSearch: {
                submitSearch()
            },
            onDismiss: { isSearchFocused = false },
            keyboardCommand: searchPanelKeyboardCommand,
            canSaveCurrentSearch: viewModel.imageSearchURL == nil,
            maximumHeight: maximumHeight
        )
    }

    @ViewBuilder
    private var searchFieldControl: some View {
        #if os(iOS)
        if keepsSearchInCurrentPage {
            interactiveSearchField
        } else {
            Button(action: focusSearchFromCommand) {
                Text(viewModel.searchText.isEmpty ? "搜索" : viewModel.searchText)
                    .foregroundStyle(viewModel.searchText.isEmpty ? .secondary : .primary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("打开搜索")
            .accessibilityIdentifier("gallery.search.field")
        }
        #else
        interactiveSearchField
        #endif
    }

    private var interactiveSearchField: some View {
        TextField("搜索", text: $viewModel.searchText)
            .textFieldStyle(.plain)
            .focused($isSearchFocused)
            .onSubmit { submitSearch() }
            .onChange(of: viewModel.searchText) { _, _ in
                viewModel.updateSuggestions()
            }
            #if os(macOS)
            .onKeyPress(.downArrow) {
                sendSearchPanelCommand(.next)
                return .handled
            }
            .onKeyPress(.upArrow) {
                sendSearchPanelCommand(.previous)
                return .handled
            }
            .onKeyPress(.return) {
                sendSearchPanelCommand(.confirm)
                return .handled
            }
            .onKeyPress(.escape) {
                isSearchFocused = false
                return .handled
            }
            #else
            .submitLabel(.search)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            #endif
            .accessibilityIdentifier("gallery.search.field")
    }

    private func focusSearchFromCommand() {
        if keepsSearchInCurrentPage {
            isSearchFocused = true
        } else {
            isSearchFocused = false
            gallerySearchNavigationAction?.focusSearch()
        }
    }

    /// 空搜索页承载排行榜；聚焦搜索框时，统一的历史与候选面板覆盖在其上。
    private var dedicatedSearchLanding: some View {
        TopListView(selection: selectionBinding)
            .padding(.top, showsSearchControls ? 64 : 0)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var searchAuxiliaryOverlay: some View {
        ZStack(alignment: .top) {
            if isSearchFocused {
                GeometryReader { geometry in
                    let sideInset: CGFloat = 8
                    let hasMeasuredField = searchFieldFrame.width > 60
                    let panelWidth: CGFloat = hasMeasuredField
                        ? max(220, searchFieldFrame.width - sideInset * 2)
                        : max(220, geometry.size.width - searchTrailingWidth - 40)
                    let leadingOffset: CGFloat = hasMeasuredField
                        ? max(10, searchFieldFrame.minX + sideInset)
                        : (contentRouteBackAction == nil ? 0 : 46) + 18

                    HStack(spacing: 0) {
                        searchRecordsPanel(maximumHeight: min(340, max(160, geometry.size.height - 16)))
                            .frame(width: panelWidth, alignment: .top)
                        Spacer(minLength: 0)
                    }
                    .padding(.leading, leadingOffset)
                }
                .transition(
                    searchReduceMotion
                        ? .opacity
                        : .asymmetric(
                            insertion: .opacity.combined(with: .scale(scale: 0.94, anchor: .top)),
                            removal: .opacity.combined(with: .scale(scale: 0.97, anchor: .top))
                        )
                )
            }
        }
        .animation(searchReduceMotion ? nil : .spring(duration: 0.38, bounce: 0.26), value: isSearchFocused)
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

    @ViewBuilder
    private func searchDismissBackdrop(topInset: CGFloat) -> some View {
        if isSearchFocused {
            VStack(spacing: 0) {
                Color.clear
                    .frame(height: topInset)
                    .contentShape(Rectangle())
                    .onTapGesture { isSearchFocused = false }

                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { isSearchFocused = false }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func sendSearchPanelCommand(_ action: SearchPanelKeyboardAction) {
        searchPanelKeyboardCommand = SearchPanelKeyboardCommand(action: action)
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
                                .buttonStyle(.bordered)
                            }
                            if let nextHref = viewModel.nextHref {
                                Button {
                                    viewModel.showJumpDialog = false
                                    viewModel.goToFavoritesHref(nextHref, mode: effectiveMode)
                                } label: {
                                    Label("下一页", systemImage: "chevron.right")
                                }
                                .buttonStyle(.bordered)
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
            .buttonStyle(.bordered)
        }
    }
}


#Preview {
    GalleryListView(mode: .home)
}
