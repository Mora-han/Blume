import CoreImage
#if os(macOS)
import AppKit
#else
import UIKit
import WebKit
#endif
import SwiftUI

struct LoginView: View {
    @EnvironmentObject private var session: SessionStore
    @Environment(\.dismiss) private var dismiss

    #if os(iOS)
    private enum LoginMode: Int, CaseIterable, Identifiable {
        case web = 0
        case qr = 1
        var id: Int { rawValue }
        var title: String { self == .web ? "网页登录" : "扫码登录" }
    }
    @State private var mode: LoginMode = AppPlatform.isPhone ? .web : .qr
    @State private var webReloadID = UUID()
    #endif

    @State private var qrImage: PlatformImage?
    @State private var qrURL: URL?
    @State private var statusText = "正在获取二维码…"
    @State private var pollTask: Task<Void, Never>?

    var body: some View {
        #if os(iOS)
        BiliModalNavigation {
            VStack(spacing: 0) {
                Picker("登录方式", selection: $mode) {
                    ForEach(LoginMode.allCases) { item in
                        Text(item.title).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                if mode == .web {
                    BiliWebLoginView(reloadID: webReloadID) { cookies in
                        completeLogin(with: cookies)
                    }
                    .ignoresSafeArea(edges: .bottom)
                } else {
                    ScrollView {
                        qrContent
                            .frame(maxWidth: .infinity)
                            .padding(.top, 16)
                    }
                }
            }
            .navigationTitle("登录哔哩哔哩")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        if mode == .web {
                            webReloadID = UUID()
                        } else {
                            refresh()
                        }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel("刷新")
                }
            }
        }
        .biliOnChange(of: mode) { _, newMode in
            if newMode == .qr {
                refresh()
            } else {
                pollTask?.cancel()
            }
        }
        .onAppear {
            if mode == .qr { refresh() }
        }
        .onDisappear { pollTask?.cancel() }
        #else
        qrContent
            .padding(28)
            .frame(minWidth: 300, idealWidth: 380, maxWidth: 380)
            .onAppear { refresh() }
            .onDisappear { pollTask?.cancel() }
        #endif
    }

    private var qrContent: some View {
        VStack(spacing: 18) {
            #if os(macOS)
            Text("扫码登录")
                .font(.title2.bold())
            #endif

            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(.white)
                    .frame(width: 224, height: 224)
                    .shadow(color: .black.opacity(0.15), radius: 12, y: 4)

                if let qrImage {
                    Image(platformImage: qrImage)
                        .resizable()
                        .interpolation(.none)
                        .frame(width: 200, height: 200)
                } else if statusText.contains("正在获取") {
                    ProgressView()
                } else {
                    Image(systemName: "arrow.clockwise.circle")
                        .font(.system(size: 40))
                        .foregroundStyle(.secondary)
                        .onTapGesture { refresh() }
                }
            }

            if AppPlatform.isPhone {
                Text("单台 iPhone 建议使用上方「网页登录」，或用另一台设备扫码。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 20)
            }

            Text(statusText)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            HStack(spacing: 12) {
                Button {
                    refresh()
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
                .disabled(statusText.contains("正在获取"))

                Button {
                    openInBrowser()
                } label: {
                    Label("浏览器打开", systemImage: "safari")
                }
                .disabled(qrURL == nil)

                #if os(macOS)
                Button("取消") {
                    dismiss()
                }
                #endif
            }
        }
    }

    private func completeLogin(with cookies: BiliCookies) {
        pollTask?.cancel()
        #if os(iOS)
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        #endif
        session.apply(cookies: cookies)
        dismiss()
    }

    private func refresh() {
        pollTask?.cancel()
        qrImage = nil
        qrURL = nil
        statusText = "正在获取二维码…"
        pollTask = Task { @MainActor in
            do {
                let result = try await Self.requestQRCode()
                try Task.checkCancellation()
                qrURL = result.url
                qrImage = QRGenerator.image(from: result.url.absoluteString, size: 200)
                statusText = "请使用哔哩哔哩 App 扫码"
                await poll(key: result.key)
            } catch is CancellationError {
                // 用户主动取消
            } catch {
                statusText = error.localizedDescription
            }
        }
    }

    private func poll(key: String) async {
        var transientErrors = 0
        while !Task.isCancelled {
            do {
                await Task.biliSleep(seconds: 2)
                guard !Task.isCancelled else { return }
                let status = try await Self.poll(key: key)
                transientErrors = 0
                switch status {
                case .waiting:
                    statusText = "请使用哔哩哔哩 App 扫码"
                case .scanned:
                    statusText = "已扫描，请在手机上确认登录"
                case .expired:
                    statusText = "二维码已失效，点击刷新重试"
                    return
                case .success(let cookies):
                    completeLogin(with: cookies)
                    return
                }
            } catch is CancellationError {
                return
            } catch {
                transientErrors += 1
                if transientErrors >= 5 {
                    statusText = "网络异常：\(error.localizedDescription)，请点击刷新重试"
                    return
                }
                statusText = "网络波动，正在自动重试…"
            }
        }
    }

    // MARK: - 登录通道选择

    private enum Stage {
        case waiting, scanned, expired
        case success(BiliCookies)
    }

    private static func requestQRCode() async throws -> (key: String, url: URL) {
        try await AuthService.generateQR()
    }

    private static func poll(key: String) async throws -> Stage {
        switch try await AuthService.poll(key: key) {
        case .waiting: return .waiting
        case .scanned: return .scanned
        case .expired: return .expired
        case .success(let cookies): return .success(cookies)
        }
    }

    private func openInBrowser() {
        guard let qrURL, qrURL.scheme?.lowercased() == "https" else { return }
        AppPlatform.openExternally(qrURL)
    }
}

#if os(iOS)
/// iOS 端内嵌官方 H5 网页登录：登录完成后直接从 `WKHTTPCookieStore` 读取凭证并回调。
private struct BiliWebLoginView: UIViewRepresentable {
    let reloadID: UUID
    let onLoginSuccess: (BiliCookies) -> Void

    static let loginURL = URL(string: "https://passport.bilibili.com/h5-app/passport/login")!

    func makeCoordinator() -> Coordinator {
        Coordinator(onLoginSuccess: onLoginSuccess)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        // 使用临时隔离存储：避免残留旧账号或污染全局共享 CookieStore
        config.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        context.coordinator.reloadID = reloadID
        webView.load(URLRequest(url: Self.loginURL))
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.onLoginSuccess = onLoginSuccess
        if context.coordinator.reloadID != reloadID {
            context.coordinator.reloadID = reloadID
            context.coordinator.didComplete = false
            webView.load(URLRequest(url: Self.loginURL))
        }
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        var onLoginSuccess: (BiliCookies) -> Void
        var reloadID = UUID()
        var didComplete = false

        init(onLoginSuccess: @escaping (BiliCookies) -> Void) {
            self.onLoginSuccess = onLoginSuccess
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            inspectCookies(on: webView)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            AppLog.app.debug("网页登录加载失败", metadata: ["error": "\(error.localizedDescription)"])
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            AppLog.app.debug("网页登录连接失败", metadata: ["error": "\(error.localizedDescription)"])
        }

        func webView(_ webView: WKWebView,
                     decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let url = navigationAction.request.url else { return .cancel }
            let scheme = url.scheme?.lowercased() ?? ""
            if scheme == "about" || scheme == "data" { return .allow }
            guard scheme == "https", let host = url.host?.lowercased() else { return .cancel }
            let allowedSuffixes = [
                "bilibili.com", "hdslb.com", "bilivideo.com",
                "geetest.com", "geevisit.com", "gtimg.cn",
            ]
            if allowedSuffixes.contains(where: { host == $0 || host.hasSuffix(".\($0)") }) {
                return .allow
            }
            return .cancel
        }

        func webView(_ webView: WKWebView,
                     decidePolicyFor navigationResponse: WKNavigationResponse) async -> WKNavigationResponsePolicy {
            return .allow
        }

        private static func isBiliDomain(_ rawDomain: String) -> Bool {
            let d = rawDomain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return d == "bilibili.com" || d.hasSuffix(".bilibili.com")
        }

        private func inspectCookies(on webView: WKWebView) {
            guard !didComplete else { return }
            let store = webView.configuration.websiteDataStore.httpCookieStore
            store.getAllCookies { [weak self, weak webView] allCookies in
                Task { @MainActor [weak self, weak webView] in
                    guard let self, !self.didComplete else { return }
                    var parsed = BiliCookies()
                    for cookie in allCookies where Self.isBiliDomain(cookie.domain) {
                        switch cookie.name {
                        case "SESSDATA": parsed.sessdata = cookie.value
                        case "bili_jct": parsed.biliJct = cookie.value
                        case "DedeUserID": parsed.dedeUserID = cookie.value
                        case "DedeUserID__ckMd5": parsed.dedeUserIDCkMd5 = cookie.value
                        default: break
                        }
                    }
                    guard !parsed.isEmpty, parsed.biliJct?.isEmpty == false else { return }
                    self.didComplete = true
                    if let webView,
                       let currentURL = webView.url,
                       currentURL.scheme?.lowercased() == "https",
                       let host = currentURL.host,
                       Self.isBiliDomain(host),
                       let rawToken = try? await webView.evaluateJavaScript("window.localStorage.getItem('ac_time_value')") as? String,
                       !rawToken.isEmpty {
                        parsed.refreshToken = rawToken
                    }
                    self.onLoginSuccess(parsed)
                }
            }
        }
    }
}
#endif

enum QRGenerator {
    #if !os(macOS)
    private static let ciContext = CIContext()
    #endif

    static func image(from string: String, size: CGFloat) -> PlatformImage? {
        guard let data = string.data(using: .utf8),
              let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 12, y: 12))
        #if os(macOS)
        let rep = NSCIImageRep(ciImage: scaled)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
        #else
        guard let cg = ciContext.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cg)
        #endif
    }
}
