import Foundation

/// aid ↔ bvid 互转（2024 年 3 月新版 64 位雪花 aid 算法，兼容所有历史与新发视频）。
///
/// App 端搜索接口只给 aid（`param` 字段），而 app 内跳转一律用 bvid，
/// 本地换算一下，省一次网络查询。
enum BVid {
    private static let table = Array("FcwAPNKTMug3GV5Lj7EJnHpWsx4tb8haYeviqBz6rkCy12mUSDQX9RdoZf")
    private static let xorCode: UInt64 = 23_442_827_791_579
    private static let maxAid: UInt64 = 1 << 51
    private static let base: UInt64 = 58

    /// av 号 → BV 号；非法输入或超范围返回 nil。
    static func from(aid: Int) -> String? {
        guard aid > 0 else { return nil }
        let rawAid = UInt64(aid)
        guard rawAid < maxAid else { return nil }
        var chars = Array("BV1000000000")
        var bvIndex = 11
        var value = (maxAid | rawAid) ^ xorCode
        while value != 0, bvIndex >= 3 {
            chars[bvIndex] = table[Int(value % base)]
            value /= base
            bvIndex -= 1
        }
        chars.swapAt(3, 9)
        chars.swapAt(4, 7)
        let bvid = String(chars)
        return bvid.hasPrefix("BV1") ? bvid : nil
    }
}
