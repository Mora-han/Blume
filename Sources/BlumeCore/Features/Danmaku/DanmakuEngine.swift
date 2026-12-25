#if os(macOS)
import AppKit
#else
import UIKit
#endif
import CoreText
import Foundation

/// 弹幕速度档位（设置页可选），映射为滚动弹幕横穿屏幕的总时长。
enum DanmakuSpeed: String, CaseIterable, Identifiable {
    case relaxed, normal, fast

    var id: String { rawValue }

    var label: String {
        switch self {
        case .relaxed: return "舒缓"
        case .normal: return "标准"
        case .fast: return "快速"
        }
    }

    /// 滚动弹幕横穿屏幕的秒数，越大越慢
    var duration: Double {
        switch self {
        case .relaxed: return 10
        case .normal: return 8
        case .fast: return 6
        }
    }

    static var current: DanmakuSpeed {
        DanmakuSpeed(rawValue: UserDefaults.standard.string(forKey: "danmakuSpeed") ?? "") ?? .normal
    }
}

/// 一条弹幕的排版模型（纯原生 CoreText 双通道外描边 + 实心填充，零内侵重影，120Hz Retina 锐利清晰）。
final class BilibiliDanmakuModel: @unchecked Sendable {
    static let fixedDuration: Double = 4.5

    let item: DanmakuItem
    let identifier: String
    let size: CGSize
    let displayTime: Double
    let type: DanmakuBulletKind

    /// 外描边通道（正值 strokeWidth 仅画轮廓，配合 kCGLineJoinRound 消除尖刺）
    let strokeLine: CTLine
    /// 实心填充通道（覆盖在外描边之上，100% 吃掉向内溢出的一半黑边，彻底消除笔画重影/空心感）
    let fillLine: CTLine
    let textOrigin: CGPoint
    let fontSize: CGFloat
    var renderScale: CGFloat
    let scrollDuration: Double

    init(item: DanmakuItem, stageScale: CGFloat, duration: Double, renderScale: CGFloat) {
        self.item = item
        self.identifier = "\(item.id)-\(item.time)"
        let type: DanmakuBulletKind = item.mode == 4 ? .bottom : (item.mode == 5 ? .top : .floating)
        self.type = type
        self.displayTime = type == .floating ? duration : Self.fixedDuration
        self.scrollDuration = duration
        self.renderScale = renderScale

        let relative = min(max(CGFloat(item.fontSize) / 18, 0.6), 1.8)
        let fontSize = 18 * relative * stageScale
        self.fontSize = fontSize

        let font = PlatformFont.systemFont(ofSize: fontSize, weight: .semibold)
        let strokeAttributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .strokeColor: PlatformColor.black.withAlphaComponent(0.90),
            // 正值 = 仅描边不填充；随后实心填充盖在正上方，只留外部一半形成锐利纯外描边
            .strokeWidth: 4.0,
        ]
        let fillAttributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: Self.color(from: item.color),
        ]
        let strokeLine = CTLineCreateWithAttributedString(NSAttributedString(string: item.text, attributes: strokeAttributes))
        let fillLine = CTLineCreateWithAttributedString(NSAttributedString(string: item.text, attributes: fillAttributes))
        self.strokeLine = strokeLine
        self.fillLine = fillLine

        let bounds = CTLineGetBoundsWithOptions(fillLine, .useGlyphPathBounds)
        let pad = max(3.5, fontSize * 0.16)
        self.textOrigin = CGPoint(x: pad - bounds.origin.x, y: pad - bounds.origin.y)
        self.size = CGSize(width: ceil(bounds.width + pad * 2),
                           height: ceil(bounds.height + pad * 2))
    }

    var cacheKey: NSString {
        DanmakuTextRenderer.key(text: item.text, fontSize: fontSize,
                                color: item.color, scale: renderScale)
    }

    private static func color(from raw: UInt32) -> PlatformColor {
        .srgb(CGFloat((raw >> 16) & 0xFF) / 255,
              CGFloat((raw >> 8) & 0xFF) / 255,
              CGFloat(raw & 0xFF) / 255)
    }
}

/// 弹幕文字位图渲染器与内存缓存（响应 iOS 内存警告自动清理）。
enum DanmakuTextRenderer {
    private static let cache: NSCache<NSString, CGImage> = {
        let cache = NSCache<NSString, CGImage>()
        cache.countLimit = 400
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()

    static func key(text: String, fontSize: CGFloat, color: UInt32, scale: CGFloat) -> NSString {
        "\(text)\u{1F}|\(Int((fontSize * 10).rounded()))|\(color)|\(Int((scale * 10).rounded()))" as NSString
    }

    static func image(for key: NSString) -> CGImage? {
        cache.object(forKey: key)
    }

    static func store(_ image: CGImage, for key: NSString) {
        cache.setObject(image, forKey: key, cost: image.bytesPerRow * image.height)
    }

    static func clearCache() {
        cache.removeAllObjects()
    }

    static func render(model: BilibiliDanmakuModel, size: CGSize, scale: CGFloat) -> CGImage? {
        let pixelW = max(Int((size.width * scale).rounded(.up)), 1)
        let pixelH = max(Int((size.height * scale).rounded(.up)), 1)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let context = CGContext(data: nil,
                                      width: pixelW,
                                      height: pixelH,
                                      bitsPerComponent: 8,
                                      bytesPerRow: 0,
                                      space: colorSpace,
                                      bitmapInfo: bitmapInfo) else {
            return nil
        }
        context.scaleBy(x: scale, y: scale)
        context.setAllowsAntialiasing(true)
        context.setShouldAntialias(true)
        context.setAllowsFontSmoothing(false)
        context.setShouldSmoothFonts(false)
        context.setLineJoin(.round)
        context.setLineCap(.round)
        context.setMiterLimit(2.0)

        // Pass 1：柔和投影 + 纯外描边（圆角连接，彻底消除汉字笔画交叉处的尖刺）
        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: -0.8),
                          blur: 1.6,
                          color: PlatformColor.black.withAlphaComponent(0.65).cgColor)
        context.textPosition = model.textOrigin
        CTLineDraw(model.strokeLine, context)
        context.restoreGState()

        // Pass 2：纯净实心字形覆盖在正上方，100% 吃掉向内溢出的半边黑框，笔画锐利零重影
        context.textPosition = model.textOrigin
        CTLineDraw(model.fillLine, context)
        return context.makeImage()
    }
}

/// 弹幕引擎：按播放头推进发射/回填弹幕，位移由原生 `DanmakuStageView`（CoreAnimation）驱动。
@MainActor
final class DanmakuEngine {
    private static let baseWidth: CGFloat = 932
    private static let rowHeight: CGFloat = 26
    private static let topInset: CGFloat = 6
    private static let bottomReserve: CGFloat = 40
    private static let seekThreshold: Double = 3.0
    private static let pausedSeekEpsilon: Double = 0.01
    private static let maxLife: Double = 10

    static var onReseed: ((_ wasPlaying: Bool, _ nowPlaying: Bool, _ delta: Double) -> Void)?

    /// 滚动 + 顶部弹幕舞台
    let danmakuView = DanmakuStageView(frame: .zero)
    /// 底部固定弹幕舞台（全屏过渡绕画面底边独立缩放）
    let bottomDanmakuView = DanmakuStageView(frame: .zero)

    private var items: [DanmakuItem] = []
    private var nextIndex = 0
    private var lastPlayerTime = 0.0
    private var lastPlaying = false
    private(set) var stageSize: CGSize = .zero
    private var stageScale: CGFloat = 1
    private var entryWidth: CGFloat = 0
    private var modelCache: [String: BilibiliDanmakuModel] = [:]
    private var appliedRate: Float = 0
    private var appliedSettings: DanmakuSettings?
    private var cachedScrollDuration: Double = DanmakuSpeed.current.duration
    private(set) var fontScale: CGFloat = 1
    private var renderScale: CGFloat = PlatformScreen.mainScale(fallback: 2)
    private var displayScale: CGFloat = 1

    private var displayDensity: CGFloat { renderScale * displayScale }

    init() {
        configure(danmakuView)
        configure(bottomDanmakuView)
        danmakuView.enableBottomDanmaku = false
        bottomDanmakuView.enableFloatingDanmaku = false
        bottomDanmakuView.enableTopDanmaku = false
    }

    private func configure(_ view: DanmakuStageView) {
        view.displayArea = 1
        view.isOverlap = false
        view.trackHeight = Self.rowHeight
        view.paddingTop = Self.topInset
        view.paddingBottom = Self.bottomReserve
        view.viewAlpha = CGFloat(DanmakuSettings.default.opacity)
    }

    // MARK: - 外观 / 行为设置

    func apply(_ settings: DanmakuSettings) {
        cachedScrollDuration = DanmakuSpeed.current.duration
        guard settings != appliedSettings else { return }
        appliedSettings = settings
        fontScale = CGFloat(settings.fontScale)
        for view in views {
            view.viewAlpha = CGFloat(settings.opacity)
            view.displayArea = CGFloat(settings.displayArea.rawValue)
            view.isOverlap = settings.allowsOverlap
        }
        danmakuView.enableFloatingDanmaku = settings.showsFloating
        danmakuView.enableTopDanmaku = settings.showsTop
        bottomDanmakuView.enableBottomDanmaku = settings.showsBottom
    }

    // MARK: - 数据

    func load(_ source: [DanmakuItem]) {
        items = source.sorted { $0.time < $1.time }
        reset()
    }

    func reset() {
        for view in views {
            view.stop()
            view.clean()
        }
        modelCache.removeAll()
        nextIndex = 0
        lastPlayerTime = 0
        lastPlaying = false
    }

    func clearVisible() {
        for view in views {
            view.pause()
            view.clean()
        }
    }

    // MARK: - 舞台

    func setStage(size: CGSize) {
        guard size.width > 1, size.height > 1 else { return }
        guard abs(size.width - stageSize.width) > 0.5
                || abs(size.height - stageSize.height) > 0.5 else { return }
        stageSize = size
        // 竖屏 iPhone 宽度约 390pt，最小缩放下限提到 0.65（~11.7pt）保证可读性
        stageScale = min(max(size.width / Self.baseWidth, 0.65), 5)
        modelCache.removeAll()
        let frame = CGRect(origin: .zero, size: size)
        for view in views {
            view.frame = frame
            view.paddingTop = Self.topInset * stageScale
            view.paddingBottom = Self.bottomReserve * stageScale
            view.trackHeight = Self.rowHeight * stageScale
            view.recalculateTracks()
        }
    }

    func setEntryWidth(_ width: CGFloat) {
        guard width > 1, abs(width - entryWidth) > 0.5 else { return }
        entryWidth = width
        for view in views {
            view.entryX = width
            view.recalculateTracks()
        }
    }

    // MARK: - 每帧推进

    func update(playerTime: Double, isPlaying: Bool, rate: Float, isScrubbing: Bool = false) {
        guard playerTime.isFinite, stageSize != .zero else { return }
        let wasPlaying = lastPlaying
        lastPlaying = isPlaying

        let playingRate: Float = isPlaying ? max(rate, 0.1) : 1
        if abs(playingRate - appliedRate) > 0.05 {
            appliedRate = playingRate
            for view in views { view.playingSpeed = playingRate }
        }

        let delta = playerTime - lastPlayerTime
        if !items.isEmpty,
           (delta < 0 || delta > Self.seekThreshold
            || (isScrubbing && abs(delta) > Self.pausedSeekEpsilon)) {
            Self.onReseed?(wasPlaying, isPlaying, delta)
            reseed(at: playerTime, isPlaying: isPlaying)
            lastPlayerTime = playerTime
            return
        }
        lastPlayerTime = playerTime

        guard isPlaying else {
            for view in views where view.status == .play { view.pause() }
            return
        }
        for view in views {
            if view.status != .play { view.play() }
            view.pruneExpired()
        }
        shootDue(until: playerTime)
    }

    // MARK: - 发射

    private var views: [DanmakuStageView] { [danmakuView, bottomDanmakuView] }

    private func view(for type: DanmakuBulletKind) -> DanmakuStageView {
        type == .bottom ? bottomDanmakuView : danmakuView
    }

    private func shootDue(until time: Double) {
        let duration = cachedScrollDuration
        while nextIndex < items.count, items[nextIndex].time <= time {
            let item = items[nextIndex]
            nextIndex += 1
            let model = makeModel(item, duration: duration)
            view(for: model.type).shoot(danmaku: model)
        }
    }

    /// 本地立即发射一条刚发送成功的弹幕，并写入时间轴（回拖进度时仍可见）。
    func inject(_ item: DanmakuItem) {
        let insertIndex = firstIndex(atOrAfter: item.time)
        items.insert(item, at: insertIndex)
        if insertIndex <= nextIndex {
            nextIndex += 1
        }
        let model = makeModel(item, duration: cachedScrollDuration)
        let target = view(for: model.type)
        if target.status == .stop { target.play() }
        target.shoot(danmaku: model)
    }

    /// 直播实时弹幕直推：立即上屏飘过，不写入点播时间轴或 modelCache，避免内存与缓存抖动。
    func shootLive(text: String, color: UInt32 = 0xFFFFFF) {
        guard !text.isEmpty, appliedSettings?.showsFloating ?? true else { return }
        let item = DanmakuItem(id: 0,
                               time: 0,
                               mode: 1,
                               fontSize: 25,
                               color: color,
                               text: text)
        let model = BilibiliDanmakuModel(item: item,
                                         stageScale: stageScale,
                                         duration: cachedScrollDuration,
                                         renderScale: displayDensity)
        let target = view(for: model.type)
        if target.status == .stop { target.play() }
        target.shoot(danmaku: model)
    }

    private func reseed(at time: Double, isPlaying: Bool) {
        for view in views {
            view.clean()
            if view.status == .stop { view.play() }
            if !isPlaying, view.status == .play { view.pause() }
        }

        let duration = cachedScrollDuration
        var index = firstIndex(atOrAfter: time - Self.maxLife)
        while index < items.count, items[index].time <= time {
            let item = items[index]
            index += 1
            let model = makeModel(item, duration: duration)
            let progress = (time - item.time) / model.displayTime
            guard progress < 1 else { continue }
            let target = view(for: model.type)
            if progress <= 0.05 {
                target.shoot(danmaku: model)
            } else if !target.sync(danmaku: model, at: Float(progress)) {
                target.shoot(danmaku: model)
            }
        }
        nextIndex = index
    }

    private func makeModel(_ item: DanmakuItem, duration: Double) -> BilibiliDanmakuModel {
        let key = "\(item.id)\u{1F}\(item.time)\u{1F}\(Int(duration * 10))"
        if let cached = modelCache[key] {
            cached.renderScale = displayDensity
            return cached
        }
        let model = BilibiliDanmakuModel(item: item, stageScale: stageScale,
                                         duration: duration, renderScale: displayDensity)
        if modelCache.count >= 2000 { modelCache.removeAll() }
        modelCache[key] = model
        return model
    }

    func setRenderScale(_ scale: CGFloat) {
        guard scale > 0.5, abs(scale - renderScale) > 0.01 else { return }
        renderScale = scale
    }

    func setDisplayScale(_ scale: CGFloat) {
        displayScale = min(max(scale, 0.05), 8)
    }

    func rerasterizeLiveCells() {
        let density = displayDensity
        for view in views {
            view.rerasterizeLiveBullets(density: density)
        }
    }

    private func firstIndex(atOrAfter time: Double) -> Int {
        var low = 0
        var high = items.count
        while low < high {
            let mid = (low + high) / 2
            if items[mid].time < time {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low
    }
}
