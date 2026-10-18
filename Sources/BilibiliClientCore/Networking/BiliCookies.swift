import Foundation

struct BiliCookies: Codable, Equatable {
    var sessdata: String?
    var biliJct: String?
    var dedeUserID: String?
    var dedeUserIDCkMd5: String?
    var refreshToken: String?

    var isEmpty: Bool {
        sessdata?.isEmpty ?? true
    }

    var headerValue: String {
        var parts: [String] = []
        if let v = sessdata, !v.isEmpty { parts.append("SESSDATA=\(v)") }
        if let v = biliJct, !v.isEmpty { parts.append("bili_jct=\(v)") }
        if let v = dedeUserID, !v.isEmpty { parts.append("DedeUserID=\(v)") }
        if let v = dedeUserIDCkMd5, !v.isEmpty { parts.append("DedeUserID__ckMd5=\(v)") }
        return parts.joined(separator: "; ")
    }

    /// SESSDATA 是否已经过期。
    ///
    /// SESSDATA 的值形如 `<payload>%2C<过期时间戳>`（`%2C` 是逗号），第二段是 Unix 秒。
    /// 拿不到过期时间时返回 `false`（不确定就不主动刷新，避免把好凭证换坏）。
    var sessdataExpired: Bool {
        guard let raw = sessdata,
              let decoded = raw.removingPercentEncoding,
              let comma = decoded.lastIndex(of: ","),
              let expires = TimeInterval(decoded[decoded.index(after: comma)...])
        else { return false }
        // 提前 1 小时刷新，避免在临界点掉线
        return Date().timeIntervalSince1970 > expires - 3600
    }

    /// 用刷新接口返回的 Set-Cookie 覆盖旧值（保留没出现在响应里的字段）。
    func merging(_ fresh: BiliCookies) -> BiliCookies {
        var merged = self
        if let v = fresh.sessdata, !v.isEmpty { merged.sessdata = v }
        if let v = fresh.biliJct, !v.isEmpty { merged.biliJct = v }
        if let v = fresh.dedeUserID, !v.isEmpty { merged.dedeUserID = v }
        if let v = fresh.dedeUserIDCkMd5, !v.isEmpty { merged.dedeUserIDCkMd5 = v }
        if let v = fresh.refreshToken, !v.isEmpty { merged.refreshToken = v }
        return merged
    }

    static func parse(from response: HTTPURLResponse, refreshToken: String?) -> BiliCookies {
        let headerFields = response.allHeaderFields.reduce(into: [String: String]()) { partial, kv in
            partial[(kv.key as? String) ?? String(describing: kv.key)] = String(describing: kv.value)
        }
        let domain = response.url ?? URL(string: "https://passport.bilibili.com")!
        let cookies = HTTPCookie.cookies(withResponseHeaderFields: headerFields, for: domain)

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
