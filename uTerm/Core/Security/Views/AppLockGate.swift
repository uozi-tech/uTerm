import AppKit
import UDesignKit
import SwiftUI

/// 把应用锁挂到任意 Scene 根视图：未解锁时**不挂载受保护内容**，只展示
/// `LockCoverView`，并触发一次启动验证（多窗口由 `AppLockModel` 内 guard 收敛）。
///
/// 不能用 `content.overlay { ... }`：overlay 只是视觉遮挡，底层 `WelcomeView.task`
/// 仍会在验证前执行，包括恢复上次窗口、读取凭据和启动 SSH 转发。条件挂载让应用锁
/// 成为真正的执行边界，而不只是遮罩。
struct AppLockGate: ViewModifier {
    let model: AppLockModel   // @Observable：在 body 里读 isUnlocked 即建立依赖
    /// 锁着时也挂内容：替远端（手机、另一台 Mac）开的终端窗口——shell 要起来，远端才拿得到会话。
    /// 内容照样被不透明的锁屏盖住，键盘也由 `AppLockKeyShield` 挡下，这台 Mac 前的人看不到、敲不进去。
    var mountsContentWhileLocked = false

    func body(content: Content) -> some View {
        ZStack {
            if model.isUnlocked || mountsContentWhileLocked {
                content
                    .transition(.opacity)
            }
            if !model.isUnlocked {
                LockCoverView(model: model, shieldsKeyboard: mountsContentWhileLocked)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.25), value: model.isUnlocked)
        .task { await model.startInitialAuthIfNeeded() }
    }
}

extension View {
    /// 顺现有 `.modifier(AppAppearanceSync).modifier(LocaleOverride)` 链接入应用锁。
    func appLockGate(_ model: AppLockModel, mountsContentWhileLocked: Bool = false) -> some View {
        modifier(AppLockGate(model: model, mountsContentWhileLocked: mountsContentWhileLocked))
    }
}

/// 远端（手机、另一台 Mac）要用这台 Mac 上的终端时，应用锁怎么让路。
///
/// 远端已经过了配对（设备组）的认证；它要的终端由 App 开窗口起 shell、接回上次的会话，而应用锁着的窗口不挂内容、
/// 还会在这台 Mac 上弹 Touch ID——Mac 前可能没有人，远端也按不了，只能等到超时。所以：
/// - `begin`：首验让给本人（`AppLockModel.deferInitialAuth`），本人打开 uTerm 时再验；
/// - 替远端开的、远端要求露出界面后接回的终端窗口登记在这里，锁着也挂内容（`AppLockGate.mountsContentWhileLocked`），
///   盖着不透明的锁屏、键盘也挡住。
///
/// 只增不减：解锁后所有窗口本来就挂内容，留着的几个 id 不影响什么；挂上的窗口不能因为后来验证取消又卸掉（会话会丢）。
@MainActor
final class AppLockRemoteAccess {
    static let shared = AppLockRemoteAccess()
    /// 这次运行里远端要过终端。之后（解锁之前）接回的终端窗口也替它挂上内容。
    private(set) var isActive = false
    private var windowIDs: Set<UUID> = []

    func begin(_ lock: AppLockModel) {
        isActive = true
        lock.deferInitialAuth()
    }

    /// 替远端开的窗口，在 `openWindow` 之前登记。
    func admit(_ windowID: UUID) { windowIDs.insert(windowID) }

    /// 接回上次的终端窗口：远端要过终端才登记。
    func admitIfActive(_ windowID: UUID) {
        if isActive { windowIDs.insert(windowID) }
    }

    func mountsWhileLocked(_ windowID: UUID?) -> Bool { windowID.map(windowIDs.contains) ?? false }
}

/// 锁着时挂了内容的窗口里，键盘不能落到底下的终端上：这块视图占住第一响应者，按键一律吞掉。
/// 终端（`GhosttyContainerView.canTakeFocus`）见第一响应者是它就不抢焦点。
final class AppLockKeyShield: NSView {
    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        // 等这一轮布局里别的视图（终端）挂好再抢，不然会被它们随后的 makeFirstResponder 顶掉。
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, self.window === window else { return }
            window.makeFirstResponder(self)
        }
    }

    override func keyDown(with event: NSEvent) {}
    override func keyUp(with event: NSEvent) {}
    override func flagsChanged(with event: NSEvent) {}
    override func insertText(_ insertString: Any) {}
    override func doCommand(by selector: Selector) {}
}

private struct AppLockKeyShieldView: NSViewRepresentable {
    func makeNSView(context: Context) -> AppLockKeyShield { AppLockKeyShield() }
    func updateNSView(_ nsView: AppLockKeyShield, context: Context) {}
}

/// 锁屏遮罩：铺满、不透明背景（`UD.bg`）盖住底下的服务器列表 / 终端；
/// ULogo + 状态文案 + 「解锁」按钮（取消 / 失败后重触发）。系统验证弹窗浮在它之上。
private struct LockCoverView: View {
    let model: AppLockModel
    let shieldsKeyboard: Bool

    var body: some View {
        ZStack {
            UD.bg.ignoresSafeArea()
            if shieldsKeyboard {
                AppLockKeyShieldView()
            }
            VStack(spacing: 18) {
                ULogo(size: 72)
                Text(message)
                    .font(.system(size: 14))
                    .foregroundStyle(UD.text2)
                if case .authenticating = model.state {
                    UDIndeterminateBar()
                        .frame(width: 84)
                } else {
                    UDButton(title: String(localized: "解锁", comment: "应用锁屏上的解锁按钮"), style: .primary, systemImage: "lock.open") {
                        Task { await model.authenticate() }
                    }
                }
            }
            .padding(40)
        }
    }

    private var message: String { model.state.message }
}
