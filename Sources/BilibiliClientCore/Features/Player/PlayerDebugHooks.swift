import Foundation
#if os(iOS)
import AVKit
import UIKit
#endif

/// 播放相关的调试启动参数（平台无关；网络兜底那条 macOS 也会读）。
///
/// - `-openVideo <bvid>` 见 `RootView.LaunchArgs`：起来就落在视频详情页。
/// - `-playerDebug dump|fullscreen`：见下方 `PlayerDebugHooks`（仅 iOS）。
/// - `-legacyApi`：wbi 接口被风控（返回 `-352`）时，详情与 playurl 改走老的非 wbi 接口，
///   让调试流程不被风控卡住。正常启动不带此参数，行为完全不变。
enum PlayerDebugArgs {
    static var mode: String? {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-playerDebug"), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    static var legacyAPI: Bool {
        ProcessInfo.processInfo.arguments.contains("-legacyApi")
    }

    /// `-landscape`：强制横屏（模拟器没有旋转 UI，复现 iPad 横屏排版靠它）。
    static var forceLandscape: Bool {
        ProcessInfo.processInfo.arguments.contains("-landscape")
    }
}

#if os(iOS)
/// 播放器调试钩子（视觉回归 / 闪退复现用），由启动参数驱动，正常启动零影响。
///
/// - `-playerDebug dump` 8 秒后把 `AVPlayerViewController` 的控件层级写进
///   `Documents/player_debug.log`（模拟器无 GUI、点不了屏，先用它摸清按钮长什么样）。
/// - `-playerDebug fullscreen` 8 秒后自动点一下系统「全屏」按钮，用来复现
///   「点全屏就闪退」——闪退报告会落在模拟器的 CrashReporter 里。
/// - `-landscape` 进播放页后强制横屏（模拟器没有旋转 UI，复现 iPad 横屏排版用）。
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
            for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight))
            }
            log("requested landscape")
        }
    }

    static func arm(controller: AVPlayerViewController) {
        guard let mode else { return }
        switch mode {
        case "probecycle":
            // 自绘控制栏需要的私有 selector 清单（一次性输出）
            probeSelectors(controller)
            // 手势挂载自检：根视图与覆盖层上各挂了几个 recognizer（点按+长按双挂点）
            log("gestures: root=\(controller.view.gestureRecognizers?.count ?? 0)"
                + " overlay=\(controller.contentOverlayView?.gestureRecognizers?.count ?? 0)")
            // 全屏周期内每 0.1s 记录一次 inline 视图的几何与视图链——退出动画
            // 「缩错位置」的根因就看它在全屏期间/恢复时还挂没挂在窗口上
            startFrameWatch(controller)
            // 走自绘控制栏同一颗入口（关掉系统控件条后系统按钮已不存在）
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
                log("cycle: toggleFullscreen (enter)")
                IOSPlayerSurface.toggleFullscreen(controller)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 12) {
                log("cycle: toggleFullscreen (exit)")
                IOSPlayerSurface.toggleFullscreen(controller)
            }
            return
        case "barcycle":
            // 每 3s 模拟一次画面点按（模拟器注入不了触摸，用这颗钩子验证
            // 「隐藏 → 再现」的状态与渲染链路），共 6 次
            var elapsed = 0.0
            Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { timer in
                elapsed += 3.0
                guard elapsed <= 18 else { timer.invalidate(); return }
                let host = controller.contentOverlayView?.subviews
                    .compactMap { $0 as? PlayerControlsHostView }.first
                host?.debugToggleBar()
                log("barcycle: t=\(elapsed) \(host?.debugBarInfo ?? "no-host")")
            }
            return
        default:
            break
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
            switch mode {
            case "dump": dump(controller)
            case "fullscreen": tapFullscreen(controller)
            default: log("unknown mode \(mode)")
            }
            // 全屏模式：4 秒后再点一次（全屏里的同一个按钮）退出，验证来回一趟都不崩
            if mode == "fullscreen" {
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                    log("tapping fullscreen again to exit")
                    tapFullscreen(controller)
                }
            }
        }
    }

    /// 打印 AVPlayerViewController 上与全屏/画中画/路由相关的实例方法
    private static func probeSelectors(_ controller: AVPlayerViewController) {
        var count: UInt32 = 0
        guard let list = class_copyMethodList(type(of: controller), &count) else { return }
        defer { free(list) }
        var hits: [String] = []
        for i in 0..<Int(count) {
            let sel = method_getName(list[i])
            let name = NSStringFromSelector(sel)
            let lower = name.lowercased()
            if lower.contains("full") || lower.contains("pip") || lower.contains("picture")
                || lower.contains("route") || lower.contains("airplay") {
                hits.append(name)
            }
        }
        log("probe: \(count) methods, candidates: \(hits.sorted().joined(separator: ", "))")
        // 常见猜测逐个 responds 验证
        for name in ["enterFullScreen:", "enterFullScreenAnimated:completionHandler:",
                     "enterFullScreenWithCompletion:",
                     "exitFullscreen:", "exitFullScreen:", "exitFullScreenAnimated:completionHandler:",
                     "exitFullScreenWithCompletion:", "toggleFullScreen:",
                     "setFullscreen:", "pictureInPictureButtonTapped:",
                     "_fullScreenButtonWasPressed:", "_doneButtonWasPressed"] {
            log("probe responds[\(name)] = \(controller.responds(to: NSSelectorFromString(name)))")
        }
    }

    /// 每 0.1s 记录 inline 视图的几何与视图链（重点：全屏期间谁还持有它、退出恢复瞬间
    /// frame/父链变成什么样——退出动画「缩错位置」的根因就在恢复的这一拍）
    private static func startFrameWatch(_ controller: AVPlayerViewController) {
        let started = Date()
        Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { timer in
            guard Date().timeIntervalSince(started) < 16 else {
                timer.invalidate()
                return
            }
            let view = controller.view!
            let inWindow = view.convert(view.bounds, to: nil)
            var chain: [String] = []
            var node = view.superview
            while let current = node, chain.count < 6 {
                chain.append("\(type(of: current))")
                node = current.superview
            }
            let bar = controller.contentOverlayView?.subviews
                .compactMap { $0 as? PlayerControlsHostView }.first
            log("frame t=\(String(format: "%.1f", Date().timeIntervalSince(started)))"
                + " bounds=\(view.frame) inWindow=\(inWindow)"
                + " window=\(view.window == nil ? "nil" : "\(view.window!.frame)")"
                + " chain=[\(chain.joined(separator: "->"))]"
                + " bar=[\(bar?.debugBarInfo ?? "no-host")]"
                + " presenting=\(controller.presentingViewController.map { "\(type(of: $0))" } ?? "nil")")
        }
    }

    private static func tapFullscreen(_ controller: AVPlayerViewController) {
        var buttons = collectButtons(in: controller.view)
        // 退出全屏那一次：内容可能已经挂在全屏窗口下、不在此 controller.view 里，
        // 找不到候选就全窗口再搜一遍（按对象去重，避免同一个按钮算两次）
        if !buttons.contains(where: isFullscreenButton) {
            var seen = Set<ObjectIdentifier>()
            for window in UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .flatMap({ $0.windows }) {
                for b in collectButtons(in: window) where seen.insert(ObjectIdentifier(b)).inserted {
                    buttons.append(b)
                }
            }
        }
        log("found \(buttons.count) buttons")
        for b in buttons { log(describe(b)) }
        let candidates = buttons.filter { isFullscreenButton($0) }
        log("fullscreen candidates: \(candidates.count)")
        guard let target = candidates.first else {
            log("no fullscreen button found")
            return
        }
        // dump 显示 `_fullScreenButtonWasPressed` 挂在 touchUpInside（rawValue 64）上
        log("sending touchUpInside -> \(describe(target))")
        target.sendActions(for: .touchUpInside)
    }

    private static func isFullscreenButton(_ button: UIButton) -> Bool {
        let haystack = [button.accessibilityLabel, button.accessibilityIdentifier,
                        button.currentTitle]
            .compactMap { $0 }
            .joined(separator: " ").lowercased()
        // 页内叫 Fullscreen Button；进全屏后同一个开关变成 Close Button（_doneButtonWasPressed）
        return haystack.contains("ull") || haystack.contains("全屏") || haystack.contains("全畫面")
            || haystack.contains("close button") || haystack.contains("退出全屏")
    }

    private static func dump(_ controller: AVPlayerViewController) {
        let buttons = collectButtons(in: controller.view)
        log("dump: \(buttons.count) buttons")
        for b in buttons { log(describe(b)) }
        // 控件可能不都是 UIButton：把整个子树的类名也记一份
        log("view tree:")
        for line in describeTree(controller.view, depth: 0, limit: 6) { log(line) }
    }

    private static func describe(_ button: UIButton) -> String {
        var targets: [String] = []
        for target in button.allTargets {
            for event in [UIControl.Event.touchUpInside, .primaryActionTriggered] {
                if let actions = button.actions(forTarget: target, forControlEvent: event) {
                    targets += actions.map { "\(event.rawValue):\($0)" }
                }
            }
        }
        let rect = button.convert(button.bounds, to: nil)
        return "btn label=\(button.accessibilityLabel ?? "-") id=\(button.accessibilityIdentifier ?? "-") "
            + "class=\(type(of: button)) actions=\(targets) frame=\(rect)"
    }

    private static func collectButtons(in root: UIView) -> [UIButton] {
        var result: [UIButton] = []
        var queue: [UIView] = [root]
        while let view = queue.popLast() {
            if let button = view as? UIButton { result.append(button) }
            queue.append(contentsOf: view.subviews)
        }
        return result
    }

    private static func describeTree(_ view: UIView, depth: Int, limit: Int) -> [String] {
        guard depth <= limit else { return [] }
        var lines = [String(repeating: "  ", count: depth) + "\(type(of: view))"]
        for sub in view.subviews {
            lines += describeTree(sub, depth: depth + 1, limit: limit)
        }
        return lines
    }

    static func log(_ message: String) {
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
