import AVFoundation
import Foundation

/// 直播播放器：拉取 HLS 播放流并用 AVPlayer 直连播放。
/// 支持多清晰度切换（原画 / 蓝光 / 超清 / 高清 / 流畅）、多 CDN 备用线路自动容灾、一键刷新追实时。
@MainActor
final class LivePlayerModel: ObservableObject {
    enum LoadState: Equatable {
        case idle
        case loading
        case ready
        case offline
        case failed
    }

    @Published var player: AVPlayer?
    @Published var state: LoadState = .idle
    @Published var errorMessage: String?
    @Published var isPlaying = false
    @Published var isReloading = false
    /// 观看人数文本（如 "5675.7万"），房间信息拉取后写入
    @Published var onlineText: String?
    /// 可切换的清晰度列表（复用 `PlayerController.Quality`，直接接入统一液态玻璃控制栏）
    @Published var qualities: [PlayerController.Quality] = []
    @Published var currentQualityId: Int?

    private let service = LiveService()
    private var roomId = 0
    private var preferredQn = 10000
    private var loadedKey: String?
    /// 加载代次：离开直播间或切房时递增，阻止过期异步请求回来产生幽灵后台音频。
    private var loadGeneration = 0
    private var candidateURLs: [URL] = []
    private var currentURLIndex = 0
    private var timeControlObservation: NSKeyValueObservation?
    private var statusObservation: NSKeyValueObservation?

    /// 加载直播间并开播。幂等：同一房间已就绪时不重复建流。
    func load(roomId: Int) async {
        let key = "\(roomId)"
        guard loadedKey != key else { return }
        loadedKey = key
        self.roomId = roomId
        await resetAndLoad(qn: preferredQn, keepCurrentSurface: false)
    }

    func retry(roomId: Int) async {
        loadedKey = nil
        await load(roomId: roomId)
    }

    /// 刷新直播流：用于观看过久延迟累积或短暂卡顿时一键追回最新实时帧。
    func reloadStream() async {
        guard roomId > 0, !isReloading else { return }
        isReloading = true
        defer { isReloading = false }
        await resetAndLoad(qn: currentQualityId ?? preferredQn, keepCurrentSurface: player != nil)
    }

    /// 切换直播画质（无缝替换 AVPlayerItem，不拆毁播放视图或退出全屏）。
    func selectQuality(_ quality: PlayerController.Quality) async {
        guard roomId > 0, quality.id != currentQualityId else { return }
        preferredQn = quality.id
        currentQualityId = quality.id
        isReloading = true
        defer { isReloading = false }
        await resetAndLoad(qn: quality.id, keepCurrentSurface: player != nil)
    }

    func togglePlay() {
        guard let player else { return }
        if player.timeControlStatus == .playing {
            player.pause()
        } else {
            player.play()
        }
    }

    /// 更新在线人数展示（由页面在拿到房间信息后调用）。
    func updateOnlineText(_ text: String?) {
        onlineText = text
    }

    func stop() {
        loadGeneration &+= 1
        teardownPlayer()
        loadedKey = nil
        candidateURLs = []
        currentURLIndex = 0
        state = .idle
        errorMessage = nil
        onlineText = nil
        SystemMediaCenter.shared.liveDidStop(self)
    }

    // MARK: - 播放控制

    private func resetAndLoad(qn: Int, keepCurrentSurface: Bool) async {
        loadGeneration &+= 1
        let gen = loadGeneration
        // 进入直播间前先停掉点播播放器，避免视频与直播同时出声
        PlayerController.shared.stop()
        if !keepCurrentSurface {
            state = .loading
            teardownPlayer()
        }
        errorMessage = nil
        do {
            let info = try await service.playInfo(roomId: roomId, qn: qn)
            guard loadGeneration == gen, !Task.isCancelled else { return }
            guard info.liveStatus != 0 else {
                teardownPlayer()
                state = .offline
                return
            }
            guard let resolved = Self.resolveStreams(from: info), !resolved.urls.isEmpty else {
                if !keepCurrentSurface {
                    state = .failed
                    errorMessage = "暂时没有可用的直播流"
                }
                return
            }
            qualities = resolved.qualities
            currentQualityId = resolved.currentQn
            candidateURLs = resolved.urls
            currentURLIndex = 0
            startStream(at: 0, reusePlayer: keepCurrentSurface)
        } catch is CancellationError {
            return
        } catch {
            guard loadGeneration == gen, !Task.isCancelled else { return }
            if !keepCurrentSurface {
                state = .failed
                errorMessage = error.localizedDescription
            }
        }
    }

    private func startStream(at index: Int, reusePlayer: Bool) {
        guard candidateURLs.indices.contains(index) else { return }
        currentURLIndex = index
        let url = candidateURLs[index]
        let asset = AVURLAsset(url: url, options: httpAssetOptions())
        let item = AVPlayerItem(asset: asset)
        // 直播优先低延迟缓冲：设置较短前瞻缓冲，减少画面滞后
        item.preferredForwardBufferDuration = 3.0

        if reusePlayer, let existing = player {
            statusObservation?.invalidate()
            existing.replaceCurrentItem(with: item)
            observe(existing)
            existing.play()
            state = .ready
        } else {
            let newPlayer = AVPlayer(playerItem: item)
            newPlayer.automaticallyWaitsToMinimizeStalling = true
            newPlayer.isMuted = false
            self.player = newPlayer
            observe(newPlayer)
            newPlayer.play()
            state = .ready
        }
    }

    private struct ResolvedStream {
        let urls: [URL]
        let qualities: [PlayerController.Quality]
        let currentQn: Int?
    }

    /// 挑选 HLS 直链与清晰度列表：优先 http_hls + avc（ts 优先于 fmp4），收集全部备用 CDN 线路。
    private static func resolveStreams(from info: LivePlayInfoData) -> ResolvedStream? {
        guard let playurl = info.playurlInfo?.playurl,
              let streams = playurl.stream else { return nil }

        var descMap: [Int: String] = [:]
        for item in playurl.gQnDesc ?? [] {
            if let qn = item.qn, let desc = item.desc, !desc.isEmpty {
                descMap[qn] = desc
            }
        }

        for protocolName in ["http_hls"] {
            for stream in streams where stream.protocolName == protocolName {
                guard let formats = stream.format else { continue }
                for formatName in ["ts", "fmp4"] {
                    guard let format = formats.first(where: { $0.formatName == formatName }),
                          let codecs = format.codec else { continue }
                    guard let codec = codecs.first(where: { $0.codecName == "avc" })
                            ?? codecs.first else { continue }
                    guard let base = codec.baseUrl, let infos = codec.urlInfo else { continue }
                    let urls: [URL] = infos.compactMap { urlInfo in
                        guard let host = urlInfo.host, let extra = urlInfo.extra else { return nil }
                        return URL(string: host + base + extra)
                    }
                    guard !urls.isEmpty else { continue }

                    let accept = codec.acceptQn ?? []
                    let sortedAccept = accept.sorted(by: >)
                    let qualities: [PlayerController.Quality] = sortedAccept.map { qn in
                        PlayerController.Quality(id: qn, name: descMap[qn] ?? Self.fallbackQualityName(for: qn))
                    }
                    return ResolvedStream(urls: urls,
                                          qualities: qualities,
                                          currentQn: codec.currentQn ?? sortedAccept.first)
                }
            }
        }
        return nil
    }

    private static func fallbackQualityName(for qn: Int) -> String {
        switch qn {
        case 30000: return "杜比"
        case 25000: return "4K"
        case 20000: return "4K"
        case 10000: return "原画"
        case 400: return "蓝光"
        case 250: return "超清"
        case 150: return "高清"
        case 80: return "流畅"
        default: return "\(qn)P"
        }
    }

    /// HLS 分片请求带上直播 Referer，避免 CDN 拒播。
    private func httpAssetOptions() -> [String: Any] {
        [
            "AVURLAssetHTTPHeaderFieldsKey": [
                "Referer": "https://live.bilibili.com",
                "User-Agent": APIConstants.userAgent,
            ],
        ]
    }

    private func observe(_ player: AVPlayer) {
        timeControlObservation?.invalidate()
        timeControlObservation = player.observe(\.timeControlStatus, options: [.new, .initial]) { [weak self] player, _ in
            let playing = player.timeControlStatus == .playing
            Task { @MainActor in
                self?.isPlaying = playing
                SystemMediaCenter.shared.syncNowPlaying(force: true)
            }
        }
        statusObservation?.invalidate()
        statusObservation = player.currentItem?.observe(\.status, options: [.new]) { [weak self] item, _ in
            let failed = item.status == .failed
            Task { @MainActor in
                guard let self, failed, self.player?.currentItem === item else { return }
                // 优先无感切换下一条备用 CDN 线路，全失败再报错
                let nextIndex = self.currentURLIndex + 1
                if self.candidateURLs.indices.contains(nextIndex) {
                    self.startStream(at: nextIndex, reusePlayer: true)
                    return
                }
                self.state = .failed
                self.errorMessage = item.error?.localizedDescription ?? "直播播放失败"
            }
        }
    }

    private func teardownPlayer() {
        timeControlObservation?.invalidate()
        timeControlObservation = nil
        statusObservation?.invalidate()
        statusObservation = nil
        player?.pause()
        player = nil
        isPlaying = false
    }
}
