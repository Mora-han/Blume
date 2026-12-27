import SwiftUI

/// 转发目标摘要（供转发弹层展示原动态卡片预览）。
struct DynamicRepostTarget: Identifiable, Hashable {
    let id: String
    let authorName: String
    let authorAvatar: String?
    let previewText: String
}

/// 动态发布 / 转发通用原生编辑弹层：
/// - `repostTarget == nil`：发布纯文字动态；
/// - `repostTarget != nil`：转发指定动态（可留空纯转发）。
struct DynamicComposerSheet: View {
    var repostTarget: DynamicRepostTarget?
    var onSuccess: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""
    @State private var isSubmitting = false
    @State private var errorMessage: String?
    @FocusState private var isFocused: Bool

    private var isRepost: Bool { repostTarget != nil }
    private var maxLength: Int { 1000 }
    private var trimmedLength: Int {
        draft.trimmingCharacters(in: .whitespacesAndNewlines).count
    }
    private var canSubmit: Bool {
        guard !isSubmitting, draft.count <= maxLength else { return false }
        return isRepost || trimmedLength > 0
    }

    var body: some View {
        BiliModalNavigation {
            VStack(alignment: .leading, spacing: 14) {
                ZStack(alignment: .topLeading) {
                    if draft.isEmpty {
                        Text(isRepost ? "写点转发理由（可留空直接转发）…" : "分享此刻的想法…")
                            .font(.body)
                            .foregroundStyle(.tertiary)
                            .padding(.top, 8)
                            .padding(.leading, 5)
                            .allowsHitTesting(false)
                    }
                    TextEditor(text: $draft)
                        .font(.body)
                        .biliHideScrollContentBackground()
                        .focused($isFocused)
                        .disabled(isSubmitting)
                        .frame(minHeight: isRepost ? 110 : 180)
                }

                if let target = repostTarget {
                    HStack(alignment: .top, spacing: 10) {
                        RemoteImage(url: Formatters.https(target.authorAvatar ?? ""), variant: .avatar)
                            .frame(width: 24, height: 24)
                            .clipShape(Circle())
                        VStack(alignment: .leading, spacing: 3) {
                            Text(target.authorName)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary)
                            if !target.previewText.isEmpty {
                                Text(target.previewText)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(3)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(12)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }

                HStack {
                    Spacer()
                    Text("\(draft.count)/\(maxLength)")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(draft.count > maxLength ? Color.red : Color.secondary)
                }

                Spacer(minLength: 0)
            }
            .padding(16)
            .navigationTitle(isRepost ? "转发动态" : "发布动态")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                        .disabled(isSubmitting)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        Task { await submit() }
                    } label: {
                        if isSubmitting {
                            ProgressView().controlSize(.small)
                        } else {
                            Text(isRepost ? "转发" : "发布")
                                .biliFontWeight(.semibold)
                        }
                    }
                    .disabled(!canSubmit)
                }
            }
            .alert("操作失败", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("好", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
            .onAppear {
                isFocused = true
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: isRepost ? 320 : 340)
        #endif
    }

    private func submit() async {
        guard canSubmit else { return }
        isSubmitting = true
        errorMessage = nil
        do {
            let service = DynamicService()
            if let target = repostTarget {
                try await service.repost(dynamicID: target.id, text: draft)
            } else {
                try await service.createText(text: draft)
            }
            RefreshHaptics.succeeded()
            onSuccess?()
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
        isSubmitting = false
    }
}

/// 转发按钮：未登录唤起登录，已登录弹出原生转发编辑弹层。
struct DynamicRepostButton: View {
    let target: DynamicRepostTarget
    let initialCount: Int
    var onReposted: (() -> Void)?

    @EnvironmentObject private var session: SessionStore
    @State private var count: Int
    @State private var showComposer = false
    @State private var showLogin = false

    init(target: DynamicRepostTarget, initialCount: Int, onReposted: (() -> Void)? = nil) {
        self.target = target
        self.initialCount = initialCount
        self.onReposted = onReposted
        _count = State(initialValue: initialCount)
    }

    var body: some View {
        Button {
            if session.loggedIn {
                showComposer = true
            } else {
                showLogin = true
            }
        } label: {
            Label(Formatters.count(count), systemImage: "arrowshape.turn.up.right")
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("转发")
        .accessibilityLabel("转发动态")
        .biliOnChange(of: initialCount) { _, newValue in
            count = newValue
        }
        .sheet(isPresented: $showLogin) { LoginView() }
        .sheet(isPresented: $showComposer) {
            DynamicComposerSheet(repostTarget: target) {
                count += 1
                onReposted?()
            }
        }
    }
}
