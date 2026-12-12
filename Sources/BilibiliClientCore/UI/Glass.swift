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
        content
            .biliGlass(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }

    @ViewBuilder
    private func solidBody(_ content: Content) -> some View {
        content.background {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(Color.cardSolidBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(.primary.opacity(0.12), lineWidth: 1)
                )
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

extension View {
    func contentCard(cornerRadius: CGFloat = 18) -> some View {
        modifier(CardBackground(cornerRadius: cornerRadius))
    }
}
