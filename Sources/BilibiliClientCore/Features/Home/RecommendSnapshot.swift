import Foundation

/// 推荐流首屏快照（冷启动加速）。
///
/// 为什么要有它：iOS 的开屏遮罩一直盖到「推荐第一页回来」为止，于是每次冷启动都要
/// 等 WBI 取钥 + 接口往返，网络稍慢就停在开屏上一秒多。把上一轮成功拿到的第一页
/// 落到缓存里，下次启动**先渲染这份内容并收起遮罩**，同时照常静默请求新一页替换：
/// 开屏时间从「一次网络往返」降到「读一个几十 KB 的文件」。
///
/// 只缓存第一页：翻页内容跟着浏览进度走，收益低、失效快；快照超过 7 天不再使用。
enum RecommendSnapshot {
    struct Value {
        let items: [RecommendItem]
        let brush: Int
    }

    private static let maxAge: TimeInterval = 7 * 24 * 3600
    /// 只留一屏多一点，文件大小稳定在几十 KB。
    private static let maxItems = 24

    /// 同步读取，只用在首屏视图初始化时：文件小，读取 + 解码在 1~3ms 量级。
    static func load() -> Value? {
        guard let url = fileURL, let data = try? Data(contentsOf: url),
              let stored = try? JSONDecoder().decode(Stored.self, from: data),
              Date().timeIntervalSince(stored.savedAt) < maxAge else { return nil }
        let items = stored.items.filter { !$0.bvid.isEmpty }
        guard !items.isEmpty else { return nil }
        return Value(items: items, brush: max(1, stored.brush))
    }

    /// 异步落盘：不占首屏主线程，失败也不影响任何功能。
    static func save(_ items: [RecommendItem], brush: Int) {
        let payload = Array(items.prefix(maxItems))
        guard !payload.isEmpty, let url = fileURL else { return }
        let stored = Stored(items: payload, brush: max(1, brush), savedAt: Date())
        queue.async {
            guard let data = try? JSONEncoder().encode(stored) else { return }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true)
            try? data.write(to: url, options: [.atomic])
        }
    }

    /// 登出时清理缓存的首屏快照，避免下一个账号看到旧推荐流。
    static func clear() {
        guard let url = fileURL else { return }
        queue.async {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private struct Stored: Codable {
        let items: [RecommendItem]
        let brush: Int
        let savedAt: Date
    }

    private static var fileURL: URL? {
        guard let base = FileManager.default.urls(for: .cachesDirectory,
                                                  in: .userDomainMask).first else { return nil }
        let bundle = Bundle.main.bundleIdentifier ?? "BilibiliClient"
        return base.appendingPathComponent(bundle, isDirectory: true)
            .appendingPathComponent("recommend-first-page.json")
    }

    private static let queue = DispatchQueue(
        label: "com.codex.bilibili-client.recommend-snapshot",
        qos: .utility
    )
}
