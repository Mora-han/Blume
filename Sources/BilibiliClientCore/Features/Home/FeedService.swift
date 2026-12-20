import Foundation

struct FeedService {
    /// 推荐流请求。
    ///
    /// 实测 `/x/web-interface/wbi/index/top/feed/rcmd` 仅递增 `brush` 时若 `fresh_idx` 固定为 1，
    /// 服务端会原样返回同一批 24 条视频；只有同步递增 `fresh_idx` / `fresh_idx_1h`（与 `brush`），
    /// 每次刷新与翻页才会真正返回全新推荐内容。
    func recommend(page: Int = 1, pageSize: Int = 24, brush: Int = 1) async throws -> [RecommendItem] {
        struct Payload: Decodable {
            let item: [Lossy<RecommendItem>]
        }

        let payload: Payload = try await APIClient.shared.get(
            "/x/web-interface/wbi/index/top/feed/rcmd",
            query: [
                "ps": "\(pageSize)",
                "fresh_idx": "\(page)",
                "fresh_idx_1h": "\(page)",
                "fresh_type": "4",
                "brush": "\(brush)",
                "feed_version": "V8",
                "homepage_ver": "1",
                "web_location": "1430650",
                "y_num": "5",
            ],
            wbi: true
        )
        return payload.item.compactMap(\.value).filter { !$0.bvid.isEmpty }
    }
}
