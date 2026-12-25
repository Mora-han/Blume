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
    // MARK: - 用户模型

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
    /// Cookie 续期单飞任务（防止启动与 scenePhase.active 并发消耗单次 refresh_token）。
    private var renewTask: Task<Void, Never>?
    /// 会话代次：每次登录/登出递增，阻止已过期的在途异步任务回写覆盖新状态。
    private var sessionGeneration = 0
    /// 上次检查 Cookie 续期的时间（回到前台按节流周期检查，避免每次切回都打接口）。
    private var lastRenewalCheckAt: Date?
    /// 「曾登录过」：读取失败时用它决定是否沿用来登录态。
    private var lastKnownSignedIn = false

    private init() {}

    // MARK: - 生命周期入口

    /// 冷启动调用一次（App 入口）。幂等。
    public func bootstrap() {
        guard bootstrapTask == nil else { return }
        let task = Task<Void, Never> { [weak self] in
            await self?.performBootstrap()
        }
        bootstrapTask = task
        Task { [weak self] in
            await task.value
            if self?.bootstrapTask == task {
                self?.bootstrapTask = nil
            }
        }
    }

    /// 进入前台时调用：上次没读成功就重读；已登录时按周期做一次 Cookie 续期检查。
    public func retryRestoreIfNeeded() {
        if phase == .unavailable || phase == .restoring {
            bootstrap()
            return
        }
        guard phase == .authenticated else { return }
        guard renewTask == nil else { return }
        if let last = lastRenewalCheckAt, Date().timeIntervalSince(last) < 6 * 3600 { return }
        lastRenewalCheckAt = Date()
        Task { [weak self] in
            await self?.renewIfNeeded()
        }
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
        if userTask == task {
            userTask = nil
        }
    }

    // MARK: - 登录 / 登出

    /// 扫码或网页登录成功后写入凭证。
    public func apply(cookies: BiliCookies) {
        guard !cookies.isEmpty else { return }
        sessionGeneration += 1
        bootstrapTask?.cancel()
        bootstrapTask = nil
        userTask?.cancel()
        userTask = nil
        renewTask?.cancel()
        renewTask = nil
        resetRejection()
        lastKnownSignedIn = true
        lastRenewalCheckAt = Date()
        commit(cookies, persist: true)
        let gen = sessionGeneration
        Task { [weak self] in
            guard let self, self.sessionGeneration == gen else { return }
            async let renew: Void = self.renewIfNeeded()
            async let profile: Void = self.refreshUser()
            _ = await (renew, profile)
        }
    }

    /// 主动登出：取消在途任务并递增代次，彻底杜绝旧异步任务复活登录态。
    public func logout() {
        sessionGeneration += 1
        bootstrapTask?.cancel()
        bootstrapTask = nil
        userTask?.cancel()
        userTask = nil
        renewTask?.cancel()
        renewTask = nil
        resetRejection()
        lastKnownSignedIn = false
        lastRenewalCheckAt = nil
        CredentialStore.delete()
        RecommendSnapshot.clear()
        BrowseStateStore.clearScrollOffsets()
        cookies = BiliCookies()
        user = nil
        APIClient.shared.cookies = BiliCookies()
        APIClient.shared.cookieHeader = ""
        setPhase(.signedOut)
    }

    // MARK: - 恢复

    private func performBootstrap() async {
        let gen = sessionGeneration
        let loaded = await Task.detached(priority: .userInitiated) {
            CredentialStore.load()
        }.value
        guard sessionGeneration == gen, !Task.isCancelled else { return }

        switch loaded {
        case .found(let saved) where !saved.isEmpty:
            lastKnownSignedIn = true
            lastRenewalCheckAt = Date()
            commit(saved, persist: false)
            // 并行拉取用户资料与检查续期，消除冷启动串行瀑布流
            async let profile: Void = refreshUser()
            async let renew: Void = renewIfNeeded()
            _ = await (profile, renew)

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

    /// 凭证临期或服务端要求刷新时自动续期（单飞防重）。失败时**保留现有凭证继续用**（不登出）。
    private func renewIfNeeded() async {
        guard !cookies.isEmpty else { return }
        if let existing = renewTask {
            await existing.value
            return
        }
        let gen = sessionGeneration
        let snapshot = cookies
        let task = Task { [weak self] in
            let renewed = await AuthService.refreshCookies(snapshot)
            guard let self, self.sessionGeneration == gen, !Task.isCancelled else { return }
            guard let renewed else {
                if snapshot.needsRenewal {
                    AppLog.app.info("凭证续期未成功，继续使用现有凭证",
                                    metadata: ["expired": "\(snapshot.isExpired)"])
                }
                return
            }
            self.commit(renewed, persist: true)
            AppLog.app.info("凭证已续期")
        }
        renewTask = task
        await task.value
        if renewTask == task {
            renewTask = nil
        }
    }

    // MARK: - 用户资料

    private func fetchUserProfile() async {
        guard !cookies.isEmpty else { return }
        let gen = sessionGeneration

        // **先备好设备指纹再问 nav**。
        // 没有 buvid3 等指纹时，B 站对 /nav 直接回 -101，看起来和「凭证失效」一样。
        await APIClient.shared.ensureFingerprint()
        guard sessionGeneration == gen, !Task.isCancelled else { return }

        struct NavStat: Decodable {
            let following: Int
            let follower: Int
        }

        // 并行请求 /nav 与 /nav/stat，省一次串行往返
        async let statTask: NavStat? = try? APIClient.shared.get("/x/web-interface/nav/stat")
        let nav: NavData?
        do {
            nav = try await APIClient.shared.get("/x/web-interface/nav")
        } catch APIError.biz(let code, _) where code == -101 {
            guard sessionGeneration == gen else { return }
            await notePossibleRejection(generation: gen)
            return
        } catch {
            AppLog.app.debug("nav 拉取失败", metadata: ["error": "\(error)"])
            return
        }

        guard sessionGeneration == gen, !Task.isCancelled else { return }
        guard let nav, let mid = nav.mid, let name = nav.uname, !name.isEmpty else {
            return
        }

        // 顺带注入 WBI 密钥，消除冷启动重复请求 /nav
        if let wbi = nav.wbiImg {
            await WBISigner.shared.seed(imgUrl: wbi.imgUrl, subUrl: wbi.subUrl)
        }

        let stat = await statTask
        guard sessionGeneration == gen, !Task.isCancelled else { return }
        user = UserProfile(mid: mid,
                           name: name,
                           face: nav.face ?? "",
                           level: nav.levelInfo?.currentLevel ?? 0,
                           following: stat?.following ?? 0,
                           follower: stat?.follower ?? 0,
                           coin: nav.money ?? 0)
        resetRejection()
        setPhase(.authenticated)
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

    private func notePossibleRejection(generation gen: Int) async {
        guard sessionGeneration == gen else { return }
        if firstRejectionAt == nil { firstRejectionAt = Date() }
        rejectionCount += 1

        // 立刻复验：指纹已就绪，能排除「首次请求缺指纹」这条误判路径
        if let nav: NavData = try? await APIClient.shared.get("/x/web-interface/nav"),
           let mid = nav.mid, mid > 0 {
            guard sessionGeneration == gen else { return }
            resetRejection()
            return
        }

        guard sessionGeneration == gen, !Task.isCancelled else { return }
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
