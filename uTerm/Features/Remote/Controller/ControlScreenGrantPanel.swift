import AppKit
import SwiftUI
import UDesignKit

/// 命令行里的程序第一次要看 / 操作某台配对过的 Mac 的屏幕时弹的面板：「允许 claude 查看并操作「工作室 Mac」的屏幕？」。
/// 那台 Mac 屏上有系统授权框时，程序的每个输入动作也经它问一次（`Request.Kind.consent`，带动作描述与框的截图）。
/// 同 `RemoteDeviceGroupPrompt` 是独立的浮动面板（没开任何窗口也能弹），不激活 App。
/// 状态都在 `ControlScreenGrants`（排队的请求只显示第一个），这里只管显示与转发点按。
@MainActor
final class ControlScreenGrantPanel {
    private let grants: ControlScreenGrants
    private var panel: NSPanel?
    private var shown: UUID?

    init(grants: ControlScreenGrants) {
        self.grants = grants
        observe()
    }

    private func observe() {
        withObservationTracking {
            _ = grants.pending
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.update()
                    self?.observe()
                }
            }
        }
        update()
    }

    private func update() {
        guard let request = grants.pending else {
            close()
            return
        }
        guard shown != request.id else { return }
        close()
        shown = request.id
        let grants = self.grants
        let hosting = NSHostingView(rootView: ControlScreenGrantView(request: request) { answer in
            await grants.respond(request.id, allow: answer != .deny, watch: answer == .allowAndWatch)
        })
        hosting.frame.size = hosting.fittingSize
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: hosting.fittingSize),
                            styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.contentView = hosting
        panel.center()
        panel.orderFrontRegardless()
        self.panel = panel
    }

    private func close() {
        panel?.orderOut(nil)
        panel = nil
        shown = nil
    }
}

struct ControlScreenGrantView: View {
    /// 面板上点了哪个按钮。「允许并观看」只出现在开会话的授权上。
    enum Answer: Equatable {
        case deny
        case allow
        /// 允许，并在本机打开那台 Mac 的屏幕窗口旁观（`RemoteDesktopWatchRouter`）。
        case allowAndWatch
    }

    let request: ControlScreenGrants.Request
    let respond: (Answer) async -> Void
    @State private var answered = false

    var body: some View {
        switch request.kind {
        case .session: sessionBody
        case .consent(let action, let image): consentBody(action: action, image: image)
        }
    }

    private var sessionBody: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "cursorarrow.motionlines")
                    .font(.system(size: 22))
                    .foregroundStyle(UD.accent)
                VStack(alignment: .leading, spacing: 4) {
                    Text("允许「\(request.caller.name)」查看并操作「\(request.macName)」的屏幕？")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(UD.text)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("它会截取那台 Mac 的屏幕、移动鼠标、点按与打字，直到它退出、闲置 15 分钟，或你点「停止」。那台 Mac 上会一直显示提示条。")
                        .font(.system(size: 12))
                        .foregroundStyle(UD.text2)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(callerLine)
                        .font(.system(size: 11.5))
                        .foregroundStyle(UD.text3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack {
                Spacer()
                UDButton(title: String(localized: "拒绝", comment: "拒绝让程序操作远程 Mac 的屏幕"), style: .secondary) { answer(.deny) }
                UDButton(title: String(localized: "允许并观看", comment: "允许程序操作远程 Mac 的屏幕，并在本机打开那台 Mac 的屏幕旁观"),
                         style: .secondary) { answer(.allowAndWatch) }
                    .help(String(localized: "允许，并在这台 Mac 上打开它的屏幕，只看不操作；要自己操作时点窗口顶上的「接管」"))
                UDButton(title: String(localized: "允许", comment: "允许程序操作远程 Mac 的屏幕"), style: .primary) { answer(.allow) }
            }
        }
        .padding(20)
        .frame(width: 460)
        .background(UD.panel)
    }

    /// 屏上有系统授权框：确认程序的这一个动作。
    private func consentBody(action: String, image: Data?) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.shield")
                    .font(.system(size: 22))
                    .foregroundStyle(UD.warning)
                VStack(alignment: .leading, spacing: 4) {
                    Text("确认让「\(request.caller.name)」操作「\(request.macName)」上的系统授权框？")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(UD.text)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("要做的操作：\(action)")
                        .font(.system(size: 12))
                        .foregroundStyle(UD.text)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("系统授权框会改变那台 Mac 的隐私设置，确认是你想要的再允许。只放行这一次操作。")
                        .font(.system(size: 12))
                        .foregroundStyle(UD.text2)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(callerLine)
                        .font(.system(size: 11.5))
                        .foregroundStyle(UD.text3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let image, let picture = NSImage(data: image) {
                Image(nsImage: picture)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(maxWidth: 380, maxHeight: 300)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .frame(maxWidth: .infinity)
                    .accessibilityLabel(Text("那台 Mac 屏上的系统授权框"))
            }
            HStack {
                Spacer()
                UDButton(title: String(localized: "拒绝", comment: "拒绝让程序操作远程 Mac 的屏幕"), style: .secondary) { answer(.deny) }
                UDButton(title: String(localized: "允许这一次", comment: "确认程序在远程 Mac 的系统授权框上做这一次操作"),
                         style: .primary) { answer(.allow) }
            }
        }
        .padding(20)
        .frame(width: 420)
        .background(UD.panel)
    }

    private var callerLine: String {
        let base = String(localized: "发起的程序：\(request.caller.name)（进程 \(String(request.caller.pid))）")
        guard let claimed = request.caller.claimedName, !claimed.isEmpty, claimed != request.caller.name else { return base }
        return base + "\n" + String(localized: "它自称「\(claimed)」，仅供参考")
    }

    private func answer(_ answer: Answer) {
        guard !answered else { return }
        answered = true
        // 解锁没过（应用锁）时请求还在：放开按钮，可以再点。
        Task {
            await respond(answer)
            answered = false
        }
    }
}
