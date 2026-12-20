import SwiftUI
#if os(iOS)
import UIKit
#endif

/// 下拉/按钮刷新的轻量顶部提示（带唯一 id，连续触发同文案也会重新计时收起）。
struct RefreshNotice: Equatable {
    let id = UUID()
    let message: String
    var systemImage: String = "exclamationmark.triangle.fill"

    static func failed(_ error: Error) -> RefreshNotice {
        RefreshNotice(message: "刷新失败：\(error.localizedDescription)")
    }

    static func info(_ message: String) -> RefreshNotice {
        RefreshNotice(message: message, systemImage: "info.circle.fill")
    }
}

enum RefreshHaptics {
    @MainActor
    static func succeeded() {
        #if os(iOS)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        #endif
    }
}

private struct RefreshNoticeOverlayModifier: ViewModifier {
    @Binding var notice: RefreshNotice?

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                if let notice {
                    Label(notice.message, systemImage: notice.systemImage)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .biliGlass(Capsule(style: .continuous))
                        .padding(.top, 10)
                        .transition(.move(edge: .top).combined(with: .opacity))
                        .allowsHitTesting(false)
                }
            }
            .animation(.snappy(duration: 0.22), value: notice?.id)
            .task(id: notice?.id) {
                guard let current = notice else { return }
                await Task.biliSleep(seconds: 2.5)
                guard !Task.isCancelled, notice?.id == current.id else { return }
                withAnimation(.easeOut(duration: 0.2)) {
                    notice = nil
                }
            }
    }
}

extension View {
    func refreshNoticeOverlay(_ notice: Binding<RefreshNotice?>) -> some View {
        modifier(RefreshNoticeOverlayModifier(notice: notice))
    }
}
