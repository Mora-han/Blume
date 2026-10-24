import Foundation
// `AVPlayer` 两个平台都要出现在签名里（macOS 侧只是永远不转屏），
// 所以 AVFoundation 必须无条件引入；UIKit 才是 iOS 专属。
import AVFoundation
#if os(iOS)
import UIKit
#endif

/// 全屏自动横屏：横屏视频进全屏转横屏，退出转回竖屏；竖屏视频全程不转。
///
/// ## 为什么不用「方向锁 + 覆盖 supportedInterfaceOrientations」
///
/// 直觉做法是给根控制器包一层、按需返回 `.landscape` / `.portrait`，再让系统转过去。
/// 但本项目的根视图是 SwiftUI 的 `WindowGroup`，外面那层 `UIHostingController` 并不会
/// 把方向裁决转发给挂进去的子控制器——子控制器声明的方向根本没人问。要真做成那样，
/// 得整体接管 App 的窗口与根控制器，代价远大于收益，而且会把「平时随系统旋转」的
/// 既有行为一起改掉。
///
/// 所以这里走**已验证可用**的那套：`requestGeometryUpdate`（iOS 16+ 官方路径）
/// + 设备朝向对齐 + `attemptRotationToDeviceOrientation`（iOS 15 的唯一途径）。
/// 这个组合在本仓库的 `-landscape` 调试钩子里已经实测能真的把窗口转过去，
/// 并且不需要改动 App 的控制器层级。
///
/// ## 只在视频本身是横屏时转
///
/// B 站有大量竖屏（9:16）稿件。竖屏视频进全屏应当**保持竖屏**放大，转成横屏反而
/// 上下各留一大条黑边。判据取 `AVPlayerItem.presentationSize`（带旋转信息，
/// 已按 transform 归一），宽 > 高才算横屏。取不到尺寸时**按不转**处理：
/// 宁可不转，也不要给竖屏视频错误地转一次屏。
enum FullscreenOrientation {
    /// 视频是否横屏。`presentationSize` 在起播前是 `.zero`，此时返回 nil（未知）。
    #if os(iOS)
    static func isLandscapeVideo(_ player: AVPlayer?) -> Bool? {
        guard let size = player?.currentItem?.presentationSize, size.width > 1, size.height > 1 else {
            return nil
        }
        return size.width > size.height
    }
    #endif

    /// 视频是横屏时该转横屏；竖屏（或尺寸未知）不转。
    static func shouldRotateForFullscreen(player: AVPlayer?) -> Bool {
        #if os(iOS)
        return isLandscapeVideo(player) == true
        #else
        return false
        #endif
    }

    /// 进入全屏：视频是横屏才转横屏，竖屏稿件的全屏保持竖屏。
    ///
    /// **必须在全屏转场结束之后调用**（见调用点：转场 coordinator 的完成回调里）。
    /// 在 `willBeginFullScreenPresentation` 当场请求会被正在跑的全屏动画拒掉——
    /// 那一帧的几何更新会按内嵌时的竖屏尺寸重新算一遍，接着又被动画覆盖回去。
    /// 实测表现就是「日志里请求了 landscape，屏幕仍是竖屏」。
    static func applyOnEnterFullscreen(player: AVPlayer?) {
        #if os(iOS)
        guard shouldRotateForFullscreen(player: player) else { return }
        rotate(to: .landscapeRight)
        #endif
    }

    /// 退出全屏：**无条件**转回竖屏。
    ///
    /// 不判「是不是当初转过」：用户在横屏全屏里可能自己又转过设备，退出后都要回到
    /// 竖屏排版（播放页是按竖屏设计的）。转回竖屏对本来就是竖屏的情况等价于空操作。
    static func restorePortraitOnExitFullscreen() {
        #if os(iOS)
        rotate(to: .portrait)
        #endif
    }

    #if os(iOS)
    /// 把界面转到目标方向。三件事缺一不可，理由见类型说明。
    private static func rotate(to orientation: UIInterfaceOrientation) {
        let mask: UIInterfaceOrientationMask =
            orientation.isLandscape ? .landscape : .portrait

        if #available(iOS 16.0, *) {
            for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask))
            }
        }
        // 让系统对「设备朝向」的判定与目标一致，否则它会按物理朝向把请求顶回去
        UIDevice.current.setValue(orientation.rawValue, forKey: "orientation")
        UIViewController.attemptRotationToDeviceOrientation()
        PlayerDebugHooks.lifecycle("orientation: requested \(orientation.isLandscape ? "landscape" : "portrait")")
    }
    #endif
}
