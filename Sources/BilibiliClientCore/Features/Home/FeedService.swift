import Foundation

struct FeedService {
    /// 进程内稳定的匿名/会话标识（官方 web 端 `uniq_id`），用于推荐去重上下文。
    private static let sessionUniqId: String = {
        String(Int64.random(in: 100_000_000_000...999_999_999_999))
    }()

    /// 推荐流请求（完整对齐 B 站网页端刷新协议）。
    ///
    /// 关键参数：
    /// - `fresh_idx` / `fresh_idx_1h` 与 `brush` 必须同步递增；
    /// - `last_showlist`（格式 `av_<aid>,av_<aid>,...`）告知服务端最近已展示过的视频，
    ///   是登录态下「每次下拉刷新必出全新内容、不重复推送」的核心去重字段；
    /// - `fresh_type`：默认 `4`（下拉刷新），服务端返回与上次高度重合时可切 `3` 强制换池。
    func recommend(page: Int = 1,
                   pageSize: Int = 24,
                   brush: Int = 1,
                   freshType: Int = 4,
                   lastShownAids: [Int] = []) async throws -> [RecommendItem] {
        struct Payload: Decodable {
            let item: [Lossy<RecommendItem>]
        }

        var query: [String: String] = [
            "ps": "\(pageSize)",
            "fresh_idx": "\(page)",
            "fresh_idx_1h": "\(page)",
            "fresh_type": "\(freshType)",
            "brush": "\(brush)",
            "feed_version": "V8",
            "homepage_ver": "1",
            "web_location": "1430650",
            "y_num": "5",
            "last_y_num": "5",
            "uniq_id": Self.sessionUniqId,
        ]
        if !lastShownAids.isEmpty {
            query["last_showlist"] = lastShownAids.suffix(40).map { "av_\($0)" }.joined(separator: ",")
        }

        let payload: Payload = try await APIClient.shared.get(
            "/x/web-interface/wbi/index/top/feed/rcmd",
            query: query,
            wbi: true
        )
        let list = payload.item.compactMap(\.value).filter { !$0.bvid.isEmpty }
        AppLog.network.info("推荐流拉取完成", metadata: [
            "freshIdx": "\(page)",
            "brush": "\(brush)",
            "type": "\(freshType)",
            "shown": "\(min(lastShownAids.count, 40))",
            "count": "\(list.count)",
            "first": "\(list.first?.bvid ?? "-")",
        ])
        return list
    }
}
