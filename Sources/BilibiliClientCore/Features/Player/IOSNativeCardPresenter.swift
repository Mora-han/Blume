#if os(iOS)
import SwiftUI
import UIKit

// MARK: - 原生卡片呈现器

/// 把一张卡片以**系统 popover** 的形式钉在某个按钮上方。
///
/// 为什么不用 SwiftUI 的 `.popover`：它要靠「发起者的 view controller」去 present，
/// 而我们的控制层宿主是**故意不 addChild** 的——AVKit 进全屏会把 `contentOverlayView`
/// 连同子视图一起搬进它内部的 `AVFullScreenViewController`，一旦建立父子关系，
/// 搬家后 UIKit 的层级校验就抛 `UIViewControllerHierarchyInconsistency` 把进程
/// abort 掉。宿主不在控制器层级里，`.popover` 就没有可呈现的人，实测结果是
/// 「卡片没出来，栏还被自己的状态挡掉了」。
///
/// 所以这里直接用 UIKit 的 popover：
/// - 呈现者从**窗口的 rootViewController 往下沿 presented 链找最顶层**：页内拿到
///   页面根，AVKit 全屏中拿到 `AVFullScreenViewController`，两种形态都能真的呈现，
///   而且卡片自然浮在画面之上；
/// - `sourceView` / `sourceRect` 钉在唤出它的那颗按钮上（按钮下面垫一个真实的
///   UIView 当锚点，SwiftUI 的按钮自己没有视图），箭头由系统画；
/// - 材质、圆角、点外面自动收起、收起动画，全是系统的，我们一行都没仿。
///
/// 卡片内容是任意 SwiftUI 视图，滑杆/开关/分段选择器照常可交互——这也是不用
/// `Menu` 的原因：`Menu` 在 iOS 上把内容转成 `UIMenu`，只保证可选项能点，
/// 而且这个 SDK 的 `Menu` 连 `isExpanded` 绑定都没有。
@MainActor
final class IOSNativeCardPresenter: NSObject, UIPopoverPresentationControllerDelegate {
    static let shared = IOSNativeCardPresenter()

    /// 当前这张卡关闭时要通知谁（模型据此恢复「栏可以自动收起」并抹掉按钮高亮）
    private var onDismissed: (() -> Void)?
    private weak var presented: UIViewController?

    private override init() { super.init() }

    /// 弹出一张卡。已经在弹的会先收掉，保证同一时刻只有一张。
    ///
    /// 尺寸**由内容自己决定**：给宿主打开 `sizingOptions = .preferredContentSize`，
    /// SwiftUI 会把内容的自然尺寸写回 `preferredContentSize`，我们只做一次上限钳制。
    /// 之前是每个调用点写死 `CGSize(width:height:)`，结果三张卡全是一个大尺寸、
    /// 内容少的那张满屏空白，内容多的那张又放不下。
    ///
    /// - Parameters:
    ///   - content: 卡片内容（任意 SwiftUI 视图）
    ///   - sourceView: 唤出它的那颗按钮的锚点视图
    ///   - maxSize: 尺寸上限（可用空间）；内容再大也不会超出这个框，超出则卡内滚
    ///   - onDismissed: 卡片收起时的回调（点外面、选完、系统自己收，都走这里）
    func present<Content: View>(
        _ content: Content,
        sourceView: UIView,
        maxSize: CGSize,
        onDismissed: (() -> Void)?
    ) {
        // 先同步收掉上一张（不走异步动画），否则 UIKit 拒绝在 dismiss 期间再次 present
        dismissNow(animated: false)

        guard let window = sourceView.window,
              let presenter = Self.topmostPresenter(in: window) else {
            onDismissed?()
            return
        }

        let host = UIHostingController(rootView: content)
        host.view.backgroundColor = .clear
        // 刻意**不**设 `sizingOptions`：我们已经在下面用 `sizeThatFits(in:)` 把
        // 尺寸量好了，再让它装一套内部尺寸约束会和填充约束互相打架，
        // 布局塌成零、卡片「呈现了但什么都看不见」。

        let card = CardViewController(root: host)
        card.modalPresentationStyle = .popover
        guard let popover = card.popoverPresentationController else {
            onDismissed?()
            return
        }
        popover.sourceView = sourceView
        popover.sourceRect = sourceView.bounds
        // 箭头方向按**屏幕宽度**分档，因为两种形态的可用空间差一个量级：
        //
        // - iPhone（紧凑宽度）：播放器占满屏宽、按钮在画面底部，上方空间只够
        //   放一部分设置。保持只允许 `.down`（卡片在按钮上方、箭头朝下），
        //   放不下的部分卡内滚动——这是已经定下来的样子。
        // - iPad（常规宽度）：两栏布局，播放器只占左上角，按钮离屏幕顶部只有
        //   316pt（实测）。只允许 `.down` 时 UIKit 会把卡片高度硬裁到 268pt，
        //   弹幕设置 8 组设置装不下、必须下拉。允许 `.up` 之后系统能把它摆到
        //   按钮下方那片大空间里，一次显示全部内容。
        //
        // 用 `horizontalSizeClass` 而不是 `userInterfaceIdiom`：iPad 分屏到很窄时
        // 会退化成紧凑宽度，那时它的可用空间和 iPhone 一样紧，也该走滚动那条路。
        let isRegularWidth = sourceView.traitCollection.horizontalSizeClass == .regular
        popover.permittedArrowDirections = isRegularWidth ? [.down, .up] : .down
        popover.delegate = self
        // 这条栏永远叠在视频上，强制深色才读得清（浅色模式下系统给黑字黑底）
        card.overrideUserInterfaceStyle = .dark

        self.onDismissed = onDismissed
        self.presented = card

        // 先让 SwiftUI 把内容排一遍，`preferredContentSize` 才有值；
        // 再按可用空间钳制。放到 present 之后设也来得及（popover 会跟着更新），
        // 但先设好可以避免卡片出现时先闪一下错误尺寸。
        // 可用空间：卡片从按钮**向上**弹出（arrowEdge = .down），所以上限是
        // 「按钮上沿到安全区顶部」这段高度。写死的上限在页内矮画面（226pt）
        // 里会算出一张比播放器还高的卡、伸到下面的页面内容上去。
        let limit = Self.availableSize(above: sourceView, cap: maxSize)

        // 量内容的自然尺寸。
        //
        // 不能用 `host.preferredContentSize`：那个值要等视图进层级、跑过一次布局
        // 才有内容（实测此刻恒为 0x0），而我们要在 present 之前就定好尺寸，
        // 否则卡片会先以错误尺寸闪一下。`sizeThatFits(in:)` 正是为此提供的：
        // 它直接按给定可用空间把内容排一遍并回报所需尺寸，不需要在屏。
        // 量出内容的自然尺寸并夹进可用空间。
        //
        // 高度按**不限**提议去量：`ScrollView`（弹幕设置卡就是）在有限提议下会
        // 直接填满提议高度，于是「内容只有 300pt、卡片却撑到 460pt」，底部一大块
        // 空白；不限提议时它报的是内容自身高度，正是我们要的。
        // 宽度仍按可用宽度量，这样长文案的换行/占宽才准。
        let unbounded = CGSize(width: limit.width, height: .greatestFiniteMagnitude)
        let clamped = Self.clamp(host.sizeThatFits(in: unbounded), to: limit)
        card.preferredContentSize = clamped

        presenter.present(card, animated: true)
    }

    /// 按钮上方的真实可用空间（窗口坐标，扣掉安全区）。
    ///
    /// 宽度按屏宽留边；高度取「按钮上沿 - 安全区顶部 - 一点余量」。
    /// 这样页内矮画面里卡片不会高过播放器，全屏横屏下又能用满高度。
    private static func availableSize(above sourceView: UIView, cap: CGSize) -> CGSize {
        guard let window = sourceView.window else { return cap }
        let insets = window.safeAreaInsets
        let screen = window.bounds.size

        // 宽度：屏宽去掉安全区与左右各 12pt 呼吸
        let width = max(screen.width - insets.left - insets.right - 24, 160)

        // 高度：**不能**只看「按钮上方有多少空间」。
        //
        // 按钮在画面底部时，上方空间就是可用高度，这是对的；但 iPad 是两栏布局、
        // 播放器只占左上角一小块，那颗按钮离屏幕顶部只有 316pt（实测），
        // 于是「上方空间」算出 268pt——弹幕设置卡有 8 组设置，268pt 装不下，
        // 系统就把它变成可滚动，用户得下拉才看得到「显示类型」「允许重叠」。
        //
        // 所以高度取「屏幕能给的」而不是「按钮上方剩的」：popover 是系统呈现的
        // 浮层，本来就不受发起视图的边界限制，系统会自己把它摆到能放下的位置
        // （必要时箭头方向也会自动调整）。`cap` 仍作为设计意图参与，避免
        // 内容很少时卡片被无谓拉高——真正的高度由内容自己决定（见上面
        // `sizeThatFits`），这里只是给它一个不至于被裁的上限。
        let room = max(screen.height - insets.top - insets.bottom - 24, 160)
        let height = min(cap.height, room)
        return CGSize(width: min(cap.width, width), height: height)
    }

    /// 把内容算出来的自然尺寸夹进可用空间。
    ///
    /// 下限只用于**防退化**：内容若因布局时序报回 0，卡片会缩成一条线。
    /// 所以这个下限给得很小（够放一行字），不能像之前那样给 160pt——
    /// 那会让「0.75×」这种窄内容也被撑成 160pt，右侧一大块空白，
    /// 正是「卡片一样大、有些很多空白」的来源。宽度该由内容自己说了算。
    private static func clamp(_ size: CGSize, to maxSize: CGSize) -> CGSize {
        let floor = CGSize(width: 96, height: 44)
        return CGSize(
            width: min(max(size.width, floor.width), maxSize.width),
            height: min(max(size.height, floor.height), maxSize.height))
    }

    /// 收掉当前卡片（没有就是空操作）。
    /// 切换卡片或进入全屏时应传 `animated: false` 以避免 UIKit 异步 dismiss 竞态导致后续 present 被丢弃。
    func dismissNow(animated: Bool = false) {
        guard let card = presented else { return }
        presented = nil
        onDismissed = nil
        // 已经被系统收走时不再 dismiss，否则会撞上「presenting 不存在」
        guard card.presentingViewController != nil else { return }
        card.dismiss(animated: animated)
    }

    // MARK: UIPopoverPresentationControllerDelegate

    /// 关键：iPhone 紧凑宽度下系统默认会把 popover 退化成全屏 sheet。
    /// 返回 `.none` 才是「仍然按 popover 呈现」——按钮上方那张带箭头的小卡。
    func adaptivePresentationStyle(
        for controller: UIPresentationController,
        traitCollection: UITraitCollection
    ) -> UIModalPresentationStyle {
        .none
    }

    /// 旋屏/尺寸变化时不要强行收起，让系统自己重新定位
    func popoverPresentationControllerShouldDismissPopover(
        _ popoverPresentationController: UIPopoverPresentationController
    ) -> Bool {
        true
    }

    func popoverPresentationControllerDidDismissPopover(
        _ popoverPresentationController: UIPopoverPresentationController
    ) {
        finishDismissal()
    }

    /// 点外面、滑动收起等「系统自己把卡收了」的路径都走这里
    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        finishDismissal()
    }

    private func finishDismissal() {
        presented = nil
        let callback = onDismissed
        onDismissed = nil
        callback?()
    }

    /// 从窗口根往下沿 `presentedViewController` 链找到最顶层那个。
    ///
    /// 页内：页面根控制器。AVKit 全屏中：`AVFullScreenViewController`
    /// （实测层级就是 `root=UIHostingController… presented=AVFullScreenViewController`），
    /// 卡片因此浮在全屏画面之上，而不是被它盖住。
    private static func topmostPresenter(in window: UIWindow) -> UIViewController? {
        guard var top = window.rootViewController else { return nil }
        while let next = top.presentedViewController, !next.isBeingDismissed {
            // 别把我们自己那张卡当成呈现者，否则会套娃
            if next is CardViewController { break }
            top = next
        }
        return top
    }
}

/// 卡片本体：一个只装 SwiftUI 宿主的容器控制器。
///
/// 单独建一个类的理由：要给它挂 `UIPopoverPresentationControllerDelegate`，
/// 还要让「最顶层呈现者」能认出它并跳过（见上面那个 break）。
@MainActor
final class CardViewController: UIViewController {
    private let root: UIViewController

    init(root: UIViewController) {
        self.root = root
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        addChild(root)
        // 用约束而不是 frame：`viewDidLoad` 这一刻本控制器的 view 还是零尺寸，
        // 按当时的 bounds 设 frame 会让内容永远停在 0x0——autoresizing 从零帧
        // 出发也不会自己长回来，结果就是「popover 已经呈现、位置也对，但里面
        // 什么都没有」。约束跟着容器走，尺寸什么时候定下来都能填满。
        view.addSubview(root.view)
        root.didMove(toParent: self)
    }

    /// 每一轮布局都把内容填满容器。
    ///
    /// 不用约束、也不在 `viewDidLoad` 里按 bounds 设 frame：那一刻本控制器的
    /// view 还是零尺寸，之后 popover 才把它定到真实大小——两种做法都会让内容
    /// 停在 0x0（表现为「popover 已呈现、位置也对，但里面什么都没有」）。
    /// 在这里跟随 bounds 是最稳的：尺寸什么时候定下来都能填满。
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if root.view.frame != view.bounds {
            root.view.frame = view.bounds
        }
    }

    /// popover 的尺寸来源：内容要多大就报多大
    override var preferredContentSize: CGSize {
        get { super.preferredContentSize }
        set { super.preferredContentSize = newValue }
    }
}

// MARK: - 按钮锚点

/// 一颗透明的 UIView，塞在按钮的 label 里，用来给 popover 当
/// `sourceView` / 箭头指向。
///
/// SwiftUI 的按钮自己没有独立视图（整棵控件树画在同一个 hosting view 里），
/// 所以拿不到「这颗按钮的框」。`UIViewRepresentable` 会真的建一个 UIView
/// 挂进层级，它的 frame 就是按钮的位置——popover 要的正是这个。
/// 一个引用盒子：装着锚点那个真实 UIView，供呈现卡片时当 sourceView 用。
final class IOSCardAnchorBox {
    weak var view: UIView?
}

struct IOSCardAnchor: UIViewRepresentable {
    let box: IOSCardAnchorBox

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        // 不吃触摸：它只是给 popover 指个位置，按钮的点击要照常落到 SwiftUI 上
        view.isUserInteractionEnabled = false
        box.view = view
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        // 视图被复用/重建时重新登记，别拿着一块已经离开层级的旧视图
        box.view = uiView
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: ()) {
        uiView.removeFromSuperview()
    }
}

#endif
