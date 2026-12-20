import Foundation
import ImageIO
import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// 解码后的轻量动图序列（仅限大表情贴纸，严格限制最大帧数与边长，防内存膨胀）。
private final class DecodedAnimatedSticker: @unchecked Sendable {
    let frames: [CGImage]
    let cumulativeDurations: [Double]
    let totalDuration: Double
    let costBytes: Int

    init(frames: [CGImage], durations: [Double]) {
        self.frames = frames
        var sum = 0.0
        var cum: [Double] = []
        cum.reserveCapacity(durations.count)
        for d in durations {
            sum += max(d, 0.04)
            cum.append(sum)
        }
        self.cumulativeDurations = cum
        self.totalDuration = max(sum, 0.04)
        self.costBytes = frames.reduce(0) { $0 + ($1.bytesPerRow * $1.height) }
    }

    func frame(at time: TimeInterval) -> CGImage {
        guard frames.count > 1 else { return frames[0] }
        let mod = time.truncatingRemainder(dividingBy: totalDuration)
        let target = mod >= 0 ? mod : mod + totalDuration
        for (idx, edge) in cumulativeDurations.enumerated() where target < edge {
            return frames[idx]
        }
        return frames[frames.count - 1]
    }
}

private enum AnimatedStickerLoader {
    private static let maxFrames = 24
    private static let maxPixelSize = 144

    private static let cache: NSCache<NSURL, DecodedAnimatedSticker> = {
        let c = NSCache<NSURL, DecodedAnimatedSticker>()
        c.countLimit = 40
        c.totalCostLimit = 18 * 1024 * 1024
        return c
    }()

    /// 若 `url` 指向多帧动图（GIF / Animated WebP），后台解码并缓存；单帧静态图返回 `nil`。
    static func load(url: URL) async -> DecodedAnimatedSticker? {
        if let hit = cache.object(forKey: url as NSURL) {
            return hit
        }
        var request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 12)
        request.setValue(APIConstants.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(APIConstants.referer, forHTTPHeaderField: "Referer")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else {
            return nil
        }
        let decoded = await Task.detached(priority: .utility) { () -> DecodedAnimatedSticker? in
            guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
            let count = CGImageSourceGetCount(source)
            guard count > 1 else { return nil }

            let step = max(1, Int(ceil(Double(count) / Double(maxFrames))))
            let thumbOpts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                kCGImageSourceShouldCacheImmediately: true,
            ]
            var frames: [CGImage] = []
            var durations: [Double] = []
            frames.reserveCapacity(min(count, maxFrames))
            durations.reserveCapacity(min(count, maxFrames))

            var index = 0
            while index < count && frames.count < maxFrames {
                guard let cg = CGImageSourceCreateThumbnailAtIndex(source, index, thumbOpts as CFDictionary) else {
                    index += step
                    continue
                }
                frames.append(cg)
                durations.append(frameDuration(source: source, index: index) * Double(step))
                index += step
            }
            guard frames.count > 1 else { return nil }
            return DecodedAnimatedSticker(frames: frames, durations: durations)
        }.value

        if let decoded {
            cache.setObject(decoded, forKey: url as NSURL, cost: decoded.costBytes)
        }
        return decoded
    }

    private static func frameDuration(source: CGImageSource, index: Int) -> Double {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] else {
            return 0.1
        }
        if let gif = props[kCGImagePropertyGIFDictionary] as? [CFString: Any] {
            if let unclamped = gif[kCGImagePropertyGIFUnclampedDelayTime] as? Double, unclamped > 0.01 {
                return unclamped
            }
            if let delay = gif[kCGImagePropertyGIFDelayTime] as? Double, delay > 0.01 {
                return delay
            }
        }
        if let webp = props[kCGImagePropertyWebPDictionary] as? [CFString: Any] {
            if let unclamped = webp[kCGImagePropertyWebPUnclampedDelayTime] as? Double, unclamped > 0.01 {
                return unclamped
            }
            if let delay = webp[kCGImagePropertyWebPDelayTime] as? Double, delay > 0.01 {
                return delay
            }
        }
        return 0.1
    }
}

/// 评论与动态详情的大表情动态贴纸条：仅当存在带 `animatedURL` 且真实为多帧动图的大表情（`size >= 2`）
/// 时才渲染播放，静态表情与小表情继续走 `RichText` 行内渲染，避免重复显示。
struct AnimatedLargeEmoteStrip: View {
    let emotes: [String: InlineEmote]
    var maxCount: Int = 4
    var stickerSize: CGFloat = 54

    private var candidates: [InlineEmote] {
        guard !emotes.isEmpty else { return [] }
        var seen = Set<URL>()
        return emotes.values
            .filter { $0.isLarge && $0.animatedURL != nil && seen.insert($0.animatedURL!).inserted }
            .sorted { $0.text < $1.text }
            .prefix(maxCount)
            .map { $0 }
    }

    var body: some View {
        let list = candidates
        if !list.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(list, id: \.url) { emote in
                        if let animURL = emote.animatedURL {
                            AnimatedStickerCell(url: animURL, label: emote.text, size: stickerSize)
                        }
                    }
                }
            }
        }
    }
}

private struct AnimatedStickerCell: View {
    let url: URL
    let label: String
    let size: CGFloat

    @State private var sticker: DecodedAnimatedSticker?
    @State private var isVisible = false
    @State private var startDate = Date()

    var body: some View {
        Group {
            if let sticker {
                TimelineView(.animation(minimumInterval: 1.0 / 24.0, paused: !isVisible)) { context in
                    let elapsed = context.date.timeIntervalSince(startDate)
                    let cg = sticker.frame(at: elapsed)
                    Image(decorative: cg, scale: 2.0)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: size, height: size)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .accessibilityLabel(label)
                }
            }
        }
        .onAppear {
            isVisible = true
            startDate = Date()
        }
        .onDisappear {
            isVisible = false
        }
        .task(id: url) {
            sticker = await AnimatedStickerLoader.load(url: url)
        }
    }
}
