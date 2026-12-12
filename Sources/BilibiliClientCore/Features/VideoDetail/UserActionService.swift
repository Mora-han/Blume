import Foundation

/// 点赞 / 投币 / 收藏。
///
/// 三个写操作共用同一套「网页端」请求要素，收口在 `postWebAction` 里：
/// - `csrf`：`bili_jct`，缺了直接 -111；
/// - `dm_img_list` / `dm_img_str`：网页端恒为空值（`"[]"` / `""`），
///   缺了 B 站网关会判定为非网页来源，回 -401 / -403；
/// - `web_location`：点赞/投币按钮所在页面的埋点标识，同样用于来源判定；
/// - WBI 签名：网页端写操作一律签名，见 `APIClient.postForm(wbi:)`。
///
/// 之前这几个字段在三个方法里各抄一遍，改一个漏一个就会表现成「点赞能点、投币不行」
/// 这类只在单个按钮上出现的风控错误。
struct UserActionService {
    func like(aid: Int, bvid: String? = nil, liked: Bool) async throws {
        try await postWebAction("/x/web-interface/archive/like",
                                aid: aid,
                                bvid: bvid,
                                extra: ["like": liked ? "1" : "2"])
    }

    /// 投币。`multiply` 是本次投几枚（1 或 2），不是累计数。
    func coin(aid: Int, bvid: String? = nil, multiply: Int) async throws {
        try await postWebAction("/x/web-interface/coin/add",
                                aid: aid,
                                bvid: bvid,
                                extra: ["multiply": "\(multiply)", "select_like": "0"])
    }

    /// 一键三连：点赞 + 投币 1 枚 + 收藏（收藏由服务端落到默认收藏夹）。
    func triple(aid: Int, bvid: String? = nil) async throws {
        try await postWebAction("/x/web-interface/archive/like/triple",
                                aid: aid,
                                bvid: bvid,
                                extra: [:])
    }

    /// 收藏到指定收藏夹（`add_media_ids` 必填）。
    func favorite(aid: Int, folderId: Int) async throws {
        try await updateFavorites(aid: aid, addIds: [folderId], delIds: [])
    }

    /// 批量更新视频所在收藏夹（可同时增删多个收藏夹）。
    func updateFavorites(aid: Int, addIds: [Int], delIds: [Int]) async throws {
        guard !addIds.isEmpty || !delIds.isEmpty else { return }
        try await APIClient.shared.postForm(
            path: "/x/v3/fav/resource/deal",
            form: [
                "rid": "\(aid)",
                "type": "2",
                "add_media_ids": addIds.map(String.init).joined(separator: ","),
                "del_media_ids": delIds.map(String.init).joined(separator: ","),
                "platform": "web",
                "csrf": csrf(),
            ]
        )
    }

    func favoriteFolders(aid: Int? = nil) async throws -> [FavFolder] {
        guard let mid = APIClient.shared.cookies.dedeUserID.flatMap({ Int($0) }) else {
            throw APIError.biz(code: -101, message: "账号未登录")
        }
        return try await LibraryService().favoriteFolders(mid: mid, rid: aid).list ?? []
    }

    func hasLiked(aid: Int) async throws -> Bool {
        // 该接口的 `data` 直接是 1/0，没有外层对象
        let value: Int = try await APIClient.shared.get("/x/web-interface/archive/has/like",
                                                        query: ["aid": "\(aid)"])
        return value == 1
    }

    /// 当前账号给这个视频投过几枚硬币（0…2）。**不是**全站投币数。
    func coinCount(aid: Int) async throws -> Int {
        struct Payload: Decodable {
            let multiply: Int?
        }
        let payload: Payload = try await APIClient.shared.get("/x/web-interface/archive/coins",
                                                              query: ["aid": "\(aid)"])
        return payload.multiply ?? 0
    }

    func hasFavorite(aid: Int) async throws -> Bool {
        struct Payload: Decodable {
            let favoured: Bool?
        }
        let payload: Payload = try await APIClient.shared.get("/x/v2/fav/video/favoured",
                                                              query: ["aid": "\(aid)"])
        return payload.favoured ?? false
    }

    // MARK: - 内部

    private func postWebAction(_ path: String,
                               aid: Int,
                               bvid: String?,
                               extra: [String: String]) async throws {
        // 投币/点赞都要求设备指纹已就绪（见 DeviceFingerprint）
        await APIClient.shared.ensureBuvid()
        var form = extra
        form["aid"] = "\(aid)"
        form["csrf"] = csrf()
        if let bvid, !bvid.isEmpty { form["bvid"] = bvid }
        form["dm_img_list"] = "[]"
        form["dm_img_str"] = ""
        form["web_location"] = "1315873"
        try await APIClient.shared.postForm(path: path, form: form, wbi: true)
    }

    private func csrf() -> String {
        APIClient.shared.cookies.biliJct ?? ""
    }
}
