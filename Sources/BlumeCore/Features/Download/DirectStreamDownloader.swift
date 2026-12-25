import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// PiliPlus 风格的极简长连接流式下载器（100% 原生 Apple `URLSession`）：
///
/// - **零 `HEAD` 探测**：直接发 GET，首包响应头即拿到 `Content-Range` / `Content-Length`；
/// - **零分片切块 / 零临时文件双写**：单条长连接直写目标文件（TCP 慢启动只走一次，不触发高并发 Range 限速）；
/// - **精确字节级断点续传**：读磁盘当前文件大小 `offset`，携带 `Range: bytes=<offset>-` 无缝续传；
/// - **失败自动换备选 CDN**：断流/超时/403 自动保留已写入字节并切下一个候选节点继续拉；
/// - **每包实时进度回调**：`0.12s` 节流上报，进度条与速度从第 0.1 秒起丝滑连续。
enum DirectStreamDownloader {

    private final class SessionHub: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        static let cellular = SessionHub(allowsCellular: true)
        static let wifiOnly = SessionHub(allowsCellular: false)

        static func hub(allowsCellular: Bool) -> SessionHub {
            allowsCellular ? cellular : wifiOnly
        }

        private let lock = NSLock()
        private var handlers: [Int: ActiveTransfer] = [:]
        private lazy var session: URLSession = {
            let config = URLSessionConfiguration.default
            config.allowsCellularAccess = allowsCellular
            config.httpMaximumConnectionsPerHost = 4
            config.timeoutIntervalForRequest = 15
            config.timeoutIntervalForResource = 60 * 60
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            config.urlCache = nil
            config.httpShouldSetCookies = false
            config.httpCookieAcceptPolicy = .never
            // URLSessionDataDelegate 的 delegateQueue 必须为串行队列（maxConcurrentOperationCount = 1），
            // 否则 didReceive data 会乱序并发执行导致文件字节错位，并可能与 didCompleteWithError 竞态。
            let queue = OperationQueue()
            queue.name = "com.mora.Blume.download.direct.\(allowsCellular ? "cell" : "wifi")"
            queue.qualityOfService = .userInitiated
            queue.maxConcurrentOperationCount = 1
            return URLSession(configuration: config, delegate: self, delegateQueue: queue)
        }()

        private let allowsCellular: Bool

        private init(allowsCellular: Bool) {
            self.allowsCellular = allowsCellular
            super.init()
        }

        func start(request: URLRequest, handler: ActiveTransfer) -> URLSessionDataTask {
            let task = session.dataTask(with: request)
            lock.withLock { handlers[task.taskIdentifier] = handler }
            task.resume()
            return task
        }

        func urlSession(_ session: URLSession,
                        dataTask: URLSessionDataTask,
                        didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            guard let handler = lock.withLock({ handlers[dataTask.taskIdentifier] }) else {
                completionHandler(.cancel)
                return
            }
            handler.handleResponse(response, completionHandler: completionHandler)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            lock.withLock({ handlers[dataTask.taskIdentifier] })?.handleData(data, task: dataTask)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            lock.withLock({ handlers.removeValue(forKey: task.taskIdentifier) })?.handleCompletion(error)
        }
    }

    private final class ActiveTransfer: @unchecked Sendable {
        private let destination: URL
        private let initialOffset: Int64
        private let expectedTotal: Int64
        private let onProgress: @Sendable (Int64, Int64) -> Void

        private let lock = NSLock()
        private var descriptor: Int32 = -1
        private var currentOffset: Int64
        private var totalSize: Int64
        private var lastEmitAt: TimeInterval = 0
        private var lastByteAt: TimeInterval = Date().timeIntervalSinceReferenceDate
        private var failedError: Error?
        private var stalledOut = false
        private var finished = false
        private var continuation: CheckedContinuation<Int64, Error>?
        private var dataTask: URLSessionDataTask?
        private var alreadyComplete = false
        private var watchdogTask: Task<Void, Never>?

        init(destination: URL,
             initialOffset: Int64,
             expectedTotal: Int64,
             onProgress: @escaping @Sendable (Int64, Int64) -> Void) {
            self.destination = destination
            self.initialOffset = initialOffset
            self.currentOffset = initialOffset
            self.expectedTotal = expectedTotal
            self.totalSize = expectedTotal
            self.onProgress = onProgress
        }

        deinit {
            closeFile()
        }

        private func closeFile() {
            let fd = lock.withLock { () -> Int32 in
                let old = descriptor
                descriptor = -1
                return old
            }
            if fd >= 0 { Darwin.close(fd) }
        }

        func run(request: URLRequest, allowsCellular: Bool) async throws -> Int64 {
            let hub = SessionHub.hub(allowsCellular: allowsCellular)
            startWatchdog()
            defer {
                lock.withLock {
                    watchdogTask?.cancel()
                    watchdogTask = nil
                }
            }
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Int64, Error>) in
                    let cancelled = lock.withLock { () -> Bool in
                        if Task.isCancelled {
                            self.finished = true
                            return true
                        }
                        self.continuation = cont
                        self.lastByteAt = Date().timeIntervalSinceReferenceDate
                        self.dataTask = hub.start(request: request, handler: self)
                        return false
                    }
                    if cancelled {
                        cont.resume(throwing: CancellationError())
                    }
                }
            } onCancel: { [weak self] in
                self?.cancel()
            }
        }

        /// 8 秒无任何新字节到达时主动判定为 CDN 断流/卡死，保留已写盘字节并切备用节点续传。
        private func startWatchdog() {
            let task = Task.detached(priority: .utility) { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    guard let self, !Task.isCancelled else { return }
                    let shouldAbort: Bool = self.lock.withLock {
                        guard !self.finished else { return false }
                        return Date().timeIntervalSinceReferenceDate - self.lastByteAt >= 8.0
                    }
                    if shouldAbort {
                        let dataTask = self.lock.withLock { () -> URLSessionDataTask? in
                            self.stalledOut = true
                            self.failedError = DownloadError.http(408)
                            return self.dataTask
                        }
                        dataTask?.cancel()
                        return
                    }
                }
            }
            lock.withLock { watchdogTask = task }
        }

        func cancel() {
            let (task, wd) = lock.withLock { (dataTask, watchdogTask) }
            wd?.cancel()
            task?.cancel()
        }

        func handleResponse(_ response: URLResponse,
                            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            guard let http = response as? HTTPURLResponse else {
                lock.withLock { failedError = DownloadError.http(-1) }
                completionHandler(.cancel)
                return
            }

            // 416 仅在服务端明确返回总长度且与本地一致时才认定完成
            if http.statusCode == 416 {
                var remoteTotal: Int64?
                if let rangeHeader = http.value(forHTTPHeaderField: "Content-Range"),
                   let slash = rangeHeader.lastIndex(of: "/") {
                    let tail = rangeHeader[rangeHeader.index(after: slash)...].trimmingCharacters(in: .whitespaces)
                    if let parsed = Int64(tail), parsed > 0 { remoteTotal = parsed }
                }
                if let remoteTotal, remoteTotal == initialOffset {
                    lock.withLock {
                        totalSize = remoteTotal
                        alreadyComplete = true
                    }
                } else {
                    lock.withLock { failedError = DownloadError.http(416) }
                }
                completionHandler(.cancel)
                return
            }

            guard (200..<300).contains(http.statusCode) else {
                lock.withLock { failedError = DownloadError.http(http.statusCode) }
                completionHandler(.cancel)
                return
            }

            // 解析总字节数（无需单独 HEAD 探测）
            var resolvedTotal: Int64 = expectedTotal
            if http.statusCode == 206,
               let rangeHeader = http.value(forHTTPHeaderField: "Content-Range"),
               let slash = rangeHeader.lastIndex(of: "/") {
                let tail = rangeHeader[rangeHeader.index(after: slash)...].trimmingCharacters(in: .whitespaces)
                if let parsed = Int64(tail), parsed > 0 { resolvedTotal = parsed }
            } else if let len = http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init), len > 0 {
                resolvedTotal = (http.statusCode == 206) ? (initialOffset + len) : len
            }

            // 若发了 Range 续传但服务端回了 200（不支持续传），截断重写避免拼坏文件
            let shouldTruncate = (http.statusCode == 200) || (initialOffset == 0)
            let flags: Int32 = shouldTruncate ? (O_WRONLY | O_CREAT | O_TRUNC) : (O_WRONLY | O_CREAT)
            let fd = Darwin.open(destination.path, flags, 0o644)
            guard fd >= 0 else {
                lock.withLock { failedError = DownloadError.writeFailed(String(cString: strerror(errno))) }
                completionHandler(.cancel)
                return
            }

            lock.withLock {
                if self.descriptor >= 0 { Darwin.close(self.descriptor) }
                self.descriptor = fd
                self.totalSize = max(resolvedTotal, 0)
                self.lastByteAt = Date().timeIntervalSinceReferenceDate
                if shouldTruncate { self.currentOffset = 0 }
            }
            onProgress(shouldTruncate ? 0 : initialOffset, max(resolvedTotal, 0))
            completionHandler(.allow)
        }

        func handleData(_ data: Data, task: URLSessionDataTask) {
            guard !data.isEmpty else { return }
            var writeError: Error?
            var emitPayload: (Int64, Int64)?

            lock.lock()
            let fd = descriptor
            guard fd >= 0 else {
                lock.unlock()
                return
            }
            var offset = currentOffset
            for region in data.regions {
                let failed = region.withUnsafeBytes { buffer -> Bool in
                    guard let base = buffer.baseAddress else { return false }
                    var pos = 0
                    while pos < buffer.count {
                        let n = pwrite(fd, base.advanced(by: pos), buffer.count - pos, off_t(offset) + off_t(pos))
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
                    offset += Int64(buffer.count)
                    return false
                }
                if failed { break }
            }
            currentOffset = offset
            lastByteAt = Date().timeIntervalSinceReferenceDate
            if let writeError {
                failedError = writeError
            } else {
                let now = lastByteAt
                if now - lastEmitAt >= 0.12 {
                    lastEmitAt = now
                    emitPayload = (offset, totalSize)
                }
            }
            lock.unlock()

            if writeError != nil {
                task.cancel()
                return
            }
            if let payload = emitPayload {
                onProgress(payload.0, payload.1)
            }
        }

        func handleCompletion(_ error: Error?) {
            let snapshot = lock.withLock { () -> (CheckedContinuation<Int64, Error>?, Error?, Bool, Bool, Int64, Int64, Task<Void, Never>?) in
                guard !finished else { return (nil, nil, false, false, 0, 0, nil) }
                finished = true
                let cont = continuation
                continuation = nil
                dataTask = nil
                let wd = watchdogTask
                watchdogTask = nil
                return (cont, failedError, alreadyComplete, stalledOut, currentOffset, totalSize, wd)
            }
            snapshot.6?.cancel()
            closeFile()

            guard let cont = snapshot.0 else { return }
            if snapshot.2 {
                onProgress(snapshot.4, max(snapshot.5, snapshot.4))
                cont.resume(returning: max(snapshot.5, snapshot.4))
                return
            }
            if snapshot.3 {
                // 看门狗判定 CDN 卡死：抛出超时错误让外层保留已落盘字节并自动切备选节点续传
                cont.resume(throwing: DownloadError.http(408))
                return
            }
            if let recorded = snapshot.1 {
                cont.resume(throwing: recorded)
                return
            }
            if let error {
                if let urlError = error as? URLError, urlError.code == .cancelled {
                    cont.resume(throwing: CancellationError())
                } else {
                    cont.resume(throwing: error)
                }
                return
            }
            onProgress(snapshot.4, max(snapshot.5, snapshot.4))
            cont.resume(returning: max(snapshot.5, snapshot.4))
        }
    }

    /// 流式下载单条轨道到 `destination`；自动根据本地已有文件大小发起 `Range` 断点续传，
    /// 失败或 8s 无数据卡死时自动轮换下一个备选 CDN 节点继续拉取。
    static func download(urls: [URL],
                         to destination: URL,
                         expectedTotal: Int64,
                         credentials: DownloadCredentials,
                         allowsCellular: Bool,
                         maxRetries: Int = 6,
                         onHostChanged: (@Sendable (String) -> Void)? = nil,
                         onProgress: @escaping @Sendable (Int64, Int64) -> Void) async throws -> Int64 {
        guard !urls.isEmpty else { throw DownloadError.unknownResourceSize }

        var lastError: Error = DownloadError.unknownResourceSize
        let totalAttempts = max(urls.count * 2, maxRetries)

        for attempt in 0..<totalAttempts {
            try Task.checkCancellation()
            let currentSize: Int64 = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? Int64) ?? 0
            if expectedTotal > 0 && currentSize >= expectedTotal {
                onProgress(expectedTotal, expectedTotal)
                return expectedTotal
            }

            let url = urls[attempt % urls.count]
            let host = (url.host ?? "-").replacingOccurrences(of: ".bilivideo.com", with: "")
            onHostChanged?(host)
            AppLog.player.info("流式下载：\(destination.lastPathComponent) attempt=\(attempt + 1)/\(totalAttempts) offset=\(currentSize) host=\(host)")

            var request = URLRequest(url: url)
            request.timeoutInterval = 15
            request.setValue(credentials.referer, forHTTPHeaderField: "Referer")
            request.setValue(credentials.userAgent, forHTTPHeaderField: "User-Agent")
            // 绝不向 CDN/PCDN 节点发送账号 Cookie（媒体流已通过 URL 签名鉴权）
            if currentSize > 0 {
                request.setValue("bytes=\(currentSize)-", forHTTPHeaderField: "Range")
            }

            let transfer = ActiveTransfer(
                destination: destination,
                initialOffset: currentSize,
                expectedTotal: expectedTotal,
                onProgress: onProgress
            )
            do {
                return try await transfer.run(request: request, allowsCellular: allowsCellular)
            } catch is CancellationError {
                throw CancellationError()
            } catch let urlError as URLError where urlError.code == .cancelled {
                throw CancellationError()
            } catch let DownloadError.writeFailed(reason) {
                throw DownloadError.writeFailed(reason)
            } catch {
                lastError = error
                AppLog.player.error("流式下载重试：\(destination.lastPathComponent) host=\(host) err=\(error.localizedDescription)")
                let delay: Double = attempt < urls.count ? 0.2 : min(pow(1.5, Double(attempt - urls.count)), 3.0)
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
        }
        throw lastError
    }
}
