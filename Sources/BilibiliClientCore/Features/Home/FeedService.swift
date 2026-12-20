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

    /// App 端推荐流（`app.bilibili.com/x/v2/feed/index`）：
    /// 与手机官方 B 站 App 同一推荐池与兴趣画像；传入 `accessKey` 时返回完全个性化推荐。
    func recommendApp(idx: Int = 0,
                      pull: Bool = true,
                      accessKey: String?) async throws -> (items: [RecommendItem], nextIdx: Int) {
        struct Response: Decodable {
            let code: Int
            let message: String?
            let data: Body?

            struct Body: Decodable {
                let items: [Lossy<AppFeedCard>]?
            }
        }

        struct AppFeedCard: Decodable {
            let cardGoto: String?
            let idx: Int?
            let param: String?
            let title: String?
            let cover: String?
            let coverLeftText1: String?
            let coverLeftText2: String?
            let coverRightText: String?
            let args: Args?
            let playerArgs: PlayerArgs?
            let rcmdReasonStyle: Reason?

            struct Args: Decodable {
                let aid: Int?
                let upId: Int?
                let upName: String?
            }

            struct PlayerArgs: Decodable {
                let aid: Int?
                let cid: Int?
                let duration: Int?
            }

            struct Reason: Decodable {
                let text: String?
            }
        }

        var params: [String: String] = [
            "appkey": AppAPISigner.androidAppKey,
            "build": "8611100",
            "c_locale": "zh_CN",
            "s_locale": "zh_CN",
            "mobi_app": "android",
            "platform": "android",
            "idx": "\(max(idx, 0))",
            "pull": pull ? "true" : "false",
            "ts": "\(Int(Date().timeIntervalSince1970))",
        ]
        if let accessKey, !accessKey.isEmpty {
            params["access_key"] = accessKey
        }
        let queryString = AppAPISigner.signedQuery(params, appSec: AppAPISigner.androidAppSec)
        guard let url = URL(string: "https://app.bilibili.com/x/v2/feed/index?\(queryString)") else {
            throw APIError.invalidResponse
        }

        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("Mozilla/5.0 BiliDroid/8.6.1 (bbcallen@gmail.com)", forHTTPHeaderField: "User-Agent")
        if let buvid = APIClient.shared.buvid3HeaderValue, !buvid.isEmpty {
            request.setValue(buvid, forHTTPHeaderField: "Buvid")
        }

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw APIError.http((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let decoded = try decoder.decode(Response.self, from: data)
        guard decoded.code == 0 else {
            throw APIError.biz(code: decoded.code, message: decoded.message ?? "App 推荐拉取失败")
        }

        let rawCards = decoded.data?.items?.compactMap(\.value) ?? []
        var mapped: [RecommendItem] = []
        mapped.reserveCapacity(rawCards.count)
        var lastRawIdx = idx

        for card in rawCards {
            if let cardIdx = card.idx {
                lastRawIdx = pull ? max(lastRawIdx, cardIdx) : (lastRawIdx == 0 ? cardIdx : min(lastRawIdx, cardIdx))
            }
            guard card.cardGoto == "av" else { continue }
            let aid = card.playerArgs?.aid ?? card.args?.aid ?? card.param.flatMap(Int.init) ?? 0
            guard aid > 0 else { continue }
            let bvid = BiliAVBV.av2bv(aid)
            guard !bvid.isEmpty else { continue }

            let title = card.title ?? ""
            guard !title.isEmpty else { continue }
            let pic = card.cover ?? ""
            let duration = card.playerArgs?.duration ?? Self.parseDuration(card.coverRightText)
            let viewCount = Self.parseCount(card.coverLeftText1)
            let danmakuCount = Self.parseCount(card.coverLeftText2)
            let owner = card.args.flatMap { args -> Owner? in
                guard let name = args.upName, !name.isEmpty else { return nil }
                return Owner(mid: args.upId ?? 0, name: name, face: nil)
            }
            let reason = card.rcmdReasonStyle?.text.flatMap { text -> RecommendItem.RcmdReason? in
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : .init(content: trimmed)
            }
            mapped.append(RecommendItem(
                id: aid,
                bvid: bvid,
                cid: card.playerArgs?.cid ?? 0,
                title: title,
                pic: pic,
                duration: duration,
                owner: owner,
                stat: Stat(view: viewCount, danmaku: danmakuCount, like: 0, coin: nil, favorite: nil, reply: nil),
                rcmdReason: reason
            ))
        }

        AppLog.network.info("App推荐流拉取完成", metadata: [
            "idx": "\(idx)",
            "pull": "\(pull)",
            "auth": "\(!(accessKey ?? "").isEmpty)",
            "count": "\(mapped.count)",
            "first": "\(mapped.first?.bvid ?? "-")",
        ])
        return (mapped, lastRawIdx)
    }

    /// 解析 App 端展示文案（如 `"12.3万"`、`"1.2亿"`、`"4567"`）为整数。
    private static func parseCount(_ raw: String?) -> Int {
        guard let raw else { return 0 }
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "播放", with: "")
            .replacingOccurrences(of: "弹幕", with: "")
            .trimmingCharacters(in: .whitespaces)
        if s.hasSuffix("亿"), let num = Double(s.dropLast()) {
            return Int(num * 100_000_000)
        }
        if s.hasSuffix("万"), let num = Double(s.dropLast()) {
            return Int(num * 10_000)
        }
        return Int(s) ?? 0
    }

    private static func parseDuration(_ raw: String?) -> Int {
        guard let raw else { return 0 }
        let parts = raw.split(separator: ":").compactMap { Int($0) }
        switch parts.count {
        case 2: return parts[0] * 60 + parts[1]
        case 3: return parts[0] * 3600 + parts[1] * 60 + parts[2]
        default: return 0
        }
    }
}
