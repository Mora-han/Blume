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

/// 富文本正文：缓存解析 + 站内 BV 号与时间戳拦截跳转。
struct RichText: View {
    let text: String
    var font: Font = .callout
    var lineSpacing: CGFloat?
    var selectable = true

    @Environment(\.biliSeekTimestamp) private var seekTimestamp

    var body: some View {
        Text(BilibiliTextParser().attributedString(for: text))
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
