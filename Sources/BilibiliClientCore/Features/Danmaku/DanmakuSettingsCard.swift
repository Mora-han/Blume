import SwiftUI

/// 播放页"弹幕设置"弹层：所有可调项集中在这里，改完立刻生效并持久化。
///
/// 与设置页共用同一批 `@AppStorage` 键，所以两处永远一致。
struct DanmakuSettingsCard: View {
    @AppStorage("danmakuEnabled") private var enabled = true
    @AppStorage("danmakuSpeed") private var speed = DanmakuSpeed.normal.rawValue
    @AppStorage("danmakuOpacity") private var opacity = DanmakuSettings.default.opacity
    @AppStorage("danmakuFontScale") private var fontScale = DanmakuSettings.default.fontScale
    @AppStorage("danmakuFullscreenScale") private var fullscreenScale = DanmakuSettings.default.fullscreenScale
    @AppStorage("danmakuDisplayArea") private var displayArea = DanmakuSettings.default.displayArea.rawValue
    @AppStorage("danmakuShowsFloating") private var showsFloating = DanmakuSettings.default.showsFloating
    @AppStorage("danmakuShowsTop") private var showsTop = DanmakuSettings.default.showsTop
    @AppStorage("danmakuShowsBottom") private var showsBottom = DanmakuSettings.default.showsBottom
    @AppStorage("danmakuAllowsOverlap") private var allowsOverlap = DanmakuSettings.default.allowsOverlap

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("弹幕设置", systemImage: "text.bubble")
                    .font(.headline)
                Spacer()
                Toggle("", isOn: $enabled)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
                    .help(enabled ? "关闭弹幕" : "开启弹幕")
            }

            Divider()

            sliderRow("不透明度",
                      value: $opacity,
                      range: DanmakuSettings.opacityRange,
                      text: "\(Int((opacity * 100).rounded()))%")

            sliderRow("字号",
                      value: $fontScale,
                      range: DanmakuSettings.fontScaleRange,
                      text: "\(Int((fontScale * 100).rounded()))%")

            sliderRow("全屏跟随",
                      value: $fullscreenScale,
                      range: DanmakuSettings.fullscreenScaleRange,
                      text: "\(Int((fullscreenScale * 100).rounded()))%")
                .help("全屏时弹幕只按该比例跟随画面放大：100% 即与画面同比例，调小则全屏弹幕更小")

            row("显示区域") {
                Picker("", selection: $displayArea) {
                    ForEach(DanmakuDisplayArea.allCases) { area in
                        Text(area.label).tag(area.rawValue)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 196)
                .help("弹幕占画面高度的比例，调小可以避开人脸与字幕")
            }

            row("速度") {
                Picker("", selection: $speed) {
                    ForEach(DanmakuSpeed.allCases) { item in
                        Text(item.label).tag(item.rawValue)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 196)
                .help("滚动弹幕横穿屏幕的时长")
            }

            Divider()

            row("显示类型") {
                HStack(spacing: 10) {
                    typeToggle("滚动", isOn: $showsFloating)
                    typeToggle("顶部", isOn: $showsTop)
                    typeToggle("底部", isOn: $showsBottom)
                }
            }

            row("允许重叠") {
                Toggle("", isOn: $allowsOverlap)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
                    .help("关闭时同轨道弹幕不会互相压住，画面更整齐")
            }
        }
        .padding(16)
        #if os(macOS)
        // macOS NSPopover 给固定宽度，避免打开瞬间从 minWidth 弹跳到 maxWidth 引起动画抖动
        .frame(width: 332)
        .fixedSize(horizontal: false, vertical: true)
        #else
        // 窄屏（320pt 宽的老 SE）上 348pt 会顶出 popover 边界：给一个下限 + 上限，
        // 有空间时仍是原来的 348，空间不够就跟着屏幕收。
        .frame(minWidth: 280, maxWidth: 348)
        #endif
    }

    // MARK: - 行样式

    private func row<Content: View>(_ title: String,
                                    @ViewBuilder control: () -> Content) -> some View {
        HStack {
            Text(title)
                .font(.callout)
            Spacer(minLength: 12)
            control()
        }
    }

    private func sliderRow(_ title: String,
                           value: Binding<Double>,
                           range: ClosedRange<Double>,
                           text: String) -> some View {
        row(title) {
            HStack(spacing: 8) {
                Slider(value: value, in: range)
                    .frame(width: 140)
                Text(text)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 42, alignment: .trailing)
            }
        }
    }

    private func typeToggle(_ title: String, isOn: Binding<Bool>) -> some View {
        Toggle(title, isOn: isOn)
            #if os(macOS)
            .toggleStyle(.checkbox)
            #endif
            .font(.callout)
    }
}

/// 与 `DanmakuSettingsCard` 同款视觉规范的播放选项弹出卡片（画质 / 倍速 / 字幕 / 章节共用）。
struct PlayerOptionCardPopover<Item: Identifiable>: View {
    let title: String
    let systemImage: String
    let items: [Item]
    let itemTitle: (Item) -> String
    var itemSubtitle: ((Item) -> String?)? = nil
    let isSelected: (Item) -> Bool
    let onSelect: (Item) -> Void
    var width: CGFloat = 228

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: systemImage)
                .font(.headline)
                .padding(.horizontal, 16)
                .padding(.top, 14)

            Divider()
                .padding(.horizontal, 16)

            if items.count > 7 {
                ScrollView {
                    rows
                }
                .frame(maxHeight: 280)
            } else {
                rows
            }
        }
        .padding(.bottom, 12)
        .frame(width: width)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(items) { item in
                PlayerOptionRow(
                    title: itemTitle(item),
                    subtitle: itemSubtitle?(item),
                    selected: isSelected(item)
                ) {
                    onSelect(item)
                }
            }
        }
        .padding(.horizontal, 8)
    }
}

private struct PlayerOptionRow: View {
    let title: String
    let subtitle: String?
    let selected: Bool
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 44, alignment: .leading)
                }
                Text(title)
                    .font(.callout.weight(selected ? .semibold : .regular))
                    .foregroundStyle(selected ? Color.accentColor : Color.primary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if selected {
                    Image(systemName: "checkmark")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(Color.accentColor)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(selected
                          ? Color.accentColor.opacity(0.12)
                          : (hovering ? Color.primary.opacity(0.07) : Color.clear))
            }
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        #if os(macOS)
        .onHover { hovering = $0 }
        #endif
    }
}

/// 统一选项卡片的简单值包装（用于字幕「关闭」及倍速选项）。
struct PlayerChoiceItem<Value>: Identifiable {
    let id: String
    let title: String
    var subtitle: String? = nil
    let value: Value
}
