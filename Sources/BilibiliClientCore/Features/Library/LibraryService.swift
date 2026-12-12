import Foundation

struct LibraryService {
    /// 用户创建的收藏夹列表（传入 `rid` 时服务端会返回每个收藏夹的 `fav_state`）。
    func favoriteFolders(mid: Int, rid: Int? = nil) async throws -> FavFolderData {
        var query: [String: String] = [
            "up_mid": "\(mid)",
            "type": "2",
        ]
        if let rid {
            query["rid"] = "\(rid)"
        }
        return try await APIClient.shared.get("/x/v3/fav/folder/created/list-all", query: query)
    }

    /// 收藏夹内容明细
    func favoriteResources(mediaId: Int, page: Int = 1, pageSize: Int = 20) async throws -> FavResourceData {
        try await APIClient.shared.get("/x/v3/fav/resource/list", query: [
            "media_id": "\(mediaId)",
            "pn": "\(page)",
            "ps": "\(pageSize)",
            "platform": "web",
        ])
    }

    /// 历史记录（IFS 翻页）
    func history(max: Int = 0, business: String = "", viewAt: Int = 0, pageSize: Int = 20) async throws -> HistoryData {
        try await APIClient.shared.get("/x/web-interface/history/cursor", query: [
            "type": "archive",
            "ps": "\(pageSize)",
            "max": "\(max)",
            "business": business,
            "view_at": "\(viewAt)",
        ])
    }

    /// 稍后再看列表
    func watchLater() async throws -> ToViewData {
        try await APIClient.shared.get("/x/v2/history/toview")
    }

    func addToWatchLater(aid: Int, bvid: String? = nil) async throws {
        var form = ["csrf": APIClient.shared.cookies.biliJct ?? ""]
        form["aid"] = "\(aid)"
        if let bvid { form["bvid"] = bvid }
        try await APIClient.shared.postForm(path: "/x/v2/history/toview/add", form: form)
    }

    func removeFromWatchLater(aid: Int) async throws {
        try await APIClient.shared.postForm(path: "/x/v2/history/toview/del", form: ["aid": "\(aid)", "csrf": APIClient.shared.cookies.biliJct ?? ""])
    }

    func removeHistory(aid: Int) async throws {
        try await APIClient.shared.postForm(path: "/x/v2/history/delete", form: ["kid": "archive_\(aid)", "csrf": APIClient.shared.cookies.biliJct ?? ""])
    }

    func removeFavorite(aid: Int, folderId: Int) async throws {
        try await removeFavorite(aid: aid, folderIds: [folderId])
    }

    /// 从一批收藏夹里移除同一个视频。
    ///
    /// `del_media_ids` 支持逗号分隔的多个收藏夹 id，服务端会忽略其中不包含该资源的那些。
    /// 播放页不知道用户当初收进了哪个夹子（`/fav/video/favoured` 只回布尔值），
    /// 带上全部夹子一次删干净，比逐个夹子翻列表查找可靠得多。
    func removeFavorite(aid: Int, folderIds: [Int]) async throws {
        guard !folderIds.isEmpty else { return }
        let ids = folderIds.map(String.init).joined(separator: ",")
        try await APIClient.shared.postForm(
            path: "/x/v3/fav/resource/deal",
            form: [
                "rid": "\(aid)",
                "type": "2",
                "del_media_ids": ids,
                "platform": "web",
                "csrf": APIClient.shared.cookies.biliJct ?? "",
            ]
        )
    }
}
