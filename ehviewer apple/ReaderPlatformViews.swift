//
//  ReaderPlatformViews.swift
//  ehviewer apple
//
//  阅读器平台桥接视图（窗口解析、边缘侧滑返回、滚轮翻页与亮度控制）
//

import SwiftUI
#if os(macOS)
import AppKit
import CoreImage
#else
import UIKit
#endif

#if os(macOS)
/// Resolves the NSWindow hosting the reader so full-screen commands target the
/// correct window even when several application windows are open.
struct ReaderWindowAccessor: NSViewRepresentable {
    let onResolve: @MainActor (NSWindow?) -> Void

    final class Coordinator {
        weak var lastWindow: NSWindow?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        Task { @MainActor in
            let window = view.window
            context.coordinator.lastWindow = window
            onResolve(window)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        let window = nsView.window
        guard window !== context.coordinator.lastWindow else { return }
        context.coordinator.lastWindow = window
        Task { @MainActor in
            onResolve(window)
        }
    }
}
#endif


// Perf P0-2: PageOffsetPreferenceKey 已移除 — 改用 .scrollPosition(id:) 追踪页码

// MARK: - Edge Swipe Dismiss (iOS fullScreenCover 边缘侧滑返回)

#if os(iOS)
/// UIScreenEdgePanGestureRecognizer — 在 fullScreenCover 中实现原生边缘右滑返回
/// fullScreenCover 无 UINavigationController，需要自行添加手势
struct EdgeSwipeDismissView: UIViewRepresentable {
    let onDismiss: () -> Void

    func makeUIView(context: Context) -> UIView {
        let view = EdgeSwipeGestureView()
        let edgeGesture = UIScreenEdgePanGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleEdgePan(_:))
        )
        edgeGesture.edges = .left
        // 降低手势优先级，避免与 TabView 滑动冲突
        edgeGesture.delegate = context.coordinator
        view.addGestureRecognizer(edgeGesture)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.onDismiss = onDismiss
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onDismiss: onDismiss)
    }

    /// 透明视图，仅在左边缘 30pt 内响应触摸
    class EdgeSwipeGestureView: UIView {
        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            // 只拦截左边缘 30pt 的触摸
            if point.x < 30 {
                return self
            }
            return nil
        }
    }

    class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var onDismiss: () -> Void
        private weak var activeContainerView: UIView?

        init(onDismiss: @escaping () -> Void) {
            self.onDismiss = onDismiss
        }

        private func hostContainerView(from gestureView: UIView?) -> UIView? {
            guard let gestureView else { return nil }
            var fallbackView: UIView?
            for responder in sequence(first: gestureView as UIResponder, next: \.next) {
                guard let vc = responder as? UIViewController,
                      vc.presentingViewController != nil else { continue }
                if vc.parent == nil {
                    return vc.view
                }
                if fallbackView == nil {
                    fallbackView = vc.view
                }
            }
            return fallbackView
        }

        private func springResetContainer(_ containerView: UIView?) {
            guard let containerView else { return }
            UIView.animate(
                withDuration: 0.28,
                delay: 0,
                usingSpringWithDamping: 0.86,
                initialSpringVelocity: 0
            ) {
                containerView.transform = .identity
                containerView.layer.cornerRadius = 0
                containerView.clipsToBounds = false
            }
        }

        @objc func handleEdgePan(_ gesture: UIScreenEdgePanGestureRecognizer) {
            let containerView = activeContainerView ?? hostContainerView(from: gesture.view)
            let referenceView = containerView?.superview ?? gesture.view?.window ?? gesture.view
            let translation = gesture.translation(in: referenceView)
            let velocity = gesture.velocity(in: referenceView)

            switch gesture.state {
            case .began:
                activeContainerView = containerView
                fallthrough
            case .changed:
                guard !UIAccessibility.isReduceMotionEnabled, let containerView else { return }
                let tx = max(0, translation.x)
                let progress = min(1.0, tx / 240.0)
                containerView.transform = CGAffineTransform(
                    translationX: tx * 0.55,
                    y: translation.y * 0.12
                ).scaledBy(
                    x: 1.0 - progress * 0.10,
                    y: 1.0 - progress * 0.10
                )
                containerView.layer.cornerRadius = progress * 32
                containerView.layer.cornerCurve = .continuous
                containerView.clipsToBounds = progress > 0.01
            case .ended:
                activeContainerView = nil
                if translation.x > 85 || velocity.x > 500 {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    onDismiss()
                    if let containerView {
                        Task { @MainActor [weak containerView] in
                            try? await Task.sleep(for: .milliseconds(350))
                            guard let containerView, containerView.window != nil else { return }
                            containerView.transform = .identity
                            containerView.layer.cornerRadius = 0
                            containerView.clipsToBounds = false
                        }
                    }
                } else {
                    springResetContainer(containerView)
                }
            case .cancelled, .failed:
                activeContainerView = nil
                springResetContainer(containerView)
            default:
                break
            }
        }

        // 允许与其他手势同时识别
        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            return false
        }
    }
}
#endif

// MARK: - macOS Scroll Wheel Page Navigator

#if os(macOS)
/// 翻页覆盖层中单个页面的内容快照（支持高清正图、模糊缩略图占位与各自氛围背景色）。
struct ReaderPageLayerContent {
    let image: NSImage?
    let isBlurredThumbnail: Bool
    let backdropColor: NSColor

    static let empty = ReaderPageLayerContent(image: nil, isBlurredThumbnail: false, backdropColor: .black)
}

/// 非 @Observable 协调器：供键盘/点击/按钮等程序化翻页直接驱动 GPU CoreAnimation 滑动动画，
/// 避免额外 SwiftUI 状态刷新。
@MainActor
final class MacOSPageTurnCoordinator {
    fileprivate weak var view: ScrollWheelPageNavigator.ScrollWheelCaptureView?

    /// 以 GPU 弹簧动画执行翻页。slideDirection: -1 表示页面向左滑出（露出右侧页），+1 表示向右滑出（露出左侧页）。
    /// 若当前无法动画（例如已缩放或未附加视图），直接执行 commit。
    func performAnimatedTurn(slideDirection: Int, commit: @escaping () -> Void) {
        guard let view else {
            commit()
            return
        }
        view.triggerProgrammaticTurn(slideDirection: slideDirection, commit: commit)
    }
}

/// macOS 滚轮翻页 — 累积 deltaY 超过阈值翻页
struct ScrollWheelPageNavigator: NSViewRepresentable {
    let pageToken: Int
    let currentContent: ReaderPageLayerContent
    let leftContent: ReaderPageLayerContent
    let rightContent: ReaderPageLayerContent
    let hasLeftNeighbor: Bool
    let hasRightNeighbor: Bool
    let pageAnimationEnabled: Bool
    let turnCoordinator: MacOSPageTurnCoordinator
    let onNext: () -> Void
    let onPrevious: () -> Void
    let onSwipeLeft: (_ animated: Bool) -> Void
    let onSwipeRight: (_ animated: Bool) -> Void
    let onSingleTap: (CGPoint, CGSize) -> Void
    var onLongPress: ((NSPoint, NSView) -> Void)? = nil
    var onDragOverlayActiveChanged: ((Bool) -> Void)? = nil
    let isZoomed: Bool

    func makeNSView(context: Context) -> ScrollWheelCaptureView {
        let view = ScrollWheelCaptureView()
        applyProperties(to: view)
        return view
    }

    func updateNSView(_ nsView: ScrollWheelCaptureView, context: Context) {
        applyProperties(to: nsView)
    }

    private func applyProperties(to view: ScrollWheelCaptureView) {
        let pageChanged = view.pageToken != pageToken
        view.pageToken = pageToken
        view.currentContent = currentContent
        view.leftContent = leftContent
        view.rightContent = rightContent
        view.hasLeftNeighbor = hasLeftNeighbor
        view.hasRightNeighbor = hasRightNeighbor
        view.pageAnimationEnabled = pageAnimationEnabled
        view.onNext = onNext
        view.onPrevious = onPrevious
        view.onSwipeLeft = onSwipeLeft
        view.onSwipeRight = onSwipeRight
        view.onSingleTap = onSingleTap
        view.onLongPress = onLongPress
        view.onDragOverlayActiveChanged = onDragOverlayActiveChanged
        view.isZoomed = isZoomed
        turnCoordinator.view = view

        if pageChanged {
            view.handlePageCommitted()
        }
    }

    class ScrollWheelCaptureView: NSView {
        var pageToken: Int = -1
        var currentContent: ReaderPageLayerContent = .empty
        var leftContent: ReaderPageLayerContent = .empty
        var rightContent: ReaderPageLayerContent = .empty
        var hasLeftNeighbor: Bool = false
        var hasRightNeighbor: Bool = false
        var pageAnimationEnabled: Bool = true
        var onNext: (() -> Void)?
        var onPrevious: (() -> Void)?
        var onSwipeLeft: ((_ animated: Bool) -> Void)?
        var onSwipeRight: ((_ animated: Bool) -> Void)?
        var onSingleTap: ((CGPoint, CGSize) -> Void)?
        var onLongPress: ((NSPoint, NSView) -> Void)?
        var onDragOverlayActiveChanged: ((Bool) -> Void)?
        var isZoomed: Bool = false

        private static let blurredThumbnailCache: NSCache<NSImage, CGImage> = {
            let cache = NSCache<NSImage, CGImage>()
            cache.countLimit = 24
            return cache
        }()
        private static let blurCIContext = CIContext(options: [.useSoftwareRenderer: false])

        private var accumulatedVerticalDelta: CGFloat = 0
        private var accumulatedHorizontalDelta: CGFloat = 0
        private let wheelThreshold: CGFloat = 56
        private let trackpadFirstTurnThreshold: CGFloat = 46
        private let trackpadContinuousTurnThreshold: CGFloat = 140
        private let trackpadContinuousCooldown: TimeInterval = 0.28
        private let pageGap: CGFloat = 16
        private var lastScrollTime: Date = .distantPast
        private var hasTurnedPageInCurrentGesture = false
        private var isTrackingTrackpadHorizontal = false
        private var lastTrackpadTurnTimestamp: TimeInterval = 0
        private var pressStartLocationInWindow: NSPoint?
        private var pressStartTimestamp: TimeInterval = 0
        private var longPressTimer: Timer?
        private var didTriggerLongPress = false
        private var didStartHorizontalDrag = false

        // 纯 GPU CoreAnimation 拖拽层：拖拽与翻页动画全程仅修改 CALayer transform，
        // 零 SwiftUI 状态更新、零 NSView frame 变更，锁定满帧跟手体验。
        private let dragBackdropLayer = CALayer()
        private let dragTrackLayer = CALayer()
        private let leftPageLayer = CALayer()
        private let currentPageLayer = CALayer()
        private let rightPageLayer = CALayer()
        private var isDragOverlayActive = false
        private var awaitingPageCommit = false
        private var currentDragOffset: CGFloat = 0
        private var pendingTurnCommit: (() -> Void)? = nil
        private var animationGeneration: Int = 0

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            setupDragLayers()
        }

        required init?(coder: NSCoder) {
            super.init(coder: coder)
            setupDragLayers()
        }

        private func setupDragLayers() {
            wantsLayer = true
            // 滑动层保持完全透明，直接叠加在统一平滑渐变的 ambientBackground 之上（对齐 iOS 视觉体验）。
            dragBackdropLayer.isHidden = true
            dragBackdropLayer.isOpaque = false
            dragBackdropLayer.backgroundColor = nil
            dragBackdropLayer.masksToBounds = true
            dragBackdropLayer.actions = [
                "hidden": NSNull(),
                "bounds": NSNull(),
                "position": NSNull()
            ]

            dragTrackLayer.masksToBounds = false
            dragTrackLayer.actions = [
                "transform": NSNull(),
                "bounds": NSNull(),
                "position": NSNull()
            ]
            if dragTrackLayer.superlayer !== dragBackdropLayer {
                dragBackdropLayer.addSublayer(dragTrackLayer)
            }

            for pageLayer in [leftPageLayer, currentPageLayer, rightPageLayer] {
                pageLayer.contentsGravity = .resizeAspect
                pageLayer.isOpaque = false
                pageLayer.backgroundColor = nil
                pageLayer.masksToBounds = true
                pageLayer.actions = [
                    "position": NSNull(),
                    "bounds": NSNull(),
                    "transform": NSNull(),
                    "contents": NSNull(),
                    "opacity": NSNull()
                ]
                if pageLayer.superlayer !== dragTrackLayer {
                    dragTrackLayer.addSublayer(pageLayer)
                }
            }

            ensureDragLayersAttached()
        }

        private func ensureDragLayersAttached() {
            if !wantsLayer { wantsLayer = true }
            guard let rootLayer = layer else { return }
            rootLayer.masksToBounds = true
            if dragBackdropLayer.superlayer !== rootLayer {
                rootLayer.addSublayer(dragBackdropLayer)
            }
        }

        private static let srgbColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

        private func resolvedOpaqueCGColor(_ color: NSColor) -> CGColor {
            guard let srgb = color.usingColorSpace(.sRGB) else {
                return CGColor(colorSpace: Self.srgbColorSpace, components: [0, 0, 0, 1]) ?? NSColor.black.cgColor
            }
            let a = max(0, min(1, srgb.alphaComponent))
            let components: [CGFloat] = [
                srgb.redComponent * a,
                srgb.greenComponent * a,
                srgb.blueComponent * a,
                1.0
            ]
            return CGColor(colorSpace: Self.srgbColorSpace, components: components) ?? NSColor.black.cgColor
        }

        override func layout() {
            super.layout()
            ensureDragLayersAttached()
            if isDragOverlayActive {
                layoutDragLayers()
            }
        }

        private var pageStride: CGFloat {
            max(1, bounds.width) + pageGap
        }

        private func layoutDragLayers() {
            let b = bounds
            let stride = b.width + pageGap
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            dragBackdropLayer.frame = b
            dragTrackLayer.frame = b
            leftPageLayer.frame = CGRect(x: -stride, y: 0, width: b.width, height: b.height)
            currentPageLayer.frame = CGRect(x: 0, y: 0, width: b.width, height: b.height)
            rightPageLayer.frame = CGRect(x: stride, y: 0, width: b.width, height: b.height)
            CATransaction.commit()
        }

        private func cgImage(from image: NSImage?) -> CGImage? {
            guard let image else { return nil }
            var rect = CGRect(origin: .zero, size: image.size)
            return image.cgImage(forProposedRect: &rect, context: nil, hints: nil)
        }

        private func blurredThumbnailCGImage(from image: NSImage?) -> CGImage? {
            guard let image else { return nil }
            if let cached = Self.blurredThumbnailCache.object(forKey: image) {
                return cached
            }
            guard let sourceCG = cgImage(from: image) else { return nil }
            let ciImage = CIImage(cgImage: sourceCG)
            let extent = ciImage.extent
            // 仅做与 pageLoadingIndicator 对齐的高斯模糊；亮度通过 CALayer.opacity = 0.55
            // 与 SwiftUI 的 .opacity(0.55) 使用完全一致的透明合成，彻底消除翻页前后亮度差异。
            let radius = max(2.5, min(6.5, min(extent.width, extent.height) * 0.024))
            let blurred = ciImage
                .clampedToExtent()
                .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius])
                .cropped(to: extent)
            guard let result = Self.blurCIContext.createCGImage(blurred, from: extent) else {
                return sourceCG
            }
            Self.blurredThumbnailCache.setObject(result, forKey: image)
            return result
        }

        private func resolvedLayerImage(for content: ReaderPageLayerContent) -> CGImage? {
            content.isBlurredThumbnail
                ? blurredThumbnailCGImage(from: content.image)
                : cgImage(from: content.image)
        }

        private func beginDragOverlayIfNeeded() {
            ensureDragLayersAttached()
            guard !isDragOverlayActive else { return }
            isDragOverlayActive = true
            awaitingPageCommit = false
            let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for pageLayer in [leftPageLayer, currentPageLayer, rightPageLayer] {
                pageLayer.contentsScale = scale
            }
            currentPageLayer.contents = resolvedLayerImage(for: currentContent)
            currentPageLayer.opacity = currentContent.isBlurredThumbnail ? 0.55 : 1.0
            leftPageLayer.contents = hasLeftNeighbor ? resolvedLayerImage(for: leftContent) : nil
            leftPageLayer.opacity = (hasLeftNeighbor && leftContent.isBlurredThumbnail) ? 0.55 : 1.0
            rightPageLayer.contents = hasRightNeighbor ? resolvedLayerImage(for: rightContent) : nil
            rightPageLayer.opacity = (hasRightNeighbor && rightContent.isBlurredThumbnail) ? 0.55 : 1.0
            layoutDragLayers()
            dragTrackLayer.removeAllAnimations()
            dragTrackLayer.transform = CATransform3DIdentity
            dragBackdropLayer.isHidden = false
            CATransaction.commit()
            currentDragOffset = 0
            onDragOverlayActiveChanged?(true)
        }

        private func setDragOffset(_ rawDx: CGFloat) {
            beginDragOverlayIfNeeded()
            let dx: CGFloat
            if (rawDx > 0 && !hasLeftNeighbor) || (rawDx < 0 && !hasRightNeighbor) {
                dx = rawDx * 0.22
            } else {
                dx = rawDx
            }
            currentDragOffset = dx
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            dragTrackLayer.transform = CATransform3DMakeTranslation(dx, 0, 0)
            CATransaction.commit()
        }

        private func hideDragOverlay() {
            let wasActive = isDragOverlayActive
            isDragOverlayActive = false
            awaitingPageCommit = false
            currentDragOffset = 0
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            dragTrackLayer.removeAllAnimations()
            dragTrackLayer.transform = CATransform3DIdentity
            dragBackdropLayer.isHidden = true
            leftPageLayer.contents = nil
            currentPageLayer.contents = nil
            rightPageLayer.contents = nil
            CATransaction.commit()
            if wasActive {
                onDragOverlayActiveChanged?(false)
            }
        }

        func handlePageCommitted() {
            guard awaitingPageCommit else { return }
            awaitingPageCommit = false
            let gen = animationGeneration
            // 必须异步通知 SwiftUI 恢复底层新页可见性，避免在 updateNSView 视图更新周期内同步修改 @State；
            // 再延后一帧撤下 GPU 滑动层，保证零闪烁无缝衔接。
            DispatchQueue.main.async { [weak self] in
                guard let self, self.animationGeneration == gen, !self.awaitingPageCommit else { return }
                self.onDragOverlayActiveChanged?(false)
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.animationGeneration == gen, !self.awaitingPageCommit else { return }
                    self.hideDragOverlay()
                }
            }
        }

        private func commitPendingTurnIfNeeded() {
            guard let commit = pendingTurnCommit else {
                if awaitingPageCommit {
                    hideDragOverlay()
                }
                return
            }
            pendingTurnCommit = nil
            animationGeneration &+= 1
            hideDragOverlay()
            commit()
        }

        func triggerProgrammaticTurn(slideDirection: Int, commit: @escaping () -> Void) {
            commitPendingTurnIfNeeded()
            guard pageAnimationEnabled,
                  !isZoomed,
                  bounds.width > 1,
                  !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
                commit()
                return
            }
            let canTurn = slideDirection < 0 ? hasRightNeighbor : hasLeftNeighbor
            guard canTurn else {
                commit()
                return
            }
            let targetX = slideDirection < 0 ? -pageStride : pageStride
            animateDragLayer(to: targetX, initialVelocityPointsPerSecond: 0, commit: commit)
        }

        private func animateDragLayer(
            to targetX: CGFloat,
            initialVelocityPointsPerSecond: CGFloat = 0,
            commit: (() -> Void)?
        ) {
            if !pageAnimationEnabled
                || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                || abs(currentDragOffset - targetX) < 1 {
                hideDragOverlay()
                commit?()
                return
            }

            beginDragOverlayIfNeeded()
            pendingTurnCommit = commit
            animationGeneration &+= 1
            let gen = animationGeneration

            let fromX = currentDragOffset
            let remainingDistance = targetX - fromX
            let fromTransform = CATransform3DMakeTranslation(fromX, 0, 0)
            let toTransform = CATransform3DMakeTranslation(targetX, 0, 0)

            let spring = CASpringAnimation(keyPath: "transform")
            spring.fromValue = NSValue(caTransform3D: fromTransform)
            spring.toValue = NSValue(caTransform3D: toTransform)
            spring.mass = 1.0
            spring.stiffness = 340
            spring.damping = 36
            if abs(remainingDistance) > 1 {
                let normalizedVelocity = initialVelocityPointsPerSecond / remainingDistance
                spring.initialVelocity = max(-14, min(14, normalizedVelocity))
            } else {
                spring.initialVelocity = 0
            }
            spring.duration = min(0.32, max(0.18, spring.settlingDuration * 0.72))

            CATransaction.begin()
            CATransaction.setCompletionBlock { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.animationGeneration == gen else { return }
                    let pending = self.pendingTurnCommit
                    self.pendingTurnCommit = nil
                    if let pending {
                        self.awaitingPageCommit = true
                        pending()
                        // 兜底定时器：若目标页与当前 token 相同或延迟渲染，确保不会滞留覆盖层。
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
                            guard let self, self.animationGeneration == gen else { return }
                            if self.isDragOverlayActive {
                                self.hideDragOverlay()
                            }
                        }
                    } else {
                        self.hideDragOverlay()
                    }
                }
            }
            dragTrackLayer.transform = toTransform
            dragTrackLayer.add(spring, forKey: "pageTurn")
            CATransaction.commit()
            currentDragOffset = targetX
        }

        override func scrollWheel(with event: NSEvent) {
            guard !isZoomed else {
                super.scrollWheel(with: event)
                return
            }

            // 忽略抬手后的惯性滚轮事件，避免惯性尾波导致失控连翻。
            if !event.momentumPhase.isEmpty {
                return
            }

            let delta = event.scrollingDeltaY
            let horizontalDelta = event.scrollingDeltaX

            // 触控板双指横向手势：起手跟手露出下一页预览；超过首翻阈值立即平滑翻页；
            // 若手指不抬起继续滑动，需达到更高的连续翻页阈值与冷却时间后再翻下一页。
            if event.hasPreciseScrollingDeltas,
               (isTrackingTrackpadHorizontal
                || ((event.phase.contains(.began) || event.phase.contains(.changed))
                    && abs(horizontalDelta) > abs(delta))) {
                if event.phase.contains(.began) || !isTrackingTrackpadHorizontal {
                    commitPendingTurnIfNeeded()
                    isTrackingTrackpadHorizontal = true
                    accumulatedHorizontalDelta = 0
                    hasTurnedPageInCurrentGesture = false
                    lastTrackpadTurnTimestamp = 0
                }
                if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
                    let shouldResetPreview = !hasTurnedPageInCurrentGesture || abs(accumulatedHorizontalDelta) > 1
                    isTrackingTrackpadHorizontal = false
                    accumulatedHorizontalDelta = 0
                    hasTurnedPageInCurrentGesture = false
                    if shouldResetPreview && pendingTurnCommit == nil && !awaitingPageCommit {
                        animateDragLayer(to: 0, commit: nil)
                    }
                    return
                }
                accumulatedHorizontalDelta += horizontalDelta
                let requiredDistance = hasTurnedPageInCurrentGesture
                    ? trackpadContinuousTurnThreshold
                    : trackpadFirstTurnThreshold
                let cooldownPassed = !hasTurnedPageInCurrentGesture
                    || (event.timestamp - lastTrackpadTurnTimestamp) >= trackpadContinuousCooldown
                if abs(accumulatedHorizontalDelta) >= requiredDistance && cooldownPassed {
                    let swipeLeft = accumulatedHorizontalDelta < 0
                    hasTurnedPageInCurrentGesture = true
                    lastTrackpadTurnTimestamp = event.timestamp
                    accumulatedHorizontalDelta = 0
                    commitPendingTurnIfNeeded()
                    let canTurn = swipeLeft ? hasRightNeighbor : hasLeftNeighbor
                    if canTurn {
                        let targetX = swipeLeft ? -pageStride : pageStride
                        animateDragLayer(
                            to: targetX,
                            initialVelocityPointsPerSecond: horizontalDelta * 28,
                            commit: { [weak self] in
                                if swipeLeft {
                                    self?.onSwipeLeft?(false)
                                } else {
                                    self?.onSwipeRight?(false)
                                }
                            }
                        )
                    } else {
                        animateDragLayer(to: 0, commit: nil)
                    }
                } else if pendingTurnCommit == nil && !awaitingPageCommit {
                    let previewScale: CGFloat = hasTurnedPageInCurrentGesture ? 0.35 : 1.0
                    setDragOffset(accumulatedHorizontalDelta * previewScale)
                }
                return
            }

            let now = Date()
            if event.phase.contains(.began) || now.timeIntervalSince(lastScrollTime) > 0.35 {
                accumulatedVerticalDelta = 0
                accumulatedHorizontalDelta = 0
                hasTurnedPageInCurrentGesture = false
            }
            lastScrollTime = now

            if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
                accumulatedVerticalDelta = 0
                accumulatedHorizontalDelta = 0
                hasTurnedPageInCurrentGesture = false
                return
            }

            guard !hasTurnedPageInCurrentGesture else { return }

            if abs(horizontalDelta) > abs(delta) {
                accumulatedHorizontalDelta += horizontalDelta
                if accumulatedHorizontalDelta > wheelThreshold {
                    hasTurnedPageInCurrentGesture = true
                    triggerProgrammaticTurn(slideDirection: 1) { [weak self] in
                        self?.onSwipeRight?(false)
                    }
                } else if accumulatedHorizontalDelta < -wheelThreshold {
                    hasTurnedPageInCurrentGesture = true
                    triggerProgrammaticTurn(slideDirection: -1) { [weak self] in
                        self?.onSwipeLeft?(false)
                    }
                }
                return
            }

            accumulatedVerticalDelta += delta

            if accumulatedVerticalDelta > wheelThreshold {
                hasTurnedPageInCurrentGesture = true
                onPrevious?()
            } else if accumulatedVerticalDelta < -wheelThreshold {
                hasTurnedPageInCurrentGesture = true
                onNext?()
            }
        }

        override func swipe(with event: NSEvent) {
            let now = Date()
            if event.phase.contains(.began) || now.timeIntervalSince(lastScrollTime) > 0.45 {
                hasTurnedPageInCurrentGesture = false
            }
            lastScrollTime = now
            guard !hasTurnedPageInCurrentGesture else { return }
            hasTurnedPageInCurrentGesture = true
            if event.deltaX > 0 {
                triggerProgrammaticTurn(slideDirection: 1) { [weak self] in
                    self?.onSwipeRight?(false)
                }
            } else if event.deltaX < 0 {
                triggerProgrammaticTurn(slideDirection: -1) { [weak self] in
                    self?.onSwipeLeft?(false)
                }
            }
        }

        override func mouseDown(with event: NSEvent) {
            cancelLongPressTimer()
            didTriggerLongPress = false
            didStartHorizontalDrag = false

            guard event.clickCount == 1 else {
                pressStartLocationInWindow = nil
                super.mouseDown(with: event)
                return
            }
            let startPoint = event.locationInWindow
            pressStartLocationInWindow = startPoint
            pressStartTimestamp = event.timestamp

            let timer = Timer(timeInterval: 0.45, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self,
                          let start = self.pressStartLocationInWindow,
                          !self.didStartHorizontalDrag else { return }
                    self.didTriggerLongPress = true
                    self.cancelLongPressTimer()
                    let localPoint = self.convert(start, from: nil)
                    NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
                    self.onLongPress?(localPoint, self)
                }
            }
            longPressTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        }

        override func mouseDragged(with event: NSEvent) {
            guard let start = pressStartLocationInWindow else {
                super.mouseDragged(with: event)
                return
            }
            let dx = event.locationInWindow.x - start.x
            let dy = event.locationInWindow.y - start.y
            if hypot(dx, dy) > 10 {
                cancelLongPressTimer()
            }
            guard !didTriggerLongPress else { return }

            if !didStartHorizontalDrag,
               abs(dx) > 6,
               abs(dx) > abs(dy) * 1.1 {
                commitPendingTurnIfNeeded()
                didStartHorizontalDrag = true
            }

            if didStartHorizontalDrag {
                setDragOffset(dx)
            }
        }

        override func mouseUp(with event: NSEvent) {
            cancelLongPressTimer()
            let start = pressStartLocationInWindow
            let wasLongPress = didTriggerLongPress
            let wasDragging = didStartHorizontalDrag

            pressStartLocationInWindow = nil
            didTriggerLongPress = false
            didStartHorizontalDrag = false

            if wasLongPress { return }

            if wasDragging, let start {
                let width = max(1, bounds.width)
                let dx = event.locationInWindow.x - start.x
                let elapsed = max(0.016, event.timestamp - pressStartTimestamp)
                let velocityX = dx / elapsed
                let shouldTurn = abs(dx) >= max(44, width * 0.18) || abs(velocityX) >= 320
                let direction = abs(dx) > 6 ? dx : velocityX
                let canTurnLeft = hasRightNeighbor
                let canTurnRight = hasLeftNeighbor

                if shouldTurn && ((direction < 0 && canTurnLeft) || (direction > 0 && canTurnRight)) {
                    let turnDir = direction < 0 ? -1 : 1
                    animateDragLayer(
                        to: turnDir < 0 ? -pageStride : pageStride,
                        initialVelocityPointsPerSecond: velocityX,
                        commit: { [weak self] in
                            if turnDir < 0 {
                                self?.onSwipeLeft?(false)
                            } else {
                                self?.onSwipeRight?(false)
                            }
                        }
                    )
                } else {
                    animateDragLayer(
                        to: 0,
                        initialVelocityPointsPerSecond: velocityX,
                        commit: nil
                    )
                }
                return
            }

            guard event.clickCount == 1 else { return }
            let location = convert(event.locationInWindow, from: nil)
            onSingleTap?(
                CGPoint(x: location.x, y: bounds.height - location.y),
                bounds.size
            )
        }

        private func cancelLongPressTimer() {
            longPressTimer?.invalidate()
            longPressTimer = nil
        }

        override var acceptsFirstResponder: Bool { true }

        override func hitTest(_ point: NSPoint) -> NSView? {
            if isZoomed { return nil }
            return frame.contains(point) ? self : nil
        }
    }
}
#endif

// MARK: - Helper Functions

#if os(iOS)
/// 设置屏幕亮度
@MainActor func setScreenBrightness(_ brightness: CGFloat) {
    if let windowScene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
       let screen = windowScene.windows.first?.screen {
        screen.brightness = brightness
    }
}
#endif
