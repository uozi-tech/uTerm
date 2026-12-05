import SwiftUI
import UIKit

/// 一棵 SwiftUI 内容放进自己的宿主，需要时在 UIKit 这一层定住：不收系统的尺寸、trait、安全区变化，放开时一次跟上。
/// 标签页外壳（`MobileTabShellController`）和工作区（`WorkspaceSlideController`）都是它。
///
/// 什么时候定住：
/// - 被别的层整个盖住（`covered`，由外面告诉；标签页外壳在工作区展开停稳之后）；
/// - 所在的 scene 刚进后台的一小段时间（`MBackgroundHold`）。系统这时为切换器拍快照，把窗口转向、换外观各做一遍再改回，
///   每一遍整棵树重排一次。实机（iPhone Duo，2026-12-05 整机 Time Profiler）：外观那几遍已经由 `mPreferredColorScheme`
///   挡掉，剩下的 3.5 秒全在 `-[UIWindow _rotateWindowToOrientation:…]` 里，这段时间内切回来界面不动。
///   定住以后这几遍里面什么都不排。代价：另一个方向的那张切换器快照是按离开时的尺寸画的（裁切），
///   横屏离开、竖屏回来时打开动画的零点几秒里看得到。过了这一小段就放开，之后和以前一样跟着系统走。
///
/// 为什么在 UIKit 这一层定：里面有 UIKit 的控制器（标签控制器、终端视图），外观与尺寸类别经 trait 直接传进去，
/// 它们又往安全区里伸，SwiftUI 那一层定尺寸、钉环境（`mFreezesWhenCovered`）管不到。视图一直在窗口上，
/// 界面照常更新（数据变化、`onChange`、里面发起的弹层都照常），只是不收系统这三样变化。
/// 外层交来的新根视图（带着外层整份环境）在定住期间先记着，放开再给。
class MFreezableHostController<Root: View>: UIViewController {
    let hosting: Hosting
    private(set) var covered = false
    /// 定住期间外层交来的最新根视图。
    private var pending: Root?
    private lazy var freeze = MHostFreeze(container: self, hosting: hosting)
    private lazy var backgroundHold = MBackgroundHold { [weak self] in self?.viewIfLoaded?.window?.windowScene }

    /// 安全区一变就告诉外面（定住时要当场补回去）。
    final class Hosting: UIHostingController<Root> {
        var onSafeAreaChange: (() -> Void)?

        override func viewSafeAreaInsetsDidChange() {
            super.viewSafeAreaInsetsDidChange()
            onSafeAreaChange?()
        }
    }

    init(rootView: Root) {
        hosting = Hosting(rootView: rootView)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var isFrozen: Bool { freeze.frozen }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        hosting.view.backgroundColor = .clear
        addChild(hosting)
        hosting.view.frame = view.bounds
        hosting.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(hosting.view)
        hosting.didMove(toParent: self)
        hosting.onSafeAreaChange = { [weak self] in self?.freeze.safeAreaDidChange() }
        backgroundHold.onChange = { [weak self] _ in self?.applyFreeze() }
    }

    func update(rootView: Root, covered: Bool = false) {
        // 还没上窗口（没排过）时没有可定住的东西：当作没被盖住，等下一次更新。
        self.covered = covered && viewIfLoaded?.window != nil
        applyFreeze()
        if isFrozen {
            pending = rootView
        } else {
            hosting.rootView = rootView
        }
    }

    /// 所在的 scene 刚进后台 / 回前台。由 `MBackgroundHold` 按系统通知调；用例直接调。
    func setBackgroundHold(_ active: Bool) {
        active ? backgroundHold.begin() : backgroundHold.end()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        freeze.containerDidLayout()
    }

    private func applyFreeze() {
        let wanted = covered || backgroundHold.active
        guard wanted != isFrozen else { return }
        guard wanted else {
            freeze.thaw()
            if let pending {
                hosting.rootView = pending
                self.pending = nil
            }
            return
        }
        freeze.freeze()
    }
}

/// 把铺满 `container` 的宿主定住 / 放开。
@MainActor
final class MHostFreeze {
    private unowned let container: UIViewController
    private unowned let hosting: UIViewController
    private(set) var frozen = false
    /// 定住那一刻里面看到的安全区。
    private var heldInsets: UIEdgeInsets?
    /// 这一轮布局里补了几次安全区。补一次系统会再报一次变化、再进来一次；两边都要往里挪这种补不平的情况下
    /// 不让它来回无止境。
    private var safeAreaFixes = 0

    init(container: UIViewController, hosting: UIViewController) {
        self.container = container
        self.hosting = hosting
    }

    /// 定住：尺寸不再跟容器，外观与尺寸类别钉在此刻，安全区记下。
    func freeze() {
        guard !frozen else { return }
        frozen = true
        hosting.view.autoresizingMask = []
        let traits = hosting.traitCollection
        hosting.traitOverrides.userInterfaceStyle = traits.userInterfaceStyle
        hosting.traitOverrides.horizontalSizeClass = traits.horizontalSizeClass
        hosting.traitOverrides.verticalSizeClass = traits.verticalSizeClass
        hosting.traitOverrides.userInterfaceLevel = traits.userInterfaceLevel
        hosting.traitOverrides.activeAppearance = traits.activeAppearance
        heldInsets = hosting.view.safeAreaInsets
    }

    /// 放开：回到容器的尺寸、系统此刻的外观与安全区。
    func thaw() {
        guard frozen else { return }
        frozen = false
        heldInsets = nil
        hosting.traitOverrides.remove(UITraitUserInterfaceStyle.self)
        hosting.traitOverrides.remove(UITraitHorizontalSizeClass.self)
        hosting.traitOverrides.remove(UITraitVerticalSizeClass.self)
        hosting.traitOverrides.remove(UITraitUserInterfaceLevel.self)
        hosting.traitOverrides.remove(UITraitActiveAppearance.self)
        hosting.additionalSafeAreaInsets = .zero
        hosting.view.frame = container.view.bounds
        hosting.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    }

    func containerDidLayout() {
        safeAreaFixes = 0
        holdSafeArea()
    }

    func safeAreaDidChange() {
        holdSafeArea()
    }

    /// 定住时窗口转了向，里面按老位置算出来的安全区会变：补回定住那一刻的值。
    /// 小了的那一边用附加安全区补上；大了的那一边附加安全区减不掉（不能为负），把视图从那一边挪开
    /// （被盖住时反正看不见；刚进后台时只落在另一个方向的那张快照里）。
    private func holdSafeArea() {
        guard frozen, let held = heldInsets, safeAreaFixes < 4 else { return }
        let now = hosting.view.safeAreaInsets
        var extra = hosting.additionalSafeAreaInsets
        var origin = hosting.view.frame.origin
        func settle(_ extra: inout CGFloat, _ held: CGFloat, _ now: CGFloat, shift: (CGFloat) -> Void) {
            let missing = held - now
            guard abs(missing) > 0.5 else { return }
            let wanted = extra + missing
            extra = max(0, wanted)
            if wanted < 0 { shift(-wanted) }
        }
        settle(&extra.top, held.top, now.top) { origin.y += $0 }
        settle(&extra.left, held.left, now.left) { origin.x += $0 }
        settle(&extra.bottom, held.bottom, now.bottom) { origin.y -= $0 }
        settle(&extra.right, held.right, now.right) { origin.x -= $0 }
        guard extra != hosting.additionalSafeAreaInsets || origin != hosting.view.frame.origin else { return }
        safeAreaFixes += 1
        hosting.additionalSafeAreaInsets = extra
        hosting.view.frame.origin = origin
    }
}

/// 所在的 scene 刚进后台的一小段时间：进后台起算，回前台或到点（`window`）结束，先到为准。
///
/// 按 UIKit 的 scene 通知走，不经 SwiftUI 的 `scenePhase`：通知在系统开始拍快照之前同步发出，当场就能定住，
/// 不用等 SwiftUI 的下一轮更新。
@MainActor
final class MBackgroundHold: NSObject {
    /// 定多久。系统那一串（转向、换外观各做一遍再改回）不定住时实机要 3.5–6 秒，定住以后快得多；
    /// 到点还没做完的那几遍照以前的样子排，不会出错。
    static let window: Duration = .seconds(10)

    private(set) var active = false
    var onChange: ((Bool) -> Void)?
    private let window: Duration
    private let scene: () -> UIScene?
    private var timeout: Task<Void, Never>?

    init(center: NotificationCenter = .default, window: Duration = MBackgroundHold.window,
         scene: @escaping () -> UIScene?) {
        self.window = window
        self.scene = scene
        super.init()
        center.addObserver(self, selector: #selector(didEnterBackground(_:)),
                           name: UIScene.didEnterBackgroundNotification, object: nil)
        center.addObserver(self, selector: #selector(willEnterForeground(_:)),
                           name: UIScene.willEnterForegroundNotification, object: nil)
    }

    func begin() {
        timeout?.cancel()
        timeout = Task { [weak self, window] in
            try? await Task.sleep(for: window)
            guard !Task.isCancelled else { return }
            self?.end()
        }
        guard !active else { return }
        active = true
        onChange?(true)
    }

    func end() {
        timeout?.cancel()
        timeout = nil
        guard active else { return }
        active = false
        onChange?(false)
    }

    private func isOurs(_ notification: Notification) -> Bool {
        guard let scene = scene() else { return false }
        return notification.object as? UIScene === scene
    }

    @objc private func didEnterBackground(_ notification: Notification) {
        if isOurs(notification) { begin() }
    }

    @objc private func willEnterForeground(_ notification: Notification) {
        if isOurs(notification) { end() }
    }
}
