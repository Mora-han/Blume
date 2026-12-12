import Foundation

struct FeedService {
    /// 推荐流首屏。
    ///
    /// `brush` 是 B 站的「刷新批次」号：**同一个 brush 值请求多少次都返回同一批内容**。
    /// 原先下拉刷新也传 `brush=1`，于是接口老老实实把首屏原样再给一遍——用户看到
    /// 刷新动画转完、列表一个字都没变，这就是「下拉能看到动画但内容没刷新」的根因。
    ///
    /// 现在 `brush` 由调用方给出并逐次递增：首屏用 1，每次下拉刷新 +1，接口就会
    /// 真的给一批新推荐。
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
