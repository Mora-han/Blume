import Foundation

/// 临时排查工具：把点赞/投币/三连各打一遍，把**真实错误**落到 Documents。
///
/// 用来定位用户报的「点赞 -403 / 投币 -401」——这两个码在服务端对应什么含义
/// 只能实测，不能靠猜。排查完删除。
public enum UserActionProbe {
    public static func run(bvid: String) async {
        let logURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("action_probe.log")
        func write(_ text: String) {
            if let data = (text + "\n").data(using: .utf8) {
                if let handle = try? FileHandle(forWritingTo: logURL) {
                    defer { try? handle.close() }
                    try? handle.seekToEnd()
                    try? handle.write(contentsOf: data)
                } else {
                    try? data.write(to: logURL)
                }
            }
        }
        try? FileManager.default.removeItem(at: logURL)

        await APIClient.shared.ensureBuvid()
        let cookies = APIClient.shared.cookies
        write("cookies: sessdata=\(cookies.sessdata?.isEmpty == false ? "有" : "无") "
              + "biliJct=\(cookies.biliJct?.isEmpty == false ? "有" : "无") "
              + "mid=\(cookies.dedeUserID ?? "nil")")

        do {
            struct ViewPayload: Decodable { let aid: Int }
            let payload: ViewPayload = try await APIClient.shared.get(
                "/x/web-interface/view", query: ["bvid": bvid])
            let aid = payload.aid
            write("aid=\(aid) bvid=\(bvid)")

            let service = UserActionService()
            // 只读探测：先看当前状态，避免被「重复点赞」这类正常业务码干扰
            do {
                let liked = try await service.hasLiked(aid: aid)
                write("hasLiked=\(liked)")
            } catch { write("hasLiked 失败: \(describe(error))") }
            do {
                let coins = try await service.coinCount(aid: aid)
                write("coinCount=\(coins)")
            } catch { write("coinCount 失败: \(describe(error))") }

            // 写操作：按当前状态取反，避免重复操作
            let liked = (try? await service.hasLiked(aid: aid)) ?? false
            do {
                try await service.like(aid: aid, bvid: bvid, liked: !liked)
                write("like(\(liked ? "取消" : "点赞")): OK")
            } catch { write("like(\(liked ? "取消" : "点赞")) 失败: \(describe(error))") }

            do {
                try await service.coin(aid: aid, bvid: bvid, multiply: 1)
                write("coin: OK")
            } catch { write("coin 失败: \(describe(error))") }

            do {
                try await service.triple(aid: aid, bvid: bvid)
                write("triple: OK")
            } catch { write("triple 失败: \(describe(error))") }
        } catch {
            write("取视频信息失败: \(describe(error))")
        }
        write("=== 探测结束 ===")
    }

    private static func describe(_ error: Error) -> String {
        if let api = error as? APIError { return api.errorDescription ?? "APIError" }
        return "\(error)"
    }
}
