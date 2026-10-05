import Foundation

/// 开屏遮罩的收起信号。
///
/// 只在 iOS 上有遮罩（见 `Sources/BilibiliClientiOS/App/LaunchOverlay.swift`），但信号的
/// 产生点在共享层的首屏页里（推荐流第一页请求结束，见 `RecommendView.load()`），
/// 所以放在共享层：macOS 侧有这个类型但没人读，编译无害。
///
/// 判据刻意不用「首屏数据加载中」这个瞬时状态，而用**「第一页请求已经有结果」**：
/// 首页第一页可能成功（有内容可显示）也可能明确失败（错误视图可显示），两种都算就绪，
/// 遮罩必须收起来——否则接口挂了会永远停在开屏上，比没有遮罩还糟。
/// 注意首页那个 `hasLoaded` 是「已尝试过」语义（请求开始前就置位），不能拿来当就绪判据。
@MainActor
public final class LaunchReadiness: ObservableObject {
    /// 全局共享实例：首屏页回写、iOS 入口的遮罩读取。
    public static let shared = LaunchReadiness()

    /// 首屏第一页是否已经有结果。一旦置位不再回退（本次进程内只收一次遮罩）。
    @Published public private(set) var firstScreenSettled = false

    private init() {}

    /// 首屏第一页请求结束（成功或失败）时调用。可重复调用，幂等。
    public func markFirstScreenSettled() {
        guard !firstScreenSettled else { return }
        firstScreenSettled = true
    }
}
