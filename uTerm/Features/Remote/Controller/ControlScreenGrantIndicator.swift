import AppKit
import SwiftUI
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
        let hosting = NSHostingView(rootView: content)
        let size = hosting.fittingSize
        let panel = self.panel ?? Self.makePanel()
        panel.contentView = hosting
        panel.setContentSize(size)
        if let screen = NSScreen.main {
            let visible = screen.visibleFrame
            let top = ControlScreenGrantIndicatorView.shadowInsets.top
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

struct ControlScreenGrantIndicatorView: View {
    struct Item: Identifiable, Equatable {
        let id: String
        let macName: String
        let callerName: String
    }

    let items: [Item]
    let onStop: (String) -> Void

    static let shadowRadius: CGFloat = 12
    static let shadowOffset: CGFloat = 4
    /// 阴影要在面板里淡完：面板按内容大小定，四周不留够，阴影会在窗口边上被截成一个矩形。
    /// 留 2.5 倍半径、再按偏移往下挪，最外一圈的不透明度才降到 1/255 以下（2 倍时还剩约 3/255，看得出来）。
    static let shadowSpread = shadowRadius * 2.5
    static let shadowInsets = EdgeInsets(top: shadowSpread - shadowOffset, leading: shadowSpread,
                                         bottom: shadowSpread + shadowOffset, trailing: shadowSpread)

    var body: some View {
        VStack(spacing: 8) {
            ForEach(items) { item in
                HStack(spacing: 10) {
                    Image(systemName: "cursorarrow.motionlines")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 24, height: 24)
                        .background { Circle().fill(UD.accent) }
                    Text("\(item.callerName) 正在操作「\(item.macName)」的屏幕")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(UD.text)
                        .lineLimit(1)
                    Button("停止") { onStop(item.id) }
                        .buttonStyle(.udPlain)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(UD.danger)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background { Capsule().fill(UD.danger.opacity(0.12)) }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background { Capsule().fill(UD.panel)
                    .shadow(color: .black.opacity(0.16), radius: Self.shadowRadius,
                            y: Self.shadowOffset) }
                .fixedSize()
                .help("本机的程序正在操作那台 Mac。点「停止」立即结束。")
            }
        }
        .padding(ControlScreenGrantIndicatorView.shadowInsets)
    }
}
