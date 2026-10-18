#if os(iOS)
import SwiftUI

/// iOS 设置页：账户卡里的二级页（push 进去，不是独立弹窗）。
///
/// 与 macOS 的 `SettingsView` 读同一批 `@AppStorage` 键、用同一份提示文案与分类开关
/// 绑定（见 `SettingsShared`），所以两端改一处等于改两处；形态按各平台惯例走：
/// macOS 是系统设置窗口里的普通分组行，这里是 `Form`。
///
/// 入口只有一个：账户卡（点右上角头像弹出）里的「设置」行。设置不再往系统「设置」
/// 里塞面板——那里的开关与 App 内是两套排版，改完还要切回 App 才刷新。
struct IOSSettingsView: View {
    @AppStorage("appearance") private var appearance = AppearanceMode.system.rawValue
    @AppStorage("danmakuEnabled") private var danmakuEnabled = true
    @AppStorage("danmakuSpeed") private var danmakuSpeed = DanmakuSpeed.normal.rawValue
    @AppStorage("videoDisplayMode") private var displayMode = VideoDisplayMode.card.rawValue
    @AppStorage("cardStyle") private var cardStyle = CardStyle.solid.rawValue
    @AppStorage("favoriteBehavior") private var favoriteBehavior = FavoriteBehavior.defaultFolder.rawValue
    // 空降助手（键名与 SponsorPreferences 共用，播放器侧直接读 UserDefaults）
    @AppStorage(SponsorPreferences.enabledKey) private var sponsorEnabled = true
    @AppStorage(SponsorPreferences.modeKey) private var sponsorMode = SponsorSkipMode.automatic.rawValue
    @AppStorage(SponsorPreferences.categoriesKey) private var sponsorCategories = SponsorPreferences.defaultCategoriesStorage
    @AppStorage(SponsorPreferences.muteSegmentsKey) private var sponsorMutesSegments = true
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var cacheCleared = false
    /// 图标切换（iOS 官方换图标能力，见 `AppIconStore`）。
    @ObservedObject private var iconStore = AppIconStore.shared

    private var isCompactWidth: Bool { horizontalSizeClass == .compact }

    /// 紧凑宽度下「两列列表」会被运行时降级成单列，藏起无效选项（与 macOS 同一份规则）。
    private var availableDisplayModes: [VideoDisplayMode] {
        isCompactWidth ? VideoDisplayMode.allCases.filter { $0 != .list2 } : VideoDisplayMode.allCases
    }

    var body: some View {
        Form {
            iconSection
            appearanceSection
            danmakuSection
            sponsorSection
            displaySection
            favoriteSection
            storageSection
        }
    }

    // MARK: - 图标

    /// 图标选择：两个样式并排显示预览，点一下即由系统替换桌面图标。
    ///
    /// 用并排的预览卡而不是 `Picker`：换图标是**看图选**的事，缩略图比文字直观得多
    /// （系统「设置」里改壁纸/图标也是这个形态）。选中态用系统强调色描边 + 勾标记。
    @ViewBuilder
    private var iconSection: some View {
        Section {
            HStack(spacing: 16) {
                ForEach(AppIconStyle.allCases) { style in
                    IconChoiceCell(style: style,
                                   isSelected: iconStore.style == style,
                                   isEnabled: iconStore.isSupported) {
                        iconStore.select(style)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 6)

            if let message = iconStore.errorMessage {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        } header: {
            Text("图标")
        } footer: {
            Text(iconStore.isSupported
                 ? "切换后桌面图标由系统重新绘制，出现在主屏与 App 资源库；已打开的 App 不受影响。"
                 : "本设备不支持更换图标。")
        }
        // 回到前台时对一次系统状态：换图标是系统行为，可能被外部（如恢复备份）改回去。
        .onAppear { iconStore.refresh() }
    }

    // MARK: - 外观

    private var appearanceSection: some View {
        Section {
            Picker("主题", selection: $appearance) {
                ForEach(AppearanceMode.allCases) { mode in
                    Text(mode.label).tag(mode.rawValue)
                }
            }
        } header: {
            Text("外观")
        } footer: {
            Text("跟随系统时，App 外观与系统深浅色设置保持一致。")
        }
    }

    // MARK: - 弹幕

    private var danmakuSection: some View {
        Section {
            Toggle("默认开启弹幕", isOn: $danmakuEnabled)
            Picker("弹幕速度", selection: $danmakuSpeed) {
                ForEach(DanmakuSpeed.allCases) { speed in
                    Text(speed.label).tag(speed.rawValue)
                }
            }
        } header: {
            Text("弹幕")
        } footer: {
            Text("不透明度、字号、显示区域、显示类型等更多设置，在播放页的「弹幕设置」里调整。")
        }
    }

    // MARK: - 视频显示

    private var displaySection: some View {
        Section {
            Picker("列表样式", selection: $displayMode) {
                ForEach(availableDisplayModes) { mode in
                    Text(mode.label).tag(mode.rawValue)
                }
            }
            Picker("卡片样式", selection: $cardStyle) {
                ForEach(CardStyle.allCases) { style in
                    Text(style.label).tag(style.rawValue)
                }
            }
        } header: {
            Text("视频显示")
        } footer: {
            Text(SettingsShared.displayModeHint(compact: isCompactWidth))
        }
    }

    // MARK: - 收藏

    private var favoriteSection: some View {
        Section {
            Picker("收藏位置", selection: $favoriteBehavior) {
                ForEach(FavoriteBehavior.allCases) { item in
                    Text(item.label).tag(item.rawValue)
                }
            }
        } header: {
            Text("收藏")
        }
    }

    // MARK: - 空降助手

    private var sponsorSection: some View {
        Section {
            Toggle("自动跳过赞助片段", isOn: $sponsorEnabled)
            if sponsorEnabled {
                Picker("处理方式", selection: $sponsorMode) {
                    ForEach(SponsorSkipMode.allCases) { mode in
                        Text(mode.label).tag(mode.rawValue)
                    }
                }
                Toggle("静音类片段静音通过", isOn: $sponsorMutesSegments)
                ForEach(SponsorCategory.allCases) { category in
                    Toggle(category.displayName,
                           isOn: SettingsShared.sponsorCategoryBinding(category, storage: $sponsorCategories))
                }
            }
        } header: {
            Text("空降助手")
        } footer: {
            Text("片段由网友标注，通过第三方公开服务（SponsorBlock 兼容接口）获取。请求只上传视频 ID 的哈希前缀，服务端无法得知你在看哪个视频。该服务由社区个人维护，不可用时播放不受影响；命中时画面会弹出可撤销的跳过提示。")
        }
        .biliOnChange(of: sponsorEnabled) { _, _ in SettingsShared.notifySponsorSettingsChanged() }
        .biliOnChange(of: sponsorMode) { _, _ in SettingsShared.notifySponsorSettingsChanged() }
        .biliOnChange(of: sponsorMutesSegments) { _, _ in SettingsShared.notifySponsorSettingsChanged() }
        .biliOnChange(of: sponsorCategories) { _, _ in SettingsShared.notifySponsorSettingsChanged() }
    }

    // MARK: - 存储

    private var storageSection: some View {
        Section {
            Button {
                URLCache.shared.removeAllCachedResponses()
                BiliImages.clearCaches()
                cacheCleared = true
                Task {
                    await Task.biliSleep(seconds: 1.4)
                    cacheCleared = false
                }
            } label: {
                HStack {
                    Label("清除图片缓存", systemImage: "trash")
                    Spacer()
                    if cacheCleared {
                        Text("已清除").foregroundStyle(.secondary)
                    }
                }
            }
        } header: {
            Text("存储")
        }
    }
}

// MARK: - 图标选项

/// 单个图标选项：预览图 + 名称 + 选中态。
///
/// 预览图来自 asset catalog（`AppIconPrimary` / `AppIconLight`），由构建脚本从同一份
/// `.icon` 渲染而来，所以显示的就是系统实际会用的那张图，不会出现「预览与实物不符」。
private struct IconChoiceCell: View {
    let style: AppIconStyle
    let isSelected: Bool
    let isEnabled: Bool
    let action: () -> Void

    private var cornerRadius: CGFloat { 13 }

    var body: some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Image(style.previewImageName)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 64, height: 64)
                    // 图标本身已是圆角方形，这里不再裁剪，只加一层与系统一致的描边。
                    .overlay {
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .strokeBorder(isSelected ? Color.accentColor : Color.primary.opacity(0.12),
                                          lineWidth: isSelected ? 2.5 : 1)
                    }
                    .overlay(alignment: .bottomTrailing) {
                        // 选中标记：系统强调色圆底 + 白勾（与列表选中同一套语义）。
                        if isSelected {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 18))
                                .foregroundStyle(.white, Color.accentColor)
                                .offset(x: 5, y: 5)
                        }
                    }

                Text(style.label)
                    .font(.footnote)
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
            }
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.4)
        .accessibilityLabel(style.label)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }
}
#endif
