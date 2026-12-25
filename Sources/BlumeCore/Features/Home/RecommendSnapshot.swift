import Foundation

/// 推荐流会话快照（冷启动秒开 + 切后台被系统回收后原地恢复浏览进度）。
///
/// - **6 小时内**：视为同一轮浏览会话，恢复已加载的全部卡片（最多 120 条）、页码、
///   去重队列与滚动位置，不再用新一批数据静默覆盖；用户随时可下拉/点击刷新换新。
/// - **超过 6 小时且未满 7 天**：先秒出快照占位并归零滚动位置，同时静默拉取最新推荐。
/// - **超过 7 天**：忽略旧快照，正常首屏加载。
enum RecommendSnapshot {
    struct Value {
        let items: [RecommendItem]
        let brush: Int
        let page: Int
        let appIdx: Int
        let shownAids: [Int]
        let sourceRaw: String
        let savedAt: Date

        /// 6 小时内重新打开视为延续上次浏览进度，不自动覆盖列表。
        var isFreshForResume: Bool {
            Date().timeIntervalSince(savedAt) < RecommendSnapshot.resumeMaxAge
        }
    }

    private static let maxAge: TimeInterval = 7 * 24 * 3600
    private static let resumeMaxAge: TimeInterval = 6 * 3600
    /// 保存足够多的已加载卡片，保障深刷后杀进程重开也能精确回到原位置。
    private static let maxItems = 120
    /// 启动首帧只读取一次磁盘到内存，避免 `HomeView.body` 重算时重复读盘。
    private static let initialLock = NSLock()
    private static var initialLoaded = false
    private static var initialCached: Value?

    /// 供 `RecommendView.init()` 首帧同步读取（进程内仅读盘一次）。
    static func loadInitialOnce() -> Value? {
        initialLock.lock()
        if initialLoaded {
            let value = initialCached
            initialLock.unlock()
            return value
        }
        initialLock.unlock()
        let loaded = load()
        initialLock.lock()
        if !initialLoaded {
            initialLoaded = true
            initialCached = loaded
        }
        let value = initialCached
        initialLock.unlock()
        return value
    }

    static func load() -> Value? {
        guard let url = fileURL, let data = try? Data(contentsOf: url),
              let stored = try? JSONDecoder().decode(Stored.self, from: data),
              Date().timeIntervalSince(stored.savedAt) < maxAge else { return nil }
        let items = stored.items.filter { !$0.bvid.isEmpty }
        guard !items.isEmpty else { return nil }
        return Value(
            items: items,
            brush: max(1, stored.brush),
            page: max(1, stored.page ?? stored.brush),
            appIdx: max(0, stored.appIdx ?? 0),
            shownAids: stored.shownAids ?? items.map(\.id).filter { $0 > 0 },
            sourceRaw: stored.sourceRaw ?? RecommendSource.web.rawValue,
            savedAt: stored.savedAt
        )
    }

    /// 异步落盘：不占首屏主线程，失败也不影响任何功能。
    static func save(_ items: [RecommendItem],
                     brush: Int,
                     page: Int? = nil,
                     appIdx: Int = 0,
                     shownAids: [Int] = [],
                     sourceRaw: String = RecommendSource.web.rawValue) {
        let payload = Array(items.prefix(maxItems))
        guard !payload.isEmpty, let url = fileURL else { return }
        let safeBrush = max(1, brush)
        let stored = Stored(
            items: payload,
            brush: safeBrush,
            page: max(1, page ?? safeBrush),
            appIdx: max(0, appIdx),
            shownAids: Array(shownAids.suffix(maxItems)),
            sourceRaw: sourceRaw,
            savedAt: Date()
        )
        queue.async {
            guard let data = try? JSONEncoder().encode(stored) else { return }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true)
            try? data.write(to: url, options: [.atomic])
        }
    }

    /// 登出时清理缓存的推荐快照，避免下一个账号看到旧推荐流。
    static func clear() {
        initialLock.lock()
        initialLoaded = true
        initialCached = nil
        initialLock.unlock()
        guard let url = fileURL else { return }
        queue.async {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private struct Stored: Codable {
        let items: [RecommendItem]
        let brush: Int
        let page: Int?
        let appIdx: Int?
        let shownAids: [Int]?
        let sourceRaw: String?
        let savedAt: Date
    }

    private static var fileURL: URL? {
        guard let base = FileManager.default.urls(for: .cachesDirectory,
                                                  in: .userDomainMask).first else { return nil }
        let bundle = Bundle.main.bundleIdentifier ?? "Blume"
        return base.appendingPathComponent(bundle, isDirectory: true)
            .appendingPathComponent("recommend-first-page.json")
    }

    private static let queue = DispatchQueue(
        label: "com.mora.Blume.recommend-snapshot",
        qos: .utility
    )
}
