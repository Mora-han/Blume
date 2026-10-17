//
//  DanmakuTrack.swift
//  DanmakuKit
//
//  Created by Q YiZhong on 2020/8/17.
//

// Use shared platform typealiases (PlatformView, etc.) from PlatformTypes.swift
#if os(macOS)
#if os(macOS)
import AppKit
#else
import UIKit
#endif
#else
import UIKit
#endif

let MAX_FLOAT_X = CGFloat.infinity / 2.0

//MARK: DanmakuTrack

protocol DanmakuTrack {
    
    var positionY: CGFloat { get set }
    
    var index: UInt { get set }
    
    var stopClosure: ((_ cell: DanmakuCell) -> Void)? { get set }
    
    var danmakuCount: Int { get }
    
    var isOverlap: Bool { get set }
    
    var playingSpeed: Float { get set }
    
    init(view: PlatformView)
    
    func shoot(danmaku: DanmakuCell)
    
    func canShoot(danmaku: DanmakuCellModel) -> Bool
    
    func play()
    
    func pause()
    
    func stop()
    
    func pause(_ danmaku: DanmakuCellModel) -> Bool
    
    func play(_ danmaku: DanmakuCellModel) -> Bool
    
    func sync(_ danmaku: DanmakuCell, at progress: Float)
    
    func syncAndPlay(_ danmaku: DanmakuCell, at progress: Float)
    
    func canSync(_ danmaku: DanmakuCellModel, at progress: Float) -> Bool
    
    func clean()
    
}

let FLOATING_ANIMATION_KEY = "FLOATING_ANIMATION_KEY"
let TOP_ANIMATION_KEY = "TOP_ANIMATION_KEY"
let DANMAKU_CELL_KEY = "DANMAKU_CELL_KEY"

/// 横滚弹幕的横向起点（舞台坐标）。
///
/// 优先用引擎写入的「屏幕右缘」入口（`DanmakuView.entryX`）：舞台层按
/// "全屏跟随比例 × 字号缩放" 缩放时，舞台右缘会落在屏幕**内侧**，从
/// `bounds.width` 发射的弹幕会凭空出现在画面里。未设置时退回舞台宽（原行为）。
private func scrollStartX(_ view: PlatformView) -> CGFloat {
    max(view.bounds.width, (view as? DanmakuView)?.entryX ?? 0)
}

/// 「居中」类弹幕（顶部/底部）的横向居中基准。
///
/// 必须用 `entryX` 而不是 `bounds.width`：舞台层是按 `displayScale` 缩放后
/// 再摆放的，`bounds.width` 恒为**页内基准宽**（建立舞台时定下，全屏后不变）。
/// 全屏时可见宽度换算回舞台坐标是 `视口宽 ÷ 缩放`（= `entryX`），两者不等，
/// 用 `bounds.width` 居中就会把顶部/底部弹幕摆到「页内中心」的位置上——
/// 视觉上就是「全屏时居中弹幕没有居中」。
///
/// 实测（横屏视频 + 强制旋转，全屏过渡 scale 从 0.24 平滑走到 1.62）：
/// 旧公式把屏幕中心 200.8 处的弹幕摆到了 321.3（偏 120pt）；改用 entryX 后
/// 回到 200.8，与视口中心逐点相等。
private func centeredOriginX(_ view: PlatformView, cellWidth: CGFloat) -> CGFloat {
    // entryX = 当前可见宽度（舞台坐标）= 视口宽 ÷ 舞台缩放，由 overlay 每次布局写入。
    // 没写过（0）时退回舞台基准宽——那是「还没进过布局」的初始状态。
    let entry = (view as? DanmakuView)?.entryX ?? 0
    let visible = entry > 0 ? entry : view.bounds.width
    return (visible - cellWidth) / 2.0
}

//MARK: DanmakuFloatingTrack

class DanmakuFloatingTrack: NSObject, DanmakuTrack, CAAnimationDelegate {
    
    var positionY: CGFloat = 0 {
        didSet {
            // Match DanmuKitMac behavior: do not mutate CALayer position on macOS while animating.
            // iOS 这里同样**只能用 `frame`**：`layer.position` 的 Y 方向取决于图层几何是否翻转，
            // 与视图 `frame` 未必一致，这正是 iOS 上弹幕整体上下颠倒的来源。
            #if !os(macOS)
            cells.forEach {
                $0.frame.origin.y = positionY - $0.bounds.height / 2.0
            }
            #endif
        }
    }
    
    var index: UInt = 0
    
    var stopClosure: ((_ cell: DanmakuCell) -> Void)?
    
    var isOverlap: Bool = false
    
    var danmakuCount: Int {
        return cells.count
    }
    
    var playingSpeed: Float = 1.0
    
    private var cells: [DanmakuCell] = []
    
    private weak var view: PlatformView?
    
    required init(view: PlatformView) {
        self.view = view
    }
    
    func shoot(danmaku: DanmakuCell) {
        cells.append(danmaku)
        // 两端统一用 `frame`（视图坐标，Y 向下）：`layer.position` 的 Y 方向依赖图层几何，
        // 与 `frame` 未必一致，是 iOS 上弹幕上下颠倒的来源。
        // 起点用 scrollStartX：贴着**屏幕**右缘发射，而不是舞台右缘
        let startX = scrollStartX(view!)
        danmaku.frame = CGRect(x: startX, y: positionY - danmaku.bounds.height / 2.0, width: danmaku.bounds.width, height: danmaku.bounds.height)
        danmaku.model?.track = index
        prepare(danmaku: danmaku)
        addAnimation(to: danmaku)
        danmaku.enterTrack()
    }
    
    func canShoot(danmaku: DanmakuCellModel) -> Bool {
        guard !isOverlap else { return true }
        //初中数学的追击问题
        guard let cell = cells.last else { return true }
        guard let cellModel = cell.model else { return true }
        
        //1. 获取前一个cell剩余的运动时间
        let startX = scrollStartX(view!)
        let preWidth = startX + cell.frame.width
        let nextWidth = startX + danmaku.size.width
        let preRight = max(cell.realFrame.maxX, 0)
        let preCellTime = min(preRight / preWidth * CGFloat(cellModel.displayTime), CGFloat(cellModel.displayTime))
        //2. 计算出路程差，减10防止刚好追上
        let distance = startX - preRight - 10
        guard distance >= 0 else {
            //路程小于0说明当前轨道有一条弹幕刚发送
            return false
        }
        let preV = preWidth / CGFloat(cellModel.displayTime)
        let nextV = nextWidth / CGFloat(danmaku.displayTime)
        //3. 计算出速度差
        if nextV - preV <= 0 {
            //速度差小于等于0说明永远也追不上
            return true
        }
        //4. 计算出追击时间
        let time = (distance / (nextV - preV))
        
        if time < preCellTime {
            //弹幕会追击到前一个
            return false
        }
        
        return true
    }
    
    func play() {
        cells.forEach {
            addAnimation(to: $0)
        }
    }
    
    func play(_ danmaku: DanmakuCellModel) -> Bool {
        guard let findCell = cells.first(where: { (c) -> Bool in
            return c.model?.isEqual(to: danmaku) ?? false
        }) else { return false }
        #if os(macOS)
        if let layer = findCell.layer {
            let pausedTime = layer.timeOffset
            layer.speed = 1.0
            layer.timeOffset = 0.0
            layer.beginTime = CACurrentMediaTime() - pausedTime
        }
        #else
        addAnimation(to: findCell)
        #endif
        return true
    }

    func pause() {
        cells.forEach {
            let rf = $0.realFrame
            $0.frame.origin = CGPoint(x: rf.midX - $0.bounds.width / 2.0, y: rf.midY - $0.bounds.height / 2.0)
            #if os(macOS)
            $0.backingLayer?.removeAllAnimations()
            #else
            $0.layer.removeAllAnimations()
            #endif
        }
    }

    func pause(_ danmaku: DanmakuCellModel) -> Bool {
        guard let findCell = cells.first(where: { (c) -> Bool in
            return c.model?.isEqual(to: danmaku) ?? false
        }) else { return false }
        let rf = findCell.realFrame
        findCell.frame.origin = CGPoint(x: rf.midX - findCell.bounds.width / 2.0, y: rf.midY - findCell.bounds.height / 2.0)
        #if os(macOS)
        if let layer = findCell.layer {
            let pausedTime = layer.convertTime(CACurrentMediaTime(), from: nil)
            layer.speed = 0.0
            layer.timeOffset = pausedTime
        }
        #else
        findCell.layer.removeAllAnimations()
        #endif
        return true
    }
    
    func stop() {
        cells.forEach {
            $0.removeFromSuperview()
            #if os(macOS)
            $0.backingLayer?.removeAllAnimations()
            #else
            $0.layer.removeAllAnimations()
            #endif
        }
        cells.removeAll()
    }
    
    func sync(_ danmaku: DanmakuCell, at progress: Float) {
        guard let model = danmaku.model else { return }
        // 起点与总路程都按 scrollStartX 算：progress = 1 时正好落在左缘外（-width），
        // 与 addAnimation 的时长公式互为逆运算，拖动回填的位置才和动画口径一致
        let startX = scrollStartX(view!)
        let totalWidth = startX + danmaku.bounds.width
        let syncFrame = CGRect(x: startX - totalWidth * CGFloat(progress), y: positionY - danmaku.bounds.height / 2.0, width: danmaku.bounds.width, height: danmaku.bounds.height)
        cells.append(danmaku)
        #if os(macOS)
        danmaku.backingLayer?.opacity = 1
        #else
        danmaku.layer.opacity = 1
        #endif
        danmaku.frame = syncFrame
        danmaku.model?.track = index
        danmaku.animationTime = model.displayTime * Double(progress)
    }
    
    func syncAndPlay(_ danmaku: DanmakuCell, at progress: Float) {
        sync(danmaku, at: progress)
        addAnimation(to: danmaku)
    }
    
    func canSync(_ danmaku: DanmakuCellModel, at progress: Float) -> Bool {
        let startX = scrollStartX(view!)
        let totalWidth = startX + danmaku.size.width
        let syncFrame = CGRect(x: startX - totalWidth * CGFloat(progress), y: positionY - danmaku.size.height / 2.0, width: danmaku.size.width, height: danmaku.size.height)
        return cells.first(where: { (cell) -> Bool in
            // realFrame是presentationLayer的frame，只有坐标是可靠的，size并不可靠，因此这里要使用cell设置size
            let cellRealyFrame = CGRect(x: cell.realFrame.midX - cell.bounds.width / 2.0, y: cell.realFrame.midY - cell.bounds.height / 2.0, width: cell.bounds.width, height: cell.bounds.height)
            return cellRealyFrame.intersects(syncFrame)
        }) == nil
    }
    
    func clean() {
        stop()
    }
    
    func animationDidStop(_ anim: CAAnimation, finished flag: Bool) {
        guard let danmaku = anim.value(forKey: DANMAKU_CELL_KEY) as? DanmakuCell else { return }
        danmaku.animationTime += (CFAbsoluteTimeGetCurrent() - danmaku.animationBeginTime) * Double(playingSpeed)
        if flag {
            var findCell: DanmakuCell?
            cells.removeAll { (cell) -> Bool in
                let flag = cell == danmaku
                if flag {
                    findCell = cell
                }
                return flag
            }
            if let cell = findCell {
                #if os(macOS)
                cell.backingLayer?.removeAllAnimations()
                cell.backingLayer?.opacity = 0
                // Avoid invalid geometry warnings on AppKit; do not push to infinity.
                cell.leaveTrack()
                stopClosure?(cell)
                #else
                cell.layer.removeAllAnimations()
                cell.frame.origin.x = MAX_FLOAT_X
                cell.leaveTrack()
                stopClosure?(cell)
                #endif
            }
        }
    }
    
    private func addAnimation(to danmaku: DanmakuCell) {
        guard let cellModel = danmaku.model else { return }
        // 位图未就绪（异步渲染还没回填 contents）：挂起启动，等 didDisplay(true)
        // 补启动——否则首帧可见位置已经滑进右缘内侧，表现为「瞬间出现在画面里」。
        // 位图缓存命中时 contents 已同步换图，走下面立即开跑，零延迟。
        guard danmaku.contentsReady else {
            danmaku.resumeAnimation = { [weak self, weak danmaku] in
                // cell 可能已被 clean/复用：不在本轨道里就丢弃这次恢复
                guard let self, let danmaku,
                      self.cells.contains(where: { $0 === danmaku }) else { return }
                self.addAnimation(to: danmaku)
            }
            return
        }
        danmaku.resumeAnimation = nil
        danmaku.animationBeginTime = CFAbsoluteTimeGetCurrent()
        // rate = 剩余路程占比：从 scrollStartX 出发恰好 1，按 progress 回填后恰好 (1-progress)，
        // 时长 = displayTime × rate / playingSpeed，速度恒为 (startX + width) / displayTime
        let rate = max(danmaku.frame.maxX / (scrollStartX(view!) + danmaku.frame.width), 0)
        let animation = CABasicAnimation(keyPath: "position.x")
        animation.beginTime = CACurrentMediaTime()
        animation.duration = (cellModel.displayTime * Double(rate)) / Double(playingSpeed)
        animation.delegate = self
        #if os(macOS)
        animation.fromValue = NSNumber(value: Float(danmaku.backingLayer?.position.x ?? danmaku.frame.midX))
        animation.toValue = NSNumber(value: Float(-danmaku.bounds.width))
        animation.isRemovedOnCompletion = false
        animation.fillMode = .forwards
        animation.setValue(danmaku, forKey: DANMAKU_CELL_KEY)
        danmaku.backingLayer?.add(animation, forKey: FLOATING_ANIMATION_KEY)
        #else
        animation.fromValue = NSNumber(value: Float(danmaku.layer.position.x))
        animation.toValue = NSNumber(value: Float(-danmaku.bounds.width / 2.0))
        animation.isRemovedOnCompletion = false
        animation.fillMode = .forwards
        animation.setValue(danmaku, forKey: DANMAKU_CELL_KEY)
        danmaku.layer.add(animation, forKey: FLOATING_ANIMATION_KEY)
        #endif
    }
    
}

//MARK: DanmakuVerticalTrack

class DanmakuVerticalTrack: NSObject, DanmakuTrack, CAAnimationDelegate {
    
    var positionY: CGFloat = 0 {
        didSet {
            cells.forEach {
                // 统一用 `frame`（视图坐标，Y 向下），见 `DanmakuFloatingTrack.positionY` 的说明。
                let originX = centeredOriginX(view!, cellWidth: $0.bounds.width)
                let originY = positionY - $0.bounds.height / 2.0
                $0.frame.origin = CGPoint(x: originX, y: originY)
            }
        }
    }
    
    var index: UInt = 0
    
    var stopClosure: ((_ cell: DanmakuCell) -> Void)?
    
    var isOverlap: Bool = false
    
    var danmakuCount: Int {
        return cells.count
    }
    
    var cells: [DanmakuCell] = []
    
    var playingSpeed: Float = 1.0
    
    private weak var view: PlatformView?
    
    required init(view: PlatformView) {
        self.view = view
    }
    
    func shoot(danmaku: DanmakuCell) {
        cells.append(danmaku)
        // 统一用 `frame`（视图坐标，Y 向下），见 `DanmakuFloatingTrack.positionY` 的说明。
        let originX = centeredOriginX(view!, cellWidth: danmaku.bounds.width)
        let originY = positionY - danmaku.bounds.height / 2.0
        danmaku.frame = CGRect(x: originX, y: originY, width: danmaku.bounds.width, height: danmaku.bounds.height)
        danmaku.backingLayer?.opacity = 1
        danmaku.model?.track = index
        prepare(danmaku: danmaku)
        addAnimation(to: danmaku)
    }
    
    func canShoot(danmaku: DanmakuCellModel) -> Bool {
        return isOverlap ? true : cells.count == 0
    }
    
    func play() {
        cells.forEach {
            addAnimation(to: $0)
        }
    }
    
    func play(_ danmaku: DanmakuCellModel) -> Bool {
        guard let findCell = cells.first(where: { (c) -> Bool in
            return c.model?.isEqual(to: danmaku) ?? false
        }) else { return false }
        #if os(macOS)
        if let layer = findCell.layer {
            let pausedTime = layer.timeOffset
            layer.speed = 1.0
            layer.timeOffset = 0.0
            layer.beginTime = CACurrentMediaTime() - pausedTime
        }
        #else
        addAnimation(to: findCell)
        #endif
        return true
    }

    func pause() {
        cells.forEach {
            #if os(macOS)
            $0.backingLayer?.removeAllAnimations()
            #else
            $0.layer.removeAllAnimations()
            #endif
        }
    }

    func pause(_ danmaku: DanmakuCellModel) -> Bool {
        guard let findCell = cells.first(where: { (c) -> Bool in
            return c.model?.isEqual(to: danmaku) ?? false
        }) else { return false }
        #if os(macOS)
        if let layer = findCell.layer {
            let pausedTime = layer.convertTime(CACurrentMediaTime(), from: nil)
            layer.speed = 0.0
            layer.timeOffset = pausedTime
        }
        #else
        findCell.layer.removeAllAnimations()
        #endif
        return true
    }
    
    func stop() {
        cells.forEach {
            $0.removeFromSuperview()
            #if os(macOS)
            $0.backingLayer?.removeAllAnimations()
            #else
            $0.layer.removeAllAnimations()
            #endif
        }
        cells.removeAll()
    }
    
    func sync(_ danmaku: DanmakuCell, at progress: Float) {
        guard let model = danmaku.model else { return }
        cells.append(danmaku)
        danmaku.animationTime = model.displayTime * Double(progress)
        danmaku.model?.track = index
        // 统一用 `frame`（视图坐标，Y 向下），见 `DanmakuFloatingTrack.positionY` 的说明。
        // 居中同样按**当前可见宽度**算（见 `centeredOriginX`）：拖动回填时若用
        // 舞台基准宽，全屏下回填出来的位置会和播放中的位置对不上。
        let originX = centeredOriginX(view!, cellWidth: danmaku.bounds.width)
        let originY = positionY - danmaku.bounds.height / 2.0
        danmaku.frame = CGRect(x: originX, y: originY, width: danmaku.bounds.width, height: danmaku.bounds.height)
        danmaku.backingLayer?.opacity = 1
    }
    
    func syncAndPlay(_ danmaku: DanmakuCell, at progress: Float) {
        sync(danmaku, at: progress)
        addAnimation(to: danmaku)
    }
    
    func canSync(_ danmaku: DanmakuCellModel, at progress: Float) -> Bool {
        return cells.isEmpty
    }
    
    func clean() {
        stop()
    }
    
    func animationDidStop(_ anim: CAAnimation, finished flag: Bool) {
        guard let danmaku = anim.value(forKey: DANMAKU_CELL_KEY) as? DanmakuCell else { return }
        danmaku.animationTime += (CFAbsoluteTimeGetCurrent() - danmaku.animationBeginTime) * Double(playingSpeed)
        if flag {
            var findCell: DanmakuCell?
            cells.removeAll { (cell) -> Bool in
                let flag = cell == danmaku
                if flag {
                    findCell = cell
                }
                return flag
            }
            if let cell = findCell {
                #if os(macOS)
                danmaku.backingLayer?.removeAllAnimations()
                cell.backingLayer?.opacity = 0
                danmaku.leaveTrack()
                stopClosure?(cell)
                #else
                danmaku.layer.removeAllAnimations()
                danmaku.frame.origin.x = MAX_FLOAT_X
                stopClosure?(cell)
                #endif
            }
        }
    }
    
    private func addAnimation(to danmaku: DanmakuCell) {
        guard let cellModel = danmaku.model else { return }
        danmaku.animationBeginTime = CFAbsoluteTimeGetCurrent()
        let rate = cellModel.displayTime == 0 ? 0 : (1 - danmaku.animationTime / cellModel.displayTime)
        #if os(macOS)
        // Ensure horizontally centered before scheduling fade-out, matching DanmuKitMac
        if let vw = view {
            let originX = centeredOriginX(vw, cellWidth: danmaku.bounds.width)
            let originY = positionY - danmaku.bounds.height / 2.0
            danmaku.frame.origin = CGPoint(x: originX, y: originY)
        }
        #endif
        let animation = CABasicAnimation(keyPath: "opacity")
        animation.beginTime = CACurrentMediaTime() + cellModel.displayTime * rate / Double(playingSpeed)
        animation.duration = 0
        animation.delegate = self
        animation.fromValue = 1
        animation.toValue = 0
        animation.isRemovedOnCompletion = false
        animation.fillMode = .forwards
        animation.setValue(danmaku, forKey: DANMAKU_CELL_KEY)
        #if os(macOS)
        danmaku.backingLayer?.add(animation, forKey: TOP_ANIMATION_KEY)
        #else
        danmaku.layer.add(animation, forKey: TOP_ANIMATION_KEY)
        #endif
    }
    
}

func prepare(danmaku: DanmakuCell) {
    danmaku.animationTime = 0
    danmaku.animationBeginTime = 0
    #if os(macOS)
    danmaku.backingLayer?.opacity = 1
    #else
    danmaku.layer.opacity = 1
    #endif
}
