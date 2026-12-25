import AVFoundation
import Foundation
import VideoToolbox

@MainActor
final class PlayerController: ObservableObject {
    /// 全局唯一的视频播放器。
    ///
    /// 播放页会被导航栈销毁重建（进新页面再返回、切标签回来时重建渲染），播放器要是
    /// 跟着页面里的 `@StateObject` 走，就会连播放位置一起丢掉——表现就是回来时黑屏、
    /// 从头开始拉流。做成单例后，重建出来的新页面直接接上同一个 `AVPlayer`：
    /// 位置原地保留，重新挂上就能接着放，也省掉一次重新起播的开销。
    static let shared = PlayerController()

    @Published var player: AVPlayer?
    @Published var state: LoadState = .idle
    @Published var errorMessage: String?
    @Published var qualities: [Quality] = []
    @Published var currentQualityId: Int?
    /// 视频在线人数展示文本（如 "9.4万+"），随播放加载拉取
    @Published var onlineText: String?
    /// 当前播放倍速。
    ///
    /// macOS 的自绘控制栏里有倍速按钮（`PlayerBarModel.speed`），iOS 用系统控件、
    /// AVPlayerViewController **没有**倍速入口 —— 这里存一份权威值，两端共用
    /// `speedOptions`，切清晰度/换视频重建 AVPlayer 时一并套回去。
    @Published private(set) var speed: Float = 1

    /// 可选倍速档位与文案（macOS 控制栏与 iOS 页面工具行共用，避免两处各写一份）。
    static let speedOptions: [Float] = [0.5, 0.75, 1, 1.25, 1.5, 2]

    static func speedText(_ value: Float) -> String {
        String(format: "%g×", value)
    }

    /// 切换倍速：立即生效，并写进 `defaultRate` 让播放器自己的续播/恢复也用这个速度。
    func setSpeed(_ newSpeed: Float) {
        speed = newSpeed
        guard let player else { return }
        player.biliDefaultRate = newSpeed
        if player.timeControlStatus == .playing {
            player.rate = newSpeed
        }
    }

    enum LoadState {
        case idle
        case loading
        case ready
        case failed
    }

    struct Quality: Identifiable, Hashable {
        let id: Int
        let name: String
    }

    private let dashLoader = DASHStreamEngine.shared
    private let service = VideoService()
    private var aid = 0
    private var bvid = ""
    /// 当前已加载分P的 cid（尚未加载时为 0，供页面判断是否需要切换）。
    private(set) var cid = 0
    private var loadedKey: String?
    /// 加载代次：切视频 / 切清晰度 / 停止时递增，防止过期异步网络请求回来产生幽灵后台音频。
    private var loadGeneration = 0
    /// 是否处于无缝切换清晰度过程中（保留现有 AVPlayer 实例避免全屏销毁）。
    @Published private(set) var isSwitchingQuality = false
    /// 当前视频流的真实宽高比（宽 / 高），供大屏播放页自适应尺寸与竖屏专属排版。
    @Published private(set) var videoAspectRatio: CGFloat?
    /// 是否正在拖拽进度条（拖动期间暂停空降助手自动跳过，避免与用户手势打架）。
    var isUserScrubbing = false
    private var reportTask: Task<Void, Never>?
    /// 播放监控：只为系统"正在播放"上报（控制中心/媒体键）、缓冲自愈与失败降级服务
    private var playbackObserver: Any?
    private var statusObservation: NSKeyValueObservation?
    private var itemStatusObservation: NSKeyValueObservation?
    private var keepUpObservation: NSKeyValueObservation?
    private var stallObserver: NSObjectProtocol?
    private var durationObservation: NSKeyValueObservation?
    private var presentationSizeObservation: NSKeyValueObservation?
    private var hasAttemptedMP4Fallback = false
    /// 起播耗时统计：用于量化验证 `load → playURL → media → asset → playing` 的优化收益
    private var startupClockStart: ContinuousClock.Instant?
    private var startupTargetKey: String?
    /// Seek 合并控制：拖动/连点期间只保留最新目标，避免多个 AVPlayer.seek 串行排队卡死
    private var isSeekInFlight = false
    private var pendingSeekTarget: (seconds: Double, exact: Bool)?
    /// F9 / 右方向键长按 2 倍速快进的状态（恢复按下前的播放状态用）
    private var holdActive = false
    private var rateBeforeHold: Float = 1
    private var wasPlayingBeforeHold = false

    // MARK: 导航期间的暂停 / 续播

    /// 播放页的挂载代次：每次有播放页挂上来就 +1。离开播放页时记下当时的代次，
    /// 窗口期内代次没变才真的停（切标签那种「销毁后马上重建」会把它取消掉）。
    private var attachGeneration = 0
    /// 当前持有单例播放器的 `VideoDetailView` 实例 ID：避免子视频页晚到的 `onDisappear` 误杀刚切回来的原视频。
    private var activeOwnerID: UUID?
    /// 离开播放页后的延迟停止任务。
    private var pendingDetachStop: Task<Void, Never>?

    // MARK: 空降助手

    /// 进度条上要画的空降片段标记（切视频 / 切分P / 改设置时更新一次）。
    @Published private(set) var sponsorMarkers: [SponsorMarker] = []
    /// 刚刚发生的一次自动跳过，用于画面的轻提示；几秒后自动清空。
    @Published private(set) var sponsorNotice: SponsorNotice?
    /// 判定逻辑（纯值类型，不碰播放器）。
    private var sponsorEngine = SponsorSkipEngine()
    private var sponsorObserver: Any?
    private var sponsorPreferencesObserver: Any?
    private var sponsorLoadTask: Task<Void, Never>?
    private var sponsorNoticeTask: Task<Void, Never>?
    /// 播放器的静音是不是我们按下去的——只有自己按的才由自己恢复。
    private var sponsorDidMute = false
    /// 空降判定的节拍间隔（秒），与观察者的 interval 保持一致。
    private static let sponsorTickInterval: TimeInterval = 0.25

    var currentQualityName: String? {
        guard let currentQualityId else { return nil }
        return qualities.first { $0.id == currentQualityId }?.name
    }

    // MARK: - 控制条操作

    func togglePlay() {
        guard let player else { return }
        if player.timeControlStatus == .playing {
            player.pause()
        } else {
            player.play()
        }
    }

    /// 暂停状态下恢复播放（系统媒体键 F8/播放指令用）
    func playIfPaused() {
        guard let player, player.timeControlStatus != .playing else { return }
        player.play()
    }

    /// 播放中暂停（系统媒体键 F8/暂停指令用）
    func pauseIfPlaying() {
        guard let player, player.timeControlStatus == .playing else { return }
        player.pause()
    }

    // MARK: - 导航期间的暂停

    /// 被新页面盖住、或切到别的标签：**暂停**而不是拆掉播放器。
    ///
    /// 进度、缓冲都还在，回到本页时仍是暂停状态——「进入新界面自动暂停」的手感，
    /// 想继续看按一下播放即可，不会自动播起来。暂停状态的 `AVPlayer` 不解码、
    /// 不拉流，占用可以忽略。
    func pauseForNavigation(owner: UUID? = nil, bvid: String? = nil) {
        if let owner, let active = activeOwnerID, active != owner { return }
        if let bvid, !self.bvid.isEmpty, self.bvid != bvid { return }
        flushHistory()
        guard let player, player.timeControlStatus == .playing else { return }
        player.pause()
    }

    /// 立即异步上报当前观看进度（切视频、切标签、退出播放页、应用退后台时调用）。
    func flushHistory(completed: Bool = false) {
        guard !bvid.isEmpty, aid > 0, cid > 0 else { return }
        let reportAid = aid
        let reportCid = cid
        let progressValue: Int
        if completed {
            progressValue = -1
        } else if let player {
            let seconds = player.currentTime().seconds
            guard seconds.isFinite, seconds >= 0 else { return }
            progressValue = Int(seconds)
        } else {
            return
        }
        Task {
            await HistoryReporter.report(aid: reportAid, cid: reportCid, progress: progressValue)
        }
    }

    /// 当前是否就是这一个视频、且已经加载过（页面被重建时用来避免重新起播）。
    func isLoaded(bvid: String, cid: Int) -> Bool {
        loadedKey == "\(bvid):\(cid)"
    }

    /// 播放页视图挂上来（首次进入 / 返回重现 / 被重建）：记录当前活跃宿主并取消「离开页面」的延迟停止。
    func attachView(owner: UUID? = nil) {
        if let owner {
            activeOwnerID = owner
        }
        attachGeneration += 1
        pendingDetachStop?.cancel()
        pendingDetachStop = nil
    }

    /// 用户真的离开了播放页（弹出、退出）：延迟一小会儿停掉播放器——释放资源、
    /// 上报观看进度。
    ///
    /// 必须同时校验 `owner` 与 `bvid`：若返回上一页时原页面已先触发 `onAppear`，
    /// 子页面晚到的 `onDisappear` 绝不能把刚切回来的原视频停掉或置回 `.idle`。
    func scheduleStopAfterDeparture(owner: UUID? = nil,
                                    bvid: String? = nil,
                                    shouldStop: @escaping @MainActor () -> Bool) {
        if let owner, let active = activeOwnerID, active != owner { return }
        if let bvid, !self.bvid.isEmpty, self.bvid != bvid { return }
        let generation = attachGeneration
        pendingDetachStop?.cancel()
        pendingDetachStop = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard !Task.isCancelled, let self, self.attachGeneration == generation else { return }
            if let owner, let active = self.activeOwnerID, active != owner { return }
            if let bvid, !self.bvid.isEmpty, self.bvid != bvid { return }
            guard shouldStop() else { return }
            self.stop()
        }
    }

    /// 进入长按 2 倍速快进：扩宽流媒体预取窗口至 5 片 + 前瞻缓冲 30s，彻底防止 2× 播几秒后缓冲耗尽卡死。
    func beginHoldFastForward() {
        guard let player, !holdActive else { return }
        holdActive = true
        rateBeforeHold = speed
        wasPlayingBeforeHold = player.timeControlStatus != .paused
        dashLoader.setFastForwardMode(true)
        player.currentItem?.preferredForwardBufferDuration = 30.0
        player.automaticallyWaitsToMinimizeStalling = false
        player.playImmediately(atRate: 2.0)
    }

    /// 结束长按快进：恢复预取窗口与按住前的播放状态（若此前在播则立即以原速续播，绝不僵在暂停/缓冲态）。
    func endHoldFastForward() {
        guard let player, holdActive else { return }
        holdActive = false
        dashLoader.setFastForwardMode(false)
        player.currentItem?.preferredForwardBufferDuration = 20.0
        player.automaticallyWaitsToMinimizeStalling = true
        if wasPlayingBeforeHold {
            let targetRate = rateBeforeHold > 0 ? rateBeforeHold : 1.0
            player.playImmediately(atRate: targetRate)
        } else {
            player.pause()
        }
    }

    /// 随拉随放快速跳转：立刻通知 `DASHStreamEngine` 抢跑预热目标分片，并与 `AVPlayer` 关键帧跳转并行推进。
    func seek(to seconds: Double, exact: Bool = false) {
        guard player != nil else { return }
        let clamped = max(seconds, 0)
        dashLoader.notifySeek(to: clamped)
        if isSeekInFlight {
            pendingSeekTarget = (clamped, exact)
            return
        }
        performSeek(to: clamped, exact: exact)
    }

    private func performSeek(to seconds: Double, exact: Bool) {
        guard let player else {
            isSeekInFlight = false
            pendingSeekTarget = nil
            return
        }
        isSeekInFlight = true
        let target = CMTime(seconds: seconds, preferredTimescale: 600)
        let tolerance = exact ? CMTime.zero : CMTime(seconds: 0.6, preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isSeekInFlight = false
                if let next = self.pendingSeekTarget {
                    self.pendingSeekTarget = nil
                    self.performSeek(to: next.seconds, exact: next.exact)
                } else {
                    SystemMediaCenter.shared.syncNowPlaying(force: true)
                }
            }
        }
    }

    func skip(by seconds: Double) {
        guard let player else { return }
        let target = player.currentTime().seconds + seconds
        seek(to: max(target, 0))
    }

    func load(aid: Int, bvid: String, cid: Int) async {
        let key = "\(bvid):\(cid)"
        // 仅在同视频且播放器处于健康加载/就绪态时跳过；若曾被停到 .idle 或 player 已被释放则必须重载
        if loadedKey == key, player != nil, state != .idle, state != .failed {
            return
        }
        // 切换视频 / 分P 前先抢报上一条的观看进度，避免丢失
        if loadedKey != nil {
            flushHistory()
        }
        loadGeneration &+= 1
        let gen = loadGeneration
        loadedKey = key
        self.aid = aid
        self.bvid = bvid
        self.cid = cid
        isSwitchingQuality = false
        videoAspectRatio = nil
        startupClockStart = .now
        startupTargetKey = key
        await resetAndLoad(qn: 80, generation: gen, bypassPreloadCache: false)
    }

    func retry(aid: Int, bvid: String, cid: Int) async {
        loadedKey = nil
        let key = "\(bvid):\(cid)"
        loadGeneration &+= 1
        let gen = loadGeneration
        loadedKey = key
        self.aid = aid
        self.bvid = bvid
        self.cid = cid
        isSwitchingQuality = false
        videoAspectRatio = nil
        startupClockStart = .now
        startupTargetKey = key
        await resetAndLoad(qn: 80, generation: gen, bypassPreloadCache: true)
    }

    func selectQuality(_ quality: Quality) async {
        guard !bvid.isEmpty else { return }
        // 切换清晰度前记录当前进度与播放状态，切完无缝原位替换 AVPlayerItem（绝不销毁全屏 AVPlayer！）
        let resumeSeconds: Double? = {
            guard let seconds = player?.currentTime().seconds, seconds.isFinite, seconds > 0.5 else {
                return nil
            }
            return seconds
        }()
        let shouldAutoPlay = (player?.timeControlStatus != .paused)
        let keepExistingPlayer = (player != nil)
        loadGeneration &+= 1
        let gen = loadGeneration
        errorMessage = nil
        if keepExistingPlayer {
            isSwitchingQuality = true
        } else {
            state = .loading
            teardownPlayer()
        }
        do {
            try await loadDASH(qn: quality.id,
                               updateQualities: false,
                               resumeAt: resumeSeconds,
                               autoPlay: shouldAutoPlay,
                               replaceExistingPlayer: keepExistingPlayer,
                               generation: gen)
            guard loadGeneration == gen else { return }
            isSwitchingQuality = false
        } catch is CancellationError {
            guard loadGeneration == gen else { return }
            isSwitchingQuality = false
        } catch {
            guard loadGeneration == gen else { return }
            isSwitchingQuality = false
            if !keepExistingPlayer {
                state = .failed
                errorMessage = error.localizedDescription
            }
        }
    }

    func stop() {
        loadGeneration &+= 1
        isSwitchingQuality = false
        reportTask?.cancel()
        reportTask = nil
        pendingDetachStop?.cancel()
        pendingDetachStop = nil
        flushHistory()
        teardownPlayer()
        loadedKey = nil
        startupClockStart = nil
        startupTargetKey = nil
        videoAspectRatio = nil
        aid = 0
        cid = 0
        bvid = ""
        state = .idle
        SystemMediaCenter.shared.playerDidStop(self)
    }

    // MARK: - Private

    private func resetAndLoad(qn: Int, generation gen: Int, bypassPreloadCache: Bool = false) async {
        state = .loading
        errorMessage = nil
        teardownPlayer()
        do {
            try await loadDASH(qn: qn,
                               updateQualities: true,
                               replaceExistingPlayer: false,
                               bypassPreloadCache: bypassPreloadCache,
                               generation: gen)
        } catch is CancellationError {
            return
        } catch {
            guard loadGeneration == gen else { return }
            state = .failed
            errorMessage = error.localizedDescription
        }
    }

    /// 拉取 DASH 播放地址并按指定清晰度开播；共用于初次加载与清晰度切换。
    private func loadDASH(qn: Int,
                          updateQualities: Bool,
                          resumeAt: Double? = nil,
                          autoPlay: Bool = true,
                          replaceExistingPlayer: Bool = false,
                          bypassPreloadCache: Bool = false,
                          generation gen: Int) async throws {
        let targetBvid = bvid
        let targetCid = cid
        let data: PlayURLData
        if updateQualities {
            data = try await VideoStartupPreloader.shared.playURLDASH(
                bvid: targetBvid,
                cid: targetCid,
                qn: qn,
                bypassCache: bypassPreloadCache
            )
        } else {
            data = try await service.playURLDASH(bvid: targetBvid, cid: targetCid, qn: qn)
        }
        guard loadGeneration == gen, !Task.isCancelled else { throw CancellationError() }
        if updateQualities {
            qualities = Self.qualityOptions(from: data)
        }
        let granted = data.quality ?? qn
        let previousQualityId = currentQualityId
        await play(bvid: targetBvid,
                   cid: targetCid,
                   qn: granted,
                   dashFallback: data,
                   resumeAt: resumeAt,
                   autoPlay: autoPlay,
                   replaceExistingPlayer: replaceExistingPlayer,
                   generation: gen)
        if loadGeneration == gen && state != .failed {
            currentQualityId = granted
        } else if loadGeneration == gen && replaceExistingPlayer {
            currentQualityId = previousQualityId
        }
    }

    /// 播放：已有 DASH 流时直接秒开 DASH；仅当无 DASH 或 DASH 启动失败时才尝试 MP4 直链或渐进式流兜底。
    private func play(bvid: String,
                      cid: Int,
                      qn: Int,
                      dashFallback: PlayURLData,
                      resumeAt: Double? = nil,
                      autoPlay: Bool = true,
                      replaceExistingPlayer: Bool = false,
                      generation gen: Int) async {
        fetchOnlineCount()

        var dashError: String?
        if dashFallback.dash != nil {
            dashError = await startDASH(dashFallback,
                                        preferredQuality: qn,
                                        resumeAt: resumeAt,
                                        autoPlay: autoPlay,
                                        replaceExistingPlayer: replaceExistingPlayer,
                                        generation: gen)
            guard loadGeneration == gen, !Task.isCancelled else { return }
            if dashError == nil {
                state = .ready
                return
            }
        }

        // 若是原位切清晰度且新清晰度 DASH 失败，保留旧流不破坏全屏/播放
        if replaceExistingPlayer, player != nil {
            AppLog.player.error("无缝切清晰度失败，保留原清晰度：\(dashError ?? "-")")
            return
        }

        // 2. 兜底：MP4 直链（仅在无 DASH 或 DASH 失败时尝试）
        if qn <= 80,
           let mp4 = try? await service.playURLMP4(bvid: bvid, cid: cid, qn: qn),
           loadGeneration == gen, !Task.isCancelled,
           let grantedMP4 = mp4.quality,
           let first = mp4.durl?.first,
           let url = URL(string: first.url.replacingOccurrences(of: "http://", with: "https://")) {
            let asset = AVURLAsset(url: url, options: httpAssetOptions())
            currentQualityId = grantedMP4
            let item = AVPlayerItem(asset: asset)
            item.preferredForwardBufferDuration = 2.0
            installItem(item, resumeAt: resumeAt, autoPlay: autoPlay, replaceExisting: false)
            state = .ready
            startReportLoop()
            AppLog.player.info("播放源：MP4 直链兜底 qn=\(grantedMP4) bvid=\(bvid) cid=\(cid)")
            return
        }

        guard loadGeneration == gen, !Task.isCancelled else { return }

        // 3. 在线流式兜底：进程内代理转发 CDN 字节流（无需 sidx）
        if await tryProgressiveStreaming(dashFallback,
                                         preferredQuality: qn,
                                         resumeAt: resumeAt,
                                         autoPlay: autoPlay) {
            guard loadGeneration == gen, !Task.isCancelled else { return }
            state = .ready
            startReportLoop()
        } else {
            guard loadGeneration == gen, !Task.isCancelled else { return }
            state = .failed
            errorMessage = "该视频暂不支持在此客户端播放（DASH：\(dashError ?? "无可用流")）"
        }
    }

    private func installItem(_ item: AVPlayerItem, resumeAt: Double?, autoPlay: Bool, replaceExisting: Bool) {
        if replaceExisting, let existing = player {
            stopPlaybackMonitoring()
            existing.replaceCurrentItem(with: item)
            existing.biliDefaultRate = speed
            applyInitialPlaybackState(existing, resumeAt: resumeAt, autoPlay: autoPlay)
            startPlaybackMonitoring()
        } else {
            let newPlayer = AVPlayer(playerItem: item)
            newPlayer.automaticallyWaitsToMinimizeStalling = true
            newPlayer.biliDefaultRate = speed
            player = newPlayer
            applyInitialPlaybackState(newPlayer, resumeAt: resumeAt, autoPlay: autoPlay)
            startPlaybackMonitoring()
        }
    }

    private func applyInitialPlaybackState(_ target: AVPlayer, resumeAt: Double?, autoPlay: Bool) {
        if let resumeAt, resumeAt > 0 {
            let time = CMTime(seconds: resumeAt, preferredTimescale: 600)
            target.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak target] _ in
                Task { @MainActor in
                    guard let self, let target, self.player === target else { return }
                    if autoPlay { target.play() }
                }
            }
        } else if autoPlay {
            // 起播瞬间跳过 AVPlayer 的保守攒缓冲等待，首帧解码完成立刻上屏；
            // 后续进入 .playing 后由 statusObservation 自动将缓冲扩至 20s 保障丝滑度
            if speed > 0 {
                target.playImmediately(atRate: speed)
            } else {
                target.play()
            }
        }
    }

    /// 返回 nil 表示成功；否则返回失败原因。
    private func startDASH(_ data: PlayURLData,
                           preferredQuality: Int?,
                           resumeAt: Double? = nil,
                           autoPlay: Bool = true,
                           replaceExistingPlayer: Bool = false,
                           generation gen: Int) async -> String? {
        guard let dash = data.dash else { return "无 DASH 流" }
        guard let video = Self.pickVideo(dash.video ?? [], preferredQuality: preferredQuality ?? data.quality),
              let audio = dash.audio?.first else {
            return "缺少音视频流"
        }
        do {
            // 音视频 init+sidx 并发拉取（原先串行 4 次往返压缩为并行 1 次往返）
            async let videoMediaTask = Self.makeMedia(from: video)
            async let audioMediaTask = Self.makeMedia(from: audio)
            let (videoMedia, audioMedia) = try await (videoMediaTask, audioMediaTask)
            guard loadGeneration == gen, !Task.isCancelled else { return "已取消" }
            let asset = try await dashLoader.makeAsset(video: videoMedia, audio: audioMedia)
            guard loadGeneration == gen, !Task.isCancelled else { return "已取消" }
            currentQualityId = video.id
            if let w = video.width, let h = video.height, w > 0, h > 0 {
                let ratio = CGFloat(w) / CGFloat(h)
                if videoAspectRatio == nil || abs((videoAspectRatio ?? 0) - ratio) > 0.02 {
                    videoAspectRatio = ratio
                }
            }
            let item = AVPlayerItem(asset: asset)
            // 起播阶段用 0.5s 极低门槛抢先出首帧，进入播放态后由观察者自动扩至 20s 顺滑缓冲
            item.preferredForwardBufferDuration = 0.5
            item.audioTimePitchAlgorithm = .timeDomain
            installItem(item, resumeAt: resumeAt, autoPlay: autoPlay, replaceExisting: replaceExistingPlayer)
            startReportLoop()
            let elapsedMS = startupClockStart.map {
                let d = $0.duration(to: .now)
                return Int((Double(d.components.seconds) * 1000.0) + (Double(d.components.attoseconds) / 1e15))
            }
            AppLog.player.info("播放源：DASH qn=\(video.id) \(video.width ?? 0)x\(video.height ?? 0) codecs=\(video.codecs ?? "-") bvid=\(bvid) cid=\(cid) assetReady=\(elapsedMS ?? -1)ms")
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// 每 15 秒上报一次观看进度（播放中才报），播完上报最终进度。
    private func startReportLoop() {
        reportTask?.cancel()
        reportTask = Task { @MainActor [weak self] in
            var reportedCompletion = false
            while !Task.isCancelled {
                await Task.biliSleep(seconds: 15)
                guard let self, !Task.isCancelled else { return }
                guard let player = self.player,
                      player.timeControlStatus == .playing else { continue }
                let seconds = player.currentTime().seconds
                guard seconds.isFinite, seconds > 0 else { continue }

                if let duration = player.currentItem?.duration.seconds,
                   duration.isFinite, seconds >= duration - 2 {
                    if !reportedCompletion {
                        reportedCompletion = true
                        await HistoryReporter.report(aid: self.aid, cid: self.cid, progress: Int(duration))
                    }
                    continue
                }
                reportedCompletion = false
                await HistoryReporter.report(aid: self.aid, cid: self.cid, progress: Int(seconds))
            }
        }
    }

    private func teardownPlayer() {
        holdActive = false
        onlineText = nil
        hasAttemptedMP4Fallback = false
        stopPlaybackMonitoring()
        player?.pause()
        player = nil
        dashLoader.stop()
    }

    /// 拉取当前视频在线人数（所有终端总计优先，其次 web 端实时人数）。
    private func fetchOnlineCount() {
        guard aid > 0, cid > 0 else { return }
        let fetchAid = aid
        let fetchCid = cid
        Task { @MainActor [weak self] in
            guard let self else { return }
            let data = try? await self.service.onlineTotal(aid: fetchAid, cid: fetchCid)
            // 期间可能已切换视频：只采纳仍属于当前视频的结果
            guard fetchAid == self.aid, fetchCid == self.cid else { return }
            guard let data else { return }
            if data.showSwitch?.total == true, let total = data.total, !total.isEmpty {
                self.onlineText = total
            } else if data.showSwitch?.count == true, let count = data.count, !count.isEmpty {
                self.onlineText = count
            } else {
                self.onlineText = nil
            }
        }
    }

    // MARK: - 播放监控

    /// 播放监控：只为系统“正在播放”上报（控制中心/媒体键）服务。
    /// 画面与控制条全部由 AVKit 原生负责，这里不再采样时间、不再发布状态，
    /// 避免每秒数次把整个播放页的 SwiftUI body 全部重算。
    private func startPlaybackMonitoring() {
        stopPlaybackMonitoring()
        guard let player else { return }
        playbackObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 1, preferredTimescale: 600),
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                SystemMediaCenter.shared.syncNowPlaying()
            }
        }
        statusObservation = player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] target, _ in
            let isPlaying = target.timeControlStatus == .playing
            Task { @MainActor [weak self] in
                guard let self else { return }
                // 首帧出画进入播放态后，立即将前瞻缓冲从 0.5s 扩到 20s，大幅提升播放丝滑度与 2× 快进稳定性
                if isPlaying, !self.holdActive,
                   let item = self.player?.currentItem,
                   item.preferredForwardBufferDuration < 15.0 {
                    item.preferredForwardBufferDuration = 20.0
                }
                if isPlaying, let start = self.startupClockStart {
                    let d = start.duration(to: .now)
                    let ms = Int((Double(d.components.seconds) * 1000.0) + (Double(d.components.attoseconds) / 1e15))
                    let key = self.startupTargetKey ?? "-"
                    self.startupClockStart = nil
                    self.startupTargetKey = nil
                    AppLog.player.info("起播完成：\(key) ttff=\(ms)ms")
                }
                SystemMediaCenter.shared.syncNowPlaying(force: true)
            }
        }
        durationObservation = player.currentItem?.observe(\.duration, options: [.initial, .new]) { _, _ in
            Task { @MainActor in
                SystemMediaCenter.shared.syncNowPlaying(force: true)
            }
        }
        presentationSizeObservation = player.currentItem?.observe(\.presentationSize, options: [.initial, .new]) { [weak self] item, _ in
            let size = item.presentationSize
            guard size.width > 1, size.height > 1 else { return }
            let ratio = size.width / size.height
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.videoAspectRatio == nil || abs((self.videoAspectRatio ?? 0) - ratio) > 0.02 {
                    self.videoAspectRatio = ratio
                }
            }
        }
        itemStatusObservation = player.currentItem?.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            guard item.status == .failed else { return }
            let errText = item.error?.localizedDescription ?? "播放器加载失败"
            Task { @MainActor [weak self] in
                await self?.handlePlayerItemFailed(errText)
            }
        }
        // 缓冲恢复自愈：若 2× 快进或短暂网络抖动导致停顿，缓冲就绪瞬间立刻自动续播，防止莫名卡死
        keepUpObservation = player.currentItem?.observe(\.isPlaybackLikelyToKeepUp, options: [.new]) { [weak self] item, _ in
            guard item.isPlaybackLikelyToKeepUp else { return }
            Task { @MainActor [weak self] in
                guard let self, let player = self.player else { return }
                if self.holdActive, player.timeControlStatus != .playing {
                    player.playImmediately(atRate: 2.0)
                } else if player.timeControlStatus == .waitingToPlayAtSpecifiedRate {
                    player.playImmediately(atRate: self.speed)
                }
            }
        }
        if let item = player.currentItem {
            stallObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemPlaybackStalled,
                object: item,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, let player = self.player else { return }
                    let targetRate: Float = self.holdActive ? 2.0 : self.speed
                    player.playImmediately(atRate: targetRate)
                }
            }
        }
        startSponsorMonitoring()
    }

    /// `AVPlayerItem` 异步加载失败时的兜底自愈：若尚未试过 html5 MP4 直链则自动无缝切换，
    /// 否则如实切换到 `.failed` 展示错误与重试按钮，绝不让画面永久黑屏转圈。
    private func handlePlayerItemFailed(_ reason: String) async {
        AppLog.player.error("AVPlayerItem 加载失败：\(reason) bvid=\(bvid) cid=\(cid)")
        let gen = loadGeneration
        let resumeAt: Double? = {
            guard let seconds = player?.currentTime().seconds, seconds.isFinite, seconds > 0.5 else { return nil }
            return seconds
        }()
        let wasPlaying = (player?.timeControlStatus != .paused)
        if !hasAttemptedMP4Fallback, !bvid.isEmpty, cid > 0 {
            hasAttemptedMP4Fallback = true
            if let mp4 = try? await service.playURLMP4(bvid: bvid, cid: cid, qn: min(currentQualityId ?? 80, 80)),
               loadGeneration == gen, !Task.isCancelled,
               let first = mp4.durl?.first,
               let url = URL(string: first.url.replacingOccurrences(of: "http://", with: "https://")) {
                let asset = AVURLAsset(url: url, options: httpAssetOptions())
                if let granted = mp4.quality { currentQualityId = granted }
                let item = AVPlayerItem(asset: asset)
                item.preferredForwardBufferDuration = 2.0
                installItem(item, resumeAt: resumeAt, autoPlay: wasPlaying, replaceExisting: player != nil)
                state = .ready
                AppLog.player.info("AVPlayerItem 失败后自动降级 MP4 直链成功 bvid=\(bvid) cid=\(cid)")
                return
            }
        }
        guard loadGeneration == gen, !Task.isCancelled else { return }
        state = .failed
        errorMessage = "播放失败：\(reason)"
    }

    private func stopPlaybackMonitoring() {
        if let playbackObserver, let player {
            player.removeTimeObserver(playbackObserver)
        }
        playbackObserver = nil
        statusObservation?.invalidate()
        statusObservation = nil
        itemStatusObservation?.invalidate()
        itemStatusObservation = nil
        keepUpObservation?.invalidate()
        keepUpObservation = nil
        if let stallObserver {
            NotificationCenter.default.removeObserver(stallObserver)
        }
        stallObserver = nil
        durationObservation?.invalidate()
        durationObservation = nil
        presentationSizeObservation?.invalidate()
        presentationSizeObservation = nil
        isSeekInFlight = false
        pendingSeekTarget = nil
        stopSponsorMonitoring()
    }

    // MARK: - 空降助手

    /// 起一个独立节拍做空降判定。
    ///
    /// 与播放监控分开是有意的：播放监控那边只在状态变化时上报，
    /// 而这里必须每 0.25 秒看一次位置。判定本身只是几次区间比较，
    /// 且只在真的发生跳过/静音时才写 `@Published`，不会每秒刷新播放页 body。
    private func startSponsorMonitoring() {
        stopSponsorMonitoring()
        registerSponsorPreferencesObserver()

        guard SponsorPreferences.isEnabled else {
            sponsorEngine.update(segments: [])
            sponsorMarkers = []
            return
        }
        guard let player, !bvid.isEmpty else { return }

        sponsorObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: Self.sponsorTickInterval, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            MainActor.assumeIsolated {
                self?.evaluateSponsor(at: time.seconds)
            }
        }

        loadSponsorSegments()
    }

    private func stopSponsorMonitoring() {
        if let sponsorObserver, let player {
            player.removeTimeObserver(sponsorObserver)
        }
        sponsorObserver = nil
        if let sponsorPreferencesObserver {
            NotificationCenter.default.removeObserver(sponsorPreferencesObserver)
        }
        sponsorPreferencesObserver = nil
        sponsorLoadTask?.cancel()
        sponsorLoadTask = nil
        sponsorNoticeTask?.cancel()
        sponsorNoticeTask = nil
        sponsorNotice = nil
        sponsorEngine.update(segments: [])
        sponsorMarkers = []
        // 只解除自己按下的静音
        if sponsorDidMute {
            player?.isMuted = false
            sponsorDidMute = false
        }
    }

    /// 设置页改了空降设置：立刻按新设置重新筛一遍。
    /// 服务端结果在 `SponsorBlockService` 里有缓存，所以这里通常不发新请求。
    private func registerSponsorPreferencesObserver() {
        guard sponsorPreferencesObserver == nil else { return }
        sponsorPreferencesObserver = NotificationCenter.default.addObserver(
            forName: .sponsorPreferencesDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.reloadSponsorSegments()
            }
        }
    }

    /// 拉取当前分P 的片段并按设置过滤。失败/为空都不影响播放。
    private func loadSponsorSegments() {
        let bvid = self.bvid
        let cid = self.cid
        sponsorLoadTask?.cancel()
        sponsorLoadTask = Task { @MainActor [weak self] in
            let raw = await SponsorBlockService.shared.segments(for: bvid)
            guard !Task.isCancelled, let self else { return }
            let filtered = SponsorPreferences.filter(raw, cid: cid)
            self.sponsorEngine.update(segments: filtered)
            self.sponsorMarkers = self.sponsorEngine.markers
        }
    }

    /// 一个节拍：判定 → 执行 → 提示。
    private func evaluateSponsor(at position: Double) {
        guard let player else { return }
        guard !isUserScrubbing,
              SponsorPreferences.isEnabled,
              SponsorPreferences.mode == .automatic,
              position.isFinite, position >= 0 else { return }

        switch sponsorEngine.tick(position: position, rate: player.rate) {
        case .none:
            break

        case .skip(let segment):
            // 跳过区间与静音区间重叠时解除静音，避免永久静音
            if sponsorDidMute {
                player.isMuted = false
                sponsorDidMute = false
            }
            seek(to: segment.end, exact: true)
            SystemMediaCenter.shared.syncNowPlaying(force: true)
            AppLog.player.info("空降助手：跳过 \(segment.category.rawValue)(\(Int(segment.start))s→\(Int(segment.end))s) bvid=\(self.bvid)")
            showSponsorNotice(SponsorNotice(kind: .skipped(segment)))

        case .mute(let segment):
            guard SponsorPreferences.mutesSegments, !sponsorDidMute else { break }
            player.isMuted = true
            sponsorDidMute = true
            showSponsorNotice(SponsorNotice(kind: .muted(segment)))

        case .unmute:
            guard sponsorDidMute else { break }
            player.isMuted = false
            sponsorDidMute = false
        }
    }

    /// 用户点了画面上的「回退」：把播放位置拉回被跳过片段的开头，
    /// 并让这一段在本场播放里不再被自动拦截（广告会正常播完）。
    func undoSponsorAction() {
        guard let notice = sponsorNotice, notice.isUndoable, let player else { return }
        let segment = notice.segment

        // 拉黑这段：之后无论怎么播、怎么拖，都不会再自动跳/静音它
        sponsorEngine.ignore(segment)

        // 静音类的话先把声音还回来
        if sponsorDidMute {
            player.isMuted = false
            sponsorDidMute = false
        }

        seek(to: segment.start, exact: true)
        SystemMediaCenter.shared.syncNowPlaying(force: true)

        AppLog.player.debug("空降助手：用户回退，位置 \(Int(segment.start))s，本场不再拦截该片段")
        showSponsorNotice(SponsorNotice(kind: .undone(segment)), duration: 2)
    }

    /// 关掉提示卡片（不改变播放位置）。
    func dismissSponsorNotice() {
        sponsorNoticeTask?.cancel()
        sponsorNoticeTask = nil
        sponsorNotice = nil
    }

    /// 显示一条空降提示。默认可回退的那种停留久一点，留出点击时间。
    private func showSponsorNotice(_ notice: SponsorNotice, duration: TimeInterval = 8) {
        sponsorNotice = notice
        sponsorNoticeTask?.cancel()
        sponsorNoticeTask = Task { @MainActor [weak self] in
            await Task.biliSleep(seconds: Double(duration))
            guard !Task.isCancelled else { return }
            self?.sponsorNotice = nil
        }
    }

    /// 设置变了：重拉一次（分类白名单可能变了，缓存里的原始数据按新设置重新筛）。
    func reloadSponsorSegments() {
        guard let player, !bvid.isEmpty else { return }

        // 若从自动静音切到仅标记或关闭静音，立刻恢复音量，避免永久静音
        if sponsorDidMute && (!SponsorPreferences.isEnabled || SponsorPreferences.mode != .automatic || !SponsorPreferences.mutesSegments) {
            player.isMuted = false
            sponsorDidMute = false
        }

        guard SponsorPreferences.isEnabled else {
            sponsorEngine.update(segments: [])
            sponsorMarkers = []
            return
        }

        // 之前是关着的（没有节拍观察者），这里要把整套监控补起来
        guard sponsorObserver != nil else {
            startSponsorMonitoring()
            return
        }
        loadSponsorSegments()
    }

    /// 在线流式兜底：通过本地代理把 CDN 字节流持续转发给 AVPlayer，
    /// 边下边播，不需要 sidx，也不需要整文件下载。
    private func tryProgressiveStreaming(_ data: PlayURLData,
                                         preferredQuality: Int?,
                                         resumeAt: Double? = nil,
                                         autoPlay: Bool = true) async -> Bool {
        guard let dash = data.dash,
              let stream = Self.pickVideo(dash.video ?? [], preferredQuality: preferredQuality ?? data.quality),
              let url = URL(string: stream.baseUrl.replacingOccurrences(of: "http://", with: "https://")) else {
            return false
        }
        let asset = dashLoader.makeProgressiveAsset(baseURL: url)
        let newPlayer = AVPlayer(playerItem: AVPlayerItem(asset: asset))
        newPlayer.automaticallyWaitsToMinimizeStalling = true
        newPlayer.biliDefaultRate = speed
        player = newPlayer
        applyInitialPlaybackState(newPlayer, resumeAt: resumeAt, autoPlay: autoPlay)
        startPlaybackMonitoring()
        return true
    }

    private static func qualityOptions(from data: PlayURLData) -> [Quality] {
        let ids = data.acceptQuality ?? []
        let names = data.acceptDescription ?? []
        var seen = Set<Int>()
        return zip(ids, names)
            .compactMap { id, name in
                guard seen.insert(id).inserted else { return nil }
                return Quality(id: id, name: name)
            }
            .sorted { $0.id > $1.id }
    }

    /// 先匹配目标清晰度，再在同一清晰度内按本机硬件解码支持挑选最优编码（HEVC / AVC / 硬件 AV1），
    /// 彻底避免因为先过滤 `avc1` 而把只有 HEVC/AV1 的 4K/HDR 静默降级到 1080P。
    nonisolated static func pickVideo(_ streams: [PlayURLData.DashStream],
                                      preferredQuality: Int?) -> PlayURLData.DashStream? {
        let withSegment = streams.filter { $0.segmentBase != nil }
        guard !withSegment.isEmpty else { return nil }

        let supportsAV1 = VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)
        let playable = withSegment.filter { stream in
            guard let codec = stream.codecs?.lowercased() else { return true }
            if codec.hasPrefix("av01") { return supportsAV1 }
            return codec.hasPrefix("hev1") || codec.hasPrefix("hvc1") || codec.hasPrefix("avc1")
        }
        let pool = playable.isEmpty ? withSegment : playable

        func codecRank(_ stream: PlayURLData.DashStream) -> Int {
            let codec = stream.codecs?.lowercased() ?? ""
            if codec.hasPrefix("hvc1") || codec.hasPrefix("hev1") { return 3 }
            if codec.hasPrefix("avc1") { return 2 }
            if codec.hasPrefix("av01") { return supportsAV1 ? 1 : 0 }
            return 0
        }

        func pickBestCodec(in group: [PlayURLData.DashStream]) -> PlayURLData.DashStream? {
            group.max { lhs, rhs in
                let lr = codecRank(lhs), rr = codecRank(rhs)
                if lr != rr { return lr < rr }
                return lhs.bandwidth < rhs.bandwidth
            }
        }

        if let preferred = preferredQuality {
            let exact = pool.filter { $0.id == preferred }
            if let best = pickBestCodec(in: exact) { return best }
            let lower = pool.filter { $0.id <= preferred }
            if let highestLowerID = lower.map(\.id).max() {
                return pickBestCodec(in: lower.filter { $0.id == highestLowerID })
            }
        }
        guard let highestID = pool.map(\.id).max() else { return nil }
        return pickBestCodec(in: pool.filter { $0.id == highestID })
    }

    private func httpAssetOptions() -> [String: Any] {
        var cookies: [HTTPCookie] = []
        func addCookie(_ name: String, _ value: String?) {
            guard let value, !value.isEmpty else { return }
            for domain in [".bilibili.com", ".bilivideo.com"] {
                if let cookie = HTTPCookie(properties: [
                    .domain: domain,
                    .path: "/",
                    .name: name,
                    .value: value,
                ]) {
                    cookies.append(cookie)
                }
            }
        }
        let stored = APIClient.shared.cookies
        addCookie("SESSDATA", stored.sessdata)
        addCookie("bili_jct", stored.biliJct)
        addCookie("DedeUserID", stored.dedeUserID)
        return [
            AVURLAssetHTTPCookiesKey: cookies,
            "AVURLAssetHTTPHeaderFieldsKey": [
                "Referer": APIConstants.referer,
                "User-Agent": APIConstants.userAgent,
            ],
        ]
    }

    /// 在整个数据里搜索 "sidx" 特征字节并尝试解析，修正 boxStart = typeOffset - 4。
    private static func parseSIDXBySearching(_ data: Data, absoluteRangeStart: Int) -> [MediaSegment]? {
        let pattern = Data("sidx".utf8)
        var searchFrom = 0
        while let found = data.range(of: pattern, options: [], in: searchFrom..<data.count) {
            if found.lowerBound >= 4 {
                let boxStart = found.lowerBound - 4
                let size = (Int(data[boxStart]) << 24)
                    | (Int(data[boxStart + 1]) << 16)
                    | (Int(data[boxStart + 2]) << 8)
                    | Int(data[boxStart + 3])
                if (size >= 8 || size == 1),
                   let segments = SIDXParser.parse(data.subdata(in: boxStart..<data.count),
                                                   absoluteRangeStart: absoluteRangeStart + boxStart) {
                    return segments
                }
            }
            searchFrom = found.lowerBound + 1
        }
        return nil
    }

    private static func makeMedia(from stream: PlayURLData.DashStream) async throws -> DASHStreamEngine.Media {
        guard let segmentBase = stream.segmentBase,
              let url = URL(string: stream.baseUrl.replacingOccurrences(of: "http://", with: "https://")) else {
            throw APIError.invalidResponse
        }
        let backupURLs: [URL] = (stream.backupUrl ?? []).compactMap {
            URL(string: $0.replacingOccurrences(of: "http://", with: "https://"))
        }
        var candidateURLs = [url]
        for backup in backupURLs where !candidateURLs.contains(backup) {
            candidateURLs.append(backup)
        }
        candidateURLs = DASHStreamEngine.shared.prioritize(candidateURLs)

        let initParts = segmentBase.initialization.split(separator: "-")
        let indexParts = segmentBase.indexRange.split(separator: "-")
        guard initParts.count == 2, indexParts.count == 2,
              let initStart = Int(initParts[0]),
              let initEnd = Int(initParts[1]),
              let indexStart = Int(indexParts[0]),
              let indexEnd = Int(indexParts[1]) else {
            throw APIError.invalidResponse
        }

        // 合并拉取：initRange 与 indexRange 在 m4s 文件头部几乎总是紧邻（通常合计仅 3–15 KB），
        // 优先命中点击/悬停预热缓存或复用在途请求；一次 Range 同时拿到 initData + sidx，让 init-v/init-a 0ms 注入。
        let initData: Data
        var segments: [MediaSegment]?
        let combinedSpan = indexEnd - initStart
        if indexStart >= initStart && combinedSpan >= 0 && combinedSpan <= 512 * 1024 {
            let combined = try await VideoStartupPreloader.shared.fetchCombinedHeader(
                urls: candidateURLs,
                range: "\(initStart)-\(indexEnd)"
            )
            let initLen = min(initEnd - initStart + 1, combined.count)
            initData = initLen > 0 ? combined.subdata(in: 0..<initLen) : combined
            let sidxOffset = indexStart - initStart
            if sidxOffset >= 0 && sidxOffset < combined.count {
                let sidxSlice = combined.subdata(in: sidxOffset..<combined.count)
                segments = SIDXParser.parse(sidxSlice, absoluteRangeStart: indexStart)
                    ?? Self.parseSIDXBySearching(combined, absoluteRangeStart: initStart)
            }
        } else {
            initData = try await DASHStreamEngine.shared.fetchRange(
                urls: candidateURLs,
                range: "\(initStart)-\(initEnd)"
            ).0
        }

        let timescale = MP4FragmentParser.timescale(inInit: initData)

        // 方案 1 兜底：合并窗口未命中时再走大窗口 sidx 探测（携带全部主/备 CDN 对冲竞速）
        if segments == nil {
            segments = try await Self.parseSIDX(urls: candidateURLs,
                                                indexStart: indexStart,
                                                indexEnd: indexEnd)
        }

        // 方案 2：没有 sidx 时，直接枚举 moof/mdat 分片（不依赖 sidx）
        if segments == nil, let timescale {
            let ts = Double(timescale)
            segments = try await Self.enumerateFragments(urls: candidateURLs, start: indexStart, timescale: ts)
            if segments == nil {
                segments = try await Self.enumerateFragments(urls: candidateURLs, start: 0, timescale: ts)
            }
        }

        guard let segments else {
            throw APIError.biz(code: -1, message: "无法解析视频分片（DASH：sidx 与 moof 枚举均失败，index_range \(indexStart)-\(indexEnd)）")
        }

        return DASHStreamEngine.Media(
            baseURL: url,
            backupURLs: backupURLs,
            initRange: "\(initStart)-\(initEnd)",
            initData: initData,
            segments: segments,
            bandwidth: stream.bandwidth,
            codecs: stream.codecs,
            width: stream.width,
            height: stream.height
        )
    }

    /// 尝试从 index_range 与多个窗口里解析 sidx。
    private static func parseSIDX(urls: [URL], indexStart: Int, indexEnd: Int) async throws -> [MediaSegment]? {
        // 部分流的分片自带 ftyp/styp 前缀，index_range 只是分片起点，
        // sidx 可能在小范围之外，因此用小范围 + 大窗口两种方式尝试。
        if let (sidxData, _) = try? await DASHStreamEngine.shared.fetchRange(urls: urls, range: "\(indexStart)-\(indexEnd)"),
           let segments = SIDXParser.parse(sidxData, absoluteRangeStart: indexStart) {
            return segments
        }

        // 从分片起点拉 8MB 大窗口
        let windowEnd = indexStart + 8 * 1024 * 1024 - 1
        if let (wide, _) = try? await DASHStreamEngine.shared.fetchRange(urls: urls, range: "\(indexStart)-\(windowEnd)") {
            if let segments = Self.parseSIDXBySearching(wide, absoluteRangeStart: indexStart) {
                return segments
            }
            if let segments = SIDXParser.parse(wide, absoluteRangeStart: indexStart) {
                return segments
            }
        }

        // Range 可能被忽略：从文件头拉大窗口
        if let (fromZero, _) = try? await DASHStreamEngine.shared.fetchRange(urls: urls, range: "0-\(windowEnd)") {
            if let segments = Self.parseSIDXBySearching(fromZero, absoluteRangeStart: 0) {
                return segments
            }
            if let segments = SIDXParser.parse(fromZero, absoluteRangeStart: 0) {
                return segments
            }
        }
        return nil
    }

    /// 不依赖 sidx 的分片枚举：每次只拉一个分片的 moof/mdat 头（小窗口），
    /// 依边界顺序跳跃前进；416 表示已到文件末尾。
    private static func enumerateFragments(urls: [URL],
                                           start: Int,
                                           timescale: Double) async throws -> [MediaSegment]? {
        var fragments: [MP4Fragment] = []
        var next = start
        var window = 1 * 1024 * 1024
        var fetches = 0
        var hitCap = false
        let maxFetches = 2000

        while fetches < maxFetches {
            let chunk: Data
            do {
                (chunk, _) = try await DASHStreamEngine.shared.fetchRange(urls: urls, range: "\(next)-\(next + window - 1)")
            } catch let error as APIError {
                if case .http(416) = error { break }
                throw error
            }
            if chunk.isEmpty { break }
            fetches += 1

            let result = MP4FragmentParser.parseFragments(buffer: chunk,
                                                          start: 0,
                                                          timescale: timescale,
                                                          baseOffset: next)
            if let last = result.fragments.last {
                // 只保留时长合理（>0 且 <= 120s）的分片，异常结构直接判定失败
                for f in result.fragments where !(f.duration > 0 && f.duration <= 120) {
                    return nil
                }
                fragments += result.fragments
                next = last.moofOffset + last.size
                window = 1 * 1024 * 1024
                continue
            }
            if result.needsMore, window < 8 * 1024 * 1024 {
                window *= 2
                continue
            }
            break
        }
        hitCap = fetches >= maxFetches

        guard !fragments.isEmpty else { return nil }
        if hitCap {
            // 枚举到上限仍未到文件尾，避免播放中途截断，直接报错
            throw APIError.biz(code: -1, message: "无法解析视频分片（DASH：分片数量超过枚举上限）")
        }
        return fragments.map {
            MediaSegment(range: "\($0.moofOffset)-\($0.moofOffset + $0.size - 1)",
                         duration: $0.duration)
        }
    }
}
