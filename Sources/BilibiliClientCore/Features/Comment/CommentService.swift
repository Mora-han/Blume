import Foundation

struct CommentService {
    /// 评论排序：1 = 热度，0 = 时间。
    enum Sort: Int, CaseIterable, Identifiable {
        case hot = 1
        case latest = 0

        var id: Int { rawValue }
        var title: String {
            switch self {
            case .hot: return "按热度"
            case .latest: return "按时间"
            }
        }
    }

    func videoComments(aid: Int, page: Int = 1, pageSize: Int = 20, sort: Sort = .hot) async throws -> CommentData {
        try await comments(type: 1, oid: "\(aid)", page: page, pageSize: pageSize, sort: sort)
    }

    /// 通用评论拉取（视频 type=1，动态按 basic 指定）。
    func comments(type: Int, oid: String, page: Int = 1, pageSize: Int = 20, sort: Sort = .hot) async throws -> CommentData {
        try await APIClient.shared.get("/x/v2/reply", query: [
            "type": "\(type)",
            "oid": oid,
            "sort": "\(sort.rawValue)",
            "ps": "\(pageSize)",
            "pn": "\(page)",
            "nohot": "1",
        ])
    }

    func replies(type: Int = 1, oid: String, root: Int, page: Int = 1, pageSize: Int = 20) async throws -> CommentRepliesData {
        try await APIClient.shared.get("/x/v2/reply/reply", query: [
            "type": "\(type)",
            "oid": oid,
            "root": "\(root)",
            "ps": "\(pageSize)",
            "pn": "\(page)",
        ])
    }

    func videoCommentReplies(aid: Int, root: Int, page: Int = 1, pageSize: Int = 20) async throws -> CommentRepliesData {
        try await replies(type: 1, oid: "\(aid)", root: root, page: page, pageSize: pageSize)
    }

    /// 点赞 / 取消点赞评论（action：1=点赞，0=取消点赞）。
    func like(type: Int = 1, oid: String, rpid: Int, liked: Bool) async throws {
        await APIClient.shared.ensureBuvid()
        try await APIClient.shared.postForm(path: "/x/v2/reply/action", form: [
            "type": "\(type)",
            "oid": oid,
            "rpid": "\(rpid)",
            "action": liked ? "1" : "0",
            "csrf": APIClient.shared.cookies.biliJct ?? "",
        ])
    }

    func like(aid: Int, rpid: Int, liked: Bool) async throws {
        try await like(type: 1, oid: "\(aid)", rpid: rpid, liked: liked)
    }

    /// 发表评论或回复（root / parent 为空表示发表根评论）。
    func post(type: Int = 1,
              oid: String,
              message: String,
              root: Int? = nil,
              parent: Int? = nil) async throws -> CommentItem? {
        await APIClient.shared.ensureBuvid()
        var form: [String: String] = [
            "type": "\(type)",
            "oid": oid,
            "message": message,
            "plat": "1",
            "csrf": APIClient.shared.cookies.biliJct ?? "",
        ]
        if let root { form["root"] = "\(root)" }
        if let parent { form["parent"] = "\(parent)" }
        let data: PostCommentResponse = try await APIClient.shared.postForm(path: "/x/v2/reply/add", form: form)
        return data.reply
    }
}
