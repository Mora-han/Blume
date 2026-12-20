import AVFoundation
import AVKit
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// 独立遗留文件条目（兼容展示此前未写入 manifest 的纯 MP4 文件）。
struct OfflineVideoItem: Identifiable, Hashable {
    let url: URL
    let title: String
    let fileSize: Int64
    let modifiedAt: Date
    var id: URL { url }
}

private enum OfflinePlayTarget: Identifiable {
    case managed(DownloadTaskRecord, DownloadManager.PlaybackSource)
    case legacy(OfflineVideoItem)

    var id: String {
        switch self {
        case .managed(let task, _): return "managed:\(task.id)"
        case .legacy(let item): return "legacy:\(item.url.path)"
        }
    }
}

/// 「我的 → 离线缓存」升级版：**完整下载中心**（正在下载 / 已完成 + 并发控制 + 断点续传 + `.ass` 弹幕与 `.srt` 字幕导出 + 离线弹幕/字幕/章节播放器）。
struct OfflineCacheView: View {
    @ObservedObject private var manager = DownloadManager.shared
    @State private var tab: CenterTab = .completed
    @State private var legacyItems: [OfflineVideoItem] = []
    @State private var playingTarget: OfflinePlayTarget?
    @State private var showClearConfirm = false
    @State private var actionNotice: String?

    private enum CenterTab: Int, CaseIterable, Identifiable {
        case active = 0
        case completed = 1
        var id: Int { rawValue }
    }

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()

    private var activeTasks: [DownloadTaskRecord] { manager.activeTasks }
    private var completedTasks: [DownloadTaskRecord] { manager.completedTasks }
    private var totalLegacyBytes: Int64 { legacyItems.reduce(0) { $0 + $1.fileSize } }
    private var totalCompletedBytes: Int64 { manager.totalCompletedBytes + totalLegacyBytes }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                headerBar

                if tab == .active {
                    activeSection
                } else {
                    completedSection
                }
            }
            .contentWidth()
            #if os(iOS)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            #else
            .padding(20)
            #endif
        }
        .overlay(alignment: .bottom) {
            if let text = actionNotice {
                Text(text)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .biliGlass(Capsule(), interactive: false)
                    .padding(.bottom, 18)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .feedRefreshable { await refreshLegacyFiles() }
        .task {
            if !activeTasks.isEmpty {
                tab = .active
            }
            await refreshLegacyFiles()
        }
        .confirmationDialog("清空全部已完成下载？",
                            isPresented: $showClearConfirm,
                            titleVisibility: .visible) {
            Button("全部删除（\(DownloadFormat.size(totalCompletedBytes))）", role: .destructive) {
                clearAllCompleted()
            }
            Button("取消", role: .cancel) {}
        }
        #if os(iOS)
        .fullScreenCover(item: $playingTarget) { target in
            OfflineNativePlayer(target: target)
                .ignoresSafeArea()
        }
        #else
        .sheet(item: $playingTarget) { target in
            OfflineNativePlayer(target: target)
                .frame(minWidth: 820, minHeight: 500)
        }
        #endif
    }

    // MARK: - 顶部控制栏

    private var headerBar: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Picker("下载列表", selection: $tab) {
                    Text(activeTasks.isEmpty ? "正在下载" : "正在下载（\(activeTasks.count)）")
                        .tag(CenterTab.active)
                    let doneCount = completedTasks.count + legacyItems.count
                    Text(doneCount == 0 ? "已完成" : "已完成（\(doneCount)）")
                        .tag(CenterTab.completed)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 320)

                Spacer()

                Menu {
                    if !activeTasks.isEmpty {
                        Button("全部开始 / 恢复", systemImage: "play.fill") {
                            manager.resumeAll()
                        }
                        Button("全部暂停", systemImage: "pause.fill") {
                            manager.pauseAll()
                        }
                        Divider()
                    }
                    Menu("CDN 线路（当前：\(manager.preferences.cdnPolicy.shortName)）") {
                        ForEach(DownloadCDNPolicy.allCases) { policy in
                            Button {
                                manager.preferences.cdnPolicy = policy
                            } label: {
                                if manager.preferences.cdnPolicy == policy {
                                    Label(policy.displayName, systemImage: "checkmark")
                                } else {
                                    Text(policy.displayName)
                                }
                            }
                        }
                    }
                    Menu("同时下载任务数（当前 \(manager.preferences.maxConcurrentTasks)）") {
                        ForEach(1...4, id: \.self) { count in
                            Button {
                                manager.preferences.maxConcurrentTasks = count
                            } label: {
                                if manager.preferences.maxConcurrentTasks == count {
                                    Label("\(count) 个并发任务", systemImage: "checkmark")
                                } else {
                                    Text("\(count) 个并发任务")
                                }
                            }
                        }
                    }
                    Toggle("下载后自动合流为单个 MP4", isOn: $manager.preferences.autoMuxMP4)
                    #if os(iOS)
                    Toggle("允许蜂窝网络下载", isOn: $manager.preferences.allowsCellular)
                    #endif
                    Toggle("同步导出 .ass / .srt 到视频旁", isOn: $manager.preferences.exportSidecarsBesideVideo)
                    if (completedTasks.count + legacyItems.count) > 0 {
                        Divider()
                        Button("清空已完成缓存", systemImage: "trash", role: .destructive) {
                            showClearConfirm = true
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                        .frame(width: 34, height: 34)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("下载中心设置")
            }

            HStack(spacing: 12) {
                if tab == .active {
                    if manager.totalActiveSpeed > 0 {
                        Label("总速度 \(DownloadFormat.speed(manager.totalActiveSpeed)) · 运行中 \(manager.runningCount)/\(manager.preferences.maxConcurrentTasks)",
                              systemImage: "arrow.down.circle.fill")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Color.accentColor)
                            .monospacedDigit()
                    } else {
                        Label("并发上限 \(manager.preferences.maxConcurrentTasks) · 支持断点续传",
                              systemImage: "internaldrive")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Label("已缓存 \(completedTasks.count + legacyItems.count) 个视频 · 共 \(DownloadFormat.size(totalCompletedBytes))",
                          systemImage: "internaldrive")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Spacer()
            }
            .padding(.horizontal, 2)
        }
    }

    // MARK: - 正在下载队列

    @ViewBuilder
    private var activeSection: some View {
        if activeTasks.isEmpty {
            ContentUnavailableView(
                "当前没有下载任务",
                systemImage: "arrow.down.circle",
                description: Text("在任意视频详情页点击「下载」，或在收藏夹/稍后再看一键缓存")
            )
            .frame(maxWidth: .infinity)
            .padding(.vertical, 64)
        } else {
            LazyVStack(spacing: 10) {
                ForEach(activeTasks) { task in
                    activeTaskRow(task)
                }
            }
        }
    }

    private func activeTaskRow(_ task: DownloadTaskRecord) -> some View {
        HStack(spacing: 12) {
            thumbnailView(for: task)

            VStack(alignment: .leading, spacing: 5) {
                Text(task.request.displayName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)

                HStack(spacing: 6) {
                    tagChip(task.status.label, color: statusColor(task.status))
                    if let q = task.qualityName { tagChip(q, color: .secondary) }
                    if let c = task.resolvedCodecName { tagChip(c, color: .secondary) }
                    if task.includeDanmaku { tagChip("弹幕", color: .blue) }
                    if task.includeSubtitles { tagChip("字幕", color: .purple) }
                }

                ProgressView(value: task.fraction)
                    .progressViewStyle(.linear)

                HStack(spacing: 8) {
                    if task.bytesTotal > 0 {
                        Text("\(DownloadFormat.size(task.bytesReceived)) / \(DownloadFormat.size(task.bytesTotal))")
                    } else {
                        Text(task.statusDetail ?? task.status.label)
                    }
                    if task.status == .downloading, let speed = manager.activeSpeeds[task.id] {
                        Text(DownloadFormat.speed(speed))
                        if let eta = manager.activeETAs[task.id] {
                            Text(DownloadFormat.remaining(eta))
                        }
                    }
                    Spacer()
                    Text("\(Int((task.fraction * 100).rounded()))%")
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)

                if task.status == .downloading, let detail = task.statusDetail, !detail.isEmpty {
                    Text(detail)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }

            VStack(spacing: 6) {
                if task.status.isActive {
                    Button {
                        manager.pause(id: task.id)
                    } label: {
                        Image(systemName: "pause.fill")
                            .frame(width: 32, height: 32)
                            .background(Color.primary.opacity(0.08), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("暂停")
                } else {
                    Button {
                        manager.resume(id: task.id)
                    } label: {
                        Image(systemName: "play.fill")
                            .frame(width: 32, height: 32)
                            .background(Color.accentColor.opacity(0.16), in: Circle())
                            .foregroundStyle(Color.accentColor)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("继续")
                }

                Button {
                    manager.deleteTask(id: task.id)
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("删除任务")
            }
        }
        .padding(12)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    // MARK: - 已完成离线列表

    @ViewBuilder
    private var completedSection: some View {
        if completedTasks.isEmpty && legacyItems.isEmpty {
            ContentUnavailableView(
                "暂无离线缓存视频",
                systemImage: "arrow.down.circle",
                description: Text("在任意视频详情页点击「下载」缓存后，可在这里随时离线观看")
            )
            .frame(maxWidth: .infinity)
            .padding(.vertical, 64)
        } else {
            LazyVStack(spacing: 10) {
                ForEach(completedTasks) { task in
                    completedTaskRow(task)
                }
                ForEach(legacyItems) { item in
                    legacyRow(item)
                }
            }
        }
    }

    private func completedTaskRow(_ task: DownloadTaskRecord) -> some View {
        HStack(spacing: 12) {
            Button {
                if let source = DownloadManager.resolvedPlaybackSource(for: task) {
                    playingTarget = .managed(task, source)
                } else {
                    showNotice("缓存文件已被移动或删除")
                }
            } label: {
                HStack(spacing: 12) {
                    thumbnailView(for: task)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(task.request.displayName)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)

                        HStack(spacing: 6) {
                            if let owner = task.request.ownerName, !owner.isEmpty {
                                Text(owner).lineLimit(1)
                            }
                            if let q = task.qualityName { tagChip(q, color: .secondary) }
                            if let c = task.resolvedCodecName { tagChip(c, color: .secondary) }
                            if task.hasDanmaku { tagChip("弹幕", color: .blue) }
                            if !task.subtitles.isEmpty { tagChip("字幕", color: .purple) }
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)

                        HStack(spacing: 10) {
                            Text(DownloadFormat.size(task.fileSize))
                            Text(Self.dateFormatter.string(from: task.completedAt ?? task.updatedAt))
                            if task.lastPlaybackSeconds >= 5 {
                                Text("看到 \(Formatters.duration(Int(task.lastPlaybackSeconds)))")
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Menu {
                if let videoURL = DownloadManager.resolvedVideoURL(for: task) {
                    ShareLink(item: videoURL) {
                        Label("分享 / 导出视频 MP4", systemImage: "square.and.arrow.up")
                    }
                    Button(revealTitle, systemImage: "folder") {
                        reveal(videoURL)
                    }
                } else if task.videoTrackFileName != nil {
                    Button("导出为单个 MP4", systemImage: "square.and.arrow.up") {
                        Task {
                            do {
                                let exported = try await manager.exportMP4(for: task)
                                reveal(exported)
                            } catch {
                                showNotice("导出失败：\(error.localizedDescription)")
                            }
                        }
                    }
                }
                if task.hasDanmaku, let assURL = manager.exportASSURL(for: task) {
                    Divider()
                    ShareLink(item: assURL) {
                        Label("导出 .ass 弹幕（IINA/VLC/Infuse）", systemImage: "text.bubble")
                    }
                    #if os(macOS)
                    Button("在访达显示 .ass 弹幕", systemImage: "doc.text") {
                        reveal(assURL)
                    }
                    #endif
                }
                if !task.subtitles.isEmpty {
                    Divider()
                    ForEach(task.subtitles) { sub in
                        if let srtURL = manager.exportSRTURL(for: task, subtitle: sub) {
                            ShareLink(item: srtURL) {
                                Label("导出 .srt 字幕（\(sub.lanDoc)）", systemImage: "captions.bubble")
                            }
                        }
                    }
                }
                Divider()
                Button("删除离线缓存", systemImage: "trash", role: .destructive) {
                    if case .managed(let current, _) = playingTarget, current.id == task.id {
                        playingTarget = nil
                    }
                    withAnimation(.snappy(duration: 0.2)) {
                        manager.deleteTask(id: task.id)
                    }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .frame(width: 34, height: 34)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("更多操作")
        }
        .padding(12)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func legacyRow(_ item: OfflineVideoItem) -> some View {
        HStack(spacing: 12) {
            Button {
                playingTarget = .legacy(item)
            } label: {
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color.accentColor.opacity(0.14))
                            .frame(width: 84, height: 52)
                        Image(systemName: "play.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                        HStack(spacing: 10) {
                            Text(DownloadFormat.size(item.fileSize))
                            Text(Self.dateFormatter.string(from: item.modifiedAt))
                            tagChip("本地文件", color: .secondary)
                        }
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                deleteLegacy(item)
            } label: {
                Image(systemName: "trash")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(width: 34, height: 34)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("删除 \(item.title)")
        }
        .padding(12)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    // MARK: - 视觉辅助

    @ViewBuilder
    private func thumbnailView(for task: DownloadTaskRecord) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.accentColor.opacity(0.14))
            if let coverFile = DownloadManager.coverURL(for: task),
               let img = loadLocalImage(coverFile) {
                img
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else if let remote = task.request.coverURL, !remote.isEmpty,
                      let remoteURL = Formatters.https(remote) {
                RemoteImage(url: remoteURL, variant: .card)
            } else {
                Image(systemName: "play.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
            }
        }
        .frame(width: 88, height: 54)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func loadLocalImage(_ url: URL) -> Image? {
        #if os(macOS)
        guard let ns = NSImage(contentsOf: url) else { return nil }
        return Image(nsImage: ns)
        #else
        guard let ui = UIImage(contentsOfFile: url.path) else { return nil }
        return Image(uiImage: ui)
        #endif
    }

    private func tagChip(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.12), in: Capsule(style: .continuous))
    }

    private func statusColor(_ status: DownloadTaskStatus) -> Color {
        switch status {
        case .completed: return .green
        case .failed: return .orange
        case .paused: return .secondary
        case .queued, .preparing, .downloading, .muxing: return .accentColor
        }
    }

    private var revealTitle: String {
        #if os(macOS)
        "在访达中显示"
        #else
        "在「文件」中查看"
        #endif
    }

    private func reveal(_ url: URL) {
        #if os(macOS)
        NSWorkspace.shared.activateFileViewerSelecting([url])
        #else
        let folder = url.deletingLastPathComponent()
        let encoded = folder.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? folder.path
        if let filesURL = URL(string: "shareddocuments://\(encoded)") {
            UIApplication.shared.open(filesURL)
        }
        #endif
    }

    private func showNotice(_ text: String) {
        withAnimation(.snappy(duration: 0.2)) { actionNotice = text }
        Task {
            try? await Task.sleep(for: .seconds(2.2))
            withAnimation(.snappy(duration: 0.2)) {
                if actionNotice == text { actionNotice = nil }
            }
        }
    }

    // MARK: - 遗留纯 MP4 发现与清理

    private func refreshLegacyFiles() async {
        let dir = DownloadOptions.defaultOutputDirectory
        let managedNames = Set(manager.tasks.compactMap(\.videoFileName))
        let list = await Task.detached(priority: .userInitiated) { () -> [OfflineVideoItem] in
            let fm = FileManager.default
            guard let urls = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else {
                return []
            }
            let mediaExts: Set<String> = ["mp4", "mov", "m4v"]
            return urls.compactMap { url in
                guard mediaExts.contains(url.pathExtension.lowercased()),
                      !managedNames.contains(url.lastPathComponent) else { return nil }
                let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                return OfflineVideoItem(
                    url: url,
                    title: url.deletingPathExtension().lastPathComponent,
                    fileSize: Int64(values?.fileSize ?? 0),
                    modifiedAt: values?.contentModificationDate ?? .distantPast
                )
            }.sorted { $0.modifiedAt > $1.modifiedAt }
        }.value
        withAnimation(.snappy(duration: 0.2)) {
            legacyItems = list
        }
    }

    private func deleteLegacy(_ item: OfflineVideoItem) {
        let url = item.url
        Task {
            let err = await Task.detached(priority: .userInitiated) { () -> String? in
                do {
                    #if os(macOS)
                    try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                    #else
                    try FileManager.default.removeItem(at: url)
                    #endif
                    return nil
                } catch {
                    return error.localizedDescription
                }
            }.value
            if let err {
                showNotice("删除失败：\(err)")
                return
            }
            if case .legacy(let current) = playingTarget, current.id == item.id {
                playingTarget = nil
            }
            withAnimation(.snappy(duration: 0.2)) {
                legacyItems.removeAll { $0.id == item.id }
            }
        }
    }

    private func clearAllCompleted() {
        manager.clearCompleted()
        let targets = legacyItems
        Task {
            await Task.detached(priority: .userInitiated) {
                for item in targets {
                    #if os(macOS)
                    try? FileManager.default.trashItem(at: item.url, resultingItemURL: nil)
                    #else
                    try? FileManager.default.removeItem(at: item.url)
                    #endif
                }
            }.value
            withAnimation(.snappy(duration: 0.2)) {
                legacyItems.removeAll()
            }
        }
    }
}

// MARK: - 离线原生播放器（100% 复用在线播放器的 PlayerSurfaceView / IOSPlayerSurface UI）

private struct OfflineNativePlayer: View {
    let target: OfflinePlayTarget

    @Environment(\.dismiss) private var dismiss
    @AppStorage("danmakuEnabled") private var danmakuEnabled = true
    @AppStorage("danmakuOpacity") private var danmakuOpacity = DanmakuSettings.default.opacity
    @AppStorage("danmakuFontScale") private var danmakuFontScale = DanmakuSettings.default.fontScale
    @AppStorage("danmakuFullscreenScale") private var danmakuFullscreenScale = DanmakuSettings.default.fullscreenScale
    @AppStorage("danmakuDisplayArea") private var danmakuDisplayArea = DanmakuSettings.default.displayArea.rawValue
    @AppStorage("danmakuShowsFloating") private var danmakuShowsFloating = DanmakuSettings.default.showsFloating
    @AppStorage("danmakuShowsTop") private var danmakuShowsTop = DanmakuSettings.default.showsTop
    @AppStorage("danmakuShowsBottom") private var danmakuShowsBottom = DanmakuSettings.default.showsBottom
    @AppStorage("danmakuAllowsOverlap") private var danmakuAllowsOverlap = DanmakuSettings.default.allowsOverlap

    @State private var player: AVPlayer?
    @State private var speed: Float = 1
    @State private var rateBeforeHold: Float = 1
    @State private var wasPlayingBeforeHold = false
    @State private var danmakuEngine = DanmakuEngine()
    @State private var hasDanmaku = false
    @State private var danmakuHeatmap: [CGFloat] = []
    @State private var subtitleTracks: [VideoSubtitleTrack] = []
    @State private var currentSubtitleId: String?
    @State private var subtitleCues: [VideoSubtitleCue] = []
    @State private var chapters: [VideoChapter] = []
    @State private var qualities: [PlayerController.Quality] = []
    @State private var currentQualityId: Int?
    @State private var posterURL: URL?
    @State private var timeObserver: Any?

    private var managedTask: DownloadTaskRecord? {
        if case .managed(let task, _) = target { return task }
        return nil
    }

    private var danmakuSettings: DanmakuSettings {
        DanmakuSettings(opacity: danmakuOpacity,
                        fontScale: danmakuFontScale,
                        fullscreenScale: danmakuFullscreenScale,
                        displayArea: DanmakuDisplayArea(rawValue: danmakuDisplayArea) ?? .full,
                        showsFloating: danmakuShowsFloating,
                        showsTop: danmakuShowsTop,
                        showsBottom: danmakuShowsBottom,
                        allowsOverlap: danmakuAllowsOverlap)
    }

    var body: some View {
        ZStack {
            Color.black

            if let player {
                #if os(macOS)
                PlayerSurfaceView(player: player,
                                  engine: hasDanmaku ? danmakuEngine : nil,
                                  danmakuEnabled: hasDanmaku && danmakuEnabled,
                                  danmakuSettings: danmakuSettings,
                                  controls: macControls)
                #else
                IOSPlayerSurface(player: player,
                                 engine: hasDanmaku ? danmakuEngine : nil,
                                 danmakuEnabled: hasDanmaku && danmakuEnabled,
                                 danmakuSettings: danmakuSettings,
                                 config: iosControls,
                                 posterURL: posterURL)
                #endif
            }

            // 简洁返回/关闭按钮 + 离线标题（放在左上角，与控制栏互不遮挡）
            VStack {
                HStack(spacing: 10) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 34)
                            .biliGlass(Circle(), interactive: true)
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityLabel("关闭播放器")

                    if let task = managedTask {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.down.circle.fill")
                                .font(.caption2)
                                .foregroundStyle(.green)
                            Text(task.request.displayName)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .biliGlass(Capsule(), interactive: false)
                    } else if case .legacy(let item) = target {
                        Text(item.title)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .biliGlass(Capsule(), interactive: false)
                    }

                    Spacer()
                }
                .padding(.horizontal, 16)
                #if os(iOS)
                .padding(.top, 52)
                #else
                .padding(.top, 14)
                #endif
                Spacer()
            }
        }
        .background(Color.black)
        .onAppear(perform: setup)
        .onDisappear(perform: teardown)
    }

    // MARK: - 复用在线控制栏配置

    #if os(macOS)
    private var macControls: PlayerBarConfig {
        var config = PlayerBarConfig()
        config.isLive = false
        config.speed = speed
        config.danmakuEnabled = hasDanmaku ? danmakuEnabled : nil
        config.qualities = qualities
        config.currentQualityId = currentQualityId
        config.onTogglePlay = { togglePlay() }
        config.onSeek = { seek(to: $0) }
        config.onSkip = { skip(by: $0) }
        config.onToggleDanmaku = { danmakuEnabled.toggle() }
        config.onSelectQuality = { _ in }
        config.onSetSpeed = { setSpeed($0) }
        return config
    }
    #else
    private var iosControls: IOSPlayerSurfaceConfig {
        var config = IOSPlayerSurfaceConfig()
        config.isLive = false
        config.speed = speed
        config.danmakuEnabled = hasDanmaku ? danmakuEnabled : nil
        config.qualities = qualities
        config.currentQualityId = currentQualityId
        config.subtitles = subtitleTracks
        config.currentSubtitleId = currentSubtitleId
        config.subtitleCues = subtitleCues
        config.chapters = chapters
        config.danmakuHeatmap = danmakuHeatmap
        config.onSelectSubtitle = { selectSubtitle($0) }
        config.onTogglePlay = { togglePlay() }
        config.onSeek = { seek(to: $0) }
        config.onToggleDanmaku = { danmakuEnabled.toggle() }
        config.onSelectQuality = { _ in }
        config.onSetSpeed = { setSpeed($0) }
        config.onBeginHoldFastForward = { beginHoldFastForward() }
        config.onEndHoldFastForward = { endHoldFastForward() }
        return config
    }
    #endif

    // MARK: - 本地播放控制

    private func togglePlay() {
        guard let player else { return }
        if player.timeControlStatus == .paused {
            player.playImmediately(atRate: speed)
        } else {
            player.pause()
        }
    }

    private func seek(to seconds: Double) {
        guard let player, seconds.isFinite else { return }
        let target = CMTime(seconds: max(seconds, 0), preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: CMTime(seconds: 0.25, preferredTimescale: 600),
                    toleranceAfter: CMTime(seconds: 0.25, preferredTimescale: 600))
    }

    private func skip(by seconds: Double) {
        guard let player else { return }
        let cur = player.currentTime().seconds
        guard cur.isFinite else { return }
        seek(to: max(cur + seconds, 0))
    }

    private func setSpeed(_ newSpeed: Float) {
        speed = newSpeed
        guard let player else { return }
        player.biliDefaultRate = newSpeed
        if player.timeControlStatus != .paused {
            player.rate = newSpeed
        }
    }

    private func beginHoldFastForward() {
        guard let player else { return }
        rateBeforeHold = speed
        wasPlayingBeforeHold = player.timeControlStatus != .paused
        player.rate = 2.0
    }

    private func endHoldFastForward() {
        guard let player else { return }
        if wasPlayingBeforeHold {
            player.rate = rateBeforeHold
        } else {
            player.pause()
        }
    }

    private func selectSubtitle(_ track: VideoSubtitleTrack?) {
        guard let track else {
            currentSubtitleId = nil
            subtitleCues = []
            return
        }
        currentSubtitleId = track.id
        let localURL = track.url
        Task.detached(priority: .userInitiated) {
            guard let data = try? Data(contentsOf: localURL),
                  let cues = try? JSONDecoder().decode([VideoSubtitleCue].self, from: data) else { return }
            await MainActor.run {
                if currentSubtitleId == track.id {
                    subtitleCues = cues
                }
            }
        }
    }

    // MARK: - 初始化与清理

    private func setup() {
        PlayerController.shared.pauseIfPlaying()
        let avPlayer = AVPlayer()
        avPlayer.biliDefaultRate = speed
        player = avPlayer

        switch target {
        case .legacy(let item):
            avPlayer.replaceCurrentItem(with: AVPlayerItem(url: item.url))
            avPlayer.play()
        case .managed(let task, let source):
            posterURL = DownloadManager.coverURL(for: task)
            chapters = task.chapters.map {
                VideoChapter(id: $0.id, from: $0.from, to: $0.to, title: $0.title)
            }
            if let qID = task.qualityID, let qName = task.qualityName {
                qualities = [PlayerController.Quality(id: qID, name: qName)]
                currentQualityId = qID
            }
            let assetDir = DownloadManager.assetDir(for: task.id)
            subtitleTracks = task.subtitles.map { sub in
                let fileURL = assetDir.appendingPathComponent(sub.jsonFileName)
                return VideoSubtitleTrack(id: sub.id, lan: sub.lan, lanDoc: sub.lanDoc, url: fileURL)
            }
            if let firstSub = subtitleTracks.first {
                selectSubtitle(firstSub)
            }

            let resumeAt = task.lastPlaybackSeconds >= 5 ? task.lastPlaybackSeconds : nil

            switch source {
            case .single(let url):
                avPlayer.replaceCurrentItem(with: AVPlayerItem(url: url))
                if let resumeAt {
                    avPlayer.seek(to: CMTime(seconds: resumeAt, preferredTimescale: 600),
                                  toleranceBefore: .zero, toleranceAfter: .zero)
                }
                avPlayer.play()
            case .dual(let videoURL, let audioURL):
                // 极速双轨零拷贝合播：AVMutableComposition 直接挂载本地 video.mp4 + audio.mp4（~5ms 开播）
                Task { @MainActor in
                    let composition = AVMutableComposition()
                    let videoAsset = AVURLAsset(url: videoURL)
                    guard let vTrack = try? await videoAsset.loadTracks(withMediaType: .video).first,
                          let vDuration = try? await videoAsset.load(.duration),
                          vDuration.isValid, vDuration.seconds > 0,
                          let compVideo = composition.addMutableTrack(withMediaType: .video,
                                                                      preferredTrackID: kCMPersistentTrackID_Invalid) else {
                        return
                    }
                    try? compVideo.insertTimeRange(CMTimeRange(start: .zero, duration: vDuration), of: vTrack, at: .zero)
                    if let transform = try? await vTrack.load(.preferredTransform) {
                        compVideo.preferredTransform = transform
                    }
                    if let audioURL {
                        let audioAsset = AVURLAsset(url: audioURL)
                        if let aTrack = try? await audioAsset.loadTracks(withMediaType: .audio).first,
                           let aDuration = try? await audioAsset.load(.duration),
                           let compAudio = composition.addMutableTrack(withMediaType: .audio,
                                                                       preferredTrackID: kCMPersistentTrackID_Invalid) {
                            let dur = (aDuration.isValid && aDuration.seconds > 0) ? CMTimeMinimum(vDuration, aDuration) : vDuration
                            try? compAudio.insertTimeRange(CMTimeRange(start: .zero, duration: dur), of: aTrack, at: .zero)
                        }
                    }
                    guard self.player === avPlayer else { return }
                    avPlayer.replaceCurrentItem(with: AVPlayerItem(asset: composition))
                    if let resumeAt {
                        await avPlayer.seek(to: CMTime(seconds: resumeAt, preferredTimescale: 600),
                                            toleranceBefore: .zero, toleranceAfter: .zero)
                    }
                    avPlayer.play()
                }
            }

            if let xmlURL = DownloadManager.danmakuXMLURL(for: task) {
                let dur = Double(task.request.duration ?? 0)
                Task.detached(priority: .userInitiated) {
                    guard let data = try? Data(contentsOf: xmlURL) else { return }
                    let items = DanmakuService.parseXML(data)
                    guard !items.isEmpty else { return }
                    let wave = dur > 1 ? DanmakuHeatmap.build(from: items, duration: dur) : []
                    await MainActor.run {
                        danmakuEngine.load(items)
                        hasDanmaku = true
                        danmakuHeatmap = wave
                    }
                }
            }
        }

        timeObserver = avPlayer.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 1, preferredTimescale: 600),
            queue: .main
        ) { time in
            MainActor.assumeIsolated {
                let secs = time.seconds
                guard secs.isFinite else { return }
                if let task = managedTask {
                    DownloadManager.shared.recordOfflineProgress(id: task.id, seconds: secs)
                }
            }
        }
    }

    private func teardown() {
        if let observer = timeObserver, let player {
            player.removeTimeObserver(observer)
        }
        timeObserver = nil
        if let task = managedTask, let seconds = player?.currentTime().seconds, seconds.isFinite {
            DownloadManager.shared.recordOfflineProgress(id: task.id, seconds: seconds)
        }
        player?.pause()
        player = nil
        danmakuEngine.reset()
    }
}
