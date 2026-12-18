import AVFoundation
import SwiftUI

/// 直播播放组件：画面 + 实时飘屏弹幕 + 统一液态玻璃控制栏 + 在线人数徽标。
///
/// 完整对齐视频播放栏体验：保留直播徽标、播放/暂停、弹幕开关与弹幕设置、直播清晰度切换、
/// AirPlay、画中画与原生全屏过渡（仅收起实时流不适用的时间轴与倍速）。
struct LivePlayerSurface: View {
    @ObservedObject var model: LivePlayerModel
    var danmakuEngine: DanmakuEngine?
    var danmakuEnabled: Bool = true
    var danmakuSettings: DanmakuSettings = .current
    var posterURL: URL? = nil
    var onToggleDanmaku: @MainActor () -> Void = {}

    var body: some View {
        ZStack {
            Color.black
            if let player = model.player {
                #if os(macOS)
                PlayerSurfaceView(player: player,
                                  engine: danmakuEngine,
                                  danmakuEnabled: danmakuEnabled,
                                  danmakuSettings: danmakuSettings,
                                  controls: controls)
                    .id(player)
                #else
                IOSPlayerSurface(player: player,
                                 engine: danmakuEngine,
                                 danmakuEnabled: danmakuEnabled,
                                 danmakuSettings: danmakuSettings,
                                 config: controls,
                                 posterURL: posterURL)
                #endif
            }
        }
        #if os(macOS)
        .overlay(alignment: .topLeading) {
            // iOS 的徽标画在播放器视图里（跟着进全屏），这里只补 macOS 那一侧
            if let text = model.onlineText {
                PlayerOnlineBadge(text: text)
                    .padding(10)
                    .allowsHitTesting(false)
            }
        }
        #endif
        .clipped()
    }

    #if os(macOS)
    private var controls: PlayerBarConfig {
        var config = PlayerBarConfig()
        config.isLive = true
        config.danmakuEnabled = danmakuEngine == nil ? nil : danmakuEnabled
        config.qualities = model.qualities
        config.currentQualityId = model.currentQualityId
        config.onTogglePlay = { model.togglePlay() }
        config.onToggleDanmaku = onToggleDanmaku
        config.onSelectQuality = { quality in
            Task { await model.selectQuality(quality) }
        }
        return config
    }
    #else
    private var controls: IOSPlayerSurfaceConfig {
        var config = IOSPlayerSurfaceConfig()
        config.isLive = true
        config.onlineText = model.onlineText
        config.danmakuEnabled = danmakuEngine == nil ? nil : danmakuEnabled
        config.qualities = model.qualities
        config.currentQualityId = model.currentQualityId
        config.onTogglePlay = { model.togglePlay() }
        config.onToggleDanmaku = onToggleDanmaku
        config.onSelectQuality = { quality in
            Task { await model.selectQuality(quality) }
        }
        return config
    }
    #endif
}
