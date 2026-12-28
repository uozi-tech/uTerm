import AppKit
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
        let page = ControlScreenGrantView(request: request) { answer in
            await grants.respond(request.id, allow: answer != .deny, watch: answer == .allowAndWatch)
        }
        page.layoutSubtreeIfNeeded()
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: page.fittingSize),
                            styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.contentView = page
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

final class ControlScreenGrantView: SheetPage {
    /// 面板上点了哪个按钮。「允许并观看」只出现在开会话的授权上。
    enum Answer: Equatable {
        case deny
        case allow
        /// 允许，并在本机打开那台 Mac 的屏幕窗口旁观（`RemoteDesktopWatchRouter`）。
        case allowAndWatch
    }

    private let respond: (Answer) async -> Void
    private var hasAnswered = false

    init(request: ControlScreenGrants.Request, respond: @escaping (Answer) async -> Void) {
        self.respond = respond
        let isSession = if case .session = request.kind { true } else { false }
        super.init(width: isSession ? 460 : 420)
        let caller = request.caller.name, mac = request.macName
        func button(_ title: String, _ style: UDButtonView.Style, _ answer: Answer) -> UDButtonView {
            UDButtonView(title, style: style) { [weak self] in self?.answer(answer) }
        }
        let deny = button(String(localized: "拒绝", comment: "拒绝让程序操作远程 Mac 的屏幕"), .secondary, .deny)
        switch request.kind {
        case .session:
            let watch = button(String(localized: "允许并观看", comment: "允许程序操作远程 Mac 的屏幕，并在本机打开那台 Mac 的屏幕旁观"), .secondary, .allowAndWatch)
            watch.toolTip = String(localized: "允许，并在这台 Mac 上旁观。点「接管」可自行操作。")
            setContent([
                Self.header("cursorarrow.motionlines", UDNSColor.accentInk, String(localized: "允许「\(caller)」查看并操作「\(mac)」的屏幕？"),
                            [(String(localized: "它可截取屏幕并操作键盘鼠标，直到退出、闲置 15 分钟或你点「停止」。"), UDNSColor.text2), (Self.callerLine(request), UDNSColor.text3)]),
                Self.buttons([deny, watch, button(String(localized: "允许", comment: "允许程序操作远程 Mac 的屏幕"), .primary, .allow)]),
            ])
        // 屏上有系统授权框：确认程序的这一个动作。
        case .consent(let action, let image):
            var rows = [Self.header("exclamationmark.shield", UDNSColor.warning, String(localized: "确认让「\(caller)」操作「\(mac)」上的系统授权框？"),
                                    [(String(localized: "要做的操作：\(action)"), UDNSColor.text), (String(localized: "此操作会更改那台 Mac 的隐私设置。仅允许这一次。"), UDNSColor.text2),
                                     (Self.callerLine(request), UDNSColor.text3)])]
            if let picture = image.flatMap(NSImage.init(data:)), picture.size.width > 0, picture.size.height > 0 { rows.append(Self.picture(picture)) }
            rows.append(Self.buttons([deny, button(String(localized: "允许这一次", comment: "确认程序在远程 Mac 的系统授权框上做这一次操作"), .primary, .allow)]))
            setContent(rows)
        }
    }

    private static func header(_ symbol: String, _ tint: NSColor, _ title: String, _ lines: [(text: String, color: NSColor)]) -> NSView {
        let labels = [UDLabel(title, style: UDTextStyle(size: 14, line: 20, weight: .semibold), yieldsWidth: true)] + lines.map { UDLabel($0.text, style: .note, color: $0.color, yieldsWidth: true) }
        let row = UDDialogStack.row([UDSymbolView(symbol, size: 22, color: tint), UDDialogStack.group(labels, spacing: 4)], spacing: 10)
        row.alignment = .top
        return row
    }

    private static func picture(_ image: NSImage) -> NSView {
        let scale = min(1, 380 / image.size.width, 300 / image.size.height)
        let view = NSImageView(image: image).pinned(width: image.size.width * scale, height: image.size.height * scale)
        view.imageScaling = .scaleProportionallyUpOrDown
        view.setAccessibilityLabel(String(localized: "那台 Mac 屏上的系统授权框"))
        let box = NSView()
        view.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(view)
        NSLayoutConstraint.activate([view.centerXAnchor.constraint(equalTo: box.centerXAnchor), view.topAnchor.constraint(equalTo: box.topAnchor), view.bottomAnchor.constraint(equalTo: box.bottomAnchor)])
        return box
    }

    private static func callerLine(_ request: ControlScreenGrants.Request) -> String {
        let base = String(localized: "发起的程序：\(request.caller.name)（进程 \(String(request.caller.pid))）")
        guard let claimed = request.caller.claimedName, !claimed.isEmpty, claimed != request.caller.name else { return base }
        return base + "\n" + String(localized: "它自称「\(claimed)」，仅供参考")
    }

    private func answer(_ answer: Answer) {
        guard !hasAnswered else { return }
        hasAnswered = true
        // 解锁没过（应用锁）时请求还在：放开按钮，可以再点。
        Task {
            await respond(answer)
            hasAnswered = false
        }
    }
}
