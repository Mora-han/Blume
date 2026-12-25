#if os(macOS)
import AppKit
#endif
import AVFoundation
import SwiftUI

extension VideoDetailView {
    // MARK: - 点赞 / 投币 / 收藏 / 分享

    func actionBar(_ view: VideoDetailData.VideoView) -> some View {
        // 动作栏又加了一项（下载），iPhone 的宽度放不下原来的 28pt 间距，
        // 紧凑宽度下收窄到 12（每一项都保证 44pt 热区后，14 在 iPhone SE 上会溢出）；
        // macOS 的 horizontalSizeClass 是 nil，间距维持原样。
        HStack(spacing: horizontalSizeClass == .compact ? 12 : 28) {
            LikeChargeButton(
                liked: liked,
                likeCount: likeCount,
                onTap: { Task { await toggleLike() } },
                onTriple: { Task { await triple() } }
            )

            // 投币：图标在上、数字在下，与点赞/收藏完全同款。
            //
            // 为什么不用 Menu：macOS 的 Menu 走 NSButton 机制，会丢弃 label 内部的排版
            // （图标和数字变并排）；上一版用「透明 Menu 覆盖」保住排版，代价是命中区
            // 只剩 6×14pt（实测），鼠标几乎点不到、点到的也常常是窗口标题栏。
            //
            // 现在用原生 Button + 原生 popover：排版由 VStack 决定，命中区由 Button
            // 撑满 44pt，选择面板是系统 popover，两端手感一致，也有完整的无障碍标签。
            Button {
                if requireLogin() {
                    showCoinPicker = true
                }
            } label: {
                VStack(spacing: 3) {
                    Image(systemName: myCoins > 0 ? "dollarsign.circle.fill" : "dollarsign.circle")
                    Text(Formatters.count(coinCount))
                        .font(.caption2)
                }
                .foregroundStyle(myCoins > 0 ? Color.orange : Color.primary)
                // 44×44 命中区：整块热区都可点，不再依赖 6pt 宽的透明 Menu
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverScale(scale: 1.06)
            .help(myCoins >= 2 ? "已投满 2 枚硬币" : "投币")
            .accessibilityLabel(myCoins > 0 ? "已投 \(myCoins) 枚硬币" : "投币")
            .popover(isPresented: $showCoinPicker, arrowEdge: .bottom) {
                CoinPickerCard(given: myCoins) { count in
                    showCoinPicker = false
                    Task { await coin(multiply: count) }
                }
                // iPhone 上 popover 默认会被拉成整屏 sheet（与播放页各弹层同一处理）
                .biliPresentationCompactPopover()
            }

            Button {
                Task { await toggleFavorite() }
            } label: {
                VStack(spacing: 3) {
                    Image(systemName: faved ? "bookmark.fill" : "bookmark")
                    Text(Formatters.count(favCount))
                        .font(.caption2)
                }
                .foregroundStyle(faved ? Color.blue : Color.primary)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverScale(scale: 1.06)
            .accessibilityLabel(faved ? "取消收藏" : "收藏")

            // 按钮本体就是 ShareLink：点一下直接在按钮旁弹出系统分享面板。
            //
            // 不能把 ShareLink 包进 Menu——菜单关闭后分享面板失去锚点，
            // 会改从窗口顶部弹出（上一版的 bug）。
            if let shareURL {
                biliShareButton(item: shareURL) {
                    VStack(spacing: 3) {
                        Image(systemName: "arrowshape.turn.up.right")
                        Text("分享")
                            .font(.caption2)
                    }
                    .foregroundStyle(.primary)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                }
                // 新系统是 ShareLink（自带按钮样式，这里改成 .plain 与点赞/投币/收藏/
                // 稍后再看一致）；iOS 15 是普通按钮 + UIActivityViewController。
                .buttonStyle(.plain)
                .hoverScale(scale: 1.06)
                .help("分享这个视频")
                .accessibilityLabel("分享")
            }

            Button { Task { await addToWatchLater() } } label: {
                VStack(spacing: 3) {
                    Image(systemName: watchLaterAdded ? "clock.fill" : "clock")
                    Text("稍后再看").font(.caption2)
                }
                .foregroundStyle(watchLaterAdded ? .pink : .primary)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .hoverScale(scale: 1.06)
            .accessibilityLabel(watchLaterAdded ? "从稍后再看移除" : "加入稍后再看")

            // 下载入口：直连全局下载中心（支持多 P 勾选、合集批量、弹幕/字幕可选）
            DownloadActionItem(request: downloadRequest(for: view),
                               pages: view.pages ?? [],
                               season: view.ugcSeason)

            Spacer()
        }
        .font(.title3)
        // 动作栏整体保证 44pt 高：HIG 的最小可点尺寸，手机上点赞/投币/收藏
        // 原先的热区只有 ~36pt 且相邻仅隔 14pt，很容易点到隔壁
        .frame(minHeight: 44)
        .padding(.vertical, 4)
    }

    func toggleLike() async {
        guard requireLogin(), !likeBusy else { return }
        guard let view = detail?.view else { return }
        likeBusy = true
        defer { likeBusy = false }
        do {
            try await UserActionService().like(aid: view.aid, bvid: view.bvid, liked: !liked)
            withAnimation(.snappy(duration: 0.2)) {
                liked.toggle()
                likeCount = max(0, likeCount + (liked ? 1 : -1))
            }
            #if os(iOS)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            #endif
        } catch {
            actionError = error.localizedDescription
        }
    }

    /// 一键三连：点赞 + 投币 1 枚 + 收藏到默认收藏夹。
    func triple() async {
        guard requireLogin(), !likeBusy else { return }
        guard let view = detail?.view else { return }
        likeBusy = true
        defer { likeBusy = false }
        do {
            try await UserActionService().triple(aid: view.aid, bvid: view.bvid)
            withAnimation(.snappy(duration: 0.22)) {
                if !liked { liked = true; likeCount += 1 }
                if !faved { faved = true; favCount += 1 }
            }
            #if os(iOS)
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            #endif
            await syncCoinState(aid: view.aid)
        } catch {
            actionError = error.localizedDescription
        }
    }

    /// 投币。`multiply` 是**本次**投几枚，不是总数；服务端上限是每个视频 2 枚。
    func coin(multiply: Int) async {
        guard requireLogin() else { return }
        guard let view = detail?.view else { return }
        // 本地先挡住越界与连点：越界时服务端会回 34005，连点会重复投币。
        guard !coinBusy, multiply > 0, myCoins + multiply <= 2 else { return }
        coinBusy = true
        defer { coinBusy = false }
        do {
            try await UserActionService().coin(aid: view.aid, bvid: view.bvid, multiply: multiply)
            myCoins += multiply
            coinCount += multiply
            // 视频总投币数以服务端为准（可能被风控降级或已有并发投币）
            await syncCoinState(aid: view.aid, keepLocalFloor: true)
        } catch {
            actionError = error.localizedDescription
        }
    }

    /// 用服务端返回的「我投了几枚」校准本地状态。
    ///
    /// 三连与投币成功后都走这里：接口成功不等于硬币真的投进去了（已投满时三连
    /// 依旧是成功响应），只有 `/archive/coins` 的 `multiply` 是权威值。
    func syncCoinState(aid: Int, keepLocalFloor: Bool = false) async {
        guard let mine = try? await UserActionService().coinCount(aid: aid) else { return }
        let resolved = min(max(mine, 0), 2)
        if keepLocalFloor {
            // 刚投成功、接口偶发延迟时不要把刚亮起的图标又灭掉
            myCoins = max(myCoins, resolved)
        } else {
            let delta = resolved - myCoins
            myCoins = resolved
            if delta > 0 { coinCount += delta }
        }
    }

    func toggleFavorite() async {
        guard requireLogin(), !favBusy else { return }
        guard let view = detail?.view else { return }
        favBusy = true
        defer { favBusy = false }
        do {
            let folders = try await UserActionService().favoriteFolders(aid: view.aid)
            favoriteFolders = folders
            let behavior = FavoriteBehavior(rawValue: UserDefaults.standard.string(forKey: "favoriteBehavior") ?? "") ?? .defaultFolder
            if !faved && behavior == .defaultFolder, let first = folders.first {
                await commitFavorites(addIds: [first.id], delIds: [], stillFaved: true)
            } else {
                showFavoritePicker = true
            }
        } catch {
            actionError = error.localizedDescription
        }
    }

    func commitFavorites(addIds: [Int], delIds: [Int], stillFaved: Bool) async {
        guard let view = detail?.view else { return }
        guard !addIds.isEmpty || !delIds.isEmpty else { return }
        do {
            try await UserActionService().updateFavorites(aid: view.aid, addIds: addIds, delIds: delIds)
            let wasFaved = faved
            withAnimation(.snappy(duration: 0.2)) {
                faved = stillFaved
                if !wasFaved && stillFaved {
                    favCount += 1
                } else if wasFaved && !stillFaved {
                    favCount = max(0, favCount - 1)
                }
            }
            #if os(iOS)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            #endif
        } catch {
            actionError = error.localizedDescription
        }
    }

    func addToWatchLater() async {
        guard requireLogin(), !watchLaterBusy, let view = detail?.view else { return }
        watchLaterBusy = true
        defer { watchLaterBusy = false }
        do {
            if watchLaterAdded {
                try await LibraryService().removeFromWatchLater(aid: view.aid)
                withAnimation(.snappy(duration: 0.2)) { watchLaterAdded = false }
            } else {
                try await LibraryService().addToWatchLater(aid: view.aid, bvid: view.bvid)
                withAnimation(.snappy(duration: 0.2)) { watchLaterAdded = true }
            }
            #if os(iOS)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            #endif
        }
        catch { actionError = error.localizedDescription }
    }

    func requireLogin() -> Bool {
        guard session.loggedIn else {
            showLogin = true
            return false
        }
        return true
    }

    func follow(mid: Int) async {
        guard requireLogin(), !followBusy else { return }
        followBusy = true
        defer { followBusy = false }
        do {
            try await RelationService().modify(fid: mid, follow: true)
            withAnimation(.snappy(duration: 0.2)) { isFollowing = true }
            #if os(iOS)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            #endif
        } catch {
            actionError = error.localizedDescription
        }
    }

    func unfollow(mid: Int) async {
        guard requireLogin(), !followBusy else { return }
        followBusy = true
        defer { followBusy = false }
        do {
            try await RelationService().modify(fid: mid, follow: false)
            withAnimation(.snappy(duration: 0.2)) { isFollowing = false }
            #if os(iOS)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            #endif
        } catch {
            actionError = error.localizedDescription
        }
    }

    /// 本视频的网页地址（分享用）。
    var shareURL: URL? {
        guard let bvid = detail?.view.bvid else { return nil }
        return URL(string: "https://www.bilibili.com/video/\(bvid)")
    }

    func stat(_ value: Int, _ icon: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
            Text(Formatters.count(value))
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    func commentHeader(aid: Int) -> some View {
        HStack {
            if let commentTotal, commentTotal > 0 {
                Text("共 \(Formatters.count(commentTotal)) 条评论")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            } else {
                Text("全部评论")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Menu {
                Picker("排序", selection: $commentSort) {
                    ForEach(CommentService.Sort.allCases) { sort in
                        Text(sort.title).tag(sort)
                    }
                }
            } label: {
                Label(commentSort.title, systemImage: "arrow.up.arrow.down")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .onChange(of: commentSort) { _, _ in
                Task { await loadComments(aid: aid, force: true) }
            }
        }
    }

    func commentComposerBar(_ view: VideoDetailData.VideoView) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let target = replyTarget {
                HStack(spacing: 6) {
                    Text("回复 @\(target.member?.uname ?? "用户")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        replyTarget = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("取消回复")
                }
                .padding(.horizontal, 12)
                .padding(.top, 6)
            }
            HStack(spacing: 8) {
                TextField(replyTarget == nil ? "发一条友善的评论…" : "输入回复内容…",
                          text: $commentDraft,
                          axis: .vertical)
                    .lineLimit(1...4)
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .fill(Color.primary.opacity(0.06))
                    )
                    .onSubmit {
                        Task { await submitComment(aid: view.aid) }
                    }

                Button {
                    Task { await submitComment(aid: view.aid) }
                } label: {
                    if isPostingComment {
                        ProgressView().controlSize(.small)
                            .frame(width: 44, height: 36)
                    } else {
                        Text("发送")
                            .font(.callout.weight(.semibold))
                            .padding(.horizontal, 12)
                            .frame(minHeight: 36)
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isPostingComment || commentDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
    }

    func commentSection(_ view: VideoDetailData.VideoView) -> some View {
        LazyVStack(alignment: .leading, spacing: 2) {
            ForEach(comments) { comment in
                CommentCardView(comment: comment, aid: view.aid) { target in
                    replyTarget = target
                }
                Divider().opacity(0.4)
            }

            if isLoadingComments {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
            } else if let commentError, comments.isEmpty {
                VStack(spacing: 6) {
                    Text(commentError)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Button("点击重试") {
                        Task { await loadComments(aid: view.aid) }
                    }
                    .font(.caption)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 8)
            } else if comments.isEmpty {
                Text("暂无评论")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 8)
            } else if hasMoreComments {
                Button {
                    Task { await loadMoreComments(aid: view.aid) }
                } label: {
                    Text("加载更多评论")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                }
                .buttonStyle(.plain)
            }
        }
    }

    func submitComment(aid: Int) async {
        guard requireLogin() else { return }
        let trimmed = commentDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isPostingComment else { return }
        isPostingComment = true
        defer { isPostingComment = false }
        let rootId = replyTarget?.rpid
        do {
            let created = try await CommentService().post(type: 1,
                                                          oid: "\(aid)",
                                                          message: trimmed,
                                                          root: rootId,
                                                          parent: rootId)
            commentDraft = ""
            replyTarget = nil
            if rootId == nil, let created {
                comments.insert(created, at: 0)
                if let total = commentTotal { commentTotal = total + 1 }
            } else {
                await loadComments(aid: aid, force: true)
            }
        } catch {
            actionError = error.localizedDescription
        }
    }

    func loadComments(aid: Int, force: Bool = false) async {
        if !force && isLoadingComments { return }
        isLoadingComments = true
        commentError = nil
        do {
        let data = try await CommentService().videoComments(aid: aid, page: 1, sort: commentSort)
            guard !Task.isCancelled, detail?.view.aid == aid else {
                isLoadingComments = false
                return
            }
            comments = data.replies
            commentPage = 1
            hasMoreComments = !data.replies.isEmpty
            commentTotal = data.page?.acount ?? data.page?.count
        } catch is CancellationError {
            // 切换视频取消，不覆盖新状态
        } catch {
            guard detail?.view.aid == aid else {
                isLoadingComments = false
                return
            }
            commentError = error.localizedDescription
        }
        isLoadingComments = false
    }

    func loadMoreComments(aid: Int) async {
        guard !isLoadingComments, hasMoreComments else { return }
        isLoadingComments = true
        do {
            let data = try await CommentService().videoComments(aid: aid, page: commentPage + 1, sort: commentSort)
            guard !Task.isCancelled, detail?.view.aid == aid else {
                isLoadingComments = false
                return
            }
            let fresh = comments.appendUnique(data.replies)
            commentPage += 1
            hasMoreComments = !fresh.isEmpty
        } catch is CancellationError {
            // 忽略取消
        } catch {
            guard detail?.view.aid == aid else {
                isLoadingComments = false
                return
            }
            commentError = error.localizedDescription
        }
        isLoadingComments = false
    }
}
