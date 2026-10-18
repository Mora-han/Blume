import Foundation

#if os(iOS)
import UIKit
#endif

/// **iOS 15 ~ 17 专用登录引擎**（与主 App 的通用网络层完全隔离）。
///
/// ## 为什么需要独立一套
///
/// 通用网络层曾经把响应头丢掉：`fetchShared` 只回传 `(Data, Int)`，`rawGet` 又用
/// `headerFields: nil` 重建一个空响应。而扫码登录、cookie 续期的凭证**只存在于
/// `Set-Cookie` 响应头里**，走那条路等于永远拿不到凭证。
///
/// 那个根因已经在本版修掉（`APIClient.fetchShared` 现在原样带出真实
/// `HTTPURLResponse`，macOS 与新版 iOS 的登录/续期因此恢复正常）。这里仍然保留
/// 独立通道，原因是低版本系统上这条链路踩过的坑最多，而它自带三项更硬的保障，
/// 出问题时可以完全绕开通用层：
///
/// ## 设计要点
///
/// 1. **独立 URLSession**：`.ephemeral` + 自己的 cookie 存储，登录过程产生的
///    cookie 不会被 App 其它请求污染，也不会依赖全局状态；
/// 2. **直接读 `Set-Cookie`**：不做任何中间包装，`allHeaderFields` 原样解析；
/// 3. **内存 + 磁盘双写**：登录成功立刻落盘，之后冷启动只读盘；
/// 4. **不做隐式登出**：只有用户主动退出或用户自己删 App 才会清凭证；
/// 5. **平台无关的核心逻辑**：本文件里的解析/持久化在 iOS 15 与新版上都能跑，
///    但**只有 iOS 15 会启用它**（见 `PostLogin.engine`）。
enum LegacyLoginEngine {

    // MARK: - 对外结果

    /// 扫码阶段。
    enum QRStage {
        case waiting
        case scanned
        case expired
    }

    /// 轮询结果。
    enum PollResult {
        case pending(QRStage)
        case success(BiliCookies)
    }

    enum Failure: LocalizedError {
        case network(String)
        case invalidPayload(String)
        case noCredentialInResponse

        var errorDescription: String? {
            switch self {
            case .network(let detail): return "网络错误：\(detail)"
            case .invalidPayload(let detail): return "响应异常：\(detail)"
            case .noCredentialInResponse: return "登录成功但未拿到凭证（响应缺少 Set-Cookie）"
            }
        }
    }

    // MARK: - 独立会话

    /// 专用会话：与 `APIClient` 完全隔离。
    ///
    /// 用 `.ephemeral` 是为了拿到一个干净的 cookie 容器；登录产生的 cookie 我们
    /// **自己解析并持久化**，不依赖这个容器在进程结束后是否还在。
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 60
        config.httpShouldSetCookies = false          // 我们自己做持久化
        config.httpCookieAcceptPolicy = .never       // 不写系统 cookie 存储
        config.httpAdditionalHeaders = [
            "User-Agent": APIConstants.userAgent,
            "Referer": APIConstants.referer,
            "Accept": "application/json, text/plain, */*",
            "Accept-Language": "zh-CN,zh;q=0.9",
        ]
        return URLSession(configuration: config)
    }()

    /// 是否启用本引擎。
    ///
    /// 只在 iOS 15 ~ 17 启用：这段区间是历史上登录最容易掉的范围，独立通道已经
    /// 实机验证过；iOS 18+ 与 macOS 走修好后的通用链路（`AuthService`）。
    /// 两条链路共用同一份 `BiliCookies` 解析与持久化，行为一致。
    static var isEnabled: Bool {
        #if os(iOS)
        if #available(iOS 18.0, *) { return false }
        return true
        #else
        return false
        #endif
    }

    // MARK: - 二维码

    /// 申请登录二维码。
    static func requestQRCode() async throws -> (key: String, url: URL) {
        let (data, _) = try await perform(
            path: "/x/passport-login/web/qrcode/generate",
            query: [:],
            cookies: nil
        )

        struct Payload: Decodable {
            let url: String
            let qrcodeKey: String
        }
        struct Envelope: Decodable {
            let data: Payload?
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let envelope = try? decoder.decode(Envelope.self, from: data),
              let payload = envelope.data,
              let url = URL(string: payload.url),
              !payload.qrcodeKey.isEmpty else {
            throw Failure.invalidPayload("二维码数据不完整")
        }
        return (payload.qrcodeKey, url)
    }

    /// 轮询扫码状态。成功时**直接从响应头**解析凭证。
    static func poll(key: String) async throws -> PollResult {
        let (data, response) = try await perform(
            path: "/x/passport-login/web/qrcode/poll",
            query: ["qrcode_key": key],
            cookies: nil
        )

        struct Payload: Decodable {
            let code: Int
            let message: String?
            let refreshToken: String?
            let url: String?
        }
        struct Envelope: Decodable {
            let data: Payload?
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let envelope = try? decoder.decode(Envelope.self, from: data),
              let payload = envelope.data else {
            throw Failure.invalidPayload("扫码响应解析失败")
        }

        switch payload.code {
        case 0:
            // 凭证只在响应头里。这里读的是**原始** HTTPURLResponse，
            // 没有经过任何重建，所以 Set-Cookie 完整。
            let cookies = parseCookies(from: response, refreshToken: payload.refreshToken)
            guard !cookies.isEmpty else { throw Failure.noCredentialInResponse }
            return .success(cookies)
        case 86090:
            return .pending(.scanned)
        case 86038:
            return .pending(.expired)
        default:
            return .pending(.waiting)
        }
    }

    // MARK: - 凭证续期

    /// 用 refresh_token 续期。同样直接读响应头。
    static func renew(_ current: BiliCookies) async throws -> BiliCookies {
        guard let token = current.refreshToken, !token.isEmpty,
              let csrf = current.biliJct, !csrf.isEmpty else {
            throw Failure.invalidPayload("缺少续期所需字段")
        }
        let (data, response) = try await perform(
            path: "/x/passport-login/web/cookie/refresh",
            query: [
                "csrf": csrf,
                "refresh_token": token,
                "source": "main-fe-header",
            ],
            cookies: current
        )

        struct Payload: Decodable {
            let code: Int
            let refreshToken: String?
        }
        struct Envelope: Decodable {
            let data: Payload?
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let envelope = try? decoder.decode(Envelope.self, from: data),
              let payload = envelope.data,
              payload.code == 0 else {
            throw Failure.invalidPayload("续期被拒绝")
        }
        let fresh = parseCookies(from: response, refreshToken: payload.refreshToken)
        guard !fresh.isEmpty else { throw Failure.noCredentialInResponse }
        return current.merging(fresh)
    }

    // MARK: - 登录态校验

    /// 询问服务端「这个凭证能不能用」。
    ///
    /// 与主网络层的区别：这里**区分**了三种结果——
    /// - `.valid(uid)`：明确有效；
    /// - `.rejected`：服务端明确说未登录（-101）；
    /// - `.inconclusive`：网络错误 / 风控 / 其它状态码，**不可据此登出**。
    enum Validity {
        case valid(uid: Int, name: String)
        case rejected
        case inconclusive
    }

    static func checkValidity(_ cookies: BiliCookies) async -> Validity {
        do {
            let (data, _) = try await perform(
                path: "/x/web-interface/nav",
                query: [:],
                cookies: cookies
            )
            struct Payload: Decodable {
                let code: Int
                let data: NavPayload?
            }
            struct NavPayload: Decodable {
                let isLogin: Bool?
                let mid: Int?
                let uname: String?
            }
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            guard let payload = try? decoder.decode(Payload.self, from: data) else {
                return .inconclusive
            }
            if payload.code == -101 { return .rejected }
            guard payload.code == 0 else { return .inconclusive }
            // code == 0：以 isLogin 与 mid 为准
            if let isLogin = payload.data?.isLogin, isLogin == false { return .rejected }
            guard let mid = payload.data?.mid, mid > 0 else { return .rejected }
            return .valid(uid: mid, name: payload.data?.uname ?? "")
        } catch {
            return .inconclusive
        }
    }

    // MARK: - 底层请求

    /// 发一个请求并**同时返回原始响应**（含完整响应头）。
    private static func perform(path: String,
                                query: [String: String],
                                cookies: BiliCookies?) async throws -> (Data, HTTPURLResponse) {
        var components = URLComponents(
            url: APIConstants.passportBase.appendingPathComponent(path),
            resolvingAgainstBaseURL: false
        )!
        // nav 在 api 域，其余在 passport 域
        if path.hasPrefix("/x/web-interface/") {
            components = URLComponents(
                url: APIConstants.apiBase.appendingPathComponent(path),
                resolvingAgainstBaseURL: false
            )!
        }
        if !query.isEmpty {
            components.queryItems = query.sorted { $0.key < $1.key }
                .map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        guard let url = components.url else { throw Failure.network("URL 组装失败") }

        var request = URLRequest(url: url)
        if let cookies, !cookies.headerValue.isEmpty {
            request.setValue(cookies.headerValue, forHTTPHeaderField: "Cookie")
        }
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw Failure.network("非 HTTP 响应")
            }
            guard (200..<300).contains(http.statusCode) else {
                throw Failure.network("HTTP \(http.statusCode)")
            }
            return (data, http)
        } catch let failure as Failure {
            throw failure
        } catch {
            throw Failure.network(error.localizedDescription)
        }
    }

    // MARK: - Set-Cookie 解析

    /// 从原始响应头解析凭证。
    ///
    /// 解析实现统一收敛在 `BiliCookies.parse(from:refreshToken:)`（系统解析器 + 原文补扫），
    /// 这里只做转发：登录、续期、通用链路读的是同一份逻辑，不会出现「这条链路认得、
    /// 那条链路漏项」。
    static func parseCookies(from response: HTTPURLResponse, refreshToken: String?) -> BiliCookies {
        BiliCookies.parse(from: response, refreshToken: refreshToken)
    }
}
