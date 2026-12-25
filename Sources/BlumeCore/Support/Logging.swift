import Foundation
import os

/// 全应用统一日志入口（100% 原生 Apple `os.Logger`，零第三方依赖）。
///
/// 控制台过滤：`log stream --predicate 'subsystem == "com.mora.Blume"'`
public enum AppLog {
    private static let subsystem = Bundle.main.bundleIdentifier ?? "com.mora.Blume"

    /// App 生命周期、启动与更新
    public static let app = AppLogger(subsystem: subsystem, category: "app")
    /// B 站 REST 接口请求
    public static let network = AppLogger(subsystem: subsystem, category: "network")
    /// 播放器、DASH 资源加载、分片解析
    public static let player = AppLogger(subsystem: subsystem, category: "player")
    /// 视频弹幕与渲染
    public static let danmaku = AppLogger(subsystem: subsystem, category: "danmaku")
    /// 直播间与直播弹幕 WebSocket
    public static let live = AppLogger(subsystem: subsystem, category: "live")
    /// 登录态、钥匙串、Cookie
    public static let auth = AppLogger(subsystem: subsystem, category: "auth")

    /// 兼容原有启动入口（原生 `os.Logger` 无需初始化，保留空方法）。
    public static func bootstrap() {}
}

/// 轻量原生日志门面：直接转发至 `os.Logger`，并用 `@autoclosure` 延迟拼接 metadata，
/// Release 下 `.debug` 级别零字符串分配。
public struct AppLogger: Sendable {
    private let logger: os.Logger

    init(subsystem: String, category: String) {
        self.logger = os.Logger(subsystem: subsystem, category: category)
    }

    public func debug(_ message: @autoclosure () -> String, metadata: @autoclosure () -> [String: String]? = nil) {
        #if DEBUG
        let text = Self.format(message(), metadata: metadata())
        logger.debug("\(text, privacy: .public)")
        #endif
    }

    public func info(_ message: @autoclosure () -> String, metadata: @autoclosure () -> [String: String]? = nil) {
        let text = Self.format(message(), metadata: metadata())
        #if DEBUG
        logger.info("\(text, privacy: .public)")
        #else
        logger.info("\(text, privacy: .private)")
        #endif
    }

    public func notice(_ message: @autoclosure () -> String, metadata: @autoclosure () -> [String: String]? = nil) {
        let text = Self.format(message(), metadata: metadata())
        #if DEBUG
        logger.notice("\(text, privacy: .public)")
        #else
        logger.notice("\(text, privacy: .private)")
        #endif
    }

    public func warning(_ message: @autoclosure () -> String, metadata: @autoclosure () -> [String: String]? = nil) {
        let text = Self.format(message(), metadata: metadata())
        #if DEBUG
        logger.warning("\(text, privacy: .public)")
        #else
        logger.warning("\(text, privacy: .private)")
        #endif
    }

    public func error(_ message: @autoclosure () -> String, metadata: @autoclosure () -> [String: String]? = nil) {
        let text = Self.format(message(), metadata: metadata())
        #if DEBUG
        logger.error("\(text, privacy: .public)")
        #else
        logger.error("\(text, privacy: .private)")
        #endif
    }

    private static func format(_ message: String, metadata: [String: String]?) -> String {
        guard let metadata, !metadata.isEmpty else { return message }
        let pairs = metadata.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        return "\(message) [\(pairs)]"
    }
}
