import SwiftUI

/// 视频详情页动作栏里的「下载」入口（直连全局持久化下载中心 `DownloadManager.shared`）。
///
/// 能力：
/// - 自动记忆上次选择的清晰度、编码（AVC/HEVC/AV1/自动）、音质与伴生开关（弹幕/字幕默认关闭）；
/// - 多 P 视频支持切换到「多 P 批量勾选」（全选 / 反选 / 跳过已缓存）；
/// - 合集视频（`ugcSeason`）支持一键批量加入合集下载队列；
/// - 实时镜像全局任务状态与进度，离开页面再回来依然同步显示。
struct DownloadActionItem: View {
    let request: DownloadRequest
    var pages: [VideoDetailData.VideoPage] = []
    var season: VideoDetailData.UGCSeason? = nil

    @ObservedObject private var manager = DownloadManager.shared

    @State private var showPicker = false
    @State private var isLoadingOptions = false
    @State private var loadError: String?
    @State private var qualities: [DownloadQuality] = []
    @State private var audioOptions: [DownloadAudioOption] = []
    @State private var loadedKey: String?

    @State private var selectedQualityID: Int?
    @State private var selectedCodec: DownloadOptions.VideoCodecPreference = .avc
    @State private var selectedAudioID: Int?
    @State private var includeDanmaku = false
    @State private var includeSubtitles = false

    @State private var mode: PickerMode = .single
    @State private var selectedPageCids: Set<Int> = []

    private enum PickerMode: Int, CaseIterable, Identifiable {
        case single = 0
        case multiPage = 1
        var id: Int { rawValue }
    }

    private var currentTask: DownloadTaskRecord? {
        manager.task(for: request)
    }

    private var hasMultiplePages: Bool {
        pages.count > 1
    }

    var body: some View {
        Button {
            syncDraftFromPreferences()
            if hasMultiplePages && mode == .multiPage && selectedPageCids.isEmpty {
                selectedPageCids = Set(pages.map(\.cid).filter { !manager.isDownloaded(bvid: request.bvid, cid: $0) })
            }
            showPicker = true
            Task { await loadStreamOptionsIfNeeded() }
        } label: {
            VStack(spacing: 3) {
                Image(systemName: iconName)
                Text(labelText)
                    .font(.caption2)
                    .monospacedDigit()
            }
            .foregroundStyle(iconColor)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("下载")
        .hoverScale(scale: 1.06)
        .help("下载这个视频")
        .popover(isPresented: $showPicker, arrowEdge: .bottom) {
            pickerContent
                .animation(.biliSnappy(duration: 0.2), value: mode)
                .animation(.biliSnappy(duration: 0.2), value: isLoadingOptions)
                .biliPresentationCompactPopover()
        }
        .biliOnChange(of: request.cid) { _, _ in
            loadedKey = nil
        }
    }

    // MARK: - 入口图标与文案

    private var iconName: String {
        guard let task = currentTask else { return "arrow.down.circle" }
        switch task.status {
        case .completed: return "checkmark.circle.fill"
        case .paused: return "pause.circle.fill"
        case .failed: return "exclamationmark.circle"
        case .queued, .preparing, .downloading, .muxing: return "arrow.down.circle.fill"
        }
    }

    private var labelText: String {
        guard let task = currentTask else { return "下载" }
        switch task.status {
        case .completed: return "已缓存"
        case .paused: return "已暂停"
        case .failed: return "重试"
        case .queued: return "排队中"
        case .preparing: return "解析中"
        case .muxing: return "合流中"
        case .downloading:
            let pct = Int((task.fraction * 100).rounded())
            return "\(pct)%"
        }
    }

    private var iconColor: Color {
        guard let task = currentTask else { return .primary }
        switch task.status {
        case .completed: return .green
        case .failed: return .orange
        case .paused: return .secondary
        case .queued, .preparing, .downloading, .muxing: return .accentColor
        }
    }

    // MARK: - 弹层主内容

    private var pickerContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(hasMultiplePages && mode == .multiPage ? "批量缓存分P" : "缓存到本地")
                    .font(.headline)
                Spacer()
                if hasMultiplePages {
                    Picker("模式", selection: $mode) {
                        Text("当前 P").tag(PickerMode.single)
                        Text("多 P(\(pages.count))").tag(PickerMode.multiPage)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 128)
                }
            }

            if let task = currentTask, task.status != .completed || mode == .single {
                if task.status.isActive || task.status == .paused || isFailed(task) || task.status == .completed {
                    if mode == .single {
                        currentTaskBanner(task)
                    }
                }
            }

            Divider()

            if mode == .multiPage && hasMultiplePages {
                multiPageSection
            } else {
                streamConfigSection
            }

            Divider()

            // 伴生资源可选开关（默认均关闭，按需开启）
            VStack(spacing: 6) {
                Toggle("同时缓存弹幕（支持导出 .ass）", isOn: $includeDanmaku)
                    .font(.subheadline)
                Toggle("同时缓存字幕（支持导出 .srt）", isOn: $includeSubtitles)
                    .font(.subheadline)
            }
            .toggleStyle(.switch)
            .controlSize(.small)

            actionButtons
        }
        .padding(14)
        .frame(minWidth: 280, maxWidth: 360)
    }

    private func isFailed(_ task: DownloadTaskRecord) -> Bool {
        if case .failed = task.status { return true }
        return false
    }

    // MARK: - 当前任务实时状态卡

    private func currentTaskBanner(_ task: DownloadTaskRecord) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(task.status.label)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(iconColor)
                    if let q = task.qualityName {
                        Text(q)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    if task.status == .downloading, let speed = manager.activeSpeeds[task.id] {
                        Text(DownloadFormat.speed(speed))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                if task.status == .downloading || task.status == .paused || task.status == .muxing {
                    ProgressView(value: task.fraction)
                        .progressViewStyle(.linear)
                }
            }
            Spacer(minLength: 4)
            switch task.status {
            case .queued, .preparing, .downloading, .muxing:
                Button {
                    manager.pause(id: task.id)
                } label: {
                    Image(systemName: "pause.fill")
                        .frame(width: 28, height: 28)
                        .background(Color.primary.opacity(0.08), in: Circle())
                }
                .buttonStyle(.plain)
            case .paused, .failed:
                Button {
                    manager.resume(id: task.id)
                } label: {
                    Image(systemName: "play.fill")
                        .frame(width: 28, height: 28)
                        .background(Color.accentColor.opacity(0.15), in: Circle())
                        .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.plain)
            case .completed:
                if let url = DownloadManager.resolvedVideoURL(for: task) {
                    Button("定位") {
                        reveal(url)
                    }
                    .font(.caption.weight(.medium))
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
        .padding(10)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - 画质 / 编码 / 音质选择

    private var streamConfigSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 5) {
                Text("视频编码")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Picker("编码", selection: $selectedCodec) {
                    ForEach(DownloadOptions.VideoCodecPreference.allCases) { codec in
                        Text(codec.shortName).tag(codec)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .biliOnChange(of: selectedCodec) { _, _ in
                    loadedKey = nil
                    Task { await loadStreamOptionsIfNeeded(force: true) }
                }
            }

            if isLoadingOptions && qualities.isEmpty {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在解析可用清晰度与音质…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 6)
            } else if let loadError, qualities.isEmpty {
                HStack {
                    Text(loadError)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .lineLimit(2)
                    Spacer()
                    Button("重试") {
                        Task { await loadStreamOptionsIfNeeded(force: true) }
                    }
                    .font(.caption)
                }
            } else if !qualities.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    Text("清晰度")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    ScrollView {
                        VStack(spacing: 4) {
                            ForEach(qualities) { q in
                                qualityRow(q)
                            }
                        }
                    }
                    .frame(maxHeight: 165)
                }
            }

            if !audioOptions.isEmpty {
                HStack {
                    Text("音质")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Picker("音质", selection: Binding<Int?>(
                        get: { selectedAudioID },
                        set: { selectedAudioID = $0 }
                    )) {
                        Text("自动最高兼容").tag(Optional<Int>.none)
                        ForEach(audioOptions) { audio in
                            Text(audio.isExotic ? "\(audio.name)（受限）" : audio.name)
                                .tag(Optional(audio.id))
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .controlSize(.small)
                }
            }
        }
    }

    private func qualityRow(_ q: DownloadQuality) -> some View {
        let isSelected = (selectedQualityID == q.id) || (selectedQualityID == nil && q.id == qualities.first?.id)
        return Button {
            selectedQualityID = q.id
        } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(q.name)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                    Text(q.detail)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(Color.accentColor)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                isSelected ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.04),
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - 多 P 批量勾选

    private var multiPageSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Button("全选") {
                    selectedPageCids = Set(pages.map(\.cid))
                }
                Button("跳过已缓存") {
                    selectedPageCids = Set(pages.map(\.cid).filter {
                        !manager.isDownloaded(bvid: request.bvid, cid: $0)
                    })
                }
                Button("反选") {
                    let all = Set(pages.map(\.cid))
                    selectedPageCids = all.subtracting(selectedPageCids)
                }
                Spacer()
                Text("已选 \(selectedPageCids.count)/\(pages.count)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .font(.caption.weight(.medium))
            .buttonStyle(.plain)
            .foregroundStyle(Color.accentColor)

            ScrollView {
                VStack(spacing: 4) {
                    ForEach(pages) { page in
                        let checked = selectedPageCids.contains(page.cid)
                        let downloaded = manager.isDownloaded(bvid: request.bvid, cid: page.cid)
                        Button {
                            if checked {
                                selectedPageCids.remove(page.cid)
                            } else {
                                selectedPageCids.insert(page.cid)
                            }
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(checked ? Color.accentColor : .secondary)
                                Text("P\(page.page)")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                                Text(page.part.isEmpty ? request.title : page.part)
                                    .font(.caption)
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Spacer()
                                if downloaded {
                                    Text("已缓存")
                                        .font(.caption2)
                                        .foregroundStyle(.green)
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(maxHeight: 190)
        }
    }

    // MARK: - 底部主操作

    private var actionButtons: some View {
        VStack(spacing: 8) {
            Button {
                enqueueAction()
            } label: {
                Text(primaryButtonTitle)
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
            }
            .buttonStyle(.borderedProminent)
            .disabled(mode == .multiPage && selectedPageCids.isEmpty)

            if let season, let episodes = seasonEpisodes(season), episodes.count > 1 {
                Button {
                    enqueueSeason(episodes)
                } label: {
                    Label("批量缓存合集（共 \(episodes.count) 集）", systemImage: "square.stack.3d.down.right")
                        .font(.caption.weight(.medium))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }

    private var primaryButtonTitle: String {
        if mode == .multiPage {
            return "加入下载队列（\(selectedPageCids.count) 个分P）"
        }
        if let qID = selectedQualityID, let q = qualities.first(where: { $0.id == qID }) {
            return "加入下载队列 · \(q.name)"
        }
        if let first = qualities.first {
            return "加入下载队列 · \(first.name)"
        }
        return "加入下载队列"
    }

    private func enqueueAction() {
        if mode == .multiPage && hasMultiplePages {
            let reqs = pages
                .filter { selectedPageCids.contains($0.cid) }
                .map { page in
                    DownloadRequest(
                        bvid: request.bvid,
                        cid: page.cid,
                        title: request.title,
                        pageTitle: page.part,
                        pageIndex: page.page,
                        coverURL: request.coverURL,
                        ownerName: request.ownerName,
                        ownerMid: request.ownerMid,
                        duration: page.duration
                    )
                }
            var prefs = manager.preferences
            prefs.preferredQualityID = selectedQualityID
            prefs.preferredCodec = selectedCodec
            prefs.preferredAudioID = selectedAudioID
            prefs.includeDanmaku = includeDanmaku
            prefs.includeSubtitles = includeSubtitles
            manager.preferences = prefs
            manager.enqueueBatch(reqs,
                                 qualityID: selectedQualityID,
                                 codec: selectedCodec,
                                 audioID: selectedAudioID,
                                 includeDanmaku: includeDanmaku,
                                 includeSubtitles: includeSubtitles)
        } else {
            let qObj = selectedQualityID.flatMap { id in qualities.first { $0.id == id } } ?? qualities.first
            let aObj = selectedAudioID.flatMap { id in audioOptions.first { $0.id == id } }
            manager.enqueue(request,
                            qualityID: qObj?.id ?? selectedQualityID,
                            qualityName: qObj?.name,
                            codec: selectedCodec,
                            audioID: selectedAudioID,
                            audioName: aObj?.name,
                            includeDanmaku: includeDanmaku,
                            includeSubtitles: includeSubtitles,
                            rememberPreferences: true)
            manager.showToastText("已加入下载队列")
        }
        showPicker = false
    }

    private func seasonEpisodes(_ season: VideoDetailData.UGCSeason) -> [VideoDetailData.UGCSeason.Episode]? {
        let eps = season.sections?.flatMap { $0.episodes ?? [] } ?? []
        return eps.isEmpty ? nil : eps
    }

    private func enqueueSeason(_ episodes: [VideoDetailData.UGCSeason.Episode]) {
        let reqs: [DownloadRequest] = episodes.compactMap { ep in
            guard let epBvid = ep.bvid, !epBvid.isEmpty, ep.cid > 0 else { return nil }
            return DownloadRequest(
                bvid: epBvid,
                cid: ep.cid,
                title: ep.title,
                coverURL: ep.arc?.pic ?? request.coverURL,
                ownerName: request.ownerName,
                ownerMid: request.ownerMid,
                duration: ep.arc?.duration
            )
        }
        manager.enqueueBatch(reqs,
                             qualityID: selectedQualityID,
                             codec: selectedCodec,
                             audioID: selectedAudioID,
                             includeDanmaku: includeDanmaku,
                             includeSubtitles: includeSubtitles)
        showPicker = false
    }

    // MARK: - 加载可选清晰度与音质

    private func syncDraftFromPreferences() {
        let prefs = manager.preferences
        selectedQualityID = prefs.preferredQualityID
        selectedCodec = prefs.preferredCodec
        selectedAudioID = prefs.preferredAudioID
        includeDanmaku = prefs.includeDanmaku
        includeSubtitles = prefs.includeSubtitles
    }

    private func loadStreamOptionsIfNeeded(force: Bool = false) async {
        let key = "\(request.bvid)-\(request.cid)-\(selectedCodec.rawValue)"
        guard force || loadedKey != key else { return }
        loadedKey = key
        isLoadingOptions = true
        loadError = nil
        defer { isLoadingOptions = false }
        var opts = DownloadOptions()
        opts.videoCodec = selectedCodec
        opts.allowsExoticAudio = true
        do {
            let result = try await BiliDownloadEngine.shared.options(for: request, options: opts)
            guard loadedKey == key else { return }
            qualities = result.qualities
            audioOptions = result.audios
            if let preferred = selectedQualityID, !qualities.contains(where: { $0.id == preferred }) {
                selectedQualityID = qualities.first(where: { $0.id <= preferred })?.id ?? qualities.first?.id
            }
        } catch {
            guard loadedKey == key else { return }
            loadError = error.localizedDescription
        }
    }

    private func reveal(_ url: URL) {
        #if os(macOS)
        NSWorkspace.shared.activateFileViewerSelecting([url])
        #else
        let folder = url.deletingLastPathComponent()
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "#?")
        let encodedPath = folder.path.addingPercentEncoding(withAllowedCharacters: allowed) ?? folder.path
        if let filesURL = URL(string: "shareddocuments://\(encodedPath)") {
            UIApplication.shared.open(filesURL)
        } else if let fallback = URL(string: "shareddocuments://") {
            UIApplication.shared.open(fallback)
        }
        #endif
    }
}
