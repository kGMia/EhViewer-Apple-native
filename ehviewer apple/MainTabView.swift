//
//  MainTabView.swift
//  ehviewer apple
//
//  主导航: TabView (iOS) / 三栏 NavigationSplitView (macOS)
//

import SwiftUI
import EhModels
import EhDatabase
import EhSettings
#if os(iOS)
import UIKit
#else
import AppKit
#endif

private struct SelectedMainTabKey: FocusedValueKey {
    typealias Value = Binding<MainTabView.Tab>
}

struct BrowserCommandActions {
    let refresh: () -> Void
    let focusSearch: () -> Void
    let toggleDisplayMode: () -> Void
}

struct MainNavigationActions {
    let openGallery: (GalleryInfo) -> Void
}

private struct BrowserCommandActionsKey: FocusedValueKey {
    typealias Value = BrowserCommandActions
}

private struct MainNavigationActionsKey: FocusedValueKey {
    typealias Value = MainNavigationActions
}

extension FocusedValues {
    var selectedMainTab: Binding<MainTabView.Tab>? {
        get { self[SelectedMainTabKey.self] }
        set { self[SelectedMainTabKey.self] = newValue }
    }

    var browserCommandActions: BrowserCommandActions? {
        get { self[BrowserCommandActionsKey.self] }
        set { self[BrowserCommandActionsKey.self] = newValue }
    }

    var mainNavigationActions: MainNavigationActions? {
        get { self[MainNavigationActionsKey.self] }
        set { self[MainNavigationActionsKey.self] = newValue }
    }
}

struct MainTabView: View {
    #if os(macOS)
    @AppStorage("showsMainWindowToolbar") private var showsMainWindowToolbar = false
    #endif

    @Environment(AppState.self) private var appState
    /// 每个窗口独立恢复上次所在页面；App Intent 的显式导航请求仍具有更高优先级。
    @SceneStorage("main.selectedTab") private var restoredSelectedTabRawValue = ""
    @SceneStorage("main.selectedGallery") private var restoredSelectedGalleryPayload = ""
    @State private var selectedTab: Tab = {
        let launchTab = Tab.fromLaunchPage(AppSettings.shared.launchPage)
        #if os(macOS)
        return launchTab
        #else
        return Tab.bottomTabSafe(launchTab)
        #endif
    }()
    /// “我的”子页由主导航持有，不再随横竖屏分支重建而回到收藏。
    @State private var selectedMoreSection: Tab?
    /// 剪贴板打开画廊 (iOS sheet 展示)
    @State private var clipboardGallery: GalleryInfo?
    @State private var selectedGallery: GalleryInfo? = Self.uiTestGallery
    @State private var searchViewModel = GalleryListViewModel()
    @State private var searchAdvancedState = AdvancedSearchState()
    @State private var homeViewModel = GalleryListViewModel()
    @State private var subscriptionViewModel = GalleryListViewModel()
    @State private var popularViewModel = GalleryListViewModel()
    @State private var contentRoutes: [ContentRoute] = []
    @State private var compactPath: [CompactDestination] = []
    @State private var intentReaderRoute: ReaderWindowRoute?
    @State private var splitVisibility: NavigationSplitViewVisibility = .all
    @AppStorage("main.preferredSidebarWidth") private var sidebarColumnWidth = 180.0
    @AppStorage("main.preferredFeedWidth") private var feedColumnWidth = 520.0
    private static var defaultCompactFeedColumn: NavigationSplitViewColumn {
        #if os(iOS)
        .sidebar
        #else
        .content
        #endif
    }
    @State private var preferredCompactColumn: NavigationSplitViewColumn = MainTabView.defaultCompactFeedColumn
    @State private var preservesSelectionDuringTabChange = false
    @State private var searchReturnContext: SearchReturnContext?
    @State private var dedicatedSearchFocusRequest = 0
    @State private var dedicatedSearchNavigationResetRequest = 0
    @State private var dedicatedSearchPresentationTask: Task<Void, Never>?
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var toolbarVerticalEdge: HorizontalEdge?
    #else
    @Environment(\.openWindow) private var openWindow
    @Environment(\.controlActiveState) private var controlActiveState
    @State private var macUsesCompactNavigation = false
    @State private var macLatestWindowWidth: CGFloat = 1200
    @State private var macResizeTransitionTask: Task<Void, Never>?
    #endif

    private enum ContentRoute: Hashable {
        case tag(String)
        case uploader(String)
        case search(String)

        var listMode: GalleryListView.ListMode {
            switch self {
            case .tag(let tag): return .tag(keyword: tag)
            case .uploader(let keyword): return .search(keyword: keyword)
            case .search(let keyword): return .search(keyword: keyword)
            }
        }
    }

    /// Root feeds and in-place search routes must not share SwiftUI state.
    /// Otherwise a popped tag route can leave its GalleryListView view model
    /// on screen, making the back button appear to do nothing.
    private enum ContentColumnIdentity: Hashable {
        case root(Tab)
        case route(ContentRoute)
    }

    /// macOS does not automatically collapse NavigationSplitView when its
    /// window becomes narrow. A real NavigationStack supplies the native
    /// single-column push/pop behavior in that size class.
    private enum CompactDestination: Hashable {
        case gallery(GalleryInfo)
        case content(ContentRoute)
    }

    private static var uiTestGallery: GalleryInfo? {
        #if os(macOS)
        guard let gidText = ProcessInfo.processInfo.environment["EH_UI_TEST_GALLERY_GID"],
              let gid = Int64(gidText) else { return nil }
        return GalleryInfo(
            gid: gid,
            token: "uitesttoken",
            title: "UI Test Gallery",
            category: .manga,
            pages: 3
        )
        #else
        return nil
        #endif
    }

    enum Tab: String, CaseIterable {
        case home = "首页"
        case search = "搜索"
        case subscription = "订阅"
        case popular = "热门"
        case toplist = "排行榜"
        case favorites = "收藏"
        case watchLater = "稍后再看"
        case downloads = "下载"
        case history = "历史"
        case settings = "设置"
        case more = "我的"

        var localizedTitle: String {
            AppLocalization.localized(rawValue)
        }

        var icon: String {
            switch self {
            case .home: return "house"
            case .search: return "magnifyingglass"
            case .subscription: return "star.bubble"
            case .popular: return "flame"
            case .toplist: return "chart.bar"
            case .favorites: return "heart"
            case .watchLater: return "bookmark"
            case .downloads: return "arrow.down.circle"
            case .history: return "clock"
            case .settings: return "gear"
            case .more: return "person.crop.circle"
            }
        }

        /// iOS 的四个一级入口。收藏、下载、历史和设置统一收纳在“我的”。
        static var defaultBottomTabs: [Tab] { [.home, .subscription, .more, .search] }

        /// “我的”中的个人内容与设置入口。
        static var accountTabs: [Tab] { [.favorites, .watchLater, .downloads, .history, .settings] }

        /// macOS 仍采用原生侧边栏；排行榜并入搜索页，不再重复占用入口。
        static var sidebarTabs: [Tab] {
            [.home, .search, .subscription, .favorites, .watchLater, .downloads, .history, .settings]
        }

        /// 启动页面设置映射
        static func fromLaunchPage(_ page: Int) -> Tab {
            switch page {
            case 1: return .popular
            case 2: return .toplist
            case 3: return .favorites
            case 4: return .downloads
            case 5: return .history
            case 6: return .subscription
            default: return .home
            }
        }

        /// 将旧启动页/深层链接映射到新的四入口导航。
        static func bottomTabSafe(_ tab: Tab) -> Tab {
            switch tab {
            case .favorites, .watchLater, .downloads, .history, .settings, .more:
                return .more
            case .search:
                return .search
            case .subscription:
                return .subscription
            case .home, .popular, .toplist:
                return .home
            }
        }
    }

    /// A metadata search temporarily leaves a gallery for the persistent
    /// Search section. Store the gallery and its section independently from
    /// the active selection so normal tab changes cannot lose the return path.
    private struct SearchReturnContext {
        let gallery: GalleryInfo
        let tab: Tab
    }

    var body: some View {
        Group {
            #if os(macOS)
            GeometryReader { geometry in
                Group {
                    if macUsesCompactNavigation {
                        compactMacView
                    } else {
                        adaptiveSplitView(isCompactWindow: false)
                    }
                }
                .onAppear {
                    macLatestWindowWidth = geometry.size.width
                    let initialCompact = !Self.forcesWideUITestNavigation
                        && (geometry.size.width < 900 || Self.forcesCompactUITestNavigation)
                    macUsesCompactNavigation = initialCompact
                    synchronizeNavigation(forCompactWindow: initialCompact)
                }
                .onChange(of: geometry.size.width) { _, newWidth in
                    macLatestWindowWidth = newWidth
                    scheduleMacNavigationModeUpdate(forWidth: newWidth)
                }
                .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndLiveResizeNotification)) { _ in
                    scheduleMacNavigationModeUpdate(forWidth: macLatestWindowWidth, immediate: true)
                }
            }
            #else
            GeometryReader { geometry in
                let layout = ResponsiveLayout(
                    size: geometry.size,
                    horizontalSizeClass: horizontalSizeClass
                )
                // 始终保持同一个静态 TabView 与原生 NavigationSplitView 宿主实例：
                // 折叠/半开/展开与旋转时由 UISplitViewController 原生过渡，不再销毁重建
                // NavigationStack 或动态增删 Tab，从根源消除详情页展开与阅读器旋转卡死，
                // 同时原生适配 iPhone Duo 铰链分栏与安全区。
                iOSAdaptiveTabView(containerSize: geometry.size)
                    .observeToolbarVerticalEdge($toolbarVerticalEdge)
                    .environment(\.responsiveLayout, layout)
            }
            // Keep the root layout's proposal independent from software-keyboard
            // avoidance. Otherwise focusing Search shortens GeometryReader and
            // can make a portrait iPad look wider than it is tall.
            .ignoresSafeArea(.keyboard, edges: .bottom)
            #endif
        }
        .accessibilityIdentifier("main.browser")
        .environment(
            \.gallerySearchNavigationAction,
            GallerySearchNavigationAction(
                focusSearch: openDedicatedSearchField,
                search: { query, advancedState in
                    openDedicatedSearch(query, advancedState: advancedState)
                },
                searchFromGallery: { query, gallery in
                    openDedicatedSearch(
                        query,
                        advancedState: nil,
                        returnContext: SearchReturnContext(gallery: gallery, tab: selectedTab)
                    )
                },
                quickSearch: openDedicatedQuickSearch,
                imageSearch: openDedicatedImageSearch
            )
        )
        .environment(
            \.readerPresentationAction,
            ReaderPresentationAction { route in
                intentReaderRoute = route
            }
        )
        .onChange(of: selectedTab) { _, newTab in
            restoredSelectedTabRawValue = newTab.rawValue
            if Tab.accountTabs.contains(newTab) {
                selectedMoreSection = newTab
            }
            if newTab != .search {
                searchReturnContext = nil
            }
            if preservesSelectionDuringTabChange {
                preservesSelectionDuringTabChange = false
                return
            }
            clearTransientNavigation()
        }
        .onChange(of: selectedGallery) { _, gallery in
            if gallery != nil {
                preferredCompactColumn = .detail
            } else {
                preferredCompactColumn = Self.defaultCompactFeedColumn
            }
            restoredSelectedGalleryPayload = Self.encodeRestoredGallery(gallery)
        }
        #if os(iOS)
        .onChange(of: preferredCompactColumn) { _, newColumn in
            if horizontalSizeClass == .compact && newColumn == .sidebar && selectedGallery != nil {
                selectedGallery = nil
            }
        }
        #endif
        .task {
            await searchViewModel.restoreDedicatedSearchSession(into: searchAdvancedState)
            if let gallery = appState.pendingIncomingGallery {
                appState.pendingIncomingGallery = nil
                openIncomingGallery(gallery)
            } else if let route = AppNavigationRequest.consumePendingReader() {
                openIntentReader(route)
            } else if let query = AppNavigationRequest.consumePendingSearch() {
                openIntentSearch(query)
            } else if let section = AppNavigationRequest.consumePending() {
                openIntentSection(section)
            } else if let restoredTab = Tab(rawValue: restoredSelectedTabRawValue) {
                #if os(macOS)
                selectedTab = restoredTab
                #else
                if Tab.accountTabs.contains(restoredTab) {
                    selectedMoreSection = restoredTab
                }
                selectedTab = Tab.bottomTabSafe(restoredTab)
                #endif
            } else {
                restoredSelectedTabRawValue = selectedTab.rawValue
            }
            // Allow a restored tab change to commit before presenting its
            // gallery. Otherwise the tab's onChange cleanup can erase the
            // detail selection a frame later.
            await Task.yield()
            if selectedGallery == nil,
               let restoredGallery = Self.decodeRestoredGallery(restoredSelectedGalleryPayload) {
                selectedGallery = restoredGallery
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: AppNavigationRequest.notification)) { _ in
            handleExternalNavigationRequest {
                guard let pendingSection = AppNavigationRequest.consumePending() else { return }
                openIntentSection(pendingSection)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: AppNavigationRequest.searchNotification)) { _ in
            handleExternalNavigationRequest {
                guard let pendingQuery = AppNavigationRequest.consumePendingSearch() else { return }
                openIntentSearch(pendingQuery)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: AppNavigationRequest.readerNotification)) { _ in
            handleExternalNavigationRequest {
                guard let pendingRoute = AppNavigationRequest.consumePendingReader() else { return }
                openIntentReader(pendingRoute)
            }
        }
        .onChange(of: appState.pendingIncomingGallery) { _, gallery in
            guard let gallery else { return }
            appState.pendingIncomingGallery = nil
            openIncomingGallery(gallery)
        }
        // Focused commands drive the native macOS and iPadOS 26 menu bars.
        .focusedSceneValue(\.selectedMainTab, $selectedTab)
        .focusedSceneValue(
            \.mainNavigationActions,
            MainNavigationActions(openGallery: openNavigationGallery)
        )
        .onReceive(NotificationCenter.default.publisher(for: .openGalleryFromClipboard)) { notification in
            guard let userInfo = notification.userInfo,
                  let gid = userInfo["gid"] as? Int64,
                  let token = userInfo["token"] as? String else { return }
            let gallery = GalleryInfo(gid: gid, token: token)
            openIncomingGallery(gallery)
        }
        #if os(iOS)
        .fullScreenCover(item: $intentReaderRoute) { route in
            ImageReaderView(
                gid: route.gid,
                token: route.token,
                pages: route.pages,
                previewSet: route.previewSet,
                initialPage: route.initialPage
            )
        }
        .sheet(item: $clipboardGallery) { gallery in
            NavigationStack {
                GalleryDetailView(gallery: gallery)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("关闭") { clipboardGallery = nil }
                        }
                    }
            }
        }
        #endif
    }

    private static func encodeRestoredGallery(_ gallery: GalleryInfo?) -> String {
        guard let gallery,
              let data = try? JSONEncoder().encode(gallery)
        else { return "" }
        return data.base64EncodedString()
    }

    private static func decodeRestoredGallery(_ payload: String) -> GalleryInfo? {
        guard !payload.isEmpty,
              let data = Data(base64Encoded: payload)
        else { return nil }
        return try? JSONDecoder().decode(GalleryInfo.self, from: data)
    }

    private func adaptiveSplitView(isCompactWindow: Bool) -> some View {
        NavigationSplitView(
            columnVisibility: $splitVisibility,
            preferredCompactColumn: $preferredCompactColumn
        ) {
            List(selection: Binding<Tab?>(
                get: { selectedTab },
                set: { if let tab = $0 { selectedTab = tab } }
            )) {
                ForEach(Tab.sidebarTabs, id: \.self) { tab in
                    Label(tab.localizedTitle, systemImage: tab.icon)
                        .tag(tab)
                        .accessibilityAddTraits(selectedTab == tab ? .isSelected : [])
                        .accessibilityIdentifier("sidebar.tab.\(tab.rawValue)")
                }
            }
            .accessibilityIdentifier("main.sidebar")
            .scrollEdgeEffectStyle(.soft, for: .top)
            .navigationTitle("EhViewer")
            .navigationSplitViewColumnWidth(min: 140, ideal: sidebarColumnWidth, max: 320)
            .onGeometryChange(for: Double.self) { Double($0.size.width.rounded()) } action: { width in
                if isAdjustingSplitDivider, width >= 160, width <= 320, sidebarColumnWidth != width {
                    sidebarColumnWidth = width
                }
            }
        } content: {
            adaptiveContentView
                .navigationSplitViewColumnWidth(min: 300, ideal: max(380, feedColumnWidth), max: 900)
                .onGeometryChange(for: Double.self) { Double($0.size.width.rounded()) } action: { width in
                    if isAdjustingSplitDivider, width >= 460, width <= 900, feedColumnWidth != width {
                        feedColumnWidth = width
                    }
                }
        } detail: {
            NavigationStack {
                Group {
                    if let gallery = selectedGallery {
                        GalleryDetailView(gallery: gallery)
                            .id(gallery.gid)
                            .environment(
                                \.galleryDetailBackAction,
                                isCompactWindow
                                    ? GalleryDetailBackAction {
                                        selectedGallery = nil
                                        preferredCompactColumn = .content
                                    }
                                    : nil
                            )
                            .navigationBarBackButtonHidden(isCompactWindow)
                    } else {
                        ContentUnavailableView("选择画廊", systemImage: "photo.stack", description: Text("从列表选择一个画廊"))
                    }
                }
            }
            .environment(\.tagNavigationAction, TagNavigationAction { tag in
                openDedicatedSearch(tag, advancedState: nil)
            })
            .environment(\.uploaderSearchNavigationAction, UploaderSearchNavigationAction { keyword in
                openDedicatedSearch(keyword, advancedState: nil)
            })
        }
        .navigationSplitViewStyle(.balanced)
        #if os(macOS)
        // Hiding windowToolbar also removes the system traffic lights.
        // Hide only its background so window controls remain available.
        .toolbarBackgroundVisibility(showsMainWindowToolbar ? .automatic : .hidden, for: .windowToolbar)
        #endif
    }

    /// Save user divider adjustments, never provisional launch geometry or a
    /// column compressed by resizing the window. Defaults survive a fresh scene.
    private var isAdjustingSplitDivider: Bool {
        #if os(macOS)
        guard let event = NSApp.currentEvent,
              event.type == .leftMouseDragged,
              let window = event.window else { return false }
        return !window.inLiveResize
        #else
        return false
        #endif
    }

    #if os(macOS)
    private static var forcesCompactUITestNavigation: Bool {
        ProcessInfo.processInfo.environment["EH_UI_TEST_COMPACT"] == "1"
    }

    private static var forcesWideUITestNavigation: Bool {
        ProcessInfo.processInfo.environment["EH_UI_TEST_WIDE"] == "1"
    }

    private var compactMacView: some View {
        NavigationStack(path: $compactPath) {
            compactMacRootContent(for: selectedTab)
                .navigationDestination(for: CompactDestination.self) { destination in
                    compactDestinationView(destination)
                }
        }
        .overlay(alignment: .bottomLeading) {
            if compactPath.isEmpty {
                compactSectionMenu
                    .padding(12)
            }
        }
        .toolbarBackgroundVisibility(
            showsMainWindowToolbar || !compactPath.isEmpty ? .automatic : .hidden,
            for: .windowToolbar
        )

    }

    @ViewBuilder
    private func compactMacRootContent(for tab: Tab) -> some View {
        switch tab {
        case .home:
            GalleryListView(
                mode: .home,
                selection: compactGallerySelection,
                persistentViewModel: homeViewModel
            )
        case .search:
            persistentSearchView(selection: compactGallerySelection)
        case .subscription:
            GalleryListView(
                mode: .subscription,
                selection: compactGallerySelection,
                persistentViewModel: subscriptionViewModel
            )
        case .popular:
            GalleryListView(
                mode: .popular,
                selection: compactGallerySelection,
                persistentViewModel: popularViewModel
            )
        case .toplist:
            TopListView(selection: compactGallerySelection)
        case .favorites:
            FavoritesView(selection: compactGallerySelection)
        case .watchLater:
            WatchLaterView(selection: compactGallerySelection)
        case .downloads:
            DownloadsView(isPushed: true)
        case .history:
            HistoryView(selection: compactGallerySelection)
        case .settings:
            SettingsView(isPushed: true)
        case .more:
            EmptyView()
        }
    }

    @ViewBuilder
    private func compactDestinationView(_ destination: CompactDestination) -> some View {
        switch destination {
        case .gallery(let gallery):
            GalleryDetailView(gallery: gallery)
                .id(gallery.gid)
                .environment(
                    \.galleryDetailBackAction,
                    GalleryDetailBackAction(perform: popCompactDestination)
                )
                .environment(\.tagNavigationAction, TagNavigationAction { tag in
                    openDedicatedSearch(tag, advancedState: nil)
                })
                .environment(\.uploaderSearchNavigationAction, UploaderSearchNavigationAction { keyword in
                    openDedicatedSearch(keyword, advancedState: nil)
                })
                .navigationBarBackButtonHidden(true)
                // NavigationStack destinations are transparent on macOS by
                // default; give the single-column detail an opaque surface so
                // the feed beneath cannot show through during/after the push.
                .background(Color(nsColor: .windowBackgroundColor).ignoresSafeArea())
                .accessibilityIdentifier("gallery.detail.compact")

        case .content(let route):
            Group {
                if case .search = route {
                    persistentSearchView(selection: compactGallerySelection)
                } else {
                    GalleryListView(mode: route.listMode, selection: compactGallerySelection)
                        .id(ContentColumnIdentity.route(route))
                }
            }
                .environment(
                    \.contentRouteBackAction,
                    ContentRouteBackAction { popCompactContentRoute(route) }
                )
                .navigationBarBackButtonHidden(true)
        }
    }

    private var compactSectionMenu: some View {
        Menu {
            ForEach(Tab.sidebarTabs, id: \.self) { tab in
                Button {
                    selectedTab = tab
                } label: {
                    Label(tab.localizedTitle, systemImage: tab.icon)
                }
            }
        } label: {
            Label(selectedTab.localizedTitle, systemImage: selectedTab.icon)
                .padding(.horizontal, 10)
                .frame(height: 34)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .capsule)
        .help("切换栏目")
    }

    private var compactGallerySelection: Binding<GalleryInfo?> {
        Binding(
            get: { selectedGallery },
            set: { gallery in
                guard let gallery else {
                    selectedGallery = nil
                    return
                }
                selectedGallery = gallery
                withAnimation(.smooth(duration: 0.28)) {
                    compactPath.append(.gallery(gallery))
                }
            }
        )
    }

    private func pushCompactContentRoute(_ route: ContentRoute) {
        pushContentRoute(route)
        selectedGallery = nil
        withAnimation(.smooth(duration: 0.28)) {
            compactPath.append(.content(route))
        }
    }

    private func popCompactContentRoute(_ route: ContentRoute) {
        guard compactPath.last == .content(route) else { return }
        withAnimation(.smooth(duration: 0.28)) {
            compactPath.removeLast()
            if contentRoutes.last == route {
                contentRoutes.removeLast()
            }
            synchronizeSelection(with: compactPath)
        }
    }

    private func popCompactDestination() {
        guard !compactPath.isEmpty else { return }
        withAnimation(.smooth(duration: 0.28)) {
            compactPath.removeLast()
            synchronizeSelection(with: compactPath)
        }
    }

    private func synchronizeSelection(with path: [CompactDestination]) {
        if case .gallery(let gallery) = path.last {
            selectedGallery = gallery
        } else {
            selectedGallery = nil
        }
    }

    private func scheduleMacNavigationModeUpdate(forWidth width: CGFloat, immediate: Bool = false) {
        let targetCompact: Bool
        if Self.forcesWideUITestNavigation {
            targetCompact = false
        } else if Self.forcesCompactUITestNavigation {
            targetCompact = true
        } else if macUsesCompactNavigation {
            targetCompact = width < 920
        } else {
            targetCompact = width < 880
        }
        guard targetCompact != macUsesCompactNavigation else {
            macResizeTransitionTask?.cancel()
            return
        }
        // 严禁在 AppKit 窗口实时拖拽缩放期间（inLiveResize == true）销毁重建 NavigationSplitView/NSTableView，
        // 否则会触发 SwiftUI TableViewListCore_Mac2 致命崩溃；等待 didEndLiveResizeNotification 后再安全切换。
        if NSApp.windows.contains(where: { $0.isVisible && $0.inLiveResize }) {
            macResizeTransitionTask?.cancel()
            return
        }
        macResizeTransitionTask?.cancel()
        macResizeTransitionTask = Task { @MainActor in
            if !immediate {
                try? await Task.sleep(for: .milliseconds(120))
            }
            guard !Task.isCancelled,
                  !NSApp.windows.contains(where: { $0.isVisible && $0.inLiveResize }),
                  targetCompact != macUsesCompactNavigation else { return }
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                macUsesCompactNavigation = targetCompact
            }
            synchronizeNavigation(forCompactWindow: targetCompact)
        }
    }

    private func synchronizeNavigation(forCompactWindow isCompact: Bool) {
        Task { @MainActor in
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                guard isCompact else {
                    if !compactPath.isEmpty { compactPath.removeAll() }
                    return
                }
                guard compactPath.isEmpty else { return }
                // Preserve both levels when narrowing a window with an open detail
                // inside tag/uploader search. Back should return to that same feed.
                var destinations: [CompactDestination] = []
                if let route = contentRoutes.last {
                    destinations.append(.content(route))
                }
                if let gallery = selectedGallery {
                    destinations.append(.gallery(gallery))
                }
                if !destinations.isEmpty {
                    compactPath = destinations
                }
            }
        }
    }
    #endif

    /// TabView 的 binding setter 在用户再次点按已选中的搜索 Tab 时仍会
    /// 收到赋值。借此触发自定义搜索框，而无需拦截平台控制器或替换系统
    /// Tab 行为。
    private var nativeTabSelection: Binding<Tab> {
        Binding(
            get: { selectedTab },
            set: { newTab in
                if newTab == .search && selectedTab == .search {
                    requestDedicatedSearchFocus(true)
                }
                if newTab == .more && (selectedTab != .more || selectedMoreSection != nil) {
                    // 用户主动进入或再次点按“我的”时回到清晰的入口页。
                    // 旋转和 App Intent 不经过这个 setter，因此仍会保留/直达子页。
                    selectedMoreSection = nil
                    selectedGallery = nil
                }
                selectedTab = newTab
            }
        )
    }

    #if os(iOS)
    /// 静态四入口 TabView + 原生 NavigationSplitView：
    /// - Tab 列表在折叠、半开、展开与旋转期间完全不变，避免 UITabBarController 过渡死锁；
    /// - 每个信息流栏目使用单个持久化 NavigationSplitView，在折叠态自动收起为单栏并保留
    ///   iPhone Duo 右侧原生导航栏与返回按钮，展开态与半开态由系统自动适配铰链与列宽安全区。
    private func iOSAdaptiveTabView(containerSize: CGSize) -> some View {
        TabView(selection: nativeTabSelection) {
            ForEach(Tab.defaultBottomTabs, id: \.self) { tab in
                SwiftUI.Tab(
                    tab.localizedTitle,
                    systemImage: tab.icon,
                    value: tab,
                    role: tab == .search ? .search : nil
                ) {
                    iOSTabDestination(for: tab, containerSize: containerSize)
                        .toolbarBackground(.hidden, for: .tabBar)
                }
            }
        }
        .tabViewStyle(.sidebarAdaptable)
        .tabViewSearchActivation(.searchTabSelection)
        .toolbarBackground(.hidden, for: .tabBar)
        .toolbar(removing: .sidebarToggle)
    }

    @ViewBuilder
    private func iOSTabDestination(for tab: Tab, containerSize: CGSize) -> some View {
        if tab == .more {
            MoreTabView(
                prefersSplitNavigation: AppSettings.shared.wideScreenListMode == 0
                    && horizontalSizeClass == .regular
                    && containerSize.width >= 780
                    && containerSize.width > containerSize.height,
                toolbarVerticalEdge: toolbarVerticalEdge,
                selectedSection: $selectedMoreSection,
                selectedGallery: $selectedGallery
            )
        } else if AppSettings.shared.wideScreenListMode == 0 {
            IOSAdaptiveFeedWorkspace(
                containerSize: containerSize,
                isActiveTab: selectedTab == tab,
                usesNativeNavigationBar: true,
                toolbarVerticalEdge: toolbarVerticalEdge,
                selectedGallery: $selectedGallery,
                onOpenTag: { tag in openDedicatedSearch(tag, advancedState: nil) },
                onOpenUploader: { keyword in openDedicatedSearch(keyword, advancedState: nil) }
            ) {
                adaptiveRootContent(for: tab)
            }
        } else {
            tabContent(tab)
        }
    }
    #endif

    @ViewBuilder
    private var adaptiveContentView: some View {
        ZStack {
            if let route = contentRoutes.last {
                Group {
                    if case .search = route {
                        persistentSearchView(selection: $selectedGallery)
                    } else {
                        GalleryListView(mode: route.listMode, selection: $selectedGallery)
                            .id(ContentColumnIdentity.route(route))
                    }
                }
                .environment(
                    \.contentRouteBackAction,
                    ContentRouteBackAction { popContentRoute(route) }
                )
            } else {
                adaptiveRootContent(for: selectedTab)
            }
        }
    }

    @ViewBuilder
    private func adaptiveRootContent(for tab: Tab) -> some View {
        switch tab {
        case .home:
            GalleryListView(
                mode: .home,
                selection: $selectedGallery,
                persistentViewModel: homeViewModel
            )
        case .search:
            persistentSearchView(selection: $selectedGallery)
        case .subscription:
            GalleryListView(
                mode: .subscription,
                selection: $selectedGallery,
                persistentViewModel: subscriptionViewModel
            )
        case .popular:
            GalleryListView(
                mode: .popular,
                selection: $selectedGallery,
                persistentViewModel: popularViewModel
            )
        case .toplist:
            TopListView(selection: $selectedGallery)
        case .favorites:
            FavoritesView(selection: $selectedGallery)
        case .watchLater:
            WatchLaterView(selection: $selectedGallery)
        case .downloads:
            DownloadsView(isPushed: true)
        case .history:
            HistoryView(selection: $selectedGallery)
        case .settings:
            SettingsView(isPushed: true)
        case .more:
            // macOS 不使用 "更多" 标签，不应出现
            EmptyView()
        }
    }

    private func pushContentRoute(_ route: ContentRoute) {
        guard contentRoutes.last != route else { return }
        withAnimation(.smooth(duration: 0.22)) {
            contentRoutes.append(route)
        }
    }

    private func handleExternalNavigationRequest(_ action: @escaping @MainActor () -> Void) {
        #if os(macOS)
        if controlActiveState == .inactive && NSApp.keyWindow != nil {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(30))
                action()
            }
            return
        }
        #endif
        action()
    }

    private func openIntentSection(_ section: EhViewerIntentSection) {
        let destination: Tab
        switch section {
        case .home: destination = .home
        case .favorites: destination = .favorites
        case .downloads: destination = .downloads
        case .history: destination = .history
        case .subscription: destination = .subscription
        case .settings: destination = .settings
        case .toplist:
            #if os(macOS)
            destination = .toplist
            #else
            destination = .home
            #endif
        #if os(macOS)
        case .popular: destination = .popular
        #endif
        }

        withAnimation(.smooth(duration: 0.22)) {
            #if os(iOS)
            if Tab.accountTabs.contains(destination) {
                selectedMoreSection = destination
                selectedTab = .more
            } else {
                selectedTab = destination
            }
            #else
            selectedTab = destination
            #endif
            clearTransientNavigation()
        }
    }

    private func openIntentSearch(_ query: String) {
        openDedicatedSearch(query, advancedState: nil)
    }

    @ViewBuilder
    private func persistentSearchView(selection: Binding<GalleryInfo?>) -> some View {
        let backAction: ContentRouteBackAction? = (searchReturnContext != nil || searchViewModel.canRestorePreviousDedicatedSearch)
            ? ContentRouteBackAction(perform: returnFromDedicatedSearch)
            : nil
        GalleryListView(
            mode: .search(keyword: ""),
            selection: selection,
            persistentViewModel: searchViewModel,
            persistentAdvancedSearch: searchAdvancedState,
            searchFocusRequest: dedicatedSearchFocusRequest,
            searchNavigationResetRequest: dedicatedSearchNavigationResetRequest
        )
        .accessibilityIdentifier("main.search")
        .environment(\.contentRouteBackAction, backAction)
    }

    @ViewBuilder
    private func persistentCompactSearchView() -> some View {
        let backAction: ContentRouteBackAction? = (searchReturnContext != nil || searchViewModel.canRestorePreviousDedicatedSearch)
            ? ContentRouteBackAction(perform: returnFromDedicatedSearch)
            : nil
        GalleryListView(
            mode: .search(keyword: ""),
            compactSelection: compactSelectionBinding(for: .search),
            persistentViewModel: searchViewModel,
            persistentAdvancedSearch: searchAdvancedState,
            searchFocusRequest: dedicatedSearchFocusRequest,
            searchNavigationResetRequest: dedicatedSearchNavigationResetRequest
        )
        .accessibilityIdentifier("main.search")
        .environment(\.contentRouteBackAction, backAction)
    }

    private func openDedicatedSearch(
        _ rawQuery: String,
        advancedState: AdvancedSearchState?,
        returnContext: SearchReturnContext? = nil
    ) {
        requestDedicatedSearchFocus(false)
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty || advancedState?.hasActiveFilters == true else {
            withAnimation(.smooth(duration: 0.22)) {
                selectedTab = .search
                clearTransientNavigation()
            }
            return
        }

        if selectedTab == .search {
            searchViewModel.pushDedicatedSearchStateIfNeeded(replacingWith: query)
        } else {
            // A search started from another primary section begins a new
            // navigation chain; do not expose stale Back levels from an older
            // visit to the Search tab.
            searchViewModel.discardDedicatedSearchNavigationHistory()
        }
        // Preserve the oldest origin. Deeper tag searches restore their prior
        // Search snapshots first, then the final Back returns to the gallery
        // from which the search chain originally began.
        if searchReturnContext == nil {
            searchReturnContext = returnContext
        }

        if let advancedState {
            searchAdvancedState.copyValues(from: advancedState)
        }

        // First expose the persistent Search root and pop any gallery owned by
        // its private NavigationStack. Starting the request only afterwards
        // prevents its results from being painted behind that destination.
        withAnimation(.smooth(duration: 0.22)) {
            selectedTab = .search
            clearTransientNavigation()
            dedicatedSearchNavigationResetRequest &+= 1
        }
        dedicatedSearchPresentationTask?.cancel()
        dedicatedSearchPresentationTask = Task { @MainActor in
            // Allow the tab switch and both the outer and Search-owned detail
            // stacks to commit their pop before publishing a new result set.
            // Without this boundary SwiftUI can render the response behind the
            // gallery that initiated a deep tag/uploader search.
            await Task.yield()
            await Task.yield()
            guard !Task.isCancelled else { return }
            searchViewModel.searchText = query
            searchViewModel.scrollPosition = nil
            searchViewModel.searchWithAdvanced(searchAdvancedState)
        }
    }

    private func openDedicatedImageSearch(_ url: URL) {
        requestDedicatedSearchFocus(false)
        if selectedTab == .search {
            searchViewModel.pushDedicatedSearchStateIfNeeded(replacingWith: url.absoluteString)
        } else {
            searchViewModel.discardDedicatedSearchNavigationHistory()
            searchReturnContext = nil
        }
        withAnimation(.smooth(duration: 0.22)) {
            selectedTab = .search
            clearTransientNavigation()
            dedicatedSearchNavigationResetRequest &+= 1
        }
        dedicatedSearchPresentationTask?.cancel()
        dedicatedSearchPresentationTask = Task { @MainActor in
            await Task.yield()
            await Task.yield()
            guard !Task.isCancelled else { return }
            searchViewModel.loadImageSearch(url)
        }
    }

    private func openDedicatedSearchField() {
        searchReturnContext = nil
        // Do not focus the Search tab while it is still hidden. UIKit would
        // grant and immediately revoke first responder during the TabView
        // transition, which appeared as a flash/refresh on portrait iPad.
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            selectedTab = .search
            clearTransientNavigation()
        }
        Task { @MainActor in
            await Task.yield()
            await Task.yield()
            requestDedicatedSearchFocus(true)
        }
    }

    private func openDedicatedQuickSearch(_ record: QuickSearchRecord) {
        guard let keyword = record.keyword?.trimmingCharacters(in: .whitespacesAndNewlines),
              !keyword.isEmpty
        else { return }
        requestDedicatedSearchFocus(false)
        searchReturnContext = nil
        searchViewModel.discardDedicatedSearchNavigationHistory()
        searchAdvancedState.copyValues(from: record)
        withAnimation(.smooth(duration: 0.22)) {
            selectedTab = .search
            clearTransientNavigation()
            dedicatedSearchNavigationResetRequest &+= 1
        }
        dedicatedSearchPresentationTask?.cancel()
        dedicatedSearchPresentationTask = Task { @MainActor in
            await Task.yield()
            await Task.yield()
            guard !Task.isCancelled else { return }
            searchViewModel.scrollPosition = nil
            searchViewModel.applyQuickSearch(record)
        }
    }

    private func requestDedicatedSearchFocus(_ shouldFocus: Bool) {
        let generation = abs(dedicatedSearchFocusRequest) + 1
        dedicatedSearchFocusRequest = shouldFocus ? generation : -generation
    }

    private func returnToSearchOriginGallery() {
        guard let context = searchReturnContext else { return }
        let changesTab = selectedTab != context.tab
        searchReturnContext = nil
        preservesSelectionDuringTabChange = changesTab

        withAnimation(.smooth(duration: 0.24)) {
            selectedTab = context.tab
            selectedGallery = context.gallery
            contentRoutes.removeAll()
            compactPath = [.gallery(context.gallery)]
            preferredCompactColumn = .detail
        }
    }

    private func returnFromDedicatedSearch() {
        dedicatedSearchPresentationTask?.cancel()
        let restored = searchViewModel.restorePreviousDedicatedSearch(into: searchAdvancedState)
        if restored {
            requestDedicatedSearchFocus(false)
            return
        }
        returnToSearchOriginGallery()
    }

    private func openIntentReader(_ route: ReaderWindowRoute) {
        #if os(macOS)
        openWindow(value: route)
        #else
        intentReaderRoute = route
        #endif
    }

    private func openIncomingGallery(_ gallery: GalleryInfo) {
        #if os(macOS)
        selectedGallery = gallery
        #else
        if horizontalSizeClass == .regular {
            selectedGallery = gallery
        } else {
            clipboardGallery = gallery
        }
        #endif
    }

    private func openNavigationGallery(_ gallery: GalleryInfo) {
        withAnimation(.smooth(duration: 0.22)) {
            if selectedTab != .history {
                preservesSelectionDuringTabChange = true
                selectedTab = .history
            }
            selectedGallery = gallery
            contentRoutes.removeAll()
            #if os(macOS)
            compactPath = [.gallery(gallery)]
            #endif
            preferredCompactColumn = .detail
        }
    }

    /// Clear every transient destination as one operation. Keeping this in a
    /// single place prevents a tab/search transition from leaving a stale
    /// detail selection in one layout mode but not another.
    private func clearTransientNavigation() {
        // TabView 会保留各栏目本身；只在确有临时导航状态时发布变更，避免
        // 每次点 Tab 都无意义地重算 NavigationStack / SplitView。
        if selectedGallery != nil { selectedGallery = nil }
        if !contentRoutes.isEmpty { contentRoutes.removeAll(keepingCapacity: true) }
        if !compactPath.isEmpty { compactPath.removeAll(keepingCapacity: true) }
        if preferredCompactColumn != Self.defaultCompactFeedColumn { preferredCompactColumn = Self.defaultCompactFeedColumn }
    }

    private func popContentRoute(_ route: ContentRoute) {
        guard let routeIndex = contentRoutes.lastIndex(of: route) else { return }
        withAnimation(.smooth(duration: 0.22)) {
            // Remove this route and any accidental duplicate/stale routes
            // above it, so a single back action always changes the page.
            contentRoutes.removeSubrange(routeIndex...)
            preferredCompactColumn = Self.defaultCompactFeedColumn
        }
    }

    private func compactSelectionBinding(for tab: Tab) -> Binding<GalleryInfo?> {
        Binding(
            get: { selectedTab == tab ? selectedGallery : nil },
            set: { newGallery in
                guard selectedTab == tab else { return }
                if selectedGallery?.gid != newGallery?.gid {
                    selectedGallery = newGallery
                }
            }
        )
    }

    @ViewBuilder
    private func tabContent(_ tab: Tab) -> some View {
        switch tab {
        case .home:
            GalleryListView(
                mode: AppSettings.shared.launchPage == 1 ? .popular : .home,
                compactSelection: compactSelectionBinding(for: .home),
                persistentViewModel: homeViewModel
            )
        case .search:
            persistentCompactSearchView()
        case .subscription:
            GalleryListView(
                mode: .subscription,
                compactSelection: compactSelectionBinding(for: .subscription),
                persistentViewModel: subscriptionViewModel
            )
        case .popular:
            GalleryListView(
                mode: .popular,
                compactSelection: compactSelectionBinding(for: .popular),
                persistentViewModel: popularViewModel
            )
        case .toplist:
            TopListView()
        case .favorites:
            FavoritesView()
        case .watchLater:
            WatchLaterView()
        case .downloads:
            DownloadsView()
        case .history:
            HistoryView()
        case .settings:
            SettingsView()
        case .more:
            MoreTabView(
                selectedSection: $selectedMoreSection,
                selectedGallery: $selectedGallery
            )
        }
    }
}


#if os(iOS)
/// 持久化单栈自适应分栏工作区：
/// - `feedPane` 始终是同一个 `NavigationStack` 实例，折展、半开、旋转时永不销毁重建，避免详情页过渡卡死；
/// - 遵循 Apple iPhone Duo 官方指南：当系统在右侧展示垂直导航栏（`toolbarVerticalEdge == .trailing`）且处于展开横屏时，
///   将信息流置于右侧、画廊详情置于左侧，与闭合外屏单手握持与导航栏位置保持完全连续；
/// - 在 iPad 或左侧多任务分屏下保持传统左信息流、右详情布局；半开时自动对齐铰链并全开恢复列宽。
private struct IOSAdaptiveFeedWorkspace<FeedContent: View>: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    /// 由外层已忽略软键盘安全区的容器传入，避免竖屏 iPad 弹出键盘时高度变矮被误判为横屏双栏。
    let containerSize: CGSize
    let isActiveTab: Bool
    var usesNativeNavigationBar: Bool = false
    let toolbarVerticalEdge: HorizontalEdge?
    @Binding var selectedGallery: GalleryInfo?
    let onOpenTag: (String) -> Void
    let onOpenUploader: (String) -> Void
    @ViewBuilder let feedContent: () -> FeedContent

    @State private var compactDetailPath: [GalleryInfo] = []

    var body: some View {
        GeometryReader { proxy in
            let effectiveSize = containerSize.width > 0 && containerSize.height > 0 ? containerSize : proxy.size
            let showsTwoColumns = horizontalSizeClass == .regular && effectiveSize.width >= 780 && effectiveSize.width > effectiveSize.height
            let placesFeedOnTrailing = showsTwoColumns
                && toolbarVerticalEdge == .trailing
                && effectiveSize.width >= effectiveSize.height
            let activeDivision: CGRect? = {
                if #available(iOS 27.1, *),
                   let division = proxy.reservedRegions(kind: .division).first(where: {
                       $0.isActive && $0.frame.width > 0 && $0.frame.height > 0
                   }) {
                    return division.frame
                }
                return nil
            }()
            let hasVerticalFold = activeDivision.map {
                $0.height > $0.width && $0.minX >= 240 && (proxy.size.width - $0.maxX) >= 240
            } ?? false

            let feedWidth: CGFloat = {
                if hasVerticalFold, let division = activeDivision {
                    if placesFeedOnTrailing {
                        return max(280, proxy.size.width - division.maxX)
                    } else {
                        return max(280, division.minX)
                    }
                }
                return min(max(proxy.size.width * 0.42, 360), 500)
            }()
            let dividerWidth = max(1, hasVerticalFold ? (activeDivision?.width ?? 1) : 1)

            let feedInnerEdge: Edge.Set = showsTwoColumns ? (placesFeedOnTrailing ? .leading : .trailing) : []
            let detailInnerEdge: Edge.Set = showsTwoColumns ? (placesFeedOnTrailing ? .trailing : .leading) : []

            let feedPane = NavigationStack(path: $compactDetailPath) {
                feedContent()
                    .resetInnerEdgeSafeArea(feedInnerEdge)
                    .toolbar(usesNativeNavigationBar ? .visible : .hidden, for: .navigationBar)
                    .navigationDestination(for: GalleryInfo.self) { gallery in
                        GalleryDetailView(gallery: gallery)
                            .id(gallery.gid)
                            .environment(
                                \.galleryDetailBackAction,
                                (showsTwoColumns || usesNativeNavigationBar)
                                    ? nil
                                    : GalleryDetailBackAction {
                                        if !compactDetailPath.isEmpty {
                                            compactDetailPath.removeLast()
                                        }
                                    }
                            )
                            .environment(\.tagNavigationAction, TagNavigationAction(navigate: onOpenTag))
                            .environment(\.uploaderSearchNavigationAction, UploaderSearchNavigationAction(navigate: onOpenUploader))
                    }
            }
            .background { Rectangle().fill(.background) }

            let detailPane = NavigationStack {
                Group {
                    if let gallery = selectedGallery {
                        GalleryDetailView(gallery: gallery)
                            .id(gallery.gid)
                    } else {
                        ContentUnavailableView(
                            "选择画廊",
                            systemImage: "photo.stack",
                            description: Text(placesFeedOnTrailing ? "从右侧信息流选择一个画廊" : "从左侧信息流选择一个画廊")
                        )
                    }
                }
                .resetInnerEdgeSafeArea(detailInnerEdge)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .toolbar(.hidden, for: .navigationBar)
            .environment(\.tagNavigationAction, TagNavigationAction(navigate: onOpenTag))
            .environment(\.uploaderSearchNavigationAction, UploaderSearchNavigationAction(navigate: onOpenUploader))

            let dividerView = ZStack {
                Color.clear.frame(width: dividerWidth)
                Divider()
            }
            .frame(width: dividerWidth)

            HStack(spacing: 0) {
                if showsTwoColumns && placesFeedOnTrailing {
                    detailPane
                        .ignoresSafeArea(.container, edges: .trailing)
                    dividerView
                }

                feedPane
                    .ignoresSafeArea(
                        .container,
                        edges: showsTwoColumns ? (placesFeedOnTrailing ? .leading : .trailing) : []
                    )
                    .frame(width: showsTwoColumns ? feedWidth : nil)
                    .frame(maxWidth: showsTwoColumns ? nil : .infinity, maxHeight: .infinity)

                if showsTwoColumns && !placesFeedOnTrailing {
                    dividerView
                    detailPane
                        .ignoresSafeArea(.container, edges: .leading)
                }
            }
            .onChange(of: showsTwoColumns, initial: true) { _, isTwoColumns in
                guard isActiveTab else { return }
                syncCompactPath(forTwoColumns: isTwoColumns)
            }
            .onChange(of: selectedGallery?.gid) { _, newGID in
                guard isActiveTab, !showsTwoColumns else { return }
                if let gallery = selectedGallery, newGID != nil {
                    if compactDetailPath.last?.gid != gallery.gid {
                        compactDetailPath = [gallery]
                    }
                } else if !compactDetailPath.isEmpty {
                    compactDetailPath.removeAll()
                }
            }
            .onChange(of: compactDetailPath) { oldPath, newPath in
                guard isActiveTab, !showsTwoColumns else { return }
                if let top = newPath.last {
                    if selectedGallery?.gid != top.gid {
                        selectedGallery = top
                    }
                } else if !oldPath.isEmpty, selectedGallery != nil {
                    // 交互式侧滑返回提交时延迟一个主线程周期再清空外层 selection，
                    // 避免手势落位瞬间触发外层重建并打断系统原生 pop 过渡动画。
                    Task { @MainActor in
                        await Task.yield()
                        if compactDetailPath.isEmpty, selectedGallery != nil {
                            selectedGallery = nil
                        }
                    }
                }
            }
        }
        .toolbar(removing: .sidebarToggle)
    }

    private func syncCompactPath(forTwoColumns isTwoColumns: Bool) {
        Task { @MainActor in
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                if isTwoColumns {
                    if !compactDetailPath.isEmpty {
                        compactDetailPath.removeAll()
                    }
                } else if let gallery = selectedGallery {
                    if compactDetailPath.last?.gid != gallery.gid {
                        compactDetailPath = [gallery]
                    }
                }
            }
        }
    }
}
#endif

#Preview {
    MainTabView()
        .environment(AppState())
}
