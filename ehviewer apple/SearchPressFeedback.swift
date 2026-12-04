import SwiftUI

/// Keep press updates local to the decoration, outside the text/list hierarchy.
enum SearchSurfaceStyle {
    static let cornerRadius: CGFloat = 22
    static let inset: CGFloat = 12
    static let spacing: CGFloat = 6
    static let pressAnimation = Animation.spring(duration: 0.26, bounce: 0.16)
}

/// 原生 Liquid Glass 交互材质容器：直接由系统 `.glassEffect(.regular.interactive(...))`
/// 提供按压弹性反馈，不再在 UIWindow 上挂载自定义 UIKit 触摸监听手势。
struct SearchElasticSurface: View {
    var isField: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Color.clear
            .glassEffect(
                .regular.interactive(!reduceMotion),
                in: .rect(cornerRadius: SearchSurfaceStyle.cornerRadius)
            )
    }
}
