import CoreImage
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import SwiftUI

struct LoginView: View {
    @EnvironmentObject private var session: SessionStore
    @Environment(\.dismiss) private var dismiss

    @State private var qrImage: PlatformImage?
    @State private var qrURL: URL?
    @State private var statusText = "正在获取二维码…"
    @State private var pollTask: Task<Void, Never>?

    var body: some View {
        VStack(spacing: 18) {
            Text("扫码登录")
                .font(.title2.bold())

            ZStack {
                RoundedRectangle(cornerRadius: 16)
                    .fill(.white)
                    .frame(width: 224, height: 224)
                    .shadow(color: .black.opacity(0.15), radius: 12, y: 4)

                if let qrImage {
                    Image(platformImage: qrImage)
                        .resizable()
                        .interpolation(.none)
                        .frame(width: 200, height: 200)
                } else {
                    ProgressView()
                }
            }

            // iPhone 自己就是扫码那台设备，扫不了屏幕上的码；iPad 可以直接用 iPhone 扫。
            if AppPlatform.isPhone {
                Text("当前是 iPhone，无法自己扫自己：请用另一台设备（iPad / 手机）打开 B 站 App 扫这个码，或先截图再到别的设备上识别。")
                    .font(.caption)
                    .foregroundStyle(.orange)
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
                .disabled(qrImage == nil)

                Button {
                    openInBrowser()
                } label: {
                    Label("浏览器打开", systemImage: "safari")
                }
                .disabled(qrURL == nil)

                Button("取消") {
                    dismiss()
                }
            }
        }
        .padding(28)
        .frame(width: 380)
        .onAppear { refresh() }
        .onDisappear { pollTask?.cancel() }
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
        while !Task.isCancelled {
            do {
                await Task.biliSleep(seconds: 2)
                switch try await Self.poll(key: key) {
                case .waiting:
                    statusText = "请使用哔哩哔哩 App 扫码"
                case .scanned:
                    statusText = "已扫描，请在手机上确认登录"
                case .expired:
                    statusText = "二维码已失效，点击刷新重试"
                    return
                case .success(let cookies):
                    session.apply(cookies: cookies)
                    dismiss()
                    return
                }
            } catch is CancellationError {
                return
            } catch {
                statusText = error.localizedDescription
                return
            }
        }
    }

    // MARK: - 登录通道选择

    /// 本地阶段枚举：把两套引擎的返回统一成同一组语义。
    private enum Stage {
        case waiting, scanned, expired
        case success(BiliCookies)
    }

    /// 申请二维码。
    ///
    /// **iOS 15 ~ 17 走独立引擎**（见 `LegacyLoginEngine`）：这段系统版本上登录链
    /// 路踩过的坑最多，独立通道自带更硬的 Set-Cookie 解析与「不确定就不登出」的判定。
    /// iOS 18+ 与 macOS 走通用链路（`AuthService`），两者共用同一份凭证模型。
    private static func requestQRCode() async throws -> (key: String, url: URL) {
        if LegacyLoginEngine.isEnabled {
            return try await LegacyLoginEngine.requestQRCode()
        }
        return try await AuthService.generateQR()
    }

    private static func poll(key: String) async throws -> Stage {
        if LegacyLoginEngine.isEnabled {
            switch try await LegacyLoginEngine.poll(key: key) {
            case .pending(let stage):
                switch stage {
                case .waiting: return .waiting
                case .scanned: return .scanned
                case .expired: return .expired
                }
            case .success(let cookies):
                return .success(cookies)
            }
        }
        switch try await AuthService.poll(key: key) {
        case .waiting: return .waiting
        case .scanned: return .scanned
        case .expired: return .expired
        case .success(let cookies): return .success(cookies)
        }
    }

    private func openInBrowser() {
        guard let qrURL else { return }
        AppPlatform.openExternally(qrURL)
    }
}

enum QRGenerator {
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
        let context = CIContext()
        guard let cg = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cg)
        #endif
    }
}
