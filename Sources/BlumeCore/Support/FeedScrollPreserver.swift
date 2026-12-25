import Foundation
import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// 浏览位置与当前选中标签的轻量持久化（用于杀进程重开后原地恢复推荐流与当前标签）。
@MainActor
enum BrowseStateStore {
    private static let lastTabKey = "browse.lastTab"
    private static let lastHomeSegmentKey = "browse.lastHomeSegment"
    private static let lastMineSegmentKey = "browse.lastMineSegment"
    private static let scrollOffsetPrefix = "browse.scrollOffset."
    private static let defaults = UserDefaults.standard

    static func lastTabRaw() -> String? {
        defaults.string(forKey: lastTabKey)
    }

    static func saveLastTabRaw(_ raw: String) {
        defaults.set(raw, forKey: lastTabKey)
    }

    static func lastHomeSegment() -> Int {
        defaults.integer(forKey: lastHomeSegmentKey)
    }

    static func saveLastHomeSegment(_ index: Int) {
        defaults.set(max(0, index), forKey: lastHomeSegmentKey)
    }

    static func lastMineSegment() -> Int {
        defaults.integer(forKey: lastMineSegmentKey)
    }

    static func saveLastMineSegment(_ index: Int) {
        defaults.set(max(0, index), forKey: lastMineSegmentKey)
    }

    static func scrollOffset(for key: String) -> CGFloat {
        let value = defaults.double(forKey: scrollOffsetPrefix + key)
        return value.isFinite && value > 0 ? CGFloat(value) : 0
    }

    static func saveScrollOffset(_ y: CGFloat, for key: String) {
        let clamped = y.isFinite ? max(0, Double(y)) : 0
        let fullKey = scrollOffsetPrefix + key
        if clamped < 1 {
            defaults.removeObject(forKey: fullKey)
        } else {
            defaults.set(clamped, forKey: fullKey)
        }
    }

    static func clearScrollOffsets() {
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(scrollOffsetPrefix) {
            defaults.removeObject(forKey: key)
        }
    }
}

extension View {
    /// **必须挂在 `ScrollView` 内部的内容容器上**（通过零侵入背景探针直接定位所属的原生
    /// `UIScrollView` / `NSScrollView`）。
    ///
    /// 彻底移除 SwiftUI `.scrollPosition($binding)` 双向接管与延迟 `scrollTo`：
    /// - 正常滑动、惯性、橡皮筋、点状态栏回顶 100% 由原生滚动容器负责，零状态写入、零弹动；
    /// - 真正切到后台前直接从原生滚动容器读取精确 `contentOffset`（含 `adjustedContentInset`）；
    /// - 回到前台若系统正常保住位置则完全不干预；仅当被意外归零时才同步无动画写回原偏移；
    /// - 对开启 `restoreAcrossLaunch` 的推荐流，在冷启动首次有效布局帧同步定位到上次阅读位置。
    func nativeScrollAnchor(key: String,
                            isContentReady: Bool = true,
                            restoreAcrossLaunch: Bool = false,
                            resetToken: Int = 0) -> some View {
        background(alignment: .top) {
            NativeScrollAnchorProbe(
                key: key,
                isContentReady: isContentReady,
                restoreAcrossLaunch: restoreAcrossLaunch,
                resetToken: resetToken
            )
            .frame(width: 1, height: 1)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

#if os(iOS)
private struct NativeScrollAnchorProbe: UIViewRepresentable {
    let key: String
    let isContentReady: Bool
    let restoreAcrossLaunch: Bool
    let resetToken: Int

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        view.configure(key: key,
                       isContentReady: isContentReady,
                       restoreAcrossLaunch: restoreAcrossLaunch,
                       resetToken: resetToken)
        return view
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {
        uiView.configure(key: key,
                         isContentReady: isContentReady,
                         restoreAcrossLaunch: restoreAcrossLaunch,
                         resetToken: resetToken)
    }

    final class ProbeView: UIView {
        private weak var trackedScrollView: UIScrollView?
        private var key = ""
        private var isContentReady = false
        private var restoreAcrossLaunch = false
        private var lastResetToken: Int?
        private var pendingLaunchY: CGFloat?
        private var savedBeforeBackgroundY: CGFloat?
        private var observers: [NSObjectProtocol] = []
        private var foregroundCheckScheduled = false

        override init(frame: CGRect) {
            super.init(frame: frame)
            installObservers()
        }

        required init?(coder: NSCoder) {
            super.init(coder: coder)
            installObservers()
        }

        deinit {
            let center = NotificationCenter.default
            for token in observers {
                center.removeObserver(token)
            }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            attachScrollViewIfNeeded()
            applyPendingLaunchRestoreIfReady()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            attachScrollViewIfNeeded()
            applyPendingLaunchRestoreIfReady()
        }

        private var launchRestoreAttempts = 0

        func configure(key: String,
                       isContentReady: Bool,
                       restoreAcrossLaunch: Bool,
                       resetToken: Int) {
            let keyChanged = self.key != key
            if keyChanged {
                self.key = key
                self.savedBeforeBackgroundY = nil
                self.launchRestoreAttempts = 0
                if restoreAcrossLaunch {
                    let saved = BrowseStateStore.scrollOffset(for: key)
                    self.pendingLaunchY = saved > 2 ? saved : nil
                } else {
                    self.pendingLaunchY = nil
                }
            }

            if lastResetToken == nil {
                lastResetToken = resetToken
            } else if lastResetToken != resetToken {
                lastResetToken = resetToken
                pendingLaunchY = nil
                savedBeforeBackgroundY = nil
                if restoreAcrossLaunch {
                    BrowseStateStore.saveScrollOffset(0, for: key)
                }
                if !keyChanged, let sv = trackedScrollView {
                    let isRefreshing = sv.refreshControl?.isRefreshing == true
                    if !sv.isTracking, !sv.isDragging, !isRefreshing, liveScrolledY(in: sv) > 1 {
                        setScrolledY(0, in: sv)
                    }
                }
            }

            self.isContentReady = isContentReady
            self.restoreAcrossLaunch = restoreAcrossLaunch
            attachScrollViewIfNeeded()
            applyPendingLaunchRestoreIfReady()
        }

        private func attachScrollViewIfNeeded() {
            if trackedScrollView != nil { return }
            var cursor = superview
            while let view = cursor {
                if let sv = view as? UIScrollView {
                    trackedScrollView = sv
                    return
                }
                cursor = view.superview
            }
        }

        private func installObservers() {
            let center = NotificationCenter.default
            observers.append(
                center.addObserver(forName: UIApplication.willResignActiveNotification,
                                   object: nil,
                                   queue: .main) { [weak self] _ in
                    self?.persistLiveOffset()
                }
            )
            observers.append(
                center.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                                   object: nil,
                                   queue: .main) { [weak self] _ in
                    self?.captureBeforeBackground()
                }
            )
            observers.append(
                center.addObserver(forName: UIApplication.willEnterForegroundNotification,
                                   object: nil,
                                   queue: .main) { [weak self] _ in
                    self?.scheduleForegroundVerification()
                }
            )
        }

        private func liveScrolledY(in sv: UIScrollView) -> CGFloat {
            max(0, sv.contentOffset.y + sv.adjustedContentInset.top)
        }

        private func maxScrolledY(in sv: UIScrollView) -> CGFloat {
            let total = sv.contentSize.height + sv.adjustedContentInset.top + sv.adjustedContentInset.bottom
            return max(0, total - sv.bounds.height)
        }

        private func setScrolledY(_ targetY: CGFloat, in sv: UIScrollView) {
            if targetY <= 0, (sv.refreshControl?.isRefreshing == true || liveScrolledY(in: sv) <= 1) {
                return
            }
            let maxY = maxScrolledY(in: sv)
            guard maxY > 0 else { return }
            let clamped = min(max(0, targetY), maxY)
            let rawY = clamped - sv.adjustedContentInset.top
            guard abs(sv.contentOffset.y - rawY) > 1 else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            sv.setContentOffset(CGPoint(x: sv.contentOffset.x, y: rawY), animated: false)
            CATransaction.commit()
        }

        private func persistLiveOffset() {
            guard restoreAcrossLaunch,
                  let sv = trackedScrollView,
                  sv.bounds.height > 0,
                  sv.contentSize.height > 0 else { return }
            let y = liveScrolledY(in: sv)
            BrowseStateStore.saveScrollOffset(y, for: key)
        }

        private func captureBeforeBackground() {
            attachScrollViewIfNeeded()
            guard let sv = trackedScrollView,
                  sv.bounds.height > 0,
                  sv.contentSize.height > 0 else { return }
            let y = liveScrolledY(in: sv)
            if restoreAcrossLaunch {
                BrowseStateStore.saveScrollOffset(y, for: key)
            }
            if y > 24 {
                savedBeforeBackgroundY = y
                AppLog.app.debug("[SCROLL] captured bg \(key) y=\(Int(y)) max=\(Int(maxScrolledY(in: sv)))")
            } else {
                savedBeforeBackgroundY = nil
            }
        }

        private func scheduleForegroundVerification() {
            guard let targetY = savedBeforeBackgroundY, targetY > 24 else { return }
            guard !foregroundCheckScheduled else { return }
            foregroundCheckScheduled = true

            let verify: () -> Void = { [weak self] in
                guard let self,
                      let sv = self.trackedScrollView,
                      !sv.isTracking,
                      !sv.isDragging else {
                    self?.foregroundCheckScheduled = false
                    self?.savedBeforeBackgroundY = nil
                    return
                }
                let actualY = self.liveScrolledY(in: sv)
                let maxY = self.maxScrolledY(in: sv)
                if actualY <= 4, maxY > 24 {
                    self.setScrolledY(targetY, in: sv)
                    AppLog.app.debug("[SCROLL] restored fg \(self.key) \(Int(actualY)) -> \(Int(min(targetY, maxY)))")
                }
            }

            // 回前台首帧及布局完成后的下一轮 runloop 各核验一次；
            // 若位置本身没丢（actualY > 4），两次都直接放行，零干预零弹动。
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                verify()
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    verify()
                    self.savedBeforeBackgroundY = nil
                    self.foregroundCheckScheduled = false
                }
            }
        }

        private func applyPendingLaunchRestoreIfReady() {
            guard restoreAcrossLaunch,
                  isContentReady,
                  let targetY = pendingLaunchY,
                  targetY > 2,
                  let sv = trackedScrollView,
                  sv.bounds.height > 0,
                  sv.contentSize.height > sv.bounds.height else { return }
            if sv.isTracking || sv.isDragging {
                pendingLaunchY = nil
                return
            }
            let maxY = maxScrolledY(in: sv)
            setScrolledY(targetY, in: sv)
            launchRestoreAttempts += 1
            if maxY >= targetY - 2 || launchRestoreAttempts >= 6 {
                pendingLaunchY = nil
                AppLog.app.debug("[SCROLL] restored launch \(key) -> \(Int(min(targetY, maxY)))")
            }
        }
    }
}
#elseif os(macOS)
private struct NativeScrollAnchorProbe: NSViewRepresentable {
    let key: String
    let isContentReady: Bool
    let restoreAcrossLaunch: Bool
    let resetToken: Int

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.configure(key: key,
                       isContentReady: isContentReady,
                       restoreAcrossLaunch: restoreAcrossLaunch,
                       resetToken: resetToken)
        return view
    }

    func updateNSView(_ nsView: ProbeView, context: Context) {
        nsView.configure(key: key,
                         isContentReady: isContentReady,
                         restoreAcrossLaunch: restoreAcrossLaunch,
                         resetToken: resetToken)
    }

    final class ProbeView: NSView {
        private weak var trackedScrollView: NSScrollView?
        private var key = ""
        private var isContentReady = false
        private var restoreAcrossLaunch = false
        private var lastResetToken: Int?
        private var pendingLaunchY: CGFloat?
        private var observers: [NSObjectProtocol] = []

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            installObservers()
        }

        required init?(coder: NSCoder) {
            super.init(coder: coder)
            installObservers()
        }

        deinit {
            let center = NotificationCenter.default
            for token in observers {
                center.removeObserver(token)
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            attachScrollViewIfNeeded()
            applyPendingLaunchRestoreIfReady()
        }

        override func layout() {
            super.layout()
            attachScrollViewIfNeeded()
            applyPendingLaunchRestoreIfReady()
        }

        func configure(key: String,
                       isContentReady: Bool,
                       restoreAcrossLaunch: Bool,
                       resetToken: Int) {
            let keyChanged = self.key != key
            if keyChanged {
                self.key = key
                if restoreAcrossLaunch {
                    let saved = BrowseStateStore.scrollOffset(for: key)
                    self.pendingLaunchY = saved > 2 ? saved : nil
                } else {
                    self.pendingLaunchY = nil
                }
            }

            if lastResetToken == nil {
                lastResetToken = resetToken
            } else if lastResetToken != resetToken {
                lastResetToken = resetToken
                pendingLaunchY = nil
                if restoreAcrossLaunch {
                    BrowseStateStore.saveScrollOffset(0, for: key)
                }
                if !keyChanged, let sv = trackedScrollView {
                    let topY = -sv.contentInsets.top
                    sv.contentView.scroll(to: NSPoint(x: 0, y: topY))
                    sv.reflectScrolledClipView(sv.contentView)
                }
            }

            self.isContentReady = isContentReady
            self.restoreAcrossLaunch = restoreAcrossLaunch
            attachScrollViewIfNeeded()
            applyPendingLaunchRestoreIfReady()
        }

        private func attachScrollViewIfNeeded() {
            if trackedScrollView != nil { return }
            trackedScrollView = enclosingScrollView
        }

        private func installObservers() {
            let center = NotificationCenter.default
            observers.append(
                center.addObserver(forName: NSApplication.willTerminateNotification,
                                   object: nil,
                                   queue: .main) { [weak self] _ in
                    self?.persistLiveOffset()
                }
            )
            observers.append(
                center.addObserver(forName: NSApplication.willResignActiveNotification,
                                   object: nil,
                                   queue: .main) { [weak self] _ in
                    self?.persistLiveOffset()
                }
            )
        }

        private func persistLiveOffset() {
            guard restoreAcrossLaunch, let sv = trackedScrollView else { return }
            let y = max(0, sv.contentView.bounds.origin.y + sv.contentInsets.top)
            BrowseStateStore.saveScrollOffset(y, for: key)
        }

        private func applyPendingLaunchRestoreIfReady() {
            guard restoreAcrossLaunch,
                  isContentReady,
                  let targetY = pendingLaunchY,
                  targetY > 2,
                  let sv = trackedScrollView,
                  let doc = sv.documentView else { return }
            let total = doc.bounds.height + sv.contentInsets.top + sv.contentInsets.bottom
            let maxY = max(0, total - sv.contentView.bounds.height)
            guard maxY > 0 else { return }
            pendingLaunchY = nil
            let clamped = min(max(0, targetY), maxY)
            sv.contentView.scroll(to: NSPoint(x: 0, y: clamped - sv.contentInsets.top))
            sv.reflectScrolledClipView(sv.contentView)
        }
    }
}
#endif
