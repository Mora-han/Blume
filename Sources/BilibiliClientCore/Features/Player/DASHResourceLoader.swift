import AVFoundation
import Foundation
#if os(iOS)
import UIKit
#endif

/// 纯进程内 DASH → HLS 资源加载器（100% 原生 `AVAssetResourceLoaderDelegate`）。
///
/// 相比旧版本地 TCP `HLSProxy`（`NWListener`）：
/// - **零本地端口监听**、零局域网安全暴露、无需 `NSAllowsLocalNetworking` ATS 豁免；
/// - iOS 切后台再回到前台不会出现本地 socket 被系统回收导致播放中断；
/// - 响应 `didCancel` 立即取消过期 CDN 请求，seek 更跟手；
/// - 响应 `stop()` 与内存警告自动清理分片缓存。
final class DASHResourceLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    static let shared = DASHResourceLoader()

    struct Media {
        let baseURL: URL
        let initRange: String
        let segments: [MediaSegment]
        let bandwidth: Int
        let codecs: String?
        let width: Int?
        let height: Int?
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

    /// 创建绑定本 loader 的 DASH → HLS `AVURLAsset`。
    func makeAsset(video: Media, audio: Media) -> AVURLAsset {
        stop()
        let sessionID: Int = stateLock.withLock {
            nextSessionID += 1
            let id = nextSessionID
            currentSession = Session(id: id, video: video, audio: audio)
            return id
        }
        let url = URL(string: "bili-hls://local/session/\(sessionID)/master.m3u8")!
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

    // MARK: - 清单响应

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

    // MARK: - 二进制分片响应

    private func handleBinary(resource: String,
                              session: Session,
                              loadingRequest: AVAssetResourceLoadingRequest) {
        let key = ObjectIdentifier(loadingRequest)
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                self.stateLock.withLock { _ = self.activeTasks.removeValue(forKey: key) }
            }
            do {
                let data = try await self.fetchSegment(resource: resource, session: session)
                guard !Task.isCancelled else { return }
                self.loaderQueue.async {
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
        let task = Task { [weak self] in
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
                let (data, response) = try await APIClient.shared.streamData(from: baseURL, range: range)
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

    private func fetchSegment(resource: String, session: Session) async throws -> Data {
        let cacheKey = "\(session.id)/\(resource)"
        if let hit = await cacheStore.value(for: cacheKey) {
            return hit
        }
        let api = APIClient.shared
        let data: Data
        switch resource {
        case "init-v":
            data = try await api.streamData(from: session.video.baseURL, range: session.video.initRange).0
        case "init-a":
            data = try await api.streamData(from: session.audio.baseURL, range: session.audio.initRange).0
        default:
            if resource.hasPrefix("seg-v/"), let index = Int(resource.dropFirst("seg-v/".count)),
               session.video.segments.indices.contains(index) {
                data = try await api.streamData(from: session.video.baseURL,
                                                range: session.video.segments[index].range).0
            } else if resource.hasPrefix("seg-a/"), let index = Int(resource.dropFirst("seg-a/".count)),
                      session.audio.segments.indices.contains(index) {
                data = try await api.streamData(from: session.audio.baseURL,
                                                range: session.audio.segments[index].range).0
            } else {
                throw APIError.invalidResponse
            }
        }
        await cacheStore.store(data, for: cacheKey)
        return data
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

    // MARK: - LRU 分片缓存

    private actor CacheStore {
        private struct Entry {
            let data: Data
            var lastUsed: Int
        }

        private var cache: [String: Entry] = [:]
        private var clock = 0
        private var size = 0
        private let limit = 48 * 1024 * 1024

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
            cache.removeAll()
            size = 0
        }
    }
}
