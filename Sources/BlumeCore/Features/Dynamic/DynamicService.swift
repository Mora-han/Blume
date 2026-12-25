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

    private enum CodingKeys: String, CodingKey {
        case upList
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // B 站接口在无更新或未登录时会把 upList 返回成空对象 `{}` 而非数组 `[]`
        if let list = try? container.decodeIfPresent([DynamicPortalUp].self, forKey: .upList) {
            upList = list
        } else {
            upList = []
        }
    }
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
        guard let cookies = APIClient.shared.cookies.biliJct, !cookies.isEmpty else {
            return []
        }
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

    /// 发布纯文字动态（`scene = 1`）。
    func createText(text: String) async throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw APIError.biz(code: -400, message: "动态内容不能为空")
        }
        try await APIClient.shared.postJSON(
            path: "/x/dynamic/feed/create/dyn",
            json: [
                "dyn_req": [
                    "content": [
                        "contents": [
                            [
                                "raw_text": trimmed,
                                "type": 1,
                                "biz_id": "",
                            ],
                        ],
                    ],
                    "scene": 1,
                ],
            ],
            query: [
                "platform": "web",
                "csrf": APIClient.shared.cookies.biliJct ?? "",
            ]
        )
    }

    /// 转发动态（`scene = 4` + `web_repost_src`），支持留空纯转发。
    func repost(dynamicID: String, text: String) async throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let contents: [[String: Any]] = trimmed.isEmpty ? [] : [
            [
                "raw_text": trimmed,
                "type": 1,
                "biz_id": "",
            ],
        ]
        try await APIClient.shared.postJSON(
            path: "/x/dynamic/feed/create/dyn",
            json: [
                "dyn_req": [
                    "content": [
                        "contents": contents,
                    ],
                    "scene": 4,
                    "attach_card": NSNull(),
                ],
                "web_repost_src": [
                    "dyn_id_str": dynamicID,
                ],
            ],
            query: [
                "platform": "web",
                "csrf": APIClient.shared.cookies.biliJct ?? "",
            ]
        )
    }

    /// 删除自己发布的动态。
    func delete(dynamicID: String) async throws {
        try await APIClient.shared.postJSON(
            path: "/x/dynamic/feed/operate/remove",
            json: [
                "dyn_id_str": dynamicID,
                "rid_str": dynamicID,
            ],
            query: [
                "platform": "web",
                "csrf": APIClient.shared.cookies.biliJct ?? "",
            ]
        )
    }
}
