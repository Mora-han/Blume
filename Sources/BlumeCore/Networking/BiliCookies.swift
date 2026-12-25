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
    ///
    /// **两层解析，确保不漏**：
    /// 1. `HTTPCookie.cookies(withResponseHeaderFields:for:)`——标准路径；
    /// 2. 再手工扫一遍 `Set-Cookie` 原文：`allHeaderFields` 会把重复的头合并，
    ///    服务端也可能用不规范的分隔符，系统解析器偶尔会漏项。漏掉一个 SESSDATA
    ///    就等于「登录成功但没登上」，所以这里以原文为准补齐。
    public static func parse(from response: HTTPURLResponse, refreshToken: String?) -> BiliCookies {
        var result = BiliCookies()

        var fields: [String: String] = [:]
        for (key, value) in response.allHeaderFields {
            fields[(key as? String) ?? String(describing: key)] = String(describing: value)
        }
        let domain = response.url ?? URL(string: "https://passport.bilibili.com")!
        for cookie in HTTPCookie.cookies(withResponseHeaderFields: fields, for: domain) {
            result.apply(name: cookie.name, value: cookie.value)
        }

        for (key, value) in response.allHeaderFields {
            let name = (key as? String) ?? String(describing: key)
            guard name.lowercased() == "set-cookie" else { continue }
            let header = String(describing: value)
            // 只补齐标准 HTTPCookie 解析器漏掉的字段（防止覆盖已正确解析的含逗号 SESSDATA，
            // 也避开前置 `SESSDATA=deleted` 清空头覆盖真实值）。
            if result.sessdata == nil || result.sessdata?.isEmpty == true,
               let found = fieldValue(named: "SESSDATA", inHeader: header) {
                result.apply(name: "SESSDATA", value: found)
            }
            if result.biliJct == nil || result.biliJct?.isEmpty == true,
               let found = fieldValue(named: "bili_jct", inHeader: header) {
                result.apply(name: "bili_jct", value: found)
            }
            if result.dedeUserID == nil || result.dedeUserID?.isEmpty == true,
               let found = fieldValue(named: "DedeUserID", inHeader: header) {
                result.apply(name: "DedeUserID", value: found)
            }
            if result.dedeUserIDCkMd5 == nil || result.dedeUserIDCkMd5?.isEmpty == true,
               let found = fieldValue(named: "DedeUserID__ckMd5", inHeader: header) {
                result.apply(name: "DedeUserID__ckMd5", value: found)
            }
        }

        result.refreshToken = refreshToken
        return result
    }

    /// 在 Set-Cookie 原文里取出 `name=` 后面的最后一个有效非空/非 `deleted` 值。
    /// 必须检查前置分隔符边界（避免 `foo_SESSDATA=` 误匹配），并跳过 `deleted` 清空头。
    private static func fieldValue(named name: String, inHeader header: String) -> String? {
        let needle = "\(name)="
        var searchStart = header.startIndex
        var candidate: String?

        while let range = header.range(of: needle, range: searchStart..<header.endIndex) {
            searchStart = range.upperBound

            // 校验前置边界：位于字符串开头，或紧跟 `;` / `,` / 空白
            if range.lowerBound > header.startIndex {
                let prev = header[header.index(before: range.lowerBound)]
                if prev != ";" && prev != "," && !prev.isWhitespace {
                    continue
                }
            }

            let rest = header[range.upperBound...]
            let raw = rest.prefix { $0 != ";" }
            // 若合并了多个 Set-Cookie，只在 `, <token>=` 边界截断（保留 SESSDATA 内部原始逗号）
            var str = String(raw)
            if let commaNext = str.range(of: #",\s*[A-Za-z0-9_.-]+="#, options: .regularExpression) {
                str = String(str[..<commaNext.lowerBound])
            }
            var value = str.trimmingCharacters(in: .whitespacesAndNewlines)
            if value.hasPrefix("\"") && value.hasSuffix("\"") && value.count >= 2 {
                value = String(value.dropFirst().dropLast())
            }
            guard !value.isEmpty, value.lowercased() != "deleted" else { continue }
            candidate = value
        }
        return candidate
    }

    private mutating func apply(name: String, value: String) {
        guard !value.isEmpty else { return }
        switch name {
        case "SESSDATA": sessdata = value
        case "bili_jct": biliJct = value
        case "DedeUserID": dedeUserID = value
        case "DedeUserID__ckMd5": dedeUserIDCkMd5 = value
        default: break
        }
    }
}
