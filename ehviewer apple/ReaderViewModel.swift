//
//  ReaderViewModel.swift
//  ehviewer apple
//
//  阅读器 ViewModel — 管理页面加载、自适应双页排版、模糊缩略图占位、预加载策略与网络优化
//

import SwiftUI
import EhModels
import EhSpider
import EhSettings
import EhDownload
import EhAPI
import EhParser
import CoreImage
import Network

#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif
import ImageIO

// MARK: - Reading Direction

enum ReadingDirection: Int, CaseIterable {
    case leftToRight = 0
    case rightToLeft = 1
    case topToBottom = 2

    var label: String {
        switch self {
        case .leftToRight: return AppLocalization.localized("从左到右")
        case .rightToLeft: return AppLocalization.localized("从右到左")
        case .topToBottom: return AppLocalization.localized("从上到下")
        }
    }

    var icon: String {
        switch self {
        case .leftToRight: return "arrow.right"
        case .rightToLeft: return "arrow.left"
        case .topToBottom: return "arrow.down"
        }
    }
}

enum ReaderPageDisplayMode: Int, CaseIterable {
    case single = 0
    case double = 1

    var label: String {
        switch self {
        case .single: return AppLocalization.localized("单页")
        case .double: return AppLocalization.localized("双页")
        }
    }
}

// MARK: - Scale Mode

enum ScaleMode: Int, CaseIterable {
    case origin = 0
    case fitWidth = 1
    case fitHeight = 2
    case fit = 3
    case fixed = 4

    var label: String {
        switch self {
        case .origin: return AppLocalization.localized("原始大小")
        case .fitWidth: return AppLocalization.localized("适应宽度")
        case .fitHeight: return AppLocalization.localized("适应高度")
        case .fit: return AppLocalization.localized("适应屏幕")
        case .fixed: return AppLocalization.localized("固定缩放")
        }
    }
}

// MARK: - Start Position

enum StartPosition: Int, CaseIterable {
    case topLeft = 0
    case topRight = 1
    case bottomLeft = 2
    case bottomRight = 3
    case center = 4

    var label: String {
        switch self {
        case .topLeft: return AppLocalization.localized("左上")
        case .topRight: return AppLocalization.localized("右上")
        case .bottomLeft: return AppLocalization.localized("左下")
        case .bottomRight: return AppLocalization.localized("右下")
        case .center: return AppLocalization.localized("居中")
        }
    }
}

// MARK: - Page Spread (自适应双页模式数据模型)

enum SpreadLayout: Int, Equatable, Hashable, Sendable {
    /// 左右并排（宽屏/横屏下两张竖图）
    case horizontal = 0
    /// 上下排列（竖屏或窄于 2:3 窗口下两张宽图）
    case vertical = 1
}

/// 一个"展页"— 单页、左右双页或上下双页
struct PageSpread: Identifiable, Equatable {
    let id: Int
    let primaryPage: Int
    let secondaryPage: Int?
    let layout: SpreadLayout

    init(id: Int, primaryPage: Int, secondaryPage: Int?, layout: SpreadLayout = .horizontal) {
        self.id = id
        self.primaryPage = primaryPage
        self.secondaryPage = secondaryPage
        self.layout = layout
    }

    var pages: [Int] {
        if let s = secondaryPage { return [primaryPage, s] } else { return [primaryPage] }
    }

    var isSingle: Bool { secondaryPage == nil }
}

/// 生成稳定、有界且按距离排序的预取计划。当前页由前台加载，不会再次
/// 出现在计划中；较近的后一页和前一页优先于更远页面。
enum ReaderPrefetchPlanner {
    static func pages(
        around currentPage: Int,
        totalPages: Int,
        ahead: Int,
        behind: Int = 1
    ) -> [Int] {
        guard totalPages > 0, currentPage >= 0, currentPage < totalPages else { return [] }
        let forwardCount = max(0, ahead)
        let backwardCount = max(0, behind)
        let maxDistance = max(forwardCount, backwardCount)
        guard maxDistance > 0 else { return [] }

        var result: [Int] = []
        result.reserveCapacity(forwardCount + backwardCount)
        for distance in 1...maxDistance {
            let next = currentPage + distance
            if distance <= forwardCount, next < totalPages {
                result.append(next)
            }
            let previous = currentPage - distance
            if distance <= backwardCount, previous >= 0 {
                result.append(previous)
            }
        }
        return result
    }

    static func retainedPages(
        around currentPage: Int,
        totalPages: Int,
        radius: Int
    ) -> Set<Int> {
        guard totalPages > 0, currentPage >= 0, currentPage < totalPages else { return [] }
        let distance = max(0, radius)
        let lowerBound = max(0, currentPage - distance)
        let upperBound = min(totalPages - 1, currentPage + distance)
        return Set(lowerBound...upperBound)
    }
}

private struct SpreadImageCacheKey: Hashable {
    let spreadID: Int
    let direction: Int
    let layout: SpreadLayout
}

// MARK: - ReaderViewModel

@MainActor
@Observable
class ReaderViewModel {

    // MARK: - Page State

    var currentPage: Int = 0
    var totalPages: Int = 0
    var gid: Int64 = 0
    var token: String = ""
    var isDownloaded: Bool = false
    var lazyCurrentPage: Int? = 0
    var verticalScrollPage: Int? = 0

    // MARK: - Double Page & Adaptive Layout

    /// 是否启用双页模式（含横屏左右双页与竖屏/窄窗宽图上下双页）
    var isDoublePageEnabled: Bool = false
    /// 双页策略：true = 自适应双页（宽图竖屏/窄窗上下排列、横屏单页），false = 传统并排双页
    var adaptiveDoublePage: Bool = true
    /// 双页模式下是否让封面（第 1 页）独占一个跨页，默认开启。
    var firstPageStandalone: Bool = true
    /// 当前阅读视口尺寸（用于判断横/竖屏与 2:3 窄窗阈值）
    var viewportSize: CGSize = .zero
    /// 已知页面宽高比（width / height），来源于预览图尺寸或已解码图片
    var pageAspectRatios: [Int: CGFloat] = [:]
    /// 页面展页列表
    var spreads: [PageSpread] = []
    /// 当前展页索引
    var currentSpreadIndex: Int? = 0

    /// 宽大于高图片的判定阈值（略大于 1.0 避免近正方形图被误判）
    static let landscapeAspectRatioThreshold: CGFloat = 1.05
    /// 窄窗判定阈值：宽高比小于 2:3
    static let narrowWindowAspectRatioThreshold: CGFloat = 2.0 / 3.0

    /// 当前是否处于装置竖直（iOS/iPadOS 竖屏）或窗口窄于 2:3
    var isNarrowOrPortraitViewport: Bool {
        guard viewportSize.width > 0, viewportSize.height > 0 else { return false }
        let ratio = viewportSize.width / viewportSize.height
        #if os(iOS)
        return viewportSize.height > viewportSize.width || ratio < Self.narrowWindowAspectRatioThreshold
        #else
        return ratio < Self.narrowWindowAspectRatioThreshold
        #endif
    }

    /// 当前是否处于适合左右双页的水平/宽屏视口
    var isWideHorizontalViewport: Bool {
        guard viewportSize.width >= 660 else { return false }
        guard viewportSize.height > 0 else { return true }
        #if os(macOS)
        return (viewportSize.width / viewportSize.height) >= Self.narrowWindowAspectRatioThreshold
        #else
        return viewportSize.width >= viewportSize.height * 0.85
        #endif
    }

    func knownAspectRatio(for page: Int) -> CGFloat? {
        if let ratio = pageAspectRatios[page], ratio > 0 {
            return ratio
        }
        if let loaded = image(at: page), loaded.size.height > 0 {
            return loaded.size.width / loaded.size.height
        }
        if let thumb = previewThumbnails[page], thumb.size.height > 0 {
            return thumb.size.width / thumb.size.height
        }
        return nil
    }

    func isLandscapePage(_ page: Int) -> Bool {
        guard let ratio = knownAspectRatio(for: page) else { return false }
        return ratio > Self.landscapeAspectRatioThreshold
    }

    // MARK: - Image Loading

    var imageURLs: [Int: String] = [:]
    var originalImageURLs: [Int: String] = [:]
    var pagesUsingOriginalImage: Set<Int> = []
    /// 已解码的图片 (Observable 层，触发 SwiftUI 刷新)
    var cachedImages: [Int: PlatformImage] = [:]
    /// 已缓存的预览缩略图（用于加载时的模糊背景）
    var previewThumbnails: [Int: PlatformImage] = [:]
    var errorPages: Set<Int> = []
    var errorMessages: [Int: String] = [:]
    var retryingPages: [Int: Int] = [:]
    var downloadProgress: [Int: Double] = [:]
    var retryGeneration: [Int: Int] = [:]

    // MARK: - Visual

    var dominantColors: [Int: Color] = [:]
    private var previewSeededDominantPages: Set<Int> = []
    private var fullColorPagesInFlight: Set<Int> = []
    private var spreadImageCache: [SpreadImageCacheKey: PlatformImage] = [:]
    private var spreadThumbnailCache: [SpreadImageCacheKey: PlatformImage] = [:]
    private var previewSet: PreviewSet?
    private var thumbnailLookupInFlight: Set<Int> = []

    // MARK: - Private (Networking & Coalescing)

    private var pTokens: [Int: String] = [:]
    private var showKey: String?
    private var skipHathKeys: [Int: String] = [:]
    private var inFlightPageTasks: [Int: Task<Void, Never>] = [:]
    private var inFlightDetailPages: [Int: Task<Void, Error>] = [:]
    private var galleryGeneration = UUID()
    private var downloadDir: URL?
    private var imageLoadTasks: [Int: InFlightImageLoad] = [:]
    private var prefetchTask: Task<Void, Never>?
    private var lastPrefetchPage: Int?
    private var prefetchDirection = 1
    private let networkMonitor = NWPathMonitor()
    private var networkIsExpensive = false
    private var networkIsConstrained = false
    #if os(iOS)
    @ObservationIgnored
    nonisolated(unsafe) private var memoryWarningObserver: NSObjectProtocol?
    #endif
    #if os(macOS)
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    #endif

    private struct InFlightImageLoad {
        let id: UUID
        let task: Task<ImageLoadOutcome, Never>
    }

    private enum ImageLoadOutcome: @unchecked Sendable {
        case image(PlatformImage)
        case invalidData
        case cancelled
        case failure(String)
    }

    init() {
        networkMonitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor [weak self] in
                self?.networkIsExpensive = path.isExpensive
                self?.networkIsConstrained = path.isConstrained
            }
        }
        networkMonitor.start(queue: DispatchQueue(label: "Reader.NetworkPath", qos: .utility))

        #if os(iOS)
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.handleMemoryPressure() }
        }
        #endif

        #if os(macOS)
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: .main
        )
        source.setEventHandler { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleMemoryPressure()
            }
        }
        source.resume()
        memoryPressureSource = source
        #endif
    }

    deinit {
        networkMonitor.cancel()
        #if os(iOS)
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
        }
        #endif
    }

    private func cacheKey(for page: Int) -> NSString {
        let source = pagesUsingOriginalImage.contains(page) ? "original" : (isDownloaded ? "local" : "scaled")
        return "\(gid):\(page):\(source)" as NSString
    }

    func image(at page: Int) -> PlatformImage? {
        cachedImages[page] ?? Self.imageCache.object(forKey: cacheKey(for: page))
    }

    private static let maxDecodePixelSize: CGFloat = {
        #if os(iOS)
        let screenMax: CGFloat
        if let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene }).first {
            let screen = scene.screen
            screenMax = max(screen.bounds.width, screen.bounds.height) * screen.scale
        } else {
            screenMax = 2868
        }
        #else
        let screenMax = max(NSScreen.main?.frame.width ?? 2560, NSScreen.main?.frame.height ?? 1440) * (NSScreen.main?.backingScaleFactor ?? 2)
        #endif
        return max(screenMax * 3, 4096)
    }()

    private static let imageCache: NSCache<NSString, PlatformImage> = {
        let cache = NSCache<NSString, PlatformImage>()
        let physicalMemory = ProcessInfo.processInfo.physicalMemory
        let memoryGB = Double(physicalMemory) / (1024 * 1024 * 1024)

        let cacheLimitMB: Int
        if memoryGB < 4 {
            cacheLimitMB = 80
        } else if memoryGB < 6 {
            cacheLimitMB = 150
        } else if memoryGB < 8 {
            cacheLimitMB = 250
        } else {
            cacheLimitMB = 400
        }

        cache.totalCostLimit = cacheLimitMB * 1024 * 1024
        cache.countLimit = min(40, cacheLimitMB / 5)
        return cache
    }()

    static func clearDecodedImageCache() {
        imageCache.removeAllObjects()
    }

    nonisolated private static func downsampledImage(
        data: Data,
        maxPixelSize: CGFloat
    ) -> PlatformImage? {
        let options: [CFString: Any] = [
            kCGImageSourceShouldCache: false
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, options as CFDictionary) else { return nil }

        if CGImageSourceGetCount(source) > 1,
           let animated = decodeAnimatedPlatformImage(
               data: data,
               source: source,
               requestedMaxPixelSize: min(maxPixelSize, 1_200),
               maximumFrames: 48,
               pixelBudget: 16_000_000
           ) {
            return animated
        }

        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let pixelWidth = properties[kCGImagePropertyPixelWidth] as? CGFloat,
              let pixelHeight = properties[kCGImagePropertyPixelHeight] as? CGFloat else {
            return PlatformImage(data: data)
        }

        let maxDimension = max(pixelWidth, pixelHeight)
        let targetMax = min(maxDimension, maxPixelSize)
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: targetMax,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary) else {
            return PlatformImage(data: data)
        }
        #if os(iOS)
        return UIImage(cgImage: cgImage)
        #else
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        #endif
    }

    nonisolated private static func decodedCost(of image: PlatformImage) -> Int {
        #if os(iOS)
        if let frames = image.images, !frames.isEmpty {
            return frames.reduce(into: 0) { cost, frame in
                if let cgImage = frame.cgImage {
                    cost += cgImage.bytesPerRow * cgImage.height
                }
            }
        }
        guard let cg = image.cgImage else { return 1024 * 1024 }
        return cg.bytesPerRow * cg.height
        #else
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return 1024 * 1024
        }
        return cg.bytesPerRow * cg.height
        #endif
    }

    /// 共享 URLSession：提高并发连接复用与合理超时
    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.httpCookieStorage = .shared
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 90
        config.waitsForConnectivity = true
        config.httpMaximumConnectionsPerHost = 8
        config.allowsExpensiveNetworkAccess = true
        config.allowsConstrainedNetworkAccess = true
        return URLSession(configuration: config)
    }()

    private static let pTokenUrlPattern = try! NSRegularExpression(
        pattern: #"/s/([0-9a-f]+)/(\d+)-(\d+)"#
    )

    private static let pagesPattern = try! NSRegularExpression(
        pattern: #"(\d+)\s*pages?"#, options: .caseInsensitive
    )

    // MARK: - Cached Blurred Thumbnail Support

    func configurePreviewSet(_ previewSet: PreviewSet?) {
        self.previewSet = previewSet
        guard let previewSet else { return }
        extractPTokens(from: previewSet)
        seedAspectRatios(from: previewSet)
    }

    private func seedAspectRatios(from previewSet: PreviewSet) {
        switch previewSet {
        case .normal(let items):
            for item in items where item.clipWidth > 0 && item.clipHeight > 0 {
                let ratio = CGFloat(item.clipWidth) / CGFloat(item.clipHeight)
                if pageAspectRatios[item.position] == nil {
                    pageAspectRatios[item.position] = ratio
                }
            }
        case .large(let items):
            for item in items {
                guard pageAspectRatios[item.position] == nil,
                      let url = URL(string: item.imageUrl),
                      let cached = ThumbnailMemoryCache.shared.get(url),
                      cached.size.height > 0 else { continue }
                pageAspectRatios[item.position] = cached.size.width / cached.size.height
            }
        }
    }

    private func previewDescriptor(for page: Int) -> (url: URL, crop: CGRect?)? {
        guard let previewSet else { return nil }
        switch previewSet {
        case .normal(let previews):
            guard let preview = previews.first(where: { $0.position == page }),
                  let url = URL(string: preview.imageUrl) else { return nil }
            let crop: CGRect? = preview.clipWidth > 0 && preview.clipHeight > 0
                ? CGRect(
                    x: preview.offsetX,
                    y: preview.offsetY,
                    width: preview.clipWidth,
                    height: preview.clipHeight
                )
                : nil
            return (url, crop)
        case .large(let previews):
            guard let preview = previews.first(where: { $0.position == page }),
                  let url = URL(string: preview.imageUrl) else { return nil }
            return (url, nil)
        }
    }

    /// 同步获取已存在的缓存缩略图（零网络请求）
    func cachedThumbnail(for page: Int) -> PlatformImage? {
        if let cached = previewThumbnails[page] {
            return cached
        }
        guard let descriptor = previewDescriptor(for: page),
              let memImage = ThumbnailMemoryCache.shared.get(descriptor.url) else {
            return nil
        }
        if let crop = descriptor.crop {
            guard let cg = Self.cgImage(from: memImage) else { return nil }
            let cropped = Self.croppedPreviewImage(cg, crop: crop)
            let img = Self.platformImage(from: cropped)
            previewThumbnails[page] = img
            if dominantColors[page] == nil {
                seedDominantColor(from: cropped, crop: nil, page: page)
            }
            return img
        }
        previewThumbnails[page] = memImage
        if dominantColors[page] == nil, let cg = Self.cgImage(from: memImage) {
            seedDominantColor(from: cg, crop: nil, page: page)
        }
        return memImage
    }

    /// 异步从本机 URLCache 磁盘缓存读取已存在的缩略图（绝不发起额外网络请求）
    func prepareCachedThumbnail(for page: Int) {
        guard previewThumbnails[page] == nil,
              !thumbnailLookupInFlight.contains(page),
              let descriptor = previewDescriptor(for: page) else { return }

        if cachedThumbnail(for: page) != nil { return }

        var request = URLRequest(url: descriptor.url, cachePolicy: .returnCacheDataDontLoad)
        request.setValue(GalleryActionService.siteBaseURL, forHTTPHeaderField: "Referer")
        guard let data = URLCache.shared.cachedResponse(for: request)?.data else { return }

        let crop = descriptor.crop
        let generation = galleryGeneration
        thumbnailLookupInFlight.insert(page)

        Task.detached(priority: .userInitiated) { [weak self] in
            let options = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let source = CGImageSourceCreateWithData(data as CFData, options),
                  let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                await self?.finishThumbnailLookup(page: page, generation: generation, image: nil)
                return
            }
            let finalCG = Self.croppedPreviewImage(cgImage, crop: crop)
            let image = Self.platformImage(from: finalCG)
            await self?.finishThumbnailLookup(page: page, generation: generation, image: image)
        }
    }

    private func finishThumbnailLookup(page: Int, generation: UUID, image: PlatformImage?) {
        thumbnailLookupInFlight.remove(page)
        guard generation == galleryGeneration, let image else { return }
        previewThumbnails[page] = image
        if image.size.height > 0, pageAspectRatios[page] == nil {
            recordPageAspectRatio(image.size.width / image.size.height, for: page)
        }
        if dominantColors[page] == nil, let cg = Self.cgImage(from: image) {
            seedDominantColor(from: cg, crop: nil, page: page)
        }
    }

    nonisolated private static func platformImage(from cgImage: CGImage) -> PlatformImage {
        #if os(iOS)
        UIImage(cgImage: cgImage)
        #else
        NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        #endif
    }

    // MARK: - Adaptive Double Page Logic

    private func recordPageAspectRatio(_ ratio: CGFloat, for page: Int) {
        guard ratio > 0 else { return }
        let wasLandscape = isLandscapePage(page)
        pageAspectRatios[page] = ratio
        let isNowLandscape = isLandscapePage(page)
        guard isDoublePageEnabled, wasLandscape != isNowLandscape else { return }
        let anchoredPage = currentPage
        computeSpreads()
        synchronizePagePosition(anchoredPage)
    }

    func updateLayout(screenWidth: CGFloat, screenHeight: CGFloat) {
        viewportSize = CGSize(width: screenWidth, height: screenHeight)
        let shouldDouble = isWideHorizontalViewport || isNarrowOrPortraitViewport
        let anchoredPage = currentPage
        isDoublePageEnabled = shouldDouble
        computeSpreads()
        synchronizePagePosition(anchoredPage)
    }

    func pageTurnTarget(forSpreadID id: Int?) -> Int? {
        guard let id, spreads.indices.contains(id) else { return nil }
        let spread = spreads[id]
        return spread.pages.contains(currentPage) ? nil : spread.primaryPage
    }

    /// 计算自适应展页：
    /// - 宽图（宽 > 高）：
    ///   - 装置竖直或窗口窄于 2:3 时：连续两张宽图上下排列（.vertical）以充分利用纵向空间；
    ///   - 装置水平 / 宽屏窗口时：单张宽图独占整页，避免被左右挤压；
    /// - 普通竖图：
    ///   - 水平 / 宽屏窗口时：两两左右并排（.horizontal）；
    ///   - 竖屏 / 窄窗时：单页展示。
    func computeSpreads() {
        guard totalPages > 0 else { spreads = []; return }

        spreadImageCache.removeAll(keepingCapacity: true)
        spreadThumbnailCache.removeAll(keepingCapacity: true)

        if !isDoublePageEnabled {
            spreads = (0..<totalPages).map {
                PageSpread(id: $0, primaryPage: $0, secondaryPage: nil, layout: .horizontal)
            }
            return
        }

        let narrowOrPortrait = isNarrowOrPortraitViewport
        let wideHorizontal = isWideHorizontalViewport

        var result: [PageSpread] = []
        var i = 0
        var spreadIdx = 0

        if firstPageStandalone {
            result.append(PageSpread(id: spreadIdx, primaryPage: 0, secondaryPage: nil, layout: .horizontal))
            i = 1
            spreadIdx += 1
        }

        while i < totalPages {
            if !adaptiveDoublePage {
                // 传统并排双页：宽屏下始终按顺序左右两两并排，不区分横竖图
                if wideHorizontal, i + 1 < totalPages {
                    result.append(PageSpread(id: spreadIdx, primaryPage: i, secondaryPage: i + 1, layout: .horizontal))
                    i += 2
                } else {
                    result.append(PageSpread(id: spreadIdx, primaryPage: i, secondaryPage: nil, layout: .horizontal))
                    i += 1
                }
                spreadIdx += 1
                continue
            }

            let currentIsLandscape = isLandscapePage(i)

            if narrowOrPortrait {
                // 竖屏或窗口窄于 2:3：两张宽图上下排列，其余单页显示
                if currentIsLandscape, i + 1 < totalPages, isLandscapePage(i + 1) {
                    result.append(PageSpread(id: spreadIdx, primaryPage: i, secondaryPage: i + 1, layout: .vertical))
                    i += 2
                } else {
                    result.append(PageSpread(id: spreadIdx, primaryPage: i, secondaryPage: nil, layout: .horizontal))
                    i += 1
                }
            } else if wideHorizontal {
                // 水平/宽屏：宽图独占单页，两张非宽图左右并排
                if currentIsLandscape {
                    result.append(PageSpread(id: spreadIdx, primaryPage: i, secondaryPage: nil, layout: .horizontal))
                    i += 1
                } else if i + 1 < totalPages, !isLandscapePage(i + 1) {
                    result.append(PageSpread(id: spreadIdx, primaryPage: i, secondaryPage: i + 1, layout: .horizontal))
                    i += 2
                } else {
                    result.append(PageSpread(id: spreadIdx, primaryPage: i, secondaryPage: nil, layout: .horizontal))
                    i += 1
                }
            } else {
                result.append(PageSpread(id: spreadIdx, primaryPage: i, secondaryPage: nil, layout: .horizontal))
                i += 1
            }
            spreadIdx += 1
        }

        spreads = result
    }

    func syncSpreadIndex() {
        currentSpreadIndex = spreadIndex(for: currentPage)
    }

    func synchronizePagePosition(_ page: Int) {
        let target = min(max(0, page), max(0, totalPages - 1))
        currentPage = target
        lazyCurrentPage = target
        verticalScrollPage = target
        currentSpreadIndex = spreadIndex(for: target)
    }

    func spreadIndex(for page: Int) -> Int {
        spreads.firstIndex(where: { $0.pages.contains(page) }) ?? 0
    }

    func pageForSpread(_ idx: Int) -> Int {
        guard idx >= 0 && idx < spreads.count else { return 0 }
        return spreads[idx].primaryPage
    }

    // MARK: - Composite Image (横向/纵向双页合成)

    func spreadImage(at index: Int, direction: ReadingDirection) -> PlatformImage? {
        guard index >= 0 && index < spreads.count else { return nil }
        let spread = spreads[index]

        guard let secPage = spread.secondaryPage else {
            return image(at: spread.primaryPage)
        }
        // 双页展页仅在两张正图均已就绪且完成合成时才返回合成图，
        // 避免单侧正图先加载完成时顶替掉整个双页分栏与另一侧的模糊预览图。
        guard image(at: spread.primaryPage) != nil,
              image(at: secPage) != nil else {
            return nil
        }

        let key = SpreadImageCacheKey(spreadID: spread.id, direction: direction.rawValue, layout: spread.layout)
        return spreadImageCache[key]
    }

    /// 为双页展页生成等高/等宽对齐的缩略图合成预览（供 macOS 翻页滑动层在正图未就绪时同时展示两页模糊图）。
    func spreadThumbnailImage(at index: Int, direction: ReadingDirection) -> PlatformImage? {
        guard index >= 0 && index < spreads.count else { return nil }
        let spread = spreads[index]
        guard let secPage = spread.secondaryPage else {
            return cachedThumbnail(for: spread.primaryPage)
        }

        let key = SpreadImageCacheKey(spreadID: spread.id, direction: direction.rawValue, layout: spread.layout)
        if let cached = spreadThumbnailCache[key] {
            return cached
        }

        let primaryThumb = cachedThumbnail(for: spread.primaryPage) ?? image(at: spread.primaryPage)
        let secondaryThumb = cachedThumbnail(for: secPage) ?? image(at: secPage)

        guard let pImg = primaryThumb, let sImg = secondaryThumb else {
            return primaryThumb ?? secondaryThumb
        }

        let (first, second): (PlatformImage, PlatformImage)
        if spread.layout == .vertical {
            first = pImg
            second = sImg
        } else if direction == .rightToLeft {
            first = sImg
            second = pImg
        } else {
            first = pImg
            second = sImg
        }

        guard let firstCG = Self.cgImage(from: first),
              let secondCG = Self.cgImage(from: second) else {
            return primaryThumb ?? secondaryThumb
        }

        let compositedCG: CGImage?
        switch spread.layout {
        case .horizontal:
            compositedCG = Self.compositeHorizontalCGImages(left: firstCG, right: secondCG, maxDimension: 1024)
        case .vertical:
            compositedCG = Self.compositeVerticalCGImages(top: firstCG, bottom: secondCG, maxDimension: 1024)
        }
        guard let compositedCG else { return primaryThumb ?? secondaryThumb }
        let result = Self.platformImage(from: compositedCG)
        spreadThumbnailCache[key] = result
        return result
    }

    func prepareSpreadImage(at index: Int, direction: ReadingDirection) async {
        guard index >= 0 && index < spreads.count else { return }
        let spread = spreads[index]
        guard let secondaryPage = spread.secondaryPage,
              let primary = image(at: spread.primaryPage),
              let secondary = image(at: secondaryPage) else { return }

        let key = SpreadImageCacheKey(spreadID: spread.id, direction: direction.rawValue, layout: spread.layout)
        guard spreadImageCache[key] == nil else { return }

        let (first, second): (PlatformImage, PlatformImage)
        if spread.layout == .vertical {
            // 上下排列：主图在上，副图在下
            first = primary
            second = secondary
        } else if direction == .rightToLeft {
            first = secondary
            second = primary
        } else {
            first = primary
            second = secondary
        }

        #if os(iOS)
        guard let firstCG = (first.images?.first ?? first).cgImage,
              let secondCG = (second.images?.first ?? second).cgImage else { return }
        #else
        guard let firstCG = first.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let secondCG = second.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        #endif

        let maxDimension = Self.maxDecodePixelSize
        let layout = spread.layout
        let compositedCG = await Task.detached(priority: .userInitiated) {
            switch layout {
            case .horizontal:
                return Self.compositeHorizontalCGImages(left: firstCG, right: secondCG, maxDimension: maxDimension)
            case .vertical:
                return Self.compositeVerticalCGImages(top: firstCG, bottom: secondCG, maxDimension: maxDimension)
            }
        }.value
        guard let compositedCG else { return }

        spreadImageCache[key] = Self.platformImage(from: compositedCG)
    }

    /// 横向双页合成：将两张图等高归一化后左右拼接，避免原始像素分辨率不同导致一页大一页小。
    nonisolated private static func compositeHorizontalCGImages(
        left: CGImage,
        right: CGImage,
        maxDimension: CGFloat
    ) -> CGImage? {
        let targetH = CGFloat(max(left.height, right.height))
        let leftScaleToH = targetH / max(1, CGFloat(left.height))
        let rightScaleToH = targetH / max(1, CGFloat(right.height))

        var leftW = CGFloat(left.width) * leftScaleToH
        var rightW = CGFloat(right.width) * rightScaleToH
        var totalW = leftW + rightW
        var finalH = targetH

        let sourceMaxDimension = max(totalW, finalH)
        let scale: CGFloat = sourceMaxDimension > maxDimension
            ? maxDimension / sourceMaxDimension
            : 1.0

        if scale < 1.0 {
            leftW *= scale
            rightW *= scale
            totalW *= scale
            finalH *= scale
        }

        let outputWidth = max(1, Int(totalW.rounded(.up)))
        let outputHeight = max(1, Int(finalH.rounded(.up)))
        guard let context = CGContext(
            data: nil,
            width: outputWidth,
            height: outputHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        context.interpolationQuality = .high
        context.draw(left, in: CGRect(x: 0, y: 0, width: leftW, height: finalH))
        context.draw(right, in: CGRect(x: leftW, y: 0, width: rightW, height: finalH))
        return context.makeImage()
    }

    /// 纵向双页合成：将两张宽图等宽对齐后上下排列（CoreGraphics 原点在左下角，因此 top 绘制在上方 y = bottomH）。
    nonisolated private static func compositeVerticalCGImages(
        top: CGImage,
        bottom: CGImage,
        maxDimension: CGFloat
    ) -> CGImage? {
        let targetW = CGFloat(max(top.width, bottom.width))
        let topScaleToW = targetW / max(1, CGFloat(top.width))
        let bottomScaleToW = targetW / max(1, CGFloat(bottom.width))

        var topH = CGFloat(top.height) * topScaleToW
        var bottomH = CGFloat(bottom.height) * bottomScaleToW
        var totalH = topH + bottomH
        var finalW = targetW

        let sourceMaxDimension = max(finalW, totalH)
        let scale: CGFloat = sourceMaxDimension > maxDimension
            ? maxDimension / sourceMaxDimension
            : 1.0

        if scale < 1.0 {
            finalW *= scale
            topH *= scale
            bottomH *= scale
            totalH *= scale
        }

        let outputWidth = max(1, Int(finalW.rounded(.up)))
        let outputHeight = max(1, Int(totalH.rounded(.up)))
        guard let context = CGContext(
            data: nil,
            width: outputWidth,
            height: outputHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        context.interpolationQuality = .high
        context.draw(bottom, in: CGRect(x: 0, y: 0, width: finalW, height: bottomH))
        context.draw(top, in: CGRect(x: 0, y: bottomH, width: finalW, height: topH))
        return context.makeImage()
    }

    // MARK: - Dominant Color

    func seedDominantColor(from previewSet: PreviewSet, for page: Int) {
        guard dominantColors[page] == nil else { return }
        guard let descriptor = previewDescriptor(for: page) else { return }

        if let image = ThumbnailMemoryCache.shared.get(descriptor.url),
           let cgImage = Self.cgImage(from: image) {
            seedDominantColor(from: cgImage, crop: descriptor.crop, page: page)
            return
        }

        var request = URLRequest(url: descriptor.url, cachePolicy: .returnCacheDataDontLoad)
        request.setValue(GalleryActionService.siteBaseURL, forHTTPHeaderField: "Referer")
        guard let data = URLCache.shared.cachedResponse(for: request)?.data else { return }
        let crop = descriptor.crop

        Task.detached(priority: .userInitiated) { [weak self] in
            let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions),
                  let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil),
                  let color = Self.computeDominantColor(
                    from: Self.croppedPreviewImage(cgImage, crop: crop)
                  ) else { return }
            await self?.applyPreviewDominantColor(color, page: page)
        }
    }

    private func seedDominantColor(from cgImage: CGImage, crop: CGRect?, page: Int) {
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let color = Self.computeDominantColor(
                from: Self.croppedPreviewImage(cgImage, crop: crop)
            ) else { return }
            await self?.applyPreviewDominantColor(color, page: page)
        }
    }

    private func applyPreviewDominantColor(_ color: Color, page: Int) {
        guard dominantColors[page] == nil else { return }
        dominantColors[page] = color
        previewSeededDominantPages.insert(page)
    }

    nonisolated private static func croppedPreviewImage(_ image: CGImage, crop: CGRect?) -> CGImage {
        guard let crop else { return image }
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let integralCrop = crop.integral.intersection(bounds)
        guard !integralCrop.isEmpty, let cropped = image.cropping(to: integralCrop) else {
            return image
        }
        return cropped
    }

    nonisolated private static func cgImage(from image: PlatformImage) -> CGImage? {
        #if os(iOS)
        (image.images?.first ?? image).cgImage
        #else
        image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        #endif
    }

    func extractDominantColor(for page: Int) {
        guard (dominantColors[page] == nil || previewSeededDominantPages.contains(page)),
              !fullColorPagesInFlight.contains(page),
              let image = cachedImages[page] else { return }

        #if os(iOS)
        guard let cgImage = (image.images?.first ?? image).cgImage else { return }
        #else
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        #endif

        fullColorPagesInFlight.insert(page)
        Task.detached(priority: .utility) { [weak self] in
            let color = Self.computeDominantColor(from: cgImage)
            await self?.applyFullDominantColor(color, page: page)
        }
    }

    private func applyFullDominantColor(_ color: Color?, page: Int) {
        fullColorPagesInFlight.remove(page)
        if let color {
            dominantColors[page] = color
            previewSeededDominantPages.remove(page)
        }
    }

    nonisolated private static func computeDominantColor(from cgImage: CGImage) -> Color? {
        let ciImage = CIImage(cgImage: cgImage)

        guard let filter = CIFilter(name: "CIAreaAverage", parameters: [
            kCIInputImageKey: ciImage,
            kCIInputExtentKey: CIVector(cgRect: ciImage.extent)
        ]),
        let output = filter.outputImage else { return nil }

        var bitmap = [UInt8](repeating: 0, count: 4)
        let ctx = CIContext(options: [.workingColorSpace: NSNull()])
        ctx.render(output, toBitmap: &bitmap, rowBytes: 4,
                   bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                   format: .RGBA8, colorSpace: nil)

        // 预先在 sRGB 中与纯黑以 50% 混合为不透明颜色，确保 SwiftUI、AppKit 与 CoreAnimation
        // 使用完全一致的不透明 sRGB 色彩，避免半透明叠加发白或翻页前后色差闪动。
        return Color(
            .sRGB,
            red: (Double(bitmap[0]) / 255.0) * 0.5,
            green: (Double(bitmap[1]) / 255.0) * 0.5,
            blue: (Double(bitmap[2]) / 255.0) * 0.5,
            opacity: 1.0
        )
    }

    // MARK: - Memory Management

    func evictDistantPages(from page: Int) {
        let retentionRadius = min(6, max(2, AppSettings.shared.preloadImage))
        let pagesToKeep = ReaderPrefetchPlanner.retainedPages(
            around: page,
            totalPages: totalPages,
            radius: retentionRadius
        )

        var toEvict: [Int] = []
        for (p, _) in cachedImages where !pagesToKeep.contains(p) {
            toEvict.append(p)
        }
        for p in toEvict {
            cachedImages.removeValue(forKey: p)
        }
        if !toEvict.isEmpty {
            spreadImageCache = spreadImageCache.filter { key, _ in
                guard let spread = spreads.first(where: { $0.id == key.spreadID }) else { return false }
                return spread.pages.allSatisfy(pagesToKeep.contains)
            }
        }
    }

    func handleMemoryPressure() {
        var visiblePages: Set<Int> = [currentPage]
        if isDoublePageEnabled,
           let spreadIndex = currentSpreadIndex,
           spreads.indices.contains(spreadIndex) {
            visiblePages.formUnion(spreads[spreadIndex].pages)
        }

        cancelImageLoads(outside: visiblePages)
        cachedImages = cachedImages.filter { visiblePages.contains($0.key) }
        previewThumbnails = previewThumbnails.filter { visiblePages.contains($0.key) }
        spreadImageCache = spreadImageCache.filter { key, _ in
            guard let spread = spreads.first(where: { $0.id == key.spreadID }) else { return false }
            return spread.pages.allSatisfy(visiblePages.contains)
        }
        dominantColors = dominantColors.filter { visiblePages.contains($0.key) }
        Self.imageCache.removeAllObjects()
        PerformanceDiagnostics.event("ReaderMemoryPressure")
    }

    func cancelBackgroundWork() {
        prefetchTask?.cancel()
        prefetchTask = nil
        for entry in imageLoadTasks.values {
            entry.task.cancel()
        }
        imageLoadTasks.removeAll()
        for task in inFlightPageTasks.values {
            task.cancel()
        }
        inFlightPageTasks.removeAll()
        for task in inFlightDetailPages.values {
            task.cancel()
        }
        inFlightDetailPages.removeAll()
    }

    private func cancelImageLoads(outside pagesToKeep: Set<Int>) {
        let pagesToCancel = imageLoadTasks.keys.filter { !pagesToKeep.contains($0) }
        for page in pagesToCancel {
            imageLoadTasks.removeValue(forKey: page)?.task.cancel()
        }
    }

    // MARK: - Context Switch

    func prepareForGallery(targetGid: Int64, targetToken: String) -> Bool {
        if self.gid == targetGid && self.totalPages > 0 {
            return false
        }

        if self.gid != targetGid {
            resetState()
        }

        self.gid = targetGid
        self.token = targetToken
        return true
    }

    private func resetState() {
        galleryGeneration = UUID()
        currentPage = 0
        totalPages = 0
        isDownloaded = false
        lazyCurrentPage = 0
        verticalScrollPage = 0

        spreads = []
        currentSpreadIndex = 0
        pageAspectRatios.removeAll()

        imageURLs.removeAll()
        originalImageURLs.removeAll()
        pagesUsingOriginalImage.removeAll()
        cachedImages.removeAll()
        previewThumbnails.removeAll()
        thumbnailLookupInFlight.removeAll()
        previewSet = nil
        spreadImageCache.removeAll()
        spreadThumbnailCache.removeAll()
        errorPages.removeAll()
        errorMessages.removeAll()
        retryingPages.removeAll()
        downloadProgress.removeAll()
        retryGeneration.removeAll()

        Self.imageCache.removeAllObjects()

        dominantColors.removeAll()
        previewSeededDominantPages.removeAll()
        fullColorPagesInFlight.removeAll()

        pTokens.removeAll()
        showKey = nil
        skipHathKeys.removeAll()
        cancelBackgroundWork()
        downloadDir = nil
    }

    // MARK: - Setup

    func setupLocalGallery() async {
        let generation = galleryGeneration
        let galleryID = gid
        let fullyDownloaded = await DownloadManager.shared.isGalleryFullyDownloaded(gid: galleryID)
        guard !Task.isCancelled, generation == galleryGeneration else { return }
        if fullyDownloaded,
           let dir = await DownloadManager.shared.getDownloadedGalleryDirectory(gid: galleryID) {
            guard !Task.isCancelled, generation == galleryGeneration else { return }
            self.isDownloaded = true
            self.downloadDir = dir
        } else {
            guard !Task.isCancelled, generation == galleryGeneration else { return }
            self.isDownloaded = false
            self.downloadDir = nil
        }
    }

    func extractPTokens(from previewSet: PreviewSet) {
        let urls: [String]
        switch previewSet {
        case .normal(let items): urls = items.map { $0.pageUrl }
        case .large(let items): urls = items.map { $0.pageUrl }
        }

        for url in urls {
            let range = NSRange(url.startIndex..., in: url)
            if let match = Self.pTokenUrlPattern.firstMatch(in: url, range: range),
               let ptRange = Range(match.range(at: 1), in: url),
               let pnRange = Range(match.range(at: 3), in: url) {
                let pt = String(url[ptRange])
                let pn = Int(url[pnRange]) ?? 0
                pTokens[pn - 1] = pt
            }
        }
    }

    // MARK: - Network: Gallery Info

    func fetchGalleryInfo() async {
        let site = GalleryActionService.siteBaseURL
        let urlStr = "\(site)g/\(gid)/\(token)/"
        guard let url = URL(string: urlStr) else { return }

        do {
            var request = URLRequest(url: url)
            request.setValue(EhRequestBuilder.userAgent, forHTTPHeaderField: "User-Agent")
            request.timeoutInterval = 15

            let (data, _) = try await Self.session.data(for: request)
            let html = String(data: data, encoding: .utf8) ?? ""

            if let match = Self.pagesPattern.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
               let range = Range(match.range(at: 1), in: html) {
                let pages = Int(html[range]) ?? 0
                self.totalPages = pages
            }

            let range = NSRange(html.startIndex..., in: html)
            let matches = Self.pTokenUrlPattern.matches(in: html, range: range)
            for m in matches {
                guard let ptRange = Range(m.range(at: 1), in: html),
                      let pnRange = Range(m.range(at: 3), in: html) else { continue }
                let pt = String(html[ptRange])
                let pn = Int(html[pnRange]) ?? 0
                pTokens[pn - 1] = pt
            }
        } catch {}
    }

    // MARK: - Page Loading

    func loadCurrentPage() async {
        cancelImageLoads(outside: pagesRetainedForLoading(around: currentPage))
        await loadPage(currentPage)
        await downloadImageData(currentPage)
        extractDominantColor(for: currentPage)
        schedulePrefetch(around: currentPage)
    }

    func onPageChange(_ page: Int) async {
        guard page >= 0, page < totalPages else { return }
        if let lastPrefetchPage, page != lastPrefetchPage {
            prefetchDirection = page > lastPrefetchPage ? 1 : -1
        }
        lastPrefetchPage = page
        cancelImageLoads(outside: pagesRetainedForLoading(around: page, direction: prefetchDirection))

        let spreadIdx = spreadIndex(for: page)
        if spreadIdx != currentSpreadIndex {
            self.currentSpreadIndex = spreadIdx
        }

        await loadPage(page)
        await downloadImageData(page)

        if isDoublePageEnabled, spreadIdx < spreads.count {
            let spread = spreads[spreadIdx]
            for p in spread.pages where p != page {
                await loadPage(p)
                await downloadImageData(p)
            }
        }

        schedulePrefetch(around: page)
        extractDominantColor(for: page)
        evictDistantPages(from: page)
    }

    /// 下载图片数据到 NSCache；若 H@H 节点失败且持有 nl 换源 key，自动换源重试一次
    func downloadImageData(
        _ index: Int,
        priority: TaskPriority = .userInitiated,
        allowReloadKeyFallback: Bool = true
    ) async {
        guard !Task.isCancelled, index >= 0, index < totalPages else { return }
        let key = cacheKey(for: index)
        if let cached = Self.imageCache.object(forKey: key) {
            if cachedImages[index] == nil {
                cachedImages[index] = cached
            }
            if cached.size.height > 0 {
                recordPageAspectRatio(cached.size.width / cached.size.height, for: index)
            }
            extractDominantColor(for: index)
            return
        }
        let galleryID = gid
        let maxPixelSize = Self.maxDecodePixelSize
        guard let urlString = imageURLs[index], let url = URL(string: urlString) else { return }
        let performanceInterval = PerformanceDiagnostics.begin("ReaderImageLoadDecode")
        defer { performanceInterval.end() }

        let entry: InFlightImageLoad
        if let existing = imageLoadTasks[index] {
            entry = existing
        } else {
            var request = URLRequest(url: url)
            request.setValue(EhRequestBuilder.userAgent, forHTTPHeaderField: "User-Agent")
            request.setValue(GalleryActionService.siteBaseURL, forHTTPHeaderField: "Referer")
            request.timeoutInterval = 45

            let session = Self.session
            let original = pagesUsingOriginalImage.contains(index)
            let id = UUID()
            let task = Task.detached(priority: priority) {
                guard !Task.isCancelled else { return ImageLoadOutcome.cancelled }
                if url.isFileURL {
                    do {
                        let data = try Data(contentsOf: url, options: .mappedIfSafe)
                        try Task.checkCancellation()
                        guard let image = Self.downsampledImage(data: data, maxPixelSize: maxPixelSize) else {
                            return ImageLoadOutcome.invalidData
                        }
                        try Task.checkCancellation()
                        return ImageLoadOutcome.image(image)
                    } catch is CancellationError {
                        return ImageLoadOutcome.cancelled
                    } catch {
                        return ImageLoadOutcome.failure(error.localizedDescription)
                    }
                }
                if let data = SpiderDen.cachedImageData(gid: galleryID, page: index, original: original) {
                    guard !Task.isCancelled else { return ImageLoadOutcome.cancelled }
                    if let image = Self.downsampledImage(data: data, maxPixelSize: maxPixelSize) {
                        return Task.isCancelled ? .cancelled : .image(image)
                    }
                }
                for attempt in 0..<3 {
                    guard !Task.isCancelled else { return ImageLoadOutcome.cancelled }
                    do {
                        let (data, response) = try await session.data(for: request)
                        if let response = response as? HTTPURLResponse,
                           !(200...299).contains(response.statusCode) {
                            throw URLError(.badServerResponse)
                        }
                        guard !Task.isCancelled else { return ImageLoadOutcome.cancelled }
                        // 反劫持/HTML 错误页检测
                        if data.count < 2048,
                           let text = String(data: data, encoding: .utf8),
                           text.contains("<html") || text.contains("<!DOCTYPE") {
                            throw URLError(.cannotDecodeContentData)
                        }
                        guard let image = Self.downsampledImage(
                            data: data,
                            maxPixelSize: maxPixelSize
                        ) else {
                            return ImageLoadOutcome.invalidData
                        }
                        guard !Task.isCancelled else { return ImageLoadOutcome.cancelled }
                        _ = SpiderDen.cacheImageData(data, gid: galleryID, page: index, original: original)
                        return ImageLoadOutcome.image(image)
                    } catch is CancellationError {
                        return ImageLoadOutcome.cancelled
                    } catch let error as URLError where error.code == .cancelled {
                        return ImageLoadOutcome.cancelled
                    } catch {
                        guard attempt < 2 else {
                            return ImageLoadOutcome.failure(error.localizedDescription)
                        }
                        let backoffMs = Int64(450 * (1 << attempt)) + Int64.random(in: 0...180)
                        do {
                            try await Task.sleep(for: .milliseconds(backoffMs))
                        } catch {
                            return ImageLoadOutcome.cancelled
                        }
                    }
                }
                return ImageLoadOutcome.failure("未知错误")
            }
            entry = InFlightImageLoad(id: id, task: task)
            imageLoadTasks[index] = entry
        }

        let outcome = await entry.task.value
        guard imageLoadTasks[index]?.id == entry.id else { return }
        imageLoadTasks.removeValue(forKey: index)
        guard gid == galleryID, imageURLs[index] == urlString, cacheKey(for: index) == key else { return }

        switch outcome {
        case .image(let image):
            let cost = Self.decodedCost(of: image)
            Self.imageCache.setObject(image, forKey: key, cost: cost)
            if pagesRetainedForLoading(around: currentPage).contains(index) {
                cachedImages[index] = image
            }
            if image.size.height > 0 {
                recordPageAspectRatio(image.size.width / image.size.height, for: index)
            }
            extractDominantColor(for: index)
            downloadProgress.removeValue(forKey: index)
            errorPages.remove(index)
            errorMessages.removeValue(forKey: index)
            evictDistantPages(from: currentPage)
        case .invalidData, .failure:
            // 若持有 E-Hentai nl 换源 key，自动请求新 H@H 节点再试一次，显著提升重试成功率
            if allowReloadKeyFallback,
               !url.isFileURL,
               !pagesUsingOriginalImage.contains(index),
               let nlKey = skipHathKeys[index], !nlKey.isEmpty {
                debugLog("[Reader] Image load failed page \(index), switching H@H node via nl=\(nlKey)")
                GalleryCache.shared.removeImageURL(gid: gid, page: index)
                imageURLs[index] = nil
                await loadPage(index, reloadKey: nlKey)
                if imageURLs[index] != nil {
                    await downloadImageData(index, priority: priority, allowReloadKeyFallback: false)
                    return
                }
            }

            if case .invalidData = outcome {
                errorPages.insert(index)
                errorMessages[index] = AppLocalization.localized("图片数据无效")
            } else if case .failure(let message) = outcome {
                guard !Task.isCancelled else { return }
                debugLog("[Reader] Image download failed page \(index): \(message)")
                errorPages.insert(index)
                errorMessages[index] = AppLocalization.format("下载失败: %@", message)
            }
            downloadProgress.removeValue(forKey: index)
        case .cancelled:
            return
        }
    }

    func loadOriginalImage(_ index: Int) async {
        guard index >= 0, index < totalPages else { return }
        let generation = galleryGeneration
        let originalURL: URL
        do {
            originalURL = try await resolveOriginalImageURL(for: index)
        } catch {
            debugLog("[Reader] Original image lookup failed page \(index): \(error.localizedDescription)")
            return
        }
        guard !Task.isCancelled, galleryGeneration == generation else { return }
        imageLoadTasks.removeValue(forKey: index)?.task.cancel()
        Self.imageCache.removeObject(forKey: cacheKey(for: index))
        cachedImages.removeValue(forKey: index)
        spreadImageCache.removeAll(keepingCapacity: true)
        previewSeededDominantPages.insert(index)
        imageURLs[index] = originalURL.absoluteString
        pagesUsingOriginalImage.insert(index)
        errorPages.remove(index)
        await downloadImageData(index, allowReloadKeyFallback: false)
    }

    func originalSourceImageData(for index: Int) async throws -> Data {
        guard index >= 0, index < totalPages else { throw URLError(.badURL) }
        let url = try await resolveOriginalImageURL(for: index)
        return try await sourceImageData(from: url)
    }

    func sourceImageData(for index: Int) async throws -> Data {
        guard let source = imageURLs[index], let url = URL(string: source) else {
            throw URLError(.badURL)
        }
        return try await sourceImageData(from: url)
    }

    private func sourceImageData(from url: URL) async throws -> Data {
        if url.isFileURL {
            let data = try await Task.detached(priority: .userInitiated) {
                try Data(contentsOf: url, options: .mappedIfSafe)
            }.value
            try Task.checkCancellation()
            return data
        }
        var request = URLRequest(url: url)
        request.setValue(EhRequestBuilder.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(GalleryActionService.siteBaseURL, forHTTPHeaderField: "Referer")
        request.timeoutInterval = 90
        let (data, response) = try await Self.session.data(for: request)
        if let response = response as? HTTPURLResponse,
           !(200...299).contains(response.statusCode) {
            throw URLError(.badServerResponse)
        }
        return data
    }

    private func resolveOriginalImageURL(for index: Int) async throws -> URL {
        let generation = galleryGeneration
        if let cached = originalImageURLs[index], let url = URL(string: cached) {
            return url
        }

        let pToken: String
        if let cachedToken = pTokens[index] {
            pToken = cachedToken
        } else {
            pToken = try await fetchPToken(page: index)
            guard generation == galleryGeneration else { throw CancellationError() }
            pTokens[index] = pToken
        }

        let site = GalleryActionService.siteBaseURL
        guard let pageURL = URL(string: "\(site)s/\(pToken)/\(gid)-\(index + 1)") else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: pageURL)
        request.setValue(EhRequestBuilder.userAgent, forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 20
        let (data, response) = try await Self.session.data(for: request)
        try Task.checkCancellation()
        guard generation == galleryGeneration else { throw CancellationError() }
        if let response = response as? HTTPURLResponse,
           !(200...299).contains(response.statusCode) {
            throw URLError(.badServerResponse)
        }
        let html = String(data: data, encoding: .utf8) ?? ""
        if let parsed = try? GalleryPageParser.parse(html), let orig = parsed.originImageUrl {
            originalImageURLs[index] = orig
        }
        guard let resolved = originalImageURLs[index], let url = URL(string: resolved) else {
            throw URLError(.cannotParseResponse)
        }
        return url
    }

    /// 带退避与抖动重试的页面 URL 获取 (最多 5 次)
    func loadPageWithRetry(_ index: Int) async {
        let maxRetries = 5
        let generation = galleryGeneration
        for attempt in 0..<maxRetries {
            guard !Task.isCancelled, generation == galleryGeneration else { return }
            retryingPages[index] = attempt
            let nlKey = attempt > 0 ? skipHathKeys[index] : nil
            await loadPage(index, reloadKey: nlKey)
            guard !Task.isCancelled, generation == galleryGeneration else { return }
            if imageURLs[index] != nil {
                retryingPages.removeValue(forKey: index)
                return
            }
            if errorPages.contains(index) { return }
            guard !Task.isCancelled else { return }
            let backoffMs = Int64(500 * (1 << min(attempt, 4))) + Int64.random(in: 0...220)
            do { try await Task.sleep(for: .milliseconds(backoffMs)) } catch { return }
        }
        guard !Task.isCancelled, generation == galleryGeneration else { return }
        errorPages.insert(index)
        errorMessages[index] = AppLocalization.localized("加载超时，请点击重试")
        retryingPages.removeValue(forKey: index)
    }

    func loadPage(_ index: Int, reloadKey: String? = nil) async {
        guard index >= 0, index < totalPages else { return }
        let generation = galleryGeneration
        if reloadKey == nil, imageURLs[index] != nil { return }

        if reloadKey == nil, let existingTask = inFlightPageTasks[index] {
            await existingTask.value
            return
        }

        // 优先本地
        if reloadKey == nil, isDownloaded, let dir = downloadDir {
            if let localURL = SpiderInfoFile.getLocalImageURL(in: dir, pageIndex: index) {
                imageURLs[index] = localURL.absoluteString
                errorPages.remove(index)
                return
            }
        }

        // URL 缓存（换源重试时跳过缓存）
        if reloadKey == nil, let cached = GalleryCache.shared.getImageURL(gid: gid, page: index) {
            imageURLs[index] = cached
            errorPages.remove(index)
            return
        }

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performLoadPage(index: index, generation: generation, reloadKey: reloadKey)
        }
        if reloadKey == nil {
            inFlightPageTasks[index] = task
        }
        await task.value
        if reloadKey == nil {
            inFlightPageTasks.removeValue(forKey: index)
        }
    }

    private func performLoadPage(index: Int, generation: UUID, reloadKey: String?) async {
        do {
            let pToken: String
            if let cachedToken = pTokens[index] {
                pToken = cachedToken
            } else {
                let fetched = try await fetchPToken(page: index)
                guard generation == galleryGeneration else { return }
                pTokens[index] = fetched
                pToken = fetched
            }

            // 1. 若已有 showKey 且非换源重试，优先走轻量级 JSON showpage API（体积极小、速度更快）
            if reloadKey == nil, let currentShowKey = showKey, !currentShowKey.isEmpty {
                do {
                    let apiResult = try await EhAPI.shared.getGalleryPageApi(
                        gid: gid,
                        index: index,
                        pToken: pToken,
                        showKey: currentShowKey,
                        previousPToken: index > 0 ? pTokens[index - 1] : nil
                    )
                    guard !Task.isCancelled, generation == galleryGeneration else { return }
                    if !apiResult.imageUrl.isEmpty {
                        applyParsedPageResult(apiResult, for: index)
                        return
                    }
                } catch {
                    // showKey 过期或接口异常时清除 showKey 并自动回退到 HTML 页面请求
                    showKey = nil
                }
            }

            // 2. HTML GET 请求（支持 ?nl= 换源）
            let site = GalleryActionService.siteBaseURL
            let nlSuffix: String
            if let reloadKey, !reloadKey.isEmpty,
               let encoded = reloadKey.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
                nlSuffix = "?nl=\(encoded)"
            } else {
                nlSuffix = ""
            }
            guard let url = URL(string: "\(site)s/\(pToken)/\(gid)-\(index + 1)\(nlSuffix)") else { return }

            var request = URLRequest(url: url)
            request.setValue(EhRequestBuilder.userAgent, forHTTPHeaderField: "User-Agent")
            request.setValue(site, forHTTPHeaderField: "Referer")
            request.timeoutInterval = 18

            let (data, response) = try await Self.session.data(for: request)
            try Task.checkCancellation()
            guard generation == galleryGeneration else { return }
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                throw URLError(.badServerResponse)
            }

            let html = String(data: data, encoding: .utf8) ?? ""
            let parsed = try GalleryPageParser.parse(html)
            applyParsedPageResult(parsed, for: index)
        } catch is CancellationError {
            return
        } catch let urlError as URLError where urlError.code == .cancelled {
            return
        } catch {
            if !Task.isCancelled {
                debugLog("[Reader] Page \(index) load error: \(error.localizedDescription)")
            }
        }
    }

    private func applyParsedPageResult(_ parsed: GalleryPageResult, for index: Int) {
        if let sk = parsed.showKey, !sk.isEmpty {
            showKey = sk
        }
        if let nl = parsed.skipHathKey, !nl.isEmpty {
            skipHathKeys[index] = nl
        }
        if let orig = parsed.originImageUrl, !orig.isEmpty {
            originalImageURLs[index] = orig
        }
        if !parsed.imageUrl.isEmpty {
            GalleryCache.shared.putImageURL(parsed.imageUrl, gid: gid, page: index)
            imageURLs[index] = parsed.imageUrl
            errorPages.remove(index)
        }
    }

    func retryLoadPage(_ index: Int) async {
        let generation = galleryGeneration
        let existingNL = skipHathKeys[index]
        imageLoadTasks.removeValue(forKey: index)?.task.cancel()
        inFlightPageTasks.removeValue(forKey: index)?.cancel()
        Self.imageCache.removeObject(forKey: cacheKey(for: index))
        pagesUsingOriginalImage.remove(index)
        imageURLs[index] = nil
        cachedImages.removeValue(forKey: index)
        spreadImageCache.removeAll(keepingCapacity: true)
        errorPages.remove(index)
        errorMessages.removeValue(forKey: index)
        retryingPages.removeValue(forKey: index)
        downloadProgress.removeValue(forKey: index)
        retryGeneration[index, default: 0] += 1
        Self.imageCache.removeObject(forKey: cacheKey(for: index))
        GalleryCache.shared.removeImageURL(gid: gid, page: index)
        // 手动重试时优先使用 nl 换源，无需清除有效 pToken
        if let existingNL, !existingNL.isEmpty {
            await loadPage(index, reloadKey: existingNL)
        }
        if imageURLs[index] == nil {
            pTokens.removeValue(forKey: index)
            showKey = nil
            await loadPageWithRetry(index)
        }
        guard !Task.isCancelled, generation == galleryGeneration else { return }
        await downloadImageData(index)
    }

    private func schedulePrefetch(around page: Int) {
        prefetchTask?.cancel()
        let direction = prefetchDirection
        prefetchTask = Task { [weak self] in
            await self?.preload(around: page, direction: direction)
        }
    }

    func preload(around page: Int, direction: Int = 1) async {
        let configured = AppSettings.shared.preloadImage
        let preloadNum: Int
        if networkIsConstrained {
            preloadNum = 1
        } else if networkIsExpensive {
            preloadNum = min(2, configured)
        } else {
            preloadNum = configured
        }
        let ahead = direction >= 0 ? preloadNum : 1
        let behind = direction >= 0 ? 1 : preloadNum
        let pagesToLoad = ReaderPrefetchPlanner.pages(
            around: page,
            totalPages: totalPages,
            ahead: ahead,
            behind: behind
        )
        guard !pagesToLoad.isEmpty else { return }

        await withTaskGroup(of: Void.self) { group in
            var iterator = pagesToLoad.makeIterator()
            for _ in 0..<min(3, pagesToLoad.count) {
                guard let page = iterator.next() else { break }
                group.addTask(priority: .utility) {
                    await self.loadPage(page)
                    await self.downloadImageData(page, priority: .utility)
                }
            }

            while await group.next() != nil {
                guard !Task.isCancelled, let page = iterator.next() else { continue }
                group.addTask(priority: .utility) {
                    await self.loadPage(page)
                    await self.downloadImageData(page, priority: .utility)
                }
            }
        }
    }

    private func pagesRetainedForLoading(around page: Int, direction: Int = 1) -> Set<Int> {
        let radius = min(6, max(2, AppSettings.shared.preloadImage))
        let ahead = direction >= 0 ? radius : 1
        let behind = direction >= 0 ? 1 : radius
        var pages = Set(ReaderPrefetchPlanner.pages(
            around: page,
            totalPages: totalPages,
            ahead: ahead,
            behind: behind
        ))
        pages.insert(page)
        if isDoublePageEnabled {
            let spreadIndex = spreadIndex(for: page)
            if spreads.indices.contains(spreadIndex) {
                pages.formUnion(spreads[spreadIndex].pages)
            }
        }
        return pages
    }

    /// 合并同一 20 页详情分页的并发 pToken 请求，避免跨页边界时重复拉取同一 HTML
    private func fetchPToken(page: Int) async throws -> String {
        if let pt = pTokens[page] { return pt }
        let detailPage = page / 20
        let generation = galleryGeneration

        if let existingTask = inFlightDetailPages[detailPage] {
            try await existingTask.value
            if let pt = pTokens[page] { return pt }
        }

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            let site = GalleryActionService.siteBaseURL
            let urlStr = "\(site)g/\(self.gid)/\(self.token)/\(detailPage > 0 ? "?p=\(detailPage)" : "")"
            guard let url = URL(string: urlStr) else {
                throw URLError(.badURL)
            }

            var request = URLRequest(url: url)
            request.setValue(EhRequestBuilder.userAgent, forHTTPHeaderField: "User-Agent")
            request.setValue(site, forHTTPHeaderField: "Referer")
            request.timeoutInterval = 18

            let (data, response) = try await Self.session.data(for: request)
            try Task.checkCancellation()
            guard generation == self.galleryGeneration else { throw CancellationError() }
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                throw URLError(.badServerResponse)
            }
            let html = String(data: data, encoding: .utf8) ?? ""

            let range = NSRange(html.startIndex..., in: html)
            let matches = Self.pTokenUrlPattern.matches(in: html, range: range)
            for m in matches {
                guard let ptRange = Range(m.range(at: 1), in: html),
                      let pnRange = Range(m.range(at: 3), in: html) else { continue }
                let pt = String(html[ptRange])
                let pn = Int(html[pnRange]) ?? 0
                self.pTokens[pn - 1] = pt
            }
        }
        inFlightDetailPages[detailPage] = task
        defer { inFlightDetailPages.removeValue(forKey: detailPage) }
        try await task.value

        if let pt = pTokens[page] { return pt }
        throw NSError(domain: "ReaderViewModel", code: -1, userInfo: [NSLocalizedDescriptionKey: "pToken not found"])
    }
}
