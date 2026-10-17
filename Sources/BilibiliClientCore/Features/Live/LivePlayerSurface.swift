import AVFoundation
import SwiftUI

/// 直播播放组件：画面 + 控制栏 + 在线人数徽标。
///
/// 控制栏是直播变体：没有时间轴（换成「直播」徽标），也没有弹幕与画质入口，
/// 只保留播放/画中画/全屏（直播看的是实时流，倍速没有意义）。
///
/// - macOS：系统 `AVPlayerView` 负责画面与原生全屏。
/// - iOS：自建播放器，见 `IOSPlayerSurface`。
///
/// 连接中 / 未开播 / 加载失败三种占位**不在这里画**：宿主 `LiveDetailView.playerSection`
/// 只在 `state == .ready && player != nil` 时才创建本组件，那三种状态由宿主那一侧的
/// switch 负责（那里有同文案的占位与重试入口）。原先这里也抄了一份，实际永远走不到。
struct LivePlayerSurface: View {
    @ObservedObject var model: LivePlayerModel

    var body: some View {
        ZStack {
            Color.black
            if let player = model.player {
                #if os(macOS)
                PlayerSurfaceView(player: player,
                                  engine: nil,
                                  danmakuEnabled: false,
                                  danmakuSettings: .current,
                                  controls: controls)
                    .id(player)
                #else
                IOSPlayerSurface(player: player,
                                 engine: nil,
                                 danmakuEnabled: false,
                                 danmakuSettings: .current,
                                 config: controls)
                    .id(player)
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
    /// 自绘控制栏的直播变体输入：没有时间轴/弹幕/画质，只接播放开关。
    private var controls: PlayerBarConfig {
        var config = PlayerBarConfig()
        config.isLive = true
        config.onTogglePlay = { model.togglePlay() }
        return config
    }
    #else
    /// iOS 直播控制层：只接播放开关，其余入口按 `isLive`/空列表自动收起。
    private var controls: IOSPlayerSurfaceConfig {
        var config = IOSPlayerSurfaceConfig()
        config.isLive = true
        config.onlineText = model.onlineText
        config.onTogglePlay = { model.togglePlay() }
        return config
    }
    #endif
}
