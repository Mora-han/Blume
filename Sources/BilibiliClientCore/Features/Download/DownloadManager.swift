import Foundation
import SwiftUI

/// 全局持久化下载中心（100% 原生 Swift，支持多任务队列、并发控制、分片级断点续传、伴生资源与离线元数据）。
@MainActor
final class DownloadManager: ObservableObject {
    static let shared = DownloadManager()

    // MARK: - 对外可观察状态

    @Published private(set) var tasks: [DownloadTaskRecord] = []
    @Published var preferences: DownloadPreferences {
        didSet {
            guard preferences != oldValue else { return }
            savePreferences()
            pumpQueue()
        }
    }
    /// 运行中任务的平滑速度（字节/秒）。
    @Published private(set) var activeSpeeds: [String: Double] = [:]
    /// 运行中任务的预计剩余时间（秒）。
    @Published private(set) var activeETAs: [String: TimeInterval] = [:]
    /// 批量入队轻量提示文案（自动消失）。
    @Published var toastMessage: String?

    var activeTasks: [DownloadTaskRecord] {
        tasks.filter { $0.status != .completed }.sorted { $0.createdAt > $1.createdAt }
    }

    var completedTasks: [DownloadTaskRecord] {
        tasks.filter { $0.status == .completed }.sorted {
            ($0.completedAt ?? $0.updatedAt) > ($1.completedAt ?? $1.updatedAt)
        }
    }

    var runningCount: Int {
        tasks.filter { $0.status.isRunning }.count
    }

    var totalActiveSpeed: Double {
        activeSpeeds.values.reduce(0, +)
    }

    var totalCompletedBytes: Int64 {
        completedTasks.reduce(0) { $0 + max($1.fileSize, $1.bytesTotal) }
    }

    // MARK: - 存储目录

    nonisolated static var storageRoot: URL {
        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        let dir = appSupport
            .appendingPathComponent("BilibiliClient", isDirectory: true)
            .appendingPathComponent("Downloads", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    nonisolated static var pendingRoot: URL {
        let dir = storageRoot.appendingPathComponent("pending", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    nonisolated static var assetsRoot: URL {
        let dir = storageRoot.appendingPathComponent("assets", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    nonisolated static var manifestURL: URL {
        storageRoot.appendingPathComponent("manifest.json")
    }

    nonisolated static func assetDir(for taskID: String) -> URL {
        let dir = assetsRoot.appendingPathComponent(taskID, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    nonisolated static func pendingDir(for taskID: String) -> URL {
        let dir = pendingRoot.appendingPathComponent(taskID, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    nonisolated static func resolvedVideoURL(for task: DownloadTaskRecord) -> URL? {
        guard let name = task.videoFileName, !name.isEmpty else { return nil }
        let url = DownloadOptions.defaultOutputDirectory.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    nonisolated static func coverURL(for task: DownloadTaskRecord) -> URL? {
        guard task.hasCover else { return nil }
        let url = assetsRoot.appendingPathComponent(task.id).appendingPathComponent("cover.jpg")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    nonisolated static func danmakuXMLURL(for task: DownloadTaskRecord) -> URL? {
        guard task.hasDanmaku else { return nil }
        let url = assetsRoot.appendingPathComponent(task.id).appendingPathComponent("danmaku.xml")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    // MARK: - 内部运行态

    private let preferencesKey = "bili.download.preferences.v1"
    private let planner = DownloadPlanner()
    private var workers: [String: Task<Void, Never>] = [:]
    private var workerGenerations: [String: Int] = [:]
    private var speedSamples: [String: (at: Date, bytes: Int64, ema: Double)] = [:]
    private var lastManifestSaveAt = Date.distantPast
    private var toastTask: Task<Void, Never>?

    private init() {
        if let data = UserDefaults.standard.data(forKey: preferencesKey),
           let decoded = try? JSONDecoder().decode(DownloadPreferences.self, from: data) {
            self.preferences = decoded
        } else {
            self.preferences = DownloadPreferences()
        }
        loadManifest()
    }

    // MARK: - 查询

    func task(for request: DownloadRequest) -> DownloadTaskRecord? {
        tasks.first { $0.id == request.taskID }
    }

    func task(bvid: String, cid: Int) -> DownloadTaskRecord? {
        tasks.first { $0.id == "\(bvid)-\(cid)" }
    }

    func isDownloaded(bvid: String, cid: Int) -> Bool {
        guard let record = task(bvid: bvid, cid: cid), record.status == .completed else { return false }
        return Self.resolvedVideoURL(for: record) != nil
    }

    // MARK: - 入队

    @discardableResult
    func enqueue(_ request: DownloadRequest,
                 qualityID: Int? = nil,
                 qualityName: String? = nil,
                 codec: DownloadOptions.VideoCodecPreference? = nil,
                 audioID: Int? = nil,
                 audioName: String? = nil,
                 includeDanmaku: Bool? = nil,
                 includeSubtitles: Bool? = nil,
                 rememberPreferences: Bool = true) -> Bool {
        let effectiveQuality = qualityID ?? preferences.preferredQualityID
        let effectiveCodec = codec ?? preferences.preferredCodec
        let effectiveAudio = audioID ?? preferences.preferredAudioID
        let effectiveDanmaku = includeDanmaku ?? preferences.includeDanmaku
        let effectiveSubtitles = includeSubtitles ?? preferences.includeSubtitles

        if rememberPreferences {
            var prefs = preferences
            prefs.preferredQualityID = qualityID
            prefs.preferredCodec = effectiveCodec
            prefs.preferredAudioID = audioID
            prefs.includeDanmaku = effectiveDanmaku
            prefs.includeSubtitles = effectiveSubtitles
            preferences = prefs
        }

        if let idx = tasks.firstIndex(where: { $0.id == request.taskID }) {
            let existing = tasks[idx]
            if existing.status == .completed, Self.resolvedVideoURL(for: existing) != nil {
                return false
            }
            if existing.status.isActive {
                return false
            }
            // 已暂停 / 失败 / 文件丢失 → 重新激活并沿用已下分片
            tasks[idx].request = request
            tasks[idx].qualityID = effectiveQuality
            if let qualityName { tasks[idx].qualityName = qualityName }
            tasks[idx].codecPreferenceRaw = effectiveCodec.rawValue
            tasks[idx].audioID = effectiveAudio
            if let audioName { tasks[idx].resolvedAudioName = audioName }
            tasks[idx].includeDanmaku = effectiveDanmaku
            tasks[idx].includeSubtitles = effectiveSubtitles
            tasks[idx].status = .queued
            tasks[idx].statusDetail = "等待下载"
            tasks[idx].updatedAt = Date()
            saveManifest(force: true)
            pumpQueue()
            return true
        }

        let now = Date()
        let record = DownloadTaskRecord(
            id: request.taskID,
            request: request,
            qualityID: effectiveQuality,
            qualityName: qualityName,
            codecPreferenceRaw: effectiveCodec.rawValue,
            resolvedCodecName: nil,
            audioID: effectiveAudio,
            resolvedAudioName: audioName,
            includeDanmaku: effectiveDanmaku,
            includeSubtitles: effectiveSubtitles,
            status: .queued,
            statusDetail: "等待下载",
            bytesReceived: 0,
            bytesTotal: 0,
            videoTotalBytes: 0,
            audioTotalBytes: 0,
            completedVideoChunks: [],
            completedAudioChunks: [],
            chunkSize: 4 << 20,
            videoFileName: nil,
            hasCover: false,
            hasDanmaku: false,
            subtitles: [],
            chapters: [],
            fileSize: 0,
            lastPlaybackSeconds: 0,
            createdAt: now,
            updatedAt: now,
            completedAt: nil
        )
        tasks.insert(record, at: 0)
        saveManifest(force: true)
        pumpQueue()
        return true
    }

    @discardableResult
    func enqueueBatch(_ requests: [DownloadRequest],
                      qualityID: Int? = nil,
                      codec: DownloadOptions.VideoCodecPreference? = nil,
                      audioID: Int? = nil,
                      includeDanmaku: Bool? = nil,
                      includeSubtitles: Bool? = nil,
                      showToast: Bool = true) -> Int {
        var added = 0
        for req in requests {
            if enqueue(req,
                       qualityID: qualityID,
                       codec: codec,
                       audioID: audioID,
                       includeDanmaku: includeDanmaku,
                       includeSubtitles: includeSubtitles,
                       rememberPreferences: false) {
                added += 1
            }
        }
        if showToast {
            if added > 0 {
                showToastText("已加入 \(added) 个下载任务")
            } else {
                showToastText("所选视频已在队列或已缓存")
            }
        }
        return added
    }

    /// 供「收藏夹 / 稍后再看 / 合集」仅凭 bvid 列表一键批量缓存。
    func enqueueBatchFromBvids(_ items: [(bvid: String, title: String, cover: String?, ownerName: String?, duration: Int?)]) {
        guard !items.isEmpty else { return }
        showToastText("正在解析 \(items.count) 个视频…")
        Task { [weak self] in
            guard let self else { return }
            var resolved: [DownloadRequest] = []
            resolved.reserveCapacity(items.count)
            for item in items {
                guard !item.bvid.isEmpty else { continue }
                if let detail = try? await VideoStartupPreloader.shared.detail(bvid: item.bvid) {
                    let view = detail.view
                    resolved.append(DownloadRequest(
                        bvid: view.bvid,
                        cid: view.cid,
                        title: view.title,
                        pageTitle: view.pages?.first?.part,
                        pageIndex: view.pages?.count ?? 0 > 1 ? 1 : nil,
                        coverURL: view.pic,
                        ownerName: view.owner.name,
                        ownerMid: view.owner.mid,
                        duration: view.duration
                    ))
                }
            }
            let added = self.enqueueBatch(resolved, showToast: false)
            if added > 0 {
                self.showToastText("已加入 \(added) 个下载任务")
            } else {
                self.showToastText("列表视频已在队列或已缓存")
            }
        }
    }

    // MARK: - 任务控制

    func pause(id: String) {
        guard let idx = tasks.firstIndex(where: { $0.id == id }) else { return }
        guard tasks[idx].status.isActive else { return }
        cancelWorker(id: id)
        tasks[idx].status = .paused
        tasks[idx].statusDetail = "已暂停（保留已下载分片）"
        tasks[idx].updatedAt = Date()
        activeSpeeds[id] = nil
        activeETAs[id] = nil
        speedSamples[id] = nil
        saveManifest(force: true)
        pumpQueue()
    }

    func resume(id: String) {
        guard let idx = tasks.firstIndex(where: { $0.id == id }) else { return }
        switch tasks[idx].status {
        case .paused, .failed:
            tasks[idx].status = .queued
            tasks[idx].statusDetail = "等待恢复"
            tasks[idx].updatedAt = Date()
            saveManifest(force: true)
            pumpQueue()
        default:
            break
        }
    }

    func retry(id: String) {
        resume(id: id)
    }

    func pauseAll() {
        var changed = false
        for idx in tasks.indices where tasks[idx].status.isActive {
            let id = tasks[idx].id
            cancelWorker(id: id)
            tasks[idx].status = .paused
            tasks[idx].statusDetail = "已暂停"
            tasks[idx].updatedAt = Date()
            activeSpeeds[id] = nil
            activeETAs[id] = nil
            speedSamples[id] = nil
            changed = true
        }
        if changed { saveManifest(force: true) }
    }

    func resumeAll() {
        var changed = false
        for idx in tasks.indices {
            if case .paused = tasks[idx].status {
                tasks[idx].status = .queued
                tasks[idx].statusDetail = "等待恢复"
                tasks[idx].updatedAt = Date()
                changed = true
            }
        }
        if changed {
            saveManifest(force: true)
            pumpQueue()
        }
    }

    func deleteTask(id: String) {
        guard let idx = tasks.firstIndex(where: { $0.id == id }) else { return }
        cancelWorker(id: id)
        let record = tasks.remove(at: idx)
        activeSpeeds[id] = nil
        activeETAs[id] = nil
        speedSamples[id] = nil
        saveManifest(force: true)
        Task.detached(priority: .utility) {
            Self.removeFiles(for: record)
        }
        pumpQueue()
    }

    func clearCompleted() {
        let targets = tasks.filter { $0.status == .completed }
        guard !targets.isEmpty else { return }
        tasks.removeAll { $0.status == .completed }
        saveManifest(force: true)
        Task.detached(priority: .utility) {
            for record in targets {
                Self.removeFiles(for: record)
            }
        }
    }

    func recordOfflineProgress(id: String, seconds: Double) {
        guard seconds.isFinite, seconds >= 0,
              let idx = tasks.firstIndex(where: { $0.id == id }) else { return }
        if abs(tasks[idx].lastPlaybackSeconds - seconds) < 2 { return }
        tasks[idx].lastPlaybackSeconds = seconds
        tasks[idx].updatedAt = Date()
        saveManifest(force: false)
    }

    // MARK: - 导出（MP4 / .ass 弹幕 / .srt 字幕）

    func exportASSURL(for task: DownloadTaskRecord) -> URL? {
        guard let xmlURL = Self.danmakuXMLURL(for: task) else { return nil }
        let baseName = task.videoFileName.map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent }
            ?? DownloadFileNaming.sanitize(task.request.displayName)
        let assURL = Self.assetDir(for: task.id).appendingPathComponent("\(baseName).ass")
        return DownloadAssetExporter.ensureASSFile(fromXML: xmlURL, to: assURL, title: task.request.displayName)
    }

    func exportSRTURL(for task: DownloadTaskRecord, subtitle: OfflineSubtitleFile) -> URL? {
        let dir = Self.assetDir(for: task.id)
        let jsonURL = dir.appendingPathComponent(subtitle.jsonFileName)
        let baseName = task.videoFileName.map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent }
            ?? DownloadFileNaming.sanitize(task.request.displayName)
        let safeLan = DownloadFileNaming.sanitize(subtitle.lan.isEmpty ? "sub" : subtitle.lan)
        let srtURL = dir.appendingPathComponent("\(baseName).\(safeLan).srt")
        return DownloadAssetExporter.ensureSRTFile(fromJSON: jsonURL, to: srtURL)
    }

    func showToastText(_ text: String) {
        toastTask?.cancel()
        withAnimation(.snappy(duration: 0.2)) {
            toastMessage = text
        }
        toastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.2))
            guard !Task.isCancelled else { return }
            withAnimation(.snappy(duration: 0.2)) {
                self?.toastMessage = nil
            }
        }
    }

    // MARK: - 调度器

    private func pumpQueue() {
        let maxConcurrency = min(max(preferences.maxConcurrentTasks, 1), 4)
        while workers.count < maxConcurrency {
            guard let next = tasks.last(where: { $0.status == .queued }) else { break }
            startWorker(for: next)
        }
    }

    private func startWorker(for snapshot: DownloadTaskRecord) {
        let id = snapshot.id
        let gen = (workerGenerations[id] ?? 0) &+ 1
        workerGenerations[id] = gen
        let allowsCellular = preferences.allowsCellular
        let exportSidecars = preferences.exportSidecarsBesideVideo

        updateTask(id: id) {
            $0.status = .preparing
            $0.statusDetail = "正在解析下载流…"
            $0.updatedAt = Date()
        }

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runWorker(snapshot: snapshot,
                                 generation: gen,
                                 allowsCellular: allowsCellular,
                                 exportSidecars: exportSidecars)
            if self.workerGenerations[id] == gen {
                self.workers[id] = nil
                self.activeSpeeds[id] = nil
                self.activeETAs[id] = nil
                self.speedSamples[id] = nil
                self.saveManifest(force: true)
                self.pumpQueue()
            }
        }
        workers[id] = task
    }

    private func cancelWorker(id: String) {
        workerGenerations[id] = (workerGenerations[id] ?? 0) &+ 1
        workers[id]?.cancel()
        workers[id] = nil
    }

    private func runWorker(snapshot: DownloadTaskRecord,
                           generation gen: Int,
                           allowsCellular: Bool,
                           exportSidecars: Bool) async {
        let id = snapshot.id
        let pendingDir = Self.pendingDir(for: id)
        let assetDir = Self.assetDir(for: id)
        let outputDir = DownloadOptions.defaultOutputDirectory

        var options = DownloadOptions()
        options.videoCodec = snapshot.codecPreference
        options.quality = snapshot.qualityID.map { .exactly($0) } ?? .automatic
        options.audioPreference = snapshot.audioID.map { .exactly($0) } ?? .highestBandwidth
        options.allowsCellular = allowsCellular
        options.includeDanmaku = snapshot.includeDanmaku
        options.includeSubtitles = snapshot.includeSubtitles
        options.chunkSize = snapshot.chunkSize
        options = options.normalized()

        do {
            // 1) 解析视频/音频流地址
            let plan = try await planner.plan(for: snapshot.request, options: options)
            guard !Task.isCancelled, workerGenerations[id] == gen else { return }

            let qualityObj = plan.qualities.first { $0.id == plan.video.id }
            let qualityName = qualityObj?.name ?? "qn \(plan.video.id)"
            let codecName = DownloadPlanner.codecLabel(plan.video.codecs)
            let audioName = plan.audio.flatMap { a in plan.audioOptions.first { $0.id == a.id }?.name }

            let transport = ByteRangeTransport(credentials: .current, options: options)

            // 2) 并发探测音视频体积 + 官方 upos 镜像并发微测速优选
            async let videoInfoTask = transport.probe(plan.video.urls)
            let audioStream = options.muxAudio ? plan.audio : nil
            async let audioInfoTask: ByteRangeTransport.ResourceInfo? = {
                guard let audioStream else { return nil }
                return try? await transport.probe(audioStream.urls)
            }()
            async let videoRaceTask = transport.raceAndRankURLs(plan.video.urls, label: "\(snapshot.request.bvid)-V")
            let videoInfo = try await videoInfoTask
            let audioInfo = await audioInfoTask
            let (rankedVideoURLs, bestCDNSummary) = await videoRaceTask
            // 音频流优先按视频测速胜出的高速 host 顺序重排（减少二次测速等待）
            let winnerHostOrder = rankedVideoURLs.compactMap { $0.host?.lowercased() }
            let rankedAudioURLs: [URL] = {
                guard let audioStream else { return [] }
                return audioStream.urls.sorted { a, b in
                    let ia = winnerHostOrder.firstIndex(of: (a.host ?? "").lowercased()) ?? Int.max
                    let ib = winnerHostOrder.firstIndex(of: (b.host ?? "").lowercased()) ?? Int.max
                    return ia < ib
                }
            }()
            guard let videoSize = videoInfo.totalSize, videoSize > 0 else {
                throw DownloadError.unknownResourceSize
            }
            let audioSize: Int64 = audioInfo?.totalSize ?? 0
            guard !Task.isCancelled, workerGenerations[id] == gen else { return }

            let totalBytes = videoSize + audioSize
            let canKeepResume = snapshot.videoTotalBytes == videoSize
                && snapshot.audioTotalBytes == audioSize
                && snapshot.chunkSize == options.chunkSize
            let videoChunks = canKeepResume ? snapshot.completedVideoChunks : Set<Int>()
            let audioChunks = canKeepResume ? snapshot.completedAudioChunks : Set<Int>()

            updateTask(id: id) {
                $0.qualityID = plan.video.id
                $0.qualityName = qualityName
                $0.resolvedCodecName = codecName
                $0.resolvedAudioName = audioName
                $0.videoTotalBytes = videoSize
                $0.audioTotalBytes = audioSize
                $0.bytesTotal = totalBytes
                $0.completedVideoChunks = videoChunks
                $0.completedAudioChunks = audioChunks
                $0.status = .downloading
                $0.statusDetail = "节点 \(bestCDNSummary)"
                $0.updatedAt = Date()
            }
            saveManifest(force: true)

            // 3) 伴生资源（默认仅封面；弹幕/字幕按需并发拉取）
            let coverTarget = assetDir.appendingPathComponent("cover.jpg")
            let danmakuXMLTarget = assetDir.appendingPathComponent("danmaku.xml")
            let danmakuASSTarget = assetDir.appendingPathComponent("danmaku.ass")

            let baseName = DownloadFileNaming.render(
                template: options.fileNameTemplate,
                request: snapshot.request,
                quality: qualityObj
            )

            async let coverTask: Bool = snapshot.hasCover
                ? true
                : DownloadAssetExporter.downloadCover(from: snapshot.request.coverURL, to: coverTarget)
            async let danmakuTask: Bool = snapshot.includeDanmaku
                ? DownloadAssetExporter.downloadDanmaku(
                    cid: snapshot.request.cid,
                    xmlDestination: danmakuXMLTarget,
                    assDestination: exportSidecars ? danmakuASSTarget : nil,
                    title: snapshot.request.displayName
                )
                : false
            async let metaSubTask = DownloadAssetExporter.downloadMetaAndSubtitles(
                bvid: snapshot.request.bvid,
                cid: snapshot.request.cid,
                assetDir: assetDir,
                includeSubtitles: snapshot.includeSubtitles,
                writeSRT: exportSidecars
            )

            // 4) 音视频轨并行下载 + 实时双轨字节聚合
            final class DualTrackBytes: @unchecked Sendable {
                private let lock = NSLock()
                private var video: Int64 = 0
                private var audio: Int64 = 0
                func setVideo(_ value: Int64) -> Int64 {
                    lock.withLock {
                        video = max(video, value)
                        return video + audio
                    }
                }
                func setAudio(_ value: Int64) -> Int64 {
                    lock.withLock {
                        audio = max(audio, value)
                        return video + audio
                    }
                }
            }
            let dualBytes = DualTrackBytes()
            let videoTempURL = pendingDir.appendingPathComponent("video.mp4")
            let audioDestURL = pendingDir.appendingPathComponent("audio.mp4")

            async let videoDownload: Void = {
                if videoInfo.supportsRanges {
                    do {
                        try await transport.download(
                            urls: rankedVideoURLs,
                            to: videoTempURL,
                            totalSize: videoSize,
                            completedChunks: videoChunks,
                            onChunkCompleted: { [weak self] chunkIndex in
                                Task { @MainActor [weak self] in
                                    guard let self, self.workerGenerations[id] == gen else { return }
                                    self.updateTask(id: id) { $0.completedVideoChunks.insert(chunkIndex) }
                                    self.saveManifest(force: false)
                                }
                            },
                            onBytes: { [weak self] received in
                                let sum = dualBytes.setVideo(received)
                                Task { @MainActor [weak self] in
                                    self?.recordProgress(id: id, generation: gen, bytes: sum, total: totalBytes)
                                }
                            }
                        )
                    } catch DownloadError.rangeUnsupported {
                        try await transport.downloadSequentially(urls: rankedVideoURLs, to: videoTempURL)
                        let sum = dualBytes.setVideo(videoSize)
                        await self.recordProgress(id: id, generation: gen, bytes: sum, total: totalBytes)
                    }
                } else {
                    try await transport.downloadSequentially(urls: rankedVideoURLs, to: videoTempURL)
                    let sum = dualBytes.setVideo(videoSize)
                    await self.recordProgress(id: id, generation: gen, bytes: sum, total: totalBytes)
                }
            }()

            async let audioDownload: URL? = {
                guard audioStream != nil else { return nil }
                if let audioInfo, let aSize = audioInfo.totalSize, aSize > 0, audioInfo.supportsRanges {
                    do {
                        try await transport.download(
                            urls: rankedAudioURLs,
                            to: audioDestURL,
                            totalSize: aSize,
                            completedChunks: audioChunks,
                            onChunkCompleted: { [weak self] chunkIndex in
                                Task { @MainActor [weak self] in
                                    guard let self, self.workerGenerations[id] == gen else { return }
                                    self.updateTask(id: id) { $0.completedAudioChunks.insert(chunkIndex) }
                                    self.saveManifest(force: false)
                                }
                            },
                            onBytes: { [weak self] received in
                                let sum = dualBytes.setAudio(received)
                                Task { @MainActor [weak self] in
                                    self?.recordProgress(id: id, generation: gen, bytes: sum, total: totalBytes)
                                }
                            }
                        )
                    } catch DownloadError.rangeUnsupported {
                        try await transport.downloadSequentially(urls: rankedAudioURLs, to: audioDestURL)
                        let sum = dualBytes.setAudio(aSize)
                        await self.recordProgress(id: id, generation: gen, bytes: sum, total: totalBytes)
                    }
                } else {
                    try await transport.downloadSequentially(urls: rankedAudioURLs, to: audioDestURL)
                    let sum = dualBytes.setAudio(audioSize)
                    await self.recordProgress(id: id, generation: gen, bytes: sum, total: totalBytes)
                }
                return audioDestURL
            }()

            let (_, audioTempURL) = try await (videoDownload, audioDownload)
            guard !Task.isCancelled, workerGenerations[id] == gen else { return }

            // 6) 无损合流 MP4
            updateTask(id: id) {
                $0.status = .muxing
                $0.statusDetail = "正在无损合流…"
                $0.bytesReceived = totalBytes
                $0.updatedAt = Date()
            }
            let stagedOutput = pendingDir.appendingPathComponent("\(baseName).mp4")
            try await DownloadMuxer.mux(video: videoTempURL,
                                        audio: audioTempURL,
                                        to: stagedOutput,
                                        options: options)
            guard !Task.isCancelled, workerGenerations[id] == gen else { return }

            let finalURL = DownloadFileNaming.uniqueURL(in: outputDir,
                                                        baseName: baseName,
                                                        pathExtension: "mp4",
                                                        overwrite: false)
            try Self.moveFile(from: stagedOutput, to: finalURL)

            // 7) 等待伴生资源并写入 meta.json
            let hasCover = await coverTask
            let hasDanmaku = await danmakuTask
            let (chapters, subtitles) = await metaSubTask

            // 若用户开启「同步导出到视频旁」，把 .ass / .srt 复制到 MP4 同级目录
            if exportSidecars {
                let videoStem = finalURL.deletingPathExtension().lastPathComponent
                if hasDanmaku,
                   let ass = DownloadAssetExporter.ensureASSFile(fromXML: danmakuXMLTarget,
                                                                   to: danmakuASSTarget,
                                                                   title: snapshot.request.displayName) {
                    let beside = outputDir.appendingPathComponent("\(videoStem).ass")
                    try? FileManager.default.removeItem(at: beside)
                    try? FileManager.default.copyItem(at: ass, to: beside)
                }
                for sub in subtitles {
                    if let srtName = sub.srtFileName {
                        let src = assetDir.appendingPathComponent(srtName)
                        let safeLan = DownloadFileNaming.sanitize(sub.lan.isEmpty ? "sub" : sub.lan)
                        let beside = outputDir.appendingPathComponent("\(videoStem).\(safeLan).srt")
                        try? FileManager.default.removeItem(at: beside)
                        try? FileManager.default.copyItem(at: src, to: beside)
                    }
                }
            }

            let meta = OfflineAssetMeta(
                taskID: id,
                bvid: snapshot.request.bvid,
                cid: snapshot.request.cid,
                title: snapshot.request.title,
                pageTitle: snapshot.request.pageTitle,
                pageIndex: snapshot.request.pageIndex,
                ownerName: snapshot.request.ownerName,
                ownerMid: snapshot.request.ownerMid,
                duration: snapshot.request.duration ?? plan.duration,
                qualityID: plan.video.id,
                qualityName: qualityName,
                codecName: codecName,
                audioName: audioName,
                chapters: chapters,
                subtitles: subtitles,
                hasCover: hasCover,
                hasDanmaku: hasDanmaku,
                downloadedAt: Date()
            )
            DownloadAssetExporter.writeMeta(meta, to: assetDir.appendingPathComponent("meta.json"))

            // 清理临时分片目录
            try? FileManager.default.removeItem(at: pendingDir)

            let finalSize = (try? finalURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? totalBytes
            let now = Date()
            updateTask(id: id) {
                $0.status = .completed
                $0.statusDetail = nil
                $0.videoFileName = finalURL.lastPathComponent
                $0.fileSize = finalSize
                $0.bytesReceived = totalBytes
                $0.hasCover = hasCover
                $0.hasDanmaku = hasDanmaku
                $0.subtitles = subtitles
                $0.chapters = chapters
                $0.completedVideoChunks = []
                $0.completedAudioChunks = []
                $0.updatedAt = now
                $0.completedAt = now
            }
            AppLog.player.info("下载中心完成：\(snapshot.request.bvid) cid=\(snapshot.request.cid) qn=\(plan.video.id) size=\(finalSize)")
        } catch is CancellationError {
            return
        } catch let urlError as URLError where urlError.code == .cancelled {
            return
        } catch {
            guard workerGenerations[id] == gen else { return }
            updateTask(id: id) {
                $0.status = .failed(error.localizedDescription)
                $0.statusDetail = error.localizedDescription
                $0.updatedAt = Date()
            }
            AppLog.player.error("下载任务失败 \(id)：\(error.localizedDescription)")
        }
    }

    private func recordProgress(id: String, generation gen: Int, bytes: Int64, total: Int64) {
        guard workerGenerations[id] == gen,
              let idx = tasks.firstIndex(where: { $0.id == id }),
              tasks[idx].status == .downloading else { return }
        let clamped = max(tasks[idx].bytesReceived, min(bytes, max(total, bytes)))
        tasks[idx].bytesReceived = clamped
        tasks[idx].updatedAt = Date()

        let now = Date()
        if let sample = speedSamples[id] {
            let dt = now.timeIntervalSince(sample.at)
            if dt >= 0.25 {
                let delta = Double(max(0, clamped - sample.bytes))
                let inst = delta / dt
                let ema = sample.ema == 0 ? inst : sample.ema * 0.6 + inst * 0.4
                speedSamples[id] = (now, clamped, ema)
                activeSpeeds[id] = ema
                if ema > 0, total > clamped {
                    activeETAs[id] = Double(total - clamped) / ema
                } else {
                    activeETAs[id] = nil
                }
            }
        } else {
            speedSamples[id] = (now, clamped, 0)
        }
    }

    private func updateTask(id: String, _ mutate: (inout DownloadTaskRecord) -> Void) {
        guard let idx = tasks.firstIndex(where: { $0.id == id }) else { return }
        mutate(&tasks[idx])
    }

    // MARK: - 持久化

    private func savePreferences() {
        if let data = try? JSONEncoder().encode(preferences) {
            UserDefaults.standard.set(data, forKey: preferencesKey)
        }
    }

    private func loadManifest() {
        guard let data = try? Data(contentsOf: Self.manifestURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard var decoded = try? decoder.decode([DownloadTaskRecord].self, from: data) else { return }
        // 重启后把此前进行中的任务平滑转为 paused，保留已落盘分片供一键继续
        for idx in decoded.indices where decoded[idx].status.isActive {
            decoded[idx].status = .paused
            decoded[idx].statusDetail = "应用重启后已暂停，点击继续"
        }
        tasks = decoded
    }

    private func saveManifest(force: Bool) {
        let now = Date()
        guard force || now.timeIntervalSince(lastManifestSaveAt) >= 1.5 else { return }
        lastManifestSaveAt = now
        let snapshot = tasks
        Task.detached(priority: .utility) {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            guard let data = try? encoder.encode(snapshot) else { return }
            try? data.write(to: Self.manifestURL, options: .atomic)
        }
    }

    // MARK: - 文件操作

    nonisolated private static func moveFile(from source: URL, to destination: URL) throws {
        let fm = FileManager.default
        try? fm.removeItem(at: destination)
        do {
            try fm.moveItem(at: source, to: destination)
        } catch {
            try fm.copyItem(at: source, to: destination)
            try? fm.removeItem(at: source)
        }
    }

    nonisolated private static func removeFiles(for record: DownloadTaskRecord) {
        let fm = FileManager.default
        if let videoURL = resolvedVideoURL(for: record) {
            #if os(macOS)
            try? fm.trashItem(at: videoURL, resultingItemURL: nil)
            #else
            try? fm.removeItem(at: videoURL)
            #endif
        }
        let pending = pendingRoot.appendingPathComponent(record.id, isDirectory: true)
        try? fm.removeItem(at: pending)
        let assets = assetsRoot.appendingPathComponent(record.id, isDirectory: true)
        try? fm.removeItem(at: assets)
    }
}
