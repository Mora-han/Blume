import Foundation

/// bvid → 封面地址。卡片渲染时顺手登记，详情页在**接口返回之前**就能拿到封面。
///
/// 为什么需要它：详情页只带 bvid 进来，封面要等详情接口回来才有；那之前画面盒里
/// 只能摆一块纯黑。可用户刚刚点的就是一张封面 —— 尤其是 iOS 15 的 hero 转场
/// （`HeroZoomTransition`）会把封面放大到这块盒子上，落地后盒子里若是黑的，
/// 那道接缝反而更刺眼。卡片本来就拿着封面地址，记一份即可。
///
/// 容量上限 256 条、只存字符串，代价可以忽略；超了就按登记顺序淘汰最旧的。
/// 读写都发生在主线程（卡片 `onAppear` / 详情页首帧求值）。
final class VideoCoverCache {
    static let shared = VideoCoverCache()

    private var storage: [String: String] = [:]
    private var order: [String] = []
    private let limit = 256

    private init() {}

    func store(bvid: String, pic: String?) {
        guard !bvid.isEmpty, let pic, !pic.isEmpty else { return }
        if storage[bvid] == nil { order.append(bvid) }
        storage[bvid] = pic
        while order.count > limit {
            storage.removeValue(forKey: order.removeFirst())
        }
    }

    func cover(for bvid: String) -> String? {
        guard let pic = storage[bvid], !pic.isEmpty else { return nil }
        return pic
    }
}
