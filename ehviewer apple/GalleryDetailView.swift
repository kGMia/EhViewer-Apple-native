//
//  GalleryDetailView.swift
//  ehviewer apple
//
//  画廊详情视图
//

import SwiftUI
import EhModels
import EhDownload
import EhAPI
import EhSettings
import EhDatabase
import ImageIO
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - 标签导航支持 (对齐 Android: onTagClick → 推入新画廊列表到左侧导航栈)

/// 标签搜索导航目标 — 用于 NavigationStack 的 path
struct TagSearchDestination: Hashable {
    let tag: String
}

struct UploaderSearchDestination: Hashable {
    let keyword: String
}

/// 标签导航动作 — 从 Detail 列传递到 Content/Sidebar 列的 NavigationStack
struct TagNavigationAction {
    let navigate: (String) -> Void
}

struct UploaderSearchNavigationAction {
    let navigate: (String) -> Void
}

struct GalleryDetailBackAction {
    let perform: () -> Void
}

private struct TagNavigationActionKey: EnvironmentKey {
    static let defaultValue: TagNavigationAction? = nil
}

private struct UploaderSearchNavigationActionKey: EnvironmentKey {
    static let defaultValue: UploaderSearchNavigationAction? = nil
}

private struct GalleryDetailBackActionKey: EnvironmentKey {
    static let defaultValue: GalleryDetailBackAction? = nil
}

extension EnvironmentValues {
    var tagNavigationAction: TagNavigationAction? {
        get { self[TagNavigationActionKey.self] }
        set { self[TagNavigationActionKey.self] = newValue }
    }

    var uploaderSearchNavigationAction: UploaderSearchNavigationAction? {
        get { self[UploaderSearchNavigationActionKey.self] }
        set { self[UploaderSearchNavigationActionKey.self] = newValue }
    }

    var galleryDetailBackAction: GalleryDetailBackAction? {
        get { self[GalleryDetailBackActionKey.self] }
        set { self[GalleryDetailBackActionKey.self] = newValue }
    }
}

// MARK: - Edge-aware cover lighting

struct GalleryCommandActions {
    let read: () -> Void
    let download: () -> Void
    let toggleFavorite: () -> Void
}

private struct GalleryCommandActionsKey: FocusedValueKey {
    typealias Value = GalleryCommandActions
}

extension FocusedValues {
    var galleryCommandActions: GalleryCommandActions? {
        get { self[GalleryCommandActionsKey.self] }
        set { self[GalleryCommandActionsKey.self] = newValue }
    }
}

#if os(macOS)
private enum GalleryAuxiliaryRoute: Identifiable {
    case previews(
        gid: Int64,
        token: String,
        previewPages: Int,
        galleryPages: Int,
        initialPreviewSet: PreviewSet
    )
    case comments(
        gid: Int64,
        token: String,
        apiUid: Int64,
        apiKey: String,
        initialComments: [GalleryComment],
        hasMore: Bool
    )

    var id: Int {
        switch self {
        case .previews: return 0
        case .comments: return 1
        }
    }
}
#endif

struct GalleryDetailView: View {
    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.responsiveLayout) private var responsiveLayout
    let gallery: GalleryInfo

    @State private var vm = GalleryDetailViewModel()
    @State private var showAllTags = false
    @State private var showRatingSheet = false
    @State private var showFavoritePicker = false
    @State private var showAddTagSheet = false
    @State private var newGalleryTags = ""
    @State private var coverGlowPalette: CoverGlowPalette?
    @State private var coverGlowSamplingKey: String?
    @State private var linkedCommentGallery: GalleryInfo?
    @State private var selectedTagDestination: TagSearchDestination?
    #if os(macOS)
    @State private var auxiliaryRoute: GalleryAuxiliaryRoute?
    #endif

    /// Deep links and comment links initially carry only gid/token. Once the
    /// detail request completes, prefer its parsed metadata while retaining
    /// any richer fields supplied by the originating list or Handoff payload.
    private var displayInfo: GalleryInfo {
        guard var info = vm.detail?.info else { return gallery }
        if info.title?.isEmpty != false { info.title = gallery.title }
        if info.titleJpn?.isEmpty != false { info.titleJpn = gallery.titleJpn }
        if info.thumb?.isEmpty != false { info.thumb = gallery.thumb }
        if info.uploader?.isEmpty != false { info.uploader = gallery.uploader }
        if info.posted?.isEmpty != false { info.posted = gallery.posted }
        if info.pages == 0 { info.pages = gallery.pages }
        if info.category == .misc, gallery.category != .misc { info.category = gallery.category }
        return info
    }

    /// 标签点击导航动作 — 在 Split/三栏布局中将标签列表推入左侧栏
    @Environment(\.tagNavigationAction) private var tagNavigationAction
    @Environment(\.uploaderSearchNavigationAction) private var uploaderSearchNavigationAction
    @Environment(\.gallerySearchNavigationAction) private var gallerySearchNavigationAction
    @Environment(\.galleryDetailBackAction) private var galleryDetailBackAction
    @Environment(\.readerPresentationAction) private var readerPresentationAction
    @Environment(\.dismiss) private var dismiss
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #else
    @Environment(\.openWindow) private var openWindow
    #endif

    var body: some View {
        detailScroll
        .centeredSecondaryNavigationTitle()
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(galleryDetailBackAction != nil)
        .toolbar(
            galleryDetailBackAction != nil ? .hidden : .visible,
            for: .navigationBar
        )
        .toolbarBackground(.hidden, for: .navigationBar)
        .enableInteractivePopGesture(galleryDetailBackAction != nil)
        #endif
        #if os(iOS)
        .fullScreenCover(item: $vm.readerLaunchItem) { item in
            // 全屏呈现阅读器，完全隐藏导航栏
            // item: 绑定保证每次打开都创建全新 ImageReaderView + ReaderViewModel
            ImageReaderView(
                gid: item.gid,
                token: item.token,
                pages: item.pages,
                previewSet: item.previewSet,
                initialPage: item.initialPage
            )
        }
        #endif
        .task(id: gallery.gid) {
            let loadingGID = gallery.gid
            // 画廊 ID 变更时重置 VM 状态并重新加载 (修复 SwiftUI 视图复用 bug)
            vm.reset()
            coverGlowPalette = nil
            coverGlowSamplingKey = nil
            // Detail owns the critical path. My Tags and Spotlight used to
            // compete with its first network request and delayed presentation.
            #if os(iOS)
            TagContextMenuSymbolWarmup.warmIfNeeded()
            #endif
            await vm.loadDetail(gid: loadingGID, token: gallery.token)
            guard !Task.isCancelled else { return }
            async let tagLoad: Void = vm.loadMyTags()
            async let indexing: Void = SystemGalleryIntegration.index(vm.detail?.info ?? gallery)
            _ = await (tagLoad, indexing)
        }
        .userActivity(SystemGalleryIntegration.activityType, isActive: true) { activity in
            SystemGalleryIntegration.configure(activity, gallery: vm.detail?.info ?? gallery)
        }
        .focusedSceneValue(\.galleryCommandActions, GalleryCommandActions(
            read: { openReader() },
            download: { Task { await vm.startDownload(gallery: gallery) } },
            toggleFavorite: toggleFavoriteFromCommand
        ))
        .navigationDestination(item: $linkedCommentGallery) { gallery in
            GalleryDetailView(gallery: gallery)
                .environment(
                    \.galleryDetailBackAction,
                    galleryDetailBackAction != nil
                        ? GalleryDetailBackAction { linkedCommentGallery = nil }
                        : nil
                )
        }
        .navigationDestination(item: $selectedTagDestination) { destination in
            GalleryListView(mode: .tag(keyword: destination.tag), isPushed: true)
        }
        #if os(macOS)
        .sheet(item: $auxiliaryRoute) { route in
            auxiliarySheet(for: route)
        }
        #endif
        .sheet(isPresented: $showFavoritePicker) {
            FavoriteSlotPicker(
                onSelect: { slot in
                    showFavoritePicker = false
                    if slot == -1 {
                        Task { await vm.addLocalFavorite(gallery: gallery) }
                    } else {
                        Task { await vm.addFavorite(gid: gallery.gid, token: gallery.token, slot: slot) }
                    }
                },
                onCancel: { showFavoritePicker = false }
            )
            #if os(iOS)
            .presentationDetents([.medium])
            #endif
        }
        .sheet(isPresented: $showRatingSheet) {
            RatingSheet(
                currentRating: vm.displayRating ?? gallery.rating,
                onRate: { rating in
                    Task { await vm.rateGallery(gid: gallery.gid, token: gallery.token, rating: rating) }
                }
            )
        }
        .sheet(isPresented: $showAddTagSheet) {
            AddGalleryTagsSheet(
                text: $newGalleryTags,
                isSubmitting: vm.isUpdatingTags,
                onCancel: {
                    newGalleryTags = ""
                    showAddTagSheet = false
                },
                onSubmit: submitNewGalleryTags
            )
        }
        .alert("标签操作失败", isPresented: Binding(
            get: { vm.tagErrorMessage != nil },
            set: { if !$0 { vm.tagErrorMessage = nil } }
        )) {
            Button("好", role: .cancel) { vm.tagErrorMessage = nil }
        } message: {
            Text(vm.tagErrorMessage ?? "未知错误")
        }
    }

    private var detailScroll: some View {
        #if os(iOS)
        GeometryReader { proxy in
            let activeDivision: CGRect? = {
                if #available(iOS 27.1, *),
                   let division = proxy.reservedRegions(kind: .division).first(where: {
                       $0.isActive && $0.frame.width > 0 && $0.frame.height > 0
                   }) {
                    return division.frame
                }
                return nil
            }()

            if let division = activeDivision,
               division.height > division.width,
               division.minX >= 220,
               proxy.size.width - division.maxX >= 220 {
                // 半开竖折（书本姿态且详情页跨铰链展示）：左侧封面与操作栏，右侧标签/评论/预览。
                HStack(spacing: 0) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            headerSection
                            Divider()
                            actionBar
                        }
                    }
                    .scrollEdgeEffectStyle(.soft, for: .top)
                    .frame(width: max(240, division.minX))

                    ZStack {
                        Color.clear.frame(width: max(1, division.width))
                        Divider()
                    }
                    .frame(width: max(1, division.width))

                    ScrollView {
                        detailContent
                            .padding(.horizontal, portraitTabletContentInset)
                    }
                    .scrollEdgeEffectStyle(.soft, for: .top)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else if let division = activeDivision,
                      division.width > division.height,
                      division.minY >= 160,
                      proxy.size.height - division.maxY >= 160 {
                // 半开横折（笔记本/桌面姿态）：上半屏固定封面与操作栏，下半屏滚动标签/评论/预览。
                VStack(spacing: 0) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            headerSection
                            Divider()
                            actionBar
                        }
                    }
                    .scrollEdgeEffectStyle(.soft, for: .top)
                    .frame(height: max(200, division.minY))

                    ZStack {
                        Color.clear.frame(height: max(1, division.height))
                        Divider()
                    }
                    .frame(height: max(1, division.height))

                    ScrollView {
                        detailContent
                            .padding(.horizontal, portraitTabletContentInset)
                    }
                    .scrollEdgeEffectStyle(.soft, for: .top)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                standardDetailScroll
            }
        }
        #else
        standardDetailScroll
        #endif
    }

    private var standardDetailScroll: some View {
        DetailCompactHeaderScrollContainer(
            resetID: gallery.gid,
            reduceMotion: reduceMotion
        ) {
            VStack(alignment: .leading, spacing: 0) {
                headerSection
                Divider()
                actionBar
                Divider()
                detailContent
                    .padding(.horizontal, portraitTabletContentInset)
            }
        } compactHeader: {
            compactHeader
        }
    }

    private var portraitTabletContentInset: CGFloat {
        responsiveLayout.horizontalSizeClass == .regular
            && (responsiveLayout.height > responsiveLayout.width
                || AppSettings.shared.wideScreenListMode == 1) ? 12 : 0
    }

    @ViewBuilder
    private var detailContent: some View {
                if vm.isLoading {
                    ProgressView("加载详情...")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 40)
                } else if let error = vm.errorMessage {
                    errorSection(error)
                } else {
                    if !vm.tags.isEmpty {
                        tagSection
                        Divider()
                    }
                    // 评论在预览图之前（对齐 Android 布局）
                    // 对齐 Android GalleryDetailScene: Settings.getShowGalleryComment() 控制显示
                    if AppSettings.shared.showGalleryComment {
                        commentSection
                    }
                    if let previewSet = vm.previewSet, !previewSet.isEmpty {
                        previewSection(previewSet)
                    }
                }
    }

    private func toggleFavoriteFromCommand() {
        if vm.isFavorited {
            Task { await vm.removeFavorite(gid: gallery.gid, token: gallery.token) }
        } else {
            let defaultSlot = AppSettings.shared.defaultFavSlot
            if (0...9).contains(defaultSlot) {
                Task { await vm.addFavorite(gid: gallery.gid, token: gallery.token, slot: defaultSlot) }
            } else {
                showFavoritePicker = true
            }
        }
    }

    private func openReader(initialPage: Int? = nil) {
        let item = ReaderLaunchItem(
            gid: gallery.gid,
            token: gallery.token,
            pages: vm.detail?.info.pages ?? gallery.pages,
            previewSet: vm.detail?.previewSet,
            initialPage: initialPage
        )
        #if os(macOS)
        openWindow(value: ReaderWindowRoute(
            gid: item.gid,
            token: item.token,
            pages: item.pages,
            previewSet: item.previewSet,
            initialPage: item.initialPage
        ))
        #else
        let route = ReaderWindowRoute(
            gid: item.gid,
            token: item.token,
            pages: item.pages,
            previewSet: item.previewSet,
            initialPage: item.initialPage
        )
        if let readerPresentationAction {
            readerPresentationAction.present(route)
        } else {
            vm.readerLaunchItem = item
        }
        #endif
    }

    // MARK: - Header

    private var compactHeader: some View {
        VStack(alignment: .leading, spacing: 7) {
            inlineDetailBackButton(style: .light)

            HStack(alignment: .top, spacing: 12) {
                detailCover(width: 64, height: 90, cornerRadius: 7, glowStrength: 0.80)
                    .frame(width: 72, height: 98)

                VStack(alignment: .leading, spacing: 4) {
                    Text(displayInfo.suitableTitle(preferJpn: AppSettings.shared.showJpnTitle))
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .textSelection(.enabled)

                    if let uploader = displayInfo.uploader {
                        uploaderLink(uploader, compact: true)
                    }

                    HStack(spacing: 8) {
                        Text(displayInfo.category.name)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(displayInfo.category.color, in: Capsule())

                        if AppSettings.shared.showGalleryRating {
                            Text(String(format: "%.1f", vm.displayRating ?? gallery.rating))
                                .foregroundStyle(.orange)
                                .accessibilityLabel("评分 \(String(format: "%.1f", vm.displayRating ?? gallery.rating))")
                        }

                        if let language = vm.language {
                            Text(compactLanguageLabel(language))
                                .lineLimit(1)
                                .accessibilityLabel("语言 \(language)")
                        }

                        if AppSettings.shared.showGalleryPages {
                            Text("\(displayInfo.pages)p")
                                .accessibilityLabel("\(displayInfo.pages) 页")
                        }

                        Label(vm.favoriteCount.formatted(), systemImage: "heart")
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                    HStack(spacing: 7) {
                        compactActionButton(icon: "book", help: AppLocalization.localized(vm.hasReadingProgress ? "继续阅读" : "阅读")) {
                            openReader()
                        }
                        compactActionButton(icon: vm.isFavorited ? "heart.fill" : "heart", help: "收藏") {
                            performFavoriteAction()
                        }
                        compactActionButton(icon: vm.downloadIcon, help: vm.downloadTitle) {
                            if vm.downloadState == DownloadManager.stateFinish {
                                openReader()
                            } else {
                                Task { await vm.startDownload(gallery: gallery) }
                            }
                        }
                        GalleryShareLink(urlString: GalleryActionService.shared.galleryURL(
                            gid: gallery.gid,
                            token: gallery.token
                        ), title: gallery.suitableTitle(preferJpn: AppSettings.shared.showJpnTitle)) {
                            Image(systemName: "square.and.arrow.up")
                                .frame(width: compactActionSize, height: compactActionSize)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .help("分享")
                        .accessibilityLabel("分享")
                    }
                }
                .padding(.top, 2)

                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(minHeight: 108)
    }

    private var compactActionSize: CGFloat {
        #if os(iOS)
        44
        #else
        27
        #endif
    }

    private func compactActionButton(
        icon: String,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .frame(width: compactActionSize, height: compactActionSize)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(AppLocalization.localized(help))
    }

    @ViewBuilder
    private func inlineDetailBackButton(style: AppBackButton.Style = .light) -> some View {
        if let galleryDetailBackAction {
            AppBackButton(action: galleryDetailBackAction.perform, style: style)
                .help("返回信息流")
                .accessibilityIdentifier("gallery.detail.back")
        }
    }

    private func compactLanguageLabel(_ language: String) -> String {
        let normalized = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let aliases: [(tokens: [String], code: String)] = [
            (["chinese", "中文", "汉语", "漢語"], "ZH"),
            (["english", "英语", "英語"], "EN"),
            (["japanese", "日语", "日語"], "JA"),
            (["korean", "韩语", "韓語"], "KO"),
            (["spanish", "西班牙语", "西班牙語"], "ES"),
            (["french", "法语", "法語"], "FR"),
            (["german", "德语", "德語"], "DE"),
            (["russian", "俄语", "俄語"], "RU")
        ]
        if let match = aliases.first(where: { entry in
            entry.tokens.contains { normalized.contains($0.lowercased()) }
        }) {
            return match.code
        }
        return String(language.prefix(3)).uppercased()
    }

    @ViewBuilder
    private func uploaderLink(_ uploader: String, compact: Bool) -> some View {
        let query = uploaderSearchQuery(uploader)
        if let gallerySearchNavigationAction {
            Button {
                gallerySearchNavigationAction.searchFromGallery(query, gallery)
            } label: {
                uploaderLabel(uploader, compact: compact)
            }
            .buttonStyle(.plain)
            .help("搜索上传者 \(uploader)")
        } else if let searchNavigation = uploaderSearchNavigationAction {
            Button {
                searchNavigation.navigate(query)
            } label: {
                uploaderLabel(uploader, compact: compact)
            }
            .buttonStyle(.plain)
            .help("搜索上传者 \(uploader)")
        } else {
            NavigationLink {
                GalleryListView(mode: .search(keyword: query), isPushed: true)
            } label: {
                uploaderLabel(uploader, compact: compact)
            }
            .buttonStyle(.plain)
        }
    }

    private func uploaderLabel(_ uploader: String, compact: Bool) -> some View {
        Label(uploader, systemImage: "person")
            .font(compact ? .caption : .subheadline)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .contentShape(Rectangle())
    }

    private func uploaderSearchQuery(_ uploader: String) -> String {
        let escaped = uploader.replacingOccurrences(of: "\"", with: "\\\"")
        return "uploader:\"\(escaped)\""
    }

    private func performFavoriteAction() {
        if vm.isFavorited {
            Task { await vm.removeFavorite(gid: gallery.gid, token: gallery.token) }
            return
        }

        let defaultSlot = AppSettings.shared.defaultFavSlot
        if defaultSlot == -1 {
            Task { await vm.addLocalFavorite(gallery: gallery) }
        } else if (0...9).contains(defaultSlot) {
            Task { await vm.addFavorite(gid: gallery.gid, token: gallery.token, slot: defaultSlot) }
        } else {
            showFavoritePicker = true
        }
    }

    private func detailCover(
        width: CGFloat,
        height: CGFloat,
        cornerRadius: CGFloat,
        glowStrength: Double
    ) -> some View {
        let coverURL = ThumbnailURLResolver.url(
            for: displayInfo.thumb,
            fixLegacy: AppSettings.shared.fixThumbUrl,
            site: AppSettings.shared.gallerySite
        )
        let cover = CachedAsyncImage(
            url: coverURL,
            onImageLoaded: { image in
                updateCoverGlow(
                    from: image,
                    url: coverURL,
                    targetAspect: width / height
                )
            }
        ) { img in
            ZStack {
                if let coverGlowPalette, glowStrength > 0.01 {
                    directionalCoverGlow(
                        palette: coverGlowPalette,
                        width: width,
                        height: height,
                        strength: glowStrength
                    )
                    .transition(.opacity)
                }

                img
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: width, height: height)
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                    .shadow(
                        color: coverShadowColor(for: coverGlowPalette),
                        radius: max(5, width * 0.09),
                        y: max(3, width * 0.05)
                    )
            }
        } placeholder: {
            Color(.secondarySystemBackground)
                .frame(width: width, height: height)
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        }
        // 为扩散层预留真实绘制空间，避免外沿被父布局过早裁切。
        .frame(width: width * 1.96, height: height * 1.70)

        return Button {
            Haptics.tap()
        } label: {
            cover
        }
        .buttonStyle(ElasticCoverButtonStyle())
        .accessibilityLabel("画廊封面")
    }

    private func directionalCoverGlow(
        palette: CoverGlowPalette,
        width: CGFloat,
        height: CGFloat,
        strength: Double
    ) -> some View {
        let renderedPalette = colorScheme == .light
            ? palette.adaptedForLightBackground()
            : palette
        let field = coverLightField(renderedPalette)
        let shape = RoundedRectangle(cornerRadius: max(2, width * 0.067), style: .continuous)
        let accessibilityFactor = reduceTransparency ? 0.55 : 1.0
        let farOpacity = (colorScheme == .light ? 0.42 : 0.36) * accessibilityFactor
        let middleOpacity = (colorScheme == .light ? 0.54 : 0.48) * accessibilityFactor
        let nearOpacity = (colorScheme == .light ? 0.34 : 0.30) * accessibilityFactor
        return ZStack {
            shape
                .fill(field)
                .frame(width: width * 1.04, height: height * 1.025)
                .blur(radius: max(22, width * 0.48))
                .opacity(strength * farOpacity)

            shape
                .fill(field)
                .frame(width: width, height: height)
                .blur(radius: max(12, width * 0.25))
                .opacity(strength * middleOpacity)

            shape
                .fill(field)
                .frame(width: width * 0.99, height: height * 0.99)
                .blur(radius: max(5, width * 0.105))
                .opacity(strength * nearOpacity)
        }
        .allowsHitTesting(false)
    }

    /// The cover hides the centre of this field, so a conic interpolation can
    /// map every sampled edge directly to the corresponding outer direction.
    /// Unlike MeshGradient this uses the system's long-established gradient
    /// pipeline and avoids compiling a mesh shader during the first detail
    /// presentation.
    private func coverLightField(_ palette: CoverGlowPalette) -> AngularGradient {
        AngularGradient(
            colors: [
                palette.trailing.color,
                palette.bottomTrailing.color,
                palette.bottom.color,
                palette.bottomLeading.color,
                palette.leading.color,
                palette.topLeading.color,
                palette.top.color,
                palette.topTrailing.color,
                palette.trailing.color,
            ],
            center: .center,
            startAngle: .degrees(0),
            endAngle: .degrees(360)
        )
    }

    /// 浅色封面在浅色背景中使用低对比度的彩色接触阴影；深色封面仍保留
    /// 足够深的投影。泛光负责色彩反射，接触阴影只负责建立悬浮层次。
    private func coverShadowColor(for palette: CoverGlowPalette?) -> Color {
        guard colorScheme == .light else { return .black.opacity(0.24) }
        guard let average = palette?.averageColor else { return .black.opacity(0.12) }

        if average.luminance > 0.58 {
            let reflected = average.adaptedForLightBackground()
            return Color(
                .sRGB,
                red: reflected.red,
                green: reflected.green,
                blue: reflected.blue,
                opacity: 0.16
            )
        }
        return Color(
            .sRGB,
            red: average.red * 0.45,
            green: average.green * 0.45,
            blue: average.blue * 0.45,
            opacity: 0.27
        )
    }

    private func updateCoverGlow(
        from image: PlatformImage,
        url: URL?,
        targetAspect: CGFloat
    ) {
        let key = "\(url?.absoluteString ?? String(gallery.gid))#\(Int((targetAspect * 10_000).rounded()))"
        guard coverGlowSamplingKey != key,
              let cgImage = coverCGImage(from: image) else { return }
        coverGlowSamplingKey = key
        coverGlowPalette = nil

        Task { @MainActor in
            let palette = await CoverGlowPaletteCache.shared.palette(
                for: key,
                image: SendableCGImage(value: cgImage),
                targetAspect: targetAspect
            )
            guard coverGlowSamplingKey == key else { return }
            if reduceMotion {
                coverGlowPalette = palette
            } else {
                withAnimation(.easeOut(duration: 0.32)) {
                    coverGlowPalette = palette
                }
            }
        }
    }

    private func coverCGImage(from image: PlatformImage) -> CGImage? {
        #if os(macOS)
        var proposedRect = CGRect(origin: .zero, size: image.size)
        return image.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil)
        #else
        return image.cgImage
        #endif
    }

    private var headerSection: some View {
        let coverWidth: CGFloat = usesCompactDetailMetrics ? 112 : 120
        let coverHeight: CGFloat = usesCompactDetailMetrics ? 157 : 168
        return VStack(alignment: .leading, spacing: 10) {
            inlineDetailBackButton(style: .light)

            HStack(alignment: .top, spacing: 14) {
                detailCover(
                    width: coverWidth,
                    height: coverHeight,
                    cornerRadius: 8,
                    glowStrength: 0.94
                )
                .frame(width: coverWidth + 12, height: coverHeight + 12)

                VStack(alignment: .leading, spacing: 6) {
                // 根据设置显示日文/中文或英文标题 (对齐 Android EhUtils.getSuitableTitle)
                Text(displayInfo.suitableTitle(preferJpn: AppSettings.shared.showJpnTitle))
                    .font(.headline)
                    .lineLimit(4)
                    .textSelection(.enabled)

                if let uploader = displayInfo.uploader {
                    uploaderLink(uploader, compact: false)
                }

                Spacer(minLength: 0)

                // 分类标签
                Text(displayInfo.category.name)
                    .font(.caption.bold())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(displayInfo.category.color)
                    .clipShape(RoundedRectangle(cornerRadius: 4))

                // 评分 (可点击)
                if AppSettings.shared.showGalleryRating {
                    HStack(spacing: 4) {
                        ForEach(0..<5) { i in
                            Image(systemName: ratingIcon(index: i, rating: vm.displayRating ?? gallery.rating))
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                        Text(String(format: "%.2f", vm.displayRating ?? gallery.rating))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .onTapGesture {
                        if vm.canRate {
                            showRatingSheet = true
                        }
                    }
                }

                // 详情信息
                if let lang = vm.language {
                    Label(lang, systemImage: "globe")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.78)
                }
                if let posted = displayInfo.posted, !posted.isEmpty {
                    Label(
                        GalleryTimestamp.localizedString(fromServerText: posted),
                        systemImage: "clock"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.78)
                }
                HStack(spacing: 12) {
                    if AppSettings.shared.showGalleryPages {
                        Label(
                            usesCompactDetailMetrics ? "\(displayInfo.pages)p" : "\(displayInfo.pages) 页",
                            systemImage: "doc"
                        )
                    }
                    if let size = vm.size {
                        Label(size, systemImage: "internaldrive")
                    }
                    Label(
                        usesCompactDetailMetrics
                            ? vm.favoriteCount.formatted()
                            : "\(vm.favoriteCount.formatted()) 人收藏",
                        systemImage: "heart"
                    )
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.72)
                }
            }
        }
        .padding()
    }

    private var usesCompactDetailMetrics: Bool {
        #if os(iOS)
        horizontalSizeClass == .compact
        #else
        false
        #endif
    }

    // MARK: - Action Bar

    private var actionBar: some View {
        HStack(spacing: 0) {
            let readTitle = AppLocalization.localized(vm.hasReadingProgress ? "继续阅读" : "阅读")
            actionButton(icon: "book", title: readTitle) {
                Haptics.tap()
                // 对齐 Android: 阅读按钮不传 KEY_PAGE，让阅读器自行恢复进度
                openReader()
            }
            Divider().frame(height: 32)
            actionButton(icon: vm.isFavorited ? "heart.fill" : "heart",
                         title: AppLocalization.localized(vm.isFavorited ? "已收藏" : "收藏"),
                         action: {
                Haptics.impact()
                if vm.isFavorited {
                    Task { await vm.removeFavorite(gid: gallery.gid, token: gallery.token) }
                } else {
                    let defaultSlot = AppSettings.shared.defaultFavSlot
                    if defaultSlot == -1 {
                        Task { await vm.addLocalFavorite(gallery: gallery) }
                    } else if defaultSlot >= 0 && defaultSlot <= 9 {
                        Task { await vm.addFavorite(gid: gallery.gid, token: gallery.token, slot: defaultSlot) }
                    } else {
                        showFavoritePicker = true
                    }
                }
            },
            // 对齐 Android: 长按收藏按钮始终弹出收藏夹选择，即使已设置默认
            longPressAction: {
                showFavoritePicker = true
            })
            Divider().frame(height: 32)
            actionButton(icon: vm.downloadIcon,
                         title: vm.downloadTitle) {
                // Fix F1-4: 已下载状态 → 打开阅读器，不是重新下载
                if vm.downloadState == DownloadManager.stateFinish {
                    Haptics.tap()
                    openReader()
                } else {
                    Haptics.impact()
                    Task { await vm.startDownload(gallery: gallery) }
                }
            }
            Divider().frame(height: 32)
            GalleryShareLink(urlString: GalleryActionService.shared.galleryURL(
                gid: gallery.gid,
                token: gallery.token
            ), title: gallery.suitableTitle(preferJpn: AppSettings.shared.showJpnTitle)) {
                actionButtonLabel(icon: "square.and.arrow.up", title: AppLocalization.localized("分享"))
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private func actionButton(
        icon: String,
        title: String,
        action: @escaping () -> Void,
        longPressAction: (() -> Void)? = nil
    ) -> some View {
        if let longPressAction {
            baseActionButton(icon: icon, title: title, action: action)
                .simultaneousGesture(
                    LongPressGesture(minimumDuration: 0.5)
                        .onEnded { _ in longPressAction() }
                )
        } else {
            baseActionButton(icon: icon, title: title, action: action)
        }
    }

    private func baseActionButton(
        icon: String,
        title: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            actionButtonLabel(icon: icon, title: title)
        }
        .buttonStyle(.plain)
        #if os(iOS)
        .hoverEffect(.highlight)
        #endif
    }

    private func actionButtonLabel(icon: String, title: String) -> some View {
        VStack(spacing: 4) {
            Image(systemName: icon)
                .font(.title3)
            Text(title)
                .font(.caption2)
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
    }

    // MARK: - Tags

    private var tagSection: some View {
        let showTranslations = AppSettings.shared.showTagTranslations
        let tagDb = EhTagDatabase.shared

        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("标签")
                    .font(.headline)

                Spacer()

                Button {
                    vm.tagErrorMessage = nil
                    showAddTagSheet = true
                } label: {
                    Label("新增标签", systemImage: "plus")
                        .font(.caption.weight(.medium))
                        .fixedSize()
                }
                .buttonStyle(.plain)
                .foregroundStyle(.tint)
                .disabled(vm.isUpdatingTags)
            }
                .padding(.horizontal)
                .padding(.top, 12)

            ForEach(vm.tags, id: \.groupName) { group in
                HStack(alignment: .top, spacing: 8) {
                    // 翻译 namespace (对齐 Android: ehTags.getTranslation("n:" + groupName))
                    // 注意：Android使用 "n:" 前缀表示rows命名空间的翻译
                    let nsKey = "rows:\(group.groupName)"
                    let nsTranslation = showTranslations ? tagDb.getTranslation(nsKey) : nil
                    Text(nsTranslation ?? group.groupName)
                        .font(.caption.bold())
                        .foregroundStyle(.secondary)
                        .frame(width: 70, alignment: .trailing)
                        // 与胶囊标签内部文字使用相同的顶部内边距，
                        // 避免 namespace 看起来比第一行标签高半行。
                        .padding(.vertical, 3)

                    FlowLayout(spacing: 4) {
                        ForEach(group.tags, id: \.self) { tag in
                            // 翻译 tag (对齐 Android: ehTags.getTranslation(namespace:tag))
                            let fullTag = "\(group.groupName):\(tag)"
                            let tagTranslation = showTranslations ? tagDb.getTranslation(fullTag) : nil
                            // 对齐 Android: onTagClick → 推入新画廊列表到左侧导航栈
                            tagButton(label: tagTranslation ?? tag, fullTag: fullTag)
                        }
                    }
                }
                .padding(.horizontal)
            }

            // 调试信息：提示用户下载标签数据库
            if showTranslations && !tagDb.isLoaded {
                Text("请在设置中更新标签翻译数据库")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .padding(.horizontal)
            }
        }
        .padding(.bottom, 12)
    }

    private func handleTagTap(_ fullTag: String) {
        if let gallerySearchNavigationAction {
            gallerySearchNavigationAction.searchFromGallery(fullTag, gallery)
        } else if let tagNav = tagNavigationAction {
            tagNav.navigate(fullTag)
        } else {
            selectedTagDestination = TagSearchDestination(tag: fullTag)
        }
    }

    private func openTagWiki(_ fullTag: String) {
        let wikiTitle = fullTag.split(separator: ":", maxSplits: 1).last.map(String.init) ?? fullTag
        if let encodedTitle = wikiTitle.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
           let url = URL(string: "https://ehwiki.org/wiki/\(encodedTitle)") {
            openURL(url)
        }
    }

    /// 标签按钮 — iOS 使用原生 UIKit UIContextMenuInteraction 胶囊视图，彻底绕开 SwiftUI
    /// 首次长按在大型 FlowLayout 中触发数秒主线程卡死的桥接问题；macOS 沿用 SwiftUI Button。
    @ViewBuilder
    private func tagButton(label: String, fullTag: String) -> some View {
        let isMyTag = vm.isMyTag(fullTag)
        let voteStatus = vm.tagVoteStatus(fullTag)
        #if os(iOS)
        NativeIOSTagPill(
            label: label,
            fullTag: fullTag,
            isMyTag: isMyTag,
            voteStatus: voteStatus,
            isUpdating: vm.isUpdatingTag(fullTag),
            onTap: { handleTagTap(fullTag) },
            onVote: { vote in submitTagVote(fullTag, vote: vote) },
            onOpenWiki: { openTagWiki(fullTag) }
        )
        #else
        Button {
            handleTagTap(fullTag)
        } label: {
            tagLabel(label, isMyTag: isMyTag, voteStatus: voteStatus)
        }
        .buttonStyle(.plain)
        .contextMenu {
            GalleryTagContextMenu(
                fullTag: fullTag,
                voteStatus: voteStatus,
                isUpdating: vm.isUpdatingTag(fullTag),
                onVote: { vote in submitTagVote(fullTag, vote: vote) },
                onOpenWiki: { openTagWiki(fullTag) }
            )
        }
        #endif
    }

    private func tagLabel(
        _ text: String,
        isMyTag: Bool,
        voteStatus: GalleryTagVoteStatus
    ) -> some View {
        HStack(spacing: 3) {
            Text(text)

            if voteStatus != .none {
                Image(systemName: voteStatus == .up ? "hand.thumbsup.fill" : "hand.thumbsdown.fill")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
            }
        }
            .font(.caption)
            .foregroundStyle(isMyTag ? Color.accentColor : Color.primary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(
                isMyTag
                    ? Color.accentColor.opacity(0.12)
                    : Color(.tertiarySystemFill)
            )
            .clipShape(Capsule())
            .overlay {
                if isMyTag {
                    Capsule()
                        .stroke(Color.accentColor.opacity(0.28), lineWidth: 0.75)
                }
            }
    }

    private func submitTagVote(_ fullTag: String, vote: Int) {
        Task {
            await vm.voteTag(
                fullTag,
                vote: vote,
                gid: gallery.gid,
                token: gallery.token
            )
        }
    }

    private func submitNewGalleryTags() {
        let tags = newGalleryTags
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: ",")
        guard !tags.isEmpty else { return }

        Task {
            if await vm.addTags(tags, gid: gallery.gid, token: gallery.token) {
                newGalleryTags = ""
                showAddTagSheet = false
            }
        }
    }

    // MARK: - Previews (对齐 Android: 使用网格布局显示预览)

    private func previewSection(_ previewSet: PreviewSet) -> some View {
        // 预览图宽度固定，具体高度按每张预览的原始比例计算。
        let previewWidth: CGFloat = 100
        let columns = [GridItem(.adaptive(minimum: previewWidth, maximum: previewWidth + 20), spacing: 8)]
        
        return VStack(alignment: .leading, spacing: 8) {
            Divider()
            HStack {
                Text("预览")
                    .font(.headline)
                Spacer()
                // 查看全部预览按钮
                if vm.previewPages > 1 {
                    #if os(macOS)
                    Button {
                        auxiliaryRoute = .previews(
                            gid: gallery.gid,
                            token: gallery.token,
                            previewPages: vm.previewPages,
                            galleryPages: vm.detail?.info.pages ?? gallery.pages,
                            initialPreviewSet: previewSet
                        )
                    } label: {
                        Text("查看全部 (\(vm.detail?.info.pages ?? gallery.pages)张)")
                            .font(.subheadline)
                    }
                    #else
                    NavigationLink {
                        GalleryPreviewsView(
                            gid: gallery.gid,
                            token: gallery.token,
                            totalPages: vm.previewPages,
                            galleryPages: vm.detail?.info.pages ?? gallery.pages,
                            initialPreviewSet: previewSet
                        )
                    } label: {
                        Text("查看全部 (\(vm.detail?.info.pages ?? gallery.pages)张)")
                            .font(.subheadline)
                    }
                    #endif
                }
            }
            .padding(.horizontal)
            .padding(.top, 8)

            // 网格布局预览 (对齐 Android: AutoGridLayoutManager 网格布局)
            LazyVGrid(columns: columns, spacing: 12) {
                switch previewSet {
                case .large(let items):
                    let orderedLarge = items.indices.dropFirst().allSatisfy({ items[$0 - 1].position <= items[$0].position })
                        ? items : items.sorted(by: { $0.position < $1.position })
                    ForEach(orderedLarge, id: \.position) { preview in
                        VStack(spacing: 4) {
                            OriginalRatioPreviewImage(
                                url: URL(string: preview.imageUrl),
                                width: previewWidth,
                                cornerRadius: 4
                            )
                            .onTapGesture {
                                // 对齐 Android: intent.putExtra(GalleryActivity.KEY_PAGE, index)
                                openReader(initialPage: preview.position)
                            }
                            
                            // 页码标签 (对齐 Android: position + 1)
                            Text("\(preview.position + 1)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 5)
                        .previewHoverLift()
                        .previewOriginalImageActions(
                            gid: gallery.gid,
                            token: gallery.token,
                            pages: vm.detail?.info.pages ?? gallery.pages,
                            previewSet: previewSet,
                            page: preview.position
                        )
                    }
                case .normal(let items):
                    let orderedNormal = items.indices.dropFirst().allSatisfy({ items[$0 - 1].position <= items[$0].position })
                        ? items : items.sorted(by: { $0.position < $1.position })
                    ForEach(orderedNormal, id: \.position) { preview in
                        VStack(spacing: 4) {
                            SpritePreviewView(preview: preview, contentMode: .fit)
                                .frame(
                                    width: previewWidth,
                                    height: PreviewThumbnailLayout.height(width: previewWidth, aspectRatio: preview.previewAspectRatio)
                                )
                                .clipShape(RoundedRectangle(cornerRadius: 4))
                                .onTapGesture {
                                    // 对齐 Android: intent.putExtra(GalleryActivity.KEY_PAGE, index)
                                    openReader(initialPage: preview.position)
                                }
                            
                            // 页码标签
                            Text("\(preview.position + 1)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 5)
                        .previewHoverLift()
                        .previewOriginalImageActions(
                            gid: gallery.gid,
                            token: gallery.token,
                            pages: vm.detail?.info.pages ?? gallery.pages,
                            previewSet: previewSet,
                            page: preview.position
                        )
                    }
                }
            }
            .padding(.horizontal)
        }
        .padding(.bottom, 12)
    }

    // MARK: - Comments (对齐 Android: 默认显示前2条评论，每条最多5行)

    private var commentSection: some View {
        let maxShowCount = 2 // Android: maxShowCount = 2
        let displayComments = Array(vm.processedComments.prefix(maxShowCount))
        let hasMore = vm.processedComments.count > maxShowCount || vm.hasMoreComments
        
        return VStack(alignment: .leading, spacing: 8) {
            Divider()
            HStack {
                Text("评论（\(vm.totalCommentsText)）")
                    .font(.headline)
                Spacer()
                // 即使评论不多也保持入口可见，用户可从这里发表评论。
                #if os(macOS)
                Button(AppLocalization.localized(hasMore ? "更多评论" : "发表评论")) {
                    auxiliaryRoute = .comments(
                        gid: gallery.gid,
                        token: gallery.token,
                        apiUid: vm.detail?.apiUid ?? -1,
                        apiKey: vm.detail?.apiKey ?? "",
                        initialComments: vm.comments,
                        hasMore: vm.hasMoreComments
                    )
                }
                .font(.subheadline)
                #else
                NavigationLink {
                    GalleryCommentsView(
                        gid: gallery.gid,
                        token: gallery.token,
                        apiUid: vm.detail?.apiUid ?? -1,
                        apiKey: vm.detail?.apiKey ?? "",
                        initialComments: vm.comments,
                        hasMore: vm.hasMoreComments,
                        onCommentsChange: vm.replaceComments
                    )
                } label: {
                    Text(AppLocalization.localized(hasMore ? "更多评论" : "发表评论"))
                        .font(.subheadline)
                }
                #endif
            }
            .padding(.horizontal)
            .padding(.top, 8)

            if displayComments.isEmpty {
                Text("暂无评论")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal)
            } else {
                ForEach(displayComments) { comment in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(comment.user)
                                .font(.subheadline.bold())
                            Spacer()
                            Text(GalleryTimestamp.localizedString(from: comment.time))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            if comment.score != 0 {
                                Text(comment.score > 0 ? "+\(comment.score)" : "\(comment.score)")
                                    .font(.caption2)
                                    .foregroundStyle(comment.score > 0 ? .green : .red)
                            }
                        }
                        // Perf P0-4: 使用预处理的纯文本，避免 body 内正则计算
                        Text(comment.attributedBody)
                            .font(.subheadline)
                            .foregroundStyle(.primary)
                            .lineLimit(5) // Android: setMaxLines(5)
                            .textSelection(.enabled)
                            .environment(\.openURL, OpenURLAction { url in
                                guard let gallery = GalleryCommentLinks.gallery(from: url) else {
                                    return .systemAction
                                }
                                linkedCommentGallery = gallery
                                return .handled
                            })
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 4)
                }
            }
        }
        .padding(.bottom, 16)
    }

    // MARK: - Error

    private func errorSection(_ message: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text(message)
                .foregroundStyle(.secondary)
            Button("重试") {
                Task { await vm.loadDetail(gid: gallery.gid, token: gallery.token) }
            }
            .adaptiveGlassButton()
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
    }

    // MARK: - Helpers

    private func ratingIcon(index: Int, rating: Float) -> String {
        let fill = rating - Float(index)
        if fill >= 1.0 { return "star.fill" }
        if fill >= 0.5 { return "star.leadinghalf.filled" }
        return "star"
    }

    #if os(macOS)
    @ViewBuilder
    private func auxiliarySheet(for route: GalleryAuxiliaryRoute) -> some View {
        let isPreviews = if case .previews = route { true } else { false }
        // Keep the larger preview sheet inside the usable desktop, including
        // menu bar/Dock space on smaller Mac screens. Comments keep their size.
        let available = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1200, height: 900)
        let previewWidth = min(940, max(620, available.width - 100))
        let previewHeight = min(680, max(430, available.height - 140))
        NavigationStack {
            Group {
                switch route {
                case let .previews(gid, token, previewPages, galleryPages, previewSet):
                    GalleryPreviewsView(
                        gid: gid,
                        token: token,
                        totalPages: previewPages,
                        galleryPages: galleryPages,
                        initialPreviewSet: previewSet,
                        onClose: { auxiliaryRoute = nil }
                    )

                case let .comments(gid, token, apiUid, apiKey, comments, hasMore):
                    GalleryCommentsView(
                        gid: gid,
                        token: token,
                        apiUid: apiUid,
                        apiKey: apiKey,
                        initialComments: comments,
                        hasMore: hasMore,
                        onCommentsChange: vm.replaceComments,
                        onClose: { auxiliaryRoute = nil }
                    )
                }
            }
        }
        .frame(
            minWidth: isPreviews ? min(720, previewWidth) : 620,
            idealWidth: isPreviews ? previewWidth : 720,
            minHeight: isPreviews ? min(500, previewHeight) : 430,
            idealHeight: isPreviews ? previewHeight : 540
        )
    }
    #endif
}

/// 将紧凑标题栏的滚动阈值状态与详情主体隔离：滑过 240pt 时仅刷新顶部悬浮条，
/// 不再触发标签流式布局与预览 LazyVGrid 的整页重算，显著消除详情页滑动掉帧。
private struct DetailCompactHeaderScrollContainer<Content: View, Header: View>: View {
    let resetID: Int64
    let reduceMotion: Bool
    @ViewBuilder let content: () -> Content
    @ViewBuilder let compactHeader: () -> Header

    @State private var isCompactHeaderVisible = false

    var body: some View {
        ScrollView {
            // 使用顶部 240pt 哨兵 + onScrollVisibilityChange 替代 onScrollGeometryChange：
            // macOS 上 onScrollGeometryChange 会破坏 AppKit 响应式滚动并每帧触发同步几何计算，
            // 而 onScrollVisibilityChange 仅在越过 240pt 阈值瞬间回调一次。
            content()
                .overlay(alignment: .top) {
                    Color.clear
                        .frame(height: 240)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                        .onScrollVisibilityChange(threshold: 0.01) { isHeaderInView in
                            let shouldShowCompact = !isHeaderInView
                            if isCompactHeaderVisible != shouldShowCompact {
                                isCompactHeaderVisible = shouldShowCompact
                            }
                        }
                }
        }
        .overlay(alignment: .top) {
            if isCompactHeaderVisible {
                compactHeader()
                    .adaptiveGlassSurface(in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                    .padding(.horizontal, 8)
                    .padding(.top, 6)
                    .transition(.opacity.combined(with: .offset(y: reduceMotion ? 0 : -8)))
                    .zIndex(10)
            }
        }
        .scrollEdgeEffectStyle(.soft, for: .top)
        .animation(reduceMotion ? nil : .smooth(duration: 0.22), value: isCompactHeaderVisible)
        .onChange(of: resetID) { _, _ in
            isCompactHeaderVisible = false
        }
    }
}

/// 独立隔离的标签上下文菜单视图：避免长按弹出或屏蔽状态变化时触发整个 GalleryDetailView 重算。
private struct GalleryTagContextMenu: View {
    let fullTag: String
    let voteStatus: GalleryTagVoteStatus
    let isUpdating: Bool
    let onVote: (Int) -> Void
    let onOpenWiki: () -> Void

    var body: some View {
        Section {
            switch voteStatus {
            case .none:
                Button {
                    onVote(1)
                } label: {
                    Label("赞同标签", systemImage: "hand.thumbsup")
                }
                .disabled(isUpdating)

                Button {
                    onVote(-1)
                } label: {
                    Label("反对标签", systemImage: "hand.thumbsdown")
                }
                .disabled(isUpdating)
            case .up:
                Button {
                    // EH 使用相反方向的投票撤回标签投票。
                    onVote(-1)
                } label: {
                    Label("撤回标签赞同", systemImage: "arrow.uturn.backward.circle")
                }
                .disabled(isUpdating)
            case .down:
                Button {
                    onVote(1)
                } label: {
                    Label("撤回标签反对", systemImage: "arrow.uturn.backward.circle")
                }
                .disabled(isUpdating)
            }
        } header: {
            Text(verbatim: fullTag)
        }

        Divider()

        if AppSettings.shared.isTagBlocked(fullTag) {
            Button {
                AppSettings.shared.unblockTag(fullTag)
            } label: {
                Label("取消屏蔽此标签", systemImage: "eye")
            }
        } else {
            Button(role: .destructive) {
                AppSettings.shared.blockTag(fullTag)
            } label: {
                Label("屏蔽此标签", systemImage: "eye.slash")
            }
        }

        Button(action: onOpenWiki) {
            Label("在 EHWiki 检视定义", systemImage: "book")
        }

        Button {
            #if os(macOS)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(fullTag, forType: .string)
            #else
            UIPasteboard.general.string = fullTag
            #endif
        } label: {
            Label("拷贝标签文本", systemImage: "doc.on.doc")
        }
    }
}

#if os(iOS)
/// 原生 UIKit 标签胶囊：直接使用 UIContextMenuInteraction 构建 UIMenu 与胶囊预览，
/// 避免 SwiftUI `.contextMenu` 在包含大量标签的 FlowLayout 中首次长按出现数秒卡死。
private struct NativeIOSTagPill: UIViewRepresentable {
    let label: String
    let fullTag: String
    let isMyTag: Bool
    let voteStatus: GalleryTagVoteStatus
    let isUpdating: Bool
    let onTap: () -> Void
    let onVote: (Int) -> Void
    let onOpenWiki: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> TagPillUIView {
        let view = TagPillUIView()
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap))
        view.addGestureRecognizer(tap)
        let menuInteraction = UIContextMenuInteraction(delegate: context.coordinator)
        view.addInteraction(menuInteraction)
        apply(to: view, coordinator: context.coordinator)
        return view
    }

    func updateUIView(_ uiView: TagPillUIView, context: Context) {
        apply(to: uiView, coordinator: context.coordinator)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: TagPillUIView, context: Context) -> CGSize? {
        let maxWidth = proposal.width ?? .greatestFiniteMagnitude
        return uiView.measuredSize(maxWidth: maxWidth)
    }

    private func apply(to view: TagPillUIView, coordinator: Coordinator) {
        coordinator.fullTag = fullTag
        coordinator.voteStatus = voteStatus
        coordinator.isUpdating = isUpdating
        coordinator.onTap = onTap
        coordinator.onVote = onVote
        coordinator.onOpenWiki = onOpenWiki
        view.configure(label: label, isMyTag: isMyTag, voteStatus: voteStatus)
    }

    final class TagPillUIView: UIView {
        private let textLabel = UILabel()
        private let voteIconView = UIImageView()
        private var currentText = ""
        private var isMyTag = false
        private var voteStatus: GalleryTagVoteStatus = .none

        private let horizontalPadding: CGFloat = 8
        private let verticalPadding: CGFloat = 3
        private let iconSpacing: CGFloat = 3
        private let iconSize: CGFloat = 10

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = true
            isAccessibilityElement = true
            accessibilityTraits = .button
            layer.cornerCurve = .continuous

            textLabel.font = UIFont.preferredFont(forTextStyle: .caption1)
            textLabel.adjustsFontForContentSizeCategory = true
            textLabel.lineBreakMode = .byTruncatingTail
            textLabel.numberOfLines = 1
            addSubview(textLabel)

            voteIconView.contentMode = .scaleAspectFit
            voteIconView.isHidden = true
            addSubview(voteIconView)

            registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _) in
                self.applyColors()
            }
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        func configure(label: String, isMyTag: Bool, voteStatus: GalleryTagVoteStatus) {
            self.currentText = label
            self.isMyTag = isMyTag
            self.voteStatus = voteStatus

            textLabel.text = label
            accessibilityLabel = label

            if voteStatus != .none {
                let symbolName = voteStatus == .up ? "hand.thumbsup.fill" : "hand.thumbsdown.fill"
                let config = UIImage.SymbolConfiguration(pointSize: 8, weight: .semibold)
                voteIconView.image = UIImage(systemName: symbolName, withConfiguration: config)
                voteIconView.isHidden = false
            } else {
                voteIconView.image = nil
                voteIconView.isHidden = true
            }

            applyColors()
            setNeedsLayout()
        }

        override func tintColorDidChange() {
            super.tintColorDidChange()
            applyColors()
        }

        private func applyColors() {
            let accent = tintColor ?? .systemBlue
            textLabel.textColor = isMyTag ? accent : .label
            voteIconView.tintColor = accent
            backgroundColor = isMyTag ? accent.withAlphaComponent(0.12) : .tertiarySystemFill
            layer.borderWidth = isMyTag ? 0.75 : 0
            layer.borderColor = isMyTag ? accent.withAlphaComponent(0.28).cgColor : nil
        }

        func measuredSize(maxWidth: CGFloat) -> CGSize {
            let hasIcon = voteStatus != .none
            let iconExtra = hasIcon ? (iconSpacing + iconSize) : 0
            let availableTextWidth = max(1, maxWidth - horizontalPadding * 2 - iconExtra)
            let textSize = textLabel.sizeThatFits(CGSize(width: availableTextWidth, height: .greatestFiniteMagnitude))
            let width = min(maxWidth, ceil(textSize.width) + horizontalPadding * 2 + iconExtra)
            let height = ceil(max(textSize.height, iconSize)) + verticalPadding * 2
            return CGSize(width: width, height: height)
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            layer.cornerRadius = bounds.height / 2
            let hasIcon = !voteIconView.isHidden
            let iconExtra = hasIcon ? (iconSpacing + iconSize) : 0
            let textWidth = max(0, bounds.width - horizontalPadding * 2 - iconExtra)
            let textHeight = bounds.height - verticalPadding * 2
            textLabel.frame = CGRect(
                x: horizontalPadding,
                y: verticalPadding,
                width: textWidth,
                height: textHeight
            )
            if hasIcon {
                voteIconView.frame = CGRect(
                    x: textLabel.frame.maxX + iconSpacing,
                    y: (bounds.height - iconSize) / 2,
                    width: iconSize,
                    height: iconSize
                )
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIContextMenuInteractionDelegate {
        var fullTag: String = ""
        var voteStatus: GalleryTagVoteStatus = .none
        var isUpdating: Bool = false
        var onTap: (() -> Void)?
        var onVote: ((Int) -> Void)?
        var onOpenWiki: (() -> Void)?

        @objc func handleTap() {
            onTap?()
        }

        func contextMenuInteraction(
            _ interaction: UIContextMenuInteraction,
            configurationForMenuAtLocation location: CGPoint
        ) -> UIContextMenuConfiguration? {
            let tag = fullTag
            let status = voteStatus
            let updating = isUpdating
            let voteAction = onVote
            let openWiki = onOpenWiki

            return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in
                var voteItems: [UIMenuElement] = []
                let attrs: UIMenuElement.Attributes = updating ? [.disabled] : []
                switch status {
                case .none:
                    voteItems.append(UIAction(
                        title: AppLocalization.localized("赞同标签"),
                        image: UIImage(systemName: "hand.thumbsup"),
                        attributes: attrs
                    ) { _ in voteAction?(1) })
                    voteItems.append(UIAction(
                        title: AppLocalization.localized("反对标签"),
                        image: UIImage(systemName: "hand.thumbsdown"),
                        attributes: attrs
                    ) { _ in voteAction?(-1) })
                case .up:
                    voteItems.append(UIAction(
                        title: AppLocalization.localized("撤回标签赞同"),
                        image: UIImage(systemName: "arrow.uturn.backward.circle"),
                        attributes: attrs
                    ) { _ in voteAction?(-1) })
                case .down:
                    voteItems.append(UIAction(
                        title: AppLocalization.localized("撤回标签反对"),
                        image: UIImage(systemName: "arrow.uturn.backward.circle"),
                        attributes: attrs
                    ) { _ in voteAction?(1) })
                }

                let voteSection = UIMenu(title: "", options: .displayInline, children: voteItems)

                var utilityItems: [UIMenuElement] = []
                if AppSettings.shared.isTagBlocked(tag) {
                    utilityItems.append(UIAction(
                        title: AppLocalization.localized("取消屏蔽此标签"),
                        image: UIImage(systemName: "eye")
                    ) { _ in AppSettings.shared.unblockTag(tag) })
                } else {
                    utilityItems.append(UIAction(
                        title: AppLocalization.localized("屏蔽此标签"),
                        image: UIImage(systemName: "eye.slash"),
                        attributes: .destructive
                    ) { _ in AppSettings.shared.blockTag(tag) })
                }

                utilityItems.append(UIAction(
                    title: AppLocalization.localized("在 EHWiki 检视定义"),
                    image: UIImage(systemName: "book")
                ) { _ in openWiki?() })

                utilityItems.append(UIAction(
                    title: AppLocalization.localized("拷贝标签文本"),
                    image: UIImage(systemName: "doc.on.doc")
                ) { _ in UIPasteboard.general.string = tag })

                let utilitySection = UIMenu(title: "", options: .displayInline, children: utilityItems)
                return UIMenu(title: tag, children: [voteSection, utilitySection])
            }
        }

        func contextMenuInteraction(
            _ interaction: UIContextMenuInteraction,
            previewForHighlightingMenuWithConfiguration configuration: UIContextMenuConfiguration
        ) -> UITargetedPreview? {
            guard let view = interaction.view else { return nil }
            let params = UIPreviewParameters()
            params.backgroundColor = .clear
            params.visiblePath = UIBezierPath(
                roundedRect: view.bounds,
                cornerRadius: view.bounds.height / 2
            )
            return UITargetedPreview(view: view, parameters: params)
        }
    }
}

/// 后台预热标签菜单所需的 SF Symbol 字形与屏蔽标签缓存，消除 iOS 首次长按标签时的卡顿。
private enum TagContextMenuSymbolWarmup {
    @MainActor private static var didWarm = false

    @MainActor static func warmIfNeeded() {
        guard !didWarm else { return }
        didWarm = true
        _ = AppSettings.shared.blockedTags
        // 提前建立 CoreHaptics 连接，减少首次触发 UIContextMenuInteraction 时的系统初始化开销。
        let generator = UIImpactFeedbackGenerator(style: .medium)
        generator.prepare()
        Task.detached(priority: .utility) {
            let symbols = [
                "hand.thumbsup",
                "hand.thumbsdown",
                "arrow.uturn.backward.circle",
                "eye",
                "eye.slash",
                "book",
                "doc.on.doc"
            ]
            for name in symbols {
                _ = UIImage(systemName: name)
            }
        }
    }
}
#endif
