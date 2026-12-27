import Foundation

struct VideoService {
    func detail(bvid: String) async throws -> VideoDetailData {
        do {
            return try await APIClient.shared.get(
                "/x/web-interface/wbi/view/detail",
                query: ["bvid": bvid],
                wbi: true
            )
        } catch {
            // 取消与明确的 404 不应再退回老接口白打一次请求
            if error is CancellationError { throw error }
            if let urlError = error as? URLError, urlError.code == .cancelled { throw error }
            if case APIError.biz(let code, _) = error, code == -404 || code == 62002 || code == 62004 {
                throw error
            }
            // wbi 版详情命中风控时返回 -352，解码表现为 `data` 里没有 `View`
            // （错误是 keyNotFound("View")）。这是**服务端降级**，不是本地解析错误，
            // 应自动退回不需要 wbi 签名的老接口，而不是把「数据解析失败」甩给用户。
            //
            // 老接口 `/x/web-interface/view` 的 `data` 就是 view 字段本身，字段更全、
            // 不要求签名；差别只是没有 `Related`（同层若出现已兼容解析）。
            AppLog.app.info("wbi 详情失败，退回老接口", metadata: ["bvid": "\(bvid)"])
            let legacy: LegacyData = try await APIClient.shared.get(
                "/x/web-interface/view",
                query: ["bvid": bvid]
            )
            return VideoDetailData(view: legacy.view, related: legacy.related)
        }
    }

    /// html5 平台：MP4 直链、无 Referer 防盗链限制。
    func playURLMP4(bvid: String, cid: Int, qn: Int = 64) async throws -> PlayURLData {
        try await APIClient.shared.get(
            PlayerDebugArgs.legacyAPI ? "/x/player/playurl" : "/x/player/wbi/playurl",
            query: [
                "bvid": bvid,
                "cid": "\(cid)",
                "qn": "\(qn)",
                "fnval": "1",
                "fourk": "1",
                "high_quality": "1",
                "platform": "html5",
            ],
            wbi: !PlayerDebugArgs.legacyAPI
        )
    }

    /// DASH 流（需要本地代理补 Referer/Cookie），返回清晰度列表。
    func playURLDASH(bvid: String, cid: Int, qn: Int = 80) async throws -> PlayURLData {
        try await APIClient.shared.get(
            PlayerDebugArgs.legacyAPI ? "/x/player/playurl" : "/x/player/wbi/playurl",
            query: [
                "bvid": bvid,
                "cid": "\(cid)",
                "qn": "\(qn)",
                "fnval": "4048",
                "fourk": "1",
                "platform": "pc",
            ],
            wbi: !PlayerDebugArgs.legacyAPI
        )
    }

    /// 视频在线人数（web 端在线人数接口）。
    func onlineTotal(aid: Int, cid: Int) async throws -> VideoOnlineData {
        try await APIClient.shared.get(
            "/x/player/online/total",
            query: ["aid": "\(aid)", "cid": "\(cid)"]
        )
    }

    /// 视频 TAG 列表（旧版经典 TAG 接口）。
    func tags(aid: Int, bvid: String) async throws -> [VideoTagData] {
        try await APIClient.shared.get(
            "/x/tag/archive/tags",
            query: ["aid": "\(aid)", "bvid": bvid]
        )
    }
}

/// 视频在线人数（`data` 字段）。
struct VideoOnlineData: Decodable {
    /// 所有终端总计人数，如 "9.4万+"
    let total: String?
    /// web 端实时在线人数
    let count: String?
    /// 数据显示控制
    let showSwitch: ShowSwitch?

    struct ShowSwitch: Decodable {
        let total: Bool?
        let count: Bool?
    }
}

/// 视频 TAG（`data` 数组元素）。
struct VideoTagData: Decodable, Hashable, Identifiable {
    let tagId: Int
    let tagName: String

    var id: Int { tagId }
}

/// 视频起播预加载器（单飞请求合并 + 45s 短时 TTL 缓存）。
///
/// 点击（iOS/iPadOS 转场动画期间）或悬停（macOS 180ms 防抖）视频卡片时提前并发拉取：
/// 1. `detail(bvid:)` → 2. `playURLDASH(bvid:cid:qn:80)` → 3. 选中音视频轨的 `init+sidx` 合并字节头。
/// 页面真正到达 `VideoDetailView.load()` 与 `PlayerController.loadDASH()` 时直接命中缓存或复用在途请求，
/// 消除串行瀑布等待，显著逼近点击秒开。
actor VideoStartupPreloader {
    static let shared = VideoStartupPreloader()

    private struct CacheEntry<Value> {
        let value: Value
        let cookieHash: Int
        let expiresAt: CFAbsoluteTime
    }

    private let service = VideoService()
    private let detailTTL: TimeInterval = 45
    private let playURLTTL: TimeInterval = 45
    private let headerTTL: TimeInterval = 45
    private let maxEntries = 16

    private var detailCache: [String: CacheEntry<VideoDetailData>] = [:]
    private var detailInFlight: [String: Task<VideoDetailData, Error>] = [:]

    private var playURLCache: [String: CacheEntry<PlayURLData>] = [:]
    private var playURLInFlight: [String: Task<PlayURLData, Error>] = [:]

    private var headerCache: [String: CacheEntry<Data>] = [:]
    private var headerInFlight: [String: Task<Data, Error>] = [:]

    /// 供卡片点击 / 悬停无阻塞调用：预热详情 → playurl → init+sidx。
    nonisolated func prewarm(bvid: String) {
        guard !bvid.isEmpty else { return }
        Task(priority: .userInitiated) {
            await self.runPrewarm(bvid: bvid)
        }
    }

    private func runPrewarm(bvid: String) async {
        guard let detailData = try? await detail(bvid: bvid) else { return }
        let cid = detailData.view.cid
        guard cid > 0 else { return }
        guard let playData = try? await playURLDASH(bvid: bvid, cid: cid, qn: 80) else { return }
        guard let dash = playData.dash else { return }
        let preferredQN = playData.quality ?? 80
        guard let video = PlayerController.pickVideo(dash.video ?? [], preferredQuality: preferredQN),
              let audio = dash.audio?.first else {
            return
        }
        async let warmV: Void = prewarmCombinedHeader(for: video)
        async let warmA: Void = prewarmCombinedHeader(for: audio)
        _ = await (warmV, warmA)
    }

    private func prewarmCombinedHeader(for stream: PlayURLData.DashStream) async {
        guard let segmentBase = stream.segmentBase,
              let url = URL(string: stream.baseUrl.replacingOccurrences(of: "http://", with: "https://")) else {
            return
        }
        let initParts = segmentBase.initialization.split(separator: "-")
        let indexParts = segmentBase.indexRange.split(separator: "-")
        guard initParts.count == 2, indexParts.count == 2,
              let initStart = Int(initParts[0]),
              let indexStart = Int(indexParts[0]),
              let indexEnd = Int(indexParts[1]),
              indexStart >= initStart, (indexEnd - initStart) >= 0, (indexEnd - initStart) <= 512 * 1024 else {
            return
        }
        let backups: [URL] = (stream.backupUrl ?? []).compactMap {
            URL(string: $0.replacingOccurrences(of: "http://", with: "https://"))
        }
        var candidates = [url]
        for backup in backups where !candidates.contains(backup) {
            candidates.append(backup)
        }
        let ordered = DASHStreamEngine.shared.prioritize(candidates)
        _ = try? await fetchCombinedHeader(urls: ordered, range: "\(initStart)-\(indexEnd)")
    }

    func detail(bvid: String) async throws -> VideoDetailData {
        let now = CFAbsoluteTimeGetCurrent()
        let cookieHash = APIClient.shared.cookieHeader.hashValue
        if let hit = detailCache[bvid], hit.cookieHash == cookieHash, hit.expiresAt > now {
            return hit.value
        }
        let key = "\(bvid)#\(cookieHash)"
        if let existing = detailInFlight[key] {
            return try await existing.value
        }
        let task = Task(priority: .userInitiated) {
            try await self.service.detail(bvid: bvid)
        }
        detailInFlight[key] = task
        do {
            let value = try await task.value
            if detailInFlight[key] == task { detailInFlight[key] = nil }
            let updatedNow = CFAbsoluteTimeGetCurrent()
            prune(&detailCache, now: updatedNow)
            detailCache[bvid] = CacheEntry(value: value,
                                           cookieHash: cookieHash,
                                           expiresAt: updatedNow + detailTTL)
            return value
        } catch {
            if detailInFlight[key] == task { detailInFlight[key] = nil }
            throw error
        }
    }

    func playURLDASH(bvid: String, cid: Int, qn: Int = 80, bypassCache: Bool = false) async throws -> PlayURLData {
        let now = CFAbsoluteTimeGetCurrent()
        let cookieHash = APIClient.shared.cookieHeader.hashValue
        let cacheKey = "\(bvid):\(cid):\(qn)"
        if !bypassCache,
           let hit = playURLCache[cacheKey],
           hit.cookieHash == cookieHash,
           hit.expiresAt > now {
            return hit.value
        }
        let flightKey = "\(cacheKey)#\(cookieHash)"
        if !bypassCache, let existing = playURLInFlight[flightKey] {
            return try await existing.value
        }
        let task = Task(priority: .userInitiated) {
            try await self.service.playURLDASH(bvid: bvid, cid: cid, qn: qn)
        }
        if !bypassCache {
            playURLInFlight[flightKey] = task
        }
        do {
            let value = try await task.value
            if playURLInFlight[flightKey] == task { playURLInFlight[flightKey] = nil }
            let updatedNow = CFAbsoluteTimeGetCurrent()
            prune(&playURLCache, now: updatedNow)
            playURLCache[cacheKey] = CacheEntry(value: value,
                                                cookieHash: cookieHash,
                                                expiresAt: updatedNow + playURLTTL)
            return value
        } catch {
            if playURLInFlight[flightKey] == task { playURLInFlight[flightKey] = nil }
            throw error
        }
    }

    /// 合并字节头（`init + sidx`）预热与单飞复用。
    func fetchCombinedHeader(urls: [URL], range: String) async throws -> Data {
        guard let first = urls.first else { throw APIError.invalidResponse }
        let cacheKey = "\(first.path)|\(range)"
        let now = CFAbsoluteTimeGetCurrent()
        if let hit = headerCache[cacheKey], hit.expiresAt > now {
            return hit.value
        }
        if let existing = headerInFlight[cacheKey] {
            return try await existing.value
        }
        let task = Task(priority: .userInitiated) {
            try await DASHStreamEngine.shared.fetchRange(urls: urls, range: range).0
        }
        headerInFlight[cacheKey] = task
        do {
            let data = try await task.value
            if headerInFlight[cacheKey] == task { headerInFlight[cacheKey] = nil }
            let updatedNow = CFAbsoluteTimeGetCurrent()
            prune(&headerCache, now: updatedNow)
            headerCache[cacheKey] = CacheEntry(value: data,
                                               cookieHash: 0,
                                               expiresAt: updatedNow + headerTTL)
            return data
        } catch {
            if headerInFlight[cacheKey] == task { headerInFlight[cacheKey] = nil }
            throw error
        }
    }

    private func prune<T>(_ dict: inout [String: CacheEntry<T>], now: CFAbsoluteTime) {
        dict = dict.filter { $0.value.expiresAt > now }
        while dict.count >= maxEntries,
              let oldestKey = dict.min(by: { $0.value.expiresAt < $1.value.expiresAt })?.key {
            dict.removeValue(forKey: oldestKey)
        }
    }
}

/// 老接口 `x/web-interface/view` 的 `data`（仅 `-legacyApi` 调试兜底用）：
/// view 的字段平铺在 data 上，`Related` 挂在同层（APIClient 已经把外层信封剥掉，
/// 这里解的就是 `data` 本身）。
private struct LegacyData: Decodable {
    let view: VideoDetailData.VideoView
    let related: [VideoDetailData.RelatedVideo]?

    private enum CodingKeys: String, CodingKey {
        case related = "Related"
    }

    init(from decoder: Decoder) throws {
        // 老接口把 view 的字段平铺在 data 上，直接用同一份 container 解 VideoView
        view = try VideoDetailData.VideoView(from: decoder)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        related = (try? container.decode([Lossy<VideoDetailData.RelatedVideo>].self, forKey: .related))?
            .compactMap { $0.value }
    }
}
