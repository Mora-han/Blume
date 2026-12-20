import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// CDN 请求所需的三件套。引擎不直接读全局单例，凭据由调用方注入。
struct DownloadCredentials: Sendable {
    var cookieHeader: String
    var referer: String
    var userAgent: String

    /// 取应用当前的登录态。没有登录也能下（只能下到 480P 及以下）。
    static var current: DownloadCredentials {
        DownloadCredentials(
            cookieHeader: APIClient.shared.cookieHeader,
            referer: APIConstants.referer,
            userAgent: APIConstants.userAgent
        )
    }
}

// MARK: - 全局 CDN 节点健康度与速度tracker

/// 记录各 B 站 CDN 节点的 EWMA 吞吐与连续失败次数，自动降权慢节点并优选高速节点。
final class CDNHealthTracker: @unchecked Sendable {
    static let shared = CDNHealthTracker()

    private struct Stats {
        var bytesPerSecond: Double = 0
        var consecutiveFailures: Int = 0
        var cooldownUntil: TimeInterval = 0
    }

    private let lock = NSLock()
    private var stats: [String: Stats] = [:]

    func recordSuccess(url: URL, bytes: Int64, elapsed: TimeInterval) {
        guard let host = url.host?.lowercased(), !host.isEmpty else { return }
        let now = Date().timeIntervalSinceReferenceDate
        lock.lock()
        var s = stats[host] ?? Stats()
        s.consecutiveFailures = 0
        s.cooldownUntil = 0
        if bytes >= 64 * 1024, elapsed >= 0.05 {
            let speed = Double(bytes) / elapsed
            s.bytesPerSecond = s.bytesPerSecond == 0 ? speed : (s.bytesPerSecond * 0.65 + speed * 0.35)
            // 极端低速（< 120 KB/s）短暂冷却 15s，优先让其它节点跑
            if speed < 120 * 1024 {
                s.cooldownUntil = now + 15
            }
        }
        stats[host] = s
        lock.unlock()
    }

    func recordFailure(url: URL) {
        guard let host = url.host?.lowercased(), !host.isEmpty else { return }
        let now = Date().timeIntervalSinceReferenceDate
        lock.lock()
        var s = stats[host] ?? Stats()
        s.consecutiveFailures += 1
        // 连续失败 2 次起冷却，指数增长（上限 60s）
        if s.consecutiveFailures >= 2 {
            let cd = min(pow(2.0, Double(s.consecutiveFailures - 1)) * 4.0, 60.0)
            s.cooldownUntil = now + cd
        }
        stats[host] = s
        lock.unlock()
    }

    /// 跨节点轮询散列 + 健康度筛选：确保多个 worker 分散到不同高速节点上叠加带宽。
    func pickURL(from candidates: [URL], chunkIndex: Int, attempt: Int) -> URL {
        guard candidates.count > 1 else { return candidates[0] }
        let now = Date().timeIntervalSinceReferenceDate
        let snapshot: [String: Stats] = lock.withLock { stats }

        func isSlowMirror(_ url: URL) -> Bool {
            let host = (url.host ?? "").lowercased()
            let port = url.port ?? 0
            return host.contains("mcdn")
                || host.contains("pcdn")
                || host.contains("szbdyd")
                || host.contains("xycdn")
                || host.contains("bcache")
                || [8082, 8080, 4480, 8000].contains(port)
        }

        // 过滤非冷却且非慢镜像节点作为首选健康池
        var healthy = candidates.filter { url in
            guard !isSlowMirror(url) else { return false }
            let s = snapshot[(url.host ?? "").lowercased()]
            return (s?.cooldownUntil ?? 0) <= now
        }
        if healthy.isEmpty {
            // 退一步：允许任意非冷却节点
            healthy = candidates.filter { url in
                let s = snapshot[(url.host ?? "").lowercased()]
                return (s?.cooldownUntil ?? 0) <= now
            }
        }
        if healthy.isEmpty {
            healthy = candidates
        }

        // 若已知多个健康节点中有明确的高速节点（> 1 MB/s），把极慢节点剔出轮询池
        if healthy.count > 1 {
            let fast = healthy.filter { url in
                guard let spd = snapshot[(url.host ?? "").lowercased()]?.bytesPerSecond, spd > 0 else {
                    return true // 未测速节点保留探测机会
                }
                return spd >= 250 * 1024
            }
            if !fast.isEmpty {
                healthy = fast
            }
        }

        // 按已知速度降序（未测速居中），再按 (chunkIndex + attempt) 轮询分散负载
        let ordered = healthy.sorted { a, b in
            let sa = snapshot[(a.host ?? "").lowercased()]?.bytesPerSecond ?? 0
            let sb = snapshot[(b.host ?? "").lowercased()]?.bytesPerSecond ?? 0
            if sa > 0 && sb > 0 { return sa > sb }
            return false
        }
        return ordered[(chunkIndex + attempt) % ordered.count]
    }
}

// MARK: - 共享高并发 URLSession 连接池（跨分片/跨任务复用 TLS 与 HTTP/2）

private enum DownloadSessionPool {
    static let cellular: URLSession = make(allowsCellular: true)
    static let wifiOnly: URLSession = make(allowsCellular: false)

    static func session(allowsCellular: Bool) -> URLSession {
        allowsCellular ? cellular : wifiOnly
    }

    private static func make(allowsCellular: Bool) -> URLSession {
        let config = URLSessionConfiguration.default
        config.allowsCellularAccess = allowsCellular
        config.httpMaximumConnectionsPerHost = 12
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 60 * 60
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        return URLSession(configuration: config)
    }
}

// MARK: - 共享流式 URLSession 路由（跨分片/跨任务复用 TLS 1.3 & HTTP/2 连接池，零临时文件双写）

private final class StreamingSessionHub: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let cellular = StreamingSessionHub(allowsCellular: true)
    static let wifiOnly = StreamingSessionHub(allowsCellular: false)

    static func hub(allowsCellular: Bool) -> StreamingSessionHub {
        allowsCellular ? cellular : wifiOnly
    }

    private let lock = NSLock()
    private var handlers: [Int: StreamingChunkTask] = [:]
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.default
        config.allowsCellularAccess = allowsCellular
        config.httpMaximumConnectionsPerHost = 12
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 60 * 60
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        let queue = OperationQueue()
        queue.name = "com.mora.BilibiliClient.download.stream.\(allowsCellular ? "cell" : "wifi")"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 8
        return URLSession(configuration: config, delegate: self, delegateQueue: queue)
    }()

    private let allowsCellular: Bool

    private init(allowsCellular: Bool) {
        self.allowsCellular = allowsCellular
        super.init()
    }

    func start(request: URLRequest, handler: StreamingChunkTask) -> URLSessionDataTask {
        let task = session.dataTask(with: request)
        lock.withLock { handlers[task.taskIdentifier] = handler }
        task.resume()
        return task
    }

    private func handler(for task: URLSessionTask) -> StreamingChunkTask? {
        lock.withLock { handlers[task.taskIdentifier] }
    }

    private func removeHandler(for task: URLSessionTask) -> StreamingChunkTask? {
        lock.withLock { handlers.removeValue(forKey: task.taskIdentifier) }
    }

    func urlSession(_ session: URLSession,
                    dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let handler = handler(for: dataTask) else {
            completionHandler(.cancel)
            return
        }
        handler.handleResponse(response, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        handler(for: dataTask)?.handleData(data, task: dataTask)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        removeHandler(for: task)?.handleCompletion(error)
    }
}

// MARK: - 零拷贝流式分片直写（pwrite + 实时字节进度）

private final class StreamingChunkTask: @unchecked Sendable {
    private let descriptor: Int32
    private let startOffset: Int64
    private let endOffset: Int64
    private let allowFullResponse: Bool
    private let counter: ByteCounter
    private let limiter: SpeedLimiter?

    private var continuation: CheckedContinuation<Int64, Error>?
    private var dataTask: URLSessionDataTask?
    private let lock = NSLock()
    private var currentOffset: Int64
    private var receivedBytes: Int64 = 0
    private var failedError: Error?
    private var finished = false
    private let startedAt = Date()

    init(descriptor: Int32,
         startOffset: Int64,
         endOffset: Int64,
         allowFullResponse: Bool,
         counter: ByteCounter,
         limiter: SpeedLimiter?) {
        self.descriptor = descriptor
        self.startOffset = startOffset
        self.currentOffset = startOffset
        self.endOffset = endOffset
        self.allowFullResponse = allowFullResponse
        self.counter = counter
        self.limiter = limiter
    }

    var writtenBytes: Int64 {
        lock.withLock { currentOffset - startOffset }
    }

    func run(request: URLRequest, allowsCellular: Bool) async throws -> (bytes: Int64, elapsed: TimeInterval) {
        let hub = StreamingSessionHub.hub(allowsCellular: allowsCellular)
        let bytes = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Int64, Error>) in
                lock.withLock {
                    self.continuation = cont
                    self.dataTask = hub.start(request: request, handler: self)
                }
            }
        } onCancel: { [weak self] in
            self?.cancel()
        }

        if let limiter, bytes > 0 {
            await limiter.consume(bytes)
        }
        return (bytes, Date().timeIntervalSince(startedAt))
    }

    func cancel() {
        let task: URLSessionDataTask? = lock.withLock { dataTask }
        task?.cancel()
    }

    private func complete(_ result: Result<Int64, Error>) {
        let cont: CheckedContinuation<Int64, Error>? = lock.withLock {
            guard !finished else { return nil }
            finished = true
            let c = continuation
            continuation = nil
            dataTask = nil
            return c
        }
        guard let cont else { return }
        switch result {
        case .success(let value): cont.resume(returning: value)
        case .failure(let error): cont.resume(throwing: error)
        }
    }

    func handleResponse(_ response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            lock.withLock { failedError = DownloadError.http(-1) }
            completionHandler(.cancel)
            return
        }
        guard (200..<300).contains(http.statusCode) else {
            lock.withLock { failedError = DownloadError.http(http.statusCode) }
            completionHandler(.cancel)
            return
        }
        // CDN 忽略 Range 直接回 200 时立刻断开连接，避免内存/流量浪费
        guard http.statusCode == 206 || (http.statusCode == 200 && allowFullResponse) else {
            lock.withLock { failedError = DownloadError.rangeUnsupported }
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func handleData(_ data: Data, task dataTask: URLSessionDataTask) {
        guard !data.isEmpty else { return }
        var writeError: Error?
        var totalWrittenNow: Int64 = 0

        lock.lock()
        let remaining = endOffset - currentOffset + 1
        guard remaining > 0 else {
            lock.unlock()
            return
        }
        let maxToWrite = Int(min(Int64(data.count), remaining))
        var offset = currentOffset
        var left = maxToWrite

        // 零拷贝遍历 Data 底层分段直接 pwrite 到目标文件，不创建临时文件、不做额外内存拷贝
        for region in data.regions {
            guard left > 0 else { break }
            let stopNow = region.withUnsafeBytes { buffer -> Bool in
                guard let base = buffer.baseAddress else { return true }
                let chunkLen = min(buffer.count, left)
                var pos = 0
                while pos < chunkLen {
                    let n = pwrite(descriptor, base.advanced(by: pos), chunkLen - pos, off_t(offset) + off_t(pos))
                    if n < 0 {
                        writeError = DownloadError.writeFailed(String(cString: strerror(errno)))
                        return true
                    }
                    if n == 0 {
                        writeError = DownloadError.writeFailed("磁盘写入返回 0 字节")
                        return true
                    }
                    pos += n
                }
                offset += Int64(chunkLen)
                left -= chunkLen
                totalWrittenNow += Int64(chunkLen)
                return false
            }
            if stopNow { break }
        }

        currentOffset = offset
        receivedBytes += totalWrittenNow
        if let writeError {
            failedError = writeError
        }
        lock.unlock()

        if writeError != nil {
            dataTask.cancel()
            return
        }
        if totalWrittenNow > 0 {
            counter.add(totalWrittenNow)
        }
    }

    func handleCompletion(_ error: Error?) {
        let (recordedError, bytes) = lock.withLock { (failedError, receivedBytes) }
        if let recordedError {
            complete(.failure(recordedError))
            return
        }
        if let error {
            if let urlError = error as? URLError, urlError.code == .cancelled {
                complete(.failure(CancellationError()))
            } else {
                complete(.failure(error))
            }
            return
        }
        complete(.success(bytes))
    }
}

// MARK: - 传输层主入口

/// 带多 CDN 轮询散列、慢节点自动降权、流式零拷贝 `pwrite` 与分片级断点续传的传输引擎。
final class ByteRangeTransport: @unchecked Sendable {

    /// 探测结果。
    struct ResourceInfo: Sendable {
        let totalSize: Int64?
        let supportsRanges: Bool
    }

    private let session: URLSession
    private let credentials: DownloadCredentials
    private let options: DownloadOptions

    init(credentials: DownloadCredentials, options: DownloadOptions) {
        self.credentials = credentials
        self.options = options
        self.session = DownloadSessionPool.session(allowsCellular: options.allowsCellular)
    }

    // MARK: - 镜像并发微测速与诊断日志

    /// 对原始节点 + 派生的官方 `upos` 镜像并发拉取 256KB 样本，实测筛选出最快的可达节点并打印诊断日志。
    /// 若所有派生镜像均不可达（例如签名锁定 host），自动无感保留全部原始地址。
    func raceAndRankURLs(_ urls: [URL], label: String) async -> (urls: [URL], summary: String) {
        let candidates = Array(DownloadPlanner.rankCDNURLs(urls).prefix(8))
        guard candidates.count > 1 else {
            let host = candidates.first?.host ?? "-"
            return (urls, host)
        }

        let probeRange = "bytes=0-262143" // 256 KB
        let results: [(url: URL, bytesPerSecond: Double)] = await withTaskGroup(of: (URL, Double)?.self) { group in
            for url in candidates {
                group.addTask { [self] in
                    let started = Date()
                    var req = URLRequest(url: url)
                    req.timeoutInterval = 2.5
                    self.applyCommonHeaders(to: &req)
                    req.setValue(probeRange, forHTTPHeaderField: "Range")
                    do {
                        let (data, response) = try await self.session.data(for: req)
                        guard let http = response as? HTTPURLResponse,
                              (http.statusCode == 206 || http.statusCode == 200),
                              data.count >= 16 * 1024 else {
                            CDNHealthTracker.shared.recordFailure(url: url)
                            return nil
                        }
                        let elapsed = max(Date().timeIntervalSince(started), 0.02)
                        let speed = Double(data.count) / elapsed
                        CDNHealthTracker.shared.recordSuccess(url: url, bytes: Int64(data.count), elapsed: elapsed)
                        return (url, speed)
                    } catch {
                        if !(error is CancellationError) {
                            CDNHealthTracker.shared.recordFailure(url: url)
                        }
                        return nil
                    }
                }
            }
            var wins: [(URL, Double)] = []
            for await item in group {
                if let item { wins.append(item) }
            }
            return wins
        }

        let sortedWinners = results.sorted { $0.bytesPerSecond > $1.bytesPerSecond }
        let winnerURLs = sortedWinners.map(\.url)

        // 日志：一眼看清到底命中了哪个镜像以及实测吞吐
        let winnerDesc = sortedWinners.prefix(3).map { pair -> String in
            let host = pair.url.host ?? "-"
            let mbps = String(format: "%.1fMB/s", pair.bytesPerSecond / (1024 * 1024))
            return "\(host)(\(mbps))"
        }.joined(separator: ", ")
        let rawDesc = urls.prefix(3).compactMap(\.host).joined(separator: ",")
        AppLog.player.info("下载CDN测速 [\(label)]：候选=\(candidates.count) 命中=\(sortedWinners.count) | 最快=[\(winnerDesc.isEmpty ? "无" : winnerDesc)] | 候选前3=[\(rawDesc)]")

        guard !winnerURLs.isEmpty else {
            return (urls, urls.first?.host ?? "-")
        }
        // 只保留实测可达的节点在前面，并把未进测速或剩余的原始 URL 追加在末尾作为兜底
        var ordered = winnerURLs
        let winnerSet = Set(winnerURLs.map { ($0.host ?? "").lowercased() })
        for url in urls where !winnerSet.contains((url.host ?? "").lowercased()) {
            ordered.append(url)
        }
        let bestHost = sortedWinners.first?.url.host ?? "-"
        let bestSpeed = sortedWinners.first.map { DownloadFormat.speed($0.bytesPerSecond) } ?? ""
        let shortHost = bestHost.replacingOccurrences(of: ".bilivideo.com", with: "")
        return (ordered, bestSpeed.isEmpty ? shortHost : "\(shortHost) · \(bestSpeed)")
    }

    // MARK: - 探测（先 HEAD，再 Range GET）

    func probe(_ urls: [URL]) async throws -> ResourceInfo {
        let ranked = DownloadPlanner.rankCDNURLs(urls)
        var lastError: Error?
        for url in ranked {
            try Task.checkCancellation()
            do {
                return try await headProbe(url)
            } catch is CancellationError {
                throw CancellationError()
            } catch let urlError as URLError where urlError.code == .cancelled {
                throw CancellationError()
            } catch {
                CDNHealthTracker.shared.recordFailure(url: url)
                lastError = error
            }
        }
        for url in ranked {
            try Task.checkCancellation()
            do {
                return try await rangedProbe(url)
            } catch is CancellationError {
                throw CancellationError()
            } catch let urlError as URLError where urlError.code == .cancelled {
                throw CancellationError()
            } catch {
                CDNHealthTracker.shared.recordFailure(url: url)
                lastError = error
            }
        }
        throw lastError ?? DownloadError.unknownResourceSize
    }

    private func headProbe(_ url: URL) async throws -> ResourceInfo {
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = min(options.requestTimeout, 10)
        applyCommonHeaders(to: &request)

        let (_, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw DownloadError.http(-1) }
        guard (200..<300).contains(http.statusCode) else { throw DownloadError.http(http.statusCode) }

        let length = http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init)
        let rangeHeader = http.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased()
        let explicitlyUnitRangeable = rangeHeader != nil && rangeHeader?.contains("bytes") == false
        return ResourceInfo(totalSize: length, supportsRanges: length != nil && !explicitlyUnitRangeable)
    }

    private func rangedProbe(_ url: URL) async throws -> ResourceInfo {
        var request = URLRequest(url: url)
        request.timeoutInterval = min(options.requestTimeout, 10)
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        applyCommonHeaders(to: &request)

        let (_, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw DownloadError.http(-1) }
        guard (200..<300).contains(http.statusCode) else { throw DownloadError.http(http.statusCode) }

        if http.statusCode == 206, let total = Self.totalSize(fromContentRange: http) {
            return ResourceInfo(totalSize: total, supportsRanges: true)
        }
        let length = http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init)
        return ResourceInfo(totalSize: length, supportsRanges: false)
    }

    private static func totalSize(fromContentRange response: HTTPURLResponse) -> Int64? {
        guard let value = response.value(forHTTPHeaderField: "Content-Range"),
              let slash = value.lastIndex(of: "/") else { return nil }
        let tail = value[value.index(after: slash)...].trimmingCharacters(in: .whitespaces)
        guard tail != "*" else { return nil }
        return Int64(tail)
    }

    // MARK: - 跨 CDN 高并发流式分片下载

    func download(urls: [URL],
                  to destination: URL,
                  totalSize: Int64,
                  completedChunks: Set<Int> = [],
                  onChunkCompleted: (@Sendable (Int) -> Void)? = nil,
                  onBytes: @Sendable @escaping (Int64) -> Void) async throws {
        let chunks = Self.makeChunks(totalSize: totalSize,
                                     chunkSize: options.chunkSize,
                                     desiredCount: options.concurrency)
        guard !chunks.isEmpty else { return }

        let fileManager = FileManager.default
        let existingSize: Int64 = (try? fileManager.attributesOfItem(atPath: destination.path)[.size] as? Int64) ?? -1
        let canResume = existingSize == totalSize && !completedChunks.isEmpty
        let activeCompleted: Set<Int> = canResume ? completedChunks : []

        let flags: Int32 = canResume ? (O_WRONLY | O_CREAT) : (O_WRONLY | O_CREAT | O_TRUNC)
        let descriptor = Darwin.open(destination.path, flags, 0o644)
        guard descriptor >= 0 else {
            throw DownloadError.writeFailed(String(cString: strerror(errno)))
        }
        defer { close(descriptor) }

        if !canResume {
            guard ftruncate(descriptor, off_t(totalSize)) == 0 else {
                throw DownloadError.writeFailed(String(cString: strerror(errno)))
            }
        }

        let rankedURLs = DownloadPlanner.rankCDNURLs(urls)
        var initialBytes: Int64 = 0
        var pending: [(index: Int, chunk: Chunk)] = []
        pending.reserveCapacity(chunks.count)
        for (idx, chunk) in chunks.enumerated() {
            if activeCompleted.contains(idx) {
                initialBytes += (chunk.end - chunk.start + 1)
            } else {
                pending.append((idx, chunk))
            }
        }

        let counter = ByteCounter(initialBytes: initialBytes, onUpdate: onBytes)
        counter.flush()
        guard !pending.isEmpty else { return }

        let limiter = options.speedLimit.map { SpeedLimiter(limit: $0) }
        let maxInFlight = min(options.concurrency, pending.count)

        try await withThrowingTaskGroup(of: Void.self) { group in
            var next = 0

            while next < maxInFlight {
                let item = pending[next]
                next += 1
                group.addTask { [self] in
                    try await fetchStreaming(item.chunk,
                                             chunkIndex: item.index,
                                             urls: rankedURLs,
                                             descriptor: descriptor,
                                             counter: counter,
                                             limiter: limiter,
                                             allowFullResponse: chunks.count == 1)
                    onChunkCompleted?(item.index)
                }
            }
            while let _ = try await group.next() {
                guard next < pending.count else { continue }
                let item = pending[next]
                next += 1
                group.addTask { [self] in
                    try await fetchStreaming(item.chunk,
                                             chunkIndex: item.index,
                                             urls: rankedURLs,
                                             descriptor: descriptor,
                                             counter: counter,
                                             limiter: limiter,
                                             allowFullResponse: chunks.count == 1)
                    onChunkCompleted?(item.index)
                }
            }
        }
        counter.flush()
    }

    /// 顺序下载兜底（不支持 Range 的 CDN）。
    func downloadSequentially(urls: [URL], to destination: URL) async throws {
        let ranked = DownloadPlanner.rankCDNURLs(urls)
        var lastError: Error?
        for url in ranked {
            try Task.checkCancellation()
            do {
                var request = URLRequest(url: url)
                request.timeoutInterval = options.requestTimeout
                applyCommonHeaders(to: &request)
                let (temporaryURL, response) = try await session.download(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? -1
                guard (200..<300).contains(status) else { throw DownloadError.http(status) }
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.moveItem(at: temporaryURL, to: destination)
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch let urlError as URLError where urlError.code == .cancelled {
                throw CancellationError()
            } catch {
                CDNHealthTracker.shared.recordFailure(url: url)
                lastError = error
            }
        }
        throw lastError ?? DownloadError.unknownResourceSize
    }

    // MARK: - 单分片流式拉取（精确 cursor 断点续传 + CDN 健康度调度）

    private func fetchStreaming(_ chunk: Chunk,
                                chunkIndex: Int,
                                urls: [URL],
                                descriptor: Int32,
                                counter: ByteCounter,
                                limiter: SpeedLimiter?,
                                allowFullResponse: Bool) async throws {
        guard !urls.isEmpty else { throw DownloadError.unknownResourceSize }

        var attempt = 0
        var cursor = chunk.start

        while cursor <= chunk.end {
            try Task.checkCancellation()
            let url = CDNHealthTracker.shared.pickURL(from: urls, chunkIndex: chunkIndex, attempt: attempt)
            var request = URLRequest(url: url)
            request.timeoutInterval = options.requestTimeout
            applyCommonHeaders(to: &request)
            request.setValue("bytes=\(cursor)-\(chunk.end)", forHTTPHeaderField: "Range")

            let worker = StreamingChunkTask(
                descriptor: descriptor,
                startOffset: cursor,
                endOffset: chunk.end,
                allowFullResponse: cursor == 0 && allowFullResponse,
                counter: counter,
                limiter: limiter
            )

            do {
                let (written, elapsed) = try await worker.run(request: request, allowsCellular: options.allowsCellular)
                if written <= 0 {
                    if cursor > chunk.end { return }
                    throw DownloadError.http(-1)
                }
                CDNHealthTracker.shared.recordSuccess(url: url, bytes: written, elapsed: elapsed)
                cursor += written
                attempt = 0
            } catch is CancellationError {
                throw CancellationError()
            } catch let urlError as URLError where urlError.code == .cancelled {
                throw CancellationError()
            } catch {
                // 失败前已流式落盘的字节直接保留，下次重试从精确 cursor 接着拉并切换健康 CDN
                cursor += worker.writtenBytes
                if Self.isFatal(error) { throw error }
                CDNHealthTracker.shared.recordFailure(url: url)
                attempt += 1
                guard attempt <= options.maxRetries else { throw error }
                let delay = min(options.retryBackoff * pow(1.7, Double(attempt - 1)), 8.0)
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
        }
    }

    private func applyCommonHeaders(to request: inout URLRequest) {
        request.setValue(credentials.referer, forHTTPHeaderField: "Referer")
        request.setValue(credentials.userAgent, forHTTPHeaderField: "User-Agent")
        if !credentials.cookieHeader.isEmpty {
            request.setValue(credentials.cookieHeader, forHTTPHeaderField: "Cookie")
        }
    }

    private static func isFatal(_ error: Error) -> Bool {
        guard let downloadError = error as? DownloadError else { return false }
        switch downloadError {
        case .rangeUnsupported, .writeFailed, .insufficientSpace:
            return true
        default:
            return false
        }
    }

    // MARK: - 分块规划

    private struct Chunk: Sendable {
        let start: Int64
        let end: Int64
    }

    private static func makeChunks(totalSize: Int64, chunkSize: Int64, desiredCount: Int) -> [Chunk] {
        guard totalSize > 0 else { return [] }
        // 保证文件够大时至少切出 desiredCount 块以充分利用多 CDN；下限 256 KB
        var effectiveSize = chunkSize
        if desiredCount > 1 {
            let ideal = totalSize / Int64(desiredCount)
            if ideal < effectiveSize {
                effectiveSize = max(ideal, 256 << 10)
            }
        }

        var chunks: [Chunk] = []
        var offset: Int64 = 0
        while offset < totalSize {
            let end = min(offset + effectiveSize, totalSize) - 1
            chunks.append(Chunk(start: offset, end: end))
            offset = end + 1
        }
        return chunks
    }
}

// MARK: - 进度计数（每包实时上报 + 0.12s 顺滑节流）

private final class ByteCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var received: Int64 = 0
    private var lastEmit: TimeInterval = 0
    private let onUpdate: @Sendable (Int64) -> Void

    init(initialBytes: Int64 = 0, onUpdate: @escaping @Sendable (Int64) -> Void) {
        self.received = initialBytes
        self.onUpdate = onUpdate
    }

    func add(_ delta: Int64) {
        lock.lock()
        received += delta
        let now = Date().timeIntervalSinceReferenceDate
        let shouldEmit = now - lastEmit >= 0.12
        if shouldEmit { lastEmit = now }
        let value = received
        lock.unlock()
        if shouldEmit { onUpdate(value) }
    }

    func flush() {
        let value = lock.withLock { received }
        onUpdate(value)
    }
}

// MARK: - 限速

private final class SpeedLimiter: @unchecked Sendable {
    private let limit: Int64
    private let startedAt = Date()
    private let lock = NSLock()
    private var total: Int64 = 0

    init(limit: Int64) {
        self.limit = max(limit, 1)
    }

    func consume(_ bytes: Int64) async {
        let sent = record(bytes)
        let expected = Double(sent) / Double(limit)
        let actual = Date().timeIntervalSince(startedAt)
        let deficit = expected - actual
        if deficit > 0.02 {
            try? await Task.sleep(nanoseconds: UInt64(deficit * 1_000_000_000))
        }
    }

    private func record(_ bytes: Int64) -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        total += bytes
        return total
    }
}
