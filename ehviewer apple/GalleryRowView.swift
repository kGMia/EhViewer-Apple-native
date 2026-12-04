//
//  GalleryRowView.swift
//  ehviewer apple
//
//  画廊列表行与星级评分组件
//

import SwiftUI
import EhModels
import EhSettings
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - 星级评分视图 (对齐 Android SimpleRatingView)

struct SimpleRatingView: View {
    let rating: Float

    var body: some View {
        HStack(spacing: 1) {
            ForEach(0..<5, id: \.self) { index in
                starImage(for: index)
                    .font(.system(size: 10))
                    .foregroundStyle(.orange)
            }
        }
    }

    private func starImage(for index: Int) -> Image {
        let threshold = Float(index) + 1
        if rating >= threshold {
            return Image(systemName: "star.fill")
        } else if rating >= threshold - 0.5 {
            return Image(systemName: "star.leadinghalf.filled")
        } else {
            return Image(systemName: "star")
        }
    }
}

// MARK: - Gallery Row (对齐 Android item_gallery_list.xml 布局)
// Perf P0-3: showJpnTitle 从外部传入，禁止在 body 中读 AppSettings.shared

struct GalleryRow: View {
    let gallery: GalleryInfo
    let showJpnTitle: Bool
    let fixThumbUrl: Bool
    let showRating: Bool
    let showPages: Bool
    let isSelected: Bool

    @Environment(\.responsiveLayout) private var layout
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(macOS)
    @State private var isCoverHovered = false
    @State private var coverHoverTask: Task<Void, Never>?
    #endif
    @State private var favoritePickerGallery: GalleryInfo?

    private var usesTabletContentMargins: Bool {
        layout.horizontalSizeClass == .regular
            && (layout.height > layout.width || AppSettings.shared.wideScreenListMode == 1)
    }

    private var drawsCustomSelectionHighlight: Bool {
        #if os(macOS)
        // macOS List(selection:) 原生提供系统强调色选中态，避免叠加自定义圆角高亮导致双重强调。
        false
        #else
        // Regular-width iPad List already supplies the native selection
        // material. Drawing another blue rounded rectangle causes a double
        // highlight, while compact iPhone lists still benefit from this cue.
        layout.horizontalSizeClass != .regular
        #endif
    }

    /// 对齐 Android EhUrl.getFixedThumbUrl: 修复缩略图 CDN 域名不可达问题
    private var thumbURL: URL? {
        ThumbnailURLResolver.url(
            for: gallery.thumb,
            fixLegacy: fixThumbUrl,
            site: AppSettings.shared.gallerySite
        )
    }

    var body: some View {
        let resolvedThumbURL = thumbURL
        let title = gallery.suitableTitle(preferJpn: showJpnTitle)
        let authors = gallery.authorNames
        let actionService = GalleryActionService.shared
        let isWatchLater = actionService.isInWatchLater(gid: gallery.gid)
        let isFavorited = actionService.isFavorited(gallery)

        HStack(alignment: .top, spacing: 12) {
            // 缩略图 (对齐 Android @id/thumb) - 使用响应式尺寸
            #if os(macOS)
            galleryCover(url: resolvedThumbURL)
                .scaleEffect(isCoverHovered && !reduceMotion ? 1.055 : 1)
                .shadow(
                    color: isCoverHovered ? .black.opacity(0.22) : .clear,
                    radius: isCoverHovered ? 6 : 0,
                    y: isCoverHovered ? 4 : 0
                )
                .zIndex(isCoverHovered ? 2 : 0)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: isCoverHovered)
                .onHover { hovering in
                    coverHoverTask?.cancel()
                    if hovering {
                        coverHoverTask = Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(120))
                            guard !Task.isCancelled else { return }
                            isCoverHovered = true
                        }
                    } else if isCoverHovered {
                        isCoverHovered = false
                    }
                }
                .onDisappear {
                    coverHoverTask?.cancel()
                    coverHoverTask = nil
                    isCoverHovered = false
                }
            #else
            galleryCover(url: resolvedThumbURL)
            #endif

            // 信息区 (对齐 Android RelativeLayout 右侧元素)
            VStack(alignment: .leading, spacing: 0) {
                // 标题 (对齐 Android @id/title: alignParentTop, toRightOf thumb)
                Text(title)
                    .font(.subheadline)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(.primary)

                VStack(alignment: .leading, spacing: 2) {
                    if let uploader = gallery.uploader, !uploader.isEmpty {
                        Label(uploader, systemImage: "person")
                            .lineLimit(1)
                    }
                    if !authors.isEmpty {
                        Label(authors.joined(separator: "、"), systemImage: "paintbrush")
                            .lineLimit(1)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.top, 2)

                Spacer(minLength: 4)

                // 底部区域 — 评分 + 图标行 (对齐 Android rating + LinearLayout)
                HStack {
                    // 评分星星 (对齐 Android SimpleRatingView: above category)
                    if showRating {
                        SimpleRatingView(rating: gallery.rating)
                    }

                    Spacer(minLength: 4)

                    // 右侧图标 (对齐 Android LinearLayout: downloaded, favourited, simple_language, pages)
                    HStack(spacing: 6) {
                        if isWatchLater {
                            Image(systemName: "bookmark.fill")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                                .accessibilityLabel("已加入稍后再看")
                        }
                        if isFavorited {
                            Image(systemName: "heart.fill")
                                .font(.caption2)
                                .foregroundStyle(.red)
                        }
                        if let lang = gallery.simpleLanguage, !lang.isEmpty {
                            Label(localizedLanguageName(lang), systemImage: "globe")
                                .labelStyle(.titleAndIcon)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        if showPages {
                            Text("\(gallery.pages)P")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                // 分类 + 发布时间 (对齐 Android category + posted)
                HStack {
                    // 分类标签 (对齐 Android @id/category: alignBottom thumb)
                    Text(gallery.category.name)
                        .font(.caption2.bold())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(gallery.category.color)
                        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))

                    Spacer(minLength: 4)

                    // 发布时间 (对齐 Android @id/posted: alignBottom thumb, alignParentRight)
                    if let posted = gallery.posted, !posted.isEmpty {
                        Text(GalleryTimestamp.localizedString(fromServerText: posted))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, usesTabletContentMargins ? 28 : 16)
        #if os(macOS)
        // Reserve enough row canvas for the scaled cover and its lower shadow.
        // List rows clip drawing outside their layout bounds even when their
        // separators are hidden.
        .padding(.vertical, 14)
        #else
        .padding(.vertical, 8)
        #endif
        .background {
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(
                    isSelected && drawsCustomSelectionHighlight
                        ? Color.accentColor.opacity(0.16)
                        : Color.clear
                )
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
        }
        .contentShape(Rectangle())
        #if os(macOS)
        // Keep the AppKit hit-test surface above the SwiftUI Button/List row.
        // It accepts only secondary clicks, so ordinary selection still goes
        // through to the SwiftUI content below it.
        .overlay {
            NativeGalleryContextMenu(
                isWatchLater: isWatchLater,
                isFavorited: isFavorited,
                shareURL: URL(string: actionService.galleryURL(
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
                title: title,
                isWatchLater: isWatchLater,
                isFavorited: isFavorited,
                shareURL: URL(string: actionService.galleryURL(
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
                listPreview: GalleryListPreview(
                    title: title,
                    thumbnailURL: resolvedThumbURL,
                    uploader: gallery.uploader,
                    category: gallery.category.name,
                    pages: showPages ? gallery.pages : nil
                )
            )
        )
        #endif
        .sheet(item: $favoritePickerGallery) { selectedGallery in
            listFavoritePicker(for: selectedGallery)
        }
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
                ErrorHandler.shared.handle(error, context: "RowFavorite")
            }
        }
    }

    private func galleryCover(url: URL?) -> some View {
        CachedAsyncImage(
            url: url,
            showProgress: false
        ) { image in
            image
                .resizable()
                .aspectRatio(contentMode: .fill)
        } placeholder: {
            Color(.secondarySystemBackground)
        }
        .frame(width: layout.galleryThumbnailSize.width, height: layout.galleryThumbnailSize.height)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func localizedLanguageName(_ code: String) -> String {
        switch code.uppercased() {
        case "ZH": return AppLocalization.localized("中文")
        case "EN": return AppLocalization.localized("英语")
        case "JA": return AppLocalization.localized("日语")
        case "KO": return AppLocalization.localized("韩语")
        case "FR": return AppLocalization.localized("法语")
        case "DE": return AppLocalization.localized("德语")
        case "ES": return AppLocalization.localized("西班牙语")
        case "IT": return AppLocalization.localized("意大利语")
        case "RU": return AppLocalization.localized("俄语")
        default: return code.uppercased()
        }
    }
}

