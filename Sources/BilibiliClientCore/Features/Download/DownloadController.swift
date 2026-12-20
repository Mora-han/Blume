import Foundation
import SwiftUI

/// 下载界面状态机。把引擎的进度流翻译成视图能直接渲染的状态。
///
/// 每个视频详情页持有一个实例：它只关心「当前这一条下载」，
/// 不做下载队列（队列属于下载管理，不在这一版的范围内）。
@MainActor
final class DownloadController: ObservableObject {

    /// 界面所处的阶段。
    enum Phase: Equatable {
        /// 什么也没发生，展示清晰度列表。
        case idle
        /// 正在拉取可下载清晰度。
        case loadingQualities
        /// 正在下载。
        case downloading
        /// 下载完成。
        case finished
        /// 失败或取消。
        case failed(String)

        var isBusy: Bool {
            self == .loadingQualities || self == .downloading
        }
    }

    @Published private(set) var qualities: [DownloadQuality] = []
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var progress: DownloadProgress?
    @Published private(set) var result: DownloadResult?
    /// 控制弹层显示。
    @Published var showPicker = false
    /// 界面上的可选项。引擎支持更多项，这里只暴露最常用的几个。
    @Published var options = DownloadOptions()

    private var qualitiesTask: Task<Void, Never>?
    private var downloadTask: Task<Void, Never>?
    /// 下载任务代次：阻止已取消任务的滞后进度回调或错误覆写新状态。
    private var downloadGeneration = 0
    /// 记下已经加载过清晰度的分P，切分P 时才需要重新拉。
    private var loadedKey: String?
    /// 上一次发起下载的清晰度，供失败后「重试」直接重下。
    private(set) var lastQuality: DownloadQuality?

    deinit {
        qualitiesTask?.cancel()
        downloadTask?.cancel()
    }

    // MARK: - 清晰度

    /// 按需加载清晰度列表（同一个分P 只拉一次）。
    func loadQualitiesIfNeeded(for request: DownloadRequest, force: Bool = false) {
        let key = "\(request.bvid)-\(request.cid)"
        guard force || loadedKey != key else { return }
        // 若正在下载当前任务，不覆盖 downloading 阶段
        if phase == .downloading && loadedKey == key { return }
        loadedKey = key

        qualitiesTask?.cancel()
        qualities = []
        if phase != .downloading {
            phase = .loadingQualities
        }

        qualitiesTask = Task { [weak self] in
            guard let self else { return }
            do {
                let list = try await BiliDownloadEngine.shared.qualities(for: request, options: options)
                guard !Task.isCancelled else { return }
                self.qualities = list
                if self.phase == .loadingQualities {
                    self.phase = .idle
                }
            } catch {
                guard !Task.isCancelled else { return }
                if self.phase != .downloading {
                    self.phase = .failed(error.localizedDescription)
                }
            }
        }
    }

    // MARK: - 下载

    func start(_ quality: DownloadQuality, for request: DownloadRequest) {
        guard !phase.isBusy else { return }

        lastQuality = quality
        showPicker = false
        result = nil
        progress = nil
        phase = .downloading
        downloadGeneration &+= 1
        let gen = downloadGeneration

        let options = self.options
        downloadTask = Task { [weak self] in
            guard let self else { return }
            do {
                let outcome = try await BiliDownloadEngine.shared.download(
                    request,
                    qualityID: quality.id,
                    options: options
                ) { update in
                    Task { @MainActor in
                        guard self.downloadGeneration == gen, self.phase == .downloading else { return }
                        self.progress = update
                    }
                }
                guard !Task.isCancelled, self.downloadGeneration == gen else { return }
                self.result = outcome
                self.phase = .finished
            } catch is CancellationError {
                guard self.downloadGeneration == gen else { return }
                self.phase = .idle
                self.progress = nil
            } catch let urlError as URLError where urlError.code == .cancelled {
                guard self.downloadGeneration == gen else { return }
                self.phase = .idle
                self.progress = nil
            } catch {
                guard !Task.isCancelled, self.downloadGeneration == gen else { return }
                self.phase = .failed(error.localizedDescription)
                self.progress = nil
            }
        }
    }

    func cancel() {
        downloadGeneration &+= 1
        downloadTask?.cancel()
        downloadTask = nil
        progress = nil
        phase = .idle
    }

    /// 关掉弹层时顺带把失败提示清掉，下次打开是干净状态。
    func dismiss() {
        showPicker = false
        if case .failed = phase { phase = .idle }
    }

    func reset() {
        cancel()
        qualitiesTask?.cancel()
        loadedKey = nil
        lastQuality = nil
        qualities = []
        result = nil
        phase = .idle
    }

    // MARK: - 产物

    /// 在访达（macOS）/ 「文件」App（iOS）中定位产物。
    func revealResult() {
        guard let result else { return }
        #if os(macOS)
        NSWorkspace.shared.activateFileViewerSelecting([result.fileURL])
        #else
        let folder = result.fileURL.deletingLastPathComponent()
        let encodedPath = folder.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? folder.path
        if let filesURL = URL(string: "shareddocuments://\(encodedPath)") {
            UIApplication.shared.open(filesURL)
        } else if let fallback = URL(string: "shareddocuments://") {
            UIApplication.shared.open(fallback)
        }
        #endif
    }
}
