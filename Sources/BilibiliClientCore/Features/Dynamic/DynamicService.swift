import Foundation

struct DynamicPortalUp: Decodable, Identifiable, Hashable {
    let mid: Int
    let uname: String
    let face: String
    let hasUpdate: Bool?

    var id: Int { mid }
}

private struct DynamicPortalData: Decodable {
    let upList: [DynamicPortalUp]?
}

struct DynamicService {
    private static let features = "itemOpusStyle,listOnlyfans,opusBigCover,onlyfansVote,decorationCard,onlyfansAssetsV2,forwardListHidden,ugcDelete"

    func feed(offset: String? = nil, hostMid: Int? = nil) async throws -> DynamicFeedData {
        var query: [String: String] = [
            "platform": "web",
            "features": Self.features,
        ]
        if let offset {
            query["offset"] = offset
        }
        if let hostMid {
            query["host_mid"] = "\(hostMid)"
        }
        return try await APIClient.shared.get(
            "/x/polymer/web-dynamic/v1/feed/all",
            query: query
        )
    }

    /// 动态详情：返回与动态流相同结构的 item。
    func detail(id: String) async throws -> DynamicDetailData {
        try await APIClient.shared.get("/x/polymer/web-dynamic/v1/detail", query: [
            "id": id,
            "timezone_offset": "-480",
            "platform": "web",
            "features": Self.features,
        ])
    }

    /// 近期更新动态的关注 UP 主横向头像列表（用于动态页顶部快速过滤）。
    func portalUpList() async -> [DynamicPortalUp] {
        guard let data: DynamicPortalData = try? await APIClient.shared.get(
            "/x/polymer/web-dynamic/v1/portal",
            query: ["up_list_more": "1"]
        ) else {
            return []
        }
        return data.upList ?? []
    }

    /// 点赞 / 取消点赞动态。
    func like(dynamicID: String, liked: Bool) async throws {
        try await APIClient.shared.postJSON(
            path: "/x/dynamic/feed/dyn/thumb",
            json: [
                "dyn_id_str": dynamicID,
                "up": liked ? 1 : 2,
            ],
            query: [
                "csrf": APIClient.shared.cookies.biliJct ?? "",
            ]
        )
    }
}
