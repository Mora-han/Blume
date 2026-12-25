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
    @AppStorage("autoPlayNextPart") private var autoPlayNextPart = true
    @AppStorage("backgroundAudioPlayback") private var backgroundAudioPlayback = true
    @AppStorage("videoDisplayMode") private var displayMode = VideoDisplayMode.card.rawValue
    @AppStorage(HomeFeedGridMetrics.customColumnsKey) private var homeCustomColumns = 0
    @AppStorage(DynamicFeedGridMetrics.customColumnsKey) private var dynamicCustomColumns = 0
    @AppStorage("favoriteBehavior") private var favoriteBehavior = FavoriteBehavior.defaultFolder.rawValue
    @AppStorage(RecommendSource.storageKey) private var recommendSource = RecommendSource.web.rawValue
    @ObservedObject private var appAuth = AppFeedAuthStore.shared
    @ObservedObject private var updateChecker = IOSUpdateChecker.shared
    @State private var showAppAuth = false
    // 空降助手（键名与 SponsorPreferences 共用，播放器侧直接读 UserDefaults）
    @AppStorage(SponsorPreferences.enabledKey) private var sponsorEnabled = true
    @AppStorage(SponsorPreferences.modeKey) private var sponsorMode = SponsorSkipMode.automatic.rawValue
    @AppStorage(SponsorPreferences.categoriesKey) private var sponsorCategories = SponsorPreferences.defaultCategoriesStorage
    @AppStorage(SponsorPreferences.muteSegmentsKey) private var sponsorMutesSegments = true
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var cacheCleared = false
    @State private var cacheSizeText = ""

    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    private var isCompactWidth: Bool { horizontalSizeClass == .compact }

    /// 紧凑宽度下「两列列表」会被运行时降级成单列，藏起无效选项（与 macOS 同一份规则）。
    private var availableDisplayModes: [VideoDisplayMode] {
        isCompactWidth ? VideoDisplayMode.allCases.filter { $0 != .list2 } : VideoDisplayMode.allCases
    }

    var body: some View {
        Form {
            appearanceSection
            recommendSection
            playbackSection
            danmakuSection
            sponsorSection
            displaySection
            favoriteSection
            storageSection
            updateSection
        }
        .onAppear { refreshCacheSize() }
        .sheet(isPresented: $showAppAuth) {
            AppFeedAuthView()
        }
        .sheet(item: $updateChecker.manualUpdate) { update in
            IOSUpdateSheet(update: update)
        }
        .alert("版本更新", isPresented: Binding(
            get: { updateChecker.manualAlertMessage != nil },
            set: { if !$0 { updateChecker.manualAlertMessage = nil } }
        )) {
            Button("好", role: .cancel) {}
        } message: {
            Text(updateChecker.manualAlertMessage ?? "")
        }
    }

    // MARK: - 推荐来源

    private var recommendSection: some View {
        Section {
            Picker("推荐来源", selection: $recommendSource) {
                ForEach(RecommendSource.allCases) { item in
                    Text(item.label).tag(item.rawValue)
                }
            }
            if recommendSource == RecommendSource.app.rawValue {
                if appAuth.isAuthorized {
                    HStack {
                        Label("已授权 App 端个性化推荐", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        Spacer()
                        Button("解除授权", role: .destructive) {
                            appAuth.clear()
                        }
                        .font(.footnote)
                    }
                } else {
                    Button {
                        showAppAuth = true
                    } label: {
                        Label("扫码授权 App 端推荐", systemImage: "qrcode")
                    }
                }
            }
        } header: {
            Text("首页推荐")
        } footer: {
            Text("「App 端」与手机官方 B 站 App 使用同一推荐流与兴趣画像，首次使用建议扫码授权（不影响网页端登录）。")
        }
    }

    private func refreshCacheSize() {
        let bytes = BiliImages.diskCacheUsageBytes()
        cacheSizeText = Self.byteFormatter.string(fromByteCount: bytes)
    }

    // MARK: - 播放

    private var playbackSection: some View {
        Section {
            Toggle("自动连播下一分 P", isOn: $autoPlayNextPart)
            Toggle("后台继续播放音频", isOn: $backgroundAudioPlayback)
        } header: {
            Text("播放")
        } footer: {
            Text("切回桌面或锁屏时可继续听视频与直播，并支持控制中心媒体控制。")
        }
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
        let maxHomeCols = isCompactWidth ? 5 : 8
        let maxDynamicCols = isCompactWidth ? 4 : 6
        return Section {
            Picker("列表样式", selection: $displayMode) {
                ForEach(availableDisplayModes) { mode in
                    Text(mode.label).tag(mode.rawValue)
                }
            }
            if displayMode == VideoDisplayMode.card.rawValue {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("视频卡片每行列数")
                        Spacer()
                        Text(homeCustomColumns == 0 ? "自动" : "\(min(max(homeCustomColumns, 0), maxHomeCols)) 列")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Slider(
                        value: Binding(
                            get: { Double(min(max(homeCustomColumns, 0), maxHomeCols)) },
                            set: { homeCustomColumns = Int($0.rounded()) }
                        ),
                        in: 0...Double(maxHomeCols),
                        step: 1
                    )
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("动态每行列数")
                    Spacer()
                    Text(dynamicCustomColumns == 0 ? "自动" : "\(min(max(dynamicCustomColumns, 0), maxDynamicCols)) 列")
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Slider(
                    value: Binding(
                        get: { Double(min(max(dynamicCustomColumns, 0), maxDynamicCols)) },
                        set: { dynamicCustomColumns = Int($0.rounded()) }
                    ),
                    in: 0...Double(maxDynamicCols),
                    step: 1
                )
            }
        } header: {
            Text("视频与动态显示")
        } footer: {
            Text(displayFooter)
        }
    }

    /// 「视频显示」的说明：滑动到最左侧「自动」即按屏幕宽度自适应排布。
    private var displayFooter: String {
        SettingsShared.displayModeHint(compact: isCompactWidth)
            + "\n\n滑块拖到最左侧「自动」时按屏幕宽度自适应排布。"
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
                refreshCacheSize()
                cacheCleared = true
                UINotificationFeedbackGenerator().notificationOccurred(.success)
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
                    } else if !cacheSizeText.isEmpty {
                        Text(cacheSizeText)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
            }
        } header: {
            Text("存储")
        }
    }

    // MARK: - 版本更新

    private var updateSection: some View {
        Section {
            HStack {
                Text("当前版本")
                Spacer()
                Text("\(BuildInfo.version)（\(BuildInfo.build)）")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }

            Toggle("启动时自动检查更新", isOn: Binding(
                get: { updateChecker.autoCheckEnabled },
                set: { updateChecker.autoCheckEnabled = $0 }
            ))

            Button {
                if let update = updateChecker.latestUpdate {
                    updateChecker.manualUpdate = update
                } else {
                    Task { await updateChecker.checkManually() }
                }
            } label: {
                HStack {
                    if let update = updateChecker.latestUpdate {
                        Label("发现新版本 \(update.version)", systemImage: "sparkles")
                            .foregroundStyle(Color.accentColor)
                    } else {
                        Label("检查更新", systemImage: "arrow.triangle.2.circlepath")
                    }
                    Spacer()
                    if updateChecker.isChecking {
                        ProgressView()
                    }
                }
            }
            .disabled(updateChecker.isChecking)
        } header: {
            Text("版本更新")
        } footer: {
            if let last = updateChecker.lastCheckDate {
                Text("上次检查：\(last.formatted(date: .abbreviated, time: .shortened))。iOS 沙盒不支持应用内替换安装包，检测到新版后可前往下载 IPA 覆盖重签。")
            } else {
                Text("iOS 沙盒不支持应用内替换安装包，检测到新版后可前往下载 IPA 覆盖重签。")
            }
        }
    }
}
#endif
