#if os(macOS)
import AppKit
#endif
import AVFoundation
import SwiftUI

extension VideoDetailView {
    #if os(iOS)
    /// iPad 宽屏左栏卡片化信息组：标题/UP 主/操作栏/发弹幕归为主卡片，简介/选集/相关推荐各成柔和同心圆角面板。
    @ViewBuilder
    func iPadInfoSections(_ view: VideoDetailData.VideoView) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(view.title)
                .font(.title2.bold())
                .textSelection(.enabled)

            infoRow(view)

            actionBar(view)

            danmakuQuickBar
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 20, style: .continuous))

        if queue.contains(bvid: view.bvid) {
            queueBanner
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(uiColor: .secondarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        }

        if let pages = view.pages, pages.count > 1 {
            partSelector(pages)
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(uiColor: .secondarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        }

        if let season = view.ugcSeason {
            ugcSeasonSection(season, currentBvid: view.bvid)
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(uiColor: .secondarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        }

        if !chapters.isEmpty {
            chaptersSection
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(uiColor: .secondarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        }

        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("简介").font(.headline)
                Spacer()
                if view.desc.count > 70 || view.desc.contains("\n") {
                    Button(isDescExpanded ? "收起" : "展开") {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            isDescExpanded.toggle()
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .buttonStyle(.plain)
                }
            }
            RichText(text: view.desc.isEmpty ? "该视频没有简介" : view.desc,
                     font: .callout, lineSpacing: 4)
                .foregroundStyle(.secondary)
                .lineLimit(isDescExpanded ? nil : 3)

            if !tags.isEmpty {
                FlowLayout(spacing: 8) {
                    ForEach(tags) { tag in
                        tagButton(tag)
                    }
                }
                .padding(.top, 4)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }
    #endif

    var danmakuQuickBar: some View {
        Button {
            if requireLogin() {
                showDanmakuComposer = true
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "text.bubble.fill")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Text("发一条友善的弹幕见证当下…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("发弹幕")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.primary.opacity(0.06))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("发送弹幕")
    }

    var commentTabTitle: String {
        if let commentTotal, commentTotal > 0 {
            return "评论 \(Formatters.count(commentTotal))"
        }
        return "评论"
    }

    /// 视频信息：工具行、标题、UP 主与数据、操作栏、分P、合集、简介、TAG、相关推荐。
    @ViewBuilder
    func videoInfoSection(_ view: VideoDetailData.VideoView) -> some View {
        playbackToolbar

        Text(view.title)
            .font(.title3.bold())
            .textSelection(.enabled)

        infoRow(view)

        actionBar(view)

        danmakuQuickBar

        if queue.contains(bvid: view.bvid) {
            queueBanner
                .padding(12)
                .background(Color.primary.opacity(0.05),
                            in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }

        if let pages = view.pages, pages.count > 1 {
            partSelector(pages)
        }

        if let season = view.ugcSeason {
            ugcSeasonSection(season, currentBvid: view.bvid)
        }

        if !chapters.isEmpty {
            chaptersSection
        }

        Divider()

        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("简介").font(.headline)
                Spacer()
                if view.desc.count > 70 || view.desc.contains("\n") {
                    Button(isDescExpanded ? "收起" : "展开") {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            isDescExpanded.toggle()
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .buttonStyle(.plain)
                }
            }
            RichText(text: view.desc.isEmpty ? "该视频没有简介" : view.desc,
                     font: .callout, lineSpacing: 4)
                .foregroundStyle(.secondary)
                .lineLimit(isDescExpanded ? nil : 3)
        }

        if !tags.isEmpty {
            FlowLayout(spacing: 8) {
                ForEach(tags) { tag in
                    tagButton(tag)
                }
            }
            .padding(.top, 8)
        }
    }

    /// 合集选集（`ugc_season`）
    @ViewBuilder
    func ugcSeasonSection(_ season: VideoDetailData.UGCSeason, currentBvid: String) -> some View {
        let episodes = season.sections?.flatMap { $0.episodes ?? [] } ?? []
        if !episodes.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Label("合集 · \(season.title)", systemImage: "rectangle.stack")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Text("共 \(season.epCount ?? episodes.count) 集")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 8) {
                        ForEach(episodes) { ep in
                            if let epBvid = ep.bvid ?? BVid.from(aid: ep.aid) {
                                let isCurrent = epBvid == currentBvid
                                BiliLink(value: epBvid) {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(ep.title)
                                            .font(.caption.weight(isCurrent ? .semibold : .regular))
                                            .foregroundStyle(isCurrent ? Color.accentColor : Color.primary)
                                            .lineLimit(2)
                                            .multilineTextAlignment(.leading)
                                        if let dur = ep.arc?.duration, dur > 0 {
                                            Text(Formatters.duration(dur))
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                                .monospacedDigit()
                                        }
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 8)
                                    .frame(width: 156, alignment: .leading)
                                    .background(
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .fill(isCurrent ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.06))
                                    )
                                }
                                .buttonStyle(.plain)
                                .disabled(isCurrent)
                            }
                        }
                    }
                }
            }
        }
    }

    /// 评论 / 相关推荐 原生分段切换控件
    var sidePanelPicker: some View {
        Picker("侧栏分区", selection: $sidePanelTab) {
            Text(commentTabTitle).tag(SidePanelTab.comments)
            Text("相关推荐").tag(SidePanelTab.related)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        #if os(iOS)
        .biliSensoryFeedback(.selection, trigger: sidePanelTab)
        #endif
    }

    /// 相关视频推荐列表（用于标签页内，不重复显示大标题）
    @ViewBuilder
    func relatedVideosList() -> some View {
        let items = detail?.related ?? []
        if items.isEmpty {
            BiliContentUnavailable(title: "暂无相关推荐", systemImage: "film.stack", message: nil, actionTitle: nil, action: nil)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 36)
        } else {
            LazyVStack(spacing: 12) {
                ForEach(items.prefix(20)) { item in
                    let statsText: String = {
                        guard let stat = item.stat else { return "" }
                        return "\(Formatters.count(stat.view)) 播放 · \(Formatters.count(stat.danmaku)) 弹幕"
                    }()
                    BiliLink(value: item.bvid) {
                        MediaListRow(
                            coverURL: item.pic,
                            title: item.title,
                            line2: item.owner?.name ?? "",
                            line3: statsText,
                            durationText: Formatters.duration(item.duration)
                        )
                    }
                    .buttonStyle(.plain)
                    .videoContextMenu(bvid: item.bvid,
                                      aid: item.aid,
                                      title: item.title,
                                      upMid: item.owner?.mid,
                                      upName: item.owner?.name)
                }
            }
        }
    }

    /// 右侧检视器内嵌 UP 主页顶部栏：提供「返回评论」「恢复全屏 UP 主页」与「关闭」按钮。
    func inspectorUpHeader(mid: Int) -> some View {
        HStack(spacing: 10) {
            Button {
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
                    inspectorUpMid = nil
                    inspectorUpName = nil
                }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "chevron.left")
                        .font(.subheadline.weight(.semibold))
                    Text("评论")
                        .font(.subheadline.weight(.medium))
                }
                .foregroundStyle(Color.accentColor)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("返回评论区")

            Spacer(minLength: 4)

            Text(inspectorUpName ?? "UP 主页")
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 4)

            BiliLink(value: UpRoute(mid: mid)) {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 28, height: 28)
                    .background(Color.primary.opacity(0.08), in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .simultaneousGesture(TapGesture().onEnded {
                player.pauseForNavigation()
                danmaku.reset()
            })
            .help("全屏打开 UP 主页")
            .accessibilityLabel("全屏打开 UP 主页")

            Button {
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
                    inspectorUpMid = nil
                    inspectorUpName = nil
                }
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 20))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help("关闭 UP 主页并返回评论")
            .accessibilityLabel("关闭 UP 主页并返回评论")
        }
    }

    /// 右栏：iPadOS 26 浮动圆角检视器 / macOS 独立侧栏（顶部标签切换「评论 / 相关推荐」，
    /// 点击 UP 主头像时原位展开 UP 主页，支持全屏展开与一键返回评论）。
    func commentColumn(_ view: VideoDetailData.VideoView?) -> some View {
        #if os(iOS)
        VStack(spacing: 0) {
            if let upMid = inspectorUpMid {
                inspectorUpHeader(mid: upMid)
                    .padding(.horizontal, 14)
                    .padding(.top, 12)
                    .padding(.bottom, 10)

                Divider().opacity(0.45)

                UpProfileView(mid: upMid, isEmbeddedInInspector: true)
                    .id(upMid)
                    .transition(.opacity)
            } else {
                sidePanelPicker
                    .padding(.horizontal, 16)
                    .padding(.top, 14)
                    .padding(.bottom, 12)

                Divider().opacity(0.45)

                if sidePanelTab == .comments {
                    if let view {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 12) {
                                commentHeader(aid: view.aid)
                                commentSection(view)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 12)
                        }
                        .autoLoadMore { await loadMoreComments(aid: view.aid) }

                        Divider().opacity(0.45)
                        commentComposerBar(view)
                            .padding(.bottom, 4)
                    } else {
                        Spacer(minLength: 0)
                    }
                } else {
                    ScrollView {
                        relatedVideosList()
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                    }
                }
            }
        }
        .biliSensoryFeedback(.selection, trigger: inspectorUpMid)
        .background(Color(uiColor: .secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
                .allowsHitTesting(false)
        }
        .padding(.top, 12)
        .padding(.trailing, 20)
        .padding(.bottom, 16)
        #else
        VStack(spacing: 0) {
            if let upMid = inspectorUpMid {
                inspectorUpHeader(mid: upMid)
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, 10)

                Divider()

                UpProfileView(mid: upMid, isEmbeddedInInspector: true)
                    .id(upMid)
                    .transition(.opacity)
            } else {
                sidePanelPicker
                    .padding(.horizontal, 20)
                    .padding(.top, 14)
                    .padding(.bottom, 12)

                Divider()

                if sidePanelTab == .comments {
                    if let view {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 12) {
                                commentHeader(aid: view.aid)
                                commentSection(view)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 20)
                            .padding(.vertical, 12)
                        }
                        .autoLoadMore { await loadMoreComments(aid: view.aid) }

                        Divider()
                        commentComposerBar(view)
                    } else {
                        Spacer(minLength: 0)
                    }
                } else {
                    ScrollView {
                        relatedVideosList()
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 20)
                            .padding(.vertical, 12)
                    }
                }
            }
        }
        #endif
    }

    func infoRow(_ view: VideoDetailData.VideoView) -> some View {
        // 联合投稿视频：顶部横向展示全部创作团队成员（头像/昵称/分工/粉丝数），点击直达对应 UP 主页；
        // 发布时间与播放统计收在下方保持整洁。
        Group {
            if let staff = view.staff, staff.count > 1 {
                VStack(alignment: .leading, spacing: 10) {
                    staffSection(staff)
                    HStack(spacing: 14) {
                        publishTimeTag(view.pubdate)
                        statsSection(view)
                        Spacer(minLength: 0)
                    }
                }
            } else if horizontalSizeClass == .compact {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        ownerSection(view)
                        Spacer(minLength: 0)
                    }
                    HStack(spacing: 14) {
                        publishTimeTag(view.pubdate)
                        statsSection(view)
                        Spacer(minLength: 0)
                    }
                }
            } else {
                HStack(spacing: 14) {
                    ownerSection(view)
                    Spacer()
                    publishTimeTag(view.pubdate)
                    statsSection(view)
                }
            }
        }
    }

    /// 联合投稿创作团队横向列表：支持点击任意成员查看主页（宽屏在右侧检视器原位展开，窄屏推入页面）。
    func staffSection(_ staff: [VideoDetailData.StaffMember]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("联合投稿 · \(staff.count) 人", systemImage: "person.2.fill")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(staff) { member in
                        staffChip(member)
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    @ViewBuilder
    func staffChip(_ member: VideoDetailData.StaffMember) -> some View {
        let isShowingInInspector = isWideLayout && inspectorUpMid == member.mid
        let content = HStack(spacing: 8) {
            RemoteImage(url: Formatters.https(member.face ?? ""), variant: .avatar)
                .frame(width: 32, height: 32)
                .clipShape(Circle())
                .overlay(
                    Circle()
                        .strokeBorder(isShowingInInspector ? Color.accentColor : .clear, lineWidth: 2)
                )

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(member.name)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(isShowingInInspector ? Color.accentColor : .primary)
                        .lineLimit(1)
                    if !member.title.isEmpty {
                        Text(member.title)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(isShowingInInspector ? Color.accentColor : .secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(
                                (isShowingInInspector ? Color.accentColor : Color.primary).opacity(0.08),
                                in: Capsule(style: .continuous)
                            )
                    }
                }
                if let follower = member.follower, follower > 0 {
                    Text("\(Formatters.count(follower)) 粉丝")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            isShowingInInspector ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.05),
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

        if isWideLayout {
            Button {
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.24)) {
                    if isShowingInInspector {
                        inspectorUpMid = nil
                        inspectorUpName = nil
                    } else {
                        inspectorUpMid = member.mid
                        inspectorUpName = member.name
                    }
                }
            } label: {
                content
            }
            .buttonStyle(.plain)
            .help(isShowingInInspector ? "返回评论区" : "在侧栏查看 \(member.name) 的主页")
        } else {
            BiliLink(value: UpRoute(mid: member.mid)) {
                content
            }
            .buttonStyle(.plain)
            .simultaneousGesture(TapGesture().onEnded {
                player.pauseForNavigation()
                danmaku.reset()
            })
        }
    }

    /// UP 主头像 + 昵称 + 关注按钮
    @ViewBuilder
    func ownerSection(_ view: VideoDetailData.VideoView) -> some View {
        if isWideLayout {
            let isShowingInInspector = inspectorUpMid == view.owner.mid
            Button {
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.24)) {
                    if isShowingInInspector {
                        inspectorUpMid = nil
                        inspectorUpName = nil
                    } else {
                        inspectorUpMid = view.owner.mid
                        inspectorUpName = view.owner.name
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    RemoteImage(url: Formatters.https(view.owner.face ?? ""), variant: .avatar)
                        .frame(width: 30, height: 30)
                        .clipShape(Circle())
                        .overlay(
                            Circle()
                                .strokeBorder(isShowingInInspector ? Color.accentColor : .clear, lineWidth: 2)
                        )
                    Text(view.owner.name)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(isShowingInInspector ? Color.accentColor : .primary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(isShowingInInspector ? "返回评论区" : "在侧栏查看 UP 主页")
        } else {
            BiliLink(value: UpRoute(mid: view.owner.mid)) {
                HStack(spacing: 8) {
                    RemoteImage(url: Formatters.https(view.owner.face ?? ""), variant: .avatar)
                        .frame(width: 30, height: 30)
                        .clipShape(Circle())
                    Text(view.owner.name)
                        .font(.callout.weight(.medium))
                }
            }
            .buttonStyle(.plain)
            .simultaneousGesture(TapGesture().onEnded {
                // 点 UP 主是「被新页面盖住」，不是离开播放页：暂停就好（进度留着），
                // 从 UP 主页返回时会接着刚才的位置继续放。
                player.pauseForNavigation()
                danmaku.reset()
            })
        }
        if !session.loggedIn || !relationLoaded {
            EmptyView()
        } else if isFollowing {
            Button("已关注") {
                showUnfollowConfirm = true
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .confirmationDialog("取消关注 \(view.owner.name)？",
                                isPresented: $showUnfollowConfirm,
                                titleVisibility: .visible) {
                Button("取消关注", role: .destructive) {
                    Task { await unfollow(mid: view.owner.mid) }
                }
                Button("保留关注", role: .cancel) {}
            }
        } else {
            Button("+关注") { Task { await follow(mid: view.owner.mid) } }
                .buttonStyle(.borderedProminent).tint(.pink).controlSize(.small)
        }
    }

    /// 播放量 / 弹幕数 / 点赞数
    @ViewBuilder
    func statsSection(_ view: VideoDetailData.VideoView) -> some View {
        stat(view.stat.view, "play.fill")
        stat(view.stat.danmaku, "text.bubble.fill")
        stat(view.stat.like, "hand.thumbsup.fill")
    }

    /// 发布时间标签：与播放量等并排，悬停（iOS 长按）可看完整日期。
    ///
    /// 相对时间用现成的 `Formatters.timeAgo`：一个月内是「N 天前」，
    /// 更早自动退回 `yyyy-MM-dd`，这正好是 B 站自己那套显示规则。
    @ViewBuilder
    func publishTimeTag(_ timestamp: Int) -> some View {
        if timestamp > 0 {
            HStack(spacing: 4) {
                Image(systemName: "calendar")
                Text(Formatters.timeAgo(timestamp))
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background {
                Capsule().fill(Color.primary.opacity(0.07))
            }
            .help("发布于 \(Self.absoluteDateFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(timestamp))))")
        }
    }

    /// 标签悬停提示里的完整时间。
    static let absoluteDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()
}
