//
//  GalleryDetailSheets.swift
//  ehviewer apple
//
//  画廊详情辅助弹窗、标签流式布局与预览精灵组件
//

import SwiftUI
import EhModels
import EhSettings
import EhAPI
import EhDatabase
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - FlowLayout (Tags)

struct FlowLayout: Layout {
    var spacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let result = layout(in: proposal.width ?? 300, subviews: subviews)
        return result.size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let result = layout(in: bounds.width, subviews: subviews)
        for (index, item) in result.items.enumerated() {
            subviews[index].place(
                at: CGPoint(x: bounds.minX + item.offset.x, y: bounds.minY + item.offset.y),
                proposal: ProposedViewSize(width: item.size.width, height: item.size.height)
            )
        }
    }

    private func layout(in width: CGFloat, subviews: Subviews) -> (items: [(offset: CGPoint, size: CGSize)], size: CGSize) {
        let availableWidth = max(width, 1)
        let subviewProposal = ProposedViewSize(width: availableWidth, height: nil)
        var items: [(offset: CGPoint, size: CGSize)] = []
        items.reserveCapacity(subviews.count)
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var maxWidth: CGFloat = 0

        for subview in subviews {
            let measured = subview.sizeThatFits(subviewProposal)
            let clampedSize = CGSize(width: min(measured.width, availableWidth), height: measured.height)
            if x + clampedSize.width > availableWidth, x > 0 {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            items.append((CGPoint(x: x, y: y), clampedSize))
            rowHeight = max(rowHeight, clampedSize.height)
            maxWidth = max(maxWidth, x + clampedSize.width)
            x += clampedSize.width + spacing
        }

        return (items, CGSize(width: min(maxWidth, availableWidth), height: y + rowHeight))
    }
}

// MARK: - Add Gallery Tags

struct AddGalleryTagsSheet: View {
    @Binding var text: String
    let isSubmitting: Bool
    let onCancel: () -> Void
    let onSubmit: () -> Void
    @FocusState private var isTextFocused: Bool

    private var canSubmit: Bool {
        !isSubmitting && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 7) {
                Image(systemName: "tag.badge.plus")
                    .font(.system(size: 17, weight: .semibold))
                    .frame(width: 22, height: 22, alignment: .center)
                Text("新增标签")
                    .font(.title3.bold())
            }

            Text("请输入 namespace:tag；多个标签以逗号分隔。标签会提交至当前 EH 站点。")
                .font(.callout)
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 7) {
                Label("标签", systemImage: "number")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)

                TextField(
                    "例如 female:glasses, language:chinese",
                    text: $text,
                    axis: .vertical
                )
                .textFieldStyle(.plain)
                .lineLimit(2...3)
                .focused($isTextFocused)
                .onSubmit {
                    if canSubmit { onSubmit() }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(
                        isTextFocused
                            ? Color.accentColor.opacity(0.72)
                            : Color.secondary.opacity(0.2),
                        lineWidth: isTextFocused ? 1.5 : 1
                    )
            }
            .animation(.easeOut(duration: 0.16), value: isTextFocused)

            HStack(spacing: 10) {
                if isSubmitting {
                    ProgressView()
                        .controlSize(.small)
                    Text("正在提交…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button("取消", action: onCancel)
                    .buttonStyle(.bordered)
                    .keyboardShortcut(.cancelAction)
                    .disabled(isSubmitting)

                Button(action: onSubmit) {
                    if isSubmitting {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Text("提交")
                    }
                }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSubmit)
            }
        }
        .padding(18)
        #if os(macOS)
        .frame(minWidth: 420, idealWidth: 480)
        #else
        .frame(maxWidth: 520)
        #endif
        .adaptiveDismissalConfirmation("放弃未提交的标签？", shouldPresent: canSubmit) {
            Button("放弃", role: .destructive, action: onCancel)
            Button("继续编辑", role: .cancel) {}
        }
    }
}

// MARK: - RatingSheet

struct RatingSheet: View {
    let currentRating: Float
    let onRate: (Float) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selectedRating: Float = 2.5

    var body: some View {
        VStack(spacing: 20) {
            Text("评分")
                .font(.headline)

            HStack(spacing: 8) {
                ForEach(0..<5) { i in
                    Image(systemName: starIcon(index: i))
                        .font(.title)
                        .foregroundStyle(.orange)
                        .onTapGesture {
                            selectedRating = Float(i) + 1.0
                            Haptics.select()
                        }
                }
            }

            Text(String(format: "%.1f", selectedRating))
                .font(.title2.bold())
                .monospacedDigit()

            HStack(spacing: 16) {
                Button("取消") {
                    dismiss()
                }
                .buttonStyle(.bordered)

                Button("确定") {
                    Haptics.success()
                    onRate(selectedRating)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding()
        .onAppear {
            selectedRating = max(0.5, currentRating)
        }
    }

    private func starIcon(index: Int) -> String {
        let fill = selectedRating - Float(index)
        if fill >= 1.0 { return "star.fill" }
        if fill >= 0.5 { return "star.leadinghalf.filled" }
        return "star"
    }
}

// MARK: - 精灵图预览视图

nonisolated final class SpriteCGImageBox: @unchecked Sendable {
    let image: CGImage

    init(_ image: CGImage) {
        self.image = image
    }
}

/// 所有预览格子共享同一个精灵图请求。下载、解码和裁剪均不占用 MainActor，
/// 避免“查看全部”同时创建几十个格子时阻塞 AppKit 布局。
actor SpritePreviewPipeline {
    static let shared = SpritePreviewPipeline()

    private let sheetCache = NSCache<NSURL, SpriteCGImageBox>()
    private let cropCache = NSCache<NSString, SpriteCGImageBox>()
    private var inFlightSheets: [URL: Task<SpriteCGImageBox?, Never>] = [:]

    init() {
        sheetCache.countLimit = 24
        cropCache.countLimit = 600
        cropCache.totalCostLimit = 80 * 1024 * 1024
    }

    func croppedImage(
        for preview: NormalPreview,
        referer: String
    ) async -> SpriteCGImageBox? {
        guard let url = URL(string: preview.imageUrl) else { return nil }
        let key = cropKey(for: preview)
        if let cached = cropCache.object(forKey: key) {
            return cached
        }
        guard let sheet = await sheet(for: url, referer: referer) else { return nil }

        let requestedRect = CGRect(
            x: preview.offsetX,
            y: preview.offsetY,
            width: preview.clipWidth,
            height: preview.clipHeight
        ).integral
        let imageBounds = CGRect(
            x: 0,
            y: 0,
            width: sheet.image.width,
            height: sheet.image.height
        )
        let cropRect = requestedRect.intersection(imageBounds)
        guard !cropRect.isNull, cropRect.width > 0, cropRect.height > 0 else {
            return nil
        }

        let cropped = await Task.detached(priority: .utility) {
            sheet.image.cropping(to: cropRect).map(SpriteCGImageBox.init)
        }.value
        if let cropped {
            cropCache.setObject(
                cropped,
                forKey: key,
                cost: cropped.image.bytesPerRow * cropped.image.height
            )
        }
        return cropped
    }

    private func sheet(for url: URL, referer: String) async -> SpriteCGImageBox? {
        if let cached = sheetCache.object(forKey: url as NSURL) {
            return cached
        }
        if let task = inFlightSheets[url] {
            return await task.value
        }

        let task = Task(priority: .utility) {
            await Self.loadSheet(url: url, referer: referer)
        }
        inFlightSheets[url] = task
        let result = await task.value
        inFlightSheets[url] = nil
        if let result {
            sheetCache.setObject(result, forKey: url as NSURL)
        }
        return result
    }

    private static func loadSheet(url: URL, referer: String) async -> SpriteCGImageBox? {
        var request = URLRequest(url: url, cachePolicy: .useProtocolCachePolicy)
        request.timeoutInterval = 30
        request.setValue(EhRequestBuilder.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(referer, forHTTPHeaderField: "Referer")

        if let cached = URLCache.shared.cachedResponse(for: request),
           let decoded = await decode(cached.data) {
            return decoded
        }

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode) else {
                return nil
            }
            guard let decoded = await decode(data) else { return nil }
            URLCache.shared.storeCachedResponse(
                CachedURLResponse(response: response, data: data),
                for: request
            )
            return decoded
        } catch {
            return nil
        }
    }

    private static func decode(_ data: Data) async -> SpriteCGImageBox? {
        await Task.detached(priority: .utility) {
            let options = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let source = CGImageSourceCreateWithData(data as CFData, options),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, [
                    kCGImageSourceShouldCacheImmediately: true
                  ] as CFDictionary) else {
                return nil
            }
            return SpriteCGImageBox(image)
        }.value
    }

    private func cropKey(for preview: NormalPreview) -> NSString {
        "\(preview.imageUrl)|\(preview.offsetX),\(preview.offsetY),\(preview.clipWidth),\(preview.clipHeight)" as NSString
    }
}

struct SpritePreviewView: View {
    let preview: NormalPreview
    var contentMode: ContentMode = .fill
    @State private var croppedImage: CGImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let croppedImage {
                Image(decorative: croppedImage, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
            } else {
                Color(.tertiarySystemFill)
                    .overlay {
                        if failed {
                            Image(systemName: "exclamationmark.triangle")
                                .foregroundStyle(.secondary)
                        } else {
                            ProgressView().controlSize(.small)
                        }
                    }
            }
        }
        .task(id: SpriteLoadID(preview: preview)) {
            let referer = GalleryActionService.siteBaseURL
            guard let result = await SpritePreviewPipeline.shared.croppedImage(
                for: preview,
                referer: referer
            ),
                  !Task.isCancelled else {
                if !Task.isCancelled { failed = true }
                return
            }
            croppedImage = result.image
            failed = false
        }
    }

    private struct SpriteLoadID: Hashable {
        let url: String
        let offsetX: Int
        let offsetY: Int
        let width: Int
        let height: Int

        init(preview: NormalPreview) {
            url = preview.imageUrl
            offsetX = preview.offsetX
            offsetY = preview.offsetY
            width = preview.clipWidth
            height = preview.clipHeight
        }
    }
}

// MARK: - FavoriteSlotPicker (对齐 Android FavoritesActivity 收藏夹选择器)

struct FavoriteSlotPicker: View {
    let onSelect: (Int) -> Void
    let onCancel: () -> Void
    /// 是否显示本地收藏选项 (对齐 Android: slot -1 = 本地收藏)
    var showLocalOption: Bool = true

    var body: some View {
        NavigationStack {
            List {
                // 本地收藏 (对齐 Android FAV_CAT_LOCAL = -1)
                if showLocalOption {
                    Button {
                        onSelect(-1)
                    } label: {
                        HStack {
                            Image(systemName: "internaldrive")
                                .foregroundStyle(.secondary)
                            Text("本地收藏")
                                .foregroundStyle(.primary)
                            Spacer()
                        }
                    }
                }

                // 云端收藏 0-9 (对齐 Android favCatArray)
                ForEach(0..<10) { slot in
                    Button {
                        onSelect(slot)
                    } label: {
                        HStack {
                            Image(systemName: "heart.fill")
                                .foregroundStyle(favSlotColor(slot))
                            Text(AppSettings.shared.favCatName(slot))
                                .foregroundStyle(.primary)
                            Spacer()
                            let count = AppSettings.shared.favCount(slot)
                            if count > 0 {
                                Text("\(count)")
                                    .foregroundStyle(.secondary)
                                    .font(.subheadline)
                            }
                        }
                    }
                }
            }
            .navigationTitle("选择收藏夹")
            .centeredSecondaryNavigationTitle()
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { onCancel() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, idealWidth: 480, minHeight: 420, idealHeight: 520)
        #endif
    }

    static func favSlotColor(_ slot: Int) -> Color {
        let colors: [Color] = [.red, .orange, .yellow, .green, .cyan, .blue, .purple, .pink, .brown, .gray]
        return slot >= 0 && slot < colors.count ? colors[slot] : .secondary
    }

    private func favSlotColor(_ slot: Int) -> Color {
        Self.favSlotColor(slot)
    }
}
