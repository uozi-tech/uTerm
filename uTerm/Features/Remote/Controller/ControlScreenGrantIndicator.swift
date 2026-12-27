import AppKit
import UDesignKit

/// 本机命令行里的程序正操作着某台配对过的 Mac 的屏幕时，屏幕顶部正中常驻一条：「claude 正在操作「工作室 Mac」· 停止」。
/// 每份授权一条。点「停止」立即结束那份授权（命令行正在等的那次回 `grant_stopped`，那台 Mac 上的提示条随之消失）。
/// 浮动面板，不抢焦点（被控端那头的提示在菜单栏里，见 `RemoteDesktopIndicator`）。
@MainActor
final class ControlScreenGrantIndicator {
    private let grants: ControlScreenGrants
    private var panel: NSPanel?
    private var shown: [Shown] = []

    private struct Shown: Equatable {
        let macID: String
        let macName: String
        let callerName: String
    }

    init(grants: ControlScreenGrants) {
        self.grants = grants
        observe()
    }

    private func observe() {
        withObservationTracking {
            _ = grants.grants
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
        let current = grants.grants.values
            .sorted { $0.approvedAt < $1.approvedAt }
            .map { Shown(macID: $0.id, macName: $0.macName, callerName: $0.caller.name) }
        guard !current.isEmpty else {
            close()
            return
        }
        guard current != shown else { return }
        shown = current
        let grants = self.grants
        let content = ControlScreenGrantIndicatorView(items: current.map {
            .init(id: $0.macID, macName: $0.macName, callerName: $0.callerName)
        }) { macID in
            grants.end(macID, reason: .stoppedHere)
        }
        let size = content.fittingSize
        let panel = self.panel ?? Self.makePanel()
        panel.contentView = content
        panel.setContentSize(size)
        if let screen = NSScreen.main {
            let visible = screen.visibleFrame
            let top = ControlScreenGrantIndicatorView.shadowInset
            panel.setFrameOrigin(NSPoint(x: visible.midX - size.width / 2, y: visible.maxY - size.height + top - 8))
        }
        panel.orderFrontRegardless()
        self.panel = panel
    }

    private static func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isMovableByWindowBackground = true
        return panel
    }

    private func close() {
        panel?.orderOut(nil)
        shown = []
    }
}

final class ControlScreenGrantIndicatorView: NSView {
    struct Item: Equatable {
        let id: String
        let macName: String
        let callerName: String
    }

    /// 四周留给阴影淡完的地方：面板按内容大小定，不留够，阴影会在窗口边上被截成一个矩形。
    static let shadowInset: CGFloat = 30

    init(items: [Item], onStop: @escaping (String) -> Void) {
        super.init(frame: .zero)
        let rows = NSStackView(views: items.map { item in
            let stop = UDButtonView(String(localized: "停止"), style: .danger, height: 24) { onStop(item.id) }
            let label = UDLabel(String(localized: "\(item.callerName) 正在操作「\(item.macName)」的屏幕"), style: .emphasis, lines: 1)
            let card = FloatingCard(UDDialogStack.row([UDSymbolView("cursorarrow.motionlines", size: 13, weight: .semibold, color: UDNSColor.accentInk), label, stop], spacing: 10),
                                    radius: 19, insets: NSEdgeInsets(top: 7, left: 14, bottom: 7, right: 8))
            card.toolTip = String(localized: "本机的程序正在操作那台 Mac。点「停止」立即结束。")
            return card
        })
        rows.orientation = .vertical
        rows.spacing = 8
        let inset = Self.shadowInset
        fill(with: rows, insets: NSEdgeInsets(top: inset, left: inset, bottom: inset, right: inset))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}
