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

    struct Cache {
        var width: CGFloat = -1
        var items: [(offset: CGPoint, size: CGSize)] = []
        var size: CGSize = .zero
    }

    func makeCache(subviews: Subviews) -> Cache {
        Cache()
    }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        cache.width = -1
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        let width = max(proposal.width ?? 300, 1)
        ensureLayout(in: width, subviews: subviews, cache: &cache)
        return cache.size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        let width = max(bounds.width, 1)
        ensureLayout(in: width, subviews: subviews, cache: &cache)
        for (index, item) in cache.items.enumerated() where index < subviews.count {
            subviews[index].place(
                at: CGPoint(x: bounds.minX + item.offset.x, y: bounds.minY + item.offset.y),
                proposal: ProposedViewSize(width: item.size.width, height: item.size.height)
            )
        }
    }

    private func ensureLayout(in width: CGFloat, subviews: Subviews, cache: inout Cache) {
        if abs(cache.width - width) < 0.5, cache.items.count == subviews.count {
            return
        }
        let subviewProposal = ProposedViewSize(width: width, height: nil)
        var items: [(offset: CGPoint, size: CGSize)] = []
        items.reserveCapacity(subviews.count)
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var maxWidth: CGFloat = 0

        for subview in subviews {
            let measured = subview.sizeThatFits(subviewProposal)
            let clampedSize = CGSize(width: min(measured.width, width), height: measured.height)
            if x + clampedSize.width > width, x > 0 {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            items.append((CGPoint(x: x, y: y), clampedSize))
            rowHeight = max(rowHeight, clampedSize.height)
            maxWidth = max(maxWidth, x + clampedSize.width)
            x += clampedSize.width + spacing
        }

        cache.width = width
        cache.items = items
        cache.size = CGSize(width: min(maxWidth, width), height: y + rowHeight)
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
        NavigationStack {
            Form {
                Section {
                    TextField(
                        "例如 female:glasses, language:chinese",
                        text: $text,
                        axis: .vertical
                    )
                    .lineLimit(2...4)
                    .focused($isTextFocused)
                    .onSubmit {
                        if canSubmit { onSubmit() }
                    }
                } header: {
                    Label("标签", systemImage: "number")
                } footer: {
                    Text("请输入 namespace:tag；多个标签以逗号分隔。标签会提交至当前 EH 站点。")
                }

                if isSubmitting {
                    Section {
                        HStack(spacing: 10) {
                            ProgressView()
                                .controlSize(.small)
                            Text("正在提交…")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            #if os(macOS)
            .formStyle(.grouped)
            #endif
            .navigationTitle("新增标签")
            .centeredSecondaryNavigationTitle()
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", action: onCancel)
                        .disabled(isSubmitting)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("提交", action: onSubmit)
                        .adaptiveGlassButton(prominent: true)
                        .disabled(!canSubmit)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, idealWidth: 480, minHeight: 240, idealHeight: 280)
        #else
        .presentationDetents([.medium])
        .presentationDragIndicator(.visible)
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
        NavigationStack {
            VStack(spacing: 22) {
                VStack(spacing: 10) {
                    starBar
                        .frame(height: 48)
                        .padding(.horizontal, 12)

                    Text(String(format: "%.1f / 5.0", selectedRating))
                        .font(.title2.bold().monospacedDigit())
                        .foregroundStyle(.primary)
                }

                Slider(
                    value: Binding(
                        get: { Double(selectedRating) },
                        set: { newValue in
                            let snapped = Float((newValue * 2).rounded() / 2)
                            if snapped != selectedRating {
                                selectedRating = snapped
                                Haptics.select()
                            }
                        }
                    ),
                    in: 0.5...5.0,
                    step: 0.5
                )
                .tint(.orange)
                .padding(.horizontal, 24)
                .accessibilityLabel("画廊评分")
                .accessibilityValue(String(format: "%.1f 星", selectedRating))

                Text("点击星星左/右半边、左右滑动或拖动滑块可精确选择半星评分。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }
            .padding(.vertical, 20)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("评分")
            .centeredSecondaryNavigationTitle()
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("确定") {
                        Haptics.success()
                        onRate(selectedRating)
                        dismiss()
                    }
                    .adaptiveGlassButton(prominent: true)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 360, idealWidth: 400, minHeight: 240, idealHeight: 260)
        #else
        .presentationDetents([.height(290), .medium])
        .presentationDragIndicator(.visible)
        #endif
        .onAppear {
            let clamped = min(max(currentRating, 0.5), 5.0)
            selectedRating = (clamped * 2).rounded() / 2
        }
    }

    private var starBar: some View {
        GeometryReader { proxy in
            HStack(spacing: 8) {
                ForEach(0..<5, id: \.self) { i in
                    Image(systemName: starIcon(index: i))
                        .font(.largeTitle)
                        .foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let width = max(proxy.size.width, 1)
                        let ratio = min(max(value.location.x / width, 0), 1)
                        let halfSteps = max(1, min(10, Int((ratio * 10).rounded(.up))))
                        let nextRating = Float(halfSteps) * 0.5
                        if nextRating != selectedRating {
                            selectedRating = nextRating
                            Haptics.select()
                        }
                    }
            )
        }
        .frame(maxWidth: 260)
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

    #if os(macOS)
    @State private var selectedSlot: Int?
    #endif

    private var defaultSlot: Int {
        AppSettings.shared.defaultFavSlot
    }

    var body: some View {
        NavigationStack {
            #if os(macOS)
            List(selection: $selectedSlot) {
                if showLocalOption {
                    Section("本地") {
                        slotRowLabel(
                            title: AppLocalization.localized("本地收藏"),
                            systemImage: "internaldrive",
                            iconColor: .secondary,
                            count: 0,
                            isDefault: defaultSlot == -1
                        )
                        .tag(-1)
                    }
                }

                Section {
                    ForEach(0..<10, id: \.self) { slot in
                        slotRowLabel(
                            title: AppSettings.shared.favCatName(slot),
                            systemImage: "heart.fill",
                            iconColor: favSlotColor(slot),
                            count: AppSettings.shared.favCount(slot),
                            isDefault: defaultSlot == slot
                        )
                        .tag(slot)
                    }
                } header: {
                    Text("云端收藏夹")
                } footer: {
                    Text("长按画廊收藏按钮可随时打开此菜单；可在设置中指定默认收藏夹。")
                }
            }
            .listStyle(.inset)
            .onChange(of: selectedSlot) { _, newValue in
                guard let slot = newValue else { return }
                onSelect(slot)
            }
            .navigationTitle("选择收藏夹")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", role: .cancel, action: onCancel)
                        .keyboardShortcut(.cancelAction)
                }
            }
            #else
            List {
                if showLocalOption {
                    Section("本地") {
                        Button {
                            onSelect(-1)
                        } label: {
                            slotRowLabel(
                                title: AppLocalization.localized("本地收藏"),
                                systemImage: "internaldrive",
                                iconColor: .secondary,
                                count: 0,
                                isDefault: defaultSlot == -1
                            )
                        }
                        .tint(.primary)
                    }
                }

                Section {
                    ForEach(0..<10, id: \.self) { slot in
                        Button {
                            onSelect(slot)
                        } label: {
                            slotRowLabel(
                                title: AppSettings.shared.favCatName(slot),
                                systemImage: "heart.fill",
                                iconColor: favSlotColor(slot),
                                count: AppSettings.shared.favCount(slot),
                                isDefault: defaultSlot == slot
                            )
                        }
                        .tint(.primary)
                    }
                } header: {
                    Text("云端收藏夹")
                } footer: {
                    Text("长按画廊收藏按钮可随时打开此菜单；可在设置中指定默认收藏夹。")
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("选择收藏夹")
            .centeredSecondaryNavigationTitle()
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", role: .cancel, action: onCancel)
                }
            }
            #endif
        }
        #if os(macOS)
        .frame(minWidth: 360, idealWidth: 420, minHeight: 420, idealHeight: 500)
        #else
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        #endif
    }

    private func slotRowLabel(
        title: String,
        systemImage: String,
        iconColor: Color,
        count: Int,
        isDefault: Bool
    ) -> some View {
        LabeledContent {
            HStack(spacing: 6) {
                if isDefault {
                    Text("默认")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.quaternary, in: Capsule())
                }
                if count > 0 {
                    Text(count.formatted())
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        } label: {
            Label {
                Text(title)
                    .foregroundStyle(.primary)
            } icon: {
                Image(systemName: systemImage)
                    .foregroundStyle(iconColor)
            }
        }
    }

    static func favSlotColor(_ slot: Int) -> Color {
        let colors: [Color] = [.red, .orange, .yellow, .green, .cyan, .blue, .purple, .pink, .brown, .gray]
        return slot >= 0 && slot < colors.count ? colors[slot] : .secondary
    }

    private func favSlotColor(_ slot: Int) -> Color {
        Self.favSlotColor(slot)
    }
}
