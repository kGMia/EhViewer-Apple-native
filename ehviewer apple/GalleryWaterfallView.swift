//
//  GalleryWaterfallView.swift
//  ehviewer apple
//
//  自适应瀑布流视图与卡片组件
//

import SwiftUI
import EhModels
import EhSettings
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - Adaptive Waterfall Feed

/// Compare the complete ordered input, including dimensions and metadata.
/// Sampling IDs misses interior reorders and can retain stale gallery values.
nonisolated struct GalleryWaterfallLayoutKey: Hashable, Sendable {
    let columnCount: Int
    let revision: Int
    let galleries: [GalleryInfo]
    var columnWidth: CGFloat = 0

    /// Append-only updates keep lazy-stack measurements and scroll anchors.
    /// Sorting, replacement, and resizing must discard those measurements.
    func preservesMeasurements(from previous: Self) -> Bool {
        columnCount == previous.columnCount
            && columnWidth == previous.columnWidth
            && revision == previous.revision
            && galleries.count >= previous.galleries.count
            && galleries.prefix(previous.galleries.count).elementsEqual(previous.galleries)
    }
}

struct GalleryWaterfallSnapshot {
    let key: GalleryWaterfallLayoutKey
    let columns: [[GalleryInfo]]
    let generation: Int

    init(key: GalleryWaterfallLayoutKey, columns: [[GalleryInfo]], previous: Self?) {
        self.key = key
        self.columns = columns
        generation = previous.map {
            key.preservesMeasurements(from: $0.key) ? $0.generation : $0.generation &+ 1
        } ?? 0
    }
}

enum GalleryWaterfallLayoutBuilder {
    nonisolated static func columns(
        for galleries: [GalleryInfo],
        columnCount: Int
    ) -> [[GalleryInfo]] {
        guard columnCount > 0 else { return [] }
        var result = Array(repeating: [GalleryInfo](), count: columnCount)
        var estimatedHeights = Array(repeating: CGFloat.zero, count: columnCount)

        for (index, gallery) in galleries.enumerated() {
            if index.isMultiple(of: 256), Task.isCancelled { return [] }
            let targetColumn = estimatedHeights.indices.min {
                estimatedHeights[$0] < estimatedHeights[$1]
            } ?? 0
            result[targetColumn].append(gallery)
            // All columns have the same width. The metadata row contributes a
            // small fixed normalized height below the image.
            estimatedHeights[targetColumn] += (1 / gallery.waterfallAspectRatio) + 0.18
        }
        return result
    }
}

/// 使用 SwiftUI 原生 ScrollView + LazyVStack 构成的自适应瀑布流。
/// 项目按照缩略图宽高比依次放入当前最短列。
struct GalleryWaterfallView<ItemContent: View>: View {
    let galleries: [GalleryInfo]
    let topInset: CGFloat
    @Binding var scrollPosition: Int64?
    let showsContinueReading: Bool
    let isLoading: Bool
    let hasMore: Bool
    var layoutRevision: Int = 0
    var hasPreviousPage: Bool = false
    var scrollRetention: GalleryScrollRetention? = nil
    let onRefresh: () async -> Void
    let onLoadMore: () async -> Void
    @ViewBuilder let itemContent: (GalleryInfo) -> ItemContent

    @Environment(\.responsiveLayout) private var layout
    @State private var preparedLayout: GalleryWaterfallSnapshot?
    @State private var isLoadMoreVisible = false

    private let spacing: CGFloat = 12
    private let minimumColumnWidth: CGFloat = 164
    private let synchronousLayoutLimit = 128

    var body: some View {
        GeometryReader { proxy in
            let horizontalInset: CGFloat = layout.horizontalSizeClass == .regular
                && (layout.height > layout.width || AppSettings.shared.wideScreenListMode == 1)
                ? 28 : 10
            // Never inflate the content width to the preferred card width.
            // Doing so made a one-column waterfall wider than a narrow window.
            let availableWidth = max(proxy.size.width - horizontalInset * 2, 1)
            let columnCount = max(
                1,
                Int((availableWidth + spacing) / (minimumColumnWidth + spacing))
            )
            let columnWidth = max(
                1,
                (availableWidth - CGFloat(columnCount - 1) * spacing) / CGFloat(columnCount)
            )
            let layoutKey = GalleryWaterfallLayoutKey(
                columnCount: columnCount,
                revision: layoutRevision,
                galleries: galleries,
                columnWidth: columnWidth
            )
            let displayedLayout = preparedLayout?.key == layoutKey
                ? preparedLayout
                : galleries.count <= synchronousLayoutLimit ? GalleryWaterfallSnapshot(
                    key: layoutKey,
                    columns: GalleryWaterfallLayoutBuilder.columns(for: galleries, columnCount: columnCount),
                    previous: preparedLayout
                )
                : preparedLayout
            let columns = displayedLayout?.columns ?? []

            ScrollView {
                VStack(spacing: 14) {
                    if topInset > 0 {
                        Color.clear
                            .frame(height: topInset)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }

                    if hasPreviousPage {
                        GalleryPreviousPageButton(isLoading: isLoading, action: onRefresh)
                    }

                    if showsContinueReading {
                        ContinueReadingCard()
                    }

                    if isLoading && galleries.isEmpty {
                        VStack(spacing: 8) {
                            ProgressView()
                            Text("正在加载…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 40)
                    }

                    if galleries.count > synchronousLayoutLimit && columns.isEmpty {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 40)
                    }

                    if !columns.isEmpty {
                        HStack(alignment: .top, spacing: spacing) {
                            ForEach(columns.indices, id: \.self) { columnIndex in
                                LazyVStack(spacing: spacing) {
                                    ForEach(columns[columnIndex], id: \.gid) { gallery in
                                        itemContent(gallery)
                                            .frame(width: columnWidth)
                                            .id(gallery.gid)
                                            .modifier(GalleryScrollAnchorRow(retention: scrollRetention, id: gallery.gid))
                                    }
                                }
                                .scrollTargetLayout()
                                .frame(width: columnWidth, alignment: .top)
                            }
                        }
                        // Publish the new columns and their identity together.
                        // Reusing old LazyVStack measurements across a sort can
                        // leave covers at stale offsets, overlapping each other.
                        .id(displayedLayout?.generation ?? 0)
                        .frame(width: availableWidth, alignment: .leading)
                        .transaction { transaction in
                            if layoutRevision != 0 {
                                transaction.animation = nil
                                transaction.disablesAnimations = true
                            }
                        }
                    }

                    if hasMore {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .onScrollVisibilityChange { isLoadMoreVisible = $0 }
                            .task(id: isLoadMoreVisible) {
                                guard isLoadMoreVisible else { return }
                                await onLoadMore()
                            }
                            .onDisappear { isLoadMoreVisible = false }
                    }
                }
                .padding(.horizontal, horizontalInset)
                .padding(.bottom, 16)
            }
            #if os(iOS)
            .adaptiveSwipeActionsContainer()
            #endif
            .scrollPosition(id: $scrollPosition)
            .modifier(GalleryScrollRetentionModifier(
                retention: scrollRetention, isLayoutReady: displayedLayout?.key == layoutKey
            ))
            .scrollEdgeEffectStyle(.soft, for: .top)
            #if os(iOS)
            .scrollDismissesKeyboard(.immediately)
            #endif
            .refreshable { await onRefresh() }
            .task(id: layoutKey) {
                guard preparedLayout?.key != layoutKey else { return }
                let computed: [[GalleryInfo]]
                if galleries.count <= synchronousLayoutLimit {
                    // Body already computed the synchronous first layout.
                    // Reuse it instead of balancing every column twice.
                    computed = displayedLayout?.columns ?? []
                } else {
                    let source = galleries
                    let computation = Task.detached(priority: .userInitiated) {
                        BackgroundPerformanceDiagnostics.measure("WaterfallLayout") {
                            GalleryWaterfallLayoutBuilder.columns(for: source, columnCount: columnCount)
                        }
                    }
                    computed = await withTaskCancellationHandler {
                        await computation.value
                    } onCancel: {
                        computation.cancel()
                    }
                }
                guard !Task.isCancelled else { return }

                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    preparedLayout = GalleryWaterfallSnapshot(
                        key: layoutKey, columns: computed, previous: preparedLayout
                    )
                }
            }
        }
        #if os(macOS)
        .background(Color(nsColor: .windowBackgroundColor))
        #endif
    }

}

struct GalleryWaterfallCard: View {
    let gallery: GalleryInfo
    let showJpnTitle: Bool
    let fixThumbUrl: Bool
    let showRating: Bool
    let showPages: Bool
    let isSelected: Bool

    @State private var isHovered = false
    @State private var loadedCoverSize: CGSize?

    private var coverAspectRatio: CGFloat {
        let size = loadedCoverSize ?? thumbURL.flatMap { ThumbnailMemoryCache.shared.get($0)?.size }
        if let size, size.width > 0, size.height > 0 {
            return size.width / size.height
        }
        return gallery.waterfallAspectRatio
    }
    @State private var favoritePickerGallery: GalleryInfo?

    private var thumbURL: URL? {
        ThumbnailURLResolver.url(
            for: gallery.thumb,
            fixLegacy: fixThumbUrl,
            site: AppSettings.shared.gallerySite
        )
    }

    var body: some View {
        VStack(spacing: 6) {
            waterfallCover

            HStack(spacing: 5) {
                Circle()
                    .fill(gallery.category.color)
                    .frame(width: 8, height: 8)
                    .accessibilityLabel("类型：\(gallery.category.name)")
                    .help(gallery.category.name)

                if let languageEmoji {
                    Text(languageEmoji)
                        .font(.caption2)
                        .accessibilityLabel("语言：\(gallery.simpleLanguage ?? "")")
                }

                if GalleryActionService.shared.isInWatchLater(gid: gallery.gid) {
                    Image(systemName: "bookmark.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .accessibilityLabel("已加入稍后再看")
                }

                HoverMarqueeTitle(
                    title: gallery.suitableTitle(preferJpn: showJpnTitle),
                    isHovering: isHovered
                )
                .frame(maxWidth: .infinity)

                if showPages {
                    Text("\(gallery.pages)P")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                if showRating {
                    Text(gallery.rating.formatted(.number.precision(.fractionLength(1))))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("评分 \(gallery.rating.formatted(.number.precision(.fractionLength(1))))")
                }
            }
            .padding(.horizontal, 3)
            .padding(.bottom, 2)
        }
        .padding(5)
        .background {
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(isSelected ? Color.accentColor.opacity(0.16) : Color.clear)
        }
        .overlay {
            if isSelected {
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .stroke(Color.accentColor.opacity(0.28), lineWidth: 1)
            }
        }
        #if os(macOS)
        .scaleEffect(isHovered ? 1.018 : 1)
        .offset(y: isHovered ? -3 : 0)
        .shadow(
            color: .black.opacity(isHovered ? 0.2 : 0.05),
            radius: isHovered ? 10 : 2,
            y: isHovered ? 6 : 1
        )
        .animation(.snappy(duration: 0.2), value: isHovered)
        .onHover { isHovered = $0 }
        #else
        // Pointer hover and the system context-menu lift share the same card.
        .hoverEffect(.lift)
        .onHover { isHovered = $0 }
        #endif
        .contentShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        .help(gallery.suitableTitle(preferJpn: showJpnTitle))
        #if os(macOS)
        .overlay {
            NativeGalleryContextMenu(
                isWatchLater: GalleryActionService.shared.isInWatchLater(gid: gallery.gid),
                isFavorited: GalleryActionService.shared.isFavorited(gallery),
                shareURL: URL(string: GalleryActionService.shared.galleryURL(
                    gid: gallery.gid,
                    token: gallery.token
                )),
                toggleWatchLater: {
                    if GalleryActionService.shared.isInWatchLater(gid: gallery.gid) {
                        Task { await GalleryActionService.shared.removeFromWatchLater(gid: gallery.gid) }
                    } else {
                        Task { await GalleryActionService.shared.addToWatchLater(gallery) }
                    }
                },
                download: {
                    Task { await GalleryActionService.shared.startDownload(gallery: gallery) }
                },
                toggleFavorite: { performFavoriteToggle(gallery) },
                copyLink: {
                    GalleryActionService.shared.copyLink(gid: gallery.gid, token: gallery.token)
                }
            )
        }
        #else
        .modifier(
            GalleryActionMenu(
                title: gallery.suitableTitle(preferJpn: showJpnTitle),
                isWatchLater: GalleryActionService.shared.isInWatchLater(gid: gallery.gid),
                isFavorited: GalleryActionService.shared.isFavorited(gallery),
                shareURL: URL(string: GalleryActionService.shared.galleryURL(
                    gid: gallery.gid,
                    token: gallery.token
                )),
                toggleWatchLater: {
                    if GalleryActionService.shared.isInWatchLater(gid: gallery.gid) {
                        Task { await GalleryActionService.shared.removeFromWatchLater(gid: gallery.gid) }
                    } else {
                        Task { await GalleryActionService.shared.addToWatchLater(gallery) }
                    }
                },
                download: {
                    Task { await GalleryActionService.shared.startDownload(gallery: gallery) }
                },
                toggleFavorite: { performFavoriteToggle(gallery) },
                copyLink: {
                    GalleryActionService.shared.copyLink(gid: gallery.gid, token: gallery.token)
                },
                waterfallPreview: GalleryWaterfallPreview(
                    title: gallery.suitableTitle(preferJpn: showJpnTitle),
                    thumbnailURL: thumbURL,
                    aspectRatio: coverAspectRatio
                )
            )
        )
        #endif
        .sheet(item: $favoritePickerGallery) { selectedGallery in
            listFavoritePicker(for: selectedGallery)
        }
    }

    private var waterfallCover: some View {
        // Persisted dimensions reserve the right space. Legacy records lack
        // those dimensions, so adopt the decoded image ratio when available.
        // Fit the whole image even while a placeholder ratio is being corrected.
        Color(.secondarySystemBackground)
            .aspectRatio(coverAspectRatio, contentMode: .fit)
            .overlay {
                CachedAsyncImage(url: thumbURL, showProgress: false, animatedContentMode: .fit, onImageSize: { size in
                    guard size.width > 0, size.height > 0, loadedCoverSize != size else { return }
                    loadedCoverSize = size
                }) { image in
                    image.resizable().scaledToFit()
                } placeholder: {
                    Image(systemName: "photo")
                        .foregroundStyle(.tertiary)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            .onChange(of: thumbURL) { _, _ in loadedCoverSize = nil }
    }

    private func performFavoriteToggle(_ selectedGallery: GalleryInfo) {
        let service = GalleryActionService.shared
        if !service.isFavorited(selectedGallery), AppSettings.shared.defaultFavSlot == -2 {
            favoritePickerGallery = selectedGallery
        } else {
            Task { await service.toggleFavorite(selectedGallery) }
        }
    }

    private func listFavoritePicker(for selectedGallery: GalleryInfo) -> some View {
        FavoriteSlotPicker(
            onSelect: { slot in
                favoritePickerGallery = nil
                addFavorite(selectedGallery, to: slot)
            },
            onCancel: { favoritePickerGallery = nil }
        )
        #if os(iOS)
        .presentationDetents([.medium])
        .presentationDragIndicator(.visible)
        #endif
    }

    private func addFavorite(_ selectedGallery: GalleryInfo, to slot: Int) {
        Task {
            do {
                if slot == -1 {
                    try await GalleryActionService.shared.addLocalFavorite(gallery: selectedGallery)
                } else {
                    try await GalleryActionService.shared.addFavorite(
                        gid: selectedGallery.gid,
                        token: selectedGallery.token,
                        slot: slot
                    )
                }
                Haptics.success()
            } catch {
                ErrorHandler.shared.handle(error, context: "WaterfallFavorite")
            }
        }
    }

    private var languageEmoji: String? {
        switch gallery.simpleLanguage?.uppercased() {
        case "ZH": return "🇨🇳"
        case "EN": return "🇬🇧"
        case "JA": return "🇯🇵"
        case "KO": return "🇰🇷"
        case "FR": return "🇫🇷"
        case "DE": return "🇩🇪"
        case "ES": return "🇪🇸"
        case "IT": return "🇮🇹"
        case "RU": return "🇷🇺"
        case "PT": return "🇵🇹"
        case "PL": return "🇵🇱"
        case "NL": return "🇳🇱"
        case "HU": return "🇭🇺"
        case "VI": return "🇻🇳"
        case "CS": return "🇨🇿"
        case "ID": return "🇮🇩"
        case "TH": return "🇹🇭"
        case "AR": return "🇸🇦"
        case "TR": return "🇹🇷"
        default: return nil
        }
    }
}

private struct HoverMarqueeTitle: View {
    let title: String
    let isHovering: Bool

    @State private var reducedResourceUsage = ProcessInfo.processInfo.isLowPowerModeEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .caption) private var titleHeight: CGFloat = 16
    @State private var textWidth: CGFloat = 0
    @State private var containerWidth: CGFloat = 0
    @State private var offset: CGFloat = 0

    var body: some View {
        GeometryReader { proxy in
            Text(title)
                .font(.caption)
                .foregroundStyle(.primary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .onGeometryChange(for: CGFloat.self) { textProxy in
                    textProxy.size.width
                } action: { width in
                    textWidth = width
                    updateAnimation(containerWidth: proxy.size.width)
                }
                .offset(x: offset)
                .frame(height: proxy.size.height, alignment: .leading)
                .mask(alignment: .leading) {
                    titleMask(isOverflowing: textWidth > proxy.size.width + 1)
                        .frame(width: proxy.size.width)
                }
                .onAppear {
                    containerWidth = proxy.size.width
                    updateAnimation()
                }
                .onChange(of: proxy.size.width) { _, width in
                    containerWidth = width
                    updateAnimation()
                }
        }
            .frame(minWidth: 0, maxWidth: .infinity)
            .frame(height: titleHeight)
            .clipped()
            .accessibilityLabel(title)
            .observeReducedResourceUsage($reducedResourceUsage)
            .onChange(of: isHovering) { _, _ in updateAnimation() }
            .onChange(of: reduceMotion) { _, _ in updateAnimation() }
            .onChange(of: reducedResourceUsage) { _, _ in updateAnimation() }
            .onChange(of: title) { _, _ in
                offset = 0
                updateAnimation()
            }
    }

    @ViewBuilder
    private func titleMask(isOverflowing: Bool) -> some View {
        if isOverflowing && !isHovering {
            LinearGradient(
                stops: [
                    .init(color: .black, location: 0),
                    .init(color: .black, location: 0.78),
                    .init(color: .clear, location: 1)
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
        } else {
            Rectangle().fill(.black)
        }
    }

    private func updateAnimation(containerWidth: CGFloat) {
        self.containerWidth = containerWidth
        updateAnimation()
    }

    private func updateAnimation() {
        let distance = max(textWidth - containerWidth, 0)
        guard isHovering, !reduceMotion, !reducedResourceUsage, distance > 1 else {
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.18)) { offset = 0 }
            return
        }
        withAnimation(.linear(duration: max(1.2, distance / 28)).delay(0.28)) {
            offset = -distance
        }
    }
}

private extension GalleryInfo {
    nonisolated var waterfallAspectRatio: CGFloat {
        guard thumbWidth > 0, thumbHeight > 0 else { return 0.72 }
        return CGFloat(thumbWidth) / CGFloat(thumbHeight)
    }
}

#if os(iOS)
private extension View {
    @ViewBuilder
    func adaptiveSwipeActionsContainer() -> some View {
        if #available(iOS 27.0, *) {
            self.swipeActionsContainer()
        } else {
            self
        }
    }
}
#endif

