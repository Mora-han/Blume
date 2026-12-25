import SwiftUI

/// 统一的动效参数（苹果设计语言：弹性弹簧曲线 + 轻量缩放）。
enum Motion {
    /// 悬停反馈：轻快、干净
    static let hover = Animation.spring(response: 0.28, dampingFraction: 0.8)

    /// 播放页版式换档（单栏 ↔ 两栏）：右栏宽度在 0 与评论栏宽度之间插值，
    /// 左栏画面被挤着滑/缩过去。窗口拖动过阈值是一次性的档位跳变，用弹簧收尾比
    /// easeInOut 少了「到位即停」的机械感；响应取 0.35s——够长到看得出位移过程，
    /// 又不至于让手上还在拖的窗口显得拖沓。阻尼接近临界，不做过冲抖动。
    static let layoutSwitch = Animation.spring(response: 0.35, dampingFraction: 0.9)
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
