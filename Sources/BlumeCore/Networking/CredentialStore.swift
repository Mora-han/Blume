import Foundation
import Security

#if os(iOS)
import UIKit
#endif

/// 登录凭证的持久化。
///
/// ## 为什么重写
///
/// 旧实现只用钥匙串。iOS 上出过两类「清后台再进就掉登录」：
///
/// 1. **ad-hoc 签名没有稳定的签名身份**。钥匙串条目按「哪个 App 写的」做访问控制，
///    而 ad-hoc 签名的身份就是 cdhash —— 每次重新打包（侧载、重签、Xcode 重装）都会变。
///    系统于是把新副本当成另一个 App，读不到旧条目，代码据此判定「未登录」。
/// 2. **可访问性等级不对**。iOS 默认 `WhenUnlocked`，设备锁屏或刚开机时读取直接返回
///    `errSecInteractionNotAllowed`，同样被当成「没登录」。
///
/// ## 现在的策略：文件为主、钥匙串为辅
///
/// - **主存储是沙盒内的文件**（`Library/Application Support/…/session.json`）。
///   它与代码签名完全无关：只要 App 还是同一个 bundle id、同一个沙盒，重签/升级/重启
///   都读得到。可访问性等级设为 `.completeUntilFirstUserAuthentication`，等价于
///   钥匙串的 `AfterFirstUnlock`：开机首次解锁后可读，锁屏也不影响。
/// - **钥匙串作为加密副本**（`AfterFirstUnlock`）。它有更严格的保护，作为第二来源；
///   文件丢了（极端情况下的沙盒迁移）还能从这里补。
/// - 读取时**两个来源都试**，任意一个成功就算登录；只有两边都明确「没有」才判定未登录。
///   任何一边「读不到（错误）」都不参与判定，避免一次读取失败直接踢下线。
///
/// 这套结构让「登录态」不再依赖任何一个可能失效的机制。
enum CredentialStore {

    // MARK: - 对外接口

    /// 读取结果。区分「确实没有」与「这次读不到」——后者绝不能当成登出。
    enum LoadResult {
        case found(BiliCookies)
        /// 两个来源都明确没有：用户没登录过 / 主动登出过
        case missing
        /// 两个来源这次都没读成功（不是「没有」，而是「取不到」）
        case unavailable
    }

    private static let syncQueue = DispatchQueue(label: "com.mora.Blume.credential-sync", qos: .utility)
    private static let stateLock = NSLock()
    private static var generation: UInt64 = 0

    static func load() -> LoadResult {
        var sawError = false

        // 1) 沙盒文件（主存储）
        switch readFile() {
        case .found(let cookies):
            let gen = stateLock.withLock { generation }
            // 仅在钥匙串缺失或内容不一致时异步修复；带代数校验，避免与登出/新登录竞态覆盖
            syncQueue.async {
                guard stateLock.withLock({ generation == gen }) else { return }
                if case .found(let existing) = readKeychain(), existing == cookies {
                    return
                }
                guard stateLock.withLock({ generation == gen }) else { return }
                writeKeychain(cookies)
            }
            return .found(cookies)
        case .missing:
            break
        case .error:
            sawError = true
        }

        // 2) 钥匙串（加密副本）
        switch readKeychain() {
        case .found(let cookies):
            // 钥匙串有、文件没有（换过签名 / 沙盒被清）：补回文件，之后就走主存储
            writeFile(cookies)
            return .found(cookies)
        case .missing:
            break
        case .error:
            sawError = true
        }

        return sawError ? .unavailable : .missing
    }

    /// 保存（文件 + 钥匙串双写；任意一个成功就算保存成功）。
    @discardableResult
    static func save(_ cookies: BiliCookies) -> Bool {
        stateLock.withLock { generation &+= 1 }
        let fileOK = writeFile(cookies)
        let keychainOK = writeKeychain(cookies)
        if !fileOK {
            AppLog.app.error("登录凭证写文件失败", metadata: ["keychain": "\(keychainOK)"])
        }
        return fileOK || keychainOK
    }

    /// 清除（两个来源都清）。
    static func delete() {
        stateLock.withLock { generation &+= 1 }
        try? FileManager.default.removeItem(at: fileURL)
        SecItemDelete(keychainQuery() as CFDictionary)
    }

    // MARK: - 文件存储

    /// `Library/Application Support/<bundle>/session.json`
    ///
    /// 刻意不用 `Documents`：那里对用户可见（「文件」App 里能翻到），凭证不该出现在
    /// 文件浏览里。`Library/Application Support` 随 App 沙盒一起备份/恢复，且不暴露。
    private static var fileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let bundle = Bundle.main.bundleIdentifier ?? "Blume"
        return base.appendingPathComponent(bundle, isDirectory: true)
            .appendingPathComponent("session.json")
    }

    private enum FileRead {
        case found(BiliCookies)
        case missing
        case error
    }

    private static func readFile() -> FileRead {
        let url = fileURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            // 文件不在了也可能是读取失败（沙盒迁移中）：交给上层用 `unavailable` 兜
            return .missing
        }
        do {
            let data = try Data(contentsOf: url)
            guard let cookies = try? JSONDecoder().decode(BiliCookies.self, from: data) else {
                return .error
            }
            return .found(cookies)
        } catch {
            AppLog.app.error("读取登录文件失败", metadata: ["error": "\(error)"])
            return .error
        }
    }

    @discardableResult
    private static func writeFile(_ cookies: BiliCookies) -> Bool {
        guard let data = try? JSONEncoder().encode(cookies) else { return false }
        let url = fileURL
        let dir = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir,
                                                    withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            let tmpURL = dir.appendingPathComponent(".session-\(UUID().uuidString).tmp")
            let fd = open(tmpURL.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            guard fd >= 0 else { return false }
            var wroteOK = false
            defer {
                close(fd)
                if !wroteOK { try? FileManager.default.removeItem(at: tmpURL) }
            }
            let written: Bool = data.withUnsafeBytes { raw in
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
            guard written else { return false }
            #if os(iOS)
            try? (tmpURL as NSURL).setResourceValue(
                URLFileProtection.completeUntilFirstUserAuthentication,
                forKey: .fileProtectionKey
            )
            #endif
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var mutableTmp = tmpURL
            try? mutableTmp.setResourceValues(values)
            guard rename(tmpURL.path, url.path) == 0 else { return false }
            wroteOK = true
            return true
        } catch {
            AppLog.app.error("写入登录文件失败", metadata: ["error": "\(error)"])
            return false
        }
    }

    // MARK: - 钥匙串（加密副本）

    private static let service = "com.mora.Blume.v1"
    private static let account = "cookies"

    /// `SecKeychainSetUserInteractionAllowed`：仅 macOS 上抑制老式钥匙串条目的授权框。
    private static func disableKeychainUI() {
        #if os(macOS)
        _ = setUIAllowed?(0)
        #endif
    }

    #if os(macOS)
    private typealias SetUIAllowedFn = @convention(c) (UInt8) -> OSStatus
    private static let setUIAllowed: SetUIAllowedFn? = {
        guard let handle = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY),
              let symbol = dlsym(handle, "SecKeychainSetUserInteractionAllowed") else { return nil }
        return unsafeBitCast(symbol, to: SetUIAllowedFn.self)
    }()
    #endif

    private static func keychainQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    private enum KeychainRead {
        case found(BiliCookies)
        case missing
        case error
    }

    private static func readKeychain() -> KeychainRead {
        disableKeychainUI()
        var request = keychainQuery()
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data,
                  let cookies = try? JSONDecoder().decode(BiliCookies.self, from: data) else {
                return .error
            }
            return .found(cookies)
        case errSecItemNotFound:
            return .missing
        default:
            return .error
        }
    }

    @discardableResult
    private static func writeKeychain(_ cookies: BiliCookies) -> Bool {
        disableKeychainUI()
        guard let data = try? JSONEncoder().encode(cookies) else { return false }
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            // 开机首次解锁后即可读且仅限本机，不随跨设备备份迁移
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let base = keychainQuery()
        let updateStatus = SecItemUpdate(base as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return true
        }
        if updateStatus == errSecAuthFailed || updateStatus == errSecDuplicateItem || updateStatus == errSecMissingEntitlement {
            // 仅在 ACL/重复冲突时先删后加；锁屏等瞬态错误（如 errSecInteractionNotAllowed）不删备份
            SecItemDelete(base as CFDictionary)
        } else if updateStatus != errSecItemNotFound {
            return false
        }
        var add = base
        add.merge(attributes) { _, new in new }
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    // MARK: - 调试

    /// 当前持久化状态摘要（诊断「为什么掉登录」时打日志用）。
    public static var debugSummary: String {
        let fileExists = FileManager.default.fileExists(atPath: fileURL.path)
        let size = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size]) as? Int ?? 0
        var keychainState = "unknown"
        switch readKeychain() {
        case .found: keychainState = "found"
        case .missing: keychainState = "missing"
        case .error: keychainState = "error"
        }
        return "file=\(fileExists ? "yes(\(size)B)" : "no") keychain=\(keychainState) path=\(fileURL.path)"
    }
}
