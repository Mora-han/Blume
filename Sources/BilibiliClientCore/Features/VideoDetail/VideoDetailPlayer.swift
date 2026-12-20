#if os(macOS)
import AppKit
#endif
import AVFoundation
import SwiftUI

extension VideoDetailView {
    // MARK: - 分P选集

    /// 当前应播放的分P cid：用户点选优先，未选时用详情默认 cid（第一个分P）。
    var activePageCid: Int {
        guard let view = detail?.view else { return 0 }
        if let selectedPageCid,
           view.pages?.contains(where: { $0.cid == selectedPageCid }) == true {
            return selectedPageCid
        }
        return view.cid
    }

    /// 下载入口用的请求描述：跟着当前选中的分P 走，并携带封面/UP/时长供离线元数据展示。
    func downloadRequest(for view: VideoDetailData.VideoView) -> DownloadRequest {
        let cid = activePageCid
        let page = view.pages?.first { $0.cid == cid }
        return DownloadRequest(bvid: view.bvid,
                               cid: cid,
                               title: view.title,
                               pageTitle: page?.part,
                               pageIndex: page?.page,
                               coverURL: view.pic,
                               ownerName: view.owner.name,
                               ownerMid: view.owner.mid,
                               duration: page?.duration ?? view.duration)
    }

    /// 分P选集：标题行 + 可横向滑动的分P卡片列表（点击切换播放）。
    func partSelector(_ pages: [VideoDetailData.VideoPage]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("共 \(pages.count) 个分P", systemImage: "list.number")
                .font(.caption)
                .foregroundStyle(.secondary)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 8) {
                    ForEach(pages) { page in
                        partCard(page)
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    /// 单个分P卡片：序号 + 标题 + 时长，横向排布、高度紧凑。
    func partCard(_ page: VideoDetailData.VideoPage) -> some View {
        let isCurrent = page.cid == activePageCid
        return Button {
            Task { await selectPart(page) }
        } label: {
            HStack(spacing: 8) {
                Text("P\(page.page)")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(isCurrent ? Color.white : Color.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(isCurrent ? Color.pink : Color.primary.opacity(0.1)))

                VStack(alignment: .leading, spacing: 2) {
                    Text(page.part)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                    Text(Formatters.duration(page.duration))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }

                Spacer(minLength: 0)

                if isCurrent {
                    Image(systemName: "play.fill")
                        .font(.caption2)
                        .foregroundStyle(Color.pink)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(width: 210, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: 10)
                    .fill(isCurrent ? Color.pink.opacity(0.1) : Color.cardSolidBackground)
                    .overlay {
                        RoundedRectangle(cornerRadius: 10)
                            .strokeBorder(isCurrent ? Color.pink.opacity(0.45) : Color.primary.opacity(0.1), lineWidth: 1)
                    }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverScale(scale: 1.02)
    }

    /// 切换分P：重载播放器与弹幕；播放窗口保持吸附，流程与首次进入一致。
    func selectPart(_ page: VideoDetailData.VideoPage) async {
        guard let view = detail?.view else { return }
        let cid = page.cid
        selectedPageCid = cid
        guard player.cid != cid || player.player == nil else { return }
        danmaku.reset()
        danmakuHeatmap = []
        subtitles = []
        currentSubtitleId = nil
        subtitleCues = []
        chapters = []
        async let playerTask: Void = player.load(aid: view.aid, bvid: view.bvid, cid: cid)
        async let dmTask: Void = loadDanmaku(cid: cid)
        async let metaTask: Void = loadPlayerMeta(bvid: view.bvid, cid: cid)
        _ = await (playerTask, dmTask, metaTask)
    }

    /// 播放画面区域。
    ///
    /// **几何由这里统一决定，播放器只负责填满**。
    ///
    /// 之前的问题：加载态用 `Rectangle`（严格服从外层的 `aspectRatio(.fit)`），
    /// 而 `IOSPlayerViewController`（`UIViewControllerRepresentable`）没有任何内在
    /// 尺寸，SwiftUI 会把它按「可用空间」撑开——于是视频一加载完，画面高度突然从
    /// 16:9 撑到可用高度，表现为「两侧被拉长、画面被裁」。
    ///
    /// 现在改成：外层用 `Color.black` 画底板并**显式给出 16:9 的固定高度**，
    /// 播放器作为 overlay 铺在这个盒子里。加载态、失败态、播放态三种情况共用
    /// 同一个盒子，转换时几何零变化。
    @ViewBuilder
    func playerSection(maxHeight: CGFloat? = nil) -> some View {
        playerStageContent
            // 按真实宽高比动态贴合容器（16:9 / 21:9 / 4:3 / 1:1 均零黑边自适应）
            .modifier(PlayerAspectBox(aspect: effectiveAspectRatio, explicitMaxHeight: maxHeight))
            .clipped()
    }

    @ViewBuilder
    var playerStageContent: some View {
        playerStage
            .clipped()
            .overlay { playerBorder }
        #if os(macOS)
        // 只有 macOS 需要知道画面的屏幕位置（分离窗口要精确覆盖到画面上）
        .background(
            PlayerAreaReporter(onFrame: { frame in
                playerArea.frame = frame
            })
        )
        #endif
    }

    /// 画面内容（加载 / 失败 / 播放三态）。放在与底板同尺寸的盒子里。
    @ViewBuilder
    var playerStage: some View {
        switch player.state {
        case .idle, .loading:
            ZStack {
                Color.black
                if let pic = detail?.view.pic ?? VideoPreviewRegistry.lookup(bvid)?.pic, !pic.isEmpty {
                    RemoteImage(url: Formatters.https(pic), variant: .card)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                }
                ProgressView()
                    .tint(.white)
                    .controlSize(.regular)
            }
        case .failed:
            ZStack {
                Color.black
                PlayerPlaceholderView(content: .failed(icon: "play.slash",
                                                       title: "播放失败",
                                                       detail: player.errorMessage ?? "未知错误") {
                    await retryPlayer()
                })
            }
        case .ready:
            if isPlayingInline, player.player != nil {
                // 播放器只负责填满给定的盒子：`.frame(maxWidth:.infinity, maxHeight:.infinity)`
                // 保证它接受外层尺寸，而不是反过来撑大外层。
                surface()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                // 画面已移入播放窗口（分离/全屏）：页面位置留空
                Color.clear
            }
        }
    }

    /// 非播放态的一圈细边（播放中不画，保持画面干净）。
    @ViewBuilder
    var playerBorder: some View {
        if !isPlayingInline {
            Rectangle()
                .strokeBorder(.white.opacity(0.08), lineWidth: 1)
        }
    }

    /// 画面当前是否正在页面内播放（决定页面显示播放组件还是空位）。
    var isPlayingInline: Bool {
        player.state == .ready && player.player != nil && !playbackWindow.isOpen
    }

    /// 视频下方统一外置控制栏（仅 macOS 非全屏场景显示，零重复）：
    /// 开启/正常可用功能保持清晰高对比白色（浅色模式下为主色），仅关闭/未开启态显示淡灰。
    @ViewBuilder
    var playbackToolbar: some View {
        #if os(iOS)
        EmptyView()
        #else
        if player.player != nil {
            HStack(spacing: 14) {
                if let text = player.onlineText, !text.isEmpty {
                    HStack(spacing: 5) {
                        Image(systemName: "person.2.fill")
                        Text("\(text) 人在看")
                            .monospacedDigit()
                    }
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary.opacity(0.9))
                    .lineLimit(1)
                    .help("同时在看的观众数")
                }

                Button {
                    danmakuEnabled.toggle()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: danmakuEnabled ? "text.bubble.fill" : "text.bubble")
                        Text("弹幕")
                    }
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(danmakuEnabled ? Color.primary : Color.secondary)
                    .padding(.vertical, 3)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(danmakuEnabled ? "关闭弹幕（⌘D）" : "开启弹幕（⌘D）")

                Button {
                    showDanmakuSettings = true
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.primary)
                        .padding(3)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("弹幕设置")
                .popover(isPresented: $showDanmakuSettings, arrowEdge: .bottom) {
                    DanmakuSettingsCard()
                        .biliPresentationCompactPopover()
                }

                Button {
                    toggleDetach()
                } label: {
                    Image(systemName: playbackWindow.isDetached ? "rectangle.inset.filled.and.person.filled" : "macwindow.badge.plus")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(playbackWindow.isDetached ? Color.accentColor : Color.primary)
                        .padding(3)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(playbackWindow.isDetached ? "吸附回播放页（⇧⌘D）" : "分离为独立窗口（⇧⌘D）")

                if playbackWindow.isDetached {
                    Button {
                        playbackWindow.toggleAlwaysOnTop()
                    } label: {
                        Image(systemName: playbackWindow.isAlwaysOnTop ? "pin.fill" : "pin")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(playbackWindow.isAlwaysOnTop ? Color.accentColor : Color.secondary)
                            .padding(3)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(playbackWindow.isAlwaysOnTop ? "取消置顶（⇧⌘P）" : "窗口置顶（⇧⌘P）")
                }

                Spacer(minLength: 6)

                if !chapters.isEmpty {
                    Button {
                        showChapterPopover.toggle()
                    } label: {
                        Image(systemName: "list.bullet")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(.primary)
                            .padding(3)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("视频章节")
                    .popover(isPresented: $showChapterPopover, arrowEdge: .bottom) {
                        PlayerOptionCardPopover(
                            title: "视频章节",
                            systemImage: "list.bullet",
                            items: chapters,
                            itemTitle: { $0.title },
                            itemSubtitle: { Formatters.duration(Int($0.from)) },
                            isSelected: { VideoMetaService.activeChapter(in: chapters, at: player.player?.currentTime().seconds ?? 0)?.id == $0.id },
                            onSelect: { chapter in
                                showChapterPopover = false
                                player.seek(to: chapter.from)
                            },
                            width: 276
                        )
                    }
                }

                if !subtitles.isEmpty {
                    let items: [PlayerChoiceItem<VideoSubtitleTrack?>] = [
                        PlayerChoiceItem(id: "__off__", title: "关闭字幕", value: nil)
                    ] + subtitles.map {
                        PlayerChoiceItem(id: $0.id, title: $0.lanDoc, value: $0)
                    }
                    Button {
                        showSubtitlePopover.toggle()
                    } label: {
                        Image(systemName: currentSubtitleId != nil ? "captions.bubble.fill" : "captions.bubble")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(currentSubtitleId != nil ? Color.primary : Color.secondary)
                            .padding(3)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("字幕")
                    .popover(isPresented: $showSubtitlePopover, arrowEdge: .bottom) {
                        PlayerOptionCardPopover(
                            title: "CC 字幕",
                            systemImage: "captions.bubble",
                            items: items,
                            itemTitle: { $0.title },
                            isSelected: { choice in
                                currentSubtitleId == choice.value?.id
                            },
                            onSelect: { choice in
                                showSubtitlePopover = false
                                let track = choice.value
                                Task { await selectSubtitle(track) }
                            },
                            width: 220
                        )
                    }
                }

                Button {
                    showSpeedPopover.toggle()
                } label: {
                    Text(PlayerController.speedText(player.speed))
                        .font(.system(size: 13, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 3)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("播放速度（Z/X/C）")
                .popover(isPresented: $showSpeedPopover, arrowEdge: .bottom) {
                    let items: [PlayerChoiceItem<Float>] = PlayerController.speedOptions.map {
                        PlayerChoiceItem(id: "\($0)", title: PlayerController.speedText($0), value: $0)
                    }
                    PlayerOptionCardPopover(
                        title: "播放速度",
                        systemImage: "gauge",
                        items: items,
                        itemTitle: { $0.title },
                        isSelected: { abs($0.value - player.speed) < 0.01 },
                        onSelect: { choice in
                            showSpeedPopover = false
                            player.setSpeed(choice.value)
                        },
                        width: 200
                    )
                }

                if !player.qualities.isEmpty {
                    Button {
                        showQualityPopover.toggle()
                    } label: {
                        Text(player.currentQualityName ?? "画质")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 3)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("清晰度")
                    .popover(isPresented: $showQualityPopover, arrowEdge: .bottom) {
                        PlayerOptionCardPopover(
                            title: "清晰度",
                            systemImage: "sparkles.tv",
                            items: player.qualities,
                            itemTitle: { $0.name },
                            isSelected: { $0.id == player.currentQualityId },
                            onSelect: { quality in
                                showQualityPopover = false
                                Task { await player.selectQuality(quality) }
                            },
                            width: 228
                        )
                    }
                }

                if menuState.supportsPiP {
                    Button {
                        menuState.performTogglePictureInPicture()
                    } label: {
                        Image(systemName: "pip")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(.primary)
                            .padding(3)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("画中画")
                }

                Button {
                    menuState.performToggleFullscreen()
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.primary)
                        .padding(3)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("全屏（⌘F）")
            }
            .padding(.vertical, 2)
        }
        #endif
    }

    /// 分离/吸附：分离后成为普通可移动缩放窗口，再点一次把画面收回页面内。
    func toggleDetach() {
        guard player.state == .ready, player.player != nil else { return }
        if playbackWindow.isDetached {
            closePlaybackWindow()
        } else if !playbackWindow.isOpen {
            presentPlaybackWindow()
        }
    }

    /// 创建分离窗口并把同一个播放组件搬进去（窗口正好盖住页面里的画面位置）。
    ///
    /// 只有 macOS 会真的走到这里：「分离窗口」在 iOS 没有对应概念
    /// （`PlayerWindowController.present` 是空实现，调用点也全在 `#if os(macOS)` 里），
    /// 所以拿不到播放区位置时的兜底 frame 只按主窗口算，iOS 侧不需要第二份分支。
    func presentPlaybackWindow() {
        bindSystemPlayer()
        var frame = playerArea.frame
        if frame.width < 40 || frame.height < 40 {
            // 拿不到播放区位置（还没布局完 / 窗口刚建）就退回主窗口整块
            #if os(macOS)
            frame = AppDelegate.mainWindow()?.frame
                ?? CGRect(x: 240, y: 240, width: 640, height: 360)
            #else
            frame = CGRect(x: 240, y: 240, width: 640, height: 360)
            #endif
        }
        let controller = playbackWindow
        controller.onCloseRequested = { [weak controller] in
            controller?.onCloseRequested = nil
            controller?.close()
        }
        let title = detail?.view.title ?? "视频播放"
        let ratio = effectiveAspectRatio
        controller.present(frame: frame,
                           title: title,
                           aspectRatio: ratio,
                           content: AnyView(surface()))
    }

    /// 关闭播放窗口：画面自动回到页面内继续播放。
    func closePlaybackWindow() {
        playbackWindow.onCloseRequested = nil
        playbackWindow.close()
    }

    /// 被新页面盖住 / 切走标签：像「自动暂停」一样停下来。
    ///
    /// 只暂停、不拆播放器——进度和缓冲都留在原地，回来接着放，也省掉重新拉流。
    /// 暂停的 `AVPlayer` 不解码、不下载，占用可以忽略。
    func pausePlayback() {
        PlaybackMenuState.shared.unbind()
        closePlaybackWindow()
        danmaku.reset()
        player.pauseForNavigation()
    }

    /// 回到本页：画面停在离开时的位置（**保持暂停**，不自动续播），把弹幕补回来。
    func restoreAfterReturn() {
        // 页面被销毁重建时 `detail` 是空的，`load()` 会自己把弹幕拉回来；
        // 页面仍然活着时 `load()` 走早退分支，弹幕得在这里补。
        guard detail != nil else { return }
        Task { await loadDanmaku(cid: activePageCid) }
    }

    /// 把页面上的三个开关挂到顶部“播放”菜单：菜单点与页面点完全等价。
    func bindPlaybackMenu() {
        PlaybackMenuState.shared.bind(
            danmakuEnabled: danmakuEnabled,
            isDetached: playbackWindow.isDetached,
            isAlwaysOnTop: playbackWindow.isAlwaysOnTop,
            toggleDanmaku: { danmakuEnabled.toggle() },
            toggleDetach: { toggleDetach() },
            toggleAlwaysOnTop: { playbackWindow.toggleAlwaysOnTop() }
        )
    }

    /// 连播队列控制条（仅在当前视频属于连播队列时展示：支持切歌、切模式、退出队列）。
    var queueBanner: some View {
        let currentIdx = (queue.index(of: bvid) ?? 0) + 1
        let prevBvid = queue.previousBvid(before: bvid)
        let nextBvid = queue.nextBvid(after: bvid)
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Label("连播 · \(queue.queueTitle)", systemImage: "music.note.list")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                    .lineLimit(1)
                Text("第 \(currentIdx) / \(queue.items.count) 个 · \(queue.loopMode.title)")
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 4)

            Button {
                queue.cycleLoopMode()
            } label: {
                Image(systemName: queue.loopMode.symbol)
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .frame(width: 30, height: 30)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("切换循环模式")

            Button {
                if let prevBvid { router.openVideo(prevBvid) }
            } label: {
                Image(systemName: "backward.end.fill")
                    .font(.subheadline)
                    .foregroundStyle(prevBvid != nil ? Color.primary : Color.secondary.opacity(0.35))
                    .frame(width: 30, height: 30)
            }
            .buttonStyle(.plain)
            .disabled(prevBvid == nil)
            .accessibilityLabel("上一个视频")

            Button {
                if let nextBvid { router.openVideo(nextBvid) }
            } label: {
                Image(systemName: "forward.end.fill")
                    .font(.subheadline)
                    .foregroundStyle(nextBvid != nil ? Color.primary : Color.secondary.opacity(0.35))
                    .frame(width: 30, height: 30)
            }
            .buttonStyle(.plain)
            .disabled(nextBvid == nil)
            .accessibilityLabel("下一个视频")

            Button {
                queue.clear()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("退出连播队列")
        }
    }

    /// 视频章节横向快捷跳转条（仅当视频包含章节节点时显示）。
    var chaptersSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("视频章节（共 \(chapters.count) 节）", systemImage: "list.bullet.rectangle")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 8) {
                    ForEach(chapters) { chapter in
                        Button {
                            player.seek(to: chapter.from)
                        } label: {
                            HStack(spacing: 6) {
                                Text(Formatters.duration(Int(chapter.from)))
                                    .font(.caption2.weight(.semibold))
                                    .monospacedDigit()
                                    .foregroundStyle(Color.accentColor)
                                Text(chapter.title)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(Color.primary.opacity(0.06),
                                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    /// 播放组件：同一份视图既放在页内，也放进按需窗口；画面区不带任何悬浮按钮。
    func surface() -> VideoPlayerSurface {
        let posterPic = detail?.view.pic ?? VideoPreviewRegistry.lookup(bvid)?.pic ?? ""
        return VideoPlayerSurface(
            playerController: player,
            engine: danmaku,
            danmakuSettings: danmakuSettings,
            subtitles: subtitles,
            currentSubtitleId: currentSubtitleId,
            subtitleCues: subtitleCues,
            chapters: chapters,
            danmakuHeatmap: danmakuHeatmap,
            posterURL: Formatters.https(posterPic),
            onSelectSubtitle: { track in
                Task { await selectSubtitle(track) }
            }
        )
    }

    /// 当前弹幕设置（与设置页共用同一批 `@AppStorage` 键，改完立刻推给渲染层）
    var danmakuSettings: DanmakuSettings {
        DanmakuSettings(opacity: danmakuOpacity,
                        fontScale: danmakuFontScale,
                        fullscreenScale: danmakuFullscreenScale,
                        displayArea: DanmakuDisplayArea(rawValue: danmakuDisplayArea) ?? .full,
                        showsFloating: danmakuShowsFloating,
                        showsTop: danmakuShowsTop,
                        showsBottom: danmakuShowsBottom,
                        allowsOverlap: danmakuAllowsOverlap)
    }

    /// 播放窗口建起时把当前视频注册为系统“正在播放”，媒体键（F7/F8/F9）
    /// 与控制中心进度条才会路由到这个播放器。
    func bindSystemPlayer() {
        guard let view = detail?.view else { return }
        SystemMediaCenter.shared.bind(
            player: player,
            title: view.title,
            artist: view.owner.name,
            artworkURL: Formatters.https(view.pic)
        )
    }

    func loadDanmaku(cid: Int) async {
        // 优先并发拉取 B 站官方高能进度条（PBP 曲线）作为首帧兜底；弹幕到达前即有高能波形
        let aid = detail?.view.aid ?? 0
        let currentBvid = detail?.view.bvid ?? bvid
        Task(priority: .utility) {
            let official = await DanmakuHeatmap.fetchOfficialPBP(aid: aid, bvid: currentBvid, cid: cid)
            guard !official.isEmpty else { return }
            await MainActor.run {
                if activePageCid == cid, danmakuHeatmap.isEmpty {
                    danmakuHeatmap = official
                }
            }
        }
        do {
            let items = try await DanmakuService.fetch(cid: cid)
            guard activePageCid == cid, !Task.isCancelled else { return }
            danmaku.load(items)
            let pageDuration = detail?.view.pages?.first { $0.cid == cid }?.duration
                ?? detail?.view.duration
                ?? 0
            if pageDuration > 1 && danmakuHeatmap.isEmpty {
                let dur = Double(pageDuration)
                let wave = await Task.detached(priority: .utility) {
                    DanmakuHeatmap.build(from: items, duration: dur)
                }.value
                if activePageCid == cid && danmakuHeatmap.isEmpty {
                    danmakuHeatmap = wave
                }
            }
        } catch {
            // 弹幕拉取失败不影响播放，静默忽略
        }
    }

    func loadPlayerMeta(bvid: String, cid: Int) async {
        let meta = await VideoMetaService.fetchMeta(bvid: bvid, cid: cid)
        guard activePageCid == cid else { return }
        subtitles = meta.subtitles
        chapters = meta.chapters
    }

    func selectSubtitle(_ track: VideoSubtitleTrack?) async {
        guard let track else {
            currentSubtitleId = nil
            subtitleCues = []
            return
        }
        currentSubtitleId = track.id
        let cues = await VideoMetaService.fetchCues(from: track.url)
        guard currentSubtitleId == track.id else { return }
        subtitleCues = cues
    }

    func retryPlayer() async {
        guard let view = detail?.view else { return }
        // 用 activePageCid 而不是 view.cid：用户切过分 P 后两者不同，
        // 用 view.cid 会让「重试」跳回第一个分 P（与 load()/selectPart 不一致）。
        await player.retry(aid: view.aid, bvid: view.bvid, cid: activePageCid)
    }

    func loadTags(aid: Int, bvid: String) async {
        do {
            tags = try await VideoService().tags(aid: aid, bvid: bvid)
        } catch {
            // 标签拉取失败不影响视频页，静默忽略
        }
    }

    /// 视频 TAG 实色小卡片；点击用标签内容进入搜索页。
    func tagButton(_ tag: VideoTagData) -> some View {
        Button {
            router.path.append(AppRoute(search: tag.tagName))
        } label: {
            Text(tag.tagName)
                .font(.callout)
                .lineLimit(1)
                .foregroundStyle(.primary)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Color.cardSolidBackground)
                        .overlay {
                            RoundedRectangle(cornerRadius: 10)
                                .strokeBorder(.primary.opacity(0.12), lineWidth: 1)
                        }
                }
        }
        .buttonStyle(.plain)
    }
}
