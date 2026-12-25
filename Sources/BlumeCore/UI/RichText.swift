import SwiftUI

/// 环境回调：点击评论/简介中的时间戳（如 `02:30` / `1:05:20`）时触发站内空降跳转。
private struct BiliSeekTimestampKey: EnvironmentKey {
    static let defaultValue: ((Double) -> Void)? = nil
}

extension EnvironmentValues {
    var biliSeekTimestamp: ((Double) -> Void)? {
        get { self[BiliSeekTimestampKey.self] }
        set { self[BiliSeekTimestampKey.self] = newValue }
    }
}

/// B 站正文解析器：把正文里的**链接 / BV 号 / 时间戳（mm:ss）/ @提及 / #话题#** 识别出来并缓存。
///
/// 解析结果按原文存入 `NSCache`，滚动评论区与动态流时零重复正则计算，保障 120Hz 满帧。
struct BilibiliTextParser {
    var linkColor: Color = .accentColor
    var mentionColor: Color = .accentColor
    var topicColor: Color = .accentColor

    /// 依次匹配：
    /// 1: 链接 / BV 号
    /// 2: @提及
    /// 3: #话题#
    /// 4: 时间戳（例如 02:30、1:05:20、02：30）
    private static let pattern =
        #"(https?://[^\s，。！？；：、）】》」”’"']+|www\.[^\s，。！？；：、）】》」”’"']+|(?<![0-9A-Za-z])BV[0-9A-Za-z]{10}(?![0-9A-Za-z]))|(@[^\s@#，。！？；：、）】]+)|(#(?:[^#\s][^#\n]{0,38})#)|((?<![0-9A-Za-z:])(?:\d{1,2}[:：])?\d{1,2}[:：]\d{2}(?![0-9A-Za-z:]))"#

    private static let regex = try? NSRegularExpression(pattern: pattern)

    private final class CachedEntry {
        let value: AttributedString
        init(_ value: AttributedString) { self.value = value }
    }

    private static let cache: NSCache<NSString, CachedEntry> = {
        let cache = NSCache<NSString, CachedEntry>()
        cache.countLimit = 800
        return cache
    }()

    func attributedString(for input: String) -> AttributedString {
        guard !input.isEmpty else { return AttributedString() }
        let key = input as NSString
        if let hit = Self.cache.object(forKey: key) {
            return hit.value
        }
        let parsed = parse(input)
        Self.cache.setObject(CachedEntry(parsed), forKey: key)
        return parsed
    }

    private func parse(_ input: String) -> AttributedString {
        guard let regex = Self.regex else {
            return AttributedString(input)
        }
        let source = input as NSString
        var result = AttributedString()
        var cursor = 0

        for match in regex.matches(in: input, range: NSRange(location: 0, length: source.length)) {
            if match.range.location > cursor {
                result += AttributedString(source.substring(with: NSRange(location: cursor,
                                                                        length: match.range.location - cursor)))
            }
            let token = source.substring(with: match.range)
            var piece = AttributedString(token)
            if match.range(at: 2).location != NSNotFound {
                piece.foregroundColor = mentionColor
            } else if match.range(at: 3).location != NSNotFound {
                piece.foregroundColor = topicColor
            } else if match.range(at: 4).location != NSNotFound {
                if let seconds = Self.parseTimestampSeconds(token) {
                    piece.foregroundColor = linkColor
                    piece.link = URL(string: "bili-time://\(seconds)")
                }
            } else {
                piece.foregroundColor = linkColor
                piece.underlineStyle = .single
                piece.link = Self.link(for: token)
            }
            result += piece
            cursor = match.range.location + match.range.length
        }

        if cursor < source.length {
            result += AttributedString(source.substring(from: cursor))
        }
        return result
    }

    private static func link(for token: String) -> URL? {
        if token.hasPrefix("BV") {
            return URL(string: "bili-video://\(token)")
        }
        return URL(string: token.hasPrefix("www.") ? "https://\(token)" : token)
    }

    private static func parseTimestampSeconds(_ token: String) -> Int? {
        let normalized = token.replacingOccurrences(of: "：", with: ":")
        let parts = normalized.split(separator: ":").compactMap { Int($0) }
        guard parts.count == 2 || parts.count == 3 else { return nil }
        if parts.count == 2 {
            let (m, s) = (parts[0], parts[1])
            guard m >= 0, m < 600, s >= 0, s < 60 else { return nil }
            return m * 60 + s
        } else {
            let (h, m, s) = (parts[0], parts[1], parts[2])
            guard h >= 0, h < 24, m >= 0, m < 60, s >= 0, s < 60 else { return nil }
            return h * 3600 + m * 60 + s
        }
    }
}

/// 富文本正文：缓存解析 + 行内表情包图文混排 + 站内 BV 号与时间戳拦截跳转。
///
/// 表情解析优先级：
/// 1. 当前消息携带的 `emotes`（评论 `emote` / 动态 `rich_text_nodes`）；
/// 2. `BiliEmoteCatalog.shared` 全局词典（官方公开表情包 + 登录个人面板 + 已见过的所有自定义表情）。
/// 未命中或尚未下载完成时先回退展示 `[表情名]` 原文，下载完成后整批切换为清晰的 Retina 行内图片。
struct RichText: View {
    let text: String
    var font: Font = .callout
    var lineSpacing: CGFloat?
    var selectable = true
    var emotes: [String: InlineEmote] = [:]

    @Environment(\.biliSeekTimestamp) private var seekTimestamp
    @Environment(\.displayScale) private var displayScale

    @State private var loadedEmotes: [URL: PlatformImage] = [:]
    @State private var catalogRevision = 0

    private static let emoteRegex = try? NSRegularExpression(pattern: #"\[[^\[\]\n\r]{1,28}\]"#)

    /// 提取正文中**未**实际出现的表情条目，供调用方决定是否还要兜底展示表情条（避免重复）。
    static func unmatchedEmotes(in text: String, emotes: [String: InlineEmote]) -> [InlineEmote] {
        guard !emotes.isEmpty else { return [] }
        var seen = Set<URL>()
        return emotes.values
            .filter { !text.contains($0.text) && seen.insert($0.url).inserted }
            .sorted { $0.text < $1.text }
    }

    private enum Segment {
        case text(String)
        case emote(token: String, resolved: InlineEmote?)
    }

    private var fontPointSize: CGFloat {
        switch font {
        case .largeTitle: return 34
        case .title: return 28
        case .title2: return 22
        case .title3: return 20
        case .headline: return 17
        case .body: return 17
        case .callout: return 16
        case .subheadline: return 15
        case .footnote: return 13
        case .caption: return 12
        case .caption2: return 11
        default: return 16
        }
    }

    private var parsedContent: (segments: [Segment], missing: [InlineEmote], hasUnresolvedToken: Bool) {
        _ = catalogRevision
        guard text.contains("["), let regex = Self.emoteRegex else {
            return ([.text(text)], [], false)
        }
        let source = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: source.length))
        guard !matches.isEmpty else {
            return ([.text(text)], [], false)
        }

        let catalog = BiliEmoteCatalog.shared
        var segments: [Segment] = []
        var missing: [InlineEmote] = []
        var seenMissing = Set<URL>()
        var hasUnresolvedToken = false
        var cursor = 0

        for match in matches {
            if match.range.location > cursor {
                segments.append(.text(source.substring(with: NSRange(location: cursor,
                                                                     length: match.range.location - cursor))))
            }
            let token = source.substring(with: match.range)
            if let resolved = catalog.lookup(token, local: emotes) {
                segments.append(.emote(token: token, resolved: resolved))
                if loadedEmotes[resolved.url] == nil &&
                    catalog.cachedInlineImage(for: resolved,
                                              fontPointSize: fontPointSize,
                                              displayScale: displayScale) == nil &&
                    seenMissing.insert(resolved.url).inserted {
                    missing.append(resolved)
                }
            } else {
                hasUnresolvedToken = true
                segments.append(.emote(token: token, resolved: nil))
            }
            cursor = match.range.location + match.range.length
        }

        if cursor < source.length {
            segments.append(.text(source.substring(from: cursor)))
        }
        return (segments, missing, hasUnresolvedToken)
    }

    var body: some View {
        let parsed = parsedContent
        let needsCatalog = parsed.hasUnresolvedToken && !BiliEmoteCatalog.shared.isWarmLoaded
        let taskKey = buildTaskKey(missing: parsed.missing, needsCatalog: needsCatalog)

        buildText(segments: parsed.segments)
            .font(font)
            .lineSpacing(lineSpacing ?? 0)
            .fixedSize(horizontal: false, vertical: true)
            .modifier(RichTextSelection(selectable: selectable))
            .environment(\.openURL, OpenURLAction { url in
                if url.scheme == "bili-time" {
                    if let host = url.host, let seconds = Double(host), let seekTimestamp {
                        seekTimestamp(seconds)
                    }
                    // 即使当前页面没有播放器（如动态/评论页），也拦截自定义 scheme 避免弹出系统「无可用应用」报错
                    return .handled
                }
                if url.scheme == "bili-video", let bvid = url.host, !bvid.isEmpty {
                    AppRouter.shared.openVideo(bvid)
                    return .handled
                }
                if let host = url.host?.lowercased(), host.hasSuffix("bilibili.com"),
                   AppRouter.shared.handleIncomingURL(url) {
                    return .handled
                }
                return .systemAction
            })
            .task(id: taskKey) {
                guard !taskKey.isEmpty else { return }
                if needsCatalog {
                    await BiliEmoteCatalog.shared.ensureLoaded()
                    guard !Task.isCancelled else { return }
                    catalogRevision &+= 1
                    // 交由下一轮由更新后的 taskKey 触发实际下载，避免改 catalogRevision 当场取消自己
                    return
                }
                let toFetch = parsed.missing
                guard !toFetch.isEmpty else { return }
                let targetFontSize = fontPointSize
                let scale = displayScale
                var fetched: [URL: PlatformImage] = [:]
                await withTaskGroup(of: (URL, PlatformImage?).self) { group in
                    for emote in toFetch {
                        group.addTask {
                            let img = await BiliEmoteCatalog.shared.loadInlineImage(
                                for: emote,
                                fontPointSize: targetFontSize,
                                displayScale: scale
                            )
                            return (emote.url, img)
                        }
                    }
                    for await (url, img) in group {
                        if let img {
                            fetched[url] = img
                        }
                    }
                }
                guard !Task.isCancelled, !fetched.isEmpty else { return }
                loadedEmotes.merge(fetched) { _, new in new }
            }
    }

    private func buildTaskKey(missing: [InlineEmote], needsCatalog: Bool) -> String {
        if missing.isEmpty && !needsCatalog { return "" }
        var key = needsCatalog ? "cat|" : ""
        key += missing.map(\.url.absoluteString).joined(separator: "|")
        return key
    }

    private func buildText(segments: [Segment]) -> Text {
        let parser = BilibiliTextParser()
        if segments.count == 1, case .text(let only) = segments[0] {
            return Text(parser.attributedString(for: only))
        }

        let catalog = BiliEmoteCatalog.shared
        let ptSize = fontPointSize
        let scale = displayScale

        var combined = Text(verbatim: "")
        for segment in segments {
            switch segment {
            case .text(let str):
                combined = Text("\(combined)\(Text(parser.attributedString(for: str)))")
            case .emote(let token, let resolved):
                guard let resolved else {
                    combined = Text("\(combined)\(Text(verbatim: token))")
                    continue
                }
                if let img = loadedEmotes[resolved.url]
                    ?? catalog.cachedInlineImage(for: resolved,
                                                 fontPointSize: ptSize,
                                                 displayScale: scale) {
                    let imageHeight = img.size.height > 0
                        ? img.size.height
                        : BiliEmoteCatalog.targetHeight(for: resolved, fontPointSize: ptSize)
                    let baselineOffset = resolved.isLarge
                        ? -(imageHeight * 0.2)
                        : (ptSize * 0.72 - imageHeight) / 2
                    let inlineText = Text(platformImage(img))
                        .baselineOffset(baselineOffset)
                        .accessibilityLabel(resolved.text)
                    combined = Text("\(combined)\(inlineText)")
                } else {
                    combined = Text("\(combined)\(Text(verbatim: token))")
                }
            }
        }
        return combined
    }

    private func platformImage(_ image: PlatformImage) -> Image {
        #if os(iOS)
        Image(uiImage: image)
        #elseif os(macOS)
        Image(nsImage: image)
        #endif
    }
}

private struct RichTextSelection: ViewModifier {
    let selectable: Bool

    func body(content: Content) -> some View {
        if selectable {
            content.textSelection(.enabled)
        } else {
            content.textSelection(.disabled)
        }
    }
}
