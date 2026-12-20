import Foundation

struct HomeService {
    /// 当前热门视频
    func popular(page: Int = 1, pageSize: Int = 20) async throws -> PopularData {
        try await APIClient.shared.get("/x/web-interface/popular", query: [
            "pn": "\(page)",
            "ps": "\(pageSize)",
        ])
    }

    /// 全站排行榜（rid=0 仍由 B 站持续更新；其余旧分区 rid 已于 2025 年 4 月停更）。
    func ranking(rid: Int = 0, type: String = "all") async throws -> RankingData {
        try await APIClient.shared.get("/x/web-interface/ranking/v2", query: [
            "rid": "\(rid)",
            "type": type,
        ])
    }

    /// 统一分区视频拉取：
    /// - 全部 17 个主分区走 `/x/web-interface/newlist_rank` 聚合子分区按时间窗口（默认近 3 天，
    ///   番剧/纪录片保底 7 天）实时排序，彻底杜绝旧 `ranking/v2` 停更及 `region/feed/rcmd` 混入旧视频；
    /// - `rid == 0` 走全站 `ranking/v2`（仍在实时更新）。
    func partitionVideos(rid: Int,
                         days: Int = 3,
                         page: Int = 1,
                         pageSize: Int = 20) async throws -> (list: [PopularVideo], hasMore: Bool) {
        if let subIDs = BiliZones.hotRankSubCategoryIDs(for: rid) {
            let effectiveDays = max(days, BiliZones.minimumRankWindowDays(for: rid))
            let (timeFrom, timeTo) = Self.recentDateWindow(days: effectiveDays)
            let perSubSize = max(pageSize / subIDs.count + 4, 10)
            let results = await withTaskGroup(of: [NewlistRankItem].self) { group in
                for cateID in subIDs {
                    group.addTask {
                        let resp: NewlistRankData? = try? await APIClient.shared.get(
                            "/x/web-interface/newlist_rank",
                            query: [
                                "main_ver": "v3",
                                "search_type": "video",
                                "view_type": "hot_rank",
                                "copy_right": "-1",
                                "order": "click",
                                "cate_id": "\(cateID)",
                                "page": "\(max(page, 1))",
                                "pagesize": "\(perSubSize)",
                                "time_from": timeFrom,
                                "time_to": timeTo,
                            ]
                        )
                        return resp?.result ?? []
                    }
                }
                var merged: [NewlistRankItem] = []
                for await batch in group {
                    merged.append(contentsOf: batch)
                }
                return merged
            }
            var seen = Set<String>()
            let videos = results
                .sorted { $0.playCount > $1.playCount }
                .compactMap { item -> PopularVideo? in
                    guard let bvid = item.bvid, !bvid.isEmpty, seen.insert(bvid).inserted else { return nil }
                    return item.toPopularVideo()
                }
            return (videos, videos.count >= 6)
        }

        let data = try await ranking(rid: rid, type: "all")
        return (data.list, false)
    }

    private static let ymdFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
        formatter.dateFormat = "yyyyMMdd"
        return formatter
    }()

    private static func recentDateWindow(days: Int) -> (from: String, to: String) {
        let now = Date()
        let start = Calendar(identifier: .gregorian).date(byAdding: .day, value: -days, to: now) ?? now
        return (ymdFormatter.string(from: start), ymdFormatter.string(from: now))
    }
}

// MARK: - 子分区热门榜 DTO

private struct NewlistRankData: Decodable {
    let result: [NewlistRankItem]?
}

private struct NewlistRankItem: Decodable {
    let id: Int?
    let bvid: String?
    let title: String?
    let pic: String?
    let duration: Int?
    let author: String?
    let mid: Int?
    let play: String?
    let videoReview: Int?
    let rankScore: Int?
    let favorites: Int?
    let review: Int?
    let senddate: Int?

    var playCount: Int {
        if let play, let parsed = Int(play) { return parsed }
        return rankScore ?? 0
    }

    func toPopularVideo() -> PopularVideo? {
        guard let bvid, !bvid.isEmpty else { return nil }
        return PopularVideo(
            aid: id,
            bvid: bvid,
            cid: nil,
            title: title,
            pic: pic,
            duration: duration,
            pubdate: senddate,
            owner: Owner(mid: mid ?? 0, name: author ?? "未知UP主", face: nil),
            stat: Stat(view: playCount,
                       danmaku: videoReview ?? 0,
                       like: 0,
                       coin: nil,
                       favorite: favorites,
                       reply: review)
        )
    }
}
