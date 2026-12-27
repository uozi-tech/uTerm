import AppKit
import Observation
import UDesignKit

/// 互传时的进度与提示。远程桌面窗口、独立远程窗口（另一个进程）、粘贴到别的 App 时都用同一处，所以是一条浮在屏幕上方的
/// 面板，不挂在哪扇窗口里。
@MainActor
@Observable
final class RemoteShareStatus {
    static let shared = RemoteShareStatus(showsPanel: true)

    struct Row: Identifiable {
        let id: UUID
        let title: String
        /// nil = 一句提示，过几秒自己消失。
        let progress: RemoteShareProgress?
        let cancel: (@MainActor () -> Void)?
        var visible = false
    }

    private(set) var rows: [Row] = []
    /// 进度条的刷新节拍：有进度时一秒 5 次，没有就不走。
    private(set) var tick = 0
    /// 很快就完的不闪一下面板。
    static let showDelay: Duration = .milliseconds(600)
    static let noteSeconds: Duration = .seconds(5)

    @ObservationIgnored private let showsPanel: Bool
    @ObservationIgnored private var panel: NSPanel?
    @ObservationIgnored private var ticker: Task<Void, Never>?

    init(showsPanel: Bool = false) {
        self.showsPanel = showsPanel
    }

    func begin(_ title: String, progress: RemoteShareProgress, cancel: @escaping @MainActor () -> Void) -> UUID {
        let id = UUID()
        rows.append(Row(id: id, title: title, progress: progress, cancel: cancel))
        reveal(id, after: Self.showDelay)
        return id
    }

    func end(_ id: UUID) {
        rows.removeAll { $0.id == id }
        refresh()
    }

    func note(_ text: String) {
        AppLogger.notice("互传：\(text)", category: RemoteLog.category)
        guard !rows.contains(where: { $0.progress == nil && $0.title == text }) else { return }
        let id = UUID()
        rows.append(Row(id: id, title: text, progress: nil, cancel: nil, visible: true))
        refresh()
        Task { [weak self] in
            try? await Task.sleep(for: Self.noteSeconds)
            self?.end(id)
        }
    }

    private func reveal(_ id: UUID, after delay: Duration) {
        Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, let index = self.rows.firstIndex(where: { $0.id == id }) else { return }
            self.rows[index].visible = true
            self.refresh()
        }
    }

    private func refresh() {
        guard showsPanel else { return }
        let shown = rows.contains(where: \.visible)
        if shown, rows.contains(where: { $0.visible && $0.progress != nil }) {
            if ticker == nil {
                ticker = Task { [weak self] in
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .milliseconds(200))
                        self?.tick &+= 1
                    }
                }
            }
        } else {
            ticker?.cancel()
            ticker = nil
        }
        guard shown else {
            panel?.orderOut(nil)
            return
        }
        let panel = self.panel ?? Self.makePanel()
        let content = RemoteShareStatusView(status: self)
        let size = content.fittingSize
        panel.contentView = content
        panel.setContentSize(size)
        if let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: visible.midX - size.width / 2,
                                         y: visible.maxY - size.height + RemoteShareStatusView.shadowInset - 8))
        }
        panel.orderFrontRegardless()
        self.panel = panel
    }

    private static func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        return panel
    }
}

/// 几条叠起来的浮条。
final class RemoteShareStatusView: SettingsSectionView {
    /// 四周留给阴影淡完的地方。
    static let shadowInset: CGFloat = 30

    init(status: RemoteShareStatus) {
        super.init()
        let rows = NSStackView(views: status.rows.filter(\.visible).map { row($0, status) })
        rows.orientation = .vertical
        rows.spacing = 8
        let inset = Self.shadowInset
        fill(with: rows, insets: NSEdgeInsets(top: inset, left: inset, bottom: inset, right: inset))
    }

    private func row(_ row: RemoteShareStatus.Row, _ status: RemoteShareStatus) -> NSView {
        let title = UDLabel(row.title, style: .emphasis, lines: 2, yieldsWidth: true)
        title.widthAnchor.constraint(lessThanOrEqualToConstant: 330).isActive = true
        var lines: [NSView] = [title]
        if let progress = row.progress {
            let bar = UDLinearBarView(height: 4).pinned(width: 260), size = UDLabel(style: .metric, color: UDNSColor.text2, lines: 1)
            observe {
                _ = status.tick
                let now = progress.snapshot
                bar.progress = now.fraction
                size.text = "\(Self.size(now.doneBytes)) / \(Self.size(now.totalBytes))"
            }
            lines += [bar, size]
        }
        let text = NSStackView(views: lines)
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 4
        var parts: [NSView] = [UDSymbolView(row.progress == nil ? "info.circle" : "arrow.left.arrow.right", size: 12, weight: .semibold, color: UDNSColor.text2), text]
        if let cancel = row.cancel { parts.append(UDButtonView(String(localized: "取消"), style: .ghost, height: 24, onPress: cancel)) }
        return FloatingCard(UDDialogStack.row(parts, spacing: 10), radius: 12, insets: NSEdgeInsets(top: 9, left: 14, bottom: 9, right: 14))
    }

    private static func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
}
