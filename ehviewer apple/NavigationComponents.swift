//
//  NavigationComponents.swift
//  ehviewer apple
//
//  全局导航规范组件:
//  1. AppBackButton — 统一返回按钮 (Chevron 圆形半透明)
//  2. EdgeSwipeBackModifier — 恢复边缘滑动返回手势
//  3. NavigationBarCompact — 强制 inline 标题栏修饰符
//

import SwiftUI

#if os(iOS)
import UIKit
#endif

/// Content-column route back action. Wide layouts replace the feed in-place
/// instead of pushing onto a NavigationStack, so the search chrome needs an
/// explicit way to pop that route.
struct ContentRouteBackAction {
    let perform: () -> Void
}

private struct ContentRouteBackActionKey: EnvironmentKey {
    static let defaultValue: ContentRouteBackAction? = nil
}

extension EnvironmentValues {
    var contentRouteBackAction: ContentRouteBackAction? {
        get { self[ContentRouteBackActionKey.self] }
        set { self[ContentRouteBackActionKey.self] = newValue }
    }
}

// MARK: - Adaptive Liquid Glass (iOS/macOS 26+ with Reduce Transparency & Legacy Fallback)

private struct AdaptiveGlassSurfaceModifier<S: Shape>: ViewModifier {
    let shape: S
    let interactive: Bool
    let tint: Color?
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @ViewBuilder
    func body(content: Content) -> some View {
        if reduceTransparency {
            #if os(macOS)
            content
                .background(tint?.opacity(0.18) ?? Color(nsColor: .controlBackgroundColor), in: shape)
                .overlay(shape.stroke(Color.primary.opacity(0.14), lineWidth: 0.75))
            #else
            content
                .background(tint?.opacity(0.18) ?? Color(.secondarySystemBackground), in: shape)
                .overlay(shape.stroke(Color.primary.opacity(0.12), lineWidth: 0.75))
            #endif
        } else if #available(iOS 26.0, macOS 26.0, *) {
            if let tint {
                content.glassEffect(Glass.regular.tint(tint).interactive(interactive), in: shape)
            } else {
                content.glassEffect(Glass.regular.interactive(interactive), in: shape)
            }
        } else {
            content
                .background(.regularMaterial, in: shape)
                .overlay(shape.stroke(Color.primary.opacity(0.08), lineWidth: 0.5))
        }
    }
}

private struct AdaptiveGlassButtonStyleModifier: ViewModifier {
    let prominent: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @ViewBuilder
    func body(content: Content) -> some View {
        if reduceTransparency {
            if prominent {
                content.buttonStyle(.borderedProminent)
            } else {
                content.buttonStyle(.bordered)
            }
        } else if #available(iOS 26.0, macOS 26.0, *) {
            if prominent {
                content.buttonStyle(.glassProminent)
            } else {
                content.buttonStyle(.glass)
            }
        } else {
            if prominent {
                content.buttonStyle(.borderedProminent)
            } else {
                content.buttonStyle(.bordered)
            }
        }
    }
}

extension View {
    func adaptiveGlassSurface<S: Shape>(
        in shape: S,
        interactive: Bool = false,
        tint: Color? = nil
    ) -> some View {
        modifier(AdaptiveGlassSurfaceModifier(shape: shape, interactive: interactive, tint: tint))
    }

    func adaptiveGlassButton(prominent: Bool = false) -> some View {
        modifier(AdaptiveGlassButtonStyleModifier(prominent: prominent))
    }
}

/// Content-column search chrome for macOS and wide layouts. Keeping search in
/// the content view avoids SwiftUI promoting `.searchable` into the window's
/// trailing toolbar while matching native Liquid Glass search-field metrics.
struct ContentColumnSearchBar<Actions: View>: View {
    @Binding var text: String
    let prompt: String
    var isFloating = false
    @ViewBuilder let actions: () -> Actions

    @FocusState private var isFocused: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var fieldHeight: CGFloat {
        #if os(macOS)
        36
        #else
        44
        #endif
    }

    @ViewBuilder
    var body: some View {
        if isFloating {
            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    searchFieldSurface
                    actions()
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 4)
        } else {
            HStack(spacing: 8) {
                searchFieldSurface
                actions()
            }
            .padding(.horizontal, 12)
            .frame(height: 52)
            .adaptiveGlassSurface(in: Rectangle())
            .overlay(alignment: .bottom) { Divider() }
        }
    }

    @ViewBuilder
    private var searchFieldSurface: some View {
        searchField
            .frame(height: fieldHeight)
            .frame(maxWidth: .infinity)
            .contentShape(Capsule())
            .onTapGesture { isFocused = true }
            .adaptiveGlassSurface(in: Capsule(), interactive: isFloating)
            .overlay(
                Capsule().stroke(
                    isFocused ? Color.accentColor.opacity(0.55) : Color.clear,
                    lineWidth: 1.5
                )
            )
    }

    private var searchField: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            TextField(prompt, text: $text)
                .textFieldStyle(.plain)
                .focused($isFocused)
                #if os(iOS)
                .submitLabel(.search)
                #endif

            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .symbolRenderingMode(.hierarchical)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(width: 36, height: 36)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("清除搜索")
                .accessibilityLabel("清除搜索")
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
    }
}

/// 独立的 Liquid Glass 筛选胶囊。收藏夹和下载标签共用这一实现。
/// 外层横向 ScrollView 负责关闭裁剪并预留投影绘制空间；这里保留系统
/// 原生的玻璃、光照和交互反馈，不再尝试裁掉投影本身。
struct LiquidGlassFilterChip<Label: View>: View {
    let isSelected: Bool
    let action: () -> Void
    @ViewBuilder let label: () -> Label
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        Button(action: action) {
            label()
                .font(.subheadline)
                .fontWeight(isSelected ? .semibold : .regular)
                .foregroundStyle(isSelected ? Color.white : Color.primary)
                .padding(.horizontal, 14)
                #if os(iOS)
                .frame(minHeight: 36)
                #else
                .frame(height: 30)
                #endif
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .modifier(ChipSurfaceModifier(isSelected: isSelected, reduceTransparency: reduceTransparency))
    }

    private struct ChipSurfaceModifier: ViewModifier {
        let isSelected: Bool
        let reduceTransparency: Bool

        @ViewBuilder
        func body(content: Content) -> some View {
            if reduceTransparency {
                #if os(macOS)
                content
                    .background(isSelected ? Color.accentColor : Color(nsColor: .controlBackgroundColor), in: Capsule())
                    .overlay(Capsule().stroke(Color.primary.opacity(isSelected ? 0 : 0.14), lineWidth: 0.75))
                #else
                content
                    .background(isSelected ? Color.accentColor : Color(.secondarySystemBackground), in: Capsule())
                    .overlay(Capsule().stroke(Color.primary.opacity(isSelected ? 0 : 0.12), lineWidth: 0.75))
                #endif
            } else if #available(iOS 26.0, macOS 26.0, *) {
                content.glassEffect(
                    (isSelected ? Glass.regular.tint(Color.accentColor) : Glass.regular)
                        .interactive(),
                    in: .capsule
                )
            } else {
                content
                    .background(isSelected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.regularMaterial), in: Capsule())
            }
        }
    }
}

// MARK: - 1. 统一返回按钮 (Liquid Glass 圆形返回按钮)

/// 全局统一返回按钮 — 所有二级及深层页面在隐藏系统导航栏时使用同一样式
///
/// 样式: RTL 自适应后退 Chevron 图标 + 自适应 Liquid Glass 圆形表面
/// 位置: 顶部前缘叠加 (overlay alignment: .topLeading)
struct AppBackButton: View {
    let action: () -> Void
    
    /// 背景风格: 当页面有深色/图片背景时使用 dark, 普通页面用 light
    var style: Style = .dark

    @State private var feedbackTrigger = false

    init(action: @escaping () -> Void, style: Style = .dark) {
        self.action = action
        self.style = style
    }
    
    enum Style {
        case dark   // 白色图标 + 黑色半透明背景 (用于图片/深色背景上)
        case light  // 系统颜色 + 浅色材质背景 (用于普通列表页)
    }

    private var buttonSize: CGFloat {
        #if os(iOS)
        44
        #else
        36
        #endif
    }
    
    var body: some View {
        Button {
            feedbackTrigger.toggle()
            action()
        } label: {
            Image(systemName: "chevron.backward")
                .font(.body.weight(.semibold))
                .foregroundStyle(style == .dark ? .white : Color.primary)
                .frame(width: buttonSize, height: buttonSize)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .adaptiveGlassSurface(
            in: Circle(),
            interactive: true,
            tint: style == .dark ? .black.opacity(0.28) : nil
        )
        .sensoryFeedback(.selection, trigger: feedbackTrigger)
        .accessibilityLabel("返回")
    }
}

// MARK: - 2. View 扩展

extension View {
    /// Apply system searchable chrome only in compact navigation. Wide layouts
    /// render search inside their content column instead of the window toolbar.
    @ViewBuilder
    func searchableWhen(
        _ enabled: Bool,
        text: Binding<String>,
        prompt: String
    ) -> some View {
        if enabled {
            self.searchable(text: text, prompt: prompt)
        } else {
            self
        }
    }

    /// 紧凑导航栏修饰符 — 强制 inline 标题 + 隐藏大标题空间
    @ViewBuilder
    func compactNavigationBar() -> some View {
        #if os(iOS)
        self.navigationBarTitleDisplayMode(.inline)
        #else
        self
        #endif
    }

    /// 隐藏系统导航栏时保留 iOS 原生边缘侧滑返回手势，避免导航栏显隐切换导致返回按钮在侧滑过程中贴边。
    @ViewBuilder
    func enableInteractivePopGesture(_ enabled: Bool = true) -> some View {
        #if os(iOS)
        if enabled {
            self.background(InteractivePopGestureEnabler().allowsHitTesting(false))
        } else {
            self
        }
        #else
        self
        #endif
    }
}

#if os(iOS)
private struct InteractivePopGestureEnabler: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Controller {
        Controller()
    }

    func updateUIViewController(_ uiViewController: Controller, context: Context) {
        uiViewController.enableInteractivePop()
    }

    final class Controller: UIViewController, UIGestureRecognizerDelegate {
        private weak var originalDelegate: UIGestureRecognizerDelegate?
        private weak var managedNavigationController: UINavigationController?

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            enableInteractivePop()
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            enableInteractivePop()
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            if let originalDelegate,
               let popGesture = managedNavigationController?.interactivePopGestureRecognizer,
               popGesture.delegate === self {
                popGesture.delegate = originalDelegate
            }
        }

        func enableInteractivePop() {
            guard let nav = navigationController,
                  let popGesture = nav.interactivePopGestureRecognizer else { return }
            if popGesture.delegate !== self {
                originalDelegate = popGesture.delegate
                managedNavigationController = nav
                popGesture.delegate = self
            }
            popGesture.isEnabled = true
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let nav = navigationController,
                  nav.viewControllers.count > 1,
                  nav.transitionCoordinator == nil else {
                return false
            }
            if let pan = gestureRecognizer as? UIPanGestureRecognizer {
                let velocity = pan.velocity(in: nav.view)
                let isRTL = nav.view.effectiveUserInterfaceLayoutDirection == .rightToLeft
                let isForwardDirection = isRTL ? velocity.x < 0 : velocity.x > 0
                guard isForwardDirection, abs(velocity.x) > abs(velocity.y) else {
                    return false
                }
            }
            return true
        }
    }
}
#endif
