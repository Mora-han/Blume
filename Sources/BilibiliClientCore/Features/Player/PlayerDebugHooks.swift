import Foundation
#if os(iOS)
import AVKit
import UIKit
#endif

/// 播放相关的调试启动参数（平台无关；网络兜底那条 macOS 也会读）。
///
/// - `-openVideo <bvid>` 见 `RootView.LaunchArgs`：起来就落在视频详情页。
/// - `-playerDebug fullscreen`：8 秒后自动走一遍「进全屏 → 退全屏」，见 `PlayerDebugHooks`（仅 iOS）。
/// - `-legacyApi`：wbi 接口被风控（返回 `-352`）时，详情与 playurl 改走老的非 wbi 接口，
///   让调试流程不被风控卡住。正常启动不带此参数，行为完全不变。
enum PlayerDebugArgs {
    static var mode: String? {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-playerDebug"), i + 1 < args.count else { return nil }
        return args[i + 1]
        #else
        return nil
        #endif
    }

    static var legacyAPI: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("-legacyApi")
        #else
        return false
        #endif
    }

    /// `-landscape`：强制横屏（仅 DEBUG 模拟器调试用）。
    static var forceLandscape: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("-landscape")
        #else
        return false
        #endif
    }
}

#if os(iOS) && !DEBUG
/// Release 构建零开销空桩：绝不编译私有 KVC、selector 探测或 Documents 日志写入代码。
@MainActor
enum PlayerDebugHooks {
    static var mode: String? { nil }
    static func armOrientationIfNeeded() {}
    static func arm(playerController: IOSPlayerViewController) {}
    static func lifecycle(_ message: String) {}
}
#endif

#if os(iOS) && DEBUG
/// 播放器调试钩子（视觉回归 / 闪退复现用），由启动参数驱动，正常启动零影响。
///
/// 自建播放器之后全屏是我们自己的方法，不再需要「在系统控件里找那颗全屏按钮再点它」
/// 这套按无障碍标签猜按钮的做法——直接调 `toggleFullscreen()`，测的就是产品路径本身。
@MainActor
enum PlayerDebugHooks {
    private static let logName = "player_debug.log"

    static var mode: String? { PlayerDebugArgs.mode }

    /// `-landscape`：把窗口转到横屏。模拟器没有旋转按钮，横屏排版只能这么触发。
    /// 三件套一起上：先把「设备朝向」spoof 成横屏，再让接口对齐它，最后发几何更新——
    /// 只发 `requestGeometryUpdate` 在模拟器上会被无视，只调 `attemptRotation...`
    /// 又会按真实设备朝向转回竖屏。
    static func armOrientationIfNeeded() {
        guard PlayerDebugArgs.forceLandscape else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            UIDevice.current.setValue(UIInterfaceOrientation.landscapeRight.rawValue, forKey: "orientation")
            UIViewController.attemptRotationToDeviceOrientation()
            if #available(iOS 16.0, *) {
                for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
                    scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight))
                }
            }
            log("requested landscape")
        }
    }

    /// `-playerDebug fullscreen`：8 秒后进全屏，4 秒后退出，再 4 秒后二次进出。
    /// 全程把播放器视图的几何逐帧记进日志，用来核对「进出全屏不闪、不崩、回得了原位」；
    /// 每次退出后再 dump 一次窗口层级，回不了原位时一眼能看出画面挂在谁身上。
    /// SwiftUI 会同时存在好几个播放器控制器（播放页被重建、多标签栈各留一份），
    /// 定时器如果抓着「arm 那一刻的那个实例」不放，就会去操作一个早被换掉的视图：
    /// 画面进出全屏的是死实例，屏幕上活着的那个纹丝不动，看起来就是「退完全屏一片黑」。
    /// 所以这里只记「最新挂上来的那个」，到点再问它要一次。
    private static weak var latest: IOSPlayerViewController?
    private static var scheduled = false

    static func arm(playerController: IOSPlayerViewController) {
        guard let mode else { return }
        if mode == "probe" {
            let candidate = AVPlayerViewController()
            let names = ["enterFullScreen:", "exitFullscreen:",
                         "enterFullScreenAnimated:completionHandler:",
                         "exitFullScreenAnimated:completionHandler:",
                         "setFullScreen:animated:completionHandler:"]
            for name in names {
                let sel = NSSelectorFromString(name)
                log("probe \(name) responds=\(candidate.responds(to: sel))")
            }
            log("probe contentOverlay=\(String(describing: type(of: candidate.contentOverlayView))) "
                + "viewClass=\(String(describing: type(of: candidate.view)))")
            return
        }

        guard mode == "fullscreen" || mode.hasPrefix("bar") || mode.hasPrefix("panel")
              || mode == "pip" || mode == "ff" || mode == "load" || mode == "dbl" || mode.hasPrefix("fsp")  || mode == "pausehide" else {
            log("unknown mode \(mode)")
            return
        }
        // `-playerDebug bar`：8 秒后暂停一下。暂停时控制栏常驻不收起，
        // 正好用来截「栏在页内画面上的样子」（模拟器没有 GUI，点不了屏）。
        if mode == "bar" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak playerController] in
                playerController?.model.togglePlay()
            }
            return
        }
        // `-playerDebug panel[=speed|quality|danmaku]`：验「原生卡片开着时栏不许收起」。
        //
        // 卡片走系统 popover，`isPresented` 是真绑定，所以可以像用户点按钮那样
        // 直接开合（`Menu` 做不到这点）。验的是同一条不变量：开着期间 2.5s
        // 计时到点也不许收栏——这正是之前「点画质只剩一张卡，其它按钮全没了」的根因。
        if mode.hasPrefix("panel") {
            let which = mode.split(separator: "=").dropFirst().first.map(String.init) ?? "quality"
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak playerController] in
                guard let playerController else { return }
                let target: IOSPlayerBarModel.BarPanel
                switch which {
                case "speed": target = .speed
                case "danmaku": target = .danmakuSettings
                default: target = .quality
                }
                // 走覆盖层接上的真实弹卡路径（等于用户点了一下那颗按钮）
                playerController.model.presentCard?(target)
                log("panel shown \(which)")
                // 3 秒 > 2.5s 收起延时：栏若还可见，说明「开着不收」这条成立
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak playerController] in
                    guard let playerController else { return }
                    PlayerDebugHooks.lifecycle("panel open check: barVisible=\(playerController.model.isBarVisible) "
                        + "(期望 true) panel=\(String(describing: playerController.model.presentedPanel))")
                    playerController.model.dismissCard?()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak playerController] in
                        guard let playerController else { return }
                        PlayerDebugHooks.lifecycle("panel closed check: barVisible=\(playerController.model.isBarVisible) "
                            + "(期望 false)")
                    }
                }
            }
            return
        }

        // `-playerDebug fsp[=speed|quality|danmaku]`：先进全屏，再开卡片。
        // 全屏里可用高度是整屏，卡片能完整展开——用来验「内容多时底部留白」。
        if mode.hasPrefix("fsp") {
            let which = mode.split(separator: "=").dropFirst().first.map(String.init) ?? "danmaku"
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak playerController] in
                playerController?.toggleFullscreen()
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak playerController] in
                    guard let playerController else { return }
                    let target: IOSPlayerBarModel.BarPanel
                    switch which {
                    case "speed": target = .speed
                    case "danmaku": target = .danmakuSettings
                    default: target = .quality
                    }
                    playerController.model.presentCard?(target)
                    log("fullscreen + card \(which)")
                }
            }
            return
        }

        // `-playerDebug ff`：验长按 2 倍速的提示，以及「长按**不**唤起控制栏」。
        if mode == "ff" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak playerController] in
                guard let playerController else { return }
                // 先把栏收掉，才能验「长按不会把它唤回来」
                if playerController.model.isBarVisible {
                    playerController.model.toggleBarVisibility()
                }
                let before = playerController.model.isBarVisible
                playerController.model.beginHoldFastForward()
                log("hold began (栏在此之前 visible=\(before))")
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak playerController] in
                    guard let playerController else { return }
                    PlayerDebugHooks.lifecycle("hold check: fastForwarding=\(playerController.model.isFastForwarding) "
                        + "(期望 true) barVisible=\(playerController.model.isBarVisible) (期望 false)")
                    playerController.model.endHoldFastForward()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak playerController] in
                        guard let playerController else { return }
                        PlayerDebugHooks.lifecycle("hold release: barVisible=\(playerController.model.isBarVisible) "
                            + "(期望 false，松手也不唤栏)")
                    }
                }
            }
            return
        }

        // `-playerDebug load`：验「点开视频时立刻用视频控制栏样式」——
        // 加载中 duration 还是 0，此时就该画进度排而不是直播排版。
        if mode == "load" {
            for delay in [0.5, 1.5, 3.0, 6.0, 10.0] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak playerController] in
                    guard let playerController else { return }
                    let m = playerController.model
                    PlayerDebugHooks.lifecycle(String(format: "load check t=%.1fs isLive=%d duration=%.1f "
                        + "showTimeline=%d (期望 showTimeline=true)",
                        delay, m.isLive ? 1 : 0, m.duration, m.showTimeline ? 1 : 0))
                }
            }
            return
        }

        // `-playerDebug dbl`：验「双击画面暂停/恢复，且不唤起控制栏」。
        // 走的是双击手势的**同一条调用**（`togglePlay(pokingActivity: false)`）。
        if mode == "dbl" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak playerController] in
                guard let playerController else { return }
                let m = playerController.model
                if m.isBarVisible { m.toggleBarVisibility() }   // 先收栏
                PlayerDebugHooks.lifecycle("dbl start: playing=\(m.isPlaying) barVisible=\(m.isBarVisible)")
                m.togglePlay(pokingActivity: false)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak playerController] in
                    guard let playerController else { return }
                    let m = playerController.model
                    PlayerDebugHooks.lifecycle("dbl after 1st: playing=\(m.isPlaying) (期望 false) "
                        + "barVisible=\(m.isBarVisible) (期望 false)")
                    m.togglePlay(pokingActivity: false)     // 再次双击 → 恢复
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak playerController] in
                        guard let playerController else { return }
                        let m = playerController.model
                        PlayerDebugHooks.lifecycle("dbl after 2nd: playing=\(m.isPlaying) (期望 true) "
                            + "barVisible=\(m.isBarVisible) (期望 false)")
                        // 回归：单击切栏仍然有效（双击手势不能把它吃掉）
                        m.toggleBarVisibility()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak playerController] in
                            guard let playerController else { return }
                            let m = playerController.model
                            PlayerDebugHooks.lifecycle("single tap: barVisible=\(m.isBarVisible) "
                                + "(期望 true，单击仍能唤栏)")
                            m.toggleBarVisibility()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak playerController] in
                                guard let playerController else { return }
                                PlayerDebugHooks.lifecycle("single tap again: barVisible="
                                    + "\(playerController.model.isBarVisible) (期望 false)")
                            }
                        }
                    }
                }
            }
            return
        }

        if mode == "pausehide" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak playerController] in
                guard let playerController else { return }
                playerController.model.togglePlay()          // 暂停
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak playerController] in
                    guard let playerController else { return }
                    playerController.model.toggleBarVisibility()   // 点画面收栏
                    DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak playerController] in
                        guard let playerController else { return }
                        PlayerDebugHooks.lifecycle("pausehide check: playing=\(playerController.model.isPlaying) "
                            + "barVisible=\(playerController.model.isBarVisible) "
                            + "(期望 barVisible=false)")
                    }
                }
            }
            return
        }
        // `-playerDebug pip`：8 秒前进画中画、12 秒停掉，然后逐层 dump 一次。
        // 直接复现「小窗还原后视频盖住控制栏」这条：看还原后控制层还在不在最上、
        // 以及栏能不能被点画面唤回。
        if mode == "pip" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak playerController] in
                guard let playerController else { return }
                log("start pip")
                playerController.debugStartPictureInPicture()
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak playerController] in
                    guard let playerController else { return }
                    log("stop pip")
                    playerController.debugStopPictureInPicture()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak playerController] in
                        guard let playerController else { return }
                        playerController.debugDumpLayerOrder()
                    }
                }
            }
            return
        }
        latest = playerController
        guard !scheduled else {
            lifecycle("re-armed on #\(playerController.debugInstanceID)")
            return
        }
        scheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
            guard let controller = latest else {
                log("no live player controller")
                return
            }
            log("enter fullscreen (debug) on #\(controller.debugInstanceID)")
            controller.toggleFullscreen()
            // 全屏「进行中」的层级：AVKit 的全屏容器在不在、我们的栏有没有随
            // 覆盖层一起进去，只看退出后那份 dump 是查不出来的。
            // 逐帧几何采样撤掉：动画归 AVKit 驱动之后，采我们自己的 view
            // 恒为页内尺寸，看不出任何东西；这条路径的验证手段是 delegate 时序。
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak controller] in
                guard let controller else { return }
                dumpHierarchy(controller, tag: "during fullscreen")
                controller.debugDumpLayerOrder()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                guard let controller = latest else { return }
                log("exit fullscreen (debug) on #\(controller.debugInstanceID)")
                controller.toggleFullscreen()
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    guard let controller = latest else { return }
                    dumpHierarchy(controller, tag: "after exit")
                }
            }
        }
    }

    /// 窗口层级 + 播放器视图的实际归属：退出全屏后画面回不回得来，看这一份就够了
    private static func dumpHierarchy(_ controller: IOSPlayerViewController, tag: String) {
        log("=== \(tag) ===")
        log("player.view.superview=\(describe(controller.view.superview)) "
            + "frame=\(rectString(controller.view.frame)) "
            + "hidden=\(controller.view.isHidden) alpha=\(controller.view.alpha) "
            + "window=\(controller.view.window != nil)")
        log("parent=\(describe(controller.parent)) presented=\(describe(controller.presentedViewController)) "
            + "isFullscreen=\(controller.isFullscreen)")
        log("overlay=\(controller.debugOverlayDescription)")
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            for window in scene.windows {
                let frame = window.convert(window.bounds, to: nil)
                log("window \(type(of: window)) level=\(window.windowLevel.rawValue) "
                    + "hidden=\(window.isHidden) alpha=\(window.alpha) frame=\(rectString(frame)) "
                    + "root=\(describe(window.rootViewController)) "
                    + "presented=\(describe(window.rootViewController?.presentedViewController))")
            }
        }
    }

    private static func rectString(_ rect: CGRect) -> String {
        String(format: "%.1f,%.1f %.1fx%.1f", rect.minX, rect.minY, rect.width, rect.height)
    }

    /// 生命周期日志：只在带了 `-playerDebug` 启动参数时才写。
    /// 用来回答「SwiftUI 什么时候建/拆了播放器控制器」这类只能靠时序看的问题；
    /// 正常启动一条都不写，不会往用户沙盒里堆文件。
    static func lifecycle(_ message: String) {
        guard mode != nil else { return }
        log("[lifecycle] \(message)")
    }

    /// 实例编号（`IOSPlayerViewController` 内部自增）：日志里区分是哪一台
    private static func id(_ controller: IOSPlayerViewController) -> Int { controller.debugInstanceID }

    private static func describe(_ object: Any?) -> String {
        guard let object else { return "nil" }
        if let view = object as? UIView {
            return "\(type(of: view)) frame=\(rectString(view.frame)) "
                + "hidden=\(view.isHidden) subviews=\(view.subviews.count)"
        }
        if let vc = object as? UIViewController {
            return "\(type(of: vc)) viewInWindow=\(vc.view.window != nil) "
                + "children=\(vc.children.count)"
        }
        return "\(type(of: object))"
    }

    private static func log(_ message: String) {
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(logName)
        let line = "\(Date()) \(message)\n"
        if let data = line.data(using: .utf8) {
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: url)
            }
        }
        NSLog("[PlayerDebug] \(message)")
    }
}
#endif
