import Foundation

/// **移动端登录引擎（重写版）**。
///
/// ## 设计目标
///
/// 前几版的问题都出在「状态分散」：`loggedIn`、`user`、`APIClient.cookies`、
/// `cookies` 四个地方各自演进，任何一处没跟上就表现为「掉登录」或「动态能看但我的
/// 页面未登录」。这一版把**唯一真相**收敛到 `phase` + `cookies`，所有对外状态都由它
/// 派生，任何凭证变更都必须经过 `commit(_:)` 这一个入口。
///
/// ## 状态机
///
/// ```
///            restore 成功                       nav 成功
///  restoring ─────────→ authenticated ──────────────→ authenticated(有资料)
///      │                     │
///      │ 明确为空             │ 服务端返回 -101
///      ↓                     ↓
///  signedOut ←───────────────┘
/// ```
///
/// - `restoring`：正在读持久化。此时**不能**显示「未登录」——否则用户会看到一闪
///   而过的未登录态，误以为掉线；
/// - `unavailable`：读取失败（≠ 没有）。沿用上一次已知状态，稍后重试；
/// - 任何一次「读不到」都不产生 `signedOut`。
///
/// ## 持久化
///
/// 交给 `CredentialStore`（沙盒文件为主 + 钥匙串副本）。这里只负责「何时读、何时写」，
/// 不再各自拼 header。
@MainActor
public final class SessionStore: ObservableObject {

    // MARK: - 全局单例

    public static let shared = SessionStore()

    // MARK: - 对外状态

    /// 登录阶段。UI 应按它渲染，而不是只看布尔值——
    /// 「恢复中」和「未登录」是两件事。
    public enum Phase: Equatable {
        /// 正在从持久化读取（冷启动头几毫秒）
        case restoring
        /// 已登录
        case authenticated
        /// 明确未登录（没登录过 / 主动登出 / 凭证被服务端拒绝）
        case signedOut
        /// 读不到但也不能确定未登录：沿用上次已知状态，等待重试
        case unavailable
    }

    /// 当前阶段。
    @Published public private(set) var phase: Phase = .restoring

    /// 用户资料。登录后异步补齐；补齐前可能是 nil（此时用 `selfMid` 兜底）。
    @Published public private(set) var user: UserProfile?

    /// 登录态。保留布尔值以兼容既有大量调用点（`session.loggedIn`）。
    /// 语义 = `phase == .authenticated`。
    public var loggedIn: Bool { phase == .authenticated }

    /// 当前凭证（只读）。所有请求头都由它派生。
    public private(set) var cookies = BiliCookies()

    /// 自己的 UID：资料没拉到就退回 cookie 里的 `DedeUserID`。
    /// 动态页 UP 栏、关注列表只需要 mid，不该被「资料接口是否成功」卡住。
    public var selfMid: Int? {
        if let mid = user?.mid { return mid }
        guard let raw = cookies.dedeUserID, let value = Int(raw), value > 0 else { return nil }
        return value
    }

    /// 是否需要稍后重试恢复（`phase == .unavailable` 时为 true）。
    public var needsRestoreRetry: Bool { phase == .unavailable }

    public struct UserProfile {
        public let mid: Int
        public let name: String
        public let face: String
        public let level: Int
        public let following: Int
        public let follower: Int
        public let coin: Double
    }

    // MARK: - 内部

    /// 恢复流程串行化：多处同时触发只跑一次。
    private var bootstrapTask: Task<Void, Never>?
    /// 资料请求串行化。
    private var userTask: Task<Void, Never>?
    /// 「曾登录过」：读取失败时用它决定是否沿用来登录态。
    private var lastKnownSignedIn = false

    private init() {}

    // MARK: - 生命周期入口

    /// 冷启动调用一次（App 入口）。幂等。
    public func bootstrap() {
        guard bootstrapTask == nil else { return }
        bootstrapTask = Task { [weak self] in
            await self?.performBootstrap()
            self?.bootstrapTask = nil
        }
    }

    /// 进入前台时调用。只在「上次没读成功」时才真的重读。
    public func retryRestoreIfNeeded() {
        guard phase == .unavailable || phase == .restoring else { return }
        bootstrap()
    }

    /// 刷新用户资料（幂等，串行）。
    public func refreshUser() async {
        guard phase == .authenticated else { return }
        if let existing = userTask {
            await existing.value
            return
        }
        let task = Task { [weak self] in await self?.fetchUserProfile(); return () }
        userTask = task
        await task.value
        userTask = nil
    }

    // MARK: - 登录 / 登出

    /// 扫码登录成功后写入凭证。
    public func apply(cookies: BiliCookies) {
        guard !cookies.isEmpty else { return }
        lastKnownSignedIn = true
        commit(cookies, persist: true)
        Task {
            await renewIfNeeded()
            await refreshUser()
        }
    }

    /// 主动登出。
    public func logout() {
        lastKnownSignedIn = false
        CredentialStore.delete()
        cookies = BiliCookies()
        user = nil
        APIClient.shared.cookies = BiliCookies()
        APIClient.shared.cookieHeader = ""
        setPhase(.signedOut)
    }

    // MARK: - 恢复

    private func performBootstrap() async {
        switch CredentialStore.load() {
        case .found(let saved) where !saved.isEmpty:
            lastKnownSignedIn = true
            commit(saved, persist: false)
            await renewIfNeeded()
            await refreshUser()

        case .found, .missing:
            // 两个来源都明确没有：确实未登录
            lastKnownSignedIn = false
            cookies = BiliCookies()
            user = nil
            APIClient.shared.cookies = BiliCookies()
            APIClient.shared.cookieHeader = ""
            setPhase(.signedOut)

        case .unavailable:
            // 读不到 ≠ 没登录。沿用上次已知状态，标记待重试。
            AppLog.app.info("凭证暂不可读，保持现状并稍后重试",
                            metadata: ["store": "\(CredentialStore.debugSummary)"])
            setPhase(lastKnownSignedIn ? .authenticated : .unavailable)
        }
    }

    // MARK: - 凭证提交（唯一写入口）

    /// 更新内存态、网络层与持久化。**所有凭证变更都必须走这里。**
    private func commit(_ newCookies: BiliCookies, persist: Bool) {
        cookies = newCookies
        APIClient.shared.cookies = newCookies
        APIClient.shared.cookieHeader = newCookies.headerValue
        setPhase(newCookies.isEmpty ? .signedOut : .authenticated)

        guard persist else { return }
        if !CredentialStore.save(newCookies) {
            AppLog.app.error("凭证保存失败，重启后可能掉登录",
                             metadata: ["store": "\(CredentialStore.debugSummary)"])
        }
    }

    private func setPhase(_ newPhase: Phase) {
        guard phase != newPhase else { return }
        phase = newPhase
    }

    // MARK: - 自动续期

    /// 凭证临期就续期。失败时**保留现有凭证继续用**（不登出）。
    private func renewIfNeeded() async {
        guard !cookies.isEmpty, cookies.needsRenewal else { return }
        let renewed: BiliCookies?
        if LegacyLoginEngine.isEnabled {
            renewed = try? await LegacyLoginEngine.renew(cookies)
        } else {
            renewed = await AuthService.refreshCookies(cookies)
        }
        guard let renewed else {
            AppLog.app.info("凭证续期未成功，继续使用现有凭证",
                            metadata: ["expired": "\(cookies.isExpired)"])
            return
        }
        commit(renewed, persist: true)
        AppLog.app.info("凭证已续期")
    }

    // MARK: - 用户资料

    private func fetchUserProfile() async {
        guard !cookies.isEmpty else { return }

        // iOS 15 ~ 17：用独立引擎自带的有效性判定（它把「拒绝」与「不确定」分开），
        // 避免主网络层把风控/网络错误一律当成未登录。
        if LegacyLoginEngine.isEnabled {
            await fetchProfileThroughLegacyEngine()
            return
        }

        // **先备好设备指纹再问 nav**。
        // 没有 buvid3 等指纹时，B 站对 /nav 直接回 -101，看起来和「凭证失效」一样。
        await APIClient.shared.ensureFingerprint()

        let nav: NavData?
        do {
            nav = try await APIClient.shared.get("/x/web-interface/nav")
        } catch APIError.biz(let code, _) where code == -101 {
            // -101 的含义只有「这次请求没被认成登录」，实测无 cookie、假 cookie、
            // 缺指纹、被风控都返回它——**不能**据此删凭证。走「延迟确认」。
            await notePossibleRejection()
            return
        } catch {
            AppLog.app.debug("nav 拉取失败", metadata: ["error": "\(error)"])
            return
        }

        guard let nav, let mid = nav.mid, let name = nav.uname, !name.isEmpty else {
            // nav 返回了但内容为空：不覆盖既有资料（可能是风控降级响应）
            return
        }

        // nav/stat：可选，失败按 0 处理
        struct NavStat: Decodable {
            let following: Int
            let follower: Int
        }
        var following = 0
        var follower = 0
        if let stat: NavStat = try? await APIClient.shared.get("/x/web-interface/nav/stat") {
            following = stat.following
            follower = stat.follower
        }

        user = UserProfile(mid: mid,
                           name: name,
                           face: nav.face ?? "",
                           level: nav.levelInfo?.currentLevel ?? 0,
                           following: following,
                           follower: follower,
                           coin: nav.money ?? 0)
        resetRejection()
        setPhase(.authenticated)
    }

    /// iOS 15 ~ 17 的资料拉取：先判定有效性，再补资料。
    ///
    /// 只有 `checkValidity` 明确返回 `.rejected` 才走「延迟确认」；
    /// `.inconclusive`（网络错误、风控、5xx）直接返回，**不动凭证、不置未登录**。
    private func fetchProfileThroughLegacyEngine() async {
        switch await LegacyLoginEngine.checkValidity(cookies) {
        case .valid(let uid, let name):
            resetRejection()
            setPhase(.authenticated)
            // 资料本体仍由公共接口补（含关注/粉丝数），失败也不影响登录态
            await loadProfileDetail(fallbackUID: uid, fallbackName: name)

        case .rejected:
            await notePossibleRejection()

        case .inconclusive:
            // 不确定：保持现状。若此前已是登录态，就继续当作已登录。
            if lastKnownSignedIn { setPhase(.authenticated) }
        }
    }

    /// 补齐资料细节（粉丝数、等级等）。失败只影响展示，不影响登录态。
    private func loadProfileDetail(fallbackUID: Int, fallbackName: String) async {
        let nav: NavData? = try? await APIClient.shared.get("/x/web-interface/nav")
        struct NavStat: Decodable {
            let following: Int
            let follower: Int
        }
        var following = 0
        var follower = 0
        if let stat: NavStat = try? await APIClient.shared.get("/x/web-interface/nav/stat") {
            following = stat.following
            follower = stat.follower
        }
        guard let nav, let mid = nav.mid, mid > 0 else {
            // 拿不到细节：至少保证 uid/名字可用，避免「我的」页面显示未登录
            if user == nil {
                user = UserProfile(mid: fallbackUID,
                                   name: fallbackName,
                                   face: "",
                                   level: 0,
                                   following: following,
                                   follower: follower,
                                   coin: 0)
            }
            return
        }
        user = UserProfile(mid: mid,
                           name: nav.uname ?? fallbackName,
                           face: nav.face ?? "",
                           level: nav.levelInfo?.currentLevel ?? 0,
                           following: following,
                           follower: follower,
                           coin: nav.money ?? 0)
    }

    // MARK: - 凭证有效性的延迟确认

    /// 连续被拒次数与首次被拒时间。
    ///
    /// 设计依据（实测）：`/x/web-interface/nav` 在**凭证过期、缺少 buvid 指纹、
    /// 被风控限流**三种情况下都返回同一个 `-101 账号未登录`。单次 `-101` 无法区分，
    /// 若直接据此清除凭证，用户会在网络抖动或风控时被踢下线——这正是「登录老是掉」
    /// 的直接原因。因此改为：
    /// - 每次 `-101` 记一次，并立刻复验一次（指纹此时已备好）；
    /// - 只有累计 ≥3 次、且首次到最近一次跨越 ≥60 秒，才认为凭证真的失效；
    /// - 期间任何一次成功都清零。网络错误不计入。
    private var rejectionCount = 0
    private var firstRejectionAt: Date?

    private func notePossibleRejection() async {
        if firstRejectionAt == nil { firstRejectionAt = Date() }
        rejectionCount += 1

        // 立刻复验：指纹已就绪，能排除「首次请求缺指纹」这条误判路径
        if let nav: NavData = try? await APIClient.shared.get("/x/web-interface/nav"),
           let mid = nav.mid, mid > 0 {
            resetRejection()
            return
        }

        let span = Date().timeIntervalSince(firstRejectionAt ?? Date())
        AppLog.app.info("nav 拒绝登录", metadata: [
            "count": "\(rejectionCount)",
            "spanSec": "\(Int(span))",
        ])

        guard rejectionCount >= 3, span >= 60 else { return }
        AppLog.app.info("凭证多次且持续被拒，判定失效")
        clearInvalidCredential()
    }

    private func resetRejection() {
        rejectionCount = 0
        firstRejectionAt = nil
    }

    /// 服务端持续拒绝凭证时调用：清本地、置未登录。
    private func clearInvalidCredential() {
        resetRejection()
        lastKnownSignedIn = false
        CredentialStore.delete()
        cookies = BiliCookies()
        user = nil
        APIClient.shared.cookies = BiliCookies()
        APIClient.shared.cookieHeader = ""
        setPhase(.signedOut)
    }
}
