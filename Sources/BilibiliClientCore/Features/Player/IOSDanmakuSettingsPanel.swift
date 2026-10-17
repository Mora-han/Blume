#if os(iOS)
import SwiftUI

/// 弹幕设置卡片的内容：竖排全部可调项。
///
/// 值仍然写同一批 `@AppStorage` 键，与设置页、macOS 的 `DanmakuSettingsCard` 完全互通，
/// 改完立刻生效。这里只是**纯内容**：宽高、液态玻璃底、弹出动画都由控制层
/// （`IOSPlayerControlOverlay.cardLayer`）统一给，所以它和倍速/画质卡长得一模一样、
/// 也从同一颗按钮上方弹出。
struct IOSDanmakuSettingsPanel: View {
    /// 是否在全屏里：页内画面只有 ~226pt 高，卡片纵向空间极紧，
    /// 而「全屏跟随」这个滑杆本来就只在全屏生效——非全屏时把它整行去掉，
    /// 省下的空间让「显示区域」这类真正用得上的项露出来。
    var isFullscreen: Bool = true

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
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 14) {
                header

                sliderRow("不透明度", value: $opacity,
                          range: DanmakuSettings.opacityRange,
                          text: "\(Int((opacity * 100).rounded()))%")

                sliderRow("字号", value: $fontScale,
                          range: DanmakuSettings.fontScaleRange,
                          text: "\(Int((fontScale * 100).rounded()))%")

                if isFullscreen {
                    sliderRow("全屏跟随", value: $fullscreenScale,
                              range: DanmakuSettings.fullscreenScaleRange,
                              text: "\(Int((fullscreenScale * 100).rounded()))%")
                }

                pickerRow("显示区域",
                          options: DanmakuDisplayArea.allCases.map { ($0.label, $0.rawValue) },
                          selection: $displayArea)

                pickerRow("速度",
                          options: DanmakuSpeed.allCases.map { ($0.label, $0.rawValue) },
                          selection: $speed)

                Divider().overlay(.white.opacity(0.12))

                typeRow

                toggleRow("允许重叠", isOn: $allowsOverlap)
            }
            // 底部比顶部多留一点：卡片下沿靠近 popover 箭头，末行（这里是
            // 「显示区域」的分段选择器）离下沿太近会显得挤。
            .padding(.horizontal, 18)
            .padding(.top, 18)
            .padding(.bottom, 24)
        }
        // 只给宽度上限与「内容优先」的对齐：高度不撑满，交给内容自然决定
        // （卡片尺寸由内容算，撑满会把每张卡都顶成同一个大尺寸）
        .frame(maxWidth: 320, alignment: .top)
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("弹幕设置")
    }

    // MARK: 行

    private var header: some View {
        HStack {
            Label("弹幕设置", systemImage: "slider.horizontal.3")
                .font(.headline)
                .foregroundStyle(.white)
            Spacer()
            Toggle("", isOn: $enabled)
                .toggleStyle(.switch)
                .controlSize(.small)
                .tint(.pink)
                .labelsHidden()
                .accessibilityLabel(enabled ? "关闭弹幕" : "开启弹幕")
        }
    }

    private func sliderRow(_ title: String,
                           value: Binding<Double>,
                           range: ClosedRange<Double>,
                           text: String) -> some View {
        HStack(spacing: 12) {
            // 标签按**自身宽度**排版（`fixedSize`），不给定宽、也不缩字。
            //
            // 之前那版是「定宽 64 + minimumScaleFactor」：定宽装不下「不透明度」
            // 四个字，系统就把字缩小（看着像被省略了）；更早那版是
            // 「定宽 + fixedSize」同时用，文字直接画到定宽之外、压在滑杆上。
            // 现在卡片尺寸由内容决定（见 `IOSNativeCardPresenter`），所以让标签
            // 要多大占多大即可——行变宽，卡片跟着变宽，文字完整且永不重叠。
            Text(title)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.85))
                .lineLimit(1)
                .fixedSize()
            Slider(value: value, in: range)
                .tint(.pink)
                // 滑杆给一个合理的活动区间：太短不好拖，也不至于把卡片撑得过宽
                .frame(minWidth: 130)
            Text(text)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.white.opacity(0.6))
                .lineLimit(1)
                .fixedSize()
        }
    }

    private func pickerRow(_ title: String,
                           options: [(label: String, raw: Double)],
                           selection: Binding<Double>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.85))
            Picker(title, selection: selection) {
                ForEach(options, id: \.raw) { option in
                    Text(option.label).tag(option.raw)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }
    }

    /// 字符串 rawValue 版（弹幕速度档位存的是 String）
    private func pickerRow(_ title: String,
                           options: [(label: String, raw: String)],
                           selection: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.85))
            Picker(title, selection: selection) {
                ForEach(options, id: \.raw) { option in
                    Text(option.label).tag(option.raw)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }
    }

    private var typeRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("显示类型")
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.85))
            HStack(spacing: 10) {
                typeToggle("滚动", isOn: $showsFloating)
                typeToggle("顶部", isOn: $showsTop)
                typeToggle("底部", isOn: $showsBottom)
            }
        }
    }

    /// 胶囊态开关：开着的填色，一眼看清哪几类在显示
    private func typeToggle(_ title: String, isOn: Binding<Bool>) -> some View {
        Button {
            isOn.wrappedValue.toggle()
        } label: {
            Text(title)
                .font(.footnote.weight(isOn.wrappedValue ? .semibold : .regular))
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background {
                    Capsule().fill(isOn.wrappedValue
                                   ? Color.pink
                                   : Color.white.opacity(0.14))
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title)弹幕")
        .accessibilityValue(isOn.wrappedValue ? "显示" : "隐藏")
    }

    private func toggleRow(_ title: String, isOn: Binding<Bool>) -> some View {
        HStack {
            Text(title)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.85))
            Spacer()
            Toggle("", isOn: isOn)
                .toggleStyle(.switch)
                .controlSize(.small)
                .tint(.pink)
                .labelsHidden()
        }
    }
}
#endif
