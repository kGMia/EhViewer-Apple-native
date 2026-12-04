//
//  ImageReaderView.swift
//  ehviewer apple
//
//  Reader 2.0 — 沉浸式阅读体验
//  支持: 翻页/滚动模式、双页排版 (iPad/Mac)、模糊氛围背景、沉浸式工具栏
//  手势: 边缘侧滑返回、点击翻页、双击缩放、键盘/滚轮导航
//

import SwiftUI
import EhModels
import EhSpider
import EhSettings
import EhDatabase
import EhDownload
import Translation
import Vision
#if os(iOS)
import Photos
#endif
#if canImport(UIKit)
import UIKit
#endif

// MARK: - 跨平台图片 → Image 辅助

#if os(iOS)
private func nativeImage(_ img: UIImage) -> Image { Image(uiImage: img) }
#else
import AppKit
import UniformTypeIdentifiers
private func nativeImage(_ img: NSImage) -> Image { Image(nsImage: img) }
#endif

/// Cross-platform navigation payload. macOS uses it as a WindowGroup value,
/// while iOS uses the same Codable route for App Intents and full-screen presentation.
struct ReaderWindowRoute: Codable, Hashable, Identifiable {
    let id: UUID
    let gid: Int64
    let token: String
    let pages: Int
    let previewSet: PreviewSet?
    let initialPage: Int?

    init(
        gid: Int64,
        token: String,
        pages: Int,
        previewSet: PreviewSet?,
        initialPage: Int?
    ) {
        id = UUID()
        self.gid = gid
        self.token = token
        self.pages = pages
        self.previewSet = previewSet
        self.initialPage = initialPage
    }
}

/// iOS/iPadOS 的阅读器统一由主导航根节点呈现。详情页会在横竖屏切换时
/// 由单栏/双栏容器重建；若 fullScreenCover 挂在详情页上，宿主销毁会
/// 连带关闭阅读器。根级动作让呈现状态不再依赖某个临时页面。
struct ReaderPresentationAction {
    let present: @MainActor (ReaderWindowRoute) -> Void
}

private struct ReaderPresentationActionKey: EnvironmentKey {
    static let defaultValue: ReaderPresentationAction? = nil
}

extension EnvironmentValues {
    var readerPresentationAction: ReaderPresentationAction? {
        get { self[ReaderPresentationActionKey.self] }
        set { self[ReaderPresentationActionKey.self] = newValue }
    }
}

#if os(macOS)
struct ReaderCommandActions {
    let leftArrow: () -> Void
    let rightArrow: () -> Void
    let previousPage: () -> Void
    let nextPage: () -> Void
    let exit: () -> Void
    let toggleFullscreen: () -> Void
}

private struct ReaderCommandActionsKey: FocusedValueKey {
    typealias Value = ReaderCommandActions
}

extension FocusedValues {
    var readerCommandActions: ReaderCommandActions? {
        get { self[ReaderCommandActionsKey.self] }
        set { self[ReaderCommandActionsKey.self] = newValue }
    }
}
#endif

// MARK: - ImageReaderView

/// 设置窗口与已打开阅读器之间的轻量同步快照。只包含会影响当前界面的值，
/// 避免把 UserDefaults 查询放进翻页和滚动热路径。
private struct ReaderRuntimeSettings: Equatable {
    let readingDirection: Int
    let pageScaling: Int
    let startPosition: Int
    let keepScreenOn: Bool
    let fullscreen: Bool
    let showClock: Bool
    let showProgress: Bool
    let showBattery: Bool
    let showPageInterval: Bool
    let backgroundMode: Int
}

enum ReaderBackgroundMode: Int, CaseIterable {
    case ambient = 0
    case pureBlack = 1

    var label: String {
        switch self {
        case .ambient: AppLocalization.localized("页面氛围色")
        case .pureBlack: AppLocalization.localized("纯黑")
        }
    }

    var icon: String {
        switch self {
        case .ambient: "circle.lefthalf.filled"
        case .pureBlack: "circle.fill"
        }
    }
}

enum ReaderFilterPreset: Int, CaseIterable {
    case none = 0
    case warm = 1
    case sepia = 2
    case grayscale = 3
    case nightDim = 4
    case invert = 5

    var label: String {
        switch self {
        case .none: AppLocalization.localized("原图")
        case .warm: AppLocalization.localized("护眼暖色")
        case .sepia: AppLocalization.localized("纸质柔和")
        case .grayscale: AppLocalization.localized("黑白漫画")
        case .nightDim: AppLocalization.localized("夜间柔光")
        case .invert: AppLocalization.localized("反色夜间")
        }
    }

    var icon: String {
        switch self {
        case .none: "photo"
        case .warm: "sun.horizon"
        case .sepia: "book.pages"
        case .grayscale: "circle.lefthalf.striped.horizontal"
        case .nightDim: "moon"
        case .invert: "circle.righthalf.filled"
        }
    }

    var supportsIntensity: Bool {
        switch self {
        case .warm, .sepia, .nightDim: true
        default: false
        }
    }
}

private struct ReaderImageFilterModifier: ViewModifier {
    let preset: ReaderFilterPreset
    let intensity: Double
    let contrast: Double

    private var clampedIntensity: Double { min(max(intensity, 0.2), 1.0) }
    private var clampedContrast: Double { min(max(contrast, 0.8), 1.3) }

    @ViewBuilder
    func body(content: Content) -> some View {
        if preset == .none && abs(clampedContrast - 1.0) < 0.01 {
            content
        } else {
            switch preset {
            case .none:
                content
                    .contrast(clampedContrast)
            case .warm:
                content
                    .contrast(clampedContrast)
                    .overlay {
                        Color(red: 1.0, green: 0.90, blue: 0.72)
                            .opacity(0.32 * clampedIntensity)
                            .blendMode(.multiply)
                            .allowsHitTesting(false)
                    }
            case .sepia:
                content
                    .saturation(1.0 - 0.55 * clampedIntensity)
                    .contrast(clampedContrast * (1.0 - 0.06 * clampedIntensity))
                    .overlay {
                        Color(red: 0.95, green: 0.87, blue: 0.72)
                            .opacity(0.42 * clampedIntensity)
                            .blendMode(.multiply)
                            .allowsHitTesting(false)
                    }
            case .grayscale:
                content
                    .saturation(0)
                    .contrast(clampedContrast * 1.06)
            case .nightDim:
                content
                    .brightness(-0.24 * clampedIntensity)
                    .contrast(clampedContrast * (1.0 - 0.08 * clampedIntensity))
            case .invert:
                content
                    .colorInvert()
                    .contrast(clampedContrast)
            }
        }
    }
}

private struct ReaderLoadingPulseView: View {
    let label: String?
    @State private var isPulsing = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 10) {
            ZStack {
                Circle()
                    .stroke(Color.white.opacity(0.18), lineWidth: 2)
                    .frame(width: 44, height: 44)
                    .scaleEffect(reduceMotion ? 1.0 : (isPulsing ? 1.14 : 0.94))
                    .opacity(reduceMotion ? 0.45 : (isPulsing ? 0.25 : 0.75))
                ProgressView()
                    .progressViewStyle(.circular)
                    .tint(.white)
            }
            if let label, !label.isEmpty {
                Text(label)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.65))
            }
        }
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 1.15).repeatForever(autoreverses: true)) {
                isPulsing = true
            }
        }
    }
}

/// 跨平台统一柔和显影容器：正图加载完成时，底层模糊缩略图保持可见不突然消失，
/// 正图在其上方柔和淡入覆盖后再平滑淡出并卸载底层占位，彻底消除闪烁与暗帧。
/// 已预加载完成的页面首帧即以不透明状态呈现，无多余动画与视图开销。
private struct ReaderGentleImageReveal<Content: View, Placeholder: View>: View {
    let isLoaded: Bool
    let reduceMotion: Bool
    @ViewBuilder let content: () -> Content
    @ViewBuilder let placeholder: () -> Placeholder

    @State private var imageOpacity: Double
    @State private var placeholderOpacity: Double
    @State private var showPlaceholder: Bool
    @State private var revealTask: Task<Void, Never>?

    init(
        isLoaded: Bool,
        reduceMotion: Bool,
        @ViewBuilder content: @escaping () -> Content,
        @ViewBuilder placeholder: @escaping () -> Placeholder
    ) {
        self.isLoaded = isLoaded
        self.reduceMotion = reduceMotion
        self.content = content
        self.placeholder = placeholder
        _imageOpacity = State(initialValue: isLoaded ? 1 : 0)
        _placeholderOpacity = State(initialValue: isLoaded ? 0 : 1)
        _showPlaceholder = State(initialValue: !isLoaded)
    }

    var body: some View {
        ZStack {
            if showPlaceholder {
                placeholder()
                    .opacity(placeholderOpacity)
                    .allowsHitTesting(!isLoaded)
            }

            if isLoaded {
                content()
                    .opacity(imageOpacity)
            }
        }
        .onChange(of: isLoaded) { _, loaded in
            revealTask?.cancel()
            if loaded {
                if reduceMotion {
                    imageOpacity = 1
                    placeholderOpacity = 0
                    showPlaceholder = false
                } else {
                    imageOpacity = 0
                    placeholderOpacity = 1
                    showPlaceholder = true
                    revealTask = Task { @MainActor in
                        // 等待一帧让 UIViewRepresentable / NSViewRepresentable 完成首帧布局，
                        // 避免淡入第一帧出现空白闪烁。
                        await Task.yield()
                        guard !Task.isCancelled else { return }
                        withAnimation(.easeOut(duration: 0.26)) {
                            imageOpacity = 1
                        }
                        // 正图基本完全不透明后再柔和淡出底层模糊缩略图，避免交叉淡化暗帧。
                        try? await Task.sleep(for: .milliseconds(220))
                        guard !Task.isCancelled else { return }
                        withAnimation(.easeOut(duration: 0.18)) {
                            placeholderOpacity = 0
                        }
                        try? await Task.sleep(for: .milliseconds(190))
                        guard !Task.isCancelled else { return }
                        showPlaceholder = false
                    }
                }
            } else {
                imageOpacity = 0
                placeholderOpacity = 1
                showPlaceholder = true
            }
        }
        .onDisappear {
            revealTask?.cancel()
            revealTask = nil
        }
    }
}

struct ImageReaderView: View {
    let gid: Int64
    let token: String
    let pages: Int
    let previewSet: PreviewSet?
    /// 初始页面 (0-based, 对齐 Android GalleryActivityEvent.page)
    let initialPage: Int?

    @State private var vm: ReaderViewModel
    @State private var showOverlay = true
    @State private var showSettings = false
    @State private var hasAppliedInitialPage = false
    @State private var isZoomed = false
    @State private var showTutorial = false
    #if os(macOS)
    @State private var readerWindow: NSWindow?
    @State private var isFullScreen = false
    @State private var macOSPageTurnCoordinator = MacOSPageTurnCoordinator()
    @State private var isMacOSDragOverlayActive = false
    #endif
    /// 统一氛围背景状态：优先当前页正图色，其次缩略图色；若当前页暂无可用色则沿用上一次有效色（初始为纯黑）。
    @State private var displayedAmbientColor: Color = .black
    @State private var lastResolvedAmbientColor: Color = .black
    @State private var recognizedImageText = ""
    @State private var showImageTranslation = false
    @State private var isRecognizingImageText = false
    @State private var imageTranslationError = ""
    @State private var showImageTranslationError = false

    // 从设置读取
    @State private var readingDirection: ReadingDirection = .rightToLeft
    @State private var scaleMode: ScaleMode = .fit
    @State private var startPosition: StartPosition = .topRight
    @State private var pageDisplayMode: ReaderPageDisplayMode = .double
    @State private var adaptiveDoublePage: Bool = true
    @State private var firstPageStandalone: Bool = true
    @State private var pageAnimationEnabled: Bool = true
    @State private var backgroundMode: ReaderBackgroundMode = .ambient
    @State private var filterPreset: ReaderFilterPreset = .none
    @State private var filterIntensity: Double = 0.65
    @State private var filterContrast: Double = 1.0
    @State private var pageNavigationDelta: Int = 1
    @State private var readerViewportSize: CGSize = .zero
    @State private var lastHapticProgressPage: Int?
    @State private var animatedSliderValue: Double = 0
    @State private var isEditingProgressSlider = false

    // 自动翻页与延迟任务
    @State private var autoPageEnabled = false
    @State private var autoPageTask: Task<Void, Never>?
    @State private var tutorialTask: Task<Void, Never>?

    // 垂直滚动模式
    @State private var isUpdatingFromScroll = false
    @State private var hasAppliedInitialScroll = false
    @State private var lastScrollChangeTime: Date = .distantPast
    @State private var verticalZoomScale: CGFloat = 1.0
    @State private var verticalBaseScale: CGFloat = 1.0
    @State private var verticalPinchActive = false
    @State private var verticalDetentEngaged = false
    @State private var showVerticalZoomBadge = false
    @State private var verticalZoomBadgeTask: Task<Void, Never>?
    @State private var verticalScrollPosition = ScrollPosition(idType: Int.self)
    /// 使用非 @Observable 引用盒保存滚动几何指标，彻底避免纵向滑动时每帧触发整页 SwiftUI 重算。
    @State private var verticalMetricsBox = VerticalScrollMetricsBox()
    @State private var verticalProgressSaveTask: Task<Void, Never>?
    /// Perf P0-2: 一次性缓存 showPageInterval 设置，避免滚动路径上读 UserDefaults
    @State private var verticalPageInterval: Bool = false
    @State private var showClock: Bool = true
    @State private var showProgress: Bool = true
    @State private var showBattery: Bool = true

    // Perf: 翻页去抖 — 快速滑动时取消上一次预加载，仅处理最终落地页
    @State private var pageChangeTask: Task<Void, Never>?
    /// 折叠屏内外屏切换、旋转或单双页转换期间锁定目标页，防止 ScrollView 重建回写 0。
    @State private var layoutTransitionAnchorPage: Int?
    @State private var layoutRestoreTask: Task<Void, Never>?
    @State private var viewportResizeTask: Task<Void, Never>?
    @State private var toolbarVerticalEdge: HorizontalEdge?
    @Namespace private var verticalRailMorphNamespace

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    // 点击区域比例
    private let tapZoneRatio: CGFloat = 0.25
    /// 纵向边缘死区比例 (上下各 15%)
    private let tapZoneVerticalDeadZone: CGFloat = 0.15
    /// 水平阅读时全尺寸均支持单双页切换（宽屏左右双页，竖屏/窄于 2:3 窗口对宽图自动上下双页）。
    private var supportsPageLayoutSelection: Bool {
        readingDirection != .topToBottom
    }

    /// 显式初始化器 (Fix D-2: 移除 isDownloaded 参数，由 ReaderViewModel 自行检查)
    init(
        gid: Int64,
        token: String,
        pages: Int,
        previewSet: PreviewSet? = nil,
        initialPage: Int? = nil
    ) {
        self.gid = gid
        self.token = token
        self.pages = pages
        self.previewSet = previewSet
        self.initialPage = initialPage

        let viewModel = ReaderViewModel()
        viewModel.gid = gid
        viewModel.token = token
        // Fix Race: 不在 init 中设置 totalPages — 延迟到 initializeReader()
        // 中 setupLocalGallery() 完成后再设置，防止页面 .task 在 isDownloaded
        // 确定前就触发 loadPage → 已下载画廊首页无意义走网络

        self._vm = State(initialValue: viewModel)
    }

    var body: some View {
        GeometryReader { geometry in
            let activeDivision = activeReaderDivision(in: geometry)
            let isHorizontalHalfOpen = activeDivision.map {
                $0.width > $0.height
                    && $0.minY >= 180
                    && (geometry.size.height - $0.maxY) >= 160
            } ?? false

            ZStack {
                // 模糊氛围背景 (双页/宽屏模式下，画面未覆盖区域显示主色调渐变)
                ambientBackground

                if isHorizontalHalfOpen, let division = activeDivision {
                    // 半开横折（桌面/支架姿态）：上半屏纯享阅读画面，下半屏常驻 iPad 风格控制面板。
                    VStack(spacing: 0) {
                        readerMainContent(
                            geometry: geometry,
                            contentSize: CGSize(width: geometry.size.width, height: division.minY)
                        )
                        .frame(width: geometry.size.width, height: division.minY)
                        .clipped()

                        Color.clear
                            .frame(height: max(1, division.height))

                        tabletopControlDeck(geometry: geometry, division: division)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else {
                    // 全展/闭合/半开竖折（书本姿态）
                    // 使用 .overlay 承载顶部/底部工具栏与悬浮控件，确保 macOS 上不会在翻页动画期间被底层 AppKit 视图遮挡。
                    readerMainContent(geometry: geometry, contentSize: geometry.size)
                        .overlay {
                            ZStack {
                                #if os(iOS)
                                // 边缘侧滑返回置于悬浮按钮层之下，避免拦截左上角退出按钮点击
                                EdgeSwipeDismissView { dismiss() }
                                    .allowsHitTesting(true)
                                #endif

                                // HUD 显示 (时钟/电量/进度)
                                if shouldShowReaderHUD {
                                    hudOverlay(geometry: geometry)
                                        .transition(.opacity)
                                }

                                // 浮动导航按钮 (工具栏隐藏时显示，书本半开态自动对齐单侧半屏)
                                floatingNavigationOverlay(geometry: geometry, verticalDivision: activeDivision)
                                    .zIndex(9)

                                // 沉浸式覆盖层 (顶部/底部/侧边滑入动画，书本半开态自动避开中轴铰链)
                                immersiveOverlay(geometry: geometry, verticalDivision: activeDivision)
                                    .zIndex(10)
                            }
                            .animation(reduceMotion ? nil : .snappy(duration: 0.28, extraBounce: 0.03), value: shouldShowFloatingNavigation)
                            .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: shouldShowReaderHUD)
                        }
                }

                // 新手教程
                if showTutorial {
                    readerTutorialOverlay(geometry: geometry)
                }
            }
            .onAppear {
                readerViewportSize = geometry.size
                applyPageLayout(in: geometry.size)
            }
            .onChange(of: geometry.size) { _, newSize in
                guard abs(readerViewportSize.width - newSize.width) > 1
                        || abs(readerViewportSize.height - newSize.height) > 1 else { return }
                readerViewportSize = newSize
                // 旋转或折展动画期间对尺寸变化防抖，避免在中间帧同步重建 spreads 导致主线程卡死。
                viewportResizeTask?.cancel()
                viewportResizeTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(80))
                    guard !Task.isCancelled else { return }
                    applyPageLayout(in: newSize)
                }
            }
        }
        #if os(iOS)
        .statusBarHidden(shouldHideSystemStatusBar)
        .persistentSystemOverlays(shouldHideSystemStatusBar ? .hidden : .automatic)
        #endif
        .observeToolbarVerticalEdge($toolbarVerticalEdge)
        .ignoresSafeArea()
        #if os(macOS)
        .background {
            ReaderWindowAccessor { window in
                guard readerWindow !== window else { return }
                readerWindow = window
                if let window {
                    window.titlebarAppearsTransparent = true
                    window.titlebarSeparatorStyle = .none
                }
                isFullScreen = window?.styleMask.contains(.fullScreen) == true
                if AppSettings.shared.readingFullscreen,
                   let window,
                   window.sheetParent == nil,
                   !window.styleMask.contains(.fullScreen) {
                    DispatchQueue.main.async {
                        window.toggleFullScreen(nil)
                    }
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { note in
            if note.object as? NSWindow === readerWindow {
                isFullScreen = true
                AppSettings.shared.readingFullscreen = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { note in
            if note.object as? NSWindow === readerWindow {
                isFullScreen = false
                AppSettings.shared.readingFullscreen = false
            }
        }
        #endif
        #if os(iOS)
        .toolbar(.hidden, for: .navigationBar)
        #else
        .toolbar(.hidden)
        #endif
        .onAppear(perform: setupReader)
        .onChange(of: persistedReaderSettings) { _, newSettings in
            applyRuntimeSettings(newSettings)
        }
        .onChange(of: readingDirection) { _, _ in
            applyPageLayout()
            syncAnimatedSliderValue(animated: false)
        }
        .onChange(of: vm.currentPage) { _, _ in
            syncAnimatedSliderValue(animated: !isEditingProgressSlider)
            refreshDisplayedAmbientColor()
        }
        .onChange(of: vm.dominantColors[vm.currentPage]) { _, _ in
            refreshDisplayedAmbientColor()
        }
        .onChange(of: backgroundMode) { _, _ in
            refreshDisplayedAmbientColor()
        }
        .onChange(of: vm.totalPages) { _, _ in
            syncAnimatedSliderValue(animated: false)
        }
        .onChange(of: pageDisplayMode) { _, newValue in
            UserDefaults.standard.set(newValue.rawValue, forKey: "reader_page_display_mode")
            applyPageLayout()
        }
        .onChange(of: adaptiveDoublePage) { _, newValue in
            UserDefaults.standard.set(newValue, forKey: "reader_adaptive_double_page")
            applyPageLayout()
        }
        .onChange(of: firstPageStandalone) { _, newValue in
            UserDefaults.standard.set(newValue, forKey: "reader_first_page_standalone")
            applyPageLayout()
        }
        .onChange(of: pageAnimationEnabled) { _, newValue in
            UserDefaults.standard.set(newValue, forKey: "reader_page_animation")
        }
        .onChange(of: filterPreset) { _, newValue in
            UserDefaults.standard.set(newValue.rawValue, forKey: "reader_filter_preset")
        }
        .onChange(of: filterIntensity) { _, newValue in
            UserDefaults.standard.set(newValue, forKey: "reader_filter_intensity")
        }
        .onChange(of: filterContrast) { _, newValue in
            UserDefaults.standard.set(newValue, forKey: "reader_filter_contrast")
        }
        .onDisappear(perform: cleanupReader)
        .task {
            await initializeReader()
            // Fix F2-2: 只有真正打开阅读器才记录历史 (从详情页 loadDetail 迁移到这里)
            await recordReadingHistory()
        }
        .sheet(isPresented: $showSettings) {
            readerSettingsSheetContent
        }
        .translationPresentation(
            isPresented: $showImageTranslation,
            text: recognizedImageText
        )
        .alert("无法翻译图片文字", isPresented: $showImageTranslationError) {
            Button("好", role: .cancel) {}
        } message: {
            Text(imageTranslationError)
        }
        // 键盘事件 (macOS / iPad 键盘)
        .onKeyPress(.leftArrow) {
            handleLeftArrow()
            return .handled
        }
        .onKeyPress(.rightArrow) {
            handleRightArrow()
            return .handled
        }
        .onKeyPress(.space) {
            goToNextPage()
            return .handled
        }
        .onKeyPress(.escape) {
            dismiss()
            return .handled
        }
        .onKeyPress(.upArrow) {
            if readingDirection == .topToBottom {
                scrollVerticalByScreen(direction: -1)
                return .handled
            }
            goToPreviousPage()
            return .handled
        }
        .onKeyPress(.downArrow) {
            if readingDirection == .topToBottom {
                scrollVerticalByScreen(direction: 1)
                return .handled
            }
            goToNextPage()
            return .handled
        }
        .onKeyPress(.pageUp) {
            if readingDirection == .topToBottom {
                scrollVerticalByScreen(direction: -1)
            } else {
                goToPreviousPage()
            }
            return .handled
        }
        .onKeyPress(.pageDown) {
            if readingDirection == .topToBottom {
                scrollVerticalByScreen(direction: 1)
            } else {
                goToNextPage()
            }
            return .handled
        }
        #if os(macOS)
        .focusedSceneValue(\.readerCommandActions, ReaderCommandActions(
            leftArrow: { handleLeftArrow() },
            rightArrow: { handleRightArrow() },
            previousPage: { goToPreviousPage() },
            nextPage: { goToNextPage() },
            exit: { dismiss() },
            toggleFullscreen: { toggleReaderFullscreen() }
        ))
        .onKeyPress(.home) {
            goToPage(0)
            return .handled
        }
        .onKeyPress(.end) {
            goToPage(vm.totalPages - 1)
            return .handled
        }
        #endif

    }

    private var readerImageFilter: ReaderImageFilterModifier {
        ReaderImageFilterModifier(
            preset: filterPreset,
            intensity: filterIntensity,
            contrast: filterContrast
        )
    }

    @ViewBuilder
    private var readerSettingsSheetContent: some View {
        #if os(macOS)
        ReaderSettingsSheet(
            readingDirection: $readingDirection,
            scaleMode: $scaleMode,
            startPosition: $startPosition,
            autoPageEnabled: $autoPageEnabled,
            showClock: $showClock,
            showProgress: $showProgress,
            showBattery: $showBattery,
            showPageInterval: $verticalPageInterval,
            pageDisplayMode: $pageDisplayMode,
            adaptiveDoublePage: $adaptiveDoublePage,
            pageAnimationEnabled: $pageAnimationEnabled,
            backgroundMode: $backgroundMode,
            filterPreset: $filterPreset,
            filterIntensity: $filterIntensity,
            filterContrast: $filterContrast,
            showsPageLayoutSettings: supportsPageLayoutSelection,
            showsFloatingProgressOption: true,
            isFullScreen: $isFullScreen,
            onToggleFullscreen: toggleReaderFullscreen
        )
        #else
        ReaderSettingsSheet(
            readingDirection: $readingDirection,
            scaleMode: $scaleMode,
            startPosition: $startPosition,
            autoPageEnabled: $autoPageEnabled,
            showClock: $showClock,
            showProgress: $showProgress,
            showBattery: $showBattery,
            showPageInterval: $verticalPageInterval,
            pageDisplayMode: $pageDisplayMode,
            adaptiveDoublePage: $adaptiveDoublePage,
            pageAnimationEnabled: $pageAnimationEnabled,
            backgroundMode: $backgroundMode,
            filterPreset: $filterPreset,
            filterIntensity: $filterIntensity,
            filterContrast: $filterContrast,
            showsPageLayoutSettings: supportsPageLayoutSelection,
            showsFloatingProgressOption: toolbarVerticalEdge == nil
        )
        .adaptiveTrailingSheetPlacement()
        #endif
    }

    #if os(macOS)
    private func toggleReaderFullscreen() {
        guard let window = readerWindow, window.sheetParent == nil else { return }
        window.toggleFullScreen(nil)
    }
    #endif

    /// Apply the user's single/double-page choice on every platform and anchor
    /// the current page across fold/unfold (iPhone Duo), rotation, and spread swaps.
    private func applyPageLayout(in viewportSize: CGSize? = nil) {
        let anchoredPage = layoutTransitionAnchorPage ?? vm.currentPage
        let size = viewportSize ?? readerViewportSize
        let prevNarrow = vm.isNarrowOrPortraitViewport
        let prevWide = vm.isWideHorizontalViewport
        vm.viewportSize = size
        let nextNarrow = vm.isNarrowOrPortraitViewport
        let nextWide = vm.isWideHorizontalViewport
        let hasDoubleModeRoom = adaptiveDoublePage ? (nextWide || nextNarrow) : nextWide
        let nextDoublePage = hasDoubleModeRoom
            && readingDirection != .topToBottom
            && pageDisplayMode == .double
        let spreadStructureChanged = vm.isDoublePageEnabled != nextDoublePage
            || vm.adaptiveDoublePage != adaptiveDoublePage
            || vm.firstPageStandalone != firstPageStandalone
            || prevNarrow != nextNarrow
            || prevWide != nextWide
            || vm.spreads.isEmpty
        let layoutChanged = spreadStructureChanged || viewportSize != nil

        if layoutChanged && hasAppliedInitialPage {
            layoutTransitionAnchorPage = anchoredPage
        }

        if spreadStructureChanged {
            vm.isDoublePageEnabled = nextDoublePage
            vm.adaptiveDoublePage = adaptiveDoublePage
            vm.firstPageStandalone = firstPageStandalone
            vm.computeSpreads()
        }
        vm.synchronizePagePosition(anchoredPage)

        guard layoutChanged && hasAppliedInitialPage else { return }
        layoutRestoreTask?.cancel()
        viewportResizeTask?.cancel()
        layoutRestoreTask = Task { @MainActor in
            await Task.yield()
            await Task.yield()
            guard !Task.isCancelled else { return }
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                vm.synchronizePagePosition(anchoredPage)
                if readingDirection == .topToBottom {
                    verticalScrollPosition.scrollTo(id: anchoredPage, anchor: .top)
                }
            }
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            layoutTransitionAnchorPage = nil
        }
    }

    // MARK: - Ambient Background (模糊氛围背景)

    /// 主色调氛围背景 — 跨平台统一单层渐变背景：
    /// 有正图用正图取色，仅有缩略图用缩略图取色，什么也没有则沿用刚才的颜色（初始为纯黑），
    /// 加载出图片后自动平滑过渡到新颜色。
    @ViewBuilder
    private var ambientBackground: some View {
        displayedAmbientColor
            .ignoresSafeArea()
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.55), value: displayedAmbientColor)
    }

    private var readerAmbientColor: Color {
        displayedAmbientColor
    }

    private func refreshDisplayedAmbientColor() {
        if backgroundMode == .pureBlack {
            displayedAmbientColor = .black
            return
        }
        if let resolved = vm.dominantColors[vm.currentPage] {
            lastResolvedAmbientColor = resolved
            displayedAmbientColor = resolved
        } else {
            displayedAmbientColor = lastResolvedAmbientColor
        }
    }

    /// 控件不再假定阅读背景永远为深色。按当前页面的主色亮度选择黑/白
    /// 前景，并同步改变玻璃染色，保证浅色页面上的文字仍然清晰。
    private var readerBackgroundIsLight: Bool {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat

        #if os(macOS)
        guard let nativeColor = NSColor(readerAmbientColor).usingColorSpace(.deviceRGB) else {
            return false
        }
        red = nativeColor.redComponent
        green = nativeColor.greenComponent
        blue = nativeColor.blueComponent
        #else
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        guard UIColor(readerAmbientColor).getRed(&r, green: &g, blue: &b, alpha: &a) else {
            return false
        }
        red = r
        green = g
        blue = b
        #endif

        func linearize(_ component: CGFloat) -> CGFloat {
            component <= 0.04045
                ? component / 12.92
                : pow((component + 0.055) / 1.055, 2.4)
        }

        let luminance = 0.2126 * linearize(red)
            + 0.7152 * linearize(green)
            + 0.0722 * linearize(blue)
        return luminance > 0.48
    }

    private var readerForegroundColor: Color {
        readerBackgroundIsLight ? .black : .white
    }

    private var readerSecondaryForegroundColor: Color {
        readerForegroundColor.opacity(0.72)
    }

    /// macOS 的系统强调色可以由用户在系统设置中修改。直接读取
    /// controlAccentColor，避免 Slider 回退为固定的默认蓝色。
    private var readerThemeColor: Color {
        if let selected = AppSettings.shared.accentColor.swiftUIColor {
            return selected
        }
        #if os(macOS)
        return Color(nsColor: .controlAccentColor)
        #else
        return Color.accentColor
        #endif
    }

    // MARK: - Setup

    private var persistedReaderSettings: ReaderRuntimeSettings {
        let settings = AppSettings.shared
        return ReaderRuntimeSettings(
            readingDirection: settings.readingDirection,
            pageScaling: settings.pageScaling,
            startPosition: settings.startPosition,
            keepScreenOn: settings.keepScreenOn,
            fullscreen: settings.readingFullscreen,
            showClock: settings.showClock,
            showProgress: settings.showProgress,
            showBattery: settings.showBattery,
            showPageInterval: settings.showPageInterval,
            backgroundMode: settings.readerBackgroundMode
        )
    }

    private func setupReader() {
        applyRuntimeSettings(persistedReaderSettings, updateWindowMode: false)
        pageDisplayMode = ReaderPageDisplayMode(
            rawValue: UserDefaults.standard.object(forKey: "reader_page_display_mode") as? Int ?? ReaderPageDisplayMode.double.rawValue
        ) ?? .double
        adaptiveDoublePage = UserDefaults.standard.object(forKey: "reader_adaptive_double_page") as? Bool ?? true
        pageAnimationEnabled = UserDefaults.standard.object(forKey: "reader_page_animation") as? Bool ?? true
        firstPageStandalone = UserDefaults.standard.object(forKey: "reader_first_page_standalone") as? Bool ?? true
        filterPreset = ReaderFilterPreset(
            rawValue: UserDefaults.standard.object(forKey: "reader_filter_preset") as? Int ?? ReaderFilterPreset.none.rawValue
        ) ?? .none
        filterIntensity = UserDefaults.standard.object(forKey: "reader_filter_intensity") as? Double ?? 0.65
        filterContrast = UserDefaults.standard.object(forKey: "reader_filter_contrast") as? Double ?? 1.0

        #if os(iOS)
        if AppSettings.shared.keepScreenOn {
            UIApplication.shared.isIdleTimerDisabled = true
        }
        if AppSettings.shared.customScreenLightness {
            setScreenBrightness(CGFloat(AppSettings.shared.screenLightness) / 100.0)
        }
        #endif

        let tutorialKey = "reader_tutorial_shown"
        if !UserDefaults.standard.bool(forKey: tutorialKey) {
            tutorialTask?.cancel()
            tutorialTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled else { return }
                withAnimation(.easeInOut(duration: 0.3)) {
                    showTutorial = true
                }
            }
        }
    }

    private func applyRuntimeSettings(
        _ settings: ReaderRuntimeSettings,
        updateWindowMode: Bool = true
    ) {
        readingDirection = ReadingDirection(rawValue: settings.readingDirection) ?? .rightToLeft
        scaleMode = ScaleMode(rawValue: settings.pageScaling) ?? .fit
        startPosition = StartPosition(rawValue: settings.startPosition) ?? .topRight
        verticalPageInterval = settings.showPageInterval
        showClock = settings.showClock
        showProgress = settings.showProgress
        showBattery = settings.showBattery
        backgroundMode = ReaderBackgroundMode(rawValue: settings.backgroundMode) ?? .ambient

        #if os(iOS)
        UIApplication.shared.isIdleTimerDisabled = settings.keepScreenOn
        #elseif os(macOS)
        if updateWindowMode,
           let window = readerWindow,
           window.sheetParent == nil,
           settings.fullscreen != window.styleMask.contains(.fullScreen) {
            window.toggleFullScreen(nil)
        }
        #endif
    }

    private func cleanupReader() {
        #if os(iOS)
        UIApplication.shared.isIdleTimerDisabled = false
        #endif
        tutorialTask?.cancel()
        autoPageTask?.cancel()
        pageChangeTask?.cancel()
        layoutRestoreTask?.cancel()
        viewportResizeTask?.cancel()
        verticalZoomBadgeTask?.cancel()
        verticalProgressSaveTask?.cancel()
        vm.cancelBackgroundWork()
        saveReadingProgress()
    }

    /// Fix F2-2: 只有真正打开阅读器才计入历史 (从 GalleryDetailViewModel.loadDetail 迁移至此)
    private func recordReadingHistory() async {
        let record: HistoryRecord
        // 详情缓存优先；从下载页直接打开时通常没有详情缓存，此时必须
        // 回退到下载任务持久化的 GalleryInfo，不能写入空标题历史记录。
        if let detail = GalleryCache.shared.getDetail(gid: gid),
           !detail.info.bestTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            record = detail.info.historyRecord()
        } else if let downloadedGallery = await DownloadManager.shared.getAllTasks()
            .first(where: { $0.gallery.gid == gid })?
            .gallery {
            record = downloadedGallery.historyRecord()
        } else {
            // 非下载入口且缓存不可用时仍保留阅读位置；后续再次从带元数据
            // 的入口打开会通过 INSERT OR REPLACE 自动补全。
            record = HistoryRecord(
                gid: gid, token: token,
                title: "", category: 0,
                pages: pages, mode: 0, date: Date()
            )
        }

        let historyLimit = AppSettings.shared.historyInfoSize
        do {
            try await Task.detached(priority: .utility) {
                try EhDatabase.shared.insertHistory(record)
                try EhDatabase.shared.trimHistory(maxCount: historyLimit)
            }.value
            NotificationCenter.default.post(name: .ehHistoryDidChange, object: nil)
        } catch {
            debugLog("Failed to record reading history: \(error)")
        }

        // 记录最后阅读的画廊 GID (给"继续阅读"功能使用)
        UserDefaults.standard.set(gid, forKey: "eh_last_reading_gid")
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "eh_last_reading_time")
    }

    private func initializeReader() async {
        // 🛡️ 身份守卫: 将 View 持有的 gid 显式传给 ViewModel
        // Context Switch → resetState() → UI 立即转 Loading
        // Hit Cache → 跳过整个初始化流程
        let needsLoad = vm.prepareForGallery(targetGid: gid, targetToken: token)
        guard needsLoad else { return }

        // Fix D-1, B-1: 从 DownloadManager 查询真实下载状态，替代硬编码 isDownloaded
        await vm.setupLocalGallery()

        // Fix Race: setupLocalGallery 完成后再设置 totalPages
        // 这样页面视图的 .task 不会在 isDownloaded 确定前触发 loadPage
        if pages > 0 {
            vm.totalPages = pages
        }

        if let ps = previewSet {
            vm.configurePreviewSet(ps)
        }

        if vm.totalPages == 0 {
            await vm.fetchGalleryInfo()
        }

        // Fix Race: 阅读进度恢复移到这里 (从 init 迁移)
        let targetPage: Int
        if let initial = initialPage, initial >= 0, initial < vm.totalPages {
            targetPage = initial
        } else if initialPage == nil {
            let key = "reading_progress_\(gid)"
            if let saved = UserDefaults.standard.object(forKey: key) as? Int, vm.totalPages > 0 {
                targetPage = min(saved, max(0, vm.totalPages - 1))
            } else {
                targetPage = 0
            }
        } else {
            targetPage = 0
        }

        // Build spreads first, then seed every native scrolling position with
        // the same target before the first reader frame becomes interactive.
        vm.computeSpreads()
        vm.synchronizePagePosition(targetPage)

        // 详情页的预览图通常已在内存或 URLCache 中，先用它估算
        // 首帧背景，完整阅读图到达后 ReaderViewModel 会自动校准。
        if let previewSet {
            vm.seedDominantColor(from: previewSet, for: targetPage)
        }

        await vm.loadCurrentPage()
    }

    // MARK: - Progress Persistence

    private func saveReadingProgress() {
        let key = "reading_progress_\(gid)"
        UserDefaults.standard.set(vm.currentPage, forKey: key)
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "reading_progress_ts_\(gid)")
    }

    // MARK: - Navigation

    private func handleLeftArrow() {
        readingDirection == .rightToLeft ? goToNextPage() : goToPreviousPage()
    }

    private func handleRightArrow() {
        readingDirection == .rightToLeft ? goToPreviousPage() : goToNextPage()
    }

    private func goToNextPage() {
        goToNextPage(feedback: true)
    }

    private func goToNextPage(feedback: Bool, animated: Bool? = nil) {
        pageNavigationDelta = 1
        if vm.isDoublePageEnabled {
            // 双页模式: 按 spread 翻页
            guard let currentIdx = vm.currentSpreadIndex else { return }
            let nextSpread = currentIdx + 1
            guard nextSpread < vm.spreads.count else { return }
            let nextPage = vm.pageForSpread(nextSpread)
            if feedback { Haptics.tap() }
            updateHorizontalPagePosition(page: nextPage, spread: nextSpread, animated: animated)
        } else {
            guard vm.currentPage < vm.totalPages - 1 else { return }
            let nextPage = vm.currentPage + 1
            if feedback { Haptics.tap() }
            updateHorizontalPagePosition(page: nextPage, animated: animated)
        }
    }

    private func goToPreviousPage(animated: Bool? = nil) {
        pageNavigationDelta = -1
        if vm.isDoublePageEnabled {
            guard let currentIdx = vm.currentSpreadIndex else { return }
            let prevSpread = currentIdx - 1
            guard prevSpread >= 0 else { return }
            let prevPage = vm.pageForSpread(prevSpread)
            Haptics.tap()
            updateHorizontalPagePosition(page: prevPage, spread: prevSpread, animated: animated)
        } else {
            guard vm.currentPage > 0 else { return }
            let previousPage = vm.currentPage - 1
            Haptics.tap()
            updateHorizontalPagePosition(page: previousPage, animated: animated)
        }
    }

    private func goToPage(_ page: Int) {
        let target = max(0, min(vm.totalPages - 1, page))
        pageNavigationDelta = target >= vm.currentPage ? 1 : -1
        let spread = vm.isDoublePageEnabled ? vm.spreadIndex(for: target) : nil
        updateHorizontalPagePosition(page: target, spread: spread)
    }

    /// Programmatic turns update SwiftUI's native paging position in one
    /// transaction on every platform. Updating the logical page and the
    /// scroll target together avoids a second correction frame on iPad.
    private func updateHorizontalPagePosition(page: Int, spread: Int? = nil, animated: Bool? = nil) {
        let updatePosition = {
            vm.synchronizePagePosition(page)
            if let spread { vm.currentSpreadIndex = spread }
        }

        #if os(macOS)
        let shouldAnimate = (animated ?? pageAnimationEnabled) && !reduceMotion
        if shouldAnimate && readingDirection != .topToBottom && !isZoomed {
            let isSingleStep: Bool = {
                if vm.isDoublePageEnabled, let currentIdx = vm.currentSpreadIndex, let spread {
                    return abs(spread - currentIdx) == 1
                }
                return abs(page - vm.currentPage) == 1
            }()
            if isSingleStep {
                let isForward = page > vm.currentPage
                let slideDirection = (readingDirection == .rightToLeft)
                    ? (isForward ? 1 : -1)
                    : (isForward ? -1 : 1)
                macOSPageTurnCoordinator.performAnimatedTurn(slideDirection: slideDirection) {
                    var transaction = Transaction(animation: nil)
                    transaction.disablesAnimations = true
                    withTransaction(transaction, updatePosition)
                }
                return
            }
        }
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction, updatePosition)
        #else
        if animated ?? pageAnimationEnabled {
            withAnimation(.smooth(duration: 0.28), updatePosition)
        } else {
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction, updatePosition)
        }
        #endif
    }

    // MARK: - Auto Page

    private func toggleAutoPage() {
        autoPageEnabled.toggle()
        if autoPageEnabled {
            startAutoPage()
        } else {
            autoPageTask?.cancel()
        }
    }

    private func startAutoPage() {
        autoPageTask?.cancel()
        autoPageTask = Task {
            while !Task.isCancelled && autoPageEnabled {
                try? await Task.sleep(nanoseconds: UInt64(AppSettings.shared.autoPageInterval) * 1_000_000_000)
                if !Task.isCancelled && autoPageEnabled {
                    await MainActor.run {
                        goToNextPage(feedback: false)
                    }
                }
            }
        }
    }

    // MARK: - Horizontal Page Reader
    // Perf P0-1: 使用 ScrollView + LazyHStack + 原生 view-aligned paging 替代 TabView
    // TabView(.page) 是非懒加载的 — 会一次性实例化所有子 View
    // LazyHStack 只创建可见区域内的 View，40 页画廊 → 仅 ~3 个 View

    private func activeReaderDivision(in geometry: GeometryProxy) -> CGRect? {
        #if os(iOS)
        if #available(iOS 27.1, *),
           let division = geometry.reservedRegions(kind: .division).first(where: {
               $0.isActive && $0.frame.width > 0 && $0.frame.height > 0
           }) {
            return division.frame
        }
        #endif
        return nil
    }

    @ViewBuilder
    private func readerMainContent(geometry: GeometryProxy, contentSize: CGSize) -> some View {
        if vm.totalPages == 0 {
            ZStack {
                Color.clear
                ProgressView()
                    .tint(.white)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .onTapGesture {
                withAnimation(.easeInOut(duration: 0.2)) { showOverlay.toggle() }
            }
        } else if readingDirection == .topToBottom {
            verticalScrollReader(geometry: geometry, contentWidthOverride: contentSize.width)
        } else {
            #if os(macOS)
            macOSPageReader(geometry: geometry)
            #else
            horizontalPageReader(geometry: geometry, pageSize: contentSize)
            #endif
        }
    }

    private func horizontalPageReader(geometry: GeometryProxy, pageSize: CGSize? = nil) -> some View {
        let resolvedSize = pageSize ?? geometry.size
        return Group {
            if vm.isDoublePageEnabled {
                // 双页模式: 按 spread 遍历，每个 spread 显示合成图
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 0) {
                        ForEach(vm.spreads) { spread in
                            spreadPageView(spread: spread)
                                .frame(width: resolvedSize.width, height: resolvedSize.height)
                                .id(spread.id)
                        }
                    }
                    .scrollTargetLayout()
                }
                // Limit a fast iPad flick to one spread while retaining the
                // native, finger-tracking horizontal transition.
                .scrollTargetBehavior(.viewAligned(limitBehavior: .always))
                .scrollPosition(id: $vm.currentSpreadIndex)
                .environment(\.layoutDirection, readingDirection == .rightToLeft ? .rightToLeft : .leftToRight)
                .onChange(of: vm.currentSpreadIndex) { _, newIdx in
                    guard hasAppliedInitialPage, layoutTransitionAnchorPage == nil else { return }
                    guard let page = vm.pageTurnTarget(forSpreadID: newIdx) else { return }
                    if vm.currentPage != page {
                        vm.synchronizePagePosition(page)
                    }
                    saveReadingProgress()
                    // Perf: 去抖 — 快速翻页时只处理最终落地页
                    pageChangeTask?.cancel()
                    pageChangeTask = Task {
                        try? await Task.sleep(nanoseconds: 80_000_000) // 80ms debounce
                        guard !Task.isCancelled else { return }
                        await vm.onPageChange(page)
                    }
                }
            } else {
                // 单页模式
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 0) {
                        ForEach(0..<vm.totalPages, id: \.self) { idx in
                            pageImage(index: idx)
                                .frame(width: resolvedSize.width, height: resolvedSize.height)
                                .id(idx)
                        }
                    }
                    .scrollTargetLayout()
                }
                .scrollTargetBehavior(.viewAligned(limitBehavior: .always))
                .scrollPosition(id: $vm.lazyCurrentPage)
                .environment(\.layoutDirection, readingDirection == .rightToLeft ? .rightToLeft : .leftToRight)
                .onChange(of: vm.lazyCurrentPage) { _, newPage in
                    guard hasAppliedInitialPage, layoutTransitionAnchorPage == nil else { return }
                    guard let page = newPage,
                          page >= 0,
                          page < vm.totalPages else { return }
                    if page != vm.currentPage {
                        vm.synchronizePagePosition(page)
                    }
                    saveReadingProgress()
                    // Perf: 去抖 — 快速滑动时取消上一次预加载，仅处理结束页
                    pageChangeTask?.cancel()
                    pageChangeTask = Task {
                        try? await Task.sleep(nanoseconds: 80_000_000) // 80ms debounce
                        guard !Task.isCancelled else { return }
                        await vm.onPageChange(page)
                    }
                }
                .onChange(of: vm.currentPage) { _, newPage in
                    // 外部翻页 (键盘/浮动按钮/slider) → 同步 scrollPosition
                    if vm.lazyCurrentPage != newPage {
                        vm.lazyCurrentPage = newPage
                    }
                }
            }
        }
        .task(id: vm.totalPages) {
            guard vm.totalPages > 0, !hasAppliedInitialPage else { return }
            let targetPage = vm.currentPage

            // Let LazyHStack register its IDs, then reassert the target without
            // animation. ScrollView may publish its default ID (0) during these
            // first layout passes; the guards above prevent that transient value
            // from overwriting the requested preview page.
            await Task.yield()
            await Task.yield()
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                vm.synchronizePagePosition(targetPage)
            }
            hasAppliedInitialPage = true
        }
    }

    // MARK: - macOS Page Reader

    #if os(macOS)
    private func macOSAmbientNSColor(forPage page: Int?) -> NSColor {
        if backgroundMode == .pureBlack {
            return .black
        }
        if let page, let color = vm.dominantColors[page] {
            return NSColor(color)
        }
        return NSColor(readerAmbientColor)
    }

    private func macOSLayerContent(offsetSteps: Int) -> ReaderPageLayerContent {
        if vm.isDoublePageEnabled {
            guard let currentIdx = vm.currentSpreadIndex else {
                return ReaderPageLayerContent(image: nil, isBlurredThumbnail: false, backdropColor: macOSAmbientNSColor(forPage: nil))
            }
            let targetIdx = currentIdx + offsetSteps
            guard targetIdx >= 0 && targetIdx < vm.spreads.count else {
                return ReaderPageLayerContent(image: nil, isBlurredThumbnail: false, backdropColor: macOSAmbientNSColor(forPage: nil))
            }
            let spread = vm.spreads[targetIdx]
            let bg = macOSAmbientNSColor(forPage: spread.primaryPage)
            if let composited = vm.spreadImage(at: targetIdx, direction: readingDirection) {
                return ReaderPageLayerContent(image: composited, isBlurredThumbnail: false, backdropColor: bg)
            }
            if let thumb = vm.spreadThumbnailImage(at: targetIdx, direction: readingDirection) {
                return ReaderPageLayerContent(image: thumb, isBlurredThumbnail: true, backdropColor: bg)
            }
            return ReaderPageLayerContent(image: nil, isBlurredThumbnail: false, backdropColor: bg)
        } else {
            let targetPage = vm.currentPage + offsetSteps
            guard targetPage >= 0 && targetPage < vm.totalPages else {
                return ReaderPageLayerContent(image: nil, isBlurredThumbnail: false, backdropColor: macOSAmbientNSColor(forPage: nil))
            }
            let bg = macOSAmbientNSColor(forPage: targetPage)
            if let full = vm.image(at: targetPage) {
                return ReaderPageLayerContent(image: full, isBlurredThumbnail: false, backdropColor: bg)
            }
            if let thumb = vm.cachedThumbnail(for: targetPage) {
                return ReaderPageLayerContent(image: thumb, isBlurredThumbnail: true, backdropColor: bg)
            }
            return ReaderPageLayerContent(image: nil, isBlurredThumbnail: false, backdropColor: bg)
        }
    }

    private func warmNeighborThumbnails(around page: Int) {
        guard vm.totalPages > 0 else { return }
        var candidates: Set<Int> = []
        if vm.isDoublePageEnabled, !vm.spreads.isEmpty {
            let currentSpread = vm.spreadIndex(for: page)
            for idx in (currentSpread - 1)...(currentSpread + 2) where vm.spreads.indices.contains(idx) {
                candidates.formUnion(vm.spreads[idx].pages)
            }
        } else {
            for p in (page - 1)...(page + 2) where p >= 0 && p < vm.totalPages {
                candidates.insert(p)
            }
        }
        for p in candidates where p >= 0 && p < vm.totalPages {
            vm.prepareCachedThumbnail(for: p)
            if let previewSet {
                vm.seedDominantColor(from: previewSet, for: p)
            }
        }
    }

    @ViewBuilder
    private func macOSCurrentPageContent(size: CGSize) -> some View {
        if vm.isDoublePageEnabled,
           let idx = vm.currentSpreadIndex,
           idx >= 0 && idx < vm.spreads.count {
            spreadPageView(spread: vm.spreads[idx])
                .frame(width: size.width, height: size.height)
        } else {
            pageImage(index: vm.currentPage)
                .frame(width: size.width, height: size.height)
        }
    }

    private func macOSPageReader(geometry: GeometryProxy) -> some View {
        let isRTL = readingDirection == .rightToLeft
        // 向右拖露出左侧相邻页；向左拖露出右侧相邻页。
        let leftStep = isRTL ? 1 : -1
        let rightStep = isRTL ? -1 : 1
        let hasLeftNeighbor: Bool = {
            if vm.isDoublePageEnabled, let idx = vm.currentSpreadIndex {
                let target = idx + leftStep
                return target >= 0 && target < vm.spreads.count
            }
            let target = vm.currentPage + leftStep
            return target >= 0 && target < vm.totalPages
        }()
        let hasRightNeighbor: Bool = {
            if vm.isDoublePageEnabled, let idx = vm.currentSpreadIndex {
                let target = idx + rightStep
                return target >= 0 && target < vm.spreads.count
            }
            let target = vm.currentPage + rightStep
            return target >= 0 && target < vm.totalPages
        }()

        let pageToken = vm.isDoublePageEnabled ? (vm.currentSpreadIndex ?? vm.currentPage) : vm.currentPage
        return ZStack {
            macOSCurrentPageContent(size: geometry.size)
                .opacity(isMacOSDragOverlayActive ? 0 : 1)

            ScrollWheelPageNavigator(
                pageToken: pageToken,
                currentContent: macOSLayerContent(offsetSteps: 0),
                leftContent: hasLeftNeighbor ? macOSLayerContent(offsetSteps: leftStep) : .empty,
                rightContent: hasRightNeighbor ? macOSLayerContent(offsetSteps: rightStep) : .empty,
                hasLeftNeighbor: hasLeftNeighbor,
                hasRightNeighbor: hasRightNeighbor,
                pageAnimationEnabled: pageAnimationEnabled,
                turnCoordinator: macOSPageTurnCoordinator,
                onNext: { goToNextPage() },
                onPrevious: { goToPreviousPage() },
                onSwipeLeft: { animated in
                    if readingDirection == .rightToLeft {
                        goToPreviousPage(animated: animated)
                    } else {
                        goToNextPage(feedback: true, animated: animated)
                    }
                },
                onSwipeRight: { animated in
                    if readingDirection == .rightToLeft {
                        goToNextPage(feedback: true, animated: animated)
                    } else {
                        goToPreviousPage(animated: animated)
                    }
                },
                onSingleTap: { location, viewSize in
                    handleTapZone(location: location, viewSize: viewSize)
                },
                onLongPress: { location, view in
                    presentMacOSReaderContextMenu(at: location, in: view)
                },
                onDragOverlayActiveChanged: { active in
                    if isMacOSDragOverlayActive != active {
                        isMacOSDragOverlayActive = active
                    }
                },
                isZoomed: isZoomed
            )
        }
        .clipped()
        .onAppear {
            if vm.totalPages > 0 {
                hasAppliedInitialPage = true
                warmNeighborThumbnails(around: vm.currentPage)
            }
        }
        .onChange(of: vm.totalPages) { _, newTotal in
            if newTotal > 0 {
                hasAppliedInitialPage = true
                warmNeighborThumbnails(around: vm.currentPage)
            }
        }
        .onChange(of: vm.currentPage) { _, newPage in
            guard hasAppliedInitialPage, layoutTransitionAnchorPage == nil else { return }
            guard newPage >= 0, newPage < vm.totalPages else { return }
            warmNeighborThumbnails(around: newPage)
            saveReadingProgress()
            pageChangeTask?.cancel()
            pageChangeTask = Task {
                try? await Task.sleep(nanoseconds: 80_000_000)
                guard !Task.isCancelled else { return }
                await vm.onPageChange(newPage)
            }
        }
        .contextMenu {
            Button {
                copyCurrentReaderImage()
            } label: {
                Label("拷贝图片", systemImage: "doc.on.doc")
            }
            .disabled(vm.cachedImages[vm.currentPage] == nil)

            Button {
                saveCurrentReaderImage()
            } label: {
                Label("下载图片…", systemImage: "arrow.down.to.line")
            }
            .disabled(vm.imageURLs[vm.currentPage] == nil)

            Divider()

            Button {
                recognizeAndTranslateCurrentImage()
            } label: {
                Label(
                    AppLocalization.localized(isRecognizingImageText ? "正在识别文字…" : "翻译图片文字…"),
                    systemImage: "translate"
                )
            }
            .disabled(vm.cachedImages[vm.currentPage] == nil || isRecognizingImageText)

            Divider()

            Button {
                Task { await vm.loadOriginalImage(vm.currentPage) }
            } label: {
                Label(
                    AppLocalization.localized(vm.pagesUsingOriginalImage.contains(vm.currentPage) ? "已加载原图" : "加载原图"),
                    systemImage: "photo.badge.arrow.down"
                )
            }
            .disabled(vm.pagesUsingOriginalImage.contains(vm.currentPage))
        }
    }

    private func copyCurrentReaderImage() {
        guard let image = vm.cachedImages[vm.currentPage] else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects([image])
    }

    private func recognizeAndTranslateCurrentImage() {
        recognizeAndTranslateImage(at: vm.currentPage)
    }

    private func saveCurrentReaderImage() {
        let page = vm.currentPage
        let sourceExtension = vm.imageURLs[page]
            .flatMap(URL.init(string:))?
            .pathExtension
            .lowercased()
        let fileExtension = (sourceExtension?.isEmpty == false ? sourceExtension : nil) ?? "jpg"

        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(gid)-\(page + 1).\(fileExtension)"
        panel.canCreateDirectories = true
        panel.allowedContentTypes = [UTType(filenameExtension: fileExtension) ?? .image]

        let save: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let destination = panel.url else { return }
            Task {
                do {
                    let data = try await vm.sourceImageData(for: page)
                    try data.write(to: destination, options: .atomic)
                } catch {
                    debugLog("[Reader] Saving image failed: \(error.localizedDescription)")
                }
            }
        }

        if let readerWindow {
            panel.beginSheetModal(for: readerWindow, completionHandler: save)
        } else {
            save(panel.runModal())
        }
    }

    @MainActor
    private final class MacOSReaderMenuTarget: NSObject {
        static var retained: MacOSReaderMenuTarget?
        let actions: [Int: @MainActor () -> Void]

        init(actions: [Int: @MainActor () -> Void]) {
            self.actions = actions
        }

        @objc func performAction(_ sender: NSMenuItem) {
            actions[sender.tag]?()
        }
    }

    private func presentMacOSReaderContextMenu(at location: NSPoint, in view: NSView) {
        let page = vm.currentPage
        let hasImage = vm.cachedImages[page] != nil
        let hasURL = vm.imageURLs[page] != nil
        let isOriginalLoaded = vm.pagesUsingOriginalImage.contains(page)

        let target = MacOSReaderMenuTarget(actions: [
            0: { copyCurrentReaderImage() },
            1: { saveCurrentReaderImage() },
            2: { recognizeAndTranslateCurrentImage() },
            3: { Task { await vm.loadOriginalImage(page) } }
        ])
        MacOSReaderMenuTarget.retained = target

        let menu = NSMenu()
        menu.autoenablesItems = false

        func makeItem(_ title: String, symbol: String, tag: Int, enabled: Bool) -> NSMenuItem {
            let item = NSMenuItem(title: AppLocalization.localized(title), action: #selector(MacOSReaderMenuTarget.performAction(_:)), keyEquivalent: "")
            item.target = target
            item.tag = tag
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
            item.isEnabled = enabled
            return item
        }

        menu.addItem(makeItem("拷贝图片", symbol: "doc.on.doc", tag: 0, enabled: hasImage))
        menu.addItem(makeItem("下载图片…", symbol: "arrow.down.to.line", tag: 1, enabled: hasURL))
        menu.addItem(.separator())
        menu.addItem(makeItem(isRecognizingImageText ? "正在识别文字…" : "翻译图片文字…", symbol: "translate", tag: 2, enabled: hasImage && !isRecognizingImageText))
        menu.addItem(.separator())
        menu.addItem(makeItem(isOriginalLoaded ? "已加载原图" : "加载原图", symbol: "photo.badge.arrow.down", tag: 3, enabled: !isOriginalLoaded))
        menu.popUp(positioning: nil, at: location, in: view)
    }
    #endif

    private func recognizeAndTranslateImage(at index: Int) {
        guard !isRecognizingImageText, let image = vm.cachedImages[index] else { return }
        #if os(iOS)
        guard let cgImage = image.cgImage else { return }
        #else
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        #endif

        isRecognizingImageText = true
        Task {
            do {
                var request = RecognizeTextRequest()
                request.recognitionLevel = .accurate
                request.automaticallyDetectsLanguage = true
                request.usesLanguageCorrection = true

                let observations = try await request.perform(on: cgImage)
                let text = observations
                    .compactMap { $0.topCandidates(1).first?.string }
                    .joined(separator: "\n")
                    .trimmingCharacters(in: .whitespacesAndNewlines)

                isRecognizingImageText = false
                if text.isEmpty {
                    imageTranslationError = AppLocalization.localized("当前页面没有识别到可翻译的文字。")
                    showImageTranslationError = true
                } else {
                    recognizedImageText = text
                    showImageTranslation = true
                }
            } catch is CancellationError {
                isRecognizingImageText = false
            } catch {
                isRecognizingImageText = false
                imageTranslationError = error.localizedDescription
                showImageTranslationError = true
            }
        }
    }

    // MARK: - Spread Page View (双页合成视图)

    /// 显示一个 spread (单页或双页合成) — 使用 ViewModel 合成图；
    /// 双页仅加载其中一页时，先行把已就绪页固定在对应的左/右半屏贴近中缝的位置，
    /// 另一半完成并切换合成图时保持原位不跳变。
    @ViewBuilder
    private func spreadPageView(spread: PageSpread) -> some View {
        let composited = vm.spreadImage(at: spread.id, direction: readingDirection)
        ReaderGentleImageReveal(isLoaded: composited != nil, reduceMotion: reduceMotion) {
            if let composited {
                readerImageContextMenu(for: spread.pages) {
                    #if os(macOS)
                    ZoomableImageView(
                        image: composited,
                        scaleMode: scaleMode,
                        startPosition: startPosition,
                        allowsHorizontalScrollAtMinZoom: false,
                        backgroundColor: NSColor(readerAmbientColor),
                        onSingleTap: { location, viewSize in
                            handleTapZone(location: location, viewSize: viewSize)
                        },
                        onZoomChanged: { zoomed in
                            isZoomed = zoomed
                        },
                        pageSwipeAnimationEnabled: pageAnimationEnabled,
                        onSwipeLeft: handleReaderSwipeLeft,
                        onSwipeRight: handleReaderSwipeRight,
                        onLongPress: { location, view in
                            presentMacOSReaderContextMenu(at: location, in: view)
                        }
                    )
                    .modifier(readerImageFilter)
                    #else
                    ZoomableImageView(
                        image: composited,
                        scaleMode: scaleMode,
                        startPosition: startPosition,
                        allowsHorizontalScrollAtMinZoom: false,
                        onSingleTap: { location, viewSize in
                            handleTapZone(location: location, viewSize: viewSize)
                        },
                        onZoomChanged: { zoomed in
                            isZoomed = zoomed
                        },
                        pageSwipeAnimationEnabled: pageAnimationEnabled,
                        onSwipeLeft: handleReaderSwipeLeft,
                        onSwipeRight: handleReaderSwipeRight
                    )
                    .modifier(readerImageFilter)
                    #endif
                }
            }
        } placeholder: {
            GeometryReader { proxy in
                Group {
                    if let sec = spread.secondaryPage {
                        if spread.layout == .vertical {
                            let rTop = max(vm.knownAspectRatio(for: spread.primaryPage) ?? 1.5, 0.25)
                            let rBot = max(vm.knownAspectRatio(for: sec) ?? 1.5, 0.25)
                            let hTopUnit = 1.0 / rTop
                            let hBotUnit = 1.0 / rBot
                            let totalHUnit = max(hTopUnit + hBotUnit, 0.01)
                            let fitWidth = min(proxy.size.width, proxy.size.height / totalHUnit)
                            VStack(spacing: 0) {
                                spreadHalfSlot(page: spread.primaryPage, spineAlignment: .bottom)
                                    .frame(width: fitWidth, height: hTopUnit * fitWidth)
                                spreadHalfSlot(page: sec, spineAlignment: .top)
                                    .frame(width: fitWidth, height: hBotUnit * fitWidth)
                            }
                            .frame(width: proxy.size.width, height: proxy.size.height)
                        } else {
                            let leftPage = readingDirection == .rightToLeft ? sec : spread.primaryPage
                            let rightPage = readingDirection == .rightToLeft ? spread.primaryPage : sec
                            let rLeft = max(vm.knownAspectRatio(for: leftPage) ?? 0.72, 0.25)
                            let rRight = max(vm.knownAspectRatio(for: rightPage) ?? 0.72, 0.25)
                            let totalWUnit = max(rLeft + rRight, 0.01)
                            let fitHeight = min(proxy.size.height, proxy.size.width / totalWUnit)
                            HStack(spacing: 0) {
                                spreadHalfSlot(page: leftPage, spineAlignment: .trailing)
                                    .frame(width: rLeft * fitHeight, height: fitHeight)
                                spreadHalfSlot(page: rightPage, spineAlignment: .leading)
                                    .frame(width: rRight * fitHeight, height: fitHeight)
                            }
                            .environment(\.layoutDirection, .leftToRight)
                            .frame(width: proxy.size.width, height: proxy.size.height)
                        }
                    } else {
                        pageLoadingIndicator(
                            index: spread.primaryPage,
                            pageNumberLabel: "第 \(spread.primaryPage + 1) 页",
                            showsStatusOverlay: composited == nil
                        )
                        .frame(width: proxy.size.width, height: proxy.size.height)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture(coordinateSpace: .local) { location in
                    handleTapZone(location: location, viewSize: proxy.size)
                }
            }
        }
        .id(spread.id)
        .task(id: spreadPreparationID(spread)) {
            guard composited == nil else { return }
            await withTaskGroup(of: Void.self) { group in
                for p in spread.pages {
                    group.addTask {
                        await vm.loadPageWithRetry(p)
                        await vm.downloadImageData(p)
                    }
                }
            }
            await vm.prepareSpreadImage(at: spread.id, direction: readingDirection)
        }
    }

    @ViewBuilder
    private func spreadHalfSlot(page: Int, spineAlignment: Alignment) -> some View {
        let loadedImage = vm.image(at: page)
        ReaderGentleImageReveal(isLoaded: loadedImage != nil, reduceMotion: reduceMotion) {
            if let loadedImage {
                nativeImage(loadedImage)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .modifier(readerImageFilter)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: spineAlignment)
            }
        } placeholder: {
            pageLoadingIndicator(
                index: page,
                pageNumberLabel: "第 \(page + 1) 页",
                imageAlignment: spineAlignment,
                showsStatusOverlay: loadedImage == nil
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .id(page)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func spreadPreparationID(_ spread: PageSpread) -> String {
        let retryState = spread.pages.map { page in
            "\(page):\(vm.retryGeneration[page, default: 0])"
        }.joined(separator: ",")
        return "\(spread.id):\(readingDirection.rawValue):\(retryState)"
    }

    /// 单页加载指示器（复用于 spread、单页与纵向模式）；若该页已有缓存缩略图，则在背景显示模糊缩略图
    @ViewBuilder
    private func pageLoadingIndicator(
        index: Int,
        pageNumberLabel: String? = nil,
        imageAlignment: Alignment = .center,
        showsStatusOverlay: Bool = true
    ) -> some View {
        ZStack {
            if let thumbnail = vm.cachedThumbnail(for: index) {
                nativeImage(thumbnail)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .blur(radius: reduceTransparency ? 8 : 20)
                    .opacity(0.55)
                    .clipped()
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: imageAlignment)
                    .allowsHitTesting(false)
            }

            Group {
                if vm.errorPages.contains(index) {
                    VStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.title3)
                            .foregroundStyle(.white)
                        Text(vm.errorMessages[index] ?? "加载失败")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.78))
                            .multilineTextAlignment(.center)
                        Button("重新加载") {
                            Task { await vm.retryLoadPage(index) }
                        }
                        .buttonStyle(.glassProminent)
                    }
                } else if let progress = vm.downloadProgress[index], progress > 0 {
                    VStack(spacing: 8) {
                        ZStack {
                            Circle()
                                .stroke(Color.white.opacity(0.24), lineWidth: 3)
                                .frame(width: 48, height: 48)
                            Circle()
                                .trim(from: 0, to: progress)
                                .stroke(Color.white, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                                .frame(width: 48, height: 48)
                                .rotationEffect(.degrees(-90))
                                .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: progress)
                            Text("\(Int(progress * 100))%")
                                .font(.system(size: 12, weight: .bold).monospacedDigit())
                                .contentTransition(.numericText())
                                .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: Int(progress * 100))
                                .foregroundStyle(.white)
                        }
                        if let pageNumberLabel {
                            Text(pageNumberLabel)
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.white.opacity(0.75))
                        }
                    }
                } else if let retryCount = vm.retryingPages[index], retryCount > 0 {
                    ReaderLoadingPulseView(label: "重试 \(retryCount)/5")
                } else {
                    ReaderLoadingPulseView(label: pageNumberLabel)
                }
            }
            .opacity(showsStatusOverlay ? 1 : 0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: showsStatusOverlay)
        }
        .task(id: index) {
            vm.prepareCachedThumbnail(for: index)
        }
    }

    // MARK: - Vertical Scroll Reader
    // Perf P0-2: 使用 .scrollPosition(id:) 替代 GeometryReader + PreferenceKey
    // 原实现每个 page item 绑定 GeometryReader，滚动每帧触发 preference 级联
    // .scrollPosition 是 SwiftUI 原生 API，内部由 runtime 高效追踪

    private func verticalScrollReader(geometry: GeometryProxy, contentWidthOverride: CGFloat? = nil) -> some View {
        let viewportWidth = contentWidthOverride ?? geometry.size.width
        let contentWidth = viewportWidth * verticalZoomScale
        let showInterval = verticalPageInterval

        let scrollAxes: Axis.Set = verticalZoomScale > 1.01 ? [.vertical, .horizontal] : .vertical
        return ZStack(alignment: .top) {
            ScrollViewReader { proxy in
                ScrollView(scrollAxes, showsIndicators: false) {
                    LazyVStack(spacing: showInterval ? 8 : 0) {
                        ForEach(0..<vm.totalPages, id: \.self) { idx in
                            verticalPageImage(index: idx)
                                .frame(width: contentWidth)
                                .id(idx)
                        }
                    }
                    .frame(minWidth: viewportWidth, alignment: .center)
                }
                .scrollTargetLayout()
                .scrollPosition($verticalScrollPosition, anchor: .top)
                .onScrollGeometryChange(for: VerticalScrollMetrics.self) { geo in
                    VerticalScrollMetrics(
                        offsetY: geo.contentOffset.y,
                        contentHeight: geo.contentSize.height,
                        viewportHeight: geo.containerSize.height
                    )
                } action: { _, metrics in
                    verticalMetricsBox.offsetY = metrics.offsetY
                    verticalMetricsBox.contentHeight = metrics.contentHeight
                    verticalMetricsBox.viewportHeight = metrics.viewportHeight
                }
                .onChange(of: verticalScrollPosition.viewID(type: Int.self)) { _, newID in
                    if vm.verticalScrollPage != newID {
                        vm.verticalScrollPage = newID
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .contentShape(Rectangle())
                // 移除了单击 TapGesture: 防止滚动时误触工具栏；
                // 全平台纵向阅读支持双击切换与双指缩放（可缩小至 35%，在 100% 默认位置带阻尼与防误触死区）。
                .simultaneousGesture(
                    TapGesture(count: 2)
                        .onEnded {
                            let isLandscape = viewportWidth > geometry.size.height * 1.15
                            let nextScale: CGFloat = abs(verticalZoomScale - 1.0) > 0.05
                                ? 1.0
                                : (isLandscape ? 0.62 : 1.8)
                            withAnimation(.snappy(duration: 0.24)) {
                                verticalZoomScale = nextScale
                                verticalBaseScale = nextScale
                            }
                            Haptics.select()
                            flashVerticalZoomBadge()
                        }
                )
                .simultaneousGesture(
                    MagnifyGesture()
                        .onChanged { value in
                            handleVerticalPinchChanged(value.magnification)
                        }
                        .onEnded { _ in
                            handleVerticalPinchEnded()
                        }
                )
                .task(id: vm.totalPages) {
                    guard vm.currentPage > 0, !hasAppliedInitialScroll else { return }
                    try? await Task.sleep(for: .milliseconds(50))
                    guard !Task.isCancelled else { return }
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        proxy.scrollTo(vm.currentPage, anchor: .top)
                    }
                    vm.verticalScrollPage = vm.currentPage
                    hasAppliedInitialScroll = true
                }
                .onChange(of: vm.verticalScrollPage) { _, newPage in
                    // 滚动引起的页码变化 → 同步 currentPage（布局/折叠切换期间忽略瞬态回调）
                    guard layoutTransitionAnchorPage == nil,
                          let page = newPage, page != vm.currentPage else { return }
                    isUpdatingFromScroll = true
                    vm.synchronizePagePosition(page)
                    lastScrollChangeTime = Date()
                    verticalProgressSaveTask?.cancel()
                    verticalProgressSaveTask = Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(250))
                        guard !Task.isCancelled else { return }
                        saveReadingProgress()
                    }
                    Task { @MainActor in
                        await Task.yield()
                        isUpdatingFromScroll = false
                    }
                }
                .onChange(of: vm.currentPage) { _, newPage in
                    // 外部翻页 (键盘/slider/浮动按钮) → 滚动到目标页
                    if !isUpdatingFromScroll {
                        withAnimation(.easeInOut(duration: 0.3)) {
                            proxy.scrollTo(newPage, anchor: .top)
                        }
                        vm.verticalScrollPage = newPage
                        saveReadingProgress()
                    }
                }
            }

            if showVerticalZoomBadge {
                Text("\(Int((verticalZoomScale * 100).rounded()))%")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .glassEffect(.regular, in: .capsule)
                    .padding(.top, max(72, geometry.safeAreaInsets.top + 62))
                    .transition(.opacity.combined(with: .scale(scale: 0.92)))
                    .allowsHitTesting(false)
            }
        }
        .animation(.easeOut(duration: 0.18), value: showVerticalZoomBadge)
    }

    /// 纵向缩放手势：起手设置防误触死区、降低灵敏度，并在 1.0 默认比例附近提供阻尼吸附。
    private func handleVerticalPinchChanged(_ magnification: CGFloat) {
        let activationDeadzone: CGFloat = 0.08
        let rawDelta = magnification - 1.0
        if !verticalPinchActive {
            guard abs(rawDelta) >= activationDeadzone else { return }
            verticalPinchActive = true
        }

        let adjustedDelta: CGFloat
        if rawDelta > activationDeadzone {
            adjustedDelta = (rawDelta - activationDeadzone) * 0.82
        } else if rawDelta < -activationDeadzone {
            adjustedDelta = (rawDelta + activationDeadzone) * 0.82
        } else {
            adjustedDelta = 0
        }

        let rawScale = max(0.35, min(3.0, verticalBaseScale * (1.0 + adjustedDelta)))
        let detentRange: ClosedRange<CGFloat> = 0.94...1.06
        if detentRange.contains(rawScale) {
            if !verticalDetentEngaged {
                verticalDetentEngaged = true
                Haptics.select()
            }
            verticalZoomScale = 1.0 + (rawScale - 1.0) * 0.18
        } else {
            verticalDetentEngaged = false
            verticalZoomScale = rawScale
        }
        flashVerticalZoomBadge()
    }

    private func handleVerticalPinchEnded() {
        let wasActive = verticalPinchActive
        verticalPinchActive = false
        verticalDetentEngaged = false
        guard wasActive else { return }

        if abs(verticalZoomScale - 1.0) < 0.08 {
            withAnimation(.snappy(duration: 0.22)) {
                verticalZoomScale = 1.0
                verticalBaseScale = 1.0
            }
        } else {
            verticalBaseScale = verticalZoomScale
        }
        flashVerticalZoomBadge()
    }

    private func flashVerticalZoomBadge() {
        showVerticalZoomBadge = true
        verticalZoomBadgeTask?.cancel()
        verticalZoomBadgeTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1100))
            guard !Task.isCancelled else { return }
            showVerticalZoomBadge = false
        }
    }

    private struct VerticalScrollMetrics: Equatable {
        let offsetY: CGFloat
        let contentHeight: CGFloat
        let viewportHeight: CGFloat
    }

    private final class VerticalScrollMetricsBox {
        var offsetY: CGFloat = 0
        var contentHeight: CGFloat = 0
        var viewportHeight: CGFloat = 0
    }

    /// 纵向连续阅读时按单屏高度（85% 视口）平滑滚动，适配 iPhone/iPad/Mac 键盘 Page Up/Down 与上下方向键。
    private func scrollVerticalByScreen(direction: CGFloat) {
        let viewport = verticalMetricsBox.viewportHeight > 0 ? verticalMetricsBox.viewportHeight : readerViewportSize.height
        guard viewport > 0 else { return }
        let step = viewport * 0.85
        let maxOffset = max(0, verticalMetricsBox.contentHeight - viewport)
        let targetY = min(max(0, verticalMetricsBox.offsetY + direction * step), maxOffset)
        if pageAnimationEnabled {
            withAnimation(.smooth(duration: 0.22)) {
                verticalScrollPosition.scrollTo(y: targetY)
            }
        } else {
            verticalScrollPosition.scrollTo(y: targetY)
        }
    }

    /// 垂直滚动模式的页面图片 — 宽度撑满、高度按比例；加载前后复用已知宽高比，避免高度突跳
    @ViewBuilder
    private func verticalPageImage(index: Int) -> some View {
        let isError = vm.errorPages.contains(index)
        let cachedImage = isError ? nil : vm.image(at: index)
        let placeholderAspectRatio = max(0.35, min(3.0, vm.knownAspectRatio(for: index) ?? 0.71))
        let pageTaskID = "\(index)_\(vm.imageURLs[index] ?? "")_\(vm.retryGeneration[index, default: 0])"
        ReaderGentleImageReveal(isLoaded: cachedImage != nil, reduceMotion: reduceMotion) {
            if let cachedImage {
                let imgSize = cachedImage.size
                let ratio = imgSize.width > 0 ? imgSize.height / imgSize.width : (1.0 / placeholderAspectRatio)
                readerImageContextMenu(for: [index]) {
                    if cachedImage.isAnimatedPlatformImage {
                        PlatformAnimatedImageView(image: cachedImage, contentMode: .fit)
                            .modifier(readerImageFilter)
                            .frame(maxWidth: .infinity)
                            .aspectRatio(1.0 / ratio, contentMode: .fit)
                    } else {
                        nativeImage(cachedImage)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .modifier(readerImageFilter)
                            .frame(maxWidth: .infinity)
                            .aspectRatio(1.0 / ratio, contentMode: .fit)
                    }
                }
            }
        } placeholder: {
            pageLoadingIndicator(
                index: index,
                pageNumberLabel: isError ? nil : "第 \(index + 1) 页",
                showsStatusOverlay: cachedImage == nil
            )
            .frame(maxWidth: .infinity)
            .aspectRatio(placeholderAspectRatio, contentMode: .fit)
        }
        .id(index)
        .task(id: pageTaskID) {
            guard !vm.errorPages.contains(index), vm.image(at: index) == nil else { return }
            if vm.imageURLs[index] != nil {
                await vm.downloadImageData(index)
            } else {
                await vm.loadPageWithRetry(index)
            }
        }
    }

    // MARK: - Single Page Image (翻页模式单页)

    private func pageImage(index: Int) -> some View {
        let isError = vm.errorPages.contains(index)
        let cachedImage = isError ? nil : vm.image(at: index)
        let pageTaskID = "\(index)_\(vm.imageURLs[index] ?? "")_\(vm.retryGeneration[index, default: 0])"
        return ReaderGentleImageReveal(isLoaded: cachedImage != nil, reduceMotion: reduceMotion) {
            if let cachedImage {
                readerImageContextMenu(for: [index]) {
                    #if os(macOS)
                    ZoomableImageView(
                        image: cachedImage,
                        scaleMode: scaleMode,
                        startPosition: startPosition,
                        allowsHorizontalScrollAtMinZoom: readingDirection == .topToBottom,
                        backgroundColor: NSColor(readerAmbientColor),
                        onSingleTap: { location, viewSize in
                            handleTapZone(location: location, viewSize: viewSize)
                        },
                        onZoomChanged: { zoomed in
                            isZoomed = zoomed
                        },
                        pageSwipeAnimationEnabled: pageAnimationEnabled,
                        onSwipeLeft: handleReaderSwipeLeft,
                        onSwipeRight: handleReaderSwipeRight,
                        onLongPress: { location, view in
                            presentMacOSReaderContextMenu(at: location, in: view)
                        }
                    )
                    .modifier(readerImageFilter)
                    #else
                    ZoomableImageView(
                        image: cachedImage,
                        scaleMode: scaleMode,
                        startPosition: startPosition,
                        allowsHorizontalScrollAtMinZoom: readingDirection == .topToBottom,
                        onSingleTap: { location, viewSize in
                            handleTapZone(location: location, viewSize: viewSize)
                        },
                        onZoomChanged: { zoomed in
                            isZoomed = zoomed
                        },
                        pageSwipeAnimationEnabled: pageAnimationEnabled,
                        onSwipeLeft: handleReaderSwipeLeft,
                        onSwipeRight: handleReaderSwipeRight
                    )
                    .modifier(readerImageFilter)
                    #endif
                }
            }
        } placeholder: {
            GeometryReader { proxy in
                pageLoadingIndicator(
                    index: index,
                    pageNumberLabel: isError ? nil : "第 \(index + 1) 页",
                    showsStatusOverlay: cachedImage == nil
                )
                .frame(width: proxy.size.width, height: proxy.size.height)
                .contentShape(Rectangle())
                .onTapGesture(coordinateSpace: .local) { location in
                    handleTapZone(location: location, viewSize: proxy.size)
                }
            }
        }
        .id(index)
        .task(id: pageTaskID) {
            guard !vm.errorPages.contains(index), vm.image(at: index) == nil else { return }
            if vm.imageURLs[index] != nil {
                await vm.downloadImageData(index)
            } else {
                await vm.loadPageWithRetry(index)
            }
        }
    }

    /// iOS/iPadOS 使用系统 context menu 提供长按操作。macOS 已在阅读器
    /// 外层提供右键菜单，因此保持原有实现，避免出现重复菜单。
    @ViewBuilder
    private func readerImageContextMenu<Content: View>(
        for pageIndices: [Int],
        @ViewBuilder content: () -> Content
    ) -> some View {
        #if os(iOS)
        content()
            .contextMenu {
                Button {
                    Task {
                        for index in pageIndices where !vm.pagesUsingOriginalImage.contains(index) {
                            await vm.loadOriginalImage(index)
                        }
                    }
                } label: {
                    Label("加载原图", systemImage: "photo.badge.arrow.down")
                }
                .disabled(pageIndices.allSatisfy(vm.pagesUsingOriginalImage.contains))

                Button {
                    if let page = pageIndices.first {
                        recognizeAndTranslateImage(at: page)
                    }
                } label: {
                    Label(
                        AppLocalization.localized(isRecognizingImageText ? "正在识别文字…" : "翻译图片文字…"),
                        systemImage: "translate"
                    )
                }
                .disabled(
                    isRecognizingImageText
                        || pageIndices.first.flatMap { vm.cachedImages[$0] } == nil
                )

                Button {
                    if let page = pageIndices.first {
                        saveReaderImage(page)
                    }
                } label: {
                    Label("保存图片", systemImage: "square.and.arrow.down")
                }
                .disabled(pageIndices.first.flatMap { vm.cachedImages[$0] } == nil)

                Button {
                    if let page = pageIndices.first {
                        copyReaderImage(page)
                    }
                } label: {
                    Label("拷贝图片", systemImage: "doc.on.doc")
                }
                .disabled(pageIndices.first.flatMap { vm.cachedImages[$0] } == nil)
            }
        #else
        content()
        #endif
    }

    #if os(iOS)
    private func saveReaderImage(_ index: Int) {
        let fallbackImage = vm.cachedImages[index]
        Task {
            do {
                if let rawData = try? await vm.sourceImageData(for: index) {
                    try await PHPhotoLibrary.shared().performChanges {
                        let request = PHAssetCreationRequest.forAsset()
                        request.addResource(with: .photo, data: rawData, options: nil)
                    }
                } else if let fallbackImage {
                    try await PHPhotoLibrary.shared().performChanges {
                        PHAssetChangeRequest.creationRequestForAsset(from: fallbackImage)
                    }
                } else {
                    return
                }
                Haptics.success()
            } catch {
                ErrorHandler.shared.handle(error, context: "SaveReaderImage")
            }
        }
    }

    private func copyReaderImage(_ index: Int) {
        guard let image = vm.cachedImages[index] else { return }
        UIPasteboard.general.image = image
    }
    #endif

    // MARK: - Tap Zone Detection

    private func handleReaderSwipeLeft() {
        readingDirection == .rightToLeft ? goToPreviousPage() : goToNextPage()
    }

    private func handleReaderSwipeRight() {
        readingDirection == .rightToLeft ? goToNextPage() : goToPreviousPage()
    }

    private func handleTapZone(location: CGPoint, viewSize: CGSize) {
        guard viewSize.width > 0 && viewSize.height > 0 else { return }

        #if os(macOS)
        if isFullScreen && showOverlay {
            withAnimation(.easeInOut(duration: 0.2)) { showOverlay = false }
            return
        }
        #endif

        let relX = location.x / viewSize.width
        let relY = location.y / viewSize.height

        guard relY > tapZoneVerticalDeadZone && relY < (1 - tapZoneVerticalDeadZone) else {
            return
        }

        if relX < tapZoneRatio {
            if readingDirection == .rightToLeft {
                goToNextPage()
            } else if readingDirection == .leftToRight {
                goToPreviousPage()
            } else {
                withAnimation(.easeInOut(duration: 0.2)) { showOverlay.toggle() }
            }
        } else if relX > (1 - tapZoneRatio) {
            if readingDirection == .rightToLeft {
                goToPreviousPage()
            } else if readingDirection == .leftToRight {
                goToNextPage()
            } else {
                withAnimation(.easeInOut(duration: 0.2)) { showOverlay.toggle() }
            }
        } else {
            withAnimation(.easeInOut(duration: 0.2)) { showOverlay.toggle() }
        }
    }

    // MARK: - Reader Tutorial Overlay

    private func readerTutorialOverlay(geometry: GeometryProxy) -> some View {
        let w = geometry.size.width
        let h = geometry.size.height
        let sideW = w * tapZoneRatio
        let deadH = h * tapZoneVerticalDeadZone

        return ZStack {
            Color.black.opacity(0.75)
                .ignoresSafeArea()

            // 左侧区域标注
            VStack(spacing: 4) {
                Image(systemName: readingDirection == .rightToLeft ? "arrow.right" : "arrow.left")
                    .font(.title2)
                Text(AppLocalization.localized(readingDirection == .rightToLeft ? "下一页" : "上一页"))
                    .font(.caption.bold())
            }
            .foregroundStyle(.white)
            .position(x: sideW / 2, y: h / 2)

            // 中央区域标注
            VStack(spacing: 8) {
                Image(systemName: "hand.tap")
                    .font(.title)
                Text("单击: 显示/隐藏工具栏")
                    .font(.caption.bold())
                Divider()
                    .frame(width: 80)
                    .overlay(Color.white.opacity(0.5))
                Image(systemName: "hand.tap")
                    .font(.title)
                    .overlay(
                        Image(systemName: "hand.tap")
                            .font(.title)
                            .offset(x: 2, y: 2)
                            .opacity(0.5)
                    )
                Text("双击: 放大/复原")
                    .font(.caption.bold())
            }
            .foregroundStyle(.white)
            .position(x: w / 2, y: h / 2)

            // 右侧区域标注
            VStack(spacing: 4) {
                Image(systemName: readingDirection == .rightToLeft ? "arrow.left" : "arrow.right")
                    .font(.title2)
                Text(AppLocalization.localized(readingDirection == .rightToLeft ? "上一页" : "下一页"))
                    .font(.caption.bold())
            }
            .foregroundStyle(.white)
            .position(x: w - sideW / 2, y: h / 2)

            // 上方死区标注
            Text("死区 (不响应)")
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.5))
                .position(x: w / 2, y: deadH / 2)

            // 下方死区标注
            Text("死区 (不响应)")
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.5))
                .position(x: w / 2, y: h - deadH / 2)

            // 左右滑动翻页提示
            VStack(spacing: 4) {
                Image(systemName: "hand.draw")
                    .font(.title3)
                Text("左右滑动也可以翻页")
                    .font(.caption)
            }
            .foregroundStyle(.white.opacity(0.8))
            .position(x: w / 2, y: h - deadH - 40)

            // 关闭按钮
            VStack {
                Spacer()
                Button {
                    withAnimation(.easeInOut(duration: 0.3)) {
                        showTutorial = false
                    }
                    UserDefaults.standard.set(true, forKey: "reader_tutorial_shown")
                } label: {
                    Text("我知道了")
                        .font(.headline)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 32)
                        .padding(.vertical, 12)
                }
                .buttonStyle(.glassProminent)
                .padding(.bottom, max(40, geometry.safeAreaInsets.bottom + 20))
            }

            // 区域分界线
            Rectangle()
                .fill(.white.opacity(0.2))
                .frame(width: 1, height: h - deadH * 2)
                .position(x: sideW, y: h / 2)
            Rectangle()
                .fill(.white.opacity(0.2))
                .frame(width: 1, height: h - deadH * 2)
                .position(x: w - sideW, y: h / 2)
            Rectangle()
                .fill(.white.opacity(0.15))
                .frame(width: w, height: 1)
                .position(x: w / 2, y: deadH)
            Rectangle()
                .fill(.white.opacity(0.15))
                .frame(width: w, height: 1)
                .position(x: w / 2, y: h - deadH)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            withAnimation(.easeInOut(duration: 0.3)) {
                showTutorial = false
            }
            UserDefaults.standard.set(true, forKey: "reader_tutorial_shown")
        }
    }

    // MARK: - Immersive Overlay (沉浸式工具栏)

    /// 顶部/底部工具栏以滑入动画出现，对齐 Apple HIG 沉浸式媒体体验。
    /// 在 iPhone Duo（`toolbarVerticalEdge != nil`）全屏阅读时，遵循官方 Vertical Controls 规范：
    /// 关闭（退出）按钮与设置按钮收纳到侧边垂直操作栏（默认右侧，按关闭在上、设置在下的顺序排布）。
    private func verticalBookDivision(in geometry: GeometryProxy, from division: CGRect?) -> CGRect? {
        guard let division,
              division.height > division.width,
              division.minX >= 220,
              (geometry.size.width - division.maxX) >= 220 else { return nil }
        return division
    }

    /// 半开横折（桌面姿态）下半屏专属控制区：与 iPad 玻璃控制面板保持一致的外观与层次。
    private func tabletopControlDeck(geometry: GeometryProxy, division: CGRect) -> some View {
        let chromeInsets = readerOverlayChromeInsets(geometry)
        let controlHeight: CGFloat = 44
        return VStack(spacing: 14) {
            ZStack {
                GlassEffectContainer(spacing: 12) {
                    readerPageCounterCapsule(controlHeight: controlHeight)
                }

                HStack(spacing: 12) {
                    Spacer()
                    GlassEffectContainer(spacing: 12) {
                        HStack(spacing: 10) {
                            readerCircularGlassButton(
                                systemImage: "gearshape",
                                size: controlHeight,
                                iconSize: 15,
                                weight: .semibold,
                                help: "阅读设置",
                                accessibilityLabel: "阅读设置"
                            ) {
                                showSettings = true
                            }

                            readerCircularGlassButton(
                                systemImage: "xmark",
                                size: controlHeight,
                                iconSize: 15,
                                weight: .semibold,
                                help: "关闭阅读器",
                                accessibilityLabel: "关闭阅读器"
                            ) {
                                dismiss()
                            }
                        }
                    }
                }
            }
            .foregroundStyle(.primary)

            GlassEffectContainer(spacing: 8) {
                VStack(spacing: 10) {
                    bottomBarHeaderRow(isCompact: geometry.size.width < 500)
                    bottomBarSliderRow
                }
                .foregroundStyle(.primary)
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                .buttonStyle(.glass)
                .frame(maxWidth: 760)
            }
        }
        .padding(.leading, max(20, chromeInsets.bottomLeading))
        .padding(.trailing, max(20, chromeInsets.bottomTrailing))
        .padding(.top, 14)
        .padding(.bottom, max(18, chromeInsets.rawBottom + 10))
    }

    /// 统一的全区域可点击圆形液态玻璃按钮：确保整个圆形尺寸都处于 Button label 热区内，
    /// 避免 iOS 上点击按钮边缘时穿透到阅读器画布导致无响应。
    private func readerCircularGlassButton(
        systemImage: String,
        size: CGFloat,
        iconSize: CGFloat = 16,
        weight: Font.Weight = .semibold,
        help: String,
        accessibilityLabel: String,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: iconSize, weight: weight))
                .frame(width: size, height: size)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .adaptiveGlassSurface(in: Circle(), interactive: true)
        .contentShape(Circle())
        .disabled(disabled)
        .opacity(disabled ? 0.35 : 1)
        .help(help)
        .accessibilityLabel(accessibilityLabel)
    }

    private func immersiveOverlay(geometry: GeometryProxy, verticalDivision: CGRect? = nil) -> some View {
        let verticalEdge = toolbarVerticalEdge
        let bookDivision = verticalBookDivision(in: geometry, from: verticalDivision)
        return ZStack {
            VStack {
                if showOverlay {
                    if verticalEdge != nil {
                        topPageIndicatorBar(geometry: geometry, bookDivision: bookDivision)
                            .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                    } else {
                        topBar(geometry: geometry)
                            .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                    }
                }

                Spacer()

                if showOverlay {
                    bottomBar(geometry: geometry, bookDivision: bookDivision)
                        .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                }
            }

            if let edge = verticalEdge {
                verticalControlRail(geometry: geometry, edge: edge)
            }
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.32, extraBounce: 0.04), value: showOverlay)
    }

    private func topPageIndicatorBar(geometry: GeometryProxy, bookDivision: CGRect? = nil) -> some View {
        let controlHeight: CGFloat = 44
        let chromeInsets = readerOverlayChromeInsets(geometry)
        let alignLeading = toolbarVerticalEdge == .leading
        let leadingPad: CGFloat = {
            if let bookDivision, !alignLeading {
                return max(chromeInsets.topLeading, bookDivision.maxX + 12)
            }
            return chromeInsets.topLeading
        }()
        let trailingPad: CGFloat = {
            if let bookDivision, alignLeading {
                return max(chromeInsets.topTrailing, geometry.size.width - bookDivision.minX + 12)
            }
            return chromeInsets.topTrailing
        }()
        return GlassEffectContainer(spacing: 12) {
            readerPageCounterCapsule(controlHeight: controlHeight)
        }
        .foregroundStyle(.primary)
        .frame(maxWidth: .infinity)
        .padding(.leading, leadingPad)
        .padding(.trailing, trailingPad)
        .padding(.top, chromeInsets.top)
    }

    /// 侧边控制栏：翻页按钮常驻于灵动岛下方并垂直居中对齐；
    /// 完整状态在翻页按钮下方展示退出与设置按钮，精简状态由这两个按钮变形为当前页码按钮（点击展开完整面板）。
    private func verticalControlRail(geometry: GeometryProxy, edge: HorizontalEdge) -> some View {
        let buttonSize: CGFloat = 40
        let chromeInsets = readerOverlayChromeInsets(geometry)
        let isLeading = edge == .leading
        let sideInset = isLeading ? chromeInsets.verticalRailLeading : chromeInsets.verticalRailTrailing
        let topInset = chromeInsets.verticalRailTop
        let isRTL = readingDirection == .rightToLeft
        let isVertical = readingDirection == .topToBottom
        let isFirstPage = vm.currentPage <= 0
        let isLastPage = vm.currentPage >= vm.totalPages - 1

        let firstNavDisabled = isVertical ? isFirstPage : (isRTL ? isLastPage : isFirstPage)
        let secondNavDisabled = isVertical ? isLastPage : (isRTL ? isFirstPage : isLastPage)
        let firstNavLabel = AppLocalization.localized(isVertical ? "上一页" : (isRTL ? "下一页" : "上一页"))
        let secondNavLabel = AppLocalization.localized(isVertical ? "下一页" : (isRTL ? "上一页" : "下一页"))

        return VStack {
            HStack {
                if !isLeading { Spacer() }

                GlassEffectContainer(spacing: 10) {
                    VStack(spacing: 10) {
                        readerCircularGlassButton(
                            systemImage: isVertical ? "chevron.up" : "chevron.left",
                            size: buttonSize,
                            iconSize: 14,
                            weight: .bold,
                            help: firstNavLabel,
                            accessibilityLabel: firstNavLabel,
                            disabled: firstNavDisabled
                        ) {
                            if isVertical {
                                goToPreviousPage()
                            } else if isRTL {
                                goToNextPage()
                            } else {
                                goToPreviousPage()
                            }
                        }
                        .glassEffectID("rail-nav-first", in: verticalRailMorphNamespace)

                        readerCircularGlassButton(
                            systemImage: isVertical ? "chevron.down" : "chevron.right",
                            size: buttonSize,
                            iconSize: 14,
                            weight: .bold,
                            help: secondNavLabel,
                            accessibilityLabel: secondNavLabel,
                            disabled: secondNavDisabled
                        ) {
                            if isVertical {
                                goToNextPage()
                            } else if isRTL {
                                goToPreviousPage()
                            } else {
                                goToNextPage()
                            }
                        }
                        .glassEffectID("rail-nav-second", in: verticalRailMorphNamespace)

                        Color.clear
                            .frame(width: buttonSize, height: 4)
                            .accessibilityHidden(true)

                        if showOverlay {
                            readerCircularGlassButton(
                                systemImage: "gearshape",
                                size: buttonSize,
                                iconSize: 14,
                                weight: .semibold,
                                help: "阅读设置",
                                accessibilityLabel: "阅读设置"
                            ) {
                                showSettings = true
                            }
                            .glassEffectID("rail-action-primary", in: verticalRailMorphNamespace)

                            readerCircularGlassButton(
                                systemImage: "xmark",
                                size: buttonSize,
                                iconSize: 14,
                                weight: .semibold,
                                help: "关闭阅读器",
                                accessibilityLabel: "关闭阅读器"
                            ) {
                                dismiss()
                            }
                            .glassEffectID("rail-action-secondary", in: verticalRailMorphNamespace)
                        } else if vm.totalPages > 0 {
                            Button {
                                withAnimation(.snappy(duration: 0.32, extraBounce: 0.04)) {
                                    showOverlay = true
                                }
                            } label: {
                                Text("\(vm.currentPage + 1)")
                                    .font(.system(size: 13, weight: .semibold).monospacedDigit())
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.7)
                                    .padding(.horizontal, 4)
                                    .frame(width: buttonSize, height: buttonSize)
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .glassEffect(.regular.interactive(), in: .circle)
                            .contentShape(Circle())
                            .glassEffectID("rail-action-primary", in: verticalRailMorphNamespace)
                            .help("第 \(vm.currentPage + 1) 页，共 \(vm.totalPages) 页")
                            .accessibilityLabel("第 \(vm.currentPage + 1) 页，共 \(vm.totalPages) 页，点击显示控制栏")
                        }
                    }
                }
                .foregroundStyle(.primary)

                if isLeading { Spacer() }
            }
            .padding(.leading, isLeading ? sideInset : 0)
            .padding(.trailing, isLeading ? 0 : sideInset)
            .padding(.top, topInset)

            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private func readerPageCounterCapsule(controlHeight: CGFloat) -> some View {
        Group {
            if vm.isDoublePageEnabled, let currentIdx = vm.currentSpreadIndex, currentIdx < vm.spreads.count {
                let spread = vm.spreads[currentIdx]
                if let sec = spread.secondaryPage {
                    Text("\(spread.primaryPage + 1)–\(sec + 1) / \(vm.totalPages)")
                } else {
                    Text("\(spread.primaryPage + 1) / \(vm.totalPages)")
                }
            } else {
                Text("\(vm.currentPage + 1) / \(vm.totalPages)")
            }
        }
        .font(.subheadline.weight(.medium).monospacedDigit())
        .contentTransition(.numericText())
        .animation(reduceMotion ? nil : .snappy(duration: 0.24), value: vm.currentPage)
        .foregroundStyle(.primary)
        .padding(.horizontal, 16)
        .frame(height: controlHeight)
        .glassEffect(.regular, in: .capsule)
    }

    private func topBar(geometry: GeometryProxy) -> some View {
        let controlHeight: CGFloat = {
            #if os(iOS)
            44
            #else
            38
            #endif
        }()
        let chromeInsets = readerOverlayChromeInsets(geometry)

        return GlassEffectContainer(spacing: 12) {
            ZStack {
                // 页码显示 (双页模式标注 spread)
                readerPageCounterCapsule(controlHeight: controlHeight)

                HStack(spacing: 12) {
                    readerCircularGlassButton(
                        systemImage: "xmark",
                        size: controlHeight,
                        iconSize: 15,
                        weight: .semibold,
                        help: "关闭阅读器",
                        accessibilityLabel: "关闭阅读器"
                    ) {
                        dismiss()
                    }

                    Spacer(minLength: 96)

                    #if os(macOS)
                    readerCircularGlassButton(
                        systemImage: isFullScreen
                            ? "arrow.down.right.and.arrow.up.left"
                            : "arrow.up.left.and.arrow.down.right",
                        size: controlHeight,
                        iconSize: 15,
                        weight: .semibold,
                        help: AppLocalization.localized(isFullScreen ? "退出全屏" : "进入全屏"),
                        accessibilityLabel: AppLocalization.localized(isFullScreen ? "退出全屏" : "进入全屏")
                    ) {
                        toggleReaderFullscreen()
                    }
                    #endif

                    readerCircularGlassButton(
                        systemImage: "gearshape",
                        size: controlHeight,
                        iconSize: 15,
                        weight: .semibold,
                        help: "阅读设置",
                        accessibilityLabel: "阅读设置"
                    ) {
                        showSettings = true
                    }
                }
            }
        }
        .foregroundStyle(.primary)
        .padding(.leading, chromeInsets.topLeading)
        .padding(.trailing, chromeInsets.topTrailing)
        .padding(.top, chromeInsets.top)
    }

    private func bottomBar(geometry: GeometryProxy, bookDivision: CGRect? = nil) -> some View {
        let chromeInsets = readerOverlayChromeInsets(geometry)
        // iPhone Duo（含闭合与展开）统一对齐 iPad 的对称 24pt 连续圆角悬浮玻璃面板；
        // 仅在传统大圆角直板 iPhone 上保留底部同心大圆角。
        let usesIPadSymmetricPanel = toolbarVerticalEdge != nil || geometry.size.width >= 600
        let bottomCornerRadius = usesIPadSymmetricPanel
            ? 24
            : readerPanelOuterCornerRadius(geometry, safeBottom: chromeInsets.rawBottom)
        let topCornerRadius: CGFloat = usesIPadSymmetricPanel ? 24 : (chromeInsets.rawBottom >= 20 ? 28 : 24)
        let panelShape = UnevenRoundedRectangle(
            topLeadingRadius: topCornerRadius,
            bottomLeadingRadius: bottomCornerRadius,
            bottomTrailingRadius: bottomCornerRadius,
            topTrailingRadius: topCornerRadius,
            style: .continuous
        )

        let alignLeading = toolbarVerticalEdge == .leading
        let railClearance: CGFloat = toolbarVerticalEdge != nil ? 56 : 0
        let leadingPad: CGFloat = {
            var pad = chromeInsets.bottomLeading
            if toolbarVerticalEdge == .leading {
                pad = max(pad, chromeInsets.verticalRailLeading + railClearance)
            }
            if let bookDivision, !alignLeading {
                pad = max(pad, bookDivision.maxX + 12)
            }
            return pad
        }()
        let trailingPad: CGFloat = {
            var pad = chromeInsets.bottomTrailing
            if toolbarVerticalEdge == .trailing {
                pad = max(pad, chromeInsets.verticalRailTrailing + railClearance)
            }
            if let bookDivision, alignLeading {
                pad = max(pad, geometry.size.width - bookDivision.minX + 12)
            }
            return pad
        }()

        let isCompactPanel = geometry.size.width < 500
        return GlassEffectContainer(spacing: 8) {
            VStack(spacing: 8) {
                bottomBarHeaderRow(isCompact: isCompactPanel)
                bottomBarSliderRow
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, isCompactPanel ? 12 : 16)
            .padding(.vertical, 12)
            .glassEffect(.regular, in: panelShape)
            .buttonStyle(.glass)
            .frame(maxWidth: 760)
        }
        .padding(.leading, leadingPad)
        .padding(.trailing, trailingPad)
        .padding(.bottom, usesIPadSymmetricPanel ? max(18, chromeInsets.rawBottom + 10) : chromeInsets.bottom)
    }

    private func bottomBarHeaderRow(isCompact: Bool) -> some View {
        let autoPageTint: Color? = autoPageEnabled ? Color.accentColor : nil
        return HStack(spacing: isCompact ? 6 : 8) {
            Menu {
                ForEach(ReadingDirection.allCases, id: \.rawValue) { direction in
                    Button {
                        readingDirection = direction
                        AppSettings.shared.readingDirection = direction.rawValue
                    } label: {
                        Label(direction.label, systemImage: direction.icon)
                    }
                }
            } label: {
                Label(readingDirection.label, systemImage: readingDirection.icon)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .buttonBorderShape(.capsule)
            .help("阅读顺序")
            .accessibilityLabel("阅读顺序：\(readingDirection.label)")

            if supportsPageLayoutSelection {
                Menu {
                    ForEach(ReaderPageDisplayMode.allCases, id: \.rawValue) { mode in
                        Button {
                            pageDisplayMode = mode
                        } label: {
                            if pageDisplayMode == mode {
                                Label(mode.label, systemImage: "checkmark")
                            } else {
                                Text(mode.label)
                            }
                        }
                    }
                    Divider()
                    Toggle("自适应双页（宽图优化）", isOn: $adaptiveDoublePage)
                        .disabled(pageDisplayMode == .single || readingDirection == .topToBottom)
                    Toggle("第一页单独显示", isOn: $firstPageStandalone)
                        .disabled(pageDisplayMode == .single || readingDirection == .topToBottom)
                } label: {
                    Label(pageDisplayMode.label, systemImage: pageDisplayMode == .double ? "rectangle.split.2x1" : "rectangle")
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .buttonBorderShape(.capsule)
                .help("页面布局")
                .accessibilityLabel("页面布局：\(pageDisplayMode.label)")
            }

            Spacer(minLength: 4)
            Text(isCompact ? "\(vm.currentPage + 1)/\(vm.totalPages)" : "第 \(vm.currentPage + 1) 页，共 \(vm.totalPages) 页")
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .contentTransition(.numericText())
                .animation(reduceMotion ? nil : .snappy(duration: 0.24), value: vm.currentPage)

            Button {
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
                    toggleAutoPage()
                }
            } label: {
                Label(
                    AppLocalization.localized(autoPageEnabled ? "暂停" : "自动翻页"),
                    systemImage: autoPageEnabled ? "pause.fill" : "play.fill"
                )
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.glass(.regular.tint(autoPageTint)))
            .buttonBorderShape(.capsule)
            .accessibilityLabel(AppLocalization.localized(autoPageEnabled ? "暂停自动翻页" : "开始自动翻页"))
        }
        .font(.caption2)
        .foregroundStyle(.primary)
    }

    private var bottomBarSliderRow: some View {
        let isRTL = readingDirection == .rightToLeft
        let leftDisabled = isRTL ? vm.currentPage == vm.totalPages - 1 : vm.currentPage == 0
        let rightDisabled = isRTL ? vm.currentPage == 0 : vm.currentPage == vm.totalPages - 1
        let leftLabel = AppLocalization.localized(isRTL ? "下一页" : "上一页")
        let rightLabel = AppLocalization.localized(isRTL ? "上一页" : "下一页")

        return HStack(spacing: 14) {
            Button {
                if isRTL { goToNextPage() } else { goToPreviousPage() }
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 15, weight: .bold))
                    .frame(width: 18, height: 18)
            }
            .buttonBorderShape(.circle)
            .disabled(leftDisabled)
            .help(leftLabel)
            .accessibilityLabel(leftLabel)

            Slider(
                value: readerProgressBinding,
                in: 0...Double(max(vm.totalPages - 1, 1)),
                step: 1
            ) { isEditing in
                isEditingProgressSlider = isEditing
                if isEditing {
                    lastHapticProgressPage = vm.currentPage
                } else {
                    lastHapticProgressPage = nil
                    syncAnimatedSliderValue(animated: true)
                    if vm.isDoublePageEnabled { vm.syncSpreadIndex() }
                    Task { await vm.onPageChange(vm.currentPage) }
                }
            }
            .tint(readerThemeColor)
            .animation(isEditingProgressSlider || reduceMotion ? nil : .snappy(duration: 0.28, extraBounce: 0.03), value: animatedSliderValue)
            .accessibilityLabel("阅读进度")
            .accessibilityValue("第 \(vm.currentPage + 1) 页，共 \(vm.totalPages) 页")

            Button {
                if isRTL { goToPreviousPage() } else { goToNextPage() }
            } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 15, weight: .bold))
                    .frame(width: 18, height: 18)
            }
            .buttonBorderShape(.circle)
            .disabled(rightDisabled)
            .help(rightLabel)
            .accessibilityLabel(rightLabel)
        }
    }

    private struct ReaderOverlayChromeInsets {
        let top: CGFloat
        let topLeading: CGFloat
        let topTrailing: CGFloat
        let bottom: CGFloat
        let bottomLeading: CGFloat
        let bottomTrailing: CGFloat
        let rawBottom: CGFloat
        let verticalRailTop: CGFloat
        let verticalRailLeading: CGFloat
        let verticalRailTrailing: CGFloat
    }

    /// 结合物理窗口安全区与 iOS 27.1+ ReservedRegion(.occlusion)，
    /// 确保全屏阅读器按钮避开 iPhone Duo 外屏角落摄像头、侧边垂直栏以及 Dynamic Island。
    private func readerOverlayChromeInsets(_ geometry: GeometryProxy) -> ReaderOverlayChromeInsets {
        var safeTop = geometry.safeAreaInsets.top
        var safeBottom = geometry.safeAreaInsets.bottom
        var safeLeading = geometry.safeAreaInsets.leading
        var safeTrailing = geometry.safeAreaInsets.trailing

        #if os(iOS)
        if let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap(\.windows)
            .first(where: { $0.isKeyWindow }) ?? UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap(\.windows)
            .first {
            let raw = window.safeAreaInsets
            let isRTL = window.effectiveUserInterfaceLayoutDirection == .rightToLeft
            safeTop = max(safeTop, raw.top)
            safeBottom = max(safeBottom, raw.bottom)
            safeLeading = max(safeLeading, isRTL ? raw.right : raw.left)
            safeTrailing = max(safeTrailing, isRTL ? raw.left : raw.right)
        }
        #endif

        var topInset: CGFloat = {
            #if os(macOS)
            return isFullScreen ? max(38, safeTop + 34) : max(44, safeTop + 44)
            #else
            return safeTop > 0 ? safeTop + 12 : 18
            #endif
        }()
        var topLeading = max(20, safeLeading + 10)
        var topTrailing = max(20, safeTrailing + 10)

        let isCompactLargeCornerPhone: Bool = {
            #if os(iOS)
            return UIDevice.current.userInterfaceIdiom == .phone
                && geometry.size.width < 600
                && safeBottom >= 20
            #else
            return false
            #endif
        }()

        var bottomLeading = isCompactLargeCornerPhone
            ? max(12, safeLeading + 12)
            : max(20, safeLeading + 10)
        var bottomTrailing = isCompactLargeCornerPhone
            ? max(12, safeTrailing + 12)
            : max(20, safeTrailing + 10)
        var bottomInset = isCompactLargeCornerPhone
            ? max(12, safeBottom - 14)
            : max(18, safeBottom + 10)

        let railButtonSize: CGFloat = 40
        // 按钮缩小至 40pt 并略微向内（左）偏移，使中心稳定对齐灵动岛中轴（距右边缘约 50pt）；
        // 若系统上报了侧边 .occlusion 区域，则基于其 midX 做 +4pt 向内视觉微调。
        let fallbackRailBandWidth: CGFloat = 100
        var verticalRailTop = topInset
        var verticalRailLeading: CGFloat = max(
            16,
            (max(safeLeading, fallbackRailBandWidth) - railButtonSize) / 2
        )
        var verticalRailTrailing: CGFloat = max(
            16,
            (max(safeTrailing, fallbackRailBandWidth) - railButtonSize) / 2
        )

        #if os(iOS)
        if #available(iOS 27.1, *) {
            let occlusions = geometry.reservedRegions(kind: .occlusion)
            let topBand = CGRect(x: 0, y: 0, width: geometry.size.width, height: max(96, topInset + 56))
            let bottomBand = CGRect(x: 0, y: max(0, geometry.size.height - 150), width: geometry.size.width, height: 150)

            for region in occlusions where region.frame.width > 0 && region.frame.height > 0 {
                let frame = region.frame
                let isLeadingEdge = frame.maxX < geometry.size.width * 0.45
                let isTrailingEdge = frame.minX > geometry.size.width * 0.55
                if isLeadingEdge && frame.midY < geometry.size.height * 0.75 {
                    verticalRailLeading = max(16, frame.midX - railButtonSize / 2 + 4)
                    verticalRailTop = max(verticalRailTop, frame.maxY + 12)
                } else if isTrailingEdge && frame.midY < geometry.size.height * 0.75 {
                    verticalRailTrailing = max(16, geometry.size.width - frame.midX - railButtonSize / 2 + 4)
                    verticalRailTop = max(verticalRailTop, frame.maxY + 12)
                }
                if frame.intersects(topBand) {
                    if isLeadingEdge {
                        topLeading = max(topLeading, frame.maxX + 8)
                    } else if isTrailingEdge {
                        topTrailing = max(topTrailing, geometry.size.width - frame.minX + 8)
                    } else {
                        topInset = max(topInset, frame.maxY + 8)
                    }
                }
                if frame.intersects(bottomBand) {
                    if frame.maxX < geometry.size.width * 0.45 {
                        bottomLeading = max(bottomLeading, frame.maxX + 8)
                    } else if frame.minX > geometry.size.width * 0.55 {
                        bottomTrailing = max(bottomTrailing, geometry.size.width - frame.minX + 8)
                    } else {
                        bottomInset = max(bottomInset, geometry.size.height - frame.minY + 8)
                    }
                }
            }
        }
        #endif

        return ReaderOverlayChromeInsets(
            top: topInset,
            topLeading: topLeading,
            topTrailing: topTrailing,
            bottom: bottomInset,
            bottomLeading: bottomLeading,
            bottomTrailing: bottomTrailing,
            rawBottom: safeBottom,
            verticalRailTop: verticalRailTop,
            verticalRailLeading: verticalRailLeading,
            verticalRailTrailing: verticalRailTrailing
        )
    }

    private func readerPanelOuterCornerRadius(_ geometry: GeometryProxy, safeBottom: CGFloat) -> CGFloat {
        // 大圆角 iPhone 外屏物理半径约 53~55pt，减去 12pt 外缩进后取约 42pt 同心连续圆角。
        #if os(iOS)
        if UIDevice.current.userInterfaceIdiom == .phone && geometry.size.width < 600 && safeBottom >= 20 {
            return 42
        }
        #endif
        if safeBottom >= 20 {
            return min(40, max(32, safeBottom + 3))
        }
        return 26
    }

    private func targetSliderVisualValue() -> Double {
        let maxPage = max(vm.totalPages - 1, 0)
        return Double(readingDirection == .rightToLeft ? maxPage - vm.currentPage : vm.currentPage)
    }

    private func syncAnimatedSliderValue(animated: Bool) {
        let target = targetSliderVisualValue()
        guard abs(animatedSliderValue - target) > 0.001 else { return }
        if animated && !reduceMotion {
            withAnimation(.snappy(duration: 0.28, extraBounce: 0.03)) {
                animatedSliderValue = target
            }
        } else {
            animatedSliderValue = target
        }
    }

    private var readerProgressBinding: Binding<Double> {
        Binding(
            get: { animatedSliderValue },
            set: { value in
                let maxPage = max(vm.totalPages - 1, 0)
                let visualPage = max(0, min(maxPage, Int(value.rounded())))
                animatedSliderValue = Double(visualPage)
                let target = readingDirection == .rightToLeft ? maxPage - visualPage : visualPage
                if target != vm.currentPage, lastHapticProgressPage != target {
                    Haptics.select()
                    lastHapticProgressPage = target
                }
                pageNavigationDelta = target >= vm.currentPage ? 1 : -1
                vm.currentPage = target
            }
        )
    }

    // MARK: - HUD Overlay

    private func hudOverlay(geometry: GeometryProxy) -> some View {
        VStack {
            Spacer()
            HStack {
                #if os(macOS)
                if showClock {
                    TimelineView(.everyMinute) { context in
                        Text(context.date, style: .time)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(readerForegroundColor)
                    }
                }

                Spacer()
                #endif
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, max(20, geometry.safeAreaInsets.leading + 12))
            .padding(.bottom, max(12, geometry.safeAreaInsets.bottom + 4))
            .foregroundStyle(readerForegroundColor)
        }
    }

    // MARK: - Floating Navigation Overlay (浮动导航)

    /// 浮动导航栏 — 工具栏隐藏时始终可见，提供翻页和工具栏切换
    /// 修复: 上下滚动模式无法翻页 + 没有上/下一页按钮
    @ViewBuilder
    private func floatingNavigationOverlay(geometry: GeometryProxy, verticalDivision: CGRect? = nil) -> some View {
        if shouldShowFloatingNavigation {
            let isRTL = readingDirection == .rightToLeft
            let isVertical = readingDirection == .topToBottom
            let isFirstPage = vm.currentPage <= 0
            let isLastPage = vm.currentPage >= vm.totalPages - 1
            let chromeInsets = readerOverlayChromeInsets(geometry)
            let bookDivision = verticalBookDivision(in: geometry, from: verticalDivision)
            let alignLeading = toolbarVerticalEdge == .leading
            let floatLeading: CGFloat = {
                if let bookDivision, !alignLeading {
                    return max(chromeInsets.bottomLeading, bookDivision.maxX + 12)
                }
                return chromeInsets.bottomLeading
            }()
            let floatTrailing: CGFloat = {
                if let bookDivision, alignLeading {
                    return max(chromeInsets.bottomTrailing, geometry.size.width - bookDivision.minX + 12)
                }
                return chromeInsets.bottomTrailing
            }()

            let navButtonSize: CGFloat = {
                #if os(iOS)
                44
                #else
                34
                #endif
            }()

            VStack {
                Spacer()

                GlassEffectContainer(spacing: 10) {
                    HStack(spacing: 10) {
                        // 左侧 / 上一页按钮
                        Button {
                            if isRTL { goToNextPage() } else { goToPreviousPage() }
                        } label: {
                            Image(systemName: isVertical ? "chevron.up" : "chevron.left")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(readerForegroundColor)
                                .frame(width: navButtonSize, height: navButtonSize)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .adaptiveGlassSurface(in: Circle(), interactive: true)
                        .contentShape(Circle())
                        .disabled(isRTL ? isLastPage : isFirstPage)
                        .opacity((isRTL ? isLastPage : isFirstPage) ? 0.25 : 0.85)

                        // 中央: 页码 + 点击切换工具栏
                        Button {
                            withAnimation(reduceMotion ? nil : .snappy(duration: 0.24, extraBounce: 0)) { showOverlay.toggle() }
                        } label: {
                            Group {
                                if showProgress {
                                    Text("\(vm.currentPage + 1) / \(vm.totalPages)")
                                        .font(.system(size: 12, weight: .medium).monospacedDigit())
                                        .contentTransition(.numericText())
                                        .animation(reduceMotion ? nil : .snappy(duration: 0.24), value: vm.currentPage)
                                } else {
                                    Image(systemName: "ellipsis")
                                        .font(.system(size: 13, weight: .semibold))
                                }
                            }
                            .foregroundStyle(readerSecondaryForegroundColor)
                            .padding(.horizontal, 14)
                            .frame(minWidth: showProgress ? 80 : navButtonSize, minHeight: navButtonSize)
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .adaptiveGlassSurface(in: Capsule(), interactive: true)
                        .contentShape(Capsule())

                        // 右侧 / 下一页按钮
                        Button {
                            if isRTL { goToPreviousPage() } else { goToNextPage() }
                        } label: {
                            Image(systemName: isVertical ? "chevron.down" : "chevron.right")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(readerForegroundColor)
                                .frame(width: navButtonSize, height: navButtonSize)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .adaptiveGlassSurface(in: Circle(), interactive: true)
                        .contentShape(Circle())
                        .disabled(isRTL ? isFirstPage : isLastPage)
                        .opacity((isRTL ? isFirstPage : isLastPage) ? 0.25 : 0.85)
                    }
                }
                .padding(.leading, floatLeading)
                .padding(.trailing, floatTrailing)
                .padding(.bottom, max(16, chromeInsets.rawBottom + 6))
            }
            .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
        }
    }

    private var shouldShowFloatingNavigation: Bool {
        guard toolbarVerticalEdge == nil else { return false }
        #if os(macOS)
        return !showOverlay && vm.totalPages > 0 && !isFullScreen
        #else
        return !showOverlay && vm.totalPages > 0
        #endif
    }

    private var shouldShowReaderHUD: Bool {
        #if os(macOS)
        !showOverlay && !isFullScreen && showClock
        #else
        false
        #endif
    }

    #if os(iOS)
    /// iOS 阅读器本身已全屏展示；系统状态栏显隐直接受「显示系统状态栏」开关控制，
    /// 不再被全局全屏标记强制吞掉。
    private var shouldHideSystemStatusBar: Bool {
        !showClock && !showBattery
    }
    #endif

}

