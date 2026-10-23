import SwiftUI

/// B 站正文解析器：把正文里的**链接 / BV 号 / @提及 / #话题#** 识别出来并套上样式。
///
/// 输出 `AttributedString`，交给系统 `Text` 渲染：
/// - 链接与 BV 号挂 `.link`（点击走系统 `openURL`，与 Textual 时期一致）；
/// - @ 与 # 用强调色标出，其余原样保留；
/// - 不做 Markdown 解析——B 站正文不是 Markdown，走 Markdown 会把 `*`、`_` 这类字符吃掉。
///
/// 为什么不再用 Textual（它自己要求 iOS 18+）：本项目只用到「链接 / 强调色 / 可选中」
/// 三件事，系统 `Text` + `AttributedString` 全都能表达。换掉之后共享层就能编译到
/// iOS 15，观感与交互保持一致。
struct BilibiliTextParser {
    var linkColor: Color = .accentColor
    var mentionColor: Color = .accentColor
    var topicColor: Color = .accentColor

    /// 依次匹配：链接/BV 号、@提及、#话题#
    private static let pattern = #"(https?://[^\s]+|www\.[^\s]+|BV[0-9A-Za-z]{10})|(@[^\s@#，。！？；：、）】]+)|(#(?:[^#\s][^#\n]{0,38})#)"#

    func attributedString(for input: String) -> AttributedString {
        guard let regex = try? NSRegularExpression(pattern: Self.pattern) else {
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
            return URL(string: "https://www.bilibili.com/video/\(token)")
        }
        return URL(string: token.hasPrefix("www.") ? "https://\(token)" : token)
    }
}

/// 富文本正文。
///
/// 相比裸 `Text(text)`：链接可点、@/# 有样式、文本可选中；多行与 `lineLimit` 行为与
/// `Text` 逐项一致——底层就是 `Text`，所以父视图给的排版约束（`fixedSize`、
/// `lineLimit`、`foregroundStyle`）原样生效，调用点不用改。
///
/// **必须自带 `.fixedSize(horizontal: false, vertical: true)`**：
/// 带 `.link` / `textSelection` 的 `Text` 在滚动容器里会按「只排一行」测量自身高度
/// （横向仍是正确宽度，纵向却只报一行），于是长评论/长简介被压成一行并以省略号结尾
/// ——用户看到的就是「评论只显示一行，后面都是 …」。这条修饰把纵向改成按真实换行后的
/// 高度自撑，横向仍服从父级宽度，与 `DynamicDetailView` 里的裸 `Text` 写法一致。
/// 已有的 `lineLimit(n)` 调用点不受影响：先截到 n 行、再按实际行数撑高。
struct RichText: View {
    let text: String
    var font: Font = .callout
    var lineSpacing: CGFloat?
    var selectable = true

    var body: some View {
        Text(BilibiliTextParser().attributedString(for: text))
            .font(font)
            .lineSpacing(lineSpacing ?? 0)
            .fixedSize(horizontal: false, vertical: true)
            .modifier(RichTextSelection(selectable: selectable))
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
