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
        let cue = cues[candidate]
        if seconds <= cue.to {
            return cue.content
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
    /// 将全量弹幕按时间轴均匀分桶并做 3 点平滑，输出 0.0...1.0 归一化高能密度曲线。
    static func build(from items: [DanmakuItem], duration: Double, buckets: Int = 48) -> [CGFloat] {
        guard !items.isEmpty, duration > 1, buckets >= 8 else { return [] }
        var counts = Array(repeating: 0, count: buckets)
        for item in items where item.time >= 0 && item.time <= duration {
            let idx = min(buckets - 1, max(0, Int((item.time / duration) * Double(buckets))))
            counts[idx] += 1
        }
        // 3 点滑动平滑，让波形呈自然圆润的连续山峰
        var smoothed = Array(repeating: 0.0, count: buckets)
        for i in 0..<buckets {
            let prev = i > 0 ? Double(counts[i - 1]) : Double(counts[i])
            let curr = Double(counts[i])
            let next = i + 1 < buckets ? Double(counts[i + 1]) : Double(counts[i])
            smoothed[i] = (prev + curr * 2.0 + next) / 4.0
        }
        guard let maxVal = smoothed.max(), maxVal > 0 else { return [] }
        return smoothed.map { CGFloat(min(max($0 / maxVal, 0.04), 1.0)) }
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
