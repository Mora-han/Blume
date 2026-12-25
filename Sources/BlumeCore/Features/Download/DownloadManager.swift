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
            .appendingPathComponent("Blume", isDirectory: true)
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

    nonisolated private static func isSafePathComponent(_ raw: String) -> Bool {
        guard !raw.isEmpty, raw != ".", raw != "..",
              !raw.contains("/"), !raw.contains("\\"), !raw.contains("\0") else {
            return false
        }
        return raw == (raw as NSString).lastPathComponent
    }

    nonisolated private static func safeChildURL(root: URL, component: String) -> URL? {
        guard isSafePathComponent(component) else { return nil }
        let base = root.standardizedFileURL.path
        let candidate = root.appendingPathComponent(component).standardizedFileURL
        guard candidate.path.hasPrefix(base.hasSuffix("/") ? base : base + "/") else { return nil }
        return candidate
    }

    nonisolated private static func safeTaskID(_ taskID: String) -> String {
        if isSafePathComponent(taskID) { return taskID }
        return DownloadFileNaming.sanitize(taskID)
    }

    nonisolated static func assetDir(for taskID: String) -> URL {
        let dir = assetsRoot.appendingPathComponent(safeTaskID(taskID), isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    nonisolated static func pendingDir(for taskID: String) -> URL {
        let dir = pendingRoot.appendingPathComponent(safeTaskID(taskID), isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    nonisolated static func resolvedVideoURL(for task: DownloadTaskRecord) -> URL? {
        guard let name = task.videoFileName,
              let url = safeChildURL(root: DownloadOptions.defaultOutputDirectory, component: name) else { return nil }
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    enum PlaybackSource: Sendable {
        case single(URL)
        case dual(video: URL, audio: URL?)
    }

    /// 解析本地可播源：已合流单文件 `.mp4` 优先；否则直接返回极速双轨（零拷贝 `AVMutableComposition` 秒开）。
    nonisolated static func resolvedPlaybackSource(for task: DownloadTaskRecord) -> PlaybackSource? {
        if let merged = resolvedVideoURL(for: task) {
            return .single(merged)
        }
        guard let dir = safeChildURL(root: assetsRoot, component: task.id) else { return nil }
        if let vName = task.videoTrackFileName,
           let vURL = safeChildURL(root: dir, component: vName),
           FileManager.default.fileExists(atPath: vURL.path) {
            let aURL: URL? = task.audioTrackFileName.flatMap { aName in
                guard let candidate = safeChildURL(root: dir, component: aName) else { return nil }
                return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
            }
            return .dual(video: vURL, audio: aURL)
        }
        return nil
    }

    nonisolated static func coverURL(for task: DownloadTaskRecord) -> URL? {
        guard task.hasCover,
              let dir = safeChildURL(root: assetsRoot, component: task.id) else { return nil }
        let url = dir.appendingPathComponent("cover.jpg")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    nonisolated static func danmakuXMLURL(for task: DownloadTaskRecord) -> URL? {
        guard task.hasDanmaku,
              let dir = safeChildURL(root: assetsRoot, component: task.id) else { return nil }
        let url = dir.appendingPathComponent("danmaku.xml")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    // MARK: - 内部运行态

    private let preferencesKey = "bili.download.preferences.v1"
    private let planner = DownloadPlanner()
    private var workers: [String: Task<Void, Never>] = [:]
    private var workerGenerations: [String: Int] = [:]
    private var speedSamples: [String: (at: Date, bytes: Int64, ema: Double)] = [:]
    private var lastProgressAt: [String: Date] = [:]
    private var activeHosts: [String: String] = [:]
    private var heartbeatTask: Task<Void, Never>?
    private var lastManifestSaveAt = Date.distantPast
    private var toastTask: Task<Void, Never>?
    private var exportingTaskIDs: Set<String> = []
    private var manifestLoadFailed = false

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
        return Self.resolvedPlaybackSource(for: record) != nil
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

        guard request.bvid.range(of: #"^BV[0-9A-Za-z]{10}$"#, options: .regularExpression) != nil else {
            return false
        }

        if let idx = tasks.firstIndex(where: { $0.id == request.taskID }) {
            let existing = tasks[idx]
            if existing.status == .completed, Self.resolvedPlaybackSource(for: existing) != nil {
                return false
            }
            if existing.status.isActive {
                return false
            }
            // 若重新入队时切换了清晰度 / 编码 / 音质，必须清空旧分片与进度，避免 Range 拼接损坏视频
            let profileChanged = existing.qualityID != effectiveQuality
                || existing.codecPreferenceRaw != effectiveCodec.rawValue
                || existing.audioID != effectiveAudio
            if profileChanged {
                let dir = Self.assetDir(for: existing.id)
                try? FileManager.default.removeItem(at: dir.appendingPathComponent("video.mp4"))
                try? FileManager.default.removeItem(at: dir.appendingPathComponent("audio.mp4"))
                tasks[idx].bytesReceived = 0
                tasks[idx].bytesTotal = 0
                tasks[idx].videoTotalBytes = 0
                tasks[idx].audioTotalBytes = 0
                tasks[idx].completedVideoChunks = []
                tasks[idx].completedAudioChunks = []
                tasks[idx].videoTrackFileName = nil
                tasks[idx].audioTrackFileName = nil
                tasks[idx].videoFileName = nil
                tasks[idx].resolvedCodecName = nil
            }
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

    /// 按需把极速双轨缓存无损合流导出为单个 `.mp4`（已导出过则直接复用）。
    func exportMP4(for task: DownloadTaskRecord) async throws -> URL {
        if let existing = Self.resolvedVideoURL(for: task) {
            return existing
        }
        guard !exportingTaskIDs.contains(task.id) else {
            throw DownloadError.muxFailed("该视频正在导出，请稍候")
        }
        guard case .dual(let vURL, let aURL) = Self.resolvedPlaybackSource(for: task) else {
            throw DownloadError.unknownResourceSize
        }
        exportingTaskIDs.insert(task.id)
        defer { exportingTaskIDs.remove(task.id) }
        let outputDir = DownloadOptions.defaultOutputDirectory
        var options = DownloadOptions()
        options.preferPassthrough = true
        let qualityObj = task.qualityID.map { qID in
            DownloadQuality(id: qID, name: task.qualityName ?? "qn \(qID)", detail: "", bandwidth: 0, estimatedSize: nil, codec: task.resolvedCodecName)
        }
        let baseName = DownloadFileNaming.render(
            template: options.fileNameTemplate,
            request: task.request,
            quality: qualityObj
        )
        let stagedURL = Self.pendingDir(for: task.id).appendingPathComponent("export-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: stagedURL) }
        showToastText("正在无损导出 MP4…")
        try await DownloadMuxer.mux(video: vURL, audio: aURL, to: stagedURL, options: options)
        let finalURL = DownloadFileNaming.uniqueURL(in: outputDir,
                                                    baseName: baseName,
                                                    pathExtension: "mp4",
                                                    overwrite: false)
        try Self.moveFile(from: stagedURL, to: finalURL)
        let fileSize = (try? finalURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? task.fileSize
        updateTask(id: task.id) {
            $0.videoFileName = finalURL.lastPathComponent
            $0.fileSize = fileSize
            $0.updatedAt = Date()
        }
        saveManifest(force: true)
        showToastText("已导出：\(finalURL.lastPathComponent)")
        return finalURL
    }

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
        let cdnPolicy = preferences.cdnPolicy
        let autoMuxMP4 = preferences.autoMuxMP4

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
                                 exportSidecars: exportSidecars,
                                 cdnPolicy: cdnPolicy,
                                 autoMuxMP4: autoMuxMP4)
            if self.workerGenerations[id] == gen {
                self.workers[id] = nil
                self.activeSpeeds[id] = nil
                self.activeETAs[id] = nil
                self.speedSamples[id] = nil
                self.lastProgressAt[id] = nil
                self.activeHosts[id] = nil
                if self.workers.isEmpty {
                    self.heartbeatTask?.cancel()
                    self.heartbeatTask = nil
                }
                self.saveManifest(force: true)
                self.pumpQueue()
            }
        }
        workers[id] = task
        ensureHeartbeatRunning()
    }

    /// 0.5s 心跳：若某条任务超过 1.5s 未收到任何新字节，立刻将速度清零并提示真实等待状态，
    /// 绝不把上一瞬间的峰值速度（如 95 MB/s）永久冻死在界面上。
    private func ensureHeartbeatRunning() {
        guard heartbeatTask == nil else { return }
        heartbeatTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled else { return }
                guard !self.workers.isEmpty else {
                    self.heartbeatTask = nil
                    return
                }
                let now = Date()
                for idx in self.tasks.indices where self.tasks[idx].status == .downloading {
                    let id = self.tasks[idx].id
                    guard let last = self.lastProgressAt[id] else { continue }
                    let idle = now.timeIntervalSince(last)
                    if idle >= 1.5 {
                        self.activeSpeeds[id] = nil
                        self.activeETAs[id] = nil
                        let host = self.activeHosts[id] ?? "-"
                        self.tasks[idx].statusDetail = "等待 \(host) 响应（\(Int(idle))s），卡顿 8s 将自动切换节点…"
                    }
                }
            }
        }
    }

    private func cancelWorker(id: String) {
        workerGenerations[id] = (workerGenerations[id] ?? 0) &+ 1
        workers[id]?.cancel()
        workers[id] = nil
    }

    private func runWorker(snapshot: DownloadTaskRecord,
                           generation gen: Int,
                           allowsCellular: Bool,
                           exportSidecars: Bool,
                           cdnPolicy: DownloadCDNPolicy,
                           autoMuxMP4: Bool) async {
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
        options.cdnPolicy = cdnPolicy
        options = options.normalized()

        do {
            // 1) 单次 playurl 解析（直接按 PiliPlus CDN 策略重排并过滤 PCDN，零 HEAD 探测、零测速等待）
            let plan = try await planner.plan(for: snapshot.request, options: options)
            guard !Task.isCancelled, workerGenerations[id] == gen else { return }

            let qualityObj = plan.qualities.first { $0.id == plan.video.id }
            let qualityName = qualityObj?.name ?? "qn \(plan.video.id)"
            let codecName = DownloadPlanner.codecLabel(plan.video.codecs)
            let audioName = plan.audio.flatMap { a in plan.audioOptions.first { $0.id == a.id }?.name }
            let audioStream = options.muxAudio ? plan.audio : nil
            let activeHost = plan.video.urls.first?.host?.replacingOccurrences(of: ".bilivideo.com", with: "") ?? "-"

            updateTask(id: id) {
                $0.qualityID = plan.video.id
                $0.qualityName = qualityName
                $0.resolvedCodecName = codecName
                $0.resolvedAudioName = audioName
                $0.status = .downloading
                $0.statusDetail = "线路 \(cdnPolicy.shortName) · \(activeHost)"
                $0.updatedAt = Date()
            }
            saveManifest(force: true)

            // 2) 伴生资源（默认仅封面；弹幕/字幕按需并发拉取）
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

            // 3) PiliPlus 极速双轨长连接直写（直接落盘至 assets/<taskID>/，无 temp 拷贝、精确字节断点续传）
            final class DualProgressState: @unchecked Sendable {
                private let lock = NSLock()
                var videoBytes: Int64 = 0
                var videoTotal: Int64
                var audioBytes: Int64 = 0
                var audioTotal: Int64
                let expectsAudio: Bool

                init(videoTotal: Int64, audioTotal: Int64, expectsAudio: Bool) {
                    self.videoTotal = videoTotal
                    self.audioTotal = audioTotal
                    self.expectsAudio = expectsAudio
                }

                private func mergedLocked() -> (bytes: Int64, total: Int64) {
                    let totalKnown = videoTotal > 0 && (!expectsAudio || audioTotal > 0)
                    return (videoBytes + audioBytes, totalKnown ? (videoTotal + audioTotal) : 0)
                }

                func updateVideo(bytes: Int64, total: Int64) -> (bytes: Int64, total: Int64) {
                    lock.withLock {
                        videoBytes = bytes
                        if total > 0 { videoTotal = total }
                        return mergedLocked()
                    }
                }

                func updateAudio(bytes: Int64, total: Int64) -> (bytes: Int64, total: Int64) {
                    lock.withLock {
                        audioBytes = bytes
                        if total > 0 { audioTotal = total }
                        return mergedLocked()
                    }
                }
            }

            let progressState = DualProgressState(videoTotal: snapshot.videoTotalBytes,
                                                  audioTotal: snapshot.audioTotalBytes,
                                                  expectsAudio: audioStream != nil)
            let credentials = DownloadCredentials.current
            let videoTrackURL = assetDir.appendingPathComponent("video.mp4")
            let audioTrackURL = assetDir.appendingPathComponent("audio.mp4")

            async let videoDownload: Int64 = DirectStreamDownloader.download(
                urls: plan.video.urls,
                to: videoTrackURL,
                expectedTotal: snapshot.videoTotalBytes,
                credentials: credentials,
                allowsCellular: allowsCellular,
                onHostChanged: { [weak self] host in
                    Task { @MainActor [weak self] in
                        guard let self, self.workerGenerations[id] == gen else { return }
                        self.activeHosts[id] = host
                        self.updateTask(id: id) {
                            if $0.status == .downloading {
                                $0.statusDetail = "线路 \(cdnPolicy.shortName) · \(host)"
                            }
                        }
                    }
                }
            ) { [weak self] bytes, total in
                let merged = progressState.updateVideo(bytes: bytes, total: total)
                Task { @MainActor [weak self] in
                    self?.recordProgress(id: id, generation: gen, bytes: merged.bytes, total: merged.total)
                }
            }

            async let audioDownload: Int64 = {
                guard let audio = audioStream else { return 0 }
                return try await DirectStreamDownloader.download(
                    urls: audio.urls,
                    to: audioTrackURL,
                    expectedTotal: snapshot.audioTotalBytes,
                    credentials: credentials,
                    allowsCellular: allowsCellular
                ) { [weak self] bytes, total in
                    let merged = progressState.updateAudio(bytes: bytes, total: total)
                    Task { @MainActor [weak self] in
                        self?.recordProgress(id: id, generation: gen, bytes: merged.bytes, total: merged.total)
                    }
                }
            }()

            let (videoSize, audioSize) = try await (videoDownload, audioDownload)
            guard !Task.isCancelled, workerGenerations[id] == gen else { return }
            let totalBytes = videoSize + audioSize

            // 4) 默认直接完成（0 秒合流等待、省 50% 磁盘写）；仅开启 autoMuxMP4 时顺手无损封装单文件
            var mergedFileName: String?
            if autoMuxMP4 {
                updateTask(id: id) {
                    $0.status = .muxing
                    $0.statusDetail = "正在无损合流…"
                    $0.bytesReceived = totalBytes
                    $0.bytesTotal = totalBytes
                    $0.videoTotalBytes = videoSize
                    $0.audioTotalBytes = audioSize
                    $0.updatedAt = Date()
                }
                let stagedOutput = pendingDir.appendingPathComponent("\(baseName).mp4")
                try await DownloadMuxer.mux(video: videoTrackURL,
                                            audio: audioStream != nil ? audioTrackURL : nil,
                                            to: stagedOutput,
                                            options: options)
                guard !Task.isCancelled, workerGenerations[id] == gen else { return }
                let finalURL = DownloadFileNaming.uniqueURL(in: outputDir,
                                                            baseName: baseName,
                                                            pathExtension: "mp4",
                                                            overwrite: false)
                try Self.moveFile(from: stagedOutput, to: finalURL)
                mergedFileName = finalURL.lastPathComponent
                // 先把合流后的文件名落盘，再清理分离轨，避免中断导致成片孤儿化与源轨丢失
                updateTask(id: id) {
                    $0.videoFileName = mergedFileName
                    $0.videoTrackFileName = nil
                    $0.audioTrackFileName = nil
                    $0.updatedAt = Date()
                }
                saveManifest(force: true)
                try? FileManager.default.removeItem(at: videoTrackURL)
                try? FileManager.default.removeItem(at: audioTrackURL)
            }

            // 5) 等待伴生资源并写入 meta.json
            let hasCover = await coverTask
            let hasDanmaku = await danmakuTask
            let (chapters, subtitles) = await metaSubTask

            // 若用户开启「同步导出到视频旁」，把 .ass / .srt 复制到默认输出目录
            if exportSidecars {
                let videoStem = mergedFileName.map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent } ?? baseName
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
            try? FileManager.default.removeItem(at: pendingDir)

            let finalSize: Int64
            if let mergedFileName {
                let mergedURL = outputDir.appendingPathComponent(mergedFileName)
                finalSize = (try? mergedURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? totalBytes
            } else {
                finalSize = totalBytes
            }
            let now = Date()
            updateTask(id: id) {
                $0.status = .completed
                $0.statusDetail = nil
                $0.videoFileName = mergedFileName
                $0.videoTrackFileName = mergedFileName == nil ? "video.mp4" : nil
                $0.audioTrackFileName = (mergedFileName == nil && audioStream != nil) ? "audio.mp4" : nil
                $0.fileSize = finalSize
                $0.videoTotalBytes = videoSize
                $0.audioTotalBytes = audioSize
                $0.bytesReceived = totalBytes
                $0.bytesTotal = totalBytes
                $0.hasCover = hasCover
                $0.hasDanmaku = hasDanmaku
                $0.subtitles = subtitles
                $0.chapters = chapters
                $0.completedVideoChunks = []
                $0.completedAudioChunks = []
                $0.updatedAt = now
                $0.completedAt = now
            }
            AppLog.player.info("极速缓存完成：\(snapshot.request.bvid) cid=\(snapshot.request.cid) qn=\(plan.video.id) host=\(activeHost) size=\(finalSize) autoMux=\(autoMuxMP4)")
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
        if total > 0 {
            tasks[idx].bytesTotal = max(total, bytes)
        }
        let clamped = max(0, min(bytes, max(tasks[idx].bytesTotal, bytes)))
        let now = Date()
        let grew = clamped > tasks[idx].bytesReceived
        tasks[idx].bytesReceived = clamped
        tasks[idx].updatedAt = now
        if grew || lastProgressAt[id] == nil {
            lastProgressAt[id] = now
            if let host = activeHosts[id] {
                tasks[idx].statusDetail = "线路 \(preferences.cdnPolicy.shortName) · \(host)"
            }
        }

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
        guard var decoded = try? decoder.decode([DownloadTaskRecord].self, from: data) else {
            let stamp = Int(Date().timeIntervalSince1970)
            let backupURL = Self.storageRoot.appendingPathComponent("manifest.corrupt-\(stamp).json")
            try? FileManager.default.copyItem(at: Self.manifestURL, to: backupURL)
            manifestLoadFailed = true
            AppLog.player.error("下载清单解析失败，已备份至 \(backupURL.lastPathComponent)")
            return
        }
        // 重启后把此前进行中的任务平滑转为 paused，保留已落盘分片供一键继续
        for idx in decoded.indices where decoded[idx].status.isActive {
            decoded[idx].status = .paused
            decoded[idx].statusDetail = "应用重启后已暂停，点击继续"
        }
        tasks = decoded
    }

    private func saveManifest(force: Bool) {
        if manifestLoadFailed {
            manifestLoadFailed = false
        }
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
        if let pending = safeChildURL(root: pendingRoot, component: record.id) {
            try? fm.removeItem(at: pending)
        }
        if let assets = safeChildURL(root: assetsRoot, component: record.id) {
            try? fm.removeItem(at: assets)
        }
    }
}
