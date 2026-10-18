import Foundation

/// B 站登录凭证。
///
/// 只保留真正参与请求的字段，并保证解析/拼接是**唯一实现**：
/// 之前同一份 cookie 在 `headerValue`、播放器、`APIClient` 三处各自拼字符串，
/// 字段一多就容易某条链路漏掉（例如过期判断读错分段），这类问题在登录态上
/// 表现为「明明登录了，某些接口却说未登录」。
public struct BiliCookies: Codable, Equatable {
    public var sessdata: String?
    public var biliJct: String?
    public var dedeUserID: String?
    public var dedeUserIDCkMd5: String?

    /// 续期用的 token（`/x/passport-login/web/cookie/refresh` 需要它）。
    public var refreshToken: String?

    /// 登录态是否成立：只认 SESSDATA（B 站所有身份接口都靠它）。
    public var isEmpty: Bool {
        guard let sessdata else { return true }
        return sessdata.isEmpty
    }

    /// 请求头里的 Cookie 值。
    public var headerValue: String {
        var parts: [String] = []
        if let v = sessdata, !v.isEmpty { parts.append("SESSDATA=\(v)") }
        if let v = biliJct, !v.isEmpty { parts.append("bili_jct=\(v)") }
        if let v = dedeUserID, !v.isEmpty { parts.append("DedeUserID=\(v)") }
        if let v = dedeUserIDCkMd5, !v.isEmpty { parts.append("DedeUserID__ckMd5=\(v)") }
        return parts.joined(separator: "; ")
    }

    /// SESSDATA 里的过期时间（Unix 秒）。
    ///
    /// 真实结构是 `SESSDATA=<base64 载荷>,<过期时间戳>,<校验串>`（客户端拿到的值里
    /// 逗号常被编码成 `%2C`）。**过期时间在中间那一段**——早先的实现取「最后一个逗号
    /// 之后」，拿到的是校验串，解析失败后返回「未过期」，于是续期逻辑永远不会触发，
    /// 凭证真的过期时就表现为突然掉登录。
    public var sessdataExpiry: Date? {
        guard let raw = sessdata else { return nil }
        let decoded = raw.removingPercentEncoding ?? raw
        let parts = decoded.split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count >= 2,
              let seconds = TimeInterval(parts[1].trimmingCharacters(in: .whitespaces)),
              seconds > 0 else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    /// 是否已过期（拿不到过期时间时按「未过期」处理：不确定就别乱刷）。
    public var isExpired: Bool {
        guard let expiry = sessdataExpiry else { return false }
        return Date() >= expiry
    }

    /// 是否临近过期（提前 3 天续期，留足重试余地）。
    public var needsRenewal: Bool {
        guard let expiry = sessdataExpiry else { return false }
        return expiry.timeIntervalSinceNow < 3 * 24 * 3600
    }

    /// 用服务端返回的新凭证覆盖旧值（响应里没出现的字段保留）。
    public func merging(_ fresh: BiliCookies) -> BiliCookies {
        var merged = self
        if let v = fresh.sessdata, !v.isEmpty { merged.sessdata = v }
        if let v = fresh.biliJct, !v.isEmpty { merged.biliJct = v }
        if let v = fresh.dedeUserID, !v.isEmpty { merged.dedeUserID = v }
        if let v = fresh.dedeUserIDCkMd5, !v.isEmpty { merged.dedeUserIDCkMd5 = v }
        if let v = fresh.refreshToken, !v.isEmpty { merged.refreshToken = v }
        return merged
    }

    /// 从 HTTP 响应头解析（登录/续期接口都用 Set-Cookie 下发凭证）。
    public static func parse(from response: HTTPURLResponse, refreshToken: String?) -> BiliCookies {
        var fields: [String: String] = [:]
        for (key, value) in response.allHeaderFields {
            fields[(key as? String) ?? String(describing: key)] = String(describing: value)
        }
        let domain = response.url ?? URL(string: "https://passport.bilibili.com")!
        let cookies = HTTPCookie.cookies(withResponseHeaderFields: fields, for: domain)

        var result = BiliCookies()
        for cookie in cookies {
            switch cookie.name {
            case "SESSDATA": result.sessdata = cookie.value
            case "bili_jct": result.biliJct = cookie.value
            case "DedeUserID": result.dedeUserID = cookie.value
            case "DedeUserID__ckMd5": result.dedeUserIDCkMd5 = cookie.value
            default: break
            }
        }
        result.refreshToken = refreshToken
        return result
    }
}
