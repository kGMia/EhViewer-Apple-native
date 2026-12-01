//
//  UIPolisher.swift
//  ehviewer apple
//
//  Visual & Haptic polish utilities — Store-grade UX
//  包含: 触感反馈引擎、语义化颜色、调试日志守卫
//

import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
#if canImport(AppKit)
import AppKit
#endif

// MARK: - Haptic Feedback Engine

/// 统一触感反馈入口 — 对齐 Apple HIG "触觉反馈应与视觉反馈同步"
/// 使用预热的 Generator 避免首次延迟
enum Haptics {
    #if os(iOS)
    // 预热实例 (第一次调用 .prepare() 后系统分配硬件资源)
    private static let light    = UIImpactFeedbackGenerator(style: .light)
    private static let medium   = UIImpactFeedbackGenerator(style: .medium)
    private static let heavy    = UIImpactFeedbackGenerator(style: .heavy)
    private static let soft     = UIImpactFeedbackGenerator(style: .soft)
    private static let rigid    = UIImpactFeedbackGenerator(style: .rigid)
    private static let selection = UISelectionFeedbackGenerator()
    private static let notification = UINotificationFeedbackGenerator()
    #endif

    /// Allocate feedback engines and the images used by native context menus
    /// while the app is idle, instead of during the first long press.
    @MainActor
    static func prepareForInteraction() {
        let symbolNames = [
            "bookmark", "bookmark.slash", "heart", "heart.slash",
            "arrow.down.circle", "arrow.down.to.line", "doc.on.doc",
            "square.and.arrow.up", "magnifyingglass"
        ]
        #if os(iOS)
        light.prepare()
        selection.prepare()
        for name in symbolNames {
            _ = UIImage(systemName: name)
        }
        // Do not construct a dummy menu or allocate unused feedback engines:
        // neither exercises presentation, and both compete with first input.
        #elseif os(macOS)
        let menu = NSMenu()
        let item = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        item.image = NSImage(systemSymbolName: symbolNames[0], accessibilityDescription: nil)
        menu.addItem(item)
        _ = menu.items
        #endif
    }

    /// 轻触反馈 — 页面切换、选项选中
    static func tap() {
        #if os(iOS)
        light.prepare()
        light.impactOccurred()
        #endif
    }

    /// 中等反馈 — 收藏、下载等操作确认
    static func impact() {
        #if os(iOS)
        medium.prepare()
        medium.impactOccurred()
        #endif
    }

    /// 重击反馈 — 删除、长按等破坏性操作
    static func heavyImpact() {
        #if os(iOS)
        heavy.prepare()
        heavy.impactOccurred()
        #endif
    }

    /// 选择反馈 — Picker 切换、Slider 步进
    static func select() {
        #if os(iOS)
        selection.prepare()
        selection.selectionChanged()
        #endif
    }

    /// 成功通知 — 操作完成
    static func success() {
        #if os(iOS)
        notification.prepare()
        notification.notificationOccurred(.success)
        #endif
    }

    /// 错误通知 — 操作失败、网络错误
    static func error() {
        #if os(iOS)
        notification.prepare()
        notification.notificationOccurred(.error)
        #endif
    }

    /// 警告通知 — 确认弹窗前
    static func warning() {
        #if os(iOS)
        notification.prepare()
        notification.notificationOccurred(.warning)
        #endif
    }
}

// MARK: - Semantic Color Helpers

/// 分类标签文字色 — 始终白色 (因为背景是彩色 category.color)
/// 这不是深色模式问题: 分类标签背景始终是纯色 (红/蓝/绿等)，文字必须保持白色
/// 保留 .foregroundStyle(.white) 是正确的

// MARK: - Debug Log Guard

/// Release 构建下静默的日志宏 — 替代裸 print()
/// DEBUG 构建保持输出; Release 构建编译器会完全消除调用 (空函数 + @inlinable)
@inlinable
nonisolated func debugLog(_ message: @autoclosure () -> String, file: String = #file, line: Int = #line) {
    #if DEBUG
    let filename = (file as NSString).lastPathComponent
    print("[\(filename):\(line)] \(message())")
    #endif
}

// MARK: - OS 26 / 27 / 27.2 跨版本适配辅助

private struct ReducedResourceUsageObserverModifier: ViewModifier {
    @Binding var isReduced: Bool

    func body(content: Content) -> some View {
        if #available(iOS 27.0, macOS 27.0, *) {
            content.modifier(OS27ReducedResourceUsageObserver(isReduced: $isReduced))
        } else {
            content
                .onAppear {
                    isReduced = ProcessInfo.processInfo.isLowPowerModeEnabled
                }
                .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
                    isReduced = ProcessInfo.processInfo.isLowPowerModeEnabled
                }
        }
    }
}

@available(iOS 27.0, macOS 27.0, *)
private struct OS27ReducedResourceUsageObserver: ViewModifier {
    @Environment(\.systemPrefersReducedResourceUsage) private var systemPrefersReducedResourceUsage
    @Binding var isReduced: Bool

    func body(content: Content) -> some View {
        content
            .onAppear { isReduced = systemPrefersReducedResourceUsage }
            .onChange(of: systemPrefersReducedResourceUsage) { _, newValue in
                isReduced = newValue
            }
    }
}


#if os(iOS)
private struct ToolbarVerticalEdgeObserverModifier: ViewModifier {
    @Binding var edge: HorizontalEdge?

    func body(content: Content) -> some View {
        if #available(iOS 27.1, *) {
            content.modifier(OS27ToolbarVerticalEdgeObserver(edge: $edge))
        } else {
            content
        }
    }
}

@available(iOS 27.1, *)
private struct OS27ToolbarVerticalEdgeObserver: ViewModifier {
    @Environment(\.toolbarVerticalEdge) private var toolbarVerticalEdge
    @Binding var edge: HorizontalEdge?

    func body(content: Content) -> some View {
        content
            .onAppear {
                if edge != toolbarVerticalEdge {
                    edge = toolbarVerticalEdge
                }
            }
            .onChange(of: toolbarVerticalEdge) { _, newValue in
                if edge != newValue {
                    edge = newValue
                }
            }
    }
}
#endif


#if os(iOS)
/// 在 iPhone Duo 横屏双栏中，TabView 的侧边垂直栏会通过 UIKit 将外侧 safeAreaInsets
/// 传递给不贴近屏幕外边缘的内侧 NavigationStack，导致两栏之间出现多余空白。
/// 此桥接视图仅在导航控制器对应边缘距离窗口边缘 > 20pt 时抵消该幽灵内边距，不影响真实窗口安全区。
private struct InnerEdgeSafeAreaResetter: UIViewControllerRepresentable {
    let edges: Edge.Set

    func makeUIViewController(context: Context) -> ResetterViewController {
        let vc = ResetterViewController()
        vc.ignoredEdges = edges
        return vc
    }

    func updateUIViewController(_ uiViewController: ResetterViewController, context: Context) {
        uiViewController.ignoredEdges = edges
        uiViewController.applyReset()
    }

    final class ResetterViewController: UIViewController {
        var ignoredEdges: Edge.Set = []

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            applyReset()
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            applyReset()
        }

        override func viewSafeAreaInsetsDidChange() {
            super.viewSafeAreaInsetsDidChange()
            applyReset()
        }

        private var isApplying = false

        func applyReset() {
            guard !isApplying,
                  let nav = navigationController,
                  let window = nav.view.window else { return }
            isApplying = true
            defer { isApplying = false }
            let frameInWindow = nav.view.convert(nav.view.bounds, to: window)
            let isRTL = nav.view.effectiveUserInterfaceLayoutDirection == .rightToLeft

            let resetLeft = isRTL ? ignoredEdges.contains(.trailing) : ignoredEdges.contains(.leading)
            let resetRight = isRTL ? ignoredEdges.contains(.leading) : ignoredEdges.contains(.trailing)

            let currentExtra = nav.additionalSafeAreaInsets
            let inheritedLeft = nav.view.safeAreaInsets.left - currentExtra.left
            let inheritedRight = nav.view.safeAreaInsets.right - currentExtra.right

            var desired = currentExtra
            if resetLeft && frameInWindow.minX > 20 && inheritedLeft > 0.5 {
                desired.left = -inheritedLeft
            } else if currentExtra.left != 0 {
                desired.left = 0
            }

            if resetRight && (window.bounds.width - frameInWindow.maxX) > 20 && inheritedRight > 0.5 {
                desired.right = -inheritedRight
            } else if currentExtra.right != 0 {
                desired.right = 0
            }

            if abs(desired.left - currentExtra.left) > 0.5 || abs(desired.right - currentExtra.right) > 0.5 {
                nav.additionalSafeAreaInsets = desired
            }
        }
    }
}
#endif

extension View {
    /// OS 27+ 读取 `systemPrefersReducedResourceUsage`，OS 26 回退至系统低电量状态通知。
    func observeReducedResourceUsage(_ isReduced: Binding<Bool>) -> some View {
        modifier(ReducedResourceUsageObserverModifier(isReduced: isReduced))
    }

    /// iOS 27.1+ 读取 `toolbarVerticalEdge`（iPhone Duo 侧边垂直栏所在边缘），低版本与 macOS 保持 nil。
    @ViewBuilder
    func observeToolbarVerticalEdge(_ edge: Binding<HorizontalEdge?>) -> some View {
        #if os(iOS)
        modifier(ToolbarVerticalEdgeObserverModifier(edge: edge))
        #else
        self
        #endif
    }

    /// 清除双栏内侧 NavigationStack 从外层 TabView 垂直栏误继承的水平安全区空白。
    @ViewBuilder
    func resetInnerEdgeSafeArea(_ edges: Edge.Set) -> some View {
        #if os(iOS)
        self.background(InnerEdgeSafeAreaResetter(edges: edges).allowsHitTesting(false))
        #else
        self
        #endif
    }

    /// OS 27.2 原生二级页居中标题布局，低版本保持系统默认行为。
    @ViewBuilder
    func centeredSecondaryNavigationTitle() -> some View {
        #if os(iOS)
        if #available(iOS 27.2, *) {
            self.toolbarTitleAlignment(.center)
        } else {
            self
        }
        #else
        self
        #endif
    }

    /// 保留居中默认表单布局（避免 iPadOS 上弹窗偏右显示）。
    @ViewBuilder
    func adaptiveTrailingSheetPlacement() -> some View {
        self
    }

    /// OS 27+（macOS 26+）在表单包含未提交内容时提供原生防误关确认对话。
    @ViewBuilder
    func adaptiveDismissalConfirmation<A: View>(
        _ titleKey: LocalizedStringKey,
        shouldPresent: Bool,
        @ViewBuilder actions: () -> A
    ) -> some View {
        #if os(macOS)
        self.dismissalConfirmationDialog(titleKey, shouldPresent: shouldPresent, actions: actions)
        #else
        if #available(iOS 27.0, *) {
            self.dismissalConfirmationDialog(titleKey, shouldPresent: shouldPresent, actions: actions)
        } else {
            self.interactiveDismissDisabled(shouldPresent)
        }
        #endif
    }
}
