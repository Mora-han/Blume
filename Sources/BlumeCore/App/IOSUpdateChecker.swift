#if os(iOS)
import Foundation
import SwiftUI

/// iOS / iPadOS 应用内更新检查器。
///
/// iOS 沙盒不允许应用像 macOS Sparkle 一样原地替换自身二进制，
/// 因此移动端通过 GitHub Releases API 检查最新版本，发现新版时弹出原生更新卡片，
/// 提供更新说明预览与 IPA / Release 页面一键跳转。
@MainActor
public final class IOSUpdateChecker: ObservableObject {
    public static let shared = IOSUpdateChecker()

    public struct AvailableUpdate: Identifiable, Equatable, Sendable {
        public let id: String
        public let version: String
        public let releaseNotes: String
        public let releaseURL: URL
        public let ipaURL: URL?

        public init(version: String, releaseNotes: String, releaseURL: URL, ipaURL: URL?) {
            self.id = version
            self.version = version
            self.releaseNotes = releaseNotes
            self.releaseURL = releaseURL
            self.ipaURL = ipaURL
        }
    }

    private enum Keys {
        static let autoCheck = "iosUpdate.autoCheck"
        static let lastCheckDate = "iosUpdate.lastCheckDate"
        static let skippedVersion = "iosUpdate.skippedVersion"
    }

    private static let latestReleaseAPI = URL(string: "https://api.github.com/repos/Mora-han/Blume/releases/latest")!
    private static let fallbackReleasesURL = URL(string: "https://github.com/Mora-han/Blume/releases")!
    private static let autoCheckInterval: TimeInterval = 6 * 3600

    private let defaults = UserDefaults.standard
    private var didCheckThisLaunch = false

    @Published public private(set) var isChecking = false
    @Published public private(set) var lastCheckDate: Date?
    @Published public private(set) var latestUpdate: AvailableUpdate?
    /// 启动自动检查发现新版本时，由 `BlumeiOSApp` 根视图弹出
    @Published public var launchUpdate: AvailableUpdate?
    /// 设置页手动检查的结果（避免与根视图 sheet 冲突）
    @Published public var manualUpdate: AvailableUpdate?
    @Published public var manualAlertMessage: String?

    public var autoCheckEnabled: Bool {
        get {
            if defaults.object(forKey: Keys.autoCheck) == nil { return true }
            return defaults.bool(forKey: Keys.autoCheck)
        }
        set {
            defaults.set(newValue, forKey: Keys.autoCheck)
            objectWillChange.send()
        }
    }

    public var skippedVersion: String? {
        defaults.string(forKey: Keys.skippedVersion)
    }

    private init() {
        lastCheckDate = defaults.object(forKey: Keys.lastCheckDate) as? Date
    }

    public func skipVersion(_ version: String) {
        defaults.set(version, forKey: Keys.skippedVersion)
        if launchUpdate?.version == version {
            launchUpdate = nil
        }
        if manualUpdate?.version == version {
            manualUpdate = nil
        }
    }

    /// 启动时静默检查（仅首次、尊重自动检查开关、6 小时节流、跳过用户已忽略版本）。
    public func checkOnLaunchIfNeeded() async {
        guard !didCheckThisLaunch else { return }
        didCheckThisLaunch = true
        guard autoCheckEnabled else { return }
        if let last = lastCheckDate, Date().timeIntervalSince(last) < Self.autoCheckInterval {
            return
        }
        await performCheck(manual: false)
    }

    /// 设置页手动检查（忽略节流与已跳过版本，始终给出明确结果）。
    public func checkManually() async {
        await performCheck(manual: true)
    }

    private func performCheck(manual: Bool) async {
        guard !isChecking else { return }
        isChecking = true
        defer { isChecking = false }

        do {
            let update = try await fetchLatestRelease()
            let now = Date()
            lastCheckDate = now
            defaults.set(now, forKey: Keys.lastCheckDate)

            if let update, Self.compareSemver(update.version, BuildInfo.version) == .orderedDescending {
                latestUpdate = update
                if manual {
                    manualUpdate = update
                } else if skippedVersion != update.version {
                    launchUpdate = update
                }
            } else {
                latestUpdate = nil
                if manual {
                    manualAlertMessage = "当前已是最新版本（\(BuildInfo.version)）。"
                }
            }
        } catch {
            AppLog.app.debug("[UPDATE] iOS check failed: \(error.localizedDescription)")
            if manual {
                manualAlertMessage = "检查更新失败：\(error.localizedDescription)"
            }
        }
    }

    private func fetchLatestRelease() async throws -> AvailableUpdate? {
        var request = URLRequest(url: Self.latestReleaseAPI)
        request.timeoutInterval = 10
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Blume/\(BuildInfo.version)", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        guard http.statusCode == 200 else {
            throw NSError(
                domain: "IOSUpdateChecker",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"]
            )
        }

        let payload = try JSONDecoder().decode(GitHubReleasePayload.self, from: data)
        let normalizedVersion = Self.normalizeVersion(payload.tagName)
        guard !normalizedVersion.isEmpty else { return nil }

        let releaseURL = payload.htmlURL.flatMap(URL.init(string:)) ?? Self.fallbackReleasesURL
        let ipaURL = payload.assets?
            .first(where: { $0.name.lowercased().hasSuffix(".ipa") })
            .flatMap { URL(string: $0.browserDownloadURL) }
            .flatMap { $0.scheme?.lowercased() == "https" ? $0 : nil }
        let safeReleaseURL = releaseURL.scheme?.lowercased() == "https" ? releaseURL : Self.fallbackReleasesURL
        let notes = (payload.body ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        return AvailableUpdate(
            version: normalizedVersion,
            releaseNotes: notes.isEmpty ? "请前往 GitHub Release 页面查看详细更新说明。" : notes,
            releaseURL: safeReleaseURL,
            ipaURL: ipaURL
        )
    }

    private static func normalizeVersion(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("v") || value.hasPrefix("V") {
            value.removeFirst()
        }
        return value
    }

    /// 语义版本比较（忽略 `-prerelease` / `+build` 后缀，逐段数值比对）。
    static func compareSemver(_ lhs: String, _ rhs: String) -> ComparisonResult {
        func numericParts(_ version: String) -> [Int] {
            let core = normalizeVersion(version)
                .split(separator: "-", maxSplits: 1, omittingEmptySubsequences: true).first
                .map(String.init) ?? ""
            let withoutBuild = core
                .split(separator: "+", maxSplits: 1, omittingEmptySubsequences: true).first
                .map(String.init) ?? ""
            return withoutBuild
                .split(separator: ".")
                .map { Int($0) ?? 0 }
        }

        let a = numericParts(lhs)
        let b = numericParts(rhs)
        let count = max(a.count, b.count)
        for idx in 0..<count {
            let av = idx < a.count ? a[idx] : 0
            let bv = idx < b.count ? b[idx] : 0
            if av < bv { return .orderedAscending }
            if av > bv { return .orderedDescending }
        }
        return .orderedSame
    }
}

private struct GitHubReleasePayload: Decodable {
    let tagName: String
    let htmlURL: String?
    let body: String?
    let assets: [Asset]?

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case htmlURL = "html_url"
        case body
        case assets
    }

    struct Asset: Decodable {
        let name: String
        let browserDownloadURL: String

        enum CodingKeys: String, CodingKey {
            case name
            case browserDownloadURL = "browser_download_url"
        }
    }
}

/// iOS / iPadOS 新版本提示弹窗（原生表单与按钮）。
public struct IOSUpdateSheet: View {
    public let update: IOSUpdateChecker.AvailableUpdate
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    public init(update: IOSUpdateChecker.AvailableUpdate) {
        self.update = update
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("发现新版本 \(update.version)", systemImage: "sparkles")
                            .font(.title3.weight(.semibold))
                        Text("当前版本 \(BuildInfo.version)（构建 \(BuildInfo.build)）")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("更新内容")
                            .font(.headline)
                        Text(update.releaseNotes)
                            .font(.subheadline)
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(14)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))

                    Text("由于 iOS 沙盒限制，不支持应用内原地替换安装包。请下载新版 IPA 后使用 AltStore / SideStore / Sideloadly / TrollStore 覆盖重签，登录态与本地数据会完整保留。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding(20)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("版本更新")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("稍后") { dismiss() }
                }
            }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 10) {
                    if let ipaURL = update.ipaURL {
                        Button {
                            openURL(ipaURL)
                        } label: {
                            Label("下载新版 IPA", systemImage: "arrow.down.circle.fill")
                                .font(.body.weight(.semibold))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                    }

                    HStack(spacing: 12) {
                        Button {
                            openURL(update.releaseURL)
                        } label: {
                            Label("前往 Release 页面", systemImage: "safari")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)

                        Button("跳过此版本", role: .destructive) {
                            IOSUpdateChecker.shared.skipVersion(update.version)
                            dismiss()
                        }
                        .buttonStyle(.bordered)
                    }
                    .controlSize(.regular)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .background(.bar)
            }
        }
        .presentationDetents([.medium, .large])
    }
}
#endif
