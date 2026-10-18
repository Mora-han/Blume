#if os(iOS)
import SwiftUI

/// iOS 应用内设置页（系统「设置」那种分组列表形态）。
///
/// 与 macOS 的 `SettingsView` 读同一批 `@AppStorage` 键、用同一份提示文案与
/// 分类开关绑定（见 `SettingsShared`），所以两端改一处等于改两处；
/// 形态按各平台惯例走：macOS 是系统设置窗口里的普通分组行，这里是 `Form`。
///
/// 入口只有 App 内两处：右上角齿轮（「我的」标签）与账户卡里的「设置」。
/// 不再往系统「设置」里塞本 App 面板——那里的开关与 App 内是两套排版，
/// 且改完要切回 App 才刷新，做成应用内页面后即时生效、改动立刻可见。
struct IOSSettingsView: View {
    @EnvironmentObject private var session: SessionStore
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
    @State private var showLogin = false

    private var isCompactWidth: Bool { horizontalSizeClass == .compact }

    /// 紧凑宽度下「两列列表」会被运行时降级成单列，藏起无效选项（与 macOS 同一份规则）。
    private var availableDisplayModes: [VideoDisplayMode] {
        isCompactWidth ? VideoDisplayMode.allCases.filter { $0 != .list2 } : VideoDisplayMode.allCases
    }

    var body: some View {
        Form {
            accountSection
            appearanceSection
            danmakuSection
            sponsorSection
            displaySection
            favoriteSection
            storageSection
            aboutSection
        }
        .sheet(isPresented: $showLogin) {
            LoginView().environmentObject(session)
        }
    }

    // MARK: - 账户

    @ViewBuilder
    private var accountSection: some View {
        Section {
            if session.loggedIn, let user = session.user {
                HStack(spacing: 14) {
                    RemoteImage(url: Formatters.https(user.face), variant: .avatar)
                        .frame(width: 44, height: 44)
                        .clipShape(Circle())
                    VStack(alignment: .leading, spacing: 3) {
                        Text(user.name)
                            .font(.body.weight(.semibold))
                            .lineLimit(1)
                        Text("Lv.\(user.level) · 关注 \(Formatters.count(user.following)) · 粉丝 \(Formatters.count(user.follower))")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .padding(.vertical, 4)

                Button(role: .destructive) {
                    session.logout()
                } label: {
                    Label("退出登录", systemImage: "rectangle.portrait.and.arrow.right")
                }
            } else {
                Button {
                    showLogin = true
                } label: {
                    Label("扫码登录", systemImage: "qrcode")
                }
                Text("登录后可同步收藏夹、观看历史与稍后再看。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("账户")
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
        .biliOnChange(of: sponsorEnabled) { _, _ in notifySponsorSettingsChanged() }
        .biliOnChange(of: sponsorMode) { _, _ in notifySponsorSettingsChanged() }
        .biliOnChange(of: sponsorMutesSegments) { _, _ in notifySponsorSettingsChanged() }
        .biliOnChange(of: sponsorCategories) { _, _ in notifySponsorSettingsChanged() }
    }

    /// 通知正在播放的页面按新设置重新筛片段。
    private func notifySponsorSettingsChanged() {
        NotificationCenter.default.post(name: .sponsorPreferencesDidChange, object: nil)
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

    // MARK: - 关于

    private var aboutSection: some View {
        Section {
            HStack {
                Text("版本")
                Spacer()
                Text("\(BuildInfo.version)（\(BuildInfo.build)）")
                    .foregroundStyle(.secondary)
            }
            Button {
                if let url = URL(string: "https://github.com/Mora-han/BilibiliClient") {
                    AppPlatform.openExternally(url)
                }
            } label: {
                HStack {
                    Label("GitHub 项目主页", systemImage: "link")
                    Spacer()
                    Image(systemName: "arrow.up.right")
                        .foregroundStyle(.tertiary)
                }
            }
        } header: {
            Text("关于")
        } footer: {
            Text("原生 SwiftUI 客户端 · 数据接口来自社区整理的 bilibili-API-collect，仅用于个人学习研究。")
        }
    }
}

/// 设置页的 sheet 外壳：系统导航栏 + 「完成」。
///
/// iPhone / iPad 都是整页 sheet（设置里有列表与开关，popover 太挤）；
/// 导航容器与账户卡共用 `BiliSheetNavigation`，iOS 15 上也一致。
struct IOSSettingsSheet: View {
    @EnvironmentObject private var session: SessionStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        BiliSheetNavigation {
            IOSSettingsView()
                .navigationTitle("设置")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .biliTrailing) {
                        Button("完成") { dismiss() }
                    }
                }
        }
        .environmentObject(session)
    }
}
#endif
