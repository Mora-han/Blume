import Foundation

@MainActor
public final class SessionStore: ObservableObject {
    /// 全局共享实例：主界面与菜单栏卡片共用同一登录状态。
    public static let shared = SessionStore()

    @Published var loggedIn = false
    @Published var user: UserProfile?

    private(set) var cookies = BiliCookies()

    struct UserProfile {
        let mid: Int
        let name: String
        let face: String
        let level: Int
        let following: Int
        let follower: Int
        let coin: Double
    }

    init() {
        restoreCredential()
    }

    /// 本次启动时钥匙串没读到，需要稍后补一次恢复。
    @Published public private(set) var needsRestoreRetry = false

    /// 自己的 UID：优先取用户资料，资料还没拉到时退回 cookie 里的 `DedeUserID`。
    ///
    /// 动态页的 UP 筛选栏、关注列表这类功能只需要一个 mid，不该被「资料接口有没有
    /// 成功」卡住——nav 被风控拦掉时 `user` 为 nil，但 cookie 里的 UID 一直是可靠的。
    public var selfMid: Int? {
        if let mid = user?.mid { return mid }
        guard let raw = cookies.dedeUserID, let value = Int(raw), value > 0 else { return nil }
        return value
    }

    /// 把结构化的登录信息同时写进会话与网络层（不发请求、不落库）。
    private func applyInMemory(_ saved: BiliCookies) {
        cookies = saved
        loggedIn = !saved.isEmpty
        APIClient.shared.cookieHeader = saved.headerValue
        APIClient.shared.cookies = saved
    }

    /// 稍后重试恢复登录态（App 进入前台、首屏渲染后调用；幂等）。
    ///
    /// 只在「本次启动时确实没读到」时才重试，避免已登录状态下多余地读一次磁盘。
    public func retryRestoreIfNeeded() {
        guard needsRestoreRetry, !loggedIn else { return }
        restoreCredential()
    }

    /// 从持久化存储恢复登录态。
    ///
    /// 三个分支必须分清——这是「掉登录」问题的核心：
    /// - `.found`：登录过，恢复；
    /// - `.missing`：确实没有（没登录过 / 主动登出），保持未登录；
    /// - `.unavailable`：这次没读到（磁盘忙、沙盒迁移中…）。**绝不能当成登出**，
    ///   标记待重试，等下次进入前台再补。
    private func restoreCredential() {
        switch CredentialStore.load() {
        case .found(let saved) where !saved.isEmpty:
            needsRestoreRetry = false
            applyInMemory(saved)
            AppLog.app.info("已恢复登录态", metadata: ["mid": "\(saved.dedeUserID ?? "-")"])
            Task {
                // 凭证临期/已过期就先续期，再拉资料。不续期的话 SESSDATA 一到期，
                // 无论怎么持久化都会表现为「掉登录」。
                await renewCredentialIfNeeded()
                await refreshUser()
            }
        case .found, .missing:
            needsRestoreRetry = false
        case .unavailable:
            needsRestoreRetry = true
            AppLog.app.info("凭证暂不可读，稍后重试", metadata: ["state": "\(CredentialStore.debugSummary)"])
        }
    }

    /// 凭证临期或已过期时自动续期（幂等，失败静默保留旧凭证）。
    ///
    /// 触发点：启动恢复、进入前台、以及每次 `refreshUser` 前。续期成功后同时落盘，
    /// 这样下次启动拿到的是新的一整套 cookie。
    func renewCredentialIfNeeded() async {
        guard loggedIn else { return }
        // 没过期就不打扰服务端（SESSDATA 有效期很长，没必要每次启动都换）
        guard cookies.sessdataExpired || cookies.sessdata == nil else { return }
        guard let renewed = await AuthService.refreshCookies(cookies) else {
            AppLog.app.info("凭证续期未成功，继续使用现有凭证")
            return
        }
        applyInMemory(renewed)
        CredentialStore.save(renewed)
        AppLog.app.info("凭证已续期")
    }

    func apply(cookies: BiliCookies) {
        needsRestoreRetry = false
        applyInMemory(cookies)
        if !CredentialStore.save(cookies) {
            AppLog.app.error("登录凭证保存失败，重启后可能掉登录",
                             metadata: ["state": "\(CredentialStore.debugSummary)"])
        }
        Task { await refreshUser() }
    }

    /// 用户资料在途标志：避免多个页面同时触发时重复打两次 nav。
    private var userRefreshTask: Task<Void, Never>?

    /// 拉取用户资料。
    ///
    /// **两个接口分开等**：原先 `async let` 并行等 nav 与 nav/stat，任一失败就一起进
    /// catch —— 风控把 `/nav/stat` 拦掉时，nav 明明成功（拿到了昵称、头像），却因为
    /// 兄弟接口报错把整份资料丢掉了。表现就是「动态能看（只看 cookie），但『我的』
    /// 页面没有 user、显示成未登录」。现在 stat 失败只让关注/粉丝数回退为 0，
    /// 资料照常写入。
    func refreshUser() async {
        if userRefreshTask != nil { return }
        let task = Task { await self.performRefreshUser() }
        userRefreshTask = task
        await task.value
        userRefreshTask = nil
    }

    private func performRefreshUser() async {
        guard loggedIn else { return }

        // 主资料：成功就用它；失败只记日志，不影响已有 user
        var nav: NavData?
        do {
            nav = try await APIClient.shared.get("/x/web-interface/nav")
        } catch {
            AppLog.app.debug("nav 拉取失败", metadata: ["error": "\(error)"])
        }

        guard let nav, let mid = nav.mid, let name = nav.uname, !name.isEmpty else {
            // nav 没拿到（或明确返回未登录）：不覆盖已有资料
            return
        }

        // 关注/粉丝量：可选，失败按 0 处理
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

        user = UserProfile(
            mid: mid,
            name: name,
            face: nav.face ?? "",
            level: nav.levelInfo?.currentLevel ?? 0,
            following: following,
            follower: follower,
            coin: nav.money ?? 0
        )
        // cookie 仍然有效却一直没有 user 的会话（例如上次启动时 nav 被风控拦了），
        // 这次拿到了就说明登录态是真的，确保 loggedIn 与之一致。
        loggedIn = true
    }

    func logout() {
        CredentialStore.delete()
        cookies = BiliCookies()
        user = nil
        loggedIn = false
        APIClient.shared.cookieHeader = ""
        APIClient.shared.cookies = BiliCookies()
    }
}
