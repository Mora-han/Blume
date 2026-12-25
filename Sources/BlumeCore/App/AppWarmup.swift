import Foundation

/// 启动预热入口。
///
/// `APIClient` 是共享层内部类型（不对外暴露网络细节），而 macOS / iOS 两个 App 入口
/// 都需要在启动时把「设备指纹」与「WBI 密钥」这两次网络往返提前打出去。这里留一个
/// 只做转发的公开门面，App 目标不必为了预热把整个网络层变成 public。
public enum AppWarmup {
    /// 在 App 入口调用一次。不阻塞、不抛错：失败时首个真实请求会自己重试。
    public static func start() {
        APIClient.shared.warmUp()
        DASHStreamEngine.shared.warmUp()
        BiliEmoteCatalog.shared.warmUp()
    }
}
