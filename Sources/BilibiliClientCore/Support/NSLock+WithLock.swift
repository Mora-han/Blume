import Foundation

/// 带返回值的加锁执行。
///
/// 项目里有多处「读缓存 → 判断 → 写缓存」需要在锁内完成（请求单飞、指纹缓存等）。
/// 这段 `lock() / defer unlock()` 样板原先在 `APIClient` 与 `DeviceFingerprint` 里
/// 各写了一份私有扩展，收口到这里一份，避免两处行为慢慢分叉。
extension NSLock {
    @discardableResult
    func withLock<T>(_ body: () -> T) -> T {
        lock()
        defer { unlock() }
        return body()
    }
}
