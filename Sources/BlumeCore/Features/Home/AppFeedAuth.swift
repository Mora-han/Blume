import CoreImage
import CryptoKit
import Foundation
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - 推荐来源选项（网页端 / App 端）

enum RecommendSource: String, CaseIterable, Identifiable, Sendable {
    case web
    case app

    static let storageKey = "recommendFeedSource"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .web: "网页端"
        case .app: "App 端"
        }
    }

    static var current: RecommendSource {
        RecommendSource(rawValue: UserDefaults.standard.string(forKey: storageKey) ?? "") ?? .web
    }
}

// MARK: - AV → BV 编码器（官方最新 2024+ 规范）

enum BiliAVBV {
    static func av2bv(_ aid: Int) -> String {
        BVid.from(aid: aid) ?? ""
    }
}

// MARK: - B 站 TV / App 接口签名器

enum AppAPISigner {
    static let tvAppKey = "4409e2ce8ffd12b8"
    static let tvAppSec = "59b43e04ad6965f34319062b478f83dd"

    static let androidAppKey = "1d8b6e7d45233436"
    static let androidAppSec = "560c52ccd288fed045859ed18bffd973"

    private static let rfc3986Allowed: CharacterSet = {
        var set = CharacterSet.alphanumerics
        set.insert(charactersIn: "-._~")
        return set
    }()

    static func percentEncode(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: rfc3986Allowed) ?? value
    }

    static func signedQuery(_ params: [String: String], appSec: String) -> String {
        let sorted = params.sorted { $0.key < $1.key }
        let base = sorted.map { "\(percentEncode($0.key))=\(percentEncode($0.value))" }.joined(separator: "&")
        let digest = Insecure.MD5.hash(data: Data((base + appSec).utf8))
        let sign = digest.map { String(format: "%02x", $0) }.joined()
        return "\(base)&sign=\(sign)"
    }
}

// MARK: - App 端推荐授权凭证存储（与 Web Cookie 登录完全隔离）

@MainActor
final class AppFeedAuthStore: ObservableObject {
    static let shared = AppFeedAuthStore()

    private struct TokenPayload: Codable {
        let accessToken: String
        let refreshToken: String?
        let mid: Int?
        let savedAt: Date
    }

    enum PollResult: Sendable {
        case waiting
        case scanned
        case expired
        case success(accessToken: String, refreshToken: String?, mid: Int?)
    }

    @Published private(set) var accessKey: String?
    @Published private(set) var authorizedMid: Int?

    var isAuthorized: Bool {
        !(accessKey ?? "").isEmpty
    }

    private static let authSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCache = nil
        config.timeoutIntervalForRequest = 15
        return URLSession(configuration: config)
    }()

    private static var tokenFileURL: URL {
        let fm = FileManager.default
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        let bundle = Bundle.main.bundleIdentifier ?? "Blume"
        let dir = support.appendingPathComponent(bundle, isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return dir.appendingPathComponent("app_feed_token.json")
    }

    private init() {
        load()
    }

    private func load() {
        guard let data = try? Data(contentsOf: Self.tokenFileURL),
              let payload = try? JSONDecoder().decode(TokenPayload.self, from: data),
              !payload.accessToken.isEmpty else {
            return
        }
        accessKey = payload.accessToken
        authorizedMid = payload.mid
    }

    func save(accessToken: String, refreshToken: String?, mid: Int?) {
        accessKey = accessToken
        authorizedMid = mid
        let payload = TokenPayload(accessToken: accessToken,
                                   refreshToken: refreshToken,
                                   mid: mid,
                                   savedAt: Date())
        guard let data = try? JSONEncoder().encode(payload) else { return }
        let url = Self.tokenFileURL
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        let tmpURL = dir.appendingPathComponent(".app-feed-\(UUID().uuidString).tmp")
        let fd = open(tmpURL.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { return }
        var committed = false
        defer {
            close(fd)
            if !committed { try? FileManager.default.removeItem(at: tmpURL) }
        }
        let ok = data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var offset = 0
            while offset < raw.count {
                let n = write(fd, base.advanced(by: offset), raw.count - offset)
                if n <= 0 {
                    if errno == EINTR { continue }
                    return false
                }
                offset += n
            }
            return true
        }
        guard ok else { return }
        #if os(iOS)
        try? (tmpURL as NSURL).setResourceValue(
            URLFileProtection.completeUntilFirstUserAuthentication,
            forKey: .fileProtectionKey
        )
        #endif
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutable = tmpURL
        try? mutable.setResourceValues(values)
        if rename(tmpURL.path, url.path) == 0 {
            committed = true
        }
    }

    func clear() {
        accessKey = nil
        authorizedMid = nil
        try? FileManager.default.removeItem(at: Self.tokenFileURL)
    }

    // MARK: - TV 端扫码授权（获取标准 access_key）

    func requestQRCode() async throws -> (url: String, authCode: String) {
        struct Response: Decodable {
            let code: Int
            let message: String?
            let data: Body?
            struct Body: Decodable {
                let url: String
                let authCode: String
            }
        }
        let params: [String: String] = [
            "appkey": AppAPISigner.tvAppKey,
            "local_id": "0",
            "ts": "\(Int(Date().timeIntervalSince1970))",
        ]
        let body = AppAPISigner.signedQuery(params, appSec: AppAPISigner.tvAppSec)
        var req = URLRequest(url: URL(string: "https://passport.bilibili.com/x/passport-tv-login/qrcode/auth_code")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue(APIConstants.userAgent, forHTTPHeaderField: "User-Agent")
        req.httpBody = Data(body.utf8)

        let (data, response) = try await Self.authSession.data(for: req)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw APIError.http((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        let decoded = try JSONDecoder.biliDecoder.decode(Response.self, from: data)
        guard decoded.code == 0, let qr = decoded.data else {
            throw APIError.biz(code: decoded.code, message: decoded.message ?? "获取授权二维码失败")
        }
        return (qr.url, qr.authCode)
    }

    func pollQRCode(authCode: String) async throws -> PollResult {
        struct Response: Decodable {
            let code: Int
            let message: String?
            let data: Body?
            struct Body: Decodable {
                let accessToken: String?
                let refreshToken: String?
                let mid: Int?
            }
        }
        let params: [String: String] = [
            "appkey": AppAPISigner.tvAppKey,
            "auth_code": authCode,
            "local_id": "0",
            "ts": "\(Int(Date().timeIntervalSince1970))",
        ]
        let body = AppAPISigner.signedQuery(params, appSec: AppAPISigner.tvAppSec)
        var req = URLRequest(url: URL(string: "https://passport.bilibili.com/x/passport-tv-login/qrcode/poll")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue(APIConstants.userAgent, forHTTPHeaderField: "User-Agent")
        req.httpBody = Data(body.utf8)

        let (data, response) = try await Self.authSession.data(for: req)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw APIError.http((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        let decoded = try JSONDecoder.biliDecoder.decode(Response.self, from: data)
        switch decoded.code {
        case 0:
            guard let token = decoded.data?.accessToken, !token.isEmpty else {
                throw APIError.invalidResponse
            }
            return .success(accessToken: token, refreshToken: decoded.data?.refreshToken, mid: decoded.data?.mid)
        case 86039:
            return .waiting
        case 86090:
            return .scanned
        case 86038:
            return .expired
        default:
            throw APIError.biz(code: decoded.code, message: decoded.message ?? "轮询失败")
        }
    }
}

private extension JSONDecoder {
    static let biliDecoder: JSONDecoder = {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }()
}

// MARK: - 原生扫码授权弹窗（获取 App 端个性化推荐所需的 access_key）

struct AppFeedAuthView: View {
    @ObservedObject private var store = AppFeedAuthStore.shared
    @Environment(\.dismiss) private var dismiss

    var onAuthorized: (() -> Void)? = nil

    @State private var qrImage: PlatformImage?
    @State private var statusText = "正在获取授权二维码…"
    @State private var isExpired = false
    @State private var pollTask: Task<Void, Never>?

    private static let ciContext = CIContext()

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                Text("授权 App 端推荐")
                    .font(.title3.bold())

                Text("使用手机哔哩哔哩 App 扫码授权，即可拉取与官方 App 一致的个性化推荐流（不影响原有网页端登录状态）。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 12)

                ZStack {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(Color.white)
                        .frame(width: 220, height: 220)
                        .shadow(color: .black.opacity(0.08), radius: 10, y: 4)

                    if let qrImage {
                        platformImage(qrImage)
                            .interpolation(.none)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 192, height: 192)
                            .opacity(isExpired ? 0.25 : 1)
                    } else {
                        ProgressView()
                    }

                    if isExpired {
                        Button("刷新二维码") {
                            startAuth()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }

                Text(statusText)
                    .font(.callout)
                    .foregroundStyle(.secondary)

                Spacer(minLength: 8)
            }
            .padding(24)
            .frame(minWidth: 320, maxWidth: 400)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        startAuth()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel("刷新二维码")
                }
            }
        }
        .onAppear { startAuth() }
        .onDisappear { pollTask?.cancel() }
    }

    @ViewBuilder
    private func platformImage(_ image: PlatformImage) -> Image {
        #if os(macOS)
        Image(nsImage: image)
        #else
        Image(uiImage: image)
        #endif
    }

    private func startAuth() {
        pollTask?.cancel()
        qrImage = nil
        isExpired = false
        statusText = "正在获取授权二维码…"

        pollTask = Task { @MainActor in
            do {
                let (urlString, authCode) = try await store.requestQRCode()
                guard !Task.isCancelled else { return }
                qrImage = Self.makeQRImage(from: urlString)
                statusText = "请打开手机哔哩哔哩 App 扫码确认"

                var transientFailures = 0
                while !Task.isCancelled {
                    try await Task.sleep(for: .seconds(2))
                    guard !Task.isCancelled else { return }
                    let result: AppFeedAuthStore.PollResult
                    do {
                        result = try await store.pollQRCode(authCode: authCode)
                        transientFailures = 0
                    } catch is CancellationError {
                        return
                    } catch let urlErr as URLError where urlErr.code == .cancelled {
                        return
                    } catch {
                        transientFailures += 1
                        if transientFailures >= 5 { throw error }
                        statusText = "网络波动，正在重试（\(transientFailures)/5）…"
                        continue
                    }
                    guard !Task.isCancelled else { return }
                    switch result {
                    case .waiting:
                        continue
                    case .scanned:
                        statusText = "已扫码，请在手机上点击确认"
                    case .expired:
                        isExpired = true
                        statusText = "二维码已过期，请刷新"
                        return
                    case .success(let accessToken, let refreshToken, let mid):
                        store.save(accessToken: accessToken, refreshToken: refreshToken, mid: mid)
                        statusText = "授权成功"
                        onAuthorized?()
                        dismiss()
                        return
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                statusText = "授权失败：\(error.localizedDescription)"
            }
        }
    }

    private static func makeQRImage(from string: String) -> PlatformImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(string.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        guard let cg = ciContext.createCGImage(scaled, from: scaled.extent) else { return nil }
        #if os(macOS)
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        #else
        return UIImage(cgImage: cg)
        #endif
    }
}
