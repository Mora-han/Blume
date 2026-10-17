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
        switch KeychainStore.loadResult() {
        case .found(let saved) where !saved.isEmpty:
            applyInMemory(saved)
        case .found, .missing:
            // 真的没登录过 / 主动登出过：保持未登录
            break
        case .unavailable(let status):
            // 钥匙串这次读不到（设备刚开机未解锁、签名变化、钥匙串忙…）。
            // **绝不能**当成登出：继续按未登录呈现，但把原因记下来；等
            // `retryRestoreIfNeeded()` 有机会再补一次，补上就恢复登录态。
            AppLog.app.info("钥匙串暂不可读，稍后重试",
                            metadata: ["status": "\(status)"])
            needsRestoreRetry = true
        }
        if loggedIn {
            Task { await refreshUser() }
        }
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
    /// 只在「本次启动时确实没读到」时才重试，避免已登录状态下多余地读一次钥匙串。
    public func retryRestoreIfNeeded() {
        guard needsRestoreRetry, !loggedIn else { return }
        switch KeychainStore.loadResult() {
        case .found(let saved) where !saved.isEmpty:
            needsRestoreRetry = false
            applyInMemory(saved)
            Task { await refreshUser() }
        case .found, .missing:
            needsRestoreRetry = false
        case .unavailable:
            break
        }
    }

    func apply(cookies: BiliCookies) {
        needsRestoreRetry = false
        applyInMemory(cookies)
        KeychainStore.save(cookies)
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
        KeychainStore.delete()
        cookies = BiliCookies()
        user = nil
        loggedIn = false
        APIClient.shared.cookieHeader = ""
        APIClient.shared.cookies = BiliCookies()
    }
}
