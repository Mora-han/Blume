import AVFoundation
import AVKit
import SwiftUI

/// 本地已缓存的离线视频文件条目。
struct OfflineVideoItem: Identifiable, Hashable {
    let url: URL
    let title: String
    let fileSize: Int64
    let modifiedAt: Date

    var id: URL { url }
}

/// 「我的 → 离线缓存」：管理已下载到本地的离线 MP4 视频，支持零网络原生播放与空间清理。
struct OfflineCacheView: View {
    @State private var items: [OfflineVideoItem] = []
    @State private var playingItem: OfflineVideoItem?
    @State private var showClearConfirm = false
    @State private var deleteError: String?

    private static let sizeFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f
    }()

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()

    private var totalBytes: Int64 {
        items.reduce(0) { $0 + $1.fileSize }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if !items.isEmpty {
                    HStack {
                        Label("已缓存 \(items.count) 个视频 · 共 \(Self.sizeFormatter.string(fromByteCount: totalBytes))",
                              systemImage: "internaldrive")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                        Spacer()
                        Button("全部清空", role: .destructive) {
                            showClearConfirm = true
                        }
                        .font(.caption.weight(.medium))
                        .buttonStyle(.plain)
                        .foregroundStyle(.red)
                    }
                    .padding(.horizontal, 4)

                    LazyVStack(spacing: 10) {
                        ForEach(items) { item in
                            offlineRow(item)
                        }
                    }
                } else {
                    ContentUnavailableView(
                        "暂无离线缓存视频",
                        systemImage: "arrow.down.circle",
                        description: Text("在任意视频详情页点击「下载」缓存后，可在这里随时离线观看")
                    )
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 64)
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
        .feedRefreshable { await refreshList() }
        .task { await refreshList() }
        .confirmationDialog("清空全部离线缓存视频？",
                            isPresented: $showClearConfirm,
                            titleVisibility: .visible) {
            Button("全部删除（\(Self.sizeFormatter.string(fromByteCount: totalBytes))）", role: .destructive) {
                clearAll()
            }
            Button("取消", role: .cancel) {}
        }
        .alert("操作失败", isPresented: Binding(
            get: { deleteError != nil },
            set: { if !$0 { deleteError = nil } }
        )) {
            Button("好", role: .cancel) {}
        } message: {
            Text(deleteError ?? "")
        }
        #if os(iOS)
        .fullScreenCover(item: $playingItem) { item in
            OfflineNativePlayer(url: item.url)
                .ignoresSafeArea()
        }
        #else
        .sheet(item: $playingItem) { item in
            OfflineNativePlayer(url: item.url)
                .frame(minWidth: 760, minHeight: 460)
        }
        #endif
    }

    private func offlineRow(_ item: OfflineVideoItem) -> some View {
        HStack(spacing: 12) {
            Button {
                playingItem = item
            } label: {
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color.accentColor.opacity(0.14))
                            .frame(width: 56, height: 42)
                        Image(systemName: "play.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        HStack(spacing: 10) {
                            Text(Self.sizeFormatter.string(fromByteCount: item.fileSize))
                            Text(Self.dateFormatter.string(from: item.modifiedAt))
                        }
                        .font(.caption2)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                delete(item)
            } label: {
                Image(systemName: "trash")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("删除离线视频 \(item.title)")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func refreshList() async {
        let dir = DownloadOptions.defaultOutputDirectory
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
                guard mediaExts.contains(url.pathExtension.lowercased()) else { return nil }
                let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                let size = Int64(values?.fileSize ?? 0)
                let date = values?.contentModificationDate ?? .distantPast
                let title = url.deletingPathExtension().lastPathComponent
                return OfflineVideoItem(url: url, title: title, fileSize: size, modifiedAt: date)
            }.sorted { $0.modifiedAt > $1.modifiedAt }
        }.value
        withAnimation(.snappy(duration: 0.2)) {
            items = list
        }
    }

    private func delete(_ item: OfflineVideoItem) {
        let url = item.url
        Task {
            let errorMessage = await Task.detached(priority: .userInitiated) { () -> String? in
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
            if let errorMessage {
                deleteError = errorMessage
                return
            }
            if playingItem?.id == item.id {
                playingItem = nil
            }
            withAnimation(.snappy(duration: 0.2)) {
                items.removeAll { $0.id == item.id }
            }
        }
    }

    private func clearAll() {
        let targets = items
        Task {
            let failedURLs = await Task.detached(priority: .userInitiated) { () -> Set<URL> in
                var failed = Set<URL>()
                for item in targets {
                    do {
                        #if os(macOS)
                        try FileManager.default.trashItem(at: item.url, resultingItemURL: nil)
                        #else
                        try FileManager.default.removeItem(at: item.url)
                        #endif
                    } catch {
                        failed.insert(item.url)
                    }
                }
                return failed
            }.value
            if let playing = playingItem, !failedURLs.contains(playing.url) {
                playingItem = nil
            }
            withAnimation(.snappy(duration: 0.2)) {
                items.removeAll { !failedURLs.contains($0.url) }
            }
            if !failedURLs.isEmpty {
                deleteError = "有 \(failedURLs.count) 个文件删除失败，请稍后重试"
            }
        }
    }
}

/// 100% 原生本地离线视频播放器（支持倍速、画中画、AirPlay 与全屏）。
private struct OfflineNativePlayer: View {
    let url: URL
    @State private var player: AVPlayer?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack(alignment: .topTrailing) {
            if let player {
                VideoPlayer(player: player)
                    .onAppear {
                        PlayerController.shared.pauseIfPlaying()
                        player.play()
                    }
                    .onDisappear { player.pause() }
            } else {
                Color.black
            }

            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .biliGlass(Circle(), interactive: true)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel("关闭播放器")
            .padding(.horizontal, 16)
            #if os(iOS)
            .padding(.top, 52)
            #else
            .padding(.top, 14)
            #endif
        }
        .onAppear {
            PlayerController.shared.pauseIfPlaying()
            if player == nil {
                player = AVPlayer(url: url)
            }
        }
        .onDisappear {
            player?.pause()
            player = nil
        }
    }
}
