import Foundation

// MARK: - 错误

enum APIError: LocalizedError {
    case invalidResponse
    case http(Int)
    case biz(code: Int, message: String)
    case decoding(String)

    var errorDescription: String? {
        switch self {
        case .invalidResponse:
            return "网络响应无效"
        case .http(let code):
            return "网络请求失败（HTTP \(code)）"
        case .biz(let code, let message):
            return "接口错误 \(code)：\(message)"
        case .decoding(let detail):
            return detail.isEmpty ? "数据解析失败" : "数据解析失败：\(detail)"
        }
    }
}

// MARK: - 导航栏 / 用户信息

struct NavData: Decodable {
    let mid: Int?
    let uname: String?
    let face: String?
    let levelInfo: LevelInfo?
    /// nav 接口的硬币字段名是 money
    let money: Double?
    let following: Int?
    let follower: Int?
    let wbiImg: WbiImg?

    struct LevelInfo: Decodable {
        let currentLevel: Int
    }

    struct WbiImg: Decodable {
        let imgUrl: String
        let subUrl: String
    }
}

// MARK: - 推荐流

struct RecommendItem: Codable, Identifiable, Hashable {
    let id: Int
    let bvid: String
    let cid: Int
    let title: String
    let pic: String
    let duration: Int
    let owner: Owner?
    let stat: Stat?
    let rcmdReason: RcmdReason?

    struct RcmdReason: Codable, Hashable {
        let content: String?
    }
}

struct Owner: Codable, Hashable {
    let mid: Int
    let name: String
    let face: String?
}

struct Stat: Codable, Hashable {
    let view: Int
    let danmaku: Int
    let like: Int
    let coin: Int?
    let favorite: Int?
    let reply: Int?
}

// MARK: - 视频详情

struct VideoDetailData: Decodable {
    let view: VideoView
    let related: [RelatedVideo]?

    // 接口返回键是 "View" / "Related"，convertFromSnakeCase 对无下划线的单词不做大小写转换
    enum CodingKeys: String, CodingKey {
        case view = "View"
        case related = "Related"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        view = try container.decode(VideoView.self, forKey: .view)
        related = (try? container.decode([Lossy<RelatedVideo>].self, forKey: .related))?
            .compactMap { $0.value }
    }

    /// 直接装配（老接口 `x/web-interface/view` 的兜底解码用，见 `VideoService.detail`）。
    init(view: VideoView, related: [RelatedVideo]?) {
        self.view = view
        self.related = related
    }

    struct VideoDimension: Decodable, Hashable {
        let width: Int
        let height: Int
        let rotate: Int?

        /// 修正旋转标记后的真实宽高比（宽 / 高），供播放器容器自适应去黑边使用。
        var aspectRatio: CGFloat? {
            guard width > 0, height > 0 else { return nil }
            let rotated = (rotate ?? 0) % 2 != 0
            let w = CGFloat(rotated ? height : width)
            let h = CGFloat(rotated ? width : height)
            guard h > 0 else { return nil }
            return w / h
        }
    }

    struct StaffMember: Decodable, Identifiable, Hashable {
        let mid: Int
        let title: String
        let name: String
        let face: String?
        let follower: Int?

        var id: Int { mid }
    }

    struct VideoView: Decodable {
        let bvid: String
        let aid: Int
        let cid: Int
        let title: String
        let desc: String
        let pic: String
        let pubdate: Int
        let duration: Int
        let owner: Owner
        let stat: Stat
        let pages: [VideoPage]?
        let ugcSeason: UGCSeason?
        let dimension: VideoDimension?
        /// 联合投稿成员列表（仅合作视频返回，含各自角色如「UP主」「剪辑」「配音」等）。
        let staff: [StaffMember]?
    }

    struct UGCSeason: Decodable, Identifiable {
        let id: Int
        let title: String
        let cover: String?
        let epCount: Int?
        let sections: [Section]?

        struct Section: Decodable, Identifiable {
            let id: Int
            let title: String?
            let episodes: [Episode]?
        }

        struct Episode: Decodable, Identifiable, Hashable {
            let id: Int
            let aid: Int
            let cid: Int
            let bvid: String?
            let title: String
            let arc: Arc?

            struct Arc: Decodable, Hashable {
                let pic: String?
                let duration: Int?
            }
        }
    }

    struct RelatedVideo: Decodable, Identifiable, Hashable {
        let aid: Int
        let bvid: String
        let title: String
        let pic: String
        let duration: Int
        let owner: Owner?
        let stat: Stat?

        var id: Int { aid }
    }

    struct VideoPage: Decodable, Identifiable, Hashable {
        let cid: Int
        let page: Int
        let part: String
        let duration: Int
        let dimension: VideoDimension?

        var id: Int { cid }
    }
}

// MARK: - 播放地址

struct PlayURLData: Decodable {
    let quality: Int?
    let timelength: Int?
    let durl: [DURL]?
    let dash: Dash?
    let acceptQuality: [Int]?
    let acceptDescription: [String]?

    struct DURL: Decodable {
        let url: String
        let backupUrl: [String]?
        let size: Int
        let length: Int
    }

    struct Dash: Decodable {
        let duration: Int?
        let video: [DashStream]?
        let audio: [DashStream]?
    }

    struct DashStream: Decodable {
        let id: Int
        let baseUrl: String
        let backupUrl: [String]?
        let bandwidth: Int
        let mimeType: String?
        let codecs: String?
        let width: Int?
        let height: Int?
        let frameRate: String?
        let segmentBase: SegmentBase?

        struct SegmentBase: Decodable {
            let initialization: String
            let indexRange: String
        }
    }
}

// MARK: - 动态流

struct DynamicFeedData: Decodable {
    let items: [DynamicItem]
    let offset: String?
    let updateBaseline: String?
    let hasMore: Bool?

    enum CodingKeys: String, CodingKey {
        case items
        case offset
        case updateBaseline = "updateBaseline"
        case hasMore = "hasMore"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // 逐条容错：个别动态结构异常不影响整页
        items = (try? container.decode([Lossy<DynamicItem>].self, forKey: .items))?
            .compactMap { $0.value } ?? []
        offset = try container.decodeIfPresent(String.self, forKey: .offset)
        updateBaseline = try container.decodeIfPresent(String.self, forKey: .updateBaseline)
        hasMore = try container.decodeIfPresent(Bool.self, forKey: .hasMore)
    }
}

struct DynamicItem: Decodable, Identifiable {
    let idStr: String
    let type: String
    let basic: Basic?
    /// 转发动态的“原动态”（仅 DYNAMIC_TYPE_FORWARD 存在）。
    /// 独立类型承载，避免结构体自递归。
    let orig: DynamicOrigin?
    let modules: Modules

    var id: String { idStr }

    enum CodingKeys: String, CodingKey {
        case idStr
        case type
        case basic
        case orig
        case modules
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        idStr = try container.decode(String.self, forKey: .idStr)
        type = (try? container.decode(String.self, forKey: .type)) ?? ""
        basic = try container.decodeIfPresent(Basic.self, forKey: .basic)
        // orig 结构异常时降级为无引用内容，不影响整条动态展示
        orig = (try? container.decode(DynamicOrigin.self, forKey: .orig)) ?? nil
        modules = (try? container.decode(Modules.self, forKey: .modules))
            ?? Modules(moduleAuthor: nil, moduleDynamic: nil, moduleStat: nil)
    }

    struct Basic: Decodable {
        /// 评论所属对象 id（带图动态为相簿 id，其余为动态 id）
        let commentIdStr: String?
        /// 评论类型（视频=1，带图动态=11，文字/转发动态=17）
        let commentType: Int?
    }

    struct Modules: Decodable {
        let moduleAuthor: ModuleAuthor?
        let moduleDynamic: ModuleDynamic?
        let moduleStat: ModuleStat?
    }

    struct ModuleAuthor: Decodable {
        let mid: Int?
        let name: String?
        let face: String?
        let pubTime: String?
        let pubAction: String?
    }

    struct ModuleDynamic: Decodable {
        let desc: Desc?
        let major: Major?

        enum CodingKeys: String, CodingKey {
            case desc
            case major
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            desc = try container.decodeIfPresent(Desc.self, forKey: .desc)
            major = try container.decodeIfPresent(Major.self, forKey: .major)
            BiliEmoteCatalog.shared.register(nodes: desc?.richTextNodes)
            BiliEmoteCatalog.shared.register(nodes: major?.opus?.summary?.richTextNodes)
        }

        /// 动态正文与图文摘要中附带的富文本表情（按 `[表情名]` 索引）。
        var inlineEmotes: [String: InlineEmote] {
            var result: [String: InlineEmote] = [:]
            Self.collectInlineEmotes(from: desc?.richTextNodes, into: &result)
            Self.collectInlineEmotes(from: major?.opus?.summary?.richTextNodes, into: &result)
            return result
        }

        static func collectInlineEmotes(from nodes: [DynamicRichTextNode]?,
                                        into target: inout [String: InlineEmote]) {
            guard let nodes else { return }
            for node in nodes {
                guard let emoji = node.emoji,
                      let rawURL = emoji.preferredURLString,
                      !rawURL.isEmpty,
                      let url = Formatters.https(rawURL) else {
                    continue
                }
                let rawToken = emoji.text ?? node.text ?? ""
                let token = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !token.isEmpty else { continue }
                target[token] = InlineEmote(
                    text: token,
                    url: url,
                    isLarge: (emoji.size ?? 1) >= 2,
                    animatedURL: emoji.preferredAnimatedURL
                )
            }
        }

        struct DynamicRichTextNode: Decodable {
            let type: String?
            let text: String?
            let emoji: Emoji?

            struct Emoji: Decodable {
                let text: String?
                let iconUrl: String?
                let webpUrl: String?
                let gifUrl: String?
                let size: Int?

                var preferredURLString: String? {
                    if let iconUrl, !iconUrl.isEmpty { return iconUrl }
                    if let webpUrl, !webpUrl.isEmpty { return webpUrl }
                    if let gifUrl, !gifUrl.isEmpty { return gifUrl }
                    return nil
                }

                var preferredAnimatedURL: URL? {
                    if let gifUrl, !gifUrl.isEmpty, let u = Formatters.https(gifUrl) { return u }
                    if let webpUrl, !webpUrl.isEmpty, let u = Formatters.https(webpUrl) { return u }
                    return nil
                }
            }
        }

        struct Desc: Decodable {
            let text: String?
            let richTextNodes: [DynamicRichTextNode]?
        }

        struct Major: Decodable {
            let type: String?
            let archive: Archive?
            let draw: Draw?
            let opus: Opus?
            let live: Live?
            let liveRcmd: LiveRcmd?

            /// 统一归一化后的直播动态展示模型（兼容 `MAJOR_TYPE_LIVE_RCMD` 与 `MAJOR_TYPE_LIVE`）。
            struct ResolvedLive {
                let roomId: Int
                let title: String
                let cover: String
                let areaName: String?
                let watchedText: String?
                let isLiving: Bool
                let badgeText: String
            }

            var resolvedLive: ResolvedLive? {
                if let info = liveRcmd?.parsedPlayInfo, let roomId = info.roomId, roomId > 0 {
                    let isLiving = (info.liveStatus ?? 1) == 1
                    let watched: String? = {
                        if let text = info.watchedShow?.textLarge, !text.isEmpty { return text }
                        if let text = info.watchedShow?.textSmall, !text.isEmpty { return "\(text)人看过" }
                        if let online = info.online, online > 0 { return "\(Formatters.count(online)) 人气" }
                        return nil
                    }()
                    let area = [info.parentAreaName, info.areaName]
                        .compactMap { $0 }
                        .first { !$0.isEmpty }
                    return ResolvedLive(
                        roomId: roomId,
                        title: info.title ?? "正在直播",
                        cover: info.cover ?? "",
                        areaName: area,
                        watchedText: watched,
                        isLiving: isLiving,
                        badgeText: isLiving ? "直播中" : "已下播"
                    )
                }
                if let live, let roomId = live.id, roomId > 0 {
                    let isLiving = (live.liveState ?? 1) == 1
                    let badge = (live.badge?.text).flatMap { $0.isEmpty ? nil : $0 }
                        ?? (isLiving ? "直播中" : "已下播")
                    return ResolvedLive(
                        roomId: roomId,
                        title: live.title ?? "正在直播",
                        cover: live.cover ?? "",
                        areaName: live.descFirst,
                        watchedText: live.descSecond,
                        isLiving: isLiving,
                        badgeText: badge
                    )
                }
                return nil
            }

            struct Live: Decodable {
                let id: Int?
                let title: String?
                let cover: String?
                let descFirst: String?
                let descSecond: String?
                let liveState: Int?
                let badge: Archive.ArchiveBadge?
            }

            struct LiveRcmd: Decodable {
                let content: String?
                let parsedPlayInfo: LivePlayInfo?

                private enum CodingKeys: String, CodingKey {
                    case content
                }

                init(from decoder: Decoder) throws {
                    let container = try decoder.container(keyedBy: CodingKeys.self)
                    content = try container.decodeIfPresent(String.self, forKey: .content)
                    if let content, let data = content.data(using: .utf8) {
                        let inner = JSONDecoder()
                        inner.keyDecodingStrategy = .convertFromSnakeCase
                        parsedPlayInfo = try? inner.decode(LiveRcmdPayload.self, from: data).livePlayInfo
                    } else {
                        parsedPlayInfo = nil
                    }
                }

                private struct LiveRcmdPayload: Decodable {
                    let livePlayInfo: LivePlayInfo?
                }

                struct LivePlayInfo: Decodable {
                    let roomId: Int?
                    let title: String?
                    let cover: String?
                    let areaName: String?
                    let parentAreaName: String?
                    let liveStatus: Int?
                    let online: Int?
                    let watchedShow: WatchedShow?

                    struct WatchedShow: Decodable {
                        let textSmall: String?
                        let textLarge: String?
                    }
                }
            }

            struct Archive: Decodable {
                let aid: String?
                let bvid: String?
                let title: String?
                let cover: String?
                let desc: String?
                let durationText: String?
                let stat: ArchiveStat?
                let badge: ArchiveBadge?

                struct ArchiveStat: Decodable {
                    let play: String?
                    let danmaku: String?
                }

                struct ArchiveBadge: Decodable {
                    let text: String?
                }
            }

            struct Draw: Decodable {
                let id: Int?
                let items: [DrawItem]?

                enum CodingKeys: String, CodingKey {
                    case id
                    case items
                }

                init(from decoder: Decoder) throws {
                    let container = try decoder.container(keyedBy: CodingKeys.self)
                    id = try container.decodeIfPresent(Int.self, forKey: .id)
                    items = (try? container.decode([Lossy<DrawItem>].self, forKey: .items))?
                        .compactMap(\.value)
                }

                struct DrawItem: Decodable, Hashable {
                    let src: String?
                    let width: Int?
                    let height: Int?
                }
            }

            struct Opus: Decodable {
                let title: String?
                let summary: OpusSummary?
                let pics: [OpusPic]?

                enum CodingKeys: String, CodingKey {
                    case title
                    case summary
                    case pics
                }

                init(from decoder: Decoder) throws {
                    let container = try decoder.container(keyedBy: CodingKeys.self)
                    title = try container.decodeIfPresent(String.self, forKey: .title)
                    summary = try container.decodeIfPresent(OpusSummary.self, forKey: .summary)
                    // pics 常见为对象数组；个别接口返回字符串数组，做双格式容错
                    if let objects = (try? container.decode([Lossy<OpusPic>].self, forKey: .pics)) {
                        pics = objects.compactMap(\.value)
                    } else if let strings = try? container.decode([String].self, forKey: .pics) {
                        pics = strings.map { OpusPic(url: $0) }
                    } else {
                        pics = nil
                    }
                }

                struct OpusSummary: Decodable {
                    let text: String?
                    let richTextNodes: [DynamicRichTextNode]?
                }

                struct OpusPic: Decodable, Hashable {
                    /// 新版接口图片字段为 url，旧版为 src
                    let url: String?
                    let src: String?
                    let width: Int?
                    let height: Int?

                    init(src: String? = nil,
                         url: String? = nil,
                         width: Int? = nil,
                         height: Int? = nil) {
                        self.src = src
                        self.url = url
                        self.width = width
                        self.height = height
                    }
                }
            }
        }
    }

    struct ModuleStat: Decodable {
        let like: StatValue?
        let comment: StatValue?
        let forward: StatValue?

        struct StatValue: Decodable {
            let count: Int?
            let status: Bool?
        }
    }
}


/// 转发动态中的“原动态”内容（结构与动态主体相同）。
struct DynamicOrigin: Decodable {
    let idStr: String?
    let type: String?
    let basic: DynamicItem.Basic?
    let modules: DynamicItem.Modules?
}

/// 动态详情（/x/polymer/web-dynamic/v1/detail）
struct DynamicDetailData: Decodable {
    let item: DynamicItem?
}

/// 容错解码包装：单个元素解析失败时返回 nil，而不是让整个数组解码失败。
struct Lossy<T: Decodable>: Decodable {
    let value: T?

    init(from decoder: Decoder) throws {
        value = try? T(from: decoder)
    }
}

// MARK: - 评论

struct CommentData: Decodable {
    let replies: [CommentItem]
    let hots: [CommentItem]
    let page: Page?

    struct Page: Decodable {
        let count: Int?
        let acount: Int?
    }

    enum CodingKeys: String, CodingKey {
        case replies
        case hots
        case page
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // 逐条容错：个别评论结构异常不影响整页
        replies = (try? container.decode([Lossy<CommentItem>].self, forKey: .replies))?
            .compactMap { $0.value } ?? []
        hots = (try? container.decode([Lossy<CommentItem>].self, forKey: .hots))?
            .compactMap { $0.value } ?? []
        page = try container.decodeIfPresent(Page.self, forKey: .page)
    }
}

struct CommentRepliesData: Decodable {
    let replies: [CommentItem]
    let page: CommentData.Page?

    enum CodingKeys: String, CodingKey {
        case replies
        case page
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        replies = (try? container.decode([Lossy<CommentItem>].self, forKey: .replies))?
            .compactMap { $0.value } ?? []
        page = try container.decodeIfPresent(CommentData.Page.self, forKey: .page)
    }
}

struct CommentItem: Decodable, Identifiable {
    let rpid: Int
    let rcount: Int?
    let ctime: Int?
    let like: Int?
    /// 当前登录用户是否已点赞：0 = 未赞，1 = 已赞（未登录时可能缺失）
    let action: Int?
    let member: Member?
    let content: Content?
    let replies: [CommentItem]?
    let upAction: UpAction?

    var id: Int { rpid }

    struct Member: Decodable {
        let mid: String
        let uname: String
        let avatar: String
        let levelInfo: LevelInfo?

        struct LevelInfo: Decodable {
            let currentLevel: Int?
        }
    }

    struct Content: Decodable {
        let message: String
        let emote: [String: Emote]?
        let pictures: [Picture]?

        enum CodingKeys: String, CodingKey {
            case message
            case emote
            case pictures
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            message = try container.decode(String.self, forKey: .message)
            emote = try container.decodeIfPresent([String: Emote].self, forKey: .emote)
            pictures = try container.decodeIfPresent([Picture].self, forKey: .pictures)
            BiliEmoteCatalog.shared.register(Self.buildInlineEmotes(from: emote))
        }

        /// 归一化后的行内表情字典（始终优先以 `emote.text` 为键，避免 `convertFromSnakeCase` 改写 `[tv_doge]` 键名）。
        var inlineEmotes: [String: InlineEmote] {
            Self.buildInlineEmotes(from: emote)
        }

        private static func buildInlineEmotes(from raw: [String: Emote]?) -> [String: InlineEmote] {
            guard let raw, !raw.isEmpty else { return [:] }
            var result: [String: InlineEmote] = [:]
            result.reserveCapacity(raw.count)
            for (key, item) in raw {
                guard let rawURL = item.preferredURLString,
                      !rawURL.isEmpty,
                      let url = Formatters.https(rawURL) else {
                    continue
                }
                let token = (item.text?.isEmpty == false ? item.text! : key)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !token.isEmpty else { continue }
                result[token] = InlineEmote(
                    text: token,
                    url: url,
                    isLarge: (item.meta?.size ?? 1) >= 2,
                    animatedURL: item.preferredAnimatedURL
                )
            }
            return result
        }

        struct Emote: Decodable {
            let text: String?
            let url: String?
            let gifUrl: String?
            let webpUrl: String?
            let meta: Meta?

            var preferredURLString: String? {
                if let url, !url.isEmpty { return url }
                if let webpUrl, !webpUrl.isEmpty { return webpUrl }
                if let gifUrl, !gifUrl.isEmpty { return gifUrl }
                return nil
            }

            var preferredAnimatedURL: URL? {
                if let gifUrl, !gifUrl.isEmpty, let u = Formatters.https(gifUrl) { return u }
                if let webpUrl, !webpUrl.isEmpty, let u = Formatters.https(webpUrl) { return u }
                return nil
            }

            struct Meta: Decodable {
                let size: Int?
            }
        }

        struct Picture: Decodable, Identifiable, Hashable {
            let imgSrc: String
            let imgWidth: Int?
            let imgHeight: Int?
            var id: String { imgSrc }
        }
    }

    struct UpAction: Decodable {
        let like: Bool?
    }
}

struct PostCommentResponse: Decodable {
    let reply: CommentItem?
}

// MARK: - 收藏夹

struct FavFolderData: Decodable {
    let count: Int?
    let list: [FavFolder]?
}

struct FavFolder: Decodable, Identifiable {
    let id: Int
    let title: String?
    let mediaCount: Int?
    /// 传入 `rid=<aid>&type=2` 时返回：1 = 该视频已在收藏夹内，0 = 未收藏。
    let favState: Int?
}

struct FavResourceData: Decodable {
    let medias: [FavMedia]
    let hasMore: Bool?

    enum CodingKeys: String, CodingKey {
        case medias
        case hasMore = "hasMore"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        medias = (try? container.decode([Lossy<FavMedia>].self, forKey: .medias))?
            .compactMap { $0.value } ?? []
        hasMore = try container.decodeIfPresent(Bool.self, forKey: .hasMore)
    }
}

struct FavMedia: Decodable, Identifiable {
    let id: Int
    let type: Int?
    let title: String?
    let cover: String?
    let intro: String?
    let duration: Int?
    let upper: Owner?
    let cntInfo: CntInfo?
    let bvid: String?
    let favTime: Int?
    let attr: Int?

    struct CntInfo: Decodable {
        let collect: Int?
        let play: Int?
        let danmaku: Int?
    }

    /// 0 = 正常；1/9 = 已失效
    var isUsable: Bool {
        (attr ?? 0) == 0
    }
}

// MARK: - 历史记录

struct HistoryData: Decodable {
    let cursor: HistoryCursor?
    let list: [HistoryItem]

    enum CodingKeys: String, CodingKey {
        case cursor
        case list
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        cursor = try container.decodeIfPresent(HistoryCursor.self, forKey: .cursor)
        list = (try? container.decode([Lossy<HistoryItem>].self, forKey: .list))?
            .compactMap { $0.value } ?? []
    }
}

struct HistoryCursor: Decodable {
    let max: Int?
    let viewAt: Int?
    let business: String?
    let ps: Int?
}

struct HistoryItem: Decodable, Identifiable {
    let title: String?
    let cover: String?
    let authorName: String?
    let viewAt: Int?
    let progress: Int?
    let duration: Int?
    let badge: String?
    let tagName: String?
    let history: Detail?

    var id: String {
        let business = history?.business ?? "archive"
        let oid = history?.oid ?? 0
        return "\(business)-\(oid)-\(viewAt ?? 0)"
    }

    struct Detail: Decodable {
        let oid: Int?
        let bvid: String?
        let business: String?
        let page: Int?
        let cid: Int?
    }
}

// MARK: - 稍后再看

struct ToViewData: Decodable {
    let count: Int?
    let list: [ToViewItem]

    enum CodingKeys: String, CodingKey {
        case count
        case list
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        count = try container.decodeIfPresent(Int.self, forKey: .count)
        list = (try? container.decode([Lossy<ToViewItem>].self, forKey: .list))?
            .compactMap { $0.value } ?? []
    }
}

struct ToViewItem: Decodable, Identifiable {
    let aid: Int
    let bvid: String?
    let pic: String?
    let title: String?
    let duration: Int?
    let owner: Owner?
    let stat: Stat?
    let progress: Int?
    let addAt: Int?
    let cid: Int?

    var id: Int { aid }
}

// MARK: - 搜索

struct SearchData: Decodable {
    let numResults: Int?
    let numPages: Int?
    let result: [SearchVideo]
    /// 风控凭证：搜索被拦截时接口只回这个字段（没有 result），
    /// 见 `SearchService.videos` 的说明。
    let voucher: String?

    enum CodingKeys: String, CodingKey {
        case numResults = "numResults"
        case numPages = "numPages"
        case result
        // APIClient 启用了 convertFromSnakeCase，Foundation 会先把 JSON 键 v_voucher 转为 vVoucher
        case voucher = "vVoucher"
    }

    init(numResults: Int?, numPages: Int?, result: [SearchVideo], voucher: String? = nil) {
        self.numResults = numResults
        self.numPages = numPages
        self.result = result
        self.voucher = voucher
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        numResults = try container.decodeIfPresent(Int.self, forKey: .numResults)
        numPages = try container.decodeIfPresent(Int.self, forKey: .numPages)
        voucher = try container.decodeIfPresent(String.self, forKey: .voucher)
        result = (try? container.decode([Lossy<SearchVideo>].self, forKey: .result))?
            .compactMap { $0.value } ?? []
    }
}

/// 网页 `search/all/v2` 的响应：结果是**按类型分组**的，视频在 `result_type == "video"`
/// 那一组里（组内条目与旧的 `search/type` 同构，所以直接复用 `SearchVideo`）。
struct SearchAllData: Decodable {
    let numResults: Int?
    let numPages: Int?
    let voucher: String?
    let result: [Group]?

    struct Group: Decodable {
        let resultType: String?
        let data: [SearchVideo]

        enum CodingKeys: String, CodingKey {
            case resultType
            case data
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            resultType = try container.decodeIfPresent(String.self, forKey: .resultType)
            // 单条脏数据不该把整页结果打没，和 `SearchData` 一样用 `Lossy` 兜住
            data = (try? container.decode([Lossy<SearchVideo>].self, forKey: .data))?
                .compactMap { $0.value } ?? []
        }
    }

    enum CodingKeys: String, CodingKey {
        case numResults = "numResults"
        case numPages = "numPages"
        case voucher = "vVoucher"
        case result
    }

    var videos: [SearchVideo] {
        result?.first { $0.resultType == "video" }?.data ?? []
    }
}

/// App 端 `x/v2/search` 的响应：条目是混排的（视频 / 用户 / 专栏…），
/// 视频条目的 `goto` 是 `av`，且只给 aid（`param`），需要本地换成 bvid。
struct AppSearchData: Decodable {
    let page: Int?
    /// `x/v2/search`：混排条目在 `item`；`x/v2/search/type`：在 `items`。
    ///
    /// **这里必须容错**：实测 `data.items` 有时候是字典而不是数组，直接声明成
    /// `[Item]?` 会抛 `typeMismatch`，把整次搜索判死（网页端点被风控时就没有
    /// 任何退路了）。所以两个字段都按「是数组就用、不是就当没有」解析。
    let item: [Item]
    let items: [Item]

    enum CodingKeys: String, CodingKey {
        case page
        case item
        case items
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        page = try container.decodeIfPresent(Int.self, forKey: .page)
        item = Self.parseList(container, .item)
        items = Self.parseList(container, .items)
    }

    private static func parseList(_ container: KeyedDecodingContainer<CodingKeys>,
                                  _ key: CodingKeys) -> [Item] {
        guard let wrapped = try? container.decode([Lossy<Item>].self, forKey: key) else { return [] }
        return wrapped.compactMap { $0.value }
    }

    struct Item: Decodable {
        let goto: String?
        let param: String?
        let title: String?
        let cover: String?
        let play: Int?
        let danmaku: Int?
        let duration: String?
        let author: String?

        enum CodingKeys: String, CodingKey {
            case goto, param, title, cover, play, danmaku, duration, author
        }

        /// 逐字段容错：任何一项类型不符都只当它没有，不影响其它条目。
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            goto = try? container.decode(String.self, forKey: .goto)
            param = Self.string(container, .param)
            title = try? container.decode(String.self, forKey: .title)
            cover = try? container.decode(String.self, forKey: .cover)
            play = Self.int(container, .play)
            danmaku = Self.int(container, .danmaku)
            duration = Self.string(container, .duration)
            author = try? container.decode(String.self, forKey: .author)
        }

        /// 有的字段数字/字符串两种形态都可能出现，统一成字符串。
        private static func string(_ container: KeyedDecodingContainer<CodingKeys>,
                                   _ key: CodingKeys) -> String? {
            if let text = try? container.decode(String.self, forKey: key) { return text }
            if let number = try? container.decode(Int.self, forKey: key) { return String(number) }
            return nil
        }

        private static func int(_ container: KeyedDecodingContainer<CodingKeys>,
                                _ key: CodingKeys) -> Int? {
            if let number = try? container.decode(Int.self, forKey: key) { return number }
            if let text = try? container.decode(String.self, forKey: key) { return Int(text) }
            return nil
        }

        /// 只保留视频条目并换算成统一的 `SearchVideo`。
        var searchVideo: SearchVideo? {
            guard goto == "av", let aid = Int(param ?? "") else { return nil }
            return SearchVideo(
                id: aid,
                aid: aid,
                bvid: BVid.from(aid: aid),
                author: author,
                title: title,
                description: nil,
                pic: cover,
                play: play,
                videoReview: danmaku,
                favorites: nil,
                pubdate: nil,
                duration: duration,
                typename: nil
            )
        }
    }

    /// 原始条目条数：用来区分「接口没给条目」和「给了条目但结构变了」。
    var rawItemCount: Int {
        (item.isEmpty ? items : item).count
    }

    var searchData: SearchData {
        let list = item.isEmpty ? items : item
        let videos = list.compactMap(\.searchVideo)
        // App 端分页靠 `pn` 一直往后翻、没有总数：`numResults` 留 nil（界面就不显示
        // 数字，而是「搜索结果」），页数给个上限让无限滚动继续，直到某页没有新条目。
        return SearchData(numResults: nil, numPages: 50, result: videos)
    }
}

struct SearchVideo: Decodable, Identifiable {
    let id: Int
    let aid: Int?
    let bvid: String?
    let author: String?
    let title: String?
    let description: String?
    let pic: String?
    let play: Int?
    let videoReview: Int?
    let favorites: Int?
    let pubdate: Int?
    let duration: String?
    let typename: String?

    /// 接口返回的标题带 <em class="keyword"> 高亮标签，去掉后用于展示。
    var cleanTitle: String {
        guard let title else { return "" }
        return title.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
    }
}

// MARK: - 分区（官方主分区，tid 来自视频分区一览文档）

struct BiliZone: Identifiable, Hashable {
    let id: Int
    let name: String
    let icon: String
}

enum BiliZones {
    static let main: [BiliZone] = [
        BiliZone(id: 1, name: "动画", icon: "tv"),
        BiliZone(id: 13, name: "番剧", icon: "play.tv"),
        BiliZone(id: 167, name: "国创", icon: "flag"),
        BiliZone(id: 3, name: "音乐", icon: "music.note"),
        BiliZone(id: 129, name: "舞蹈", icon: "figure.dance"),
        BiliZone(id: 4, name: "游戏", icon: "gamecontroller"),
        BiliZone(id: 36, name: "知识", icon: "books.vertical"),
        BiliZone(id: 188, name: "科技", icon: "gearshape.2"),
        BiliZone(id: 234, name: "运动", icon: "figure.run"),
        BiliZone(id: 223, name: "汽车", icon: "car"),
        BiliZone(id: 160, name: "生活", icon: "house"),
        BiliZone(id: 211, name: "美食", icon: "fork.knife"),
        BiliZone(id: 217, name: "动物", icon: "pawprint"),
        BiliZone(id: 119, name: "鬼畜", icon: "face.smiling.inverse"),
        BiliZone(id: 5, name: "娱乐", icon: "star"),
        BiliZone(id: 181, name: "影视", icon: "film"),
        BiliZone(id: 177, name: "纪录片", icon: "camera"),
    ]

    /// 全 17 个主分区对应的子分区 ID（用于 `newlist_rank` 按时间窗口拉取最新高播热门榜）。
    /// 注：旧 `ranking/v2?rid=旧ID` 已停更于 2025-04；`region/feed/rcmd` 会混入 1~5 个月前的旧视频。
    static func hotRankSubCategoryIDs(for rid: Int) -> [Int]? {
        switch rid {
        case 1: return [27, 24, 25]      // 动画：综合 + MAD·AMV + MMD·3D
        case 13: return [33, 32]         // 番剧：连载动画 + 完结动画
        case 167: return [153, 168]      // 国创：国产动画 + 国产原创相关
        case 3: return [130, 31, 28]     // 音乐：综合 + 翻唱 + 原创
        case 129: return [20, 154]       // 舞蹈：宅舞 + 综合
        case 4: return [17, 172, 171]    // 游戏：单机 + 手机游戏 + 电子竞技
        case 36: return [201, 228, 207]  // 知识：科学科普 + 人文历史 + 财经商业
        case 188: return [95, 230, 231]  // 科技：数码 + 软件应用 + 计算机技术
        case 234: return [235, 236, 164] // 运动：篮球 + 足球 + 健身
        case 223: return [176, 227]      // 汽车：赛车 + 购车攻略
        case 160: return [21, 138, 250]  // 生活：日常 + 搞笑 + 出行
        case 211: return [76, 212, 215]  // 美食：制作 + 侦探 + 记录
        case 217: return [218, 219, 222] // 动物：喵星人 + 汪星人 + 野生动物
        case 119: return [22, 26, 126]   // 鬼畜：调教 + 音MAD + 人力VOCALOID
        case 5: return [71, 241]         // 娱乐：综艺 + 娱乐杂谈
        case 181: return [182, 183]      // 影视：影视杂谈 + 影视剪辑
        case 177: return [180, 178, 37]  // 纪录片：社会·美食·旅行 + 科学·探索·自然 + 人文·历史
        default: return nil
        }
    }

    /// 番剧与纪录片多为周更，最短时间窗口保底 7 天，避免 3 天窗口混入低播搬运。
    static func minimumRankWindowDays(for rid: Int) -> Int {
        switch rid {
        case 13, 177: return 7
        default: return 3
        }
    }
}

// MARK: - 热门视频 / 排行榜

struct PopularData: Decodable {
    let list: [PopularVideo]
    let noMore: Bool?

    enum CodingKeys: String, CodingKey {
        case list
        case noMore = "noMore"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        list = (try? container.decode([Lossy<PopularVideo>].self, forKey: .list))?
            .compactMap { $0.value } ?? []
        noMore = try container.decodeIfPresent(Bool.self, forKey: .noMore)
    }
}

struct RankingData: Decodable {
    let list: [PopularVideo]

    enum CodingKeys: String, CodingKey {
        case list
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        list = (try? container.decode([Lossy<PopularVideo>].self, forKey: .list))?
            .compactMap { $0.value } ?? []
    }
}

struct PopularVideo: Decodable, Identifiable, Hashable {
    let aid: Int?
    let bvid: String?
    let cid: Int?
    let title: String?
    let pic: String?
    let duration: Int?
    let pubdate: Int?
    let owner: Owner?
    let stat: Stat?

    var id: Int { aid ?? 0 }
}

// MARK: - 关注列表

struct FollowingsData: Decodable {
    let list: [FollowedUser]
    let total: Int?

    enum CodingKeys: String, CodingKey {
        case list
        case total
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        list = (try? container.decode([Lossy<FollowedUser>].self, forKey: .list))?
            .compactMap { $0.value } ?? []
        total = try container.decodeIfPresent(Int.self, forKey: .total)
    }
}

struct FollowedUser: Decodable, Identifiable, Hashable {
    let mid: Int
    let uname: String?
    let face: String?
    let sign: String?

    var id: Int { mid }
}

// MARK: - 关注关系

/// /x/relation 返回的关注关系
struct RelationStateData: Decodable {
    let attribute: Int?
    let relation: Relation?

    struct Relation: Decodable {
        /// 0=未关注，1=悄悄关注，2=已关注，3=已互粉，6=已关注（特殊）
        let attribute: Int
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        attribute = try container.decodeIfPresent(Int.self, forKey: .attribute)
        relation = try container.decodeIfPresent(Relation.self, forKey: .relation)
    }

    private enum CodingKeys: String, CodingKey {
        case attribute
        case relation
    }

    /// 是否处于“已关注”状态（拉黑等异常关系不计入）
    var isFollowing: Bool {
        let value = attribute ?? relation?.attribute
        return value.map { [1, 2, 3, 6].contains($0) } ?? false
    }
}

// MARK: - UP 主页

/// 用户名片（/x/web-interface/card），不需要 WBI 和特殊 Cookie
struct UpCardData: Decodable {
    let card: Card?
    let follower: Int?

    struct Card: Decodable {
        let mid: String?
        let name: String?
        let face: String?
        let sign: String?
        let fans: Int?
        let attention: Int?
        let levelInfo: LevelInfo?
        let official: Official?

        struct LevelInfo: Decodable {
            let currentLevel: Int?
        }

        struct Official: Decodable {
            let title: String?
            let role: Int?
        }

        enum CodingKeys: String, CodingKey {
            case mid
            case name
            case face
            case sign
            case fans
            case attention
            case levelInfo = "levelInfo"
            case official = "Official"
        }
    }
}

/// 按关键词查 UP 投稿（空关键词 = 全部），无风控校验
struct RecArchivesData: Decodable {
    let archives: [SeriesArchive]

    enum CodingKeys: String, CodingKey {
        case archives
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        archives = (try? container.decode([Lossy<SeriesArchive>].self, forKey: .archives))?
            .compactMap { $0.value } ?? []
    }
}

struct SeriesArchive: Decodable, Identifiable, Hashable {
    let aid: Int?
    let bvid: String?
    let title: String?
    let pic: String?
    let duration: Int?
    let pubdate: Int?
    let stat: StatView?

    var id: Int { aid ?? 0 }

    struct StatView: Decodable, Hashable {
        let view: Int?
    }
}

// MARK: - 直播

/// 直播推荐/热门卡片（/room/v1/room/get_user_recommend，data 直接是数组）
struct LiveRoomCard: Decodable, Identifiable, Hashable {
    let roomid: Int
    let uid: Int?
    let uname: String?
    let title: String?
    let online: Int?
    let userCover: String?
    let systemCover: String?
    let face: String?
    let areaName: String?
    let watchedShow: WatchedShow?

    var id: Int { roomid }

    struct WatchedShow: Decodable, Hashable {
        let textSmall: String?
    }

    /// 封面：优先主播自定义封面，其次系统封面（热门榜大图）。
    var cover: String {
        userCover ?? systemCover ?? ""
    }

    /// 观看人数展示文本（如 "5494.3万"）。
    var watchingText: String? {
        if let text = watchedShow?.textSmall, !text.isEmpty { return text }
        guard let online, online > 0 else { return nil }
        return "\(online)"
    }
}

/// 直播间详情（/room/v1/Room/get_info）
struct LiveRoomDetail: Decodable, Hashable {
    let roomId: Int
    let uid: Int
    let title: String?
    let online: Int
    let liveStatus: Int?
    let cover: String?
    let userCover: String?
    let areaName: String?
    let parentAreaName: String?
    let description: String?

    var isLive: Bool { liveStatus == 1 }
}

/// 直播间主播名片（/live_user/v1/Master/info）
struct LiveAnchorData: Decodable {
    let info: Info?

    struct Info: Decodable {
        let uid: Int?
        let uname: String?
        let face: String?
        let sign: String?
        let official: Int?
    }
}

/// 播放流（/xlive/web-room/v2/index/getRoomPlayInfo）
struct LivePlayInfoData: Decodable {
    let roomId: Int?
    let uid: Int?
    let liveStatus: Int?
    let playurlInfo: PlayURLInfo?

    struct PlayURLInfo: Decodable {
        let playurl: PlayURL?

        struct PlayURL: Decodable {
            let gQnDesc: [QnDesc]?
            let stream: [Stream]?

            struct QnDesc: Decodable {
                let qn: Int?
                let desc: String?
            }
        }
    }

    struct Stream: Decodable {
        let protocolName: String?
        let format: [Format]?

        struct Format: Decodable {
            let formatName: String?
            let codec: [Codec]?

            struct Codec: Decodable {
                let codecName: String?
                let currentQn: Int?
                let acceptQn: [Int]?
                let baseUrl: String?
                let urlInfo: [URLInfo]?

                struct URLInfo: Decodable {
                    let host: String?
                    let extra: String?
                }
            }
        }
    }
}

/// 弹幕服务器配置（/room/v1/Danmu/getConf，无需 WBI/登录）
struct LiveDanmuConf: Decodable {
    let token: String?
    let host: String?
    let port: Int?
    let hostServerList: [Host]?

    struct Host: Decodable, Hashable {
        let host: String?
        let port: Int?
        let wssPort: Int?
    }
}
