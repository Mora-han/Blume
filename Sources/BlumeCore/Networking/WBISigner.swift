import CryptoKit
import Foundation

/// WBI 签名（web 端风控鉴权），算法与 bilibili-API-collect 文档一致。
///
/// ## 为什么要落盘
///
/// 签名要先拿一对 `img_url` / `sub_url` 密钥，取密钥本身是一次 `/x/web-interface/nav`
/// 网络往返。冷启动时推荐流、搜索、点赞投币都要签名，于是首屏请求被迫排在这次往返
/// **之后**——开屏多出来的那几百毫秒基本都在这里。
///
/// 密钥在服务端按天轮换，短时间内重复拉取没有意义。这里把结果按 30 分钟有效期
/// 记到 `UserDefaults`（进程内仍按 1 小时复用），重新打开 App 时直接命中磁盘，
/// 首屏请求第一帧就能发出去。
actor WBISigner {
    static let shared = WBISigner()

    private static let mixinKeyEncTab: [Int] = [
        46, 47, 18, 2, 53, 8, 23, 32, 15, 50, 10, 31, 58, 3, 45, 35,
        27, 43, 5, 49, 33, 9, 42, 19, 29, 28, 14, 39, 12, 38, 41, 13,
        37, 48, 7, 16, 24, 55, 40, 61, 26, 17, 0, 1, 60, 51, 30, 4,
        22, 25, 54, 21, 56, 59, 6, 63, 57, 62, 11, 36, 20, 34, 44, 52,
    ]

    /// 进程内复用时长。
    private static let memoryLifetime: TimeInterval = 3600
    /// 跨启动复用时长。比进程内短得多：万一服务端提前换钥，最坏也只错半小时。
    private static let diskLifetime: TimeInterval = 1800
    private static let storageKey = "wbi.keys.v2"

    private var cachedKeys: (img: String, sub: String)?
    private var cachedAt: Date?
    /// 单飞拉取任务：Swift actor 在 await 处可重入，挂一份在途任务防止并发打多次 `/nav`。
    private var inFlightKeysTask: Task<(img: String, sub: String), Error>?

    init() {
        guard let stored = Self.loadStoredKeys(),
              stored.img.count >= 32, stored.sub.count >= 32,
              (0..<Self.diskLifetime).contains(Date().timeIntervalSince(stored.fetchedAt)) else { return }
        cachedKeys = (stored.img, stored.sub)
        cachedAt = stored.fetchedAt
    }

    /// 供已拿到 `/x/web-interface/nav` 的调用方直接注入密钥，避免冷启动重复请求 `/nav`。
    func seed(imgUrl: String, subUrl: String) {
        guard let img = URL(string: imgUrl)?.deletingPathExtension().lastPathComponent,
              let sub = URL(string: subUrl)?.deletingPathExtension().lastPathComponent,
              img.count >= 32, sub.count >= 32 else { return }
        let now = Date()
        cachedKeys = (img, sub)
        cachedAt = now
        Self.storeKeys(img: img, sub: sub, fetchedAt: now)
    }

    /// 服务端零点轮换 WBI 密钥导致签名失效时清空缓存。
    func invalidate() {
        cachedKeys = nil
        cachedAt = nil
        UserDefaults.standard.removeObject(forKey: Self.storageKey)
    }

    /// 启动预热：把取密钥的往返提前到首屏请求之前并行完成。
    /// 已有缓存时是一次内存命中，直接返回。
    func warmUp() async {
        _ = try? await keys()
    }

    func sign(_ params: [String: String]) async throws -> [String: String] {
        let keys = try await keys()
        let mixinKey = Self.mixinKey(from: keys.img + keys.sub)

        // 官方 web 端实现：先把值里的 !'()* 字符去掉
        var filtered = params.mapValues { value in
            value.filter { !"!'()*".contains($0) }
        }
        filtered["wts"] = String(Int(Date().timeIntervalSince1970))

        let query = filtered.sorted { $0.key < $1.key }
            .map { "\(Self.encodeURIComponent($0.key))=\(Self.encodeURIComponent($0.value))" }
            .joined(separator: "&")

        let digest = Insecure.MD5.hash(data: Data((query + mixinKey).utf8))
        let wRid = digest.map { byte -> String in
            let hex = String(byte, radix: 16)
            return hex.count == 1 ? "0" + hex : hex
        }.joined()

        var signed = filtered
        signed["w_rid"] = wRid
        return signed
    }

    // MARK: - 密钥

    /// 取密钥（进程内缓存 → 磁盘缓存 → 单飞网络拉取）。
    /// 注意：URL 路径末尾带 `.png` 扩展名，必须用 `deletingPathExtension().lastPathComponent`
    /// 去掉扩展名（各 32 字符，拼接后 64 字符），否则 mixinKey 索引全部偏移导致签名失效。
    private func keys() async throws -> (img: String, sub: String) {
        if let cachedKeys, let cachedAt,
           cachedKeys.img.count >= 32, cachedKeys.sub.count >= 32,
           (0..<Self.memoryLifetime).contains(Date().timeIntervalSince(cachedAt)) {
            return cachedKeys
        }

        if let inFlight = inFlightKeysTask {
            return try await inFlight.value
        }

        let task = Task<(img: String, sub: String), Error> {
            // nav 未登录时外层 code 为 -101，但 data.wbi_img 仍然存在，所以用裸请求解析
            let (data, _) = try await APIClient.shared.rawGet(path: "/x/web-interface/nav")
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase

            struct MinimalWbiImg: Decodable {
                let imgUrl: String
                let subUrl: String
            }
            struct MinimalNav: Decodable {
                let wbiImg: MinimalWbiImg?
            }
            struct Envelope: Decodable {
                let data: MinimalNav?
            }

            let envelope = try decoder.decode(Envelope.self, from: data)
            guard let wbi = envelope.data?.wbiImg,
                  let img = URL(string: wbi.imgUrl)?.deletingPathExtension().lastPathComponent,
                  let sub = URL(string: wbi.subUrl)?.deletingPathExtension().lastPathComponent,
                  img.count >= 32, sub.count >= 32 else {
                throw APIError.invalidResponse
            }
            return (img, sub)
        }
        inFlightKeysTask = task
        defer { inFlightKeysTask = nil }

        let result = try await task.value
        let now = Date()
        cachedKeys = result
        cachedAt = now
        Self.storeKeys(img: result.img, sub: result.sub, fetchedAt: now)
        return result
    }

    private struct StoredKeys: Codable {
        let img: String
        let sub: String
        let fetchedAt: Date
    }

    private static func loadStoredKeys() -> StoredKeys? {
        guard let data = UserDefaults.standard.data(forKey: storageKey) else { return nil }
        return try? JSONDecoder().decode(StoredKeys.self, from: data)
    }

    private static func storeKeys(img: String, sub: String, fetchedAt: Date) {
        guard let data = try? JSONEncoder().encode(
            StoredKeys(img: img, sub: sub, fetchedAt: fetchedAt)
        ) else { return }
        UserDefaults.standard.set(data, forKey: storageKey)
    }

    private static func mixinKey(from raw: String) -> String {
        let chars = Array(raw)
        guard chars.count >= 64 else { return "" }
        return mixinKeyEncTab.prefix(32).map { String(chars[$0]) }.joined()
    }

    /// 与 JS encodeURIComponent 语义一致：字母数字与 `-_.!~*'()` 保留，其余按大写十六进制转义。
    static func encodeURIComponent(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_.!~*'()")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}
