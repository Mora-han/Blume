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

        func image(for url: URL) async -> PlatformImage? {
            if let existing = inFlight[url] {
                return await existing.value
            }
            let task = Task<PlatformImage?, Never>(priority: .userInitiated) {
                await BiliImages.fetchAndDecode(url: url)
            }
            inFlight[url] = task
            let result = await task.value
            inFlight[url] = nil
            return result
        }

        func prefetch(_ urls: [URL]) {
            for url in urls {
                if BiliImages.cachedImage(for: url) != nil || inFlight[url] != nil {
                    continue
                }
                let task = Task<PlatformImage?, Never>(priority: .utility) {
                    await BiliImages.fetchAndDecode(url: url)
                }
                inFlight[url] = task
                Task(priority: .utility) {
                    _ = await task.value
                    self.clearInFlight(url: url, matching: task)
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

    /// App 启动时调用一次（兼容既有入口；内部惰性初始化已就绪）。
    public static func install() {
        _ = session
    }

    /// 同步查内存缓存（SwiftUI 首帧命中直接渲染，零占位闪烁）。
    static func cachedImage(for url: URL) -> PlatformImage? {
        memoryCache.object(forKey: url as NSURL)
    }

    /// 异步加载并后台解码图片（内存命中 → 合并在途请求 → 磁盘缓存/网络 + ImageIO 后台预解码）。
    static func loadImage(url: URL) async -> PlatformImage? {
        if let hit = cachedImage(for: url) {
            return hit
        }
        return await loader.image(for: url)
    }

    // MARK: - 预取

    static func prefetch(_ urls: [URL?]) {
        let list = urls.compactMap { $0 }
        guard !list.isEmpty else { return }
        let batch = Array(list.prefix(12))
        Task(priority: .utility) {
            await loader.prefetch(batch)
        }
    }

    static func prefetch(_ rawURLs: [String?], variant: Formatters.ImageVariant) {
        prefetch(rawURLs.compactMap { $0 }.map { Formatters.sized(Formatters.https($0), variant) })
    }

    static func prefetchDynamic(_ items: [DynamicItem]) {
        var urls: [URL?] = []
        for item in items {
            urls.append(Formatters.sized(Formatters.https(item.modules.moduleAuthor?.face ?? ""), .avatar))
            if let draw = item.modules.moduleDynamic?.major?.draw {
                urls.append(contentsOf: draw.imageURLs.map { Formatters.sized($0, .keepAspect) })
            }
            if let opus = item.modules.moduleDynamic?.major?.opus {
                urls.append(contentsOf: opus.picsURLs.map { Formatters.sized($0, .keepAspect) })
            }
            if let origin = item.orig {
                if let draw = origin.modules?.moduleDynamic?.major?.draw {
                    urls.append(contentsOf: draw.imageURLs.map { Formatters.sized($0, .keepAspect) })
                }
                if let opus = origin.modules?.moduleDynamic?.major?.opus {
                    urls.append(contentsOf: opus.picsURLs.map { Formatters.sized($0, .keepAspect) })
                }
            }
        }
        prefetch(urls)
    }

    // MARK: - 缓存清理与占用统计

    static func diskCacheUsageBytes() -> Int64 {
        Int64(diskCache.currentDiskUsage)
    }

    static func clearCaches() {
        memoryCache.removeAllObjects()
        diskCache.removeAllCachedResponses()
    }

    // MARK: - 后台下载与 ImageIO 解码

    private static func fetchAndDecode(url: URL) async -> PlatformImage? {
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
        guard let decoded = decodeBitmap(from: data) else { return nil }
        memoryCache.setObject(decoded.image, forKey: url as NSURL, cost: decoded.cost)
        return decoded.image
    }

    /// 使用 Apple 原生 ImageIO 在后台线程完成完整位图解码（支持 JPEG/PNG/HEIC/WebP）。
    private static func decodeBitmap(from data: Data) -> (image: PlatformImage, cost: Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceShouldCache: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cgImage = CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        let cost = max(cgImage.bytesPerRow * cgImage.height, 1)
        #if os(iOS)
        return (UIImage(cgImage: cgImage), cost)
        #else
        return (NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height)), cost)
        #endif
    }

    private static func cacheDirectory() -> URL? {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        let bundle = Bundle.main.bundleIdentifier ?? "com.mora.BilibiliClient"
        return caches?.appendingPathComponent("\(bundle).images", isDirectory: true)
    }
}
