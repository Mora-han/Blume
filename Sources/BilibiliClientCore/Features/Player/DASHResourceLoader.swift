import AVFoundation
import Foundation

/// 纯进程内 DASH → HLS v7 清单加载器（100% 原生 `AVAssetResourceLoaderDelegate` + 原生 `#EXT-X-BYTERANGE` 直连 CDN）。
///
/// 为什么这是 iOS / iPadOS / macOS 上最快最稳的方案：
/// - `AVAssetResourceLoaderDelegate` 仅需在 0.1ms 内同步吐出 `master.m3u8` / `video.m3u8` / `audio.m3u8` 三份纯文本清单；
/// - 清单内通过标准 HLS v7 `#EXT-X-MAP:URI="https://...",BYTERANGE="len@offset"` 与 `#EXT-X-BYTERANGE:len@offset`
///   直接指向 B 站 HTTPS CDN，并由 `AVURLAssetHTTPHeaderFieldsKey` 原生携带 `Referer` 与 `User-Agent`；
/// - iOS/iPadOS `mediaserverd` 彻底绕开自定义 scheme 媒体分片代理的阻塞与竞态，直接走系统底层 HTTP/2+HTTP/3 管线，
///   且系统会自动把 `init + 首片` 合并为单次 Range 请求，实现秒开、瞬时拖动、原生画中画与 AirPlay。
final class DASHResourceLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    static let shared = DASHResourceLoader()

    struct Media {
        let baseURL: URL
        let backupURLs: [URL]
        let initRange: String
        let segments: [MediaSegment]
        let bandwidth: Int
        let codecs: String?
        let width: Int?
        let height: Int?

        init(baseURL: URL,
             backupURLs: [URL] = [],
             initRange: String,
             segments: [MediaSegment],
             bandwidth: Int,
             codecs: String? = nil,
             width: Int? = nil,
             height: Int? = nil) {
            self.baseURL = baseURL
            self.backupURLs = backupURLs
            self.initRange = initRange
            self.segments = segments
            self.bandwidth = bandwidth
            self.codecs = codecs
            self.width = width
            self.height = height
        }
    }

    struct Session {
        let id: Int
        let video: Media
        let audio: Media
    }

    private let stateLock = NSLock()
    private var currentSession: Session?
    private var nextSessionID = 0
    private let loaderQueue = DispatchQueue(label: "com.mora.BilibiliClient.dash.loader", qos: .userInitiated)

    /// 供 `PlayerController.makeMedia` 拉取 `init + sidx` 使用的独立高吞吐会话。
    private let probeSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost = 8
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        return URLSession(configuration: config)
    }()

    private override init() {
        super.init()
    }

    /// 创建绑定本 loader 的 DASH → HLS `AVURLAsset`（清单走进程内回调，音视频分片直连 HTTPS CDN）。
    func makeAsset(video: Media, audio: Media) -> AVURLAsset {
        let session: Session = stateLock.withLock {
            nextSessionID += 1
            let created = Session(id: nextSessionID, video: video, audio: audio)
            currentSession = created
            return created
        }
        let url = URL(string: "bili-hls://local/session/\(session.id)/master.m3u8")!
        let asset = AVURLAsset(url: url, options: Self.cdnAssetOptions())
        asset.resourceLoader.setDelegate(self, queue: loaderQueue)
        return asset
    }

    /// 渐进式兜底：直连远程 MP4/M4S URL 并由 `AVURLAssetHTTPHeaderFieldsKey` 携带 Referer/UA。
    func makeProgressiveAsset(baseURL: URL) -> AVURLAsset {
        stop()
        return AVURLAsset(url: baseURL, options: Self.cdnAssetOptions())
    }

    func stop() {
        stateLock.withLock {
            currentSession = nil
        }
    }

    /// 供 `PlayerController.makeMedia` 使用：带主/备 CDN 自动故障转移的小范围字节拉取（拉取 init + sidx）。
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
                let (data, response) = try await probeSession.data(for: request)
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

    // MARK: - AVAssetResourceLoaderDelegate

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        guard let url = loadingRequest.request.url,
              url.scheme?.lowercased() == "bili-hls" else {
            return false
        }

        let path = url.path
        guard let session = stateLock.withLock({ currentSession }),
              let resource = Self.extractResourcePath(from: path, expectedSessionID: session.id) else {
            loadingRequest.finishLoading(with: APIError.invalidResponse)
            return true
        }

        switch resource {
        case "master.m3u8":
            respondPlaylist(Self.masterPlaylist(session), to: loadingRequest)
        case "video.m3u8":
            respondPlaylist(Self.mediaPlaylist(session.video), to: loadingRequest)
        case "audio.m3u8":
            respondPlaylist(Self.mediaPlaylist(session.audio), to: loadingRequest)
        default:
            loadingRequest.finishLoading(with: APIError.invalidResponse)
        }
        return true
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

    // MARK: - HLS v7 清单生成（直连 HTTPS CDN + BYTERANGE）

    private static func cdnAssetOptions() -> [String: Any] {
        var headers: [String: String] = [
            "Referer": APIConstants.referer,
            "User-Agent": APIConstants.userAgent,
        ]
        let cookieHeader = APIClient.shared.cookieHeader
        if !cookieHeader.isEmpty {
            headers["Cookie"] = cookieHeader
        }
        return ["AVURLAssetHTTPHeaderFieldsKey": headers]
    }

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

    private static func mediaPlaylist(_ media: Media) -> String {
        let target = Int(ceil(media.segments.map(\.duration).max() ?? 2))
        let uri = media.baseURL.absoluteString
        var lines: [String] = [
            "#EXTM3U",
            "#EXT-X-VERSION:7",
            "#EXT-X-TARGETDURATION:\(target)",
            "#EXT-X-MEDIA-SEQUENCE:0",
            "#EXT-X-PLAYLIST-TYPE:VOD",
        ]
        if let initByteRange = hlsByteRange(from: media.initRange) {
            lines.append("#EXT-X-MAP:URI=\"\(uri)\",BYTERANGE=\"\(initByteRange)\"")
        }
        for segment in media.segments {
            guard let byteRange = hlsByteRange(from: segment.range) else { continue }
            let rounded = (segment.duration * 1_000_000).rounded() / 1_000_000
            lines.append("#EXTINF:\(rounded),")
            lines.append("#EXT-X-BYTERANGE:\(byteRange)")
            lines.append(uri)
        }
        lines.append("#EXT-X-ENDLIST")
        return lines.joined(separator: "\n")
    }

    /// 把 HTTP 闭区间 `"start-end"` 转成 HLS `BYTERANGE` 语法 `"length@offset"`。
    private static func hlsByteRange(from httpRange: String) -> String? {
        let parts = httpRange.split(separator: "-")
        guard parts.count == 2,
              let start = Int64(parts[0]),
              let end = Int64(parts[1]),
              end >= start else {
            return nil
        }
        return "\(end - start + 1)@\(start)"
    }

    private static func extractResourcePath(from path: String, expectedSessionID: Int) -> String? {
        let prefix = "/session/\(expectedSessionID)/"
        guard path.hasPrefix(prefix) else { return nil }
        return String(path.dropFirst(prefix.count))
    }
}
