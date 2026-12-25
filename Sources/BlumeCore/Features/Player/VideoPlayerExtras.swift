import Foundation
import SwiftUI

// MARK: - CC 字幕与视频章节数据模型

/// 一条 CC 外挂字幕轨道（中/英/日/AI 字幕等）。
struct VideoSubtitleTrack: Identifiable, Hashable, Sendable {
    let id: String
    let lan: String
    let lanDoc: String
    let url: URL
}

/// 单条字幕时间片。
struct VideoSubtitleCue: Hashable, Sendable, Codable {
    let from: Double
    let to: Double
    let content: String
}

/// 视频章节节点（来自 `/x/player/wbi/v2` 的 `view_points`）。
struct VideoChapter: Identifiable, Hashable, Sendable {
    let id: Int
    let from: Double
    let to: Double
    let title: String
}

/// 播放器扩展元数据（CC 字幕轨 + 视频章节）。
struct VideoPlayerMeta: Sendable {
    let subtitles: [VideoSubtitleTrack]
    let chapters: [VideoChapter]

    static let empty = VideoPlayerMeta(subtitles: [], chapters: [])
}

// MARK: - 服务：拉取 CC 字幕轨、视频章节与字幕 JSON

enum VideoMetaService {
    private struct V2Response: Decodable {
        let subtitle: SubtitleBlock?
        let viewPoints: [ViewPoint]?

        struct SubtitleBlock: Decodable {
            let subtitles: [SubtitleItem]?
        }

        struct SubtitleItem: Decodable {
            let idStr: String?
            let lan: String?
            let lanDoc: String?
            let subtitleUrl: String?
        }

        struct ViewPoint: Decodable {
            let type: Int?
            let from: Double?
            let to: Double?
            let content: String?
        }
    }

    private struct SubtitleBodyResponse: Decodable {
        let body: [CueRaw]?

        struct CueRaw: Decodable {
            let from: Double?
            let to: Double?
            let content: String?
        }
    }

    /// 拉取指定分P的 CC 字幕列表与章节节点（WBI 失败自动回退非 WBI 接口）。
    static func fetchMeta(bvid: String, cid: Int) async -> VideoPlayerMeta {
        guard !bvid.isEmpty, cid > 0 else { return .empty }
        let raw: V2Response?
        if let wbiResult: V2Response = try? await APIClient.shared.get(
            "/x/player/wbi/v2",
            query: ["bvid": bvid, "cid": "\(cid)"],
            wbi: true
        ) {
            raw = wbiResult
        } else {
            raw = try? await APIClient.shared.get(
                "/x/player/v2",
                query: ["bvid": bvid, "cid": "\(cid)"]
            )
        }
        guard let raw else { return .empty }

        let subtitles: [VideoSubtitleTrack] = (raw.subtitle?.subtitles ?? []).compactMap { item in
            guard let rawURL = item.subtitleUrl, !rawURL.isEmpty,
                  let url = Formatters.https(rawURL) else { return nil }
            let lan = item.lan ?? ""
            let doc = item.lanDoc?.isEmpty == false ? item.lanDoc! : (lan.isEmpty ? "字幕" : lan)
            return VideoSubtitleTrack(id: item.idStr ?? "\(lan)-\(url.absoluteString)",
                                      lan: lan,
                                      lanDoc: doc,
                                      url: url)
        }

        let chapters: [VideoChapter] = (raw.viewPoints ?? []).enumerated().compactMap { idx, vp in
            // type == 2 为标准视频章节（type == 1 为精彩看点，兼容保留）
            guard let from = vp.from, let to = vp.to, to > from,
                  let title = vp.content?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !title.isEmpty else { return nil }
            return VideoChapter(id: idx, from: from, to: to, title: title)
        }.sorted { $0.from < $1.from }

        return VideoPlayerMeta(subtitles: subtitles, chapters: chapters)
    }

    /// 下载并解析 B 站 CC 字幕 JSON。
    static func fetchCues(from url: URL) async -> [VideoSubtitleCue] {
        var req = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 15)
        req.setValue(APIConstants.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue(APIConstants.referer, forHTTPHeaderField: "Referer")
        guard let (data, response) = try? await URLSession.shared.data(for: req),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let decoded = try? JSONDecoder().decode(SubtitleBodyResponse.self, from: data) else {
            return []
        }
        return (decoded.body ?? []).compactMap { raw in
            guard let from = raw.from, let to = raw.to, to > from,
                  let text = raw.content?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else { return nil }
            return VideoSubtitleCue(from: from, to: to, content: text)
        }.sorted { $0.from < $1.from }
    }

    /// O(log N) 二分查找当前播放秒数应显示的字幕文本。
    static func activeCueText(in cues: [VideoSubtitleCue], at seconds: Double) -> String? {
        guard !cues.isEmpty, seconds.isFinite else { return nil }
        var lo = 0
        var hi = cues.count - 1
        var candidate = -1
        while lo <= hi {
            let mid = (lo + hi) / 2
            if cues[mid].from <= seconds {
                candidate = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        guard candidate >= 0 else { return nil }
        // 向前扫描兼容嵌套/重叠字幕（例如长背景字幕包住短对白字幕，短字幕结束后长字幕仍应显示）
        var idx = candidate
        while idx >= 0 {
            if seconds <= cues[idx].to {
                return cues[idx].content
            }
            if candidate - idx > 16 { break }
            idx -= 1
        }
        return nil
    }

    /// 查找指定播放秒数所属的视频章节。
    static func activeChapter(in chapters: [VideoChapter], at seconds: Double) -> VideoChapter? {
        guard !chapters.isEmpty, seconds.isFinite else { return nil }
        return chapters.first { seconds >= $0.from && seconds < $0.to }
            ?? chapters.last { seconds >= $0.from }
    }
}

// MARK: - 高能进度条（弹幕密度曲线）

enum DanmakuHeatmap {
    private struct PBPResponse: Decodable {
        let events: PBPEvents?
        let modules: [PBPModule]?

        struct PBPEvents: Decodable {
            let `default`: [Double]?
        }

        struct PBPModule: Decodable {
            let name: String?
            let params: PBPParams?

            struct PBPParams: Decodable {
                let data: PBPData?

                struct PBPData: Decodable {
                    let events: PBPEvents?
                }
            }
        }

        var defaultSeries: [Double] {
            if let module = modules?.first(where: { $0.name == "pbp" }),
               let values = module.params?.data?.events?.default,
               !values.isEmpty {
                return values
            }
            return events?.default ?? []
        }
    }

    /// 拉取 B 站官方高能进度条（PBP）曲线并重采样为 0.0...1.0 归一化波形。
    /// 兼容新版 `modules[].params.data.events.default` 与旧版顶层 `events.default`。
    static func fetchOfficialPBP(aid: Int, bvid: String, cid: Int, buckets: Int = 48) async -> [CGFloat] {
        guard cid > 0, buckets >= 8 else { return [] }
        var components = URLComponents(string: "https://bvc.bilivideo.com/pbp/data")!
        var items: [URLQueryItem] = [
            URLQueryItem(name: "r", value: "loader"),
            URLQueryItem(name: "cid", value: "\(cid)"),
        ]
        if aid > 0 { items.append(URLQueryItem(name: "aid", value: "\(aid)")) }
        if !bvid.isEmpty { items.append(URLQueryItem(name: "bvid", value: bvid)) }
        components.queryItems = items
        guard let url = components.url else { return [] }

        var req = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 8)
        req.setValue(APIConstants.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue(APIConstants.referer, forHTTPHeaderField: "Referer")
        guard let (data, response) = try? await URLSession.shared.data(for: req),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let decoded = try? JSONDecoder().decode(PBPResponse.self, from: data) else {
            return []
        }
        return normalize(decoded.defaultSeries, buckets: buckets)
    }

    /// 将任意长度的正数热度序列重采样 + 3 点平滑为固定桶数的归一化波形。
    static func normalize(_ raw: [Double], buckets: Int = 48) -> [CGFloat] {
        guard raw.count >= 2, buckets >= 8 else { return [] }
        var resampled = Array(repeating: 0.0, count: buckets)
        let lastIndex = Double(raw.count - 1)
        for i in 0..<buckets {
            let pos = (Double(i) / Double(buckets - 1)) * lastIndex
            let lo = Int(floor(pos))
            let hi = min(raw.count - 1, lo + 1)
            let frac = pos - Double(lo)
            let v = max(0, raw[lo]) * (1 - frac) + max(0, raw[hi]) * frac
            resampled[i] = v
        }
        var smoothed = Array(repeating: 0.0, count: buckets)
        for i in 0..<buckets {
            let prev = i > 0 ? resampled[i - 1] : resampled[i]
            let curr = resampled[i]
            let next = i + 1 < buckets ? resampled[i + 1] : resampled[i]
            smoothed[i] = (prev + curr * 2.0 + next) / 4.0
        }
        guard let maxVal = smoothed.max(), maxVal > 0 else { return [] }
        return smoothed.map { CGFloat(min(max($0 / maxVal, 0.04), 1.0)) }
    }

    /// 将全量弹幕按时间轴均匀分桶并做 3 点平滑，输出 0.0...1.0 归一化高能密度曲线。
    static func build(from items: [DanmakuItem], duration: Double, buckets: Int = 48) -> [CGFloat] {
        guard !items.isEmpty, duration > 1, buckets >= 8 else { return [] }
        var counts = Array(repeating: 0, count: buckets)
        for item in items where item.time >= 0 && item.time <= duration {
            let idx = min(buckets - 1, max(0, Int((item.time / duration) * Double(buckets))))
            counts[idx] += 1
        }
        return normalize(counts.map(Double.init), buckets: buckets)
    }
}

// MARK: - 原生画面底部 CC 字幕浮层

struct SubtitleCaptionOverlay: View {
    let text: String?
    let isFullscreen: Bool
    let isBarShown: Bool

    var body: some View {
        if let text, !text.isEmpty {
            VStack {
                Spacer(minLength: 0)
                Text(text)
                    .font(.system(size: isFullscreen ? 20 : 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .lineSpacing(3)
                    .shadow(color: .black.opacity(0.85), radius: 2, y: 1)
                    .padding(.horizontal, isFullscreen ? 14 : 10)
                    .padding(.vertical, isFullscreen ? 6 : 4)
                    .background(.black.opacity(0.58), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .padding(.horizontal, 20)
                    .padding(.bottom, isBarShown ? (isFullscreen ? 94 : 80) : (isFullscreen ? 28 : 12))
                    .animation(.easeOut(duration: 0.18), value: isBarShown)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .allowsHitTesting(false)
        }
    }
}

/// 高能进度条弹幕/PBP 密度波形（iOS 与 macOS 共用）：纯矢量平滑曲线，已播区高亮纯白、未播区半透明白。
struct DanmakuHeatmapWave: View {
    let values: [CGFloat]
    let progress: CGFloat

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            let wave = wavePath(width: w, height: h)
            ZStack {
                wave.fill(.white.opacity(0.24))
                wave.fill(.white.opacity(0.72))
                    .mask(alignment: .leading) {
                        Rectangle().frame(width: max(0, w * progress))
                    }
            }
        }
    }

    private func wavePath(width: CGFloat, height: CGFloat) -> Path {
        var path = Path()
        guard values.count >= 2, width > 1, height > 1 else { return path }
        let step = width / CGFloat(values.count - 1)
        path.move(to: CGPoint(x: 0, y: height))
        var prev = CGPoint(x: 0, y: height * (1 - values[0] * 0.92))
        path.addLine(to: prev)
        for i in 1..<values.count {
            let curr = CGPoint(x: CGFloat(i) * step, y: height * (1 - values[i] * 0.92))
            let mid = CGPoint(x: (prev.x + curr.x) / 2, y: (prev.y + curr.y) / 2)
            path.addQuadCurve(to: mid, control: prev)
            prev = curr
        }
        path.addLine(to: prev)
        path.addLine(to: CGPoint(x: width, y: height))
        path.closeSubpath()
        return path
    }
}
