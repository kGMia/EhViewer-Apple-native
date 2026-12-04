//
//  ZoomableImageView.swift
//  ehviewer apple
//
//  可缩放图片视图 — 对齐 Android GalleryView 的缩放/平移逻辑
//  使用 UIScrollView (iOS) / NSScrollView (macOS) 实现原生级缩放体验
//

import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

// MARK: - iOS 实现

#if os(iOS)
struct ZoomableImageView: UIViewRepresentable {
    let image: UIImage
    let scaleMode: ScaleMode
    let startPosition: StartPosition
    /// 是否允许在 1x 缩放时拦截水平滑动 (翻页模式需要 false 以允许 TabView 翻页)
    var allowsHorizontalScrollAtMinZoom: Bool = false
    /// 单击回调 — 传入点击位置(相对于视口)和视口尺寸，由调用方判断触发区域
    /// 对齐 Android GalleryView: 单击和双击互斥，双击优先 (require(toFail:))
    var onSingleTap: ((CGPoint, CGSize) -> Void)?
    /// 缩放状态变化回调 — 通知外层当前是否处于放大状态
    var onZoomChanged: ((Bool) -> Void)?
    /// 松手后是否动画吸附至目标页。
    var pageSwipeAnimationEnabled: Bool = true
    /// iPad/iPhone 使用独立的页滑动识别器，避免嵌套 UIScrollView
    /// 抢占 SwiftUI 分页容器的横向手势。
    var onSwipeLeft: (() -> Void)?
    var onSwipeRight: (() -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onSingleTap: onSingleTap,
            onZoomChanged: onZoomChanged,
            pageSwipeAnimationEnabled: pageSwipeAnimationEnabled,
            onSwipeLeft: onSwipeLeft,
            onSwipeRight: onSwipeRight
        )
    }

    func makeUIView(context: Context) -> ZoomableScrollView {
        let scrollView = ZoomableScrollView(frame: .zero)
        scrollView.delegate = context.coordinator
        scrollView.minimumZoomScale = 1.0
        scrollView.maximumZoomScale = 5.0
        scrollView.showsVerticalScrollIndicator = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.bouncesZoom = true
        scrollView.bounces = true
        scrollView.alwaysBounceHorizontal = false
        scrollView.isDirectionalLockEnabled = true
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.scaleMode = scaleMode
        scrollView.startPosition = startPosition
        scrollView.allowsHorizontalScrollAtMinZoom = allowsHorizontalScrollAtMinZoom

        let imageView = UIImageView(image: image)
        imageView.contentMode = .scaleToFill  // 手动设置 frame，不依赖 contentMode
        imageView.clipsToBounds = false
        imageView.tag = 1001
        imageView.startAnimating()
        scrollView.addSubview(imageView)
        context.coordinator.imageView = imageView
        context.coordinator.scrollView = scrollView
        context.coordinator.allowsHorizontalScrollAtMinZoom = allowsHorizontalScrollAtMinZoom
        scrollView.allowsHorizontalScrollAtMinZoom = allowsHorizontalScrollAtMinZoom

        // 双击缩放手势 (对齐 Android GalleryView 双击缩放)
        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        doubleTap.delegate = context.coordinator
        context.coordinator.doubleTapGesture = doubleTap
        scrollView.addGestureRecognizer(doubleTap)

        // 单击手势 — 由 delegate 动态仲裁：左右边缘翻页区不等待双击超时（零延迟），
        // 中间区域与放大状态下仍保持双击优先以支持顺畅缩放。
        let singleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleSingleTap(_:)))
        singleTap.numberOfTapsRequired = 1
        singleTap.delegate = context.coordinator
        context.coordinator.singleTapGesture = singleTap
        scrollView.addGestureRecognizer(singleTap)

        let pagePan = UIPanGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handlePagePan(_:))
        )
        pagePan.maximumNumberOfTouches = 1
        pagePan.cancelsTouchesInView = false
        pagePan.delegate = context.coordinator
        context.coordinator.pagePanGesture = pagePan
        scrollView.addGestureRecognizer(pagePan)

        return scrollView
    }

    func updateUIView(_ scrollView: ZoomableScrollView, context: Context) {
        guard let imageView = scrollView.viewWithTag(1001) as? UIImageView else { return }

        let imageChanged = imageView.image !== image
        let scaleModeChanged = scrollView.scaleMode != scaleMode
        let startPositionChanged = scrollView.startPosition != startPosition

        if imageChanged {
            imageView.image = image
            imageView.startAnimating()
            scrollView.zoomScale = scrollView.minimumZoomScale
            scrollView.needsStartPositionApply = true
        }

        if scaleModeChanged {
            scrollView.scaleMode = scaleMode
            scrollView.needsStartPositionApply = true
        }

        if startPositionChanged {
            scrollView.startPosition = startPosition
            scrollView.needsStartPositionApply = true
        }

        if imageChanged || scaleModeChanged || startPositionChanged {
            scrollView.lastLayoutBoundsSize = .zero
        }

        context.coordinator.allowsHorizontalScrollAtMinZoom = allowsHorizontalScrollAtMinZoom
        context.coordinator.onSingleTap = onSingleTap
        context.coordinator.onZoomChanged = onZoomChanged
        context.coordinator.pageSwipeAnimationEnabled = pageSwipeAnimationEnabled
        context.coordinator.onSwipeLeft = onSwipeLeft
        context.coordinator.onSwipeRight = onSwipeRight
        scrollView.allowsHorizontalScrollAtMinZoom = allowsHorizontalScrollAtMinZoom

        // 仅在需要重新布局时才调用 setNeedsLayout，避免不必要的重绘
        if imageChanged || scaleModeChanged || startPositionChanged {
            scrollView.setNeedsLayout()
        }
    }

    // MARK: - Coordinator

    class Coordinator: NSObject, UIScrollViewDelegate, UIGestureRecognizerDelegate {
        weak var imageView: UIImageView?
        weak var scrollView: ZoomableScrollView?
        weak var pagePanGesture: UIPanGestureRecognizer?
        weak var singleTapGesture: UITapGestureRecognizer?
        weak var doubleTapGesture: UITapGestureRecognizer?
        var onSingleTap: ((CGPoint, CGSize) -> Void)?
        var onZoomChanged: ((Bool) -> Void)?
        var pageSwipeAnimationEnabled: Bool
        var onSwipeLeft: (() -> Void)?
        var onSwipeRight: (() -> Void)?
        var allowsHorizontalScrollAtMinZoom: Bool = false
        private var lastIsZoomed: Bool = false
        private weak var activePagingScrollView: UIScrollView?
        private var pagingStartOffset: CGPoint?
        private var pagingPanWasEnabled = true

        init(
            onSingleTap: ((CGPoint, CGSize) -> Void)?,
            onZoomChanged: ((Bool) -> Void)?,
            pageSwipeAnimationEnabled: Bool,
            onSwipeLeft: (() -> Void)?,
            onSwipeRight: (() -> Void)?
        ) {
            self.onSingleTap = onSingleTap
            self.onZoomChanged = onZoomChanged
            self.pageSwipeAnimationEnabled = pageSwipeAnimationEnabled
            self.onSwipeLeft = onSwipeLeft
            self.onSwipeRight = onSwipeRight
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            imageView
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            // 统一交由 ZoomableScrollView 带重入保护的钳制方法处理，避免旋转布局期间递归修改 contentOffset。
            (scrollView as? ZoomableScrollView)?.clampHorizontalOffset()
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            guard let imageView else { return }
            // 居中图片 (对齐 Android GalleryView.layout)
            let boundsSize = scrollView.bounds.size
            var frameToCenter = imageView.frame

            if frameToCenter.size.width < boundsSize.width {
                frameToCenter.origin.x = (boundsSize.width - frameToCenter.size.width) / 2
            } else {
                frameToCenter.origin.x = 0
            }

            if frameToCenter.size.height < boundsSize.height {
                frameToCenter.origin.y = (boundsSize.height - frameToCenter.size.height) / 2
            } else {
                frameToCenter.origin.y = 0
            }

            imageView.frame = frameToCenter

            if let zoomScrollView = scrollView as? ZoomableScrollView {
                zoomScrollView.clampHorizontalOffset()

                let isZoomed = scrollView.zoomScale > scrollView.minimumZoomScale + 0.01
                // Keep the UIScrollView enabled at minimum zoom as well: the
                // dedicated page-pan recognizer lives on this view. Direction
                // and edge arbitration below decide whether its own pan or
                // page turning should handle a drag.
                zoomScrollView.isScrollEnabled = true
                zoomScrollView.bounces = !isZoomed

                // 通知外层缩放状态变化
                if isZoomed != lastIsZoomed {
                    lastIsZoomed = isZoomed
                    onZoomChanged?(isZoomed)
                }
            }
        }

        func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
            let isZoomed = scale > scrollView.minimumZoomScale + 0.01
            if let zoomScrollView = scrollView as? ZoomableScrollView {
                zoomScrollView.isScrollEnabled = true
                zoomScrollView.bounces = !isZoomed

                if isZoomed != lastIsZoomed {
                    lastIsZoomed = isZoomed
                    onZoomChanged?(isZoomed)
                }
            }
        }

        @objc func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
            guard let scrollView else { return }

            if scrollView.zoomScale > scrollView.minimumZoomScale + 0.01 {
                // 已放大 → 缩小回 1x (对齐 Android GalleryView: 双击回 fitScale)
                scrollView.setZoomScale(scrollView.minimumZoomScale, animated: true)
            } else {
                // 在点击位置放大到 2.5x (对齐 Android GalleryView 双击缩放目标)
                let pointInView = gesture.location(in: imageView)
                let targetScale: CGFloat = 2.5
                let zoomWidth = scrollView.bounds.width / targetScale
                let zoomHeight = scrollView.bounds.height / targetScale
                let zoomRect = CGRect(
                    x: pointInView.x - zoomWidth / 2,
                    y: pointInView.y - zoomHeight / 2,
                    width: zoomWidth,
                    height: zoomHeight
                )
                scrollView.zoom(to: zoomRect, animated: true)
            }
        }

        @objc func handleSingleTap(_ gesture: UITapGestureRecognizer) {
            guard let scrollView else { return }
            // 传入点击位置(相对于 scrollView 视口)和视口尺寸
            // 对齐 Android GalleryView.onSingleTapConfirmed: 由外层根据坐标判断区域
            let location = gesture.location(in: scrollView)
            let size = scrollView.bounds.size
            onSingleTap?(location, size)
        }

        @objc func handlePagePan(_ gesture: UIPanGestureRecognizer) {
            switch gesture.state {
            case .began:
                guard let pager = ancestorScrollView(from: gesture.view) else { return }
                activePagingScrollView = pager
                pagingStartOffset = pager.contentOffset

                // The dedicated recognizer drives the outer native pager.
                // Cancel its own pan recognizer so Simulator and real devices
                // cannot apply the same finger translation twice.
                pagingPanWasEnabled = pager.panGestureRecognizer.isEnabled
                pager.panGestureRecognizer.isEnabled = false

            case .changed:
                guard let pager = activePagingScrollView,
                      let startOffset = pagingStartOffset else { return }
                let translation = gesture.translation(in: pager).x
                var offset = startOffset
                offset.x = clampedOffsetX(startOffset.x - translation, in: pager)
                pager.setContentOffset(offset, animated: false)

            case .ended:
                if let pager = activePagingScrollView,
                   let startOffset = pagingStartOffset {
                    finishPagingGesture(gesture, pager: pager, startOffset: startOffset)
                } else {
                    performFallbackPageTurn(gesture)
                }
                clearPagingGestureState()

            case .cancelled, .failed:
                if let pager = activePagingScrollView,
                   let startOffset = pagingStartOffset {
                    pager.panGestureRecognizer.isEnabled = pagingPanWasEnabled
                    pager.setContentOffset(startOffset, animated: pageSwipeAnimationEnabled)
                }
                clearPagingGestureState()

            default:
                break
            }
        }

        private func finishPagingGesture(
            _ gesture: UIPanGestureRecognizer,
            pager: UIScrollView,
            startOffset: CGPoint
        ) {
            let translation = gesture.translation(in: pager).x
            let velocity = gesture.velocity(in: pager).x
            let pageWidth = max(1, pager.bounds.width)
            let shouldTurn = abs(translation) >= pageWidth * 0.18 || abs(velocity) >= 360

            pager.panGestureRecognizer.isEnabled = pagingPanWasEnabled
            guard shouldTurn else {
                pager.setContentOffset(startOffset, animated: pageSwipeAnimationEnabled)
                return
            }

            // 不再同时手动改 contentOffset 并等 SwiftUI 猜测落点。
            // 那会产生两个独立的页码真值，快速翻页/旋转时偶发
            // “画面一页、进度另一页”。现在手势只提交一次逻辑翻页，
            // 外层 scrollPosition 是唯一状态源，并从手指当前的部分位移继续吸附。
            let direction = abs(translation) > 8 ? translation : velocity
            if direction < 0 {
                onSwipeLeft?()
            } else {
                onSwipeRight?()
            }
        }

        private func performFallbackPageTurn(_ gesture: UIPanGestureRecognizer) {
            let translation = gesture.translation(in: gesture.view).x
            let velocity = gesture.velocity(in: gesture.view).x
            guard abs(translation) >= 44 || abs(velocity) >= 420 else { return }

            if translation < 0 || (translation == 0 && velocity < 0) {
                onSwipeLeft?()
            } else {
                onSwipeRight?()
            }
        }

        private func clampedOffsetX(_ proposedX: CGFloat, in scrollView: UIScrollView) -> CGFloat {
            let minimumX = -scrollView.adjustedContentInset.left
            let maximumX = max(
                minimumX,
                scrollView.contentSize.width - scrollView.bounds.width
                    + scrollView.adjustedContentInset.right
            )
            return min(maximumX, max(minimumX, proposedX))
        }

        private func clearPagingGestureState() {
            activePagingScrollView = nil
            pagingStartOffset = nil
            pagingPanWasEnabled = true
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard gestureRecognizer === pagePanGesture,
                  let pan = gestureRecognizer as? UIPanGestureRecognizer,
                  let scrollView
            else { return true }

            let velocity = pan.velocity(in: scrollView)
            guard abs(velocity.x) > abs(velocity.y) * 1.15 else { return false }

            // Preserve NavigationStack's native edge-swipe-to-go-back.
            if let window = scrollView.window {
                let location = pan.location(in: window)
                if location.x < 24, velocity.x > 0 { return false }
            }

            let maxOffsetX = max(0, scrollView.contentSize.width - scrollView.bounds.width)
            if maxOffsetX <= 1 { return true }

            let atLeftEdge = scrollView.contentOffset.x <= 1
            let atRightEdge = scrollView.contentOffset.x >= maxOffsetX - 1
            return (atLeftEdge && velocity.x > 0) || (atRightEdge && velocity.x < 0)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            // 未放大时，左右 30% 边缘区专用于即时单击翻页，禁止双击手势拦截，
            // 避免连续快速点击边缘翻页时误触发放大。
            guard gestureRecognizer === doubleTapGesture, let scrollView else { return true }
            let isAtMinZoom = scrollView.zoomScale <= scrollView.minimumZoomScale + 0.01
            if isAtMinZoom && scrollView.bounds.width > 0 {
                let relX = touch.location(in: scrollView).x / scrollView.bounds.width
                if relX < 0.30 || relX > 0.70 {
                    return false
                }
            }
            return true
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            guard gestureRecognizer === singleTapGesture,
                  otherGestureRecognizer === doubleTapGesture,
                  let scrollView else { return false }
            let isAtMinZoom = scrollView.zoomScale <= scrollView.minimumZoomScale + 0.01
            if isAtMinZoom && scrollView.bounds.width > 0 {
                let relX = gestureRecognizer.location(in: scrollView).x / scrollView.bounds.width
                if relX < 0.30 || relX > 0.70 {
                    return false
                }
            }
            return true
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            gestureRecognizer === pagePanGesture || otherGestureRecognizer === pagePanGesture
        }

        private func ancestorScrollView(from view: UIView?) -> UIScrollView? {
            var candidate = view?.superview
            while let current = candidate {
                if let scrollView = current as? UIScrollView {
                    return scrollView
                }
                candidate = current.superview
            }
            return nil
        }

    }
}

/// 自定义 UIScrollView — 实现完整的 ScaleMode 布局逻辑 (对齐 Android ImageView.setScaleOffset)
/// 未放大且无需横向平移时不拦截水平手势，让父级分页滚动正常翻页
class ZoomableScrollView: UIScrollView {
    /// 用于检测 bounds 是否变化，避免冗余布局
    var lastLayoutBoundsSize: CGSize = .zero
    /// 缩放模式 (对齐 Android ImageView.SCALE_*)
    var scaleMode: ScaleMode = .fit
    /// 起始位置 (对齐 Android ImageView.START_POSITION_*)
    var startPosition: StartPosition = .center
    /// Mirrors the representable option so gesture arbitration can happen in
    /// this UIScrollView subclass before its pan recognizer begins.
    var allowsHorizontalScrollAtMinZoom = false
    /// 是否需要在下次布局时应用起始位置
    var needsStartPositionApply = true

    private var isInLayout = false

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0 else { return }

        isInLayout = true
        defer {
            isInLayout = false
            clampHorizontalOffset()
        }

        // 仅在 1x (未缩放) 且 bounds 发生变化时重新计算
        guard zoomScale <= minimumZoomScale + 0.01 else {
            centerImageView()
            return
        }
        guard bounds.size != lastLayoutBoundsSize else { return }
        lastLayoutBoundsSize = bounds.size

        guard let imageView = viewWithTag(1001) as? UIImageView,
              let image = imageView.image else { return }
        let imgSize = image.size
        guard imgSize.width > 0, imgSize.height > 0 else { return }

        let wScale = bounds.width / imgSize.width
        let hScale = bounds.height / imgSize.height

        // 对齐 Android ImageView.setScaleOffset: 根据 scaleMode 计算缩放比例
        var fitScale: CGFloat
        switch scaleMode {
        case .origin:
            fitScale = 1.0
        case .fitWidth:
            fitScale = wScale
        case .fitHeight:
            fitScale = hScale
        case .fit:
            fitScale = min(wScale, hScale)
        case .fixed:
            fitScale = 1.0
        }

        let scaledW = imgSize.width * fitScale
        let scaledH = imgSize.height * fitScale

        // 先完成 imageView 与 contentSize 更新，再在 defer 中统一钳制一次偏移。
        imageView.frame = CGRect(x: 0, y: 0, width: scaledW, height: scaledH)
        contentSize = CGSize(width: scaledW, height: scaledH)

        // 居中或边缘对齐 (对齐 Android ImageView.adjustPosition)
        centerImageView()

        // 应用起始位置 (对齐 Android ImageView startPosition)
        if needsStartPositionApply {
            applyStartPosition(scaledW: scaledW, scaledH: scaledH)
            needsStartPositionApply = false
        }
    }

    /// 居中图片: 小于屏幕时居中，大于屏幕时对齐边缘 (对齐 Android ImageView.adjustPosition)
    private func centerImageView() {
        guard let imageView = viewWithTag(1001) as? UIImageView else { return }
        var f = imageView.frame
        f.origin.x = f.width < bounds.width ? (bounds.width - f.width) / 2 : 0
        f.origin.y = f.height < bounds.height ? (bounds.height - f.height) / 2 : 0
        imageView.frame = f
    }

    private var isClampingOffset = false

    /// 钳制水平偏移到有效范围，防止横向漂移/黑边 (对齐 Android: 图片不允许水平越界)
    func clampHorizontalOffset() {
        guard !isClampingOffset, !isInLayout else { return }
        let contentW = contentSize.width
        let boundsW = bounds.width
        guard contentW > 0 && boundsW > 0 else { return }

        var targetX = contentOffset.x
        if contentW <= boundsW + 1 {
            // 内容宽度 ≤ 视口: 锁定居中
            targetX = max(0, (contentW - boundsW) / 2)
        } else {
            // 放大时: 钳制到 [0, maxOffset]
            let maxX = contentW - boundsW
            targetX = min(max(0, targetX), maxX)
        }
        if abs(contentOffset.x - targetX) > 0.1 {
            isClampingOffset = true
            contentOffset.x = targetX
            isClampingOffset = false
        }
    }

    /// 设置初始滚动偏移 (对齐 Android ImageView startPosition 逻辑)
    private func applyStartPosition(scaledW: CGFloat, scaledH: CGFloat) {
        let maxOffsetX = max(0, scaledW - bounds.width)
        let maxOffsetY = max(0, scaledH - bounds.height)

        var offset: CGPoint
        switch startPosition {
        case .topLeft:
            offset = CGPoint(x: 0, y: 0)
        case .topRight:
            offset = CGPoint(x: maxOffsetX, y: 0)
        case .bottomLeft:
            offset = CGPoint(x: 0, y: maxOffsetY)
        case .bottomRight:
            offset = CGPoint(x: maxOffsetX, y: maxOffsetY)
        case .center:
            offset = CGPoint(x: maxOffsetX / 2, y: maxOffsetY / 2)
        }
        contentOffset = offset
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if let panGesture = gestureRecognizer as? UIPanGestureRecognizer {
            let velocity = panGesture.velocity(in: self)

            if zoomScale <= minimumZoomScale + 0.01 {
                // 1x 缩放时:
                // 允许从屏幕左边缘开始的右滑手势 (返回导航)
                if let window = self.window {
                    let locationInWindow = panGesture.location(in: window)
                    if locationInWindow.x < 30 && velocity.x > 0 && abs(velocity.x) > abs(velocity.y) {
                        return false
                    }
                }

                let isHorizontalPan = abs(velocity.x) > abs(velocity.y)
                if isHorizontalPan && !allowsHorizontalScrollAtMinZoom {
                    let maxOffsetX = max(0, contentSize.width - bounds.width)

                    // A fitted image has no horizontal work for its inner
                    // scroll view, so let the outer SwiftUI pager own the drag.
                    if maxOffsetX <= 1 {
                        return false
                    }

                    // For fit-height/original-size images, preserve panning in
                    // the middle but hand an outward drag to the pager once the
                    // corresponding image edge has been reached.
                    let atLeftEdge = contentOffset.x <= 1
                    let atRightEdge = contentOffset.x >= maxOffsetX - 1
                    let draggingRight = velocity.x > 0
                    let draggingLeft = velocity.x < 0
                    if (atLeftEdge && draggingRight) || (atRightEdge && draggingLeft) {
                        return false
                    }
                }
            } else {
                // 放大时: 图片已到达边缘且继续向外拖动 → 不拦截，让 TabView 翻页
                // 对齐 Android GalleryView: 放大时到达边缘可以翻页
                let isHorizontalPan = abs(velocity.x) > abs(velocity.y)
                if isHorizontalPan {
                    let atLeftEdge = contentOffset.x <= 0
                    let atRightEdge = contentOffset.x >= contentSize.width - bounds.width - 1
                    let panningLeft = velocity.x > 0   // 手指向右划 = 内容向左
                    let panningRight = velocity.x < 0  // 手指向左划 = 内容向右

                    // 在左边缘且向右划 → 上一页；在右边缘且向左划 → 下一页
                    if (atLeftEdge && panningLeft) || (atRightEdge && panningRight) {
                        return false
                    }
                }
            }
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }
}

#else

// MARK: - macOS 实现

struct ZoomableImageView: NSViewRepresentable {
    let image: NSImage
    let scaleMode: ScaleMode
    let startPosition: StartPosition
    var allowsHorizontalScrollAtMinZoom: Bool = false
    var backgroundColor: NSColor = .black
    var onSingleTap: ((CGPoint, CGSize) -> Void)?
    var onZoomChanged: ((Bool) -> Void)?
    var pageSwipeAnimationEnabled: Bool = true
    // Kept for a shared cross-platform call site. AppKit uses its existing
    // scroll-wheel/swipe navigator instead of these UIKit callbacks.
    var onSwipeLeft: (() -> Void)?
    var onSwipeRight: (() -> Void)?
    var onLongPress: ((NSPoint, NSView) -> Void)? = nil

    private static let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    private static func resolvedOpaqueSRGBCGColor(_ color: NSColor) -> CGColor {
        guard let srgb = color.usingColorSpace(.sRGB) else {
            return CGColor(colorSpace: srgbSpace, components: [0, 0, 0, 1]) ?? NSColor.black.cgColor
        }
        let a = max(0, min(1, srgb.alphaComponent))
        let components: [CGFloat] = [
            srgb.redComponent * a,
            srgb.greenComponent * a,
            srgb.blueComponent * a,
            1.0
        ]
        return CGColor(colorSpace: srgbSpace, components: components) ?? NSColor.black.cgColor
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onSingleTap: onSingleTap,
            onZoomChanged: onZoomChanged,
            onSwipeLeft: onSwipeLeft,
            onSwipeRight: onSwipeRight,
            onLongPress: onLongPress
        )
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView(frame: .zero)
        scrollView.wantsLayer = true
        scrollView.contentView.wantsLayer = true
        // 禁止 AppKit 自动把 NSScrollView 与窗口标题栏边缘效果耦合，彻底消除窗口模式翻页时标题栏闪烁。
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsetsZero
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.allowsMagnification = true
        scrollView.minMagnification = 1.0
        scrollView.maxMagnification = 5.0
        // 保持透明以透出底层统一的 SwiftUI ambientBackground，使 macOS 与 iOS 共享完全一致的柔和氛围色渐变。
        scrollView.drawsBackground = false
        scrollView.contentView.drawsBackground = false
        scrollView.layer?.isOpaque = false
        scrollView.layer?.backgroundColor = nil
        scrollView.contentView.layer?.isOpaque = false
        scrollView.contentView.layer?.backgroundColor = nil
        // 启用直接触摸与触控板事件，适配带触控屏的 MacBook Pro (ProLED XDR)
        scrollView.allowedTouchTypes = [.direct, .indirect]

        let imageView = NSImageView(image: image)
        imageView.wantsLayer = true
        imageView.layerContentsRedrawPolicy = .onSetNeedsDisplay
        // The frame below is the target display size. `.scaleNone` keeps
        // drawing the bitmap at its original size and makes "Fit" overflow.
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.animates = image.isAnimatedPlatformImage
        scrollView.documentView = imageView
        context.coordinator.imageView = imageView
        context.coordinator.scrollView = scrollView
        context.coordinator.scaleMode = scaleMode

        // 单击手势 — 左右边缘翻页区零延迟，中心与放大状态保留双击缩放
        let singleTap = NSClickGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleSingleTap(_:)))
        singleTap.numberOfClicksRequired = 1
        singleTap.delegate = context.coordinator
        context.coordinator.singleTapGesture = singleTap
        scrollView.addGestureRecognizer(singleTap)

        // 双击缩放手势
        let doubleTap = NSClickGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleDoubleTap(_:)))
        doubleTap.numberOfClicksRequired = 2
        doubleTap.delegate = context.coordinator
        context.coordinator.doubleTapGesture = doubleTap
        scrollView.addGestureRecognizer(doubleTap)

        // 横向滑动翻页手势（对齐 iOS 触摸翻页体验：未放大或在放大边缘向外滑即可翻页）
        let touchPan = NSPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTouchPan(_:)))
        touchPan.delegate = context.coordinator
        context.coordinator.touchPanGesture = touchPan
        scrollView.addGestureRecognizer(touchPan)

        // 长按手势（适配 MacBook Pro 触控屏：长按页面触发触感反馈并弹出图片操作菜单）
        let longPress = NSPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleLongPress(_:)))
        longPress.minimumPressDuration = 0.45
        longPress.allowableMovement = 10
        longPress.delaysPrimaryMouseButtonEvents = false
        longPress.delegate = context.coordinator
        context.coordinator.longPressGesture = longPress
        scrollView.addGestureRecognizer(longPress)

        // 监听窗口 resize → 重新布局图片
        scrollView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(
            context.coordinator,
            selector: #selector(Coordinator.frameDidChange(_:)),
            name: NSView.frameDidChangeNotification,
            object: scrollView
        )

        // 监听缩放变化 → 同步 isZoomed 状态
        NotificationCenter.default.addObserver(
            context.coordinator,
            selector: #selector(Coordinator.magnificationDidChange(_:)),
            name: NSScrollView.didEndLiveMagnifyNotification,
            object: scrollView
        )

        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let imageView = scrollView.documentView as? NSImageView else { return }
        let imageChanged = imageView.image !== image
        let needsLayout = imageChanged || context.coordinator.scaleMode != scaleMode
        if imageChanged {
            imageView.layer?.contents = nil
            imageView.image = image
            imageView.animates = image.isAnimatedPlatformImage
            scrollView.magnification = 1.0
            scrollView.contentView.scroll(to: .zero)
            scrollView.reflectScrolledClipView(scrollView.contentView)
            imageView.setNeedsDisplay(imageView.bounds)
            scrollView.contentView.setNeedsDisplay(scrollView.contentView.bounds)
        }
        context.coordinator.scaleMode = scaleMode
        context.coordinator.onSingleTap = onSingleTap
        context.coordinator.onZoomChanged = onZoomChanged
        context.coordinator.onSwipeLeft = onSwipeLeft
        context.coordinator.onSwipeRight = onSwipeRight
        context.coordinator.onLongPress = onLongPress
        if needsLayout {
            Self.layoutImageStatic(in: scrollView, imageView: imageView, scaleMode: scaleMode)
            context.coordinator.lastViewSize = scrollView.contentView.bounds.size
            imageView.setNeedsDisplay(imageView.bounds)
            scrollView.contentView.setNeedsDisplay(scrollView.contentView.bounds)
        }
    }

    /// 对齐 Android ImageView.setScaleOffset 的缩放布局
    static func layoutImageStatic(in scrollView: NSScrollView, imageView: NSImageView, scaleMode: ScaleMode) {
        guard let image = imageView.image else { return }
        let imgSize = image.size
        // Use the clip view rather than the outer scroll-view bounds. The
        // latter includes scroller/chrome space and can leave a fitted image a
        // few points larger than the actual visible viewport.
        let viewSize = scrollView.contentView.bounds.size
        guard imgSize.width > 0, imgSize.height > 0, viewSize.width > 0, viewSize.height > 0 else { return }

        let wScale = viewSize.width / imgSize.width
        let hScale = viewSize.height / imgSize.height

        var fitScale: CGFloat
        switch scaleMode {
        case .origin:    fitScale = 1.0
        case .fitWidth:  fitScale = wScale
        case .fitHeight: fitScale = hScale
        case .fit:       fitScale = min(wScale, hScale)
        case .fixed:     fitScale = 1.0
        }

        let scaledW = imgSize.width * fitScale
        let scaledH = imgSize.height * fitScale

        // Keep the document at least as large as the viewport. NSImageView
        // centres the proportional image when either fitted axis is smaller.
        imageView.frame = CGRect(
            origin: .zero,
            size: CGSize(
                width: max(viewSize.width, scaledW),
                height: max(viewSize.height, scaledH)
            )
        )
    }

    class Coordinator: NSObject, NSGestureRecognizerDelegate {
        weak var imageView: NSImageView?
        weak var scrollView: NSScrollView?
        weak var singleTapGesture: NSClickGestureRecognizer?
        weak var doubleTapGesture: NSClickGestureRecognizer?
        weak var touchPanGesture: NSPanGestureRecognizer?
        weak var longPressGesture: NSPressGestureRecognizer?
        var onSingleTap: ((CGPoint, CGSize) -> Void)?
        var onZoomChanged: ((Bool) -> Void)?
        var onSwipeLeft: (() -> Void)?
        var onSwipeRight: (() -> Void)?
        var onLongPress: ((NSPoint, NSView) -> Void)?
        var scaleMode: ScaleMode = .fit
        var lastViewSize: CGSize = .zero
        var lastBackgroundCGColor: CGColor?
        private var didTriggerSwipeInCurrentPan = false

        init(
            onSingleTap: ((CGPoint, CGSize) -> Void)?,
            onZoomChanged: ((Bool) -> Void)?,
            onSwipeLeft: (() -> Void)?,
            onSwipeRight: (() -> Void)?,
            onLongPress: ((NSPoint, NSView) -> Void)? = nil
        ) {
            self.onSingleTap = onSingleTap
            self.onZoomChanged = onZoomChanged
            self.onSwipeLeft = onSwipeLeft
            self.onSwipeRight = onSwipeRight
            self.onLongPress = onLongPress
        }

        deinit {
            NotificationCenter.default.removeObserver(self)
        }

        /// 窗口尺寸变化时重新布局图片
        @objc func frameDidChange(_ notification: Notification) {
            guard let scrollView, let imageView else { return }
            let newSize = scrollView.contentView.bounds.size
            guard newSize != lastViewSize, newSize.width > 0, newSize.height > 0 else { return }
            lastViewSize = newSize
            // 重新布局 (reset magnification 以适应新窗口尺寸)
            scrollView.magnification = 1.0
            ZoomableImageView.layoutImageStatic(in: scrollView, imageView: imageView, scaleMode: scaleMode)
            onZoomChanged?(false)
        }

        /// 缩放结束时同步 isZoomed 状态
        @objc func magnificationDidChange(_ notification: Notification) {
            guard let scrollView else { return }
            onZoomChanged?(scrollView.magnification > 1.1)
        }

        @objc func handleDoubleTap(_ gesture: NSClickGestureRecognizer) {
            guard let scrollView else { return }
            let timing = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
            if scrollView.magnification > 1.1 {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.28
                    ctx.timingFunction = timing
                    scrollView.animator().magnification = 1.0
                }
                onZoomChanged?(false)
            } else {
                let point = gesture.location(in: scrollView.documentView)
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.28
                    ctx.timingFunction = timing
                    scrollView.animator().setMagnification(2.5, centeredAt: point)
                }
                onZoomChanged?(true)
            }
        }

        @objc func handleSingleTap(_ gesture: NSClickGestureRecognizer) {
            guard let scrollView else { return }
            let location = gesture.location(in: scrollView)
            let size = scrollView.bounds.size
            // macOS 坐标原点在左下角，翻转 Y 轴以匹配 iOS (左上角原点)
            let flippedLocation = CGPoint(x: location.x, y: size.height - location.y)
            onSingleTap?(flippedLocation, size)
        }

        @objc func handleTouchPan(_ gesture: NSPanGestureRecognizer) {
            guard let scrollView else { return }
            switch gesture.state {
            case .began:
                didTriggerSwipeInCurrentPan = false
            case .ended:
                guard !didTriggerSwipeInCurrentPan else { return }
                let translation = gesture.translation(in: scrollView)
                let velocity = gesture.velocity(in: scrollView)
                guard abs(translation.x) > abs(translation.y) * 1.15 else { return }
                let threshold = max(48, scrollView.bounds.width * 0.14)
                guard abs(translation.x) >= threshold || abs(velocity.x) >= 360 else { return }
                didTriggerSwipeInCurrentPan = true
                let direction = abs(translation.x) > 8 ? translation.x : velocity.x
                if direction < 0 {
                    onSwipeLeft?()
                } else {
                    onSwipeRight?()
                }
            default:
                break
            }
        }

        @objc func handleLongPress(_ gesture: NSPressGestureRecognizer) {
            guard gesture.state == .began,
                  let scrollView else { return }
            let locationInView = gesture.location(in: scrollView)
            NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
            if let onLongPress {
                onLongPress(locationInView, scrollView)
                return
            }
            guard let window = scrollView.window else { return }
            let locationInWindow = scrollView.convert(locationInView, to: nil)
            if let event = NSEvent.mouseEvent(
                with: .rightMouseDown,
                location: locationInWindow,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 0,
                clickCount: 1,
                pressure: 1.0
            ) {
                scrollView.rightMouseDown(with: event)
            }
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: NSGestureRecognizer) -> Bool {
            guard let scrollView else { return true }
            let isAtMinZoom = scrollView.magnification <= 1.05

            if gestureRecognizer === doubleTapGesture, isAtMinZoom, scrollView.bounds.width > 0 {
                // 未放大时，左右 30% 边缘区专用于即时单击翻页，禁止双击手势拦截。
                let relX = gestureRecognizer.location(in: scrollView).x / scrollView.bounds.width
                if relX < 0.30 || relX > 0.70 {
                    return false
                }
            }

            if gestureRecognizer === touchPanGesture {
                guard (onSwipeLeft != nil || onSwipeRight != nil),
                      let pan = gestureRecognizer as? NSPanGestureRecognizer else {
                    return false
                }
                let velocity = pan.velocity(in: scrollView)
                guard abs(velocity.x) > abs(velocity.y) * 1.15 else { return false }
                if isAtMinZoom { return true }

                // 放大状态下滑动到左右边缘继续向外滑时允许翻页（对齐 iOS）
                let visibleRect = scrollView.documentVisibleRect
                let docWidth = scrollView.documentView?.bounds.width ?? 0
                let atLeftEdge = visibleRect.minX <= 2
                let atRightEdge = visibleRect.maxX >= docWidth - 2
                return (atLeftEdge && velocity.x > 0) || (atRightEdge && velocity.x < 0)
            }

            return true
        }
    }
}

#endif
