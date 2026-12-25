import CryptoKit
import Foundation

enum APIConstants {
    static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Safari/605.1.15"
    static let referer = "https://www.bilibili.com/"
    static let apiBase = URL(string: "https://api.bilibili.com")!
    static let passportBase = URL(string: "https://passport.bilibili.com")!

    // MARK: App 端（app.bilibili.com）

    /// 官方 App 的接口主机。网页端搜索被风控拦下时，App 端这条线通常还通。
    static let appBase = URL(string: "https://app.bilibili.com")!
    /// Android 端公开的 appkey / appsec（社区文档里长期使用的固定值）。
    static let androidAppKey = "1d8b6e7d45233436"
    static let androidAppSec = "560c52ccd288fed045859ed18bffd973"
    static let appUserAgent = "Mozilla/5.0 BiliDroid/7.78.0 (bbcallen@gmail.com) os/android model/Phone mobi_app/android build/7780300 channel/bili innerVer/7780300 osVer/13"
    static let appReferer = "https://app.bilibili.com/"
}

private struct BiliEnvelope<T: Decodable>: Decodable {
    let code: Int
    let message: String
    let data: T?
}

final class APIClient {
    static let shared = APIClient()

    /// 保护登录凭证与设备指纹的并发读写（@MainActor 写，后台网络任务读）。
    private let credentialLock = NSLock()
    private var _cookieHeader = ""
    private var _cookies = BiliCookies()

    /// 登录后注入到每个请求的 Cookie 头（线程安全）。
    var cookieHeader: String {
        get { credentialLock.withLock { _cookieHeader } }
        set { credentialLock.withLock { _cookieHeader = newValue } }
    }
    /// 结构化 Cookie，供播放器等场景使用（线程安全）。
    var cookies: BiliCookies {
        get { credentialLock.withLock { _cookies } }
        set { credentialLock.withLock { _cookies = newValue } }
    }

    /// 供 App 端推荐流附带 `Buvid` 请求头（不触发额外网络请求）。
    var buvid3HeaderValue: String? {
        let header = fingerprintLock.withLock { fingerprintHeader }
        for part in header.split(separator: ";") {
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("buvid3=") {
                let value = String(trimmed.dropFirst("buvid3=".count))
                return value.isEmpty ? nil : value
            }
        }
        return nil
    }

    /// 设备指纹（buvid3/buvid4 + web 端 b_nut/_uuid/b_lsid/buvid_fp + bili_ticket），
    /// 搜索、评论等接口的风控要求。见 `DeviceFingerprint`：一次生成后持久化复用，
    /// 冷启动不会变——指纹飘忽正是「刚启动能搜、过一会儿就 412」的根因。
    private var fingerprintHeader = ""
    /// 组装中的指纹任务：多个请求同时要时只算一次。
    private var fingerprintTask: Task<String, Never>?
    /// 保护 `fingerprintHeader` / `fingerprintTask` 的并发访问。
    /// 冷启动时首屏、登录恢复、搜索推荐会同时调用 `ensureFingerprint()`，
    /// 没有这把锁就会各发一遍 buvid / bili_ticket 请求。
    private let fingerprintLock = NSLock()

    private func mergedCookieHeader(override: BiliCookies?) -> String {
        let fp = fingerprintLock.withLock { fingerprintHeader }
        let ck = override?.headerValue ?? credentialLock.withLock { _cookieHeader }
        if fp.isEmpty { return ck }
        if ck.isEmpty { return fp }
        return fp + "; " + ck
    }

    private var effectiveCookieHeader: String {
        mergedCookieHeader(override: nil)
    }

    /// 准备好设备指纹并加入后续请求的 Cookie（幂等，重复调用只算一次；
    /// 若指纹已包含有效 buvid3 且 ticket 未过期则直接命中缓存，否则自动刷新）。
    func ensureFingerprint() async {
        let current = fingerprintLock.withLock { fingerprintHeader }
        if !current.isEmpty, DeviceFingerprint.isCurrentHeaderFresh() { return }
        let task: Task<String, Never> = fingerprintLock.withLock {
            if let existing = fingerprintTask { return existing }
            let created = Task { await DeviceFingerprint.cookieHeader() }
            fingerprintTask = created
            return created
        }
        let value = await task.value
        fingerprintLock.withLock {
            fingerprintHeader = value
            if fingerprintTask == task {
                fingerprintTask = nil
            }
        }
    }

    /// 兼容旧名字：取设备指纹。
    func ensureBuvid() async {
        await ensureFingerprint()
    }

    /// 启动预热：设备指纹与 WBI 密钥都是首屏请求的前置条件，提前并行拉好。
    ///
    /// 两者互不依赖，也不阻塞首屏渲染；真正发首屏请求时它们已经就位或仍在飞行中，
    /// 后者会被 `ensureFingerprint()` / `WBISigner` 的单飞机制合并，不会重复请求。
    func warmUp() {
        Task(priority: .utility) { [self] in await ensureFingerprint() }
        Task(priority: .utility) { await WBISigner.shared.warmUp() }
    }

    // MARK: - 请求合并与限流退避（全局兜底）

    /// 单飞：同一 URL（主机+路径+参数）的 GET 正在飞行时，后来的调用直接共享
    /// 这一个请求——页面重试连点、.task 与刷新手势撞车这类「重复并发」从源头消失，
    /// 不再产生成倍的请求风暴。
    private final class InflightEntry {
        let id = UUID()
        let task: Task<(Data, HTTPURLResponse), Error>
        var waiters: Int = 0

        init(task: Task<(Data, HTTPURLResponse), Error>) {
            self.task = task
        }
    }

    private let inflightLock = NSLock()
    private var inflight: [String: InflightEntry] = [:]

    private static let snakeCaseDecoder: JSONDecoder = {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }()

    private static let plainDecoder = JSONDecoder()

    /// 412 风控是按「主机 + 路径」来的（实测同主机的直播推荐 412、
    /// 房间信息却 200）：命中后该路径进入退避窗口，窗口内**快速失败**不再往枪口上撞
    /// ——越撞封得越久（此前一次窗口要数分钟才恢复）。
    private static let rateLock = NSLock()
    private static var rateUntil: [String: Date] = [:]
    private static var rateStreak: [String: Int] = [:]
    private static let rateSteps: [TimeInterval] = [60, 120, 240, 480, 600]

    private static func rateKey(_ request: URLRequest) -> String {
        let url = request.url
        return (url?.host ?? "?") + (url?.path ?? "/")
    }

    private static func rateGuard(_ request: URLRequest) throws {
        let key = rateKey(request)
        let until: Date? = rateLock.withLock { rateUntil[key] }
        if let until, Date() < until {
            throw APIError.biz(code: -412, message: "请求过于频繁，稍后自动恢复")
        }
    }

    private static func rateHit(_ request: URLRequest) {
        let key = rateKey(request)
        rateLock.withLock {
            let current = rateStreak[key] ?? 0
            let index = min(current, rateSteps.count - 1)
            rateStreak[key] = current + 1
            let until = Date().addingTimeInterval(rateSteps[index])
            if let existing = rateUntil[key], existing > until { return }
            rateUntil[key] = until
        }
    }

    private static func rateClear(_ request: URLRequest) {
        let key = rateKey(request)
        rateLock.withLock {
            rateUntil[key] = nil
            rateStreak[key] = nil
        }
    }

    /// 单飞 + 限流检查的公共取数：成功才清退避，412 记入退避窗口。
    /// 不在这里记日志，由调用方按各自语义记录。
    ///
    /// **必须把原始 `HTTPURLResponse` 原样带出去**。历史上这里只回传 `(Data, Int)`，
    /// `rawGet` 又用 `headerFields: nil` 重建了一个空响应，于是所有 `Set-Cookie` 都被
    /// 丢掉——扫码登录、cookie 续期的凭证只在响应头里，走这条路等于永远拿不到凭证。
    /// 这就是 macOS / 新版 iOS 上「扫码成功却没登上、续期永远失败」的根因。
    private func fetchShared(key: String, request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try Self.rateGuard(request)
        let entry: InflightEntry = inflightLock.withLock {
            if let existing = inflight[key] {
                existing.waiters += 1
                return existing
            }
            let session = self.session
            let created = Task<(Data, HTTPURLResponse), Error> {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else { throw APIError.invalidResponse }
                return (data, http)
            }
            let entry = InflightEntry(task: created)
            entry.waiters = 1
            inflight[key] = entry
            return entry
        }

        var didDecrement = false
        func releaseWaiter(cancelIfLast: Bool) {
            inflightLock.withLock {
                guard !didDecrement else { return }
                didDecrement = true
                entry.waiters -= 1
                if entry.waiters <= 0 {
                    if inflight[key]?.id == entry.id {
                        inflight[key] = nil
                    }
                    if cancelIfLast {
                        entry.task.cancel()
                    }
                }
            }
        }

        let result: (Data, HTTPURLResponse)
        do {
            result = try await withTaskCancellationHandler {
                try await entry.task.value
            } onCancel: {
                releaseWaiter(cancelIfLast: true)
            }
            releaseWaiter(cancelIfLast: false)
        } catch {
            releaseWaiter(cancelIfLast: false)
            throw error
        }

        if result.1.statusCode == 412 {
            Self.rateHit(request)
            throw APIError.http(412)
        }
        Self.rateClear(request)
        return result
    }

    private static func isTrustedBiliURL(_ url: URL?) -> Bool {
        guard let url, url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased() else { return false }
        return host == "bilibili.com" || host.hasSuffix(".bilibili.com")
    }

    private final class RedirectCookieStripper: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession,
                        task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            var updated = request
            if !APIClient.isTrustedBiliURL(updated.url) {
                updated.setValue(nil, forHTTPHeaderField: "Cookie")
            }
            completionHandler(updated)
        }
    }

    private static func cookieFingerprint(_ cookieHeader: String) -> String {
        guard !cookieHeader.isEmpty else { return "" }
        let digest = SHA256.hash(data: Data(cookieHeader.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private static func buildURL(base: URL, path: String, query: [String: String]) throws -> URL {
        guard var components = URLComponents(url: base.appendingPathComponent(path),
                                             resolvingAgainstBaseURL: false) else {
            throw APIError.invalidResponse
        }
        if !query.isEmpty {
            // 必须使用与 WBISigner 完全一致的 RFC 3986 / encodeURIComponent 编码
            components.percentEncodedQuery = query
                .sorted { $0.key < $1.key }
                .map { "\(WBISigner.encodeURIComponent($0.key))=\(WBISigner.encodeURIComponent($0.value))" }
                .joined(separator: "&")
        }
        guard let url = components.url else { throw APIError.invalidResponse }
        return url
    }

    private let session: URLSession
    private let redirectDelegate = RedirectCookieStripper()

    private init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 90
        // Cookie 全部由 APIClient 显式拼装注入，禁止系统 CookieStore 暗中拦截或拼接重复字段
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpAdditionalHeaders = [
            "User-Agent": APIConstants.userAgent,
            "Referer": APIConstants.referer,
            "Accept-Language": "zh-CN,zh;q=0.9",
        ]
        session = URLSession(configuration: configuration, delegate: redirectDelegate, delegateQueue: nil)
    }

    /// 标准 B 站 JSON 接口：自动处理外层 `code/data` 包装。
    func get<T: Decodable>(_ path: String,
                           base: URL = APIConstants.apiBase,
                           query: [String: String] = [:],
                           wbi: Bool = false,
                           headers: [String: String] = [:]) async throws -> T {
        var finalQuery = query
        if wbi {
            finalQuery = try await WBISigner.shared.sign(query)
        }

        let url = try Self.buildURL(base: base, path: path, query: finalQuery)
        var request = URLRequest(url: url)
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        // App 端接口要带自己的 UA / Referer，所以允许调用方覆盖默认头
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let cookieSnapshot = Self.isTrustedBiliURL(url) ? effectiveCookieHeader : ""
        if !cookieSnapshot.isEmpty {
            request.setValue(cookieSnapshot, forHTTPHeaderField: "Cookie")
        }

        let started = Date()
        do {
            let headerFingerprint = headers.isEmpty ? "" : headers.sorted { $0.key < $1.key }
                .map { "\($0.key)=\($0.value)" }.joined(separator: "|")
            let key = "\(url.absoluteString)#\(headerFingerprint)#ck:\(Self.cookieFingerprint(cookieSnapshot))"
            let (data, http) = try await fetchShared(key: key, request: request)
            guard (200..<300).contains(http.statusCode) else { throw APIError.http(http.statusCode) }

            let envelope: BiliEnvelope<T>
            do {
                envelope = try Self.snakeCaseDecoder.decode(BiliEnvelope<T>.self, from: data)
            } catch {
                throw APIError.decoding("\(error)")
            }
            guard envelope.code == 0 else {
                throw APIError.biz(code: envelope.code, message: envelope.message)
            }
            guard let payload = envelope.data else { throw APIError.invalidResponse }
            Self.logRequest(path, started: started, status: http.statusCode)
            return payload
        } catch {
            Self.logRequest(path, started: started, error: error)
            throw error
        }
    }

    /// 裸请求（不做 envelope 包装解析），用于二维码轮询、WBI 取 key 等特殊场景。
    func rawGet(path: String,
                base: URL = APIConstants.apiBase,
                query: [String: String] = [:],
                cookies: BiliCookies? = nil) async throws -> (Data, HTTPURLResponse) {
        let url = try Self.buildURL(base: base, path: path, query: query)
        var request = URLRequest(url: url)
        // 显式给 cookie 时保留设备指纹，只替换用户凭证（续期接口必须带当前凭证与设备指纹）
        let header = Self.isTrustedBiliURL(url) ? mergedCookieHeader(override: cookies) : ""
        if !header.isEmpty {
            request.setValue(header, forHTTPHeaderField: "Cookie")
        }
        let started = Date()
        do {
            let key = "\(url.absoluteString)#ck:\(Self.cookieFingerprint(header))"
            let (data, http) = try await fetchShared(key: key, request: request)
            guard (200..<300).contains(http.statusCode) else { throw APIError.http(http.statusCode) }
            // 直接返回真实响应：扫码登录 / cookie 续期要从 Set-Cookie 里取凭证，
            // 任何重建（哪怕只是把 headerFields 清空）都会让凭证凭空消失。
            Self.logRequest(path, started: started, status: http.statusCode)
            return (data, http)
        } catch {
            Self.logRequest(path, started: started, error: error)
            throw error
        }
    }

    /// 裸 POST 表单请求：返回原始响应体与 HTTPURLResponse（供 cookie 续期提取 Set-Cookie 使用）。
    func rawPostForm(path: String,
                     base: URL = APIConstants.apiBase,
                     form: [String: String],
                     cookies: BiliCookies? = nil) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: base.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue(APIConstants.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(APIConstants.referer, forHTTPHeaderField: "Referer")
        request.setValue("https://www.bilibili.com", forHTTPHeaderField: "Origin")
        let body = form
            .sorted { $0.key < $1.key }
            .map { "\(Self.encodeFormValue($0.key))=\(Self.encodeFormValue($0.value))" }
            .joined(separator: "&")
        request.httpBody = Data(body.utf8)
        let header = Self.isTrustedBiliURL(request.url) ? mergedCookieHeader(override: cookies) : ""
        if !header.isEmpty {
            request.setValue(header, forHTTPHeaderField: "Cookie")
        }
        let started = Date()
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw APIError.invalidResponse }
            guard (200..<300).contains(http.statusCode) else { throw APIError.http(http.statusCode) }
            Self.logRequest(path, started: started, status: http.statusCode)
            return (data, http)
        } catch {
            Self.logRequest(path, started: started, error: error)
            throw error
        }
    }

    /// POST 表单请求（用于观看进度上报等），只校验 code/message。
    ///
    /// - Parameter wbi: 是否给表单参数补 WBI 签名（`w_rid` / `wts`）。
    ///   网页端的点赞/投币/三连这类**写操作**都会签（见 `WBISigner`）；
    ///   不签的请求在风控看来来源不明，账号一旦被标记就会持续返回
    ///   -403 / -401 这类风控码——而同样的请求换个没被标记的账号却能成功。
    func postForm(path: String,
                  base: URL = APIConstants.apiBase,
                  form: [String: String],
                  wbi: Bool = false) async throws {
        var request = URLRequest(url: base.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue(APIConstants.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(APIConstants.referer, forHTTPHeaderField: "Referer")
        request.setValue("https://www.bilibili.com", forHTTPHeaderField: "Origin")
        // 签名必须在拼 body 之前做：签名结果里多出 `w_rid` / `wts` 两个字段
        let form = wbi ? try await WBISigner.shared.sign(form) : form
        let body = form
            .sorted { $0.key < $1.key }
            .map { "\(Self.encodeFormValue($0.key))=\(Self.encodeFormValue($0.value))" }
            .joined(separator: "&")
        request.httpBody = Data(body.utf8)
        let cookieSnapshot = Self.isTrustedBiliURL(request.url) ? effectiveCookieHeader : ""
        if !cookieSnapshot.isEmpty {
            request.setValue(cookieSnapshot, forHTTPHeaderField: "Cookie")
        }

        let started = Date()
        do {
            let status = try await Self.expectSuccess(request, on: session)
            Self.logRequest(path, started: started, status: status)
        } catch {
            Self.logRequest(path, started: started, error: error)
            throw error
        }
    }

    /// POST 表单并解码返回的 `data` 载荷（如发表评论返回新评论对象）。
    func postForm<T: Decodable>(path: String,
                                base: URL = APIConstants.apiBase,
                                form: [String: String],
                                wbi: Bool = false) async throws -> T {
        var request = URLRequest(url: base.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue(APIConstants.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(APIConstants.referer, forHTTPHeaderField: "Referer")
        request.setValue("https://www.bilibili.com", forHTTPHeaderField: "Origin")
        let signed = wbi ? try await WBISigner.shared.sign(form) : form
        let body = signed
            .sorted { $0.key < $1.key }
            .map { "\(Self.encodeFormValue($0.key))=\(Self.encodeFormValue($0.value))" }
            .joined(separator: "&")
        request.httpBody = Data(body.utf8)
        let cookieSnapshot = Self.isTrustedBiliURL(request.url) ? effectiveCookieHeader : ""
        if !cookieSnapshot.isEmpty {
            request.setValue(cookieSnapshot, forHTTPHeaderField: "Cookie")
        }

        let started = Date()
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw APIError.invalidResponse }
            guard (200..<300).contains(http.statusCode) else { throw APIError.http(http.statusCode) }
            let envelope: BiliEnvelope<T>
            do {
                envelope = try Self.snakeCaseDecoder.decode(BiliEnvelope<T>.self, from: data)
            } catch {
                throw APIError.decoding("\(error)")
            }
            if envelope.code != 0 {
                throw APIError.biz(code: envelope.code, message: envelope.message)
            }
            guard let payload = envelope.data else { throw APIError.invalidResponse }
            Self.logRequest(path, started: started, status: http.statusCode)
            return payload
        } catch {
            Self.logRequest(path, started: started, error: error)
            throw error
        }
    }

    /// POST JSON 请求（动态点赞等），只校验 code/message。
    func postJSON(path: String,
                  base: URL = APIConstants.apiBase,
                  json: [String: Any],
                  query: [String: String] = [:]) async throws {
        let url = try Self.buildURL(base: base, path: path, query: query)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(APIConstants.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(APIConstants.referer, forHTTPHeaderField: "Referer")
        request.setValue("https://www.bilibili.com", forHTTPHeaderField: "Origin")
        request.httpBody = try JSONSerialization.data(withJSONObject: json, options: [])
        let cookieSnapshot = Self.isTrustedBiliURL(url) ? effectiveCookieHeader : ""
        if !cookieSnapshot.isEmpty {
            request.setValue(cookieSnapshot, forHTTPHeaderField: "Cookie")
        }

        let started = Date()
        do {
            let status = try await Self.expectSuccess(request, on: session)
            Self.logRequest(path, started: started, status: status)
        } catch {
            Self.logRequest(path, started: started, error: error)
            throw error
        }
    }

    /// POST 类请求共用的收尾：校验 HTTP 状态与 envelope 里的 `code`，返回 HTTP 状态码供日志记录。
    private static func expectSuccess(_ request: URLRequest, on session: URLSession) async throws -> Int {
        struct EmptyEnvelope: Decodable {
            let code: Int
            let message: String
        }

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw APIError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else { throw APIError.http(http.statusCode) }

        let envelope: EmptyEnvelope
        do {
            envelope = try plainDecoder.decode(EmptyEnvelope.self, from: data)
        } catch {
            throw APIError.decoding("\(error)")
        }
        guard envelope.code == 0 else {
            throw APIError.biz(code: envelope.code, message: envelope.message)
        }
        return http.statusCode
    }

    /// 请求日志：成功走 `.debug`（release 下默认不落盘），失败走 `.error`。
    /// 只记路径，不记带 WBI 签名和 access_key 的完整 URL。
    private static func logRequest(_ path: String,
                                   started: Date,
                                   status: Int? = nil,
                                   error: Error? = nil) {
        let ms = Int(Date().timeIntervalSince(started) * 1000)
        guard let error else {
            AppLog.network.debug("请求完成", metadata: ["path": "\(path)", "ms": "\(ms)", "status": "\(status ?? 0)"])
            return
        }
        // 取消是页面切换、任务作废的常规结果，不是故障；压到 debug 免得淹没真正的失败。
        if let urlError = error as? URLError, urlError.code == .cancelled {
            AppLog.network.debug("请求取消", metadata: ["path": "\(path)", "ms": "\(ms)"])
        } else {
            AppLog.network.error("请求失败", metadata: ["path": "\(path)", "ms": "\(ms)", "error": "\(describe(error))"])
        }
    }

    /// 错误的简短描述。不能直接用 `"\(error)"`——`URLError` 的 userInfo 里带着
    /// 完整 URL（含 WBI 签名与查询参数），那些不该进日志。
    private static func describe(_ error: Error) -> String {
        if let apiError = error as? APIError {
            return apiError.errorDescription ?? "APIError"
        }
        if let urlError = error as? URLError {
            return "URLError(\(urlError.code.rawValue)) \(urlError.localizedDescription)"
        }
        let nsError = error as NSError
        return "\(nsError.domain)#\(nsError.code)"
    }

    /// RFC 3986 表单值编码：确保 `&`、`=`、`+`、`?`、`/` 等分隔符被正确转义。
    private static let formAllowedCharacters: CharacterSet = {
        var set = CharacterSet.alphanumerics
        set.insert(charactersIn: "-._~")
        return set
    }()

    private static func encodeFormValue(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: formAllowedCharacters) ?? value
    }

    /// 拉取 CDN 媒体分片（仅带 Referer / UA / Range，绝不向 CDN/PCDN 节点发送账号 Cookie）。
    func streamData(from url: URL, range: String? = nil) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url)
        request.setValue(APIConstants.referer, forHTTPHeaderField: "Referer")
        request.setValue(APIConstants.userAgent, forHTTPHeaderField: "User-Agent")
        if let range {
            request.setValue("bytes=\(range)", forHTTPHeaderField: "Range")
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else {
            throw APIError.http((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        return (data, http)
    }

}

