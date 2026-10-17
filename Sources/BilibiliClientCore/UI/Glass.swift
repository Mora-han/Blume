import SwiftUI

/// 全局内容卡片背景，样式由设置项“卡片样式”控制：
/// - 液态玻璃：新系统用系统 `glassEffect` 材质；iOS 15 自动降为 `.ultraThinMaterial`
/// - 实色卡片：controlBackgroundColor 实色背景 + 描边（无阴影），App Store 风格
struct CardBackground: ViewModifier {
    var cornerRadius: CGFloat = 18
    @AppStorage("cardStyle") private var cardStyle = CardStyle.solid.rawValue

    func body(content: Content) -> some View {
        Group {
            if cardStyle == CardStyle.glass.rawValue {
                glassBody(content)
            } else {
                solidBody(content)
            }
        }
    }

    @ViewBuilder
    private func glassBody(_ content: Content) -> some View {
        // `biliGlass` 内部按系统分档：iOS 26+ 是真液态玻璃，
        // 旧系统是 ultraThinMaterial + 细描边（观感等价、跟随深浅色）。
        content
            .biliGlass(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .cornerRadius(cornerRadius, style: .circular)
    }

    @ViewBuilder
    private func solidBody(_ content: Content) -> some View {
        content.background {
            RoundedRectangle(cornerRadius: cornerRadius)
                .fill(Color.cardSolidBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius)
                        .strokeBorder(.primary.opacity(0.12), lineWidth: 1)
                )
        }
        .cornerRadius(cornerRadius, style: .circular)
    }
}

extension View {
    func contentCard(cornerRadius: CGFloat = 18) -> some View {
        modifier(CardBackground(cornerRadius: cornerRadius))
    }
}
