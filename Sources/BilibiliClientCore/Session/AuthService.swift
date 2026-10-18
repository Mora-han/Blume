import Foundation

enum QRStatus {
    case waiting
    case scanned
    case expired
    case success(BiliCookies)
}

enum AuthService {
    /// 申请二维码，返回扫码 key 与二维码内容 URL。
    static func generateQR() async throws -> (key: String, url: URL) {
        struct Payload: Decodable {
            let url: String
            let qrcodeKey: String
        }

        let payload: Payload = try await APIClient.shared.get(
            "/x/passport-login/web/qrcode/generate",
            base: APIConstants.passportBase
        )
        guard let url = URL(string: payload.url) else { throw APIError.invalidResponse }
        return (payload.qrcodeKey, url)
    }

    /// 轮询扫码状态。登录成功后 cookie 在响应头里，需要从 HTTPURLResponse 提取。
    static func poll(key: String) async throws -> QRStatus {
        struct Payload: Decodable {
            let url: String?
            let refreshToken: String?
            let code: Int
        }

        let (data, response) = try await APIClient.shared.rawGet(
            path: "/x/passport-login/web/qrcode/poll",
            base: APIConstants.passportBase,
            query: ["qrcode_key": key]
        )

        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        struct Envelope: Decodable {
            let data: Payload?
        }

        guard let envelope = try? decoder.decode(Envelope.self, from: data),
              let payload = envelope.data else {
            throw APIError.decoding("二维码响应解析失败")
        }

        switch payload.code {
        case 0:
            let cookies = BiliCookies.parse(from: response, refreshToken: payload.refreshToken)
            return .success(cookies)
        case 86090:
            return .scanned
        case 86038:
            return .expired
        default:
            return .waiting
        }
    }
}

extension AuthService {
    /// 用 `refresh_token` 换一套新的 cookie。
    ///
    /// B 站的 SESSDATA 有有效期（通常 180 天，实际更短）。**不续期的话，到期后
    /// 不管怎么持久化都会掉登录**——这是「登录态又掉了」的第二个根因，与钥匙串无关。
    ///
    /// 接口：`GET /x/passport-login/web/cookie/refresh`，需要 cookie 里的
    /// `refresh_token` 与 `bili_jct`（CSRF）。返回的新 cookie 同样在 Set-Cookie 里，
    /// 同时会给一个新的 `refresh_token`（旧的随即失效，必须存新的）。
    ///
    /// 失败不抛给 UI：返回 nil 表示「这次没续上」，调用方保持现有凭证继续用。
    static func refreshCookies(_ current: BiliCookies) async -> BiliCookies? {
        guard let token = current.refreshToken, !token.isEmpty,
              let csrf = current.biliJct, !csrf.isEmpty else { return nil }

        let query = [
            "csrf": csrf,
            "refresh_token": token,
            "source": "main-fe-header",
        ]
        guard let (data, response) = try? await APIClient.shared.rawGet(
            path: "/x/passport-login/web/cookie/refresh",
            base: APIConstants.passportBase,
            query: query,
            cookies: current
        ) else { return nil }

        struct Payload: Decodable {
            let refreshToken: String?
            let status: Int?
            let code: Int
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        struct Envelope: Decodable { let data: Payload? }
        guard let envelope = try? decoder.decode(Envelope.self, from: data),
              let payload = envelope.data,
              payload.code == 0 else { return nil }

        let fresh = BiliCookies.parse(from: response, refreshToken: payload.refreshToken)
        // 续期接口没返回 SESSDATA 视为失败（否则会把好凭证清空）
        guard !fresh.isEmpty else { return nil }
        return current.merging(fresh)
    }
}
