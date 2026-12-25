// 本文件是 macOS 专属播放器实现（AVPlayerView + 自绘控制栏 + 分离窗口）。
// iOS 用自建播放器（AVPlayerLayer + 自绘控制栏），见 IOSPlayerSurface.swift。
#if os(macOS)
import AppKit
import SwiftUI

/// 播放窗口（普通窗口）：只有点“分离窗口”时才按需创建，
/// 窗口里装的就是页面里同一个播放组件，不再有常驻钉位的特殊窗口。
public final class PlayerHostWindow: NSWindow {
    /// 无边框窗口默认不能成为 key 窗口，收不到键盘事件
    public override var canBecomeKey: Bool { true }
    public override var canBecomeMain: Bool { true }
}

/// 播放窗口的创建/销毁/分离状态管理。
///
/// 页面默认把播放组件放在页内；`present(frame:...)` 时窗口覆盖在画面所在
/// 位置并把组件搬进窗口，`close()` 后组件自动回到页面内——因此窗口只在
/// 真正需要的时候存在。
///
/// 全屏一律交给系统：窗口保留标准标题栏，点绿色按钮走 AppKit 原生全屏
/// （悬停顶部呼出标题栏、绿键退出、Esc 退出都由系统提供），AVKit 控件条里
/// 的全屏按钮则由 `AVPlayerView` 负责。这里不再自绘任何全屏动画。
@MainActor
final class PlayerWindowController: NSObject, ObservableObject {
    @Published private(set) var isOpen = false
    @Published private(set) var isDetached = false
    @Published private(set) var isAlwaysOnTop = false

    var onCloseRequested: (() -> Void)?

    private var window: PlayerHostWindow?
    private var observers: [NSObjectProtocol] = []
    private static let savedFrameKey = "macDetachedPlayerFrame"
    private static let savedPinKey = "macDetachedPlayerPinned"

    /// 创建分离窗口并把播放组件搬进窗口：
    /// - 自动记忆上次窗口尺寸与位置；
    /// - 根据视频真实宽高比锁定缩放比例（竖屏视频不再拉出大黑边）；
    /// - 恢复上次「置顶」状态。
    func present(frame: CGRect, title: String, aspectRatio: CGFloat? = nil, content: AnyView) {
        close()
        let resolvedFrame = Self.resolveInitialFrame(fallback: frame, aspectRatio: aspectRatio)
        let window = PlayerHostWindow(
            contentRect: resolvedFrame,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.backgroundColor = .black
        window.hasShadow = true
        window.isMovable = true
        window.title = title
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.delegate = self

        if let ratio = aspectRatio, ratio.isFinite, ratio > 0.35, ratio < 3.5 {
            window.contentAspectRatio = NSSize(width: ratio, height: 1)
            window.minSize = ratio < 0.92
                ? NSSize(width: 260, height: 260 / ratio)
                : NSSize(width: 360, height: 360 / ratio)
        } else {
            window.minSize = NSSize(width: 360, height: 220)
        }

        let pinned = UserDefaults.standard.bool(forKey: Self.savedPinKey)
        window.level = pinned ? .floating : .normal
        isAlwaysOnTop = pinned

        window.contentView = NSHostingView(rootView: content)
        self.window = window

        observers.append(NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main
        ) { [weak self, weak window] _ in
            Task { @MainActor in
                guard let self, let window, self.window === window else { return }
                self.saveFrame(window)
                self.teardown()
            }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: NSWindow.didResizeNotification, object: window, queue: .main
        ) { [weak self, weak window] _ in
            Task { @MainActor in
                guard let self, let window, self.window === window else { return }
                self.saveFrame(window)
            }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification, object: window, queue: .main
        ) { [weak self, weak window] _ in
            Task { @MainActor in
                guard let self, let window, self.window === window else { return }
                self.saveFrame(window)
            }
        })
        isOpen = true
        isDetached = true
        PlaybackMenuState.shared.setAlwaysOnTop(pinned)
        window.makeKeyAndOrderFront(nil)
    }

    func toggleAlwaysOnTop() {
        let next = !isAlwaysOnTop
        isAlwaysOnTop = next
        UserDefaults.standard.set(next, forKey: Self.savedPinKey)
        window?.level = next ? .floating : .normal
        PlaybackMenuState.shared.setAlwaysOnTop(next)
    }

    func close() {
        guard let window else { return }
        saveFrame(window)
        teardown()
        window.delegate = nil
        window.contentView = nil
        window.close()
    }

    // MARK: - 内部

    private func saveFrame(_ window: NSWindow) {
        guard !window.styleMask.contains(.fullScreen) else { return }
        let frame = window.frame
        guard frame.width >= 240, frame.height >= 200 else { return }
        UserDefaults.standard.set(NSStringFromRect(frame), forKey: Self.savedFrameKey)
    }

    private static func resolveInitialFrame(fallback: CGRect, aspectRatio: CGFloat?) -> CGRect {
        var rect = fallback
        if let raw = UserDefaults.standard.string(forKey: savedFrameKey) {
            let saved = NSRectFromString(raw)
            let onScreen = NSScreen.screens.contains { $0.visibleFrame.intersects(saved) }
            if onScreen && saved.width >= 260 && saved.height >= 200 {
                rect = saved
            }
        }
        if let ratio = aspectRatio, ratio.isFinite, ratio > 0.35, ratio < 3.5 {
            let area = rect.width * rect.height
            var targetWidth = max(280, min(960, sqrt(area * ratio)))
            var targetHeight = targetWidth / ratio
            if let screenFrame = NSScreen.screens.first(where: { $0.visibleFrame.intersects(rect) })?.visibleFrame ?? NSScreen.main?.visibleFrame {
                let maxH = screenFrame.height * 0.9
                if targetHeight > maxH {
                    targetHeight = maxH
                    targetWidth = max(280, targetHeight * ratio)
                }
            }
            let centerX = rect.midX
            let centerY = rect.midY
            rect = CGRect(x: centerX - targetWidth / 2,
                          y: centerY - targetHeight / 2,
                          width: targetWidth,
                          height: targetHeight)
        }
        return rect
    }

    private func teardown() {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers = []
        window = nil
        isOpen = false
        isDetached = false
        PlaybackMenuState.shared.setAlwaysOnTop(false)
    }
}

extension PlayerWindowController: NSWindowDelegate {
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        // 全屏下先退出全屏；普通状态下把画面收回页面内
        if sender.styleMask.contains(.fullScreen) {
            sender.toggleFullScreen(nil)
            return false
        }
        onCloseRequested?()
        return false
    }
}

#else

import Combine
import Foundation
import SwiftUI
import UIKit

/// iOS 没有「分离为独立窗口」这个概念，这里给一个同名同接口的空实现，
/// 让 `VideoDetailView` 的调用点不必到处散落 `#if os(macOS)`。
/// 「把画面带离页面」这件事在 iOS 由系统**画中画**承担（AVPlayerViewController 自带）。
@MainActor
final class PlayerWindowController: NSObject, ObservableObject {
    @Published private(set) var isOpen = false
    @Published private(set) var isDetached = false
    @Published private(set) var isAlwaysOnTop = false

    var onCloseRequested: (() -> Void)?

    func present(frame: CGRect, title: String, aspectRatio: CGFloat? = nil, content: AnyView) {}
    func toggleAlwaysOnTop() {}
    func close() {}
}

#endif
