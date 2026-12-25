import Foundation
import Security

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
    /// B 站公开的 Web 端 Cookie 刷新 RSA-OAEP-SHA256 公钥（DER SPKI Base64）。
    private static let correspondPublicKeyBase64 =
        "MIGfMA0GCSqGSIb3DQEBAQUAA4GNADCBiQKBgQDLgd2OAkcGVtoE3ThUREbio0Eg"
        + "Uc/prcajMKXvkCKFCWhJYJcLkcM2DKKcSeFpD/j6Boy538YXnR6VhcuUJOhH2x71"
        + "nzPjfdTcqMz7djHum0qPZA0AyCBDABUqCrfNgCiJ00Ra7GmRj+YCK1NJEuewlb40"
        + "JNrRuoEUXpabUzGB8QIDAQAB"

    private static let wwwBase = URL(string: "https://www.bilibili.com")!

    /// 标准 4 步 Cookie 续期流程（`cookie/info` → RSA-OAEP `correspondPath` →
    /// `POST /cookie/refresh` → `POST /confirm/refresh`）。
    ///
    /// 失败不抛给 UI：返回 nil 表示「无需续期或这次没续上」，调用方保持现有凭证继续用。
    static func refreshCookies(_ current: BiliCookies, force: Bool = false) async -> BiliCookies? {
        guard let oldToken = current.refreshToken, !oldToken.isEmpty,
              let csrf = current.biliJct, !csrf.isEmpty else { return nil }

        // 1) 查询是否需要刷新，并获取服务端毫秒时间戳
        struct CookieInfoEnvelope: Decodable {
            struct Payload: Decodable {
                let refresh: Bool?
                let timestamp: Int64?
            }
            let code: Int
            let data: Payload?
        }

        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase

        var timestampMs = Int64(Date().timeIntervalSince1970 * 1000)
        if let (infoData, _) = try? await APIClient.shared.rawGet(
            path: "/x/passport-login/web/cookie/info",
            base: APIConstants.passportBase,
            query: ["csrf": csrf],
            cookies: current
        ), let info = try? decoder.decode(CookieInfoEnvelope.self, from: infoData),
           info.code == 0, let payload = info.data {
            if let ts = payload.timestamp, ts > 0 { timestampMs = ts }
            if !force && payload.refresh != true && !current.needsRenewal {
                return nil
            }
        } else if !force && !current.needsRenewal {
            return nil
        }

        // 2) 本地用原生 Security RSA-OAEP-SHA256 计算 correspondPath，并拉取 refresh_csrf
        guard let correspondPath = makeCorrespondPath(timestampMs: timestampMs),
              let (htmlData, _) = try? await APIClient.shared.rawGet(
                  path: "/correspond/1/\(correspondPath)",
                  base: wwwBase,
                  cookies: current
              ),
              let html = String(data: htmlData, encoding: .utf8),
              let refreshCSRF = extractRefreshCSRF(from: html) else {
            return nil
        }

        // 3) POST 正式换取新 Cookie 与新 refresh_token
        guard let (refreshData, response) = try? await APIClient.shared.rawPostForm(
            path: "/x/passport-login/web/cookie/refresh",
            base: APIConstants.passportBase,
            form: [
                "csrf": csrf,
                "refresh_csrf": refreshCSRF,
                "source": "main_web",
                "refresh_token": oldToken,
            ],
            cookies: current
        ) else { return nil }

        struct RefreshEnvelope: Decodable {
            struct Payload: Decodable {
                let status: Int?
                let message: String?
                let refreshToken: String?
            }
            let code: Int
            let data: Payload?
        }
        guard let envelope = try? decoder.decode(RefreshEnvelope.self, from: refreshData),
              envelope.code == 0 else { return nil }

        let fresh = BiliCookies.parse(from: response, refreshToken: envelope.data?.refreshToken)
        guard !fresh.isEmpty else { return nil }
        let merged = current.merging(fresh)

        // 4) 使用新 Cookie 确认刷新，使旧 refresh_token 失效（官方协议要求）
        if let newCSRF = merged.biliJct, !newCSRF.isEmpty {
            _ = try? await APIClient.shared.rawPostForm(
                path: "/x/passport-login/web/confirm/refresh",
                base: APIConstants.passportBase,
                form: [
                    "csrf": newCSRF,
                    "refresh_token": oldToken,
                ],
                cookies: merged
            )
        }
        return merged
    }

    private static func makeCorrespondPath(timestampMs: Int64) -> String? {
        guard let spki = Data(base64Encoded: correspondPublicKeyBase64) else { return nil }
        let attrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPublic,
        ]
        guard let key = SecKeyCreateWithData(spki as CFData, attrs as CFDictionary, nil) else {
            return nil
        }
        let message = Data("refresh_\(timestampMs)".utf8)
        guard let encrypted = SecKeyCreateEncryptedData(
            key, .rsaEncryptionOAEPSHA256, message as CFData, nil
        ) as Data? else {
            return nil
        }
        return encrypted.map { String(format: "%02x", $0) }.joined()
    }

    private static func extractRefreshCSRF(from html: String) -> String? {
        guard let range = html.range(of: #"<div id="1-name">([^<]+)</div>"#, options: .regularExpression) else {
            return nil
        }
        let match = html[range]
        guard let start = match.range(of: ">")?.upperBound,
              let end = match.range(of: "</div>")?.lowerBound,
              start < end else { return nil }
        let token = match[start..<end].trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : token
    }
}
