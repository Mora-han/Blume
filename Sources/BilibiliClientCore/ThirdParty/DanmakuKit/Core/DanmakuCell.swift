
//
//  DanmakuCell.swift
//  DanmakuKit
//
//  Created by Q YiZhong on 2020/8/16.
//

import Foundation
import QuartzCore
// Use shared platform typealiases
// (see PlatformTypes.swift)

open class DanmakuCell: PlatformView {

    public var model: DanmakuCellModel?

    public internal(set) var animationTime: TimeInterval = 0

    var animationBeginTime: TimeInterval = 0

    /// 位图就绪后要补启动的滚动动画。
    ///
    /// 位图是异步渲染的（`DanmakuAsyncLayer` 后台画完再回填 `contents`），
    /// 若动画在内容就绪前就开跑，首帧可见位置已经滑进右边缘内侧——表现为
    /// 「弹幕在右侧附近瞬间出现」。轨道在 `addAnimation` 里发现 `contents == nil`
    /// 时挂起（写入本闭包），`didDisplay(true)` 时取出执行一次。
    var resumeAnimation: (() -> Void)?

    /// backing layer 的位图是否已就绪（异步渲染回填前为 nil）
    var contentsReady: Bool { backingLayer?.contents != nil }

    #if canImport(UIKit)
    public override class var layerClass: AnyClass {
        return DanmakuAsyncLayer.self
    }
    #else
    public override func makeBackingLayer() -> CALayer {
        return DanmakuAsyncLayer()
    }

    public override var wantsLayer: Bool {
        get { return true }
        set { super.wantsLayer = newValue }
    }
    #endif

    public required override init(frame: CGRect) {
        super.init(frame: frame)
        #if os(macOS)
        self.wantsLayer = true
        #endif
        setupLayer()
    }
    
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    /// Overriding this method, you can get the timing before the content rendering.
    open func willDisplay() {}
    
    
    /// Overriding this method to draw danmaku.
    /// - Parameters:
    ///   - context: drawing context
    ///   - size: bounds.size
    ///   - isCancelled: Whether drawing is cancelled
    open func displaying(_ context: CGContext, _ size: CGSize, _ isCancelled: Bool) {}
    
    /// Overriding this method, you can get the timing after the content rendering.
    /// - Parameter finished: False if draw is cancelled
    ///
    /// 内容真正画完时补启动挂起的滚动动画（见 `resumeAnimation`）；
    /// 被复用取消的那次（finished == false）不启动，等下一次渲染完成再启。
    open func didDisplay(_ finished: Bool) {
        guard finished, let resume = resumeAnimation else { return }
        resumeAnimation = nil
        resume()
    }
    
    /// Overriding this method, you can get th timing of danmaku enter track.
    open func enterTrack() {}
    
    /// Overriding this method, you can get th timing of danmaku leave track.
    open func leaveTrack() {}
    
    /// Decide whether to use asynchronous rendering.
    public var displayAsync = true {
        didSet {
            guard let layer = layer as? DanmakuAsyncLayer else { return }
            layer.displayAsync = displayAsync
        }
    }
    
    /// This method can trigger the rendering process, the content can be re-rendered in the displaying(_:_:_:) method.
    /// 声明为 open：自定义 cell 可以用位图缓存命中时同步换图（避免重建时闪出空窗）。
    open func redraw() {
        #if os(macOS)
        backingLayer?.setNeedsDisplay()
        #else
        layer.setNeedsDisplay()
        #endif
    }
    
}

extension DanmakuCell {
    
    var realFrame: CGRect {
        #if os(macOS)
        if let presentation = backingLayer?.presentation() {
            return presentation.frame
        } else {
            return frame
        }
        #else
        if let presentation = layer.presentation() {
            return presentation.frame
        } else {
            return frame
        }
        #endif
    }
    
    func setupLayer() {
        guard let layer = layer as? DanmakuAsyncLayer else { return }

        layer.contentsScale = PlatformScreen.mainScale(fallback: 1)

        // 弹幕单元是透明底的，位图必须走透明分支。
        // UIKit 的 `UIView.isOpaque` 默认为 true 并会被同步到 backing layer，
        // 于是 `DanmakuAsyncLayer.display()` 判定为不透明位图，会先铺一层白底——
        // 这就是 iOS 上「弹幕背后有一层白色色块」的来源。
        // macOS 的 `NSView.isOpaque` 默认就是 false，所以这一行在 macOS 上是空操作。
        layer.isOpaque = false

        layer.willDisplay = { [weak self] _ in
            guard let strongSelf = self else { return }
            strongSelf.willDisplay()
        }
        
        layer.displaying = { [weak self] (context, size, isCancelled) in
            guard let strongSelf = self else { return }
            strongSelf.displaying(context, size, isCancelled())
        }
        
        layer.didDisplay = { [weak self] (_, finished) in
            guard let strongSelf = self else { return }
            strongSelf.didDisplay(finished)
        }
    }
    
}
