//
//  ReaderPlatformViews.swift
//  ehviewer apple
//
//  阅读器平台桥接视图（窗口解析、边缘侧滑返回、滚轮翻页与亮度控制）
//

import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

#if os(macOS)
/// Resolves the NSWindow hosting the reader so full-screen commands target the
/// correct window even when several application windows are open.
struct ReaderWindowAccessor: NSViewRepresentable {
    let onResolve: @MainActor (NSWindow?) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        Task { @MainActor in
            onResolve(view.window)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        Task { @MainActor in
            onResolve(nsView.window)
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

        init(onDismiss: @escaping () -> Void) {
            self.onDismiss = onDismiss
        }

        @objc func handleEdgePan(_ gesture: UIScreenEdgePanGestureRecognizer) {
            guard gesture.state == .ended else { return }
            let translation = gesture.translation(in: gesture.view)
            let velocity = gesture.velocity(in: gesture.view)
            // 滑动距离 > 80pt 或速度 > 500 则触发返回
            if translation.x > 80 || velocity.x > 500 {
                onDismiss()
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
/// macOS 滚轮翻页 — 累积 deltaY 超过阈值翻页
struct ScrollWheelPageNavigator: NSViewRepresentable {
    let onNext: () -> Void
    let onPrevious: () -> Void
    let onSwipeLeft: () -> Void
    let onSwipeRight: () -> Void
    let onSingleTap: (CGPoint, CGSize) -> Void
    var onLongPress: ((NSPoint, NSView) -> Void)? = nil
    var onInteractiveDragChanged: ((CGFloat) -> Void)? = nil
    var onInteractiveDragEnded: ((CGFloat, CGFloat) -> Void)? = nil
    var onTrackpadPreviewChanged: ((CGFloat) -> Void)? = nil
    var onTrackpadPageTurn: ((Bool) -> Void)? = nil
    let isZoomed: Bool

    func makeNSView(context: Context) -> ScrollWheelCaptureView {
        let view = ScrollWheelCaptureView()
        view.onNext = onNext
        view.onPrevious = onPrevious
        view.onSwipeLeft = onSwipeLeft
        view.onSwipeRight = onSwipeRight
        view.onSingleTap = onSingleTap
        view.onLongPress = onLongPress
        view.onInteractiveDragChanged = onInteractiveDragChanged
        view.onInteractiveDragEnded = onInteractiveDragEnded
        view.onTrackpadPreviewChanged = onTrackpadPreviewChanged
        view.onTrackpadPageTurn = onTrackpadPageTurn
        view.isZoomed = isZoomed
        return view
    }

    func updateNSView(_ nsView: ScrollWheelCaptureView, context: Context) {
        nsView.onNext = onNext
        nsView.onPrevious = onPrevious
        nsView.onSwipeLeft = onSwipeLeft
        nsView.onSwipeRight = onSwipeRight
        nsView.onSingleTap = onSingleTap
        nsView.onLongPress = onLongPress
        nsView.onInteractiveDragChanged = onInteractiveDragChanged
        nsView.onInteractiveDragEnded = onInteractiveDragEnded
        nsView.onTrackpadPreviewChanged = onTrackpadPreviewChanged
        nsView.onTrackpadPageTurn = onTrackpadPageTurn
        nsView.isZoomed = isZoomed
    }

    class ScrollWheelCaptureView: NSView {
        var onNext: (() -> Void)?
        var onPrevious: (() -> Void)?
        var onSwipeLeft: (() -> Void)?
        var onSwipeRight: (() -> Void)?
        var onSingleTap: ((CGPoint, CGSize) -> Void)?
        var onLongPress: ((NSPoint, NSView) -> Void)?
        var onInteractiveDragChanged: ((CGFloat) -> Void)?
        var onInteractiveDragEnded: ((CGFloat, CGFloat) -> Void)?
        var onTrackpadPreviewChanged: ((CGFloat) -> Void)?
        var onTrackpadPageTurn: ((Bool) -> Void)?
        var isZoomed: Bool = false
        private var accumulatedVerticalDelta: CGFloat = 0
        private var accumulatedHorizontalDelta: CGFloat = 0
        private let wheelThreshold: CGFloat = 56
        private let trackpadFirstTurnThreshold: CGFloat = 46
        private let trackpadContinuousTurnThreshold: CGFloat = 140
        private let trackpadContinuousCooldown: TimeInterval = 0.28
        private var lastScrollTime: Date = .distantPast
        private var hasTurnedPageInCurrentGesture = false
        private var isTrackingTrackpadHorizontal = false
        private var lastTrackpadTurnTimestamp: TimeInterval = 0
        private var pressStartLocationInWindow: NSPoint?
        private var pressStartTimestamp: TimeInterval = 0
        private var longPressTimer: Timer?
        private var didTriggerLongPress = false
        private var didStartHorizontalDrag = false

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
                    if shouldResetPreview {
                        onTrackpadPreviewChanged?(0)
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
                    onTrackpadPageTurn?(swipeLeft)
                } else {
                    let previewScale: CGFloat = hasTurnedPageInCurrentGesture ? 0.35 : 1.0
                    onTrackpadPreviewChanged?(accumulatedHorizontalDelta * previewScale)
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
                    onSwipeRight?()
                } else if accumulatedHorizontalDelta < -wheelThreshold {
                    hasTurnedPageInCurrentGesture = true
                    onSwipeLeft?()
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
                onSwipeRight?()
            } else if event.deltaX < 0 {
                onSwipeLeft?()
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
                didStartHorizontalDrag = true
            }

            // 每帧将横向位移直接传给 SwiftUI 页面容器，确保触控屏 1:1 跟手拖动。
            if didStartHorizontalDrag {
                onInteractiveDragChanged?(dx)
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
                let dx = event.locationInWindow.x - start.x
                let elapsed = max(0.016, event.timestamp - pressStartTimestamp)
                let velocityX = dx / elapsed
                onInteractiveDragEnded?(dx, velocityX)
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
