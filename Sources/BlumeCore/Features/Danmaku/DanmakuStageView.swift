#if os(macOS)
import AppKit
#else
import UIKit
#endif
import CoreText
import Foundation
import QuartzCore

/// 弹幕类型（滚动 / 顶部 / 底部）。
enum DanmakuBulletKind: Equatable {
    case floating
    case top
    case bottom
}

/// 100% 原生 CoreAnimation 弹幕舞台视图（替代 2,120 行内嵌 DanmakuKit）。
///
/// 核心设计：
/// - 每条在屏弹幕仅为一个轻量 `CALayer`（非完整 `UIView`/`NSView`），位移交由
///   `CABasicAnimation(keyPath: "position.x")` 在系统渲染服务以 120Hz ProMotion 推进；
/// - 暂停/恢复与倍速通过 CoreAnimation `layer.speed` + `timeOffset` 零抖动控制；
/// - 底部弹幕轨道严格按 `paddingBottom` 避让控制栏；
/// - 文字栅格化采用后台有界并发队列 + 单遍 CoreText 描边填充 + `NSCache` 缓存。
@MainActor
final class DanmakuStageView: PlatformView {
    enum Status {
        case stop
        case play
        case pause
    }

    private(set) var status: Status = .stop
    var displayArea: CGFloat = 1.0 {
        didSet { recalculateTracks() }
    }
    var isOverlap = false
    var trackHeight: CGFloat = 26 {
        didSet { recalculateTracks() }
    }
    var paddingTop: CGFloat = 6 {
        didSet { recalculateTracks() }
    }
    var paddingBottom: CGFloat = 40 {
        didSet { recalculateTracks() }
    }
    var entryX: CGFloat = 0
    var enableFloatingDanmaku = true {
        didSet { if !enableFloatingDanmaku { removeBullets(of: .floating) } }
    }
    var enableTopDanmaku = true {
        didSet { if !enableTopDanmaku { removeBullets(of: .top) } }
    }
    var enableBottomDanmaku = true {
        didSet { if !enableBottomDanmaku { removeBullets(of: .bottom) } }
    }
    var playingSpeed: Float = 1.0 {
        didSet {
            let clamped = max(playingSpeed, 0.1)
            guard abs(clamped - appliedSpeed) > 0.01 else { return }
            appliedSpeed = clamped
            if status == .play {
                applyLayerSpeed(clamped)
            }
        }
    }

    private final class LiveBullet: @unchecked Sendable {
        let layer: CALayer
        let model: BilibiliDanmakuModel
        let kind: DanmakuBulletKind
        let trackIndex: Int
        let speedPxPerSec: CGFloat
        let startTime: CFTimeInterval
        let duration: CFTimeInterval
        var renderGeneration: Int = 0

        init(layer: CALayer,
             model: BilibiliDanmakuModel,
             kind: DanmakuBulletKind,
             trackIndex: Int,
             speedPxPerSec: CGFloat,
             startTime: CFTimeInterval,
             duration: CFTimeInterval) {
            self.layer = layer
            self.model = model
            self.kind = kind
            self.trackIndex = trackIndex
            self.speedPxPerSec = speedPxPerSec
            self.startTime = startTime
            self.duration = duration
        }
    }

    private var appliedSpeed: Float = 1.0
    private var liveBullets: [LiveBullet] = []
    /// 复用离屏 `CALayer` 对象池，避免 120Hz 高密度弹幕期间频繁分配/释放图层对象
    private var layerPool: [CALayer] = []
    private static let maxPoolSize = 96
    private var floatingTrackCount = 1
    private var fixedTrackCount = 1

    private func dequeueLayer() -> CALayer {
        if let reused = layerPool.popLast() {
            reused.removeAllAnimations()
            reused.contents = nil
            reused.opacity = 1
            return reused
        }
        let layer = CALayer()
        layer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        layer.allowsEdgeAntialiasing = false
        return layer
    }

    private func recycleLayer(_ layer: CALayer) {
        layer.removeAllAnimations()
        layer.removeFromSuperlayer()
        layer.contents = nil
        if layerPool.count < Self.maxPoolSize {
            layerPool.append(layer)
        }
    }

    /// 所有弹幕统一使用有界并发后台队列栅格化（最多 4 并发），防止高密度弹幕引发线程爆炸。
    private static let renderQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "com.mora.Blume.danmaku.render"
        q.maxConcurrentOperationCount = 4
        q.qualityOfService = .userInitiated
        return q
    }()

    private var rootLayer: CALayer? {
        #if os(macOS)
        if layer == nil { wantsLayer = true }
        return layer
        #else
        return layer
        #endif
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        #if os(macOS)
        wantsLayer = true
        layer?.masksToBounds = false
        layer?.backgroundColor = NSColor.clear.cgColor
        #else
        isUserInteractionEnabled = false
        layer.masksToBounds = false
        layer.backgroundColor = UIColor.clear.cgColor
        #endif
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    #if os(macOS)
    override var isFlipped: Bool { true }
    #endif

    // MARK: - 生命周期控制

    func play() {
        guard let root = rootLayer else { return }
        if status == .pause {
            let pausedTime = root.timeOffset
            root.timeOffset = pausedTime
            root.beginTime = CACurrentMediaTime()
            root.speed = appliedSpeed
        } else if status == .stop {
            root.speed = appliedSpeed
            root.timeOffset = 0
            root.beginTime = 0
        }
        status = .play
    }

    func pause() {
        guard status == .play, let root = rootLayer else { return }
        let pausedTime = root.convertTime(CACurrentMediaTime(), from: nil)
        root.speed = 0
        root.timeOffset = pausedTime
        status = .pause
    }

    func stop() {
        clean()
        if let root = rootLayer {
            root.speed = 1
            root.timeOffset = 0
            root.beginTime = 0
        }
        status = .stop
    }

    func clean() {
        for bullet in liveBullets {
            bullet.renderGeneration &+= 1
            recycleLayer(bullet.layer)
        }
        liveBullets.removeAll(keepingCapacity: true)
    }

    /// 供引擎节拍主动回收已到期的弹幕（防止顶部/底部固定弹幕在稀疏段落永久残留）。
    func pruneExpired() {
        guard !liveBullets.isEmpty else { return }
        pruneFinished(now: currentStageTime())
    }

    // MARK: - 轨道计算

    func recalculateTracks() {
        let usableHeight = max(bounds.height - paddingTop - paddingBottom, trackHeight)
        let areaHeight = max(usableHeight * max(min(displayArea, 1), 0.1), trackHeight)
        let row = max(trackHeight, 12)
        floatingTrackCount = max(1, Int(floor(areaHeight / row)))
        fixedTrackCount = max(1, Int(floor(usableHeight / row)))

        // 视口宽度变化（例如全屏过渡）时同步重算在屏居中弹幕的水平中心，事务外提减少开销
        let centerX = visibleWidth / 2
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for bullet in liveBullets where bullet.kind == .top || bullet.kind == .bottom {
            var pos = bullet.layer.position
            pos.x = centerX
            pos.y = yForTrack(bullet.trackIndex, kind: bullet.kind)
            bullet.layer.position = pos
        }
        CATransaction.commit()
    }

    // MARK: - 发射与拖动回填

    func shoot(danmaku model: BilibiliDanmakuModel) {
        _ = spawn(danmaku: model, progress: 0)
    }

    @discardableResult
    func sync(danmaku model: BilibiliDanmakuModel, at progress: Float) -> Bool {
        spawn(danmaku: model, progress: Double(min(max(progress, 0), 0.99)))
    }

    /// 过渡结束或字号变化后，按新栅格化密度重画在屏弹幕位图（几何完全不动）。
    func rerasterizeLiveBullets(density: CGFloat) {
        for bullet in liveBullets {
            guard abs(bullet.model.renderScale - density) > 0.05 else { continue }
            bullet.model.renderScale = density
            renderContents(for: bullet)
        }
    }

    // MARK: - 内部实现

    private var visibleWidth: CGFloat {
        entryX > 1 ? entryX : max(bounds.width, 1)
    }

    private func currentStageTime() -> CFTimeInterval {
        guard let root = rootLayer else { return CACurrentMediaTime() }
        if status == .pause {
            return root.timeOffset
        }
        return root.convertTime(CACurrentMediaTime(), from: nil)
    }

    private func pruneFinished(now: CFTimeInterval) {
        liveBullets.removeAll { bullet in
            let expired = now >= bullet.startTime + bullet.duration
            if expired {
                // 递增代次使在途后台栅格化失效，防止复用的 CALayer 被旧弹幕位图覆盖
                bullet.renderGeneration &+= 1
                recycleLayer(bullet.layer)
            }
            return expired
        }
    }

    private func spawn(danmaku model: BilibiliDanmakuModel, progress: Double) -> Bool {
        guard let root = rootLayer, isKindEnabled(model.type) else { return false }
        let now = currentStageTime()
        pruneFinished(now: now)

        let width = visibleWidth
        let totalDistance = width + model.size.width
        let duration = max(model.displayTime, 0.5)
        let speedPxPerSec = totalDistance / CGFloat(duration)

        guard let trackIndex = allocateTrack(for: model,
                                             width: width,
                                             speedPxPerSec: speedPxPerSec,
                                             now: now,
                                             progress: progress) else {
            return false
        }

        let bulletLayer = dequeueLayer()
        bulletLayer.bounds = CGRect(origin: .zero, size: model.size)
        bulletLayer.contentsScale = model.renderScale

        let y = yForTrack(trackIndex, kind: model.type)
        let remaining = duration * (1.0 - progress)
        let bullet = LiveBullet(
            layer: bulletLayer,
            model: model,
            kind: model.type,
            trackIndex: trackIndex,
            speedPxPerSec: speedPxPerSec,
            startTime: now - duration * progress,
            duration: duration
        )

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        switch model.type {
        case .floating:
            let startX = width + model.size.width / 2
            let endX = -model.size.width / 2
            let currentX = startX + (endX - startX) * CGFloat(progress)
            bulletLayer.position = CGPoint(x: currentX, y: y)

            let anim = CABasicAnimation(keyPath: "position.x")
            anim.fromValue = currentX
            anim.toValue = endX
            anim.duration = remaining
            anim.isRemovedOnCompletion = false
            anim.fillMode = .forwards
            bulletLayer.add(anim, forKey: "danmaku.scroll")

        case .top, .bottom:
            bulletLayer.position = CGPoint(x: width / 2, y: y)
            let hold = CABasicAnimation(keyPath: "opacity")
            hold.fromValue = 1.0
            hold.toValue = 1.0
            hold.duration = remaining
            hold.isRemovedOnCompletion = false
            hold.fillMode = .forwards
            bulletLayer.add(hold, forKey: "danmaku.hold")
        }
        root.addSublayer(bulletLayer)
        CATransaction.commit()

        liveBullets.append(bullet)
        renderContents(for: bullet)
        return true
    }

    private func renderContents(for bullet: LiveBullet) {
        let model = bullet.model
        let keyString = model.cacheKey as String
        bullet.layer.contentsScale = model.renderScale
        if let cached = DanmakuTextRenderer.image(for: model.cacheKey) {
            bullet.layer.contents = cached
            return
        }
        bullet.renderGeneration &+= 1
        let gen = bullet.renderGeneration
        let size = model.size
        let scale = model.renderScale
        let targetBullet = bullet
        Self.renderQueue.addOperation {
            guard let image = DanmakuTextRenderer.render(model: model, size: size, scale: scale) else { return }
            DanmakuTextRenderer.store(image, for: keyString as NSString)
            DispatchQueue.main.async {
                guard targetBullet.renderGeneration == gen else { return }
                targetBullet.layer.contents = image
            }
        }
    }

    private func allocateTrack(for model: BilibiliDanmakuModel,
                               width: CGFloat,
                               speedPxPerSec: CGFloat,
                               now: CFTimeInterval,
                               progress: Double) -> Int? {
        let count = model.type == .floating ? floatingTrackCount : fixedTrackCount
        guard count > 0 else { return nil }

        for track in 0..<count {
            if isTrackAvailable(track,
                                kind: model.type,
                                newWidth: model.size.width,
                                newSpeed: speedPxPerSec,
                                newDuration: model.displayTime,
                                stageWidth: width,
                                now: now,
                                progress: progress) {
                return track
            }
        }
        if isOverlap {
            // 允许重叠时优先挑当前最不拥挤的轨道，避免随机把新弹幕直接糊在最密的那一行
            var bestTrack = 0
            var bestCount = Int.max
            for track in 0..<count {
                let c = liveBullets.reduce(0) { $0 + ($1.kind == model.type && $1.trackIndex == track ? 1 : 0) }
                if c < bestCount {
                    bestCount = c
                    bestTrack = track
                }
            }
            return bestTrack
        }
        return nil
    }

    private func isTrackAvailable(_ track: Int,
                                  kind: DanmakuBulletKind,
                                  newWidth: CGFloat,
                                  newSpeed: CGFloat,
                                  newDuration: Double,
                                  stageWidth: CGFloat,
                                  now: CFTimeInterval,
                                  progress: Double) -> Bool {
        let minGap: CGFloat = 24
        let newLeadX = stageWidth - (stageWidth + newWidth) * CGFloat(progress)
        let newTailX = newLeadX + newWidth

        // 零堆分配直接遍历 liveBullets（避免在热循环中反复 filter 生成临时数组）
        for peer in liveBullets where peer.kind == kind && peer.trackIndex == track {
            if kind != .floating {
                return false
            }
            let elapsed = max(now - peer.startTime, 0)
            let peerLeadX = stageWidth - CGFloat(elapsed) * peer.speedPxPerSec
            let peerTailX = peerLeadX + peer.model.size.width
            // 当前时刻物理重叠或间距不足
            if newLeadX < peerTailX + minGap && newTailX + minGap > peerLeadX {
                return false
            }
            // 追尾检查：新弹幕更快时，检查在旧弹幕离开左边缘前会不会追上
            if newSpeed > peer.speedPxPerSec && newLeadX >= peerTailX {
                let peerRemaining = max(peer.duration - elapsed, 0)
                let gap = newLeadX - peerTailX
                if CGFloat(peerRemaining) * (newSpeed - peer.speedPxPerSec) > gap - minGap {
                    return false
                }
            }
        }
        return true
    }

    private func yForTrack(_ track: Int, kind: DanmakuBulletKind) -> CGFloat {
        let row = max(trackHeight, 12)
        switch kind {
        case .floating, .top:
            return paddingTop + (CGFloat(track) + 0.5) * row
        case .bottom:
            return max(bounds.height - paddingBottom - (CGFloat(track) + 0.5) * row, row * 0.5)
        }
    }

    private func isKindEnabled(_ kind: DanmakuBulletKind) -> Bool {
        switch kind {
        case .floating: return enableFloatingDanmaku
        case .top: return enableTopDanmaku
        case .bottom: return enableBottomDanmaku
        }
    }

    private func removeBullets(of kind: DanmakuBulletKind) {
        liveBullets.removeAll { bullet in
            guard bullet.kind == kind else { return false }
            bullet.renderGeneration &+= 1
            recycleLayer(bullet.layer)
            return true
        }
    }

    private func applyLayerSpeed(_ newSpeed: Float) {
        guard let root = rootLayer else { return }
        let now = root.convertTime(CACurrentMediaTime(), from: nil)
        root.timeOffset = now
        root.beginTime = CACurrentMediaTime()
        root.speed = newSpeed
    }
}
