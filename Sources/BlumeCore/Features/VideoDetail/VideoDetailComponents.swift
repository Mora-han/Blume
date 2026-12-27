#if os(macOS)
import AppKit
#endif
import AVFoundation
import SwiftUI

/// 投币选择卡：点投币按钮后在按钮旁弹出的小面板。
///
/// 两个入口（1 枚 / 2 枚）的可用状态由**已投数**决定：
/// 0 → 两个都能点；1 → 只能再补 1 枚；2 → 两个都置灰，面板顶部直接写「已投满」。
/// 用 popover 而不是 Menu，是因为 Menu 在 macOS 上会把自定义 label 拍平（见调用处说明）。
struct CoinPickerCard: View {
    /// 自己已经投过的枚数（0…2）。
    let given: Int
    let onPick: (Int) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text("投币")
                    .font(.headline)
                Spacer(minLength: 8)
                Text(given >= 2 ? "已投满 2 枚" : "已投 \(given) 枚 · 最多 2 枚")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.top, 4)
            .padding(.bottom, 2)

            MenuActionRow(icon: "dollarsign.circle", title: "投 1 枚硬币",
                          isEnabled: given < 2) { onPick(1) }
            MenuActionRow(icon: "dollarsign.circle.fill", title: "投 2 枚硬币",
                          isEnabled: given == 0) { onPick(2) }
        }
        .padding(8)
        .frame(width: 230)
    }
}

/// 悬浮小卡片中的一行操作，带系统菜单同款悬停高亮。
/// 下载卡片复用同一种行样式，所以这里是 internal 而不是 private。
struct MenuActionRow: View {
    let icon: String
    let title: String
    var isEnabled: Bool = true
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .frame(width: 18)
                Text(title)
                Spacer(minLength: 0)
            }
            .font(.callout)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(hovering && isEnabled ? Color.primary.opacity(0.08) : Color.clear)
            )
            .contentShape(Rectangle())
            // 置灰行仍保留 44pt 高度与完整文案，只是不可点：比整行消失更容易理解
            .opacity(isEnabled ? 1 : 0.4)
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .accessibilityLabel(title)
        .onHover { hovering = $0 }
    }
}


/// 独立的 60fps 长按三连蓄力按钮：蓄力进度状态完全隔离在本叶视图内，
/// 彻底消除长按期间每 16ms 刷新整棵 `VideoDetailView` 视图树的性能损耗。
struct LikeChargeButton: View {
    let liked: Bool
    let likeCount: Int
    let onTap: () -> Void
    let onTriple: () -> Void

    @State private var pressActive = false
    @State private var progress: Double = 0
    @State private var chargeTask: Task<Void, Never>?
    @State private var chargedPulse = false

    private static let chargeConfirmDelay: TimeInterval = 0.22

    var body: some View {
        VStack(spacing: 3) {
            Image(systemName: liked ? "hand.thumbsup.fill" : "hand.thumbsup")
            Text(Formatters.count(likeCount))
                .font(.caption2)
        }
        .foregroundStyle(liked ? Color.pink : Color.primary)
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(Rectangle())
        .onTapGesture {
            onTap()
        }
        .onLongPressGesture(
            minimumDuration: 0.6,
            perform: {
                onTriple()
                pulseCharged()
            },
            onPressingChanged: { pressing in
                if pressing {
                    beginCharge()
                } else {
                    withAnimation(.easeOut(duration: 0.18)) {
                        endCharge()
                    }
                }
            }
        )
        #if os(iOS)
        .biliSensoryFeedback(.impactLight, trigger: liked)
        .biliSensoryFeedback(.success, trigger: chargedPulse)
        #endif
        .onHover { hovering in
            AppPlatform.setPointingHandCursor(hovering)
        }
        .hoverScale(scale: 1.06)
        .help("点赞 · 长按一键三连")
        .accessibilityLabel(liked ? "取消点赞" : "点赞")
        .overlay(alignment: .top) {
            if pressActive {
                chargeHUD
                    .offset(y: -46)
                    .allowsHitTesting(false)
            }
        }
        .onDisappear {
            chargeTask?.cancel()
            chargeTask = nil
        }
    }

    private func beginCharge() {
        chargeTask?.cancel()
        pressActive = false
        progress = 0
        chargedPulse = false
        chargeTask = Task { @MainActor in
            await Task.biliSleep(seconds: Self.chargeConfirmDelay)
            guard !Task.isCancelled else { return }
            pressActive = true
            let chargeDuration = max(0.6 - Self.chargeConfirmDelay, 0.1)
            let start = Date()
            while !Task.isCancelled {
                let p = min(Date().timeIntervalSince(start) / chargeDuration, 1)
                progress = p
                if p >= 1 { break }
                await Task.biliSleep(seconds: 0.016)
            }
        }
    }

    private func endCharge() {
        chargeTask?.cancel()
        chargeTask = nil
        pressActive = false
        progress = 0
        chargedPulse = false
    }

    private func pulseCharged() {
        guard pressActive else { return }
        withAnimation(.spring(response: 0.3, dampingFraction: 0.55)) {
            chargedPulse = true
        }
        Task { @MainActor in
            await Task.biliSleep(seconds: 0.38)
            guard !Task.isCancelled else { return }
            withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
                chargedPulse = false
            }
        }
    }

    private var chargeHUD: some View {
        HStack(spacing: 6) {
            chargeIcon("hand.thumbsup.fill", .pink, order: 0)
            chargeIcon("dollarsign.circle.fill", .orange, order: 1)
            chargeIcon("bookmark.fill", .blue, order: 2)
            Text("长按三连")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
        }
        .font(.system(size: 13, weight: .semibold))
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Capsule().fill(.regularMaterial))
        .overlay(Capsule().stroke(.primary.opacity(0.12), lineWidth: 1))
        .shadow(color: .black.opacity(0.15), radius: 6, y: 2)
        .scaleEffect(chargedPulse ? 1.15 : 1)
        .animation(.spring(response: 0.3, dampingFraction: 0.6), value: chargedPulse)
        .transition(.scale(scale: 0.7).combined(with: .opacity))
    }

    private func chargeIcon(_ name: String, _ color: Color, order: Int) -> some View {
        let threshold = Double(order + 1) / 3
        let lit = progress >= threshold
        return Image(systemName: name)
            .foregroundStyle(color.opacity(lit ? 1 : 0.35))
            .scaleEffect(lit ? 1 : 0.6)
            .opacity(progress > 0 ? 1 : 0)
            .animation(.spring(response: 0.28, dampingFraction: 0.6), value: lit)
            .animation(.easeOut(duration: 0.15), value: progress > 0)
    }
}


/// 原生弹幕发送面板：支持自定义文本、位置（滚动/顶部/底部）与 6 种经典弹幕色，
/// 发送成功后自动回调注入当前弹幕轨道立即飞出。
struct DanmakuComposerSheet: View {
    let aid: Int
    let cid: Int
    let progressSeconds: Double
    let onSent: (DanmakuItem) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var mode = 1 // 1=滚动, 5=顶部, 4=底部
    @State private var colorHex: UInt32 = 0xFFFFFF
    @State private var isSending = false
    @State private var errorMessage: String?

    private static let palette: [(name: String, hex: UInt32, color: Color)] = [
        ("纯白", 0xFFFFFF, .white),
        ("哔哩粉", 0xFB7299, Color(red: 0.98, green: 0.45, blue: 0.60)),
        ("天蓝", 0x23ADE5, Color(red: 0.14, green: 0.68, blue: 0.90)),
        ("明黄", 0xFFD700, .yellow),
        ("翠绿", 0x4CD964, .green),
        ("烈红", 0xFF3B30, .red),
    ]

    var body: some View {
        BiliModalNavigation {
            Form {
                Section("弹幕内容") {
                    TextField("发一条友善的弹幕…", text: $text)
                        .onSubmit { Task { await send() } }
                }

                Section("位置") {
                    Picker("弹幕位置", selection: $mode) {
                        Text("滚动").tag(1)
                        Text("顶部").tag(5)
                        Text("底部").tag(4)
                    }
                    .pickerStyle(.segmented)
                }

                Section("颜色") {
                    HStack(spacing: 14) {
                        ForEach(Self.palette, id: \.hex) { swatch in
                            Button {
                                colorHex = swatch.hex
                            } label: {
                                Circle()
                                    .fill(swatch.color)
                                    .frame(width: 28, height: 28)
                                    .overlay {
                                        Circle()
                                            .strokeBorder(colorHex == swatch.hex ? Color.accentColor : Color.primary.opacity(0.22),
                                                          lineWidth: colorHex == swatch.hex ? 2.5 : 1)
                                    }
                                    .frame(minWidth: 36, minHeight: 36)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(swatch.name)
                        }
                    }
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("发弹幕 · \(Formatters.duration(Int(max(progressSeconds, 0))))")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .biliSensoryFeedback(.selection, trigger: colorHex)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("发送") {
                        Task { await send() }
                    }
                    .biliFontWeight(.semibold)
                    .disabled(isSending || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        #if os(iOS)
        .biliMediumSheetDetent()
        #else
        .frame(minWidth: 380, minHeight: 280)
        #endif
    }

    private func send() async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isSending else { return }
        isSending = true
        errorMessage = nil
        let seconds = max(progressSeconds.isFinite ? progressSeconds : 0, 0)
        do {
            try await DanmakuService.send(aid: aid,
                                          cid: cid,
                                          progressMs: Int(seconds * 1000),
                                          message: trimmed,
                                          color: colorHex,
                                          mode: mode)
            let local = DanmakuItem(id: Int.random(in: 1_000_000...9_999_999),
                                    time: seconds,
                                    mode: mode,
                                    fontSize: 25,
                                    color: colorHex,
                                    text: trimmed)
            #if os(iOS)
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            #endif
            onSent(local)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
        isSending = false
    }
}
