import Foundation
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// 统一的行内表情模型（评论 `emote`、动态 `rich_text_nodes`、全局兜底表情包共用）。
struct InlineEmote: Hashable, Sendable {
    let text: String
    let url: URL
    /// `meta.size >= 2` / `emoji.size >= 2` 代表大表情贴纸（如热词、装扮、UP 主专属表情）。
    let isLarge: Bool
    /// 若接口下发了动图 URL（`gif_url` / `webp_url`），大贴纸可按需播放轻量多帧动画。
    var animatedURL: URL? = nil
}

/// B 站全局表情词典与行内缩略图缓存。
///
/// 1. 评论/动态响应解码时自动把所有出现过的表情（含 UP 主自定义、热词系列、装扮表情）
///    `register` 进来，后续纯文本的子回复、引用动态、简介里出现相同 `[表情]` 即可直接命中。
/// 2. 启动预热时拉取公开免登录表情包（小黄脸、tv_小电视、小电视、2233娘等），已登录用户同时合并
///    `/x/emote/user/panel/web?business=reply` 下发的个人面板，解决接口未携带 `emote` 字典时的显示缺失。
/// 3. 按「URL + 逻辑尺寸 + 屏幕倍率」缓存已缩放的 `PlatformImage`，确保 `Text(Image(...))`
///    首帧即清晰上屏、不失真不爆大。
final class BiliEmoteCatalog: @unchecked Sendable {
    static let shared = BiliEmoteCatalog()

    /// 公开免登录官方表情包 ID（4 为纯文字颜文字，跳过）。
    private static let publicPackageIDs = "1,2,3,5,6,7,8,9,10"

    private let lock = NSLock()
    private var emoteMap: [String: InlineEmote] = [:]
    private var hasStartedWarmUp = false
    private var hasLoadedPublic = false
    private var hasLoadedUserPanel = false
    private var loadTask: Task<Void, Never>?

    private let sizedImageCache: NSCache<NSString, PlatformImage> = {
        let cache = NSCache<NSString, PlatformImage>()
        cache.countLimit = 400
        cache.totalCostLimit = 24 * 1024 * 1024
        return cache
    }()

    private init() {}

    var isWarmLoaded: Bool {
        lock.withLock { hasLoadedPublic }
    }

    // MARK: - 注册与查询

    func register(_ emote: InlineEmote) {
        lock.withLock {
            emoteMap[emote.text] = emote
        }
    }

    func register(_ emotes: [String: InlineEmote]) {
        guard !emotes.isEmpty else { return }
        lock.withLock {
            for (key, value) in emotes {
                emoteMap[key] = value
                if value.text != key {
                    emoteMap[value.text] = value
                }
            }
        }
    }

    func register(nodes: [DynamicItem.ModuleDynamic.DynamicRichTextNode]?) {
        guard let nodes, !nodes.isEmpty else { return }
        var collected: [String: InlineEmote] = [:]
        DynamicItem.ModuleDynamic.collectInlineEmotes(from: nodes, into: &collected)
        register(collected)
    }

    /// 优先命中正文自带的 `local` 表情字典，未命中时回退全局词典。
    func lookup(_ token: String, local: [String: InlineEmote]) -> InlineEmote? {
        if let hit = local[token] {
            return hit
        }
        return lock.withLock { emoteMap[token] }
    }

    // MARK: - 预热加载

    func warmUp() {
        let shouldStart: Bool = lock.withLock {
            if hasStartedWarmUp { return false }
            hasStartedWarmUp = true
            return true
        }
        guard shouldStart else { return }
        Task(priority: .utility) { [weak self] in
            await self?.ensureLoaded()
        }
    }

    /// 确保公开表情词典已加载（并发调用自动单飞合并）；已登录时额外补充个人表情面板。
    func ensureLoaded() async {
        let loggedIn = !(APIClient.shared.cookies.sessdata?.isEmpty ?? true)
        let existingTask: Task<Void, Never>? = lock.withLock {
            if hasLoadedPublic && (!loggedIn || hasLoadedUserPanel) {
                return nil
            }
            if let loadTask {
                return loadTask
            }
            let task = Task<Void, Never>(priority: .utility) { [weak self] in
                await self?.fetchCatalog(includeUserPanel: loggedIn)
            }
            loadTask = task
            return task
        }
        if let existingTask {
            await existingTask.value
            lock.withLock {
                if loadTask == existingTask {
                    loadTask = nil
                }
            }
        }
    }

    private struct EmotePanelResponse: Decodable {
        let packages: [EmotePackage]?
    }

    private struct EmotePackage: Decodable {
        let emote: [CommentItem.Content.Emote]?
    }

    private func fetchCatalog(includeUserPanel: Bool) async {
        let needPublic = lock.withLock { !hasLoadedPublic }
        if needPublic {
            if let data: EmotePanelResponse = try? await APIClient.shared.get(
                "/x/emote/package",
                query: [
                    "business": "reply",
                    "ids": Self.publicPackageIDs,
                ]
            ) {
                ingest(data.packages)
                lock.withLock { hasLoadedPublic = true }
            }
        }

        if includeUserPanel {
            let needUser = lock.withLock { !hasLoadedUserPanel }
            if needUser {
                if let data: EmotePanelResponse = try? await APIClient.shared.get(
                    "/x/emote/user/panel/web",
                    query: ["business": "reply"]
                ) {
                    ingest(data.packages)
                    lock.withLock { hasLoadedUserPanel = true }
                }
            }
        }
    }

    private func ingest(_ packages: [EmotePackage]?) {
        guard let packages else { return }
        var batch: [String: InlineEmote] = [:]
        for package in packages {
            for item in package.emote ?? [] {
                guard let token = item.text?.trimmingCharacters(in: .whitespacesAndNewlines),
                      token.hasPrefix("["), token.hasSuffix("]"),
                      let rawURL = item.preferredURLString,
                      !rawURL.isEmpty,
                      let url = Formatters.https(rawURL) else {
                    continue
                }
                batch[token] = InlineEmote(
                    text: token,
                    url: url,
                    isLarge: (item.meta?.size ?? 1) >= 2,
                    animatedURL: item.preferredAnimatedURL
                )
            }
        }
        register(batch)
    }

    // MARK: - 行内缩略图渲染与缓存

    /// 目标高度（逻辑 pt）：常规小表情紧贴字高略大，2× 大贴纸按比例放大但限制上限避免撑爆行距。
    static func targetHeight(for emote: InlineEmote, fontPointSize: CGFloat) -> CGFloat {
        if emote.isLarge {
            return min(max((fontPointSize * 2.35).rounded(), 32), 42)
        }
        return min(max((fontPointSize * 1.28).rounded(), 16), 24)
    }

    private static func cacheKey(url: URL, height: CGFloat, scale: CGFloat) -> NSString {
        "\(url.absoluteString)|\(Int(height))|\(Int((scale * 10).rounded()))" as NSString
    }

    /// 同步取已按目标尺寸缩放好的行内表情图；若底层图片已在 `BiliImages` 内存缓存中，现场缩放后缓存并返回。
    func cachedInlineImage(for emote: InlineEmote,
                           fontPointSize: CGFloat,
                           displayScale: CGFloat) -> PlatformImage? {
        let height = Self.targetHeight(for: emote, fontPointSize: fontPointSize)
        let scale = max(displayScale, 2)
        let key = Self.cacheKey(url: emote.url, height: height, scale: scale)
        if let hit = sizedImageCache.object(forKey: key) {
            return hit
        }
        if let raw = BiliImages.cachedImage(for: emote.url) {
            let scaled = Self.resize(raw, targetHeight: height, scale: scale)
            sizedImageCache.setObject(scaled, forKey: key, cost: Self.imageCost(scaled, scale: scale))
            return scaled
        }
        return nil
    }

    /// 异步加载并按行内尺寸清晰缩放表情图。
    func loadInlineImage(for emote: InlineEmote,
                         fontPointSize: CGFloat,
                         displayScale: CGFloat) async -> PlatformImage? {
        if let hit = cachedInlineImage(for: emote, fontPointSize: fontPointSize, displayScale: displayScale) {
            return hit
        }
        let maxPx = emote.isLarge ? 256 : 128
        guard let raw = await BiliImages.loadImage(url: emote.url, maxPixelSize: maxPx) else {
            return nil
        }
        let height = Self.targetHeight(for: emote, fontPointSize: fontPointSize)
        let scale = max(displayScale, 2)
        let key = Self.cacheKey(url: emote.url, height: height, scale: scale)
        let scaled = Self.resize(raw, targetHeight: height, scale: scale)
        sizedImageCache.setObject(scaled, forKey: key, cost: Self.imageCost(scaled, scale: scale))
        return scaled
    }

    private static func targetSize(for sourceSize: CGSize, targetHeight: CGFloat) -> CGSize {
        guard sourceSize.width > 0, sourceSize.height > 0 else {
            return CGSize(width: targetHeight, height: targetHeight)
        }
        let aspect = sourceSize.width / sourceSize.height
        let width = min(max(targetHeight * aspect, targetHeight * 0.5), targetHeight * 1.8)
        return CGSize(width: width, height: targetHeight)
    }

    private static func imageCost(_ image: PlatformImage, scale: CGFloat) -> Int {
        Int(ceil(image.size.width * scale) * ceil(image.size.height * scale)) * 4
    }

    private static func resize(_ image: PlatformImage, targetHeight: CGFloat, scale: CGFloat) -> PlatformImage {
        let size = targetSize(for: image.size, targetHeight: targetHeight)
        #if os(iOS)
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        #elseif os(macOS)
        let pixelW = max(1, Int(ceil(size.width * scale)))
        let pixelH = max(1, Int(ceil(size.height * scale)))
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelW,
            pixelsHigh: pixelH,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            return image
        }
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current?.imageInterpolation = .high
        image.draw(in: NSRect(origin: .zero, size: size),
                   from: .zero,
                   operation: .copy,
                   fraction: 1.0)
        NSGraphicsContext.restoreGraphicsState()
        let out = NSImage(size: size)
        out.addRepresentation(rep)
        return out
        #endif
    }
}
