import AVFoundation
import Foundation
#if os(iOS)
import UIKit
#endif

/// 纯进程内 DASH → HLS 资源加载器（100% 原生 `AVAssetResourceLoaderDelegate`）。
///
/// 性能优化点：
/// - 独立媒体 `URLSession`（`httpMaximumConnectionsPerHost = 8`），与 JSON API 彻底隔离；
/// - `makeAsset` 直接接收预读好的 `initData`（`init-v` / `init-a` 零延迟命中）并立即预取首片 `seg-v/0` + `seg-a/0`；
/// - 单飞请求合并（single-flight）：`AVPlayer` 请求首片时直接复用预取在途任务，零重复下载；
/// - 支持主/备 CDN 自动故障转移（`backupURLs`）；
/// - 响应 `didCancel` 立即取消过期 CDN 请求，seek 更跟手；响应 `stop()` 与内存警告自动清理分片缓存。
final class DASHResourceLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    static let shared = DASHResourceLoader()

    struct Media {
        let baseURL: URL
        let backupURLs: [URL]
        let initRange: String
        let initData: Data?
        let segments: [MediaSegment]
        let bandwidth: Int
        let codecs: String?
        let width: Int?
        let height: Int?

        init(baseURL: URL,
             backupURLs: [URL] = [],
             initRange: String,
             initData: Data? = nil,
             segments: [MediaSegment],
             bandwidth: Int,
             codecs: String? = nil,
             width: Int? = nil,
             height: Int? = nil) {
            self.baseURL = baseURL
            self.backupURLs = backupURLs
            self.initRange = initRange
            self.initData = initData
            self.segments = segments
            self.bandwidth = bandwidth
            self.codecs = codecs
            self.width = width
            self.height = height
        }

        var candidateURLs: [URL] {
            var list = [baseURL]
            for url in backupURLs where !list.contains(url) {
                list.append(url)
            }
            return list
        }
    }

    struct Session {
        let id: Int
        let video: Media
        let audio: Media
    }

    private let stateLock = NSLock()
    private var currentSession: Session?
    private var progressiveURL: URL?
    private var progressiveSessionID = 0
    private var nextSessionID = 0
    private var activeTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    private let loaderQueue = DispatchQueue(label: "com.mora.BilibiliClient.dash.loader", qos: .userInitiated)
    private let cacheStore = CacheStore()

    /// 独立于 JSON API 的高吞吐媒体会话，避免评论/推荐/点赞接口占满连接池。
    private let mediaSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost = 8
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 60
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        return URLSession(configuration: config)
    }()

    #if os(iOS)
    private var memoryWarningObserver: NSObjectProtocol?
    #endif

    private override init() {
        super.init()
        #if os(iOS)
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            Task { await self.cacheStore.clear() }
        }
        #endif
    }

    /// 创建绑定本 loader 的 DASH → HLS `AVURLAsset`，并立即预热首片。
    func makeAsset(video: Media, audio: Media) -> AVURLAsset {
        stop()
        let session: Session = stateLock.withLock {
            nextSessionID += 1
            let created = Session(id: nextSessionID, video: video, audio: audio)
            currentSession = created
            return created
        }

        // 预先注入已合并拉取的 init 分片（0ms 命中），并并行预取首片音视频分片（AVPlayer 尚未开口就已经在路上）
        Task(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            if let initV = video.initData {
                await self.cacheStore.store(initV, for: "\(session.id)/init-v")
            }
            if let initA = audio.initData {
                await self.cacheStore.store(initA, for: "\(session.id)/init-a")
            }
            async let preV: Void = self.prefetchSegment(resource: "seg-v/0", session: session)
            async let preA: Void = self.prefetchSegment(resource: "seg-a/0", session: session)
            _ = await (preV, preA)
        }

        let url = URL(string: "bili-hls://local/session/\(session.id)/master.m3u8")!
        let asset = AVURLAsset(url: url)
        asset.resourceLoader.setDelegate(self, queue: loaderQueue)
        return asset
    }

    /// 渐进式兜底：进程内代理单条远程 MP4/M4S 流的 Range 请求（无需 sidx）。
    func makeProgressiveAsset(baseURL: URL) -> AVURLAsset {
        stop()
        let sessionID: Int = stateLock.withLock {
            nextSessionID += 1
            progressiveSessionID = nextSessionID
            progressiveURL = baseURL
            return nextSessionID
        }
        let url = URL(string: "bili-mp4://local/session/\(sessionID)/stream.mp4")!
        let asset = AVURLAsset(url: url)
        asset.resourceLoader.setDelegate(self, queue: loaderQueue)
        return asset
    }

    func stop() {
        let tasksToCancel: [Task<Void, Never>] = stateLock.withLock {
            currentSession = nil
            progressiveURL = nil
            let tasks = Array(activeTasks.values)
            activeTasks.removeAll()
            return tasks
        }
        for task in tasksToCancel { task.cancel() }
        Task { await cacheStore.clear() }
    }

    // MARK: - AVAssetResourceLoaderDelegate

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        guard let url = loadingRequest.request.url else { return false }
        let scheme = url.scheme?.lowercased()
        guard scheme == "bili-hls" || scheme == "bili-mp4" else { return false }

        if scheme == "bili-mp4" {
            handleProgressive(loadingRequest: loadingRequest)
            return true
        }

        let path = url.path
        // 路径形如 `/session/<id>/<resource...>`
        guard let session = stateLock.withLock({ currentSession }),
              let resource = Self.extractResourcePath(from: path, expectedSessionID: session.id) else {
            loadingRequest.finishLoading(with: APIError.invalidResponse)
            return true
        }

        switch resource {
        case "master.m3u8":
            respondPlaylist(Self.masterPlaylist(session), to: loadingRequest)
        case "video.m3u8":
            respondPlaylist(Self.mediaPlaylist(session.video, mapURI: "init-v", segmentPrefix: "seg-v"),
                            to: loadingRequest)
        case "audio.m3u8":
            respondPlaylist(Self.mediaPlaylist(session.audio, mapURI: "init-a", segmentPrefix: "seg-a"),
                            to: loadingRequest)
        case "init-v":
            if let initData = session.video.initData {
                respondBinary(initData, to: loadingRequest)
            } else {
                handleBinary(resource: resource, session: session, loadingRequest: loadingRequest)
            }
        case "init-a":
            if let initData = session.audio.initData {
                respondBinary(initData, to: loadingRequest)
            } else {
                handleBinary(resource: resource, session: session, loadingRequest: loadingRequest)
            }
        default:
            handleBinary(resource: resource, session: session, loadingRequest: loadingRequest)
        }
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        didCancel loadingRequest: AVAssetResourceLoadingRequest) {
        let key = ObjectIdentifier(loadingRequest)
        let task = stateLock.withLock { activeTasks.removeValue(forKey: key) }
        task?.cancel()
    }

    // MARK: - 清单与同步响应

    private func respondPlaylist(_ playlist: String, to loadingRequest: AVAssetResourceLoadingRequest) {
        let data = Data(playlist.utf8)
        if let info = loadingRequest.contentInformationRequest {
            info.contentType = "public.m3u-playlist"
            info.contentLength = Int64(data.count)
            info.isByteRangeAccessSupported = false
        }
        loadingRequest.dataRequest?.respond(with: data)
        loadingRequest.finishLoading()
    }

    private func respondBinary(_ data: Data, to loadingRequest: AVAssetResourceLoadingRequest) {
        guard !loadingRequest.isCancelled else { return }
        if let info = loadingRequest.contentInformationRequest {
            info.contentType = "public.mpeg-4"
            info.contentLength = Int64(data.count)
            info.isByteRangeAccessSupported = true
        }
        if let dataRequest = loadingRequest.dataRequest {
            let start = Int(dataRequest.requestedOffset)
            let end: Int
            if dataRequest.requestsAllDataToEndOfResource {
                end = data.count
            } else {
                end = min(start + dataRequest.requestedLength, data.count)
            }
            if start >= 0, start < end {
                dataRequest.respond(with: data.subdata(in: start..<end))
            }
        }
        loadingRequest.finishLoading()
    }

    // MARK: - 二进制分片响应

    private func handleBinary(resource: String,
                              session: Session,
                              loadingRequest: AVAssetResourceLoadingRequest) {
        let key = ObjectIdentifier(loadingRequest)
        let task = Task(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            defer {
                self.stateLock.withLock { _ = self.activeTasks.removeValue(forKey: key) }
            }
            do {
                let data = try await self.fetchSegment(resource: resource, session: session)
                guard !Task.isCancelled else { return }
                self.loaderQueue.async {
                    self.respondBinary(data, to: loadingRequest)
                }
            } catch {
                guard !Task.isCancelled else { return }
                self.loaderQueue.async {
                    guard !loadingRequest.isCancelled else { return }
                    loadingRequest.finishLoading(with: error)
                }
            }
        }
        stateLock.withLock { activeTasks[key] = task }
    }

    private func handleProgressive(loadingRequest: AVAssetResourceLoadingRequest) {
        guard let baseURL = stateLock.withLock({ progressiveURL }) else {
            loadingRequest.finishLoading(with: APIError.invalidResponse)
            return
        }
        let key = ObjectIdentifier(loadingRequest)
        let task = Task(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            defer {
                self.stateLock.withLock { _ = self.activeTasks.removeValue(forKey: key) }
            }
            do {
                let range: String?
                if let dr = loadingRequest.dataRequest {
                    let start = dr.requestedOffset
                    if dr.requestsAllDataToEndOfResource {
                        range = "\(start)-"
                    } else {
                        let end = start + Int64(max(dr.requestedLength - 1, 0))
                        range = "\(start)-\(end)"
                    }
                } else {
                    range = "0-1"
                }
                let (data, response) = try await self.fetchRange(urls: [baseURL], range: range)
                guard !Task.isCancelled else { return }
                let totalLength = Self.totalLength(from: response) ?? Int64(data.count)
                self.loaderQueue.async {
                    guard !loadingRequest.isCancelled else { return }
                    if let info = loadingRequest.contentInformationRequest {
                        info.contentType = "public.mpeg-4"
                        info.contentLength = totalLength
                        info.isByteRangeAccessSupported = true
                    }
                    loadingRequest.dataRequest?.respond(with: data)
                    loadingRequest.finishLoading()
                }
            } catch {
                guard !Task.isCancelled else { return }
                self.loaderQueue.async {
                    guard !loadingRequest.isCancelled else { return }
                    loadingRequest.finishLoading(with: error)
                }
            }
        }
        stateLock.withLock { activeTasks[key] = task }
    }

    private func prefetchSegment(resource: String, session: Session) async {
        _ = try? await fetchSegment(resource: resource, session: session)
    }

    private func fetchSegment(resource: String, session: Session) async throws -> Data {
        let cacheKey = "\(session.id)/\(resource)"
        let data = try await cacheStore.fetchOrJoin(key: cacheKey) { [self] in
            switch resource {
            case "init-v":
                return try await self.fetchRange(urls: session.video.candidateURLs, range: session.video.initRange).0
            case "init-a":
                return try await self.fetchRange(urls: session.audio.candidateURLs, range: session.audio.initRange).0
            default:
                if resource.hasPrefix("seg-v/"), let index = Int(resource.dropFirst("seg-v/".count)),
                   session.video.segments.indices.contains(index) {
                    return try await self.fetchRange(urls: session.video.candidateURLs,
                                                     range: session.video.segments[index].range).0
                } else if resource.hasPrefix("seg-a/"), let index = Int(resource.dropFirst("seg-a/".count)),
                          session.audio.segments.indices.contains(index) {
                    return try await self.fetchRange(urls: session.audio.candidateURLs,
                                                     range: session.audio.segments[index].range).0
                } else {
                    throw APIError.invalidResponse
                }
            }
        }
        // 顺手后台预取下一片（N+1），让连续播放零卡顿
        scheduleNextPrefetch(after: resource, session: session)
        return data
    }

    private func scheduleNextPrefetch(after resource: String, session: Session) {
        let nextResource: String?
        if resource.hasPrefix("seg-v/"), let index = Int(resource.dropFirst("seg-v/".count)),
           session.video.segments.indices.contains(index + 1) {
            nextResource = "seg-v/\(index + 1)"
        } else if resource.hasPrefix("seg-a/"), let index = Int(resource.dropFirst("seg-a/".count)),
                  session.audio.segments.indices.contains(index + 1) {
            nextResource = "seg-a/\(index + 1)"
        } else {
            nextResource = nil
        }
        guard let nextResource else { return }
        let nextKey = "\(session.id)/\(nextResource)"
        Task(priority: .utility) { [weak self] in
            guard let self else { return }
            let stillActive = self.stateLock.withLock { self.currentSession?.id == session.id }
            guard stillActive else { return }
            if await self.cacheStore.value(for: nextKey) != nil { return }
            _ = try? await self.cacheStore.fetchOrJoin(key: nextKey) { [self] in
                if nextResource.hasPrefix("seg-v/"), let idx = Int(nextResource.dropFirst("seg-v/".count)),
                   session.video.segments.indices.contains(idx) {
                    return try await self.fetchRange(urls: session.video.candidateURLs,
                                                     range: session.video.segments[idx].range).0
                } else if nextResource.hasPrefix("seg-a/"), let idx = Int(nextResource.dropFirst("seg-a/".count)),
                          session.audio.segments.indices.contains(idx) {
                    return try await self.fetchRange(urls: session.audio.candidateURLs,
                                                     range: session.audio.segments[idx].range).0
                }
                throw APIError.invalidResponse
            }
        }
    }

    /// 带主/备 CDN 自动故障转移的分片拉取（供 `PlayerController.makeMedia` 与分片加载共用）。
    func fetchRange(urls: [URL], range: String?) async throws -> (Data, HTTPURLResponse) {
        var lastError: Error = APIError.invalidResponse
        let cookieHeader = APIClient.shared.cookieHeader
        for url in urls {
            guard !Task.isCancelled else { throw CancellationError() }
            var request = URLRequest(url: url)
            request.setValue(APIConstants.referer, forHTTPHeaderField: "Referer")
            request.setValue(APIConstants.userAgent, forHTTPHeaderField: "User-Agent")
            if !cookieHeader.isEmpty {
                request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
            }
            if let range {
                request.setValue("bytes=\(range)", forHTTPHeaderField: "Range")
            }
            do {
                let (data, response) = try await mediaSession.data(for: request)
                guard let http = response as? HTTPURLResponse,
                      (200..<300).contains(http.statusCode) else {
                    lastError = APIError.http((response as? HTTPURLResponse)?.statusCode ?? -1)
                    continue
                }
                return (data, http)
            } catch {
                if error is CancellationError { throw error }
                if let urlError = error as? URLError, urlError.code == .cancelled { throw error }
                lastError = error
            }
        }
        throw lastError
    }

    // MARK: - HLS v7 清单生成

    private static func masterPlaylist(_ session: Session) -> String {
        let video = session.video
        let audio = session.audio
        let resolution = video.width.flatMap { w in
            video.height.map { h in "\(w)x\(h)" }
        } ?? ""
        let videoCodec = video.codecs ?? "avc1.42E01E"
        let audioCodec = audio.codecs ?? "mp4a.40.2"
        let codecs = videoCodec.contains(",") ? videoCodec : "\(videoCodec),\(audioCodec)"

        var lines: [String] = [
            "#EXTM3U",
            "#EXT-X-VERSION:7",
            "#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"audio\",NAME=\"Audio\",DEFAULT=YES,AUTOSELECT=YES,URI=\"audio.m3u8\"",
            "#EXT-X-STREAM-INF:BANDWIDTH=\(video.bandwidth + audio.bandwidth),AUDIO=\"audio\",CODECS=\"\(codecs)\"",
        ]
        if !resolution.isEmpty {
            lines[3] += ",RESOLUTION=\(resolution)"
        }
        lines.append("video.m3u8")
        return lines.joined(separator: "\n")
    }

    private static func mediaPlaylist(_ media: Media, mapURI: String, segmentPrefix: String) -> String {
        let target = Int(ceil(media.segments.map(\.duration).max() ?? 2))
        var lines: [String] = [
            "#EXTM3U",
            "#EXT-X-VERSION:7",
            "#EXT-X-TARGETDURATION:\(target)",
            "#EXT-X-MEDIA-SEQUENCE:0",
            "#EXT-X-PLAYLIST-TYPE:VOD",
            "#EXT-X-MAP:URI=\"\(mapURI)\"",
        ]
        for (index, segment) in media.segments.enumerated() {
            let rounded = (segment.duration * 1_000_000).rounded() / 1_000_000
            lines.append("#EXTINF:\(rounded),")
            lines.append("\(segmentPrefix)/\(index)")
        }
        lines.append("#EXT-X-ENDLIST")
        return lines.joined(separator: "\n")
    }

    private static func extractResourcePath(from path: String, expectedSessionID: Int) -> String? {
        let prefix = "/session/\(expectedSessionID)/"
        guard path.hasPrefix(prefix) else { return nil }
        return String(path.dropFirst(prefix.count))
    }

    private static func totalLength(from response: HTTPURLResponse) -> Int64? {
        if let contentRange = response.value(forHTTPHeaderField: "Content-Range"),
           let slash = contentRange.lastIndex(of: "/") {
            let tail = contentRange[contentRange.index(after: slash)...].trimmingCharacters(in: .whitespaces)
            if let total = Int64(tail) { return total }
        }
        return response.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init)
    }

    // MARK: - LRU 分片缓存 + 单飞合并

    private actor CacheStore {
        private struct Entry {
            let data: Data
            var lastUsed: Int
        }

        private var cache: [String: Entry] = [:]
        private var inFlight: [String: Task<Data, Error>] = [:]
        private var clock = 0
        private var size = 0
        private let limit = 48 * 1024 * 1024

        func fetchOrJoin(key: String, loader: @escaping @Sendable () async throws -> Data) async throws -> Data {
            if let hit = value(for: key) {
                return hit
            }
            if let existing = inFlight[key] {
                return try await existing.value
            }
            let task = Task(priority: .userInitiated) {
                try await loader()
            }
            inFlight[key] = task
            do {
                let data = try await task.value
                inFlight[key] = nil
                store(data, for: key)
                return data
            } catch {
                inFlight[key] = nil
                throw error
            }
        }

        func value(for key: String) -> Data? {
            guard var entry = cache[key] else { return nil }
            clock += 1
            entry.lastUsed = clock
            cache[key] = entry
            return entry.data
        }

        func store(_ data: Data, for key: String) {
            clock += 1
            if let old = cache[key] { size -= old.data.count }
            cache[key] = Entry(data: data, lastUsed: clock)
            size += data.count
            while size > limit,
                  let evicted = cache.min(by: { $0.value.lastUsed < $1.value.lastUsed })?.key {
                if let old = cache.removeValue(forKey: evicted) {
                    size -= old.data.count
                }
            }
        }

        func clear() {
            for task in inFlight.values { task.cancel() }
            inFlight.removeAll()
            cache.removeAll()
            size = 0
        }
    }
}
