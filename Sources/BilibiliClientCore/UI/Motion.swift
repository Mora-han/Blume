import SwiftUI

/// 统一的动效参数（苹果设计语言：弹性弹簧曲线 + 轻量缩放）。
enum Motion {
    /// 悬停反馈：轻快、干净
    static let hover = Animation.spring(response: 0.28, dampingFraction: 0.8)

    /// 版式切换（单栏 ↔ 两栏）：两棵结构完全不同的子树之间没有可插值的量，
    /// 只能整棵换掉再交叉淡化。窗口拖动过阈值是**不可逆的一次性跳变**，
    /// 用弹性曲线收尾比 easeInOut 少了「到位即停」的机械感；响应时间取长一点，
    /// 让画面从旧位置滑到新位置的过程看得出来，而不是一闪。
    static let layoutSwitch = Animation.spring(response: 0.32, dampingFraction: 0.88)
}

// MARK: - 悬停反馈

struct HoverScaleModifier: ViewModifier {
    var scale: CGFloat = 1.02
    var cornerRadius: CGFloat?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .overlay {
                if let cornerRadius {
                    RoundedRectangle(cornerRadius: cornerRadius)
                        .strokeBorder(.primary.opacity(hovering ? 0.15 : 0), lineWidth: 1)
                }
            }
            .scaleEffect(hovering && !reduceMotion ? scale : 1)
            .animation(reduceMotion ? nil : Motion.hover, value: hovering)
            .onHover { hovering = $0 }
    }
}

extension View {
    /// 鼠标靠近时平滑放大（首页卡片同款动效）。
    func hoverScale(scale: CGFloat = 1.02, cornerRadius: CGFloat? = nil) -> some View {
        modifier(HoverScaleModifier(scale: scale, cornerRadius: cornerRadius))
    }
}
