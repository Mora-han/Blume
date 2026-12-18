import Foundation
import SwiftUI

/// 连播队列中的单个视频项（来自稍后再看或收藏夹）。
struct QueuedVideo: Identifiable, Hashable {
    let bvid: String
    let title: String
    let ownerName: String
    let pic: String
    let duration: Int

    var id: String { bvid }
}

/// 稍后再看 / 收藏夹「连播队列」全局状态中心：
/// 支持顺序连播、列表循环、随机播放，播完自动切下一首并在播放页提供队列管理。
@MainActor
final class PlaybackQueueStore: ObservableObject {
    static let shared = PlaybackQueueStore()

    enum LoopMode: Int, CaseIterable, Identifiable {
        case sequential = 0
        case repeatAll = 1
        case shuffle = 2

        var id: Int { rawValue }
        var title: String {
            switch self {
            case .sequential: return "顺序连播"
            case .repeatAll: return "列表循环"
            case .shuffle: return "随机播放"
            }
        }
        var symbol: String {
            switch self {
            case .sequential: return "text.line.first.and.arrowtriangle.forward"
            case .repeatAll: return "repeat"
            case .shuffle: return "shuffle"
            }
        }
        var next: LoopMode {
            let all = Self.allCases
            return all[(rawValue + 1) % all.count]
        }
    }

    @Published private(set) var queueTitle: String = ""
    @Published private(set) var items: [QueuedVideo] = []
    @Published var loopMode: LoopMode = .sequential

    private init() {}

    var isActive: Bool { !items.isEmpty }

    func contains(bvid: String) -> Bool {
        items.contains { $0.bvid == bvid }
    }

    func index(of bvid: String) -> Int? {
        items.firstIndex { $0.bvid == bvid }
    }

    /// 启动连播队列并立即跳转到起始视频。
    func start(title: String, items: [QueuedVideo], startAt index: Int = 0) {
        let usable = items.filter { !$0.bvid.isEmpty }
        guard !usable.isEmpty else { return }
        let safeIndex = min(max(index, 0), usable.count - 1)
        self.queueTitle = title
        self.items = usable
        AppRouter.shared.openVideo(usable[safeIndex].bvid)
    }

    /// 获取当前视频之后的下一个 BV 号（播完自动连播或点「下一首」）。
    func nextBvid(after currentBvid: String) -> String? {
        guard !items.isEmpty else { return nil }
        switch loopMode {
        case .shuffle:
            let candidates = items.filter { $0.bvid != currentBvid }
            return (candidates.randomElement() ?? items.first)?.bvid
        case .sequential:
            guard let idx = index(of: currentBvid), idx + 1 < items.count else { return nil }
            return items[idx + 1].bvid
        case .repeatAll:
            guard let idx = index(of: currentBvid) else { return items.first?.bvid }
            return items[(idx + 1) % items.count].bvid
        }
    }

    /// 获取当前视频之前的上一个 BV 号。
    func previousBvid(before currentBvid: String) -> String? {
        guard let idx = index(of: currentBvid), !items.isEmpty else { return nil }
        if idx > 0 { return items[idx - 1].bvid }
        return loopMode == .repeatAll ? items.last?.bvid : nil
    }

    func cycleLoopMode() {
        loopMode = loopMode.next
    }

    func clear() {
        queueTitle = ""
        items = []
    }
}
