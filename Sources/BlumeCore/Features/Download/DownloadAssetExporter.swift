import Foundation

/// 伴生资源抓取与格式导出器（100% 原生 Swift，零第三方依赖）：
/// - 封面 `cover.jpg` 与元数据 `meta.json`（默认随视频缓存）
/// - 弹幕 `danmaku.xml` + 标准 `.ass` 特效弹幕（兼容 IINA / VLC / MPV / Infuse）
/// - 字幕 `sub_<lan>.json` + 标准 `.srt` 字幕
enum DownloadAssetExporter {

    // MARK: - 封面

    private static let assetSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCache = nil
        config.timeoutIntervalForRequest = 15
        return URLSession(configuration: config)
    }()

    static func downloadCover(from rawURL: String?, to destination: URL) async -> Bool {
        guard let rawURL, !rawURL.isEmpty,
              let url = Formatters.https(rawURL) else { return false }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.setValue(APIConstants.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue(APIConstants.referer, forHTTPHeaderField: "Referer")
        guard let (data, response) = try? await assetSession.data(for: req),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              !data.isEmpty,
              data.count <= 10 * 1024 * 1024 else {
            return false
        }
        do {
            try data.write(to: destination, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    // MARK: - 弹幕 XML / ASS

    static func downloadDanmaku(cid: Int, xmlDestination: URL, assDestination: URL?, title: String) async -> Bool {
        guard cid > 0, let xmlData = try? await DanmakuService.fetchRawXML(cid: cid), !xmlData.isEmpty else {
            return false
        }
        do {
            try xmlData.write(to: xmlDestination, options: .atomic)
            if let assDestination {
                let items = DanmakuService.parseXML(xmlData)
                let ass = DanmakuASSConverter.convert(items, title: title)
                try Data(ass.utf8).write(to: assDestination, options: .atomic)
            }
            return true
        } catch {
            return false
        }
    }

    static func ensureASSFile(fromXML xmlURL: URL, to assURL: URL, title: String) -> URL? {
        if FileManager.default.fileExists(atPath: assURL.path) {
            return assURL
        }
        guard let data = try? Data(contentsOf: xmlURL) else { return nil }
        let items = DanmakuService.parseXML(data)
        guard !items.isEmpty else { return nil }
        let ass = DanmakuASSConverter.convert(items, title: title)
        do {
            try Data(ass.utf8).write(to: assURL, options: .atomic)
            return assURL
        } catch {
            return nil
        }
    }

    // MARK: - 字幕 JSON / SRT + 章节

    static func downloadMetaAndSubtitles(bvid: String,
                                         cid: Int,
                                         assetDir: URL,
                                         includeSubtitles: Bool,
                                         writeSRT: Bool) async -> (chapters: [OfflineChapter], subtitles: [OfflineSubtitleFile]) {
        let meta = await VideoMetaService.fetchMeta(bvid: bvid, cid: cid)
        let chapters = meta.chapters.map {
            OfflineChapter(id: $0.id, from: $0.from, to: $0.to, title: $0.title)
        }
        guard includeSubtitles, !meta.subtitles.isEmpty else {
            return (chapters, [])
        }
        var saved: [OfflineSubtitleFile] = []
        let encoder = JSONEncoder()
        for track in meta.subtitles {
            let cues = await VideoMetaService.fetchCues(from: track.url)
            guard !cues.isEmpty else { continue }
            let safeLan = DownloadFileNaming.sanitize(track.lan.isEmpty ? track.id : track.lan)
            let jsonName = "sub_\(safeLan).json"
            let jsonURL = assetDir.appendingPathComponent(jsonName)
            guard let jsonData = try? encoder.encode(cues),
                  (try? jsonData.write(to: jsonURL, options: .atomic)) != nil else {
                continue
            }
            var srtName: String?
            if writeSRT {
                let candidate = "sub_\(safeLan).srt"
                let srtURL = assetDir.appendingPathComponent(candidate)
                let srtText = SubtitleSRTConverter.convert(cues)
                if (try? Data(srtText.utf8).write(to: srtURL, options: .atomic)) != nil {
                    srtName = candidate
                }
            }
            saved.append(OfflineSubtitleFile(lan: track.lan,
                                             lanDoc: track.lanDoc,
                                             jsonFileName: jsonName,
                                             srtFileName: srtName))
        }
        return (chapters, saved)
    }

    static func ensureSRTFile(fromJSON jsonURL: URL, to srtURL: URL) -> URL? {
        if FileManager.default.fileExists(atPath: srtURL.path) {
            return srtURL
        }
        guard let data = try? Data(contentsOf: jsonURL),
              let cues = try? JSONDecoder().decode([VideoSubtitleCue].self, from: data),
              !cues.isEmpty else {
            return nil
        }
        let srt = SubtitleSRTConverter.convert(cues)
        do {
            try Data(srt.utf8).write(to: srtURL, options: .atomic)
            return srtURL
        } catch {
            return nil
        }
    }

    static func writeMeta(_ meta: OfflineAssetMeta, to url: URL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(meta) else { return }
        try? data.write(to: url, options: .atomic)
    }
}

// MARK: - 弹幕 → ASS 转换器（兼容 IINA / VLC / MPV / Infuse）

enum DanmakuASSConverter {
    static func convert(_ items: [DanmakuItem],
                        title: String,
                        width: Int = 1920,
                        height: Int = 1080,
                        fontName: String = "PingFang SC",
                        fontSize: Int = 46,
                        scrollDuration: Double = 10.0,
                        fixedDuration: Double = 4.5) -> String {
        var lines: [String] = []
        lines.reserveCapacity(items.count + 20)

        lines.append("[Script Info]")
        lines.append("Title: \(escapeHeader(title))")
        lines.append("ScriptType: v4.00+")
        lines.append("PlayResX: \(width)")
        lines.append("PlayResY: \(height)")
        lines.append("Aspect Ratio: \(width):\(height)")
        lines.append("Collisions: Normal")
        lines.append("WrapStyle: 2")
        lines.append("ScaledBorderAndShadow: yes")
        lines.append("")
        lines.append("[V4+ Styles]")
        lines.append("Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding")
        lines.append("Style: Default,\(fontName),\(fontSize),&H20FFFFFF,&H20FFFFFF,&H40000000,&H00000000,0,0,0,0,100,100,0,0,1,2,0,5,0,0,0,1")
        lines.append("")
        lines.append("[Events]")
        lines.append("Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text")

        let trackHeight = max(fontSize + 10, 48)
        let maxScrollTracks = max((height * 3 / 4) / trackHeight, 1)
        let maxFixedTracks = max((height * 2 / 3) / trackHeight, 1)

        var scrollEndTimes = Array(repeating: -100.0, count: maxScrollTracks)
        var topEndTimes = Array(repeating: -100.0, count: maxFixedTracks)
        var bottomEndTimes = Array(repeating: -100.0, count: maxFixedTracks)

        for item in items.sorted(by: { $0.time < $1.time }) {
            let clean = escapeText(item.text)
            guard !clean.isEmpty else { continue }
            let start = max(item.time, 0)
            let estWidth = Double(estimatedTextWidth(item.text, fontSize: fontSize))
            let colorTag = assColorTag(item.color)

            switch item.mode {
            case 5:
                // 顶部固定弹幕
                let track = pickTrack(&topEndTimes, start: start)
                let end = start + fixedDuration
                topEndTimes[track] = end
                let y = track * trackHeight + fontSize / 2 + 16
                lines.append("Dialogue: 1,\(formatTime(start)),\(formatTime(end)),Default,,0,0,0,,{\\an5\\pos(\(width / 2),\(y))\(colorTag)}\(clean)")
            case 4:
                // 底部固定弹幕
                let track = pickTrack(&bottomEndTimes, start: start)
                let end = start + fixedDuration
                bottomEndTimes[track] = end
                let y = height - (track * trackHeight + fontSize / 2 + 40)
                lines.append("Dialogue: 1,\(formatTime(start)),\(formatTime(end)),Default,,0,0,0,,{\\an5\\pos(\(width / 2),\(y))\(colorTag)}\(clean)")
            default:
                // 滚动弹幕（按宽字防追尾）
                let end = start + scrollDuration
                let track = pickTrack(&scrollEndTimes, start: start)
                let speed = (Double(width) + estWidth) / scrollDuration
                let blockUntil = start + estWidth / max(speed, 1) + 0.35
                scrollEndTimes[track] = max(scrollEndTimes[track], blockUntil)
                let y = track * trackHeight + fontSize / 2 + 16
                let xStart = width + Int(estWidth / 2) + 8
                let xEnd = -Int(estWidth / 2) - 8
                lines.append("Dialogue: 0,\(formatTime(start)),\(formatTime(end)),Default,,0,0,0,,{\\an5\\move(\(xStart),\(y),\(xEnd),\(y))\(colorTag)}\(clean)")
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func pickTrack(_ endTimes: inout [Double], start: Double) -> Int {
        if let free = endTimes.firstIndex(where: { $0 <= start }) {
            return free
        }
        // 全满时选最快释放的轨道，避免弹幕消失
        return endTimes.enumerated().min(by: { $0.element < $1.element })?.offset ?? 0
    }

    private static func estimatedTextWidth(_ text: String, fontSize: Int) -> Int {
        var units = 0.0
        for scalar in text.unicodeScalars {
            units += scalar.value > 127 ? 1.0 : 0.56
        }
        return max(Int(units * Double(fontSize)), fontSize)
    }

    private static func assColorTag(_ rgb: UInt32) -> String {
        guard rgb != 0xFFFFFF else { return "" }
        let r = (rgb >> 16) & 0xFF
        let g = (rgb >> 8) & 0xFF
        let b = rgb & 0xFF
        return String(format: "\\c&H%02X%02X%02X&", b, g, r)
    }

    private static func formatTime(_ seconds: Double) -> String {
        let clamped = seconds.isFinite ? min(max(seconds, 0), Double(Int.max / 1000)) : 0
        let totalCentiseconds = Int((clamped * 100).rounded())
        let cs = totalCentiseconds % 100
        let totalSeconds = totalCentiseconds / 100
        let s = totalSeconds % 60
        let m = (totalSeconds / 60) % 60
        let h = totalSeconds / 3600
        return String(format: "%d:%02d:%02d.%02d", h, m, s, cs)
    }

    private static func escapeHeader(_ text: String) -> String {
        text.replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
    }

    private static func escapeText(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "{", with: "｛")
            .replacingOccurrences(of: "}", with: "｝")
            .replacingOccurrences(of: "\\", with: "＼")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
    }
}

// MARK: - 字幕 → SRT 转换器

enum SubtitleSRTConverter {
    static func convert(_ cues: [VideoSubtitleCue]) -> String {
        var blocks: [String] = []
        blocks.reserveCapacity(cues.count)
        for (idx, cue) in cues.enumerated() {
            let line = "\(idx + 1)\n\(formatTime(cue.from)) --> \(formatTime(cue.to))\n\(cue.content)"
            blocks.append(line)
        }
        return blocks.joined(separator: "\n\n") + "\n"
    }

    private static func formatTime(_ seconds: Double) -> String {
        let clamped = seconds.isFinite ? min(max(seconds, 0), Double(Int.max / 1000)) : 0
        let totalMs = Int((clamped * 1000).rounded())
        let ms = totalMs % 1000
        let totalSeconds = totalMs / 1000
        let s = totalSeconds % 60
        let m = (totalSeconds / 60) % 60
        let h = totalSeconds / 3600
        return String(format: "%02d:%02d:%02d,%03d", h, m, s, ms)
    }
}
