import Foundation
import ImageIO
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// 全 App 共用的 100% 原生图片加载管线（`URLSession` + 单份 `URLCache` + `NSCache` + `ImageIO`）。
///
/// 零第三方依赖，且一次性解决旧管线的三处痛点：
/// 1. 后台线程通过 `ImageIO`（`kCGImageSourceShouldCacheImmediately: true`）预解码（原生支持 WebP），
///    主线程拿到即可直接合成上屏，120Hz 滚动零掉帧；
/// 2. 统一单一磁盘缓存（`URLCache`）+ 内存缓存（`NSCache`，按位图像素字节计费，iOS 内存警告自动驱逐），
///    彻底消除双份磁盘缓存；
/// 3. 同 URL 并发请求合并（single-flight）+ 有限数量后台预取。
public enum BiliImages {
    private static let memoryCache: NSCache<NSURL, PlatformImage> = {
        let cache = NSCache<NSURL, PlatformImage>()
        cache.totalCostLimit = 96 * 1024 * 1024
        cache.countLimit = 400
        return cache
    }()

    private static let diskCache = URLCache(
        memoryCapacity: 0,
        diskCapacity: 150 * 1024 * 1024,
        directory: cacheDirectory()
    )

    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.urlCache = diskCache
        config.requestCachePolicy = .returnCacheDataElseLoad
        config.httpMaximumConnectionsPerHost = 6
        config.timeoutIntervalForRequest = 20
        config.httpAdditionalHeaders = [
            "User-Agent": APIConstants.userAgent,
            "Referer": APIConstants.referer,
        ]
        return URLSession(configuration: config)
    }()

    private actor Loader {
        private var inFlight: [URL: Task<PlatformImage?, Never>] = [:]

        func image(for url: URL, maxPixelSize: Int) async -> PlatformImage? {
            if let existing = inFlight[url] {
                return await existing.value
            }
            let task = Task<PlatformImage?, Never>(priority: .userInitiated) {
                await BiliImages.fetchAndDecode(url: url, maxPixelSize: maxPixelSize)
            }
            inFlight[url] = task
            let result = await task.value
            clearInFlight(url: url, matching: task)
            return result
        }

        func prefetch(_ items: [(url: URL, maxPixelSize: Int)]) {
            for item in items {
                if BiliImages.cachedImage(for: item.url) != nil || inFlight[item.url] != nil {
                    continue
                }
                let task = Task<PlatformImage?, Never>(priority: .utility) {
                    await BiliImages.fetchAndDecode(url: item.url, maxPixelSize: item.maxPixelSize)
                }
                inFlight[item.url] = task
                Task(priority: .utility) {
                    _ = await task.value
                    self.clearInFlight(url: item.url, matching: task)
                }
            }
        }

        private func clearInFlight(url: URL, matching task: Task<PlatformImage?, Never>) {
            if inFlight[url] == task {
                inFlight[url] = nil
            }
        }
    }

    private static let loader = Loader()

    /// 按显示场景映射最大解码边长（像素），避免大图全尺寸解码拖慢 GPU 纹理上传与撑爆内存。
    static func maxPixelSize(for variant: Formatters.ImageVariant) -> Int {
        switch variant {
        case .avatar: return 256
        case .card: return 960
        case .keepAspect: return 1440
        case .detail: return 1600
        }
    }

    /// App 启动时调用一次（兼容既有入口；内部惰性初始化已就绪）。
    public static func install() {
        _ = session
    }

    /// 同步查内存缓存（SwiftUI 首帧命中直接渲染，零占位闪烁）。
    static func cachedImage(for url: URL) -> PlatformImage? {
        memoryCache.object(forKey: url as NSURL)
    }

    /// 异步加载并后台降采样解码图片（内存命中 → 合并在途请求 → 磁盘缓存/网络 + ImageIO 后台预解码）。
    static func loadImage(url: URL, maxPixelSize: Int = 960) async -> PlatformImage? {
        if let hit = cachedImage(for: url) {
            return hit
        }
        return await loader.image(for: url, maxPixelSize: maxPixelSize)
    }

    // MARK: - 预取

    static func prefetch(_ urls: [URL?], maxPixelSize: Int = 960) {
        let list = urls.compactMap { $0 }
        guard !list.isEmpty else { return }
        let batch = Array(list.prefix(8)).map { ($0, maxPixelSize) }
        Task(priority: .utility) {
            await loader.prefetch(batch)
        }
    }

    static func prefetch(_ rawURLs: [String?], variant: Formatters.ImageVariant) {
        let px = maxPixelSize(for: variant)
        prefetch(rawURLs.compactMap { $0 }.map { Formatters.sized(Formatters.https($0), variant) },
                 maxPixelSize: px)
    }

    static func prefetchDynamic(_ items: [DynamicItem]) {
        var batch: [(URL, Int)] = []
        for item in items.prefix(6) {
            if let face = Formatters.sized(Formatters.https(item.modules.moduleAuthor?.face ?? ""), .avatar) {
                batch.append((face, 256))
            }
            if let cover = item.modules.moduleDynamic?.major?.archive?.cover,
               let url = Formatters.sized(Formatters.https(cover), .card) {
                batch.append((url, 960))
            }
            if let liveCover = item.modules.moduleDynamic?.major?.resolvedLive?.cover,
               !liveCover.isEmpty,
               let url = Formatters.sized(Formatters.https(liveCover), .card) {
                batch.append((url, 960))
            }
            if let draw = item.modules.moduleDynamic?.major?.draw {
                for url in draw.imageURLs.prefix(3).compactMap({ Formatters.sized($0, .keepAspect) }) {
                    batch.append((url, 1280))
                }
            }
            if let opus = item.modules.moduleDynamic?.major?.opus {
                for url in opus.picsURLs.prefix(3).compactMap({ Formatters.sized($0, .keepAspect) }) {
                    batch.append((url, 1280))
                }
            }
        }
        guard !batch.isEmpty else { return }
        let limited = Array(batch.prefix(10))
        Task(priority: .utility) {
            await loader.prefetch(limited)
        }
    }

    // MARK: - 缓存清理与占用统计

    static func diskCacheUsageBytes() -> Int64 {
        Int64(diskCache.currentDiskUsage)
    }

    static func clearCaches() {
        memoryCache.removeAllObjects()
        diskCache.removeAllCachedResponses()
        DanmakuTextRenderer.clearCache()
    }

    // MARK: - 后台下载与 ImageIO 降采样解码

    private static func fetchAndDecode(url: URL, maxPixelSize: Int) async -> PlatformImage? {
        var request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 20)
        request.setValue(APIConstants.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(APIConstants.referer, forHTTPHeaderField: "Referer")

        guard let (data, response) = try? await session.data(for: request) else {
            return nil
        }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            return nil
        }
        guard !Task.isCancelled else { return nil }
        guard let decoded = decodeBitmap(from: data, maxPixelSize: maxPixelSize) else { return nil }
        memoryCache.setObject(decoded.image, forKey: url as NSURL, cost: decoded.cost)
        return decoded.image
    }

    /// 使用 Apple 原生 ImageIO 降采样缩略图管线在后台线程直接完成精确尺寸预解码（支持 JPEG/PNG/HEIC/WebP）。
    /// 彻底杜绝 4K 原图解码占用数十 MB 显存导致的滚动掉帧与内存峰值。
    private static func decodeBitmap(from data: Data, maxPixelSize: Int) -> (image: PlatformImage, cost: Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(maxPixelSize, 64),
        ]
        let cgImage: CGImage?
        if let downsampled = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) {
            cgImage = downsampled
        } else {
            let fallbackOptions: [CFString: Any] = [
                kCGImageSourceShouldCache: true,
                kCGImageSourceShouldCacheImmediately: true,
            ]
            cgImage = CGImageSourceCreateImageAtIndex(source, 0, fallbackOptions as CFDictionary)
        }
        guard let cgImage else { return nil }
        let cost = max(cgImage.bytesPerRow * cgImage.height, 1)
        #if os(iOS)
        return (UIImage(cgImage: cgImage), cost)
        #else
        return (NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height)), cost)
        #endif
    }

    private static func cacheDirectory() -> URL? {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        let bundle = Bundle.main.bundleIdentifier ?? "com.mora.Blume"
        return caches?.appendingPathComponent("\(bundle).images", isDirectory: true)
    }
}
