import SwiftUI

#if os(macOS)
import AppKit
#endif

/// 锚定卡片弹窗的展开方向。
enum CardPopoverDirection {
    /// 从按钮下边缘向下展开（非全屏外置工具栏）
    case down
    /// 从按钮上边缘向上展开（全屏贴底控制栏）
    case up
}

extension View {
    /// 以点击按钮为锚点、严格按指定方向展开/收起的原生卡片弹窗。
    ///
    /// macOS 26 上 SwiftUI `.popover` 的 `NSPopover` 即使卡在按钮下方，入场动画
    /// 仍可能从更下方往上弹。这里在 macOS 改用无边框子窗口 `NSPanel` 配合 SwiftUI
    /// `scaleEffect(anchor:)` + 位移动画，保证：
    /// - 向下展开时从按钮下边缘顺滑向下落出，收起时原路缩回按钮；
    /// - 向上展开时从按钮上边缘顺滑向上展开，绝不翻转闪跳；
    /// - 不被分栏/滚动容器裁切，支持点空白处与 `Esc` 关闭。
    @ViewBuilder
    func anchoredCardPopover<Content: View>(
        isPresented: Binding<Bool>,
        direction: CardPopoverDirection = .down,
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        #if os(macOS)
        background(
            AnchoredCardPopoverHost(
                isPresented: isPresented,
                direction: direction,
                content: content
            )
            .allowsHitTesting(false)
        )
        #else
        popover(
            isPresented: isPresented,
            arrowEdge: direction == .down ? .top : .bottom
        ) {
            content()
                .biliPresentationCompactPopover()
        }
        #endif
    }
}

#if os(macOS)

private final class CardPopoverAnimationState: ObservableObject {
    @Published var isVisible = false
}

private struct AnchoredCardPopoverSurface<Content: View>: View {
    static var shadowPadding: CGFloat { 22 }

    let direction: CardPopoverDirection
    @ObservedObject var state: CardPopoverAnimationState
    let content: Content

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 16, style: .continuous)
    }

    var body: some View {
        content
            .background {
                shape
                    .fill(.regularMaterial)
                    .overlay {
                        shape.strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.75)
                    }
            }
            .clipShape(shape)
            .shadow(
                color: .black.opacity(0.24),
                radius: 16,
                x: 0,
                y: direction == .down ? 7 : -7
            )
            .scaleEffect(
                state.isVisible ? 1.0 : 0.90,
                anchor: direction == .down ? .top : .bottom
            )
            .offset(y: state.isVisible ? 0 : (direction == .down ? -14 : 14))
            .opacity(state.isVisible ? 1.0 : 0.0)
            .padding(Self.shadowPadding)
    }
}

private final class AnchoredCardPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private struct AnchoredCardPopoverHost<Content: View>: NSViewRepresentable {
    @Binding var isPresented: Bool
    let direction: CardPopoverDirection
    let content: () -> Content

    func makeCoordinator() -> Coordinator {
        Coordinator(isPresented: $isPresented)
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.setAccessibilityHidden(true)
        context.coordinator.anchorView = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.anchorView = nsView
        context.coordinator.isPresentedBinding = $isPresented
        context.coordinator.direction = direction
        context.coordinator.updateContent(content())

        if isPresented {
            context.coordinator.showIfNeeded()
        } else {
            context.coordinator.dismissIfNeeded()
        }
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.forceClose()
    }

    @MainActor
    final class Coordinator {
        weak var anchorView: NSView?
        var isPresentedBinding: Binding<Bool>
        var direction: CardPopoverDirection = .down

        private var panel: AnchoredCardPanel?
        private var hostingController: NSHostingController<AnchoredCardPopoverSurface<Content>>?
        private let animState = CardPopoverAnimationState()
        private var latestContent: Content?
        private var isShown = false
        private var transitionToken = 0
        private var localClickMonitor: Any?
        private var globalClickMonitor: Any?
        private var keyMonitor: Any?
        private var resignObserver: NSObjectProtocol?
        private var closeObserver: NSObjectProtocol?

        init(isPresented: Binding<Bool>) {
            self.isPresentedBinding = isPresented
        }

        deinit {
            let local = localClickMonitor
            let global = globalClickMonitor
            let key = keyMonitor
            let resign = resignObserver
            let close = closeObserver
            if let local { NSEvent.removeMonitor(local) }
            if let global { NSEvent.removeMonitor(global) }
            if let key { NSEvent.removeMonitor(key) }
            if let resign { NotificationCenter.default.removeObserver(resign) }
            if let close { NotificationCenter.default.removeObserver(close) }
        }

        func updateContent(_ content: Content) {
            latestContent = content
            guard let hostingController else { return }
            hostingController.rootView = AnchoredCardPopoverSurface(
                direction: direction,
                state: animState,
                content: content
            )
            if isShown, let panel, let anchorView, let parent = anchorView.window {
                let targetFrame = computePanelFrame(
                    hostingView: hostingController.view,
                    anchorView: anchorView,
                    parentWindow: parent
                )
                if abs(panel.frame.width - targetFrame.width) > 0.5
                    || abs(panel.frame.height - targetFrame.height) > 0.5 {
                    panel.setFrame(targetFrame, display: true)
                }
            }
        }

        func showIfNeeded() {
            guard !isShown else { return }
            guard let anchorView, let parent = anchorView.window, let content = latestContent else {
                return
            }
            isShown = true
            transitionToken += 1
            let token = transitionToken

            animState.isVisible = false

            let root = AnchoredCardPopoverSurface(
                direction: direction,
                state: animState,
                content: content
            )
            let hc = NSHostingController(rootView: root)
            hc.view.wantsLayer = true
            hc.view.layer?.backgroundColor = NSColor.clear.cgColor
            hostingController = hc

            let panel = AnchoredCardPanel(
                contentRect: NSRect(x: 0, y: 0, width: 260, height: 200),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.isFloatingPanel = true
            panel.hidesOnDeactivate = false
            panel.level = .popUpMenu
            panel.becomesKeyOnlyIfNeeded = true
            panel.contentViewController = hc
            self.panel = panel

            // 预布局并计算精确尺寸与屏幕坐标，确保首帧即落在目标位置
            hc.view.layoutSubtreeIfNeeded()
            let frame = computePanelFrame(
                hostingView: hc.view,
                anchorView: anchorView,
                parentWindow: parent
            )
            panel.setFrame(frame, display: true)
            parent.addChildWindow(panel, ordered: .above)
            panel.orderFront(nil)

            installMonitors(parentWindow: parent)

            // 下一帧启动顺滑的定向展开动画
            DispatchQueue.main.async { [weak self] in
                guard let self, self.transitionToken == token, self.isShown else { return }
                withAnimation(.spring(response: 0.24, dampingFraction: 0.84)) {
                    self.animState.isVisible = true
                }
            }
        }

        func dismissIfNeeded() {
            guard isShown else { return }
            isShown = false
            transitionToken += 1
            let token = transitionToken
            removeMonitors()

            withAnimation(.easeOut(duration: 0.13)) {
                animState.isVisible = false
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) { [weak self] in
                guard let self, self.transitionToken == token, !self.isShown else { return }
                self.detachPanel()
            }
        }

        func forceClose() {
            isShown = false
            transitionToken += 1
            removeMonitors()
            detachPanel()
        }

        private func detachPanel() {
            guard let panel else { return }
            panel.parent?.removeChildWindow(panel)
            panel.orderOut(nil)
            self.panel = nil
            self.hostingController = nil
        }

        private func requestDismiss() {
            if isPresentedBinding.wrappedValue {
                isPresentedBinding.wrappedValue = false
            }
            dismissIfNeeded()
        }

        private func computePanelFrame(
            hostingView: NSView,
            anchorView: NSView,
            parentWindow: NSWindow
        ) -> NSRect {
            let pad = AnchoredCardPopoverSurface<Content>.shadowPadding
            let fitting = hostingView.fittingSize
            let panelW = max(fitting.width, 160)
            let panelH = max(fitting.height, 80)

            let anchorInWindow = anchorView.convert(anchorView.bounds, to: nil)
            let anchorOnScreen = parentWindow.convertToScreen(anchorInWindow)
            let visible = (parentWindow.screen ?? NSScreen.main)?.visibleFrame
                ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

            let visibleW = panelW - pad * 2
            let visibleH = panelH - pad * 2

            // 水平以按钮中心对齐，并限制在屏幕可视区域内
            var cardX = anchorOnScreen.midX - visibleW / 2
            cardX = max(visible.minX + 10, min(cardX, visible.maxX - visibleW - 10))

            // 垂直严格按指定方向贴着按钮展开
            var cardY: CGFloat
            switch direction {
            case .down:
                cardY = anchorOnScreen.minY - 8 - visibleH
                if cardY < visible.minY + 10 {
                    cardY = visible.minY + 10
                }
            case .up:
                cardY = anchorOnScreen.maxY + 8
                if cardY + visibleH > visible.maxY - 10 {
                    cardY = visible.maxY - 10 - visibleH
                }
            }

            return NSRect(x: cardX - pad, y: cardY - pad, width: panelW, height: panelH)
        }

        private func installMonitors(parentWindow: NSWindow) {
            removeMonitors()
            let pad = AnchoredCardPopoverSurface<Content>.shadowPadding

            localClickMonitor = NSEvent.addLocalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown]
            ) { [weak self] event in
                guard let self, self.isShown, let panel = self.panel else { return event }
                let screenPoint = NSEvent.mouseLocation
                // 点在卡片可见区域内：正常响应内部交互
                if panel.frame.insetBy(dx: pad, dy: pad).contains(screenPoint) {
                    return event
                }
                // 点在触发按钮本身：交给按钮 action 自己 toggle，避免刚关又开
                if let anchor = self.anchorView, let win = anchor.window {
                    let rect = win.convertToScreen(anchor.convert(anchor.bounds, to: nil))
                    if rect.insetBy(dx: -4, dy: -4).contains(screenPoint) {
                        return event
                    }
                }
                self.requestDismiss()
                return event
            }

            globalClickMonitor = NSEvent.addGlobalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown]
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.requestDismiss()
                }
            }

            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, self.isShown else { return event }
                if event.keyCode == 53 { // Esc
                    self.requestDismiss()
                    return nil
                }
                return event
            }

            resignObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didResignActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.requestDismiss()
                }
            }

            closeObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification,
                object: parentWindow,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.requestDismiss()
                }
            }
        }

        private func removeMonitors() {
            if let m = localClickMonitor { NSEvent.removeMonitor(m); localClickMonitor = nil }
            if let m = globalClickMonitor { NSEvent.removeMonitor(m); globalClickMonitor = nil }
            if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil }
            if let o = resignObserver { NotificationCenter.default.removeObserver(o); resignObserver = nil }
            if let o = closeObserver { NotificationCenter.default.removeObserver(o); closeObserver = nil }
        }
    }
}

#endif
