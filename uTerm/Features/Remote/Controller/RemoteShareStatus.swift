import AppKit
import Observation
import SwiftUI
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
        let hosting = NSHostingView(rootView: RemoteShareStatusView(status: self))
        let size = RemoteShareStatusView.panelSize(of: hosting)
        panel.contentView = hosting
        panel.setContentSize(size)
        if let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: visible.midX - size.width / 2,
                                         y: visible.maxY - size.height + RemoteShareStatusView.shadowInsets.top - 8))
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

struct RemoteShareStatusView: View {
    let status: RemoteShareStatus

    /// 四周留给阴影淡完的地方：阴影和操作指示条同一档，留白也同一份。
    static let shadowInsets = ControlScreenGrantIndicatorView.shadowInsets

    /// 面板该多大。`fittingSize` 按不换行算高度，长句换成两行后会矮一行、上沿的阴影被切掉：宽度用它的，高度按这个宽度再量一次。
    static func panelSize(of hosting: NSHostingView<Self>) -> NSSize {
        let width = hosting.fittingSize.width
        let height = NSHostingController(rootView: hosting.rootView)
            .sizeThatFits(in: NSSize(width: width, height: .greatestFiniteMagnitude)).height
        return NSSize(width: width, height: ceil(height))
    }

    var body: some View {
        VStack(spacing: 8) {
            ForEach(status.rows.filter(\.visible)) { row in
                HStack(spacing: 10) {
                    Image(systemName: row.progress == nil ? "info.circle" : "arrow.left.arrow.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(UD.text2)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: row.title)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(UD.text)
                            .lineLimit(2)
                        if let progress = row.progress {
                            RemoteShareProgressLine(progress: progress, tick: status.tick)
                        }
                    }
                    if let cancel = row.cancel {
                        Button("取消") { cancel() }
                            .buttonStyle(.udPlain)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(UD.danger)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .frame(maxWidth: 420)
                .background {
                    RoundedRectangle(cornerRadius: 12).fill(UD.panel)
                        .shadow(color: .black.opacity(0.16), radius: ControlScreenGrantIndicatorView.shadowRadius,
                                y: ControlScreenGrantIndicatorView.shadowOffset)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(Self.shadowInsets)
    }
}

private struct RemoteShareProgressLine: View {
    let progress: RemoteShareProgress
    let tick: Int

    var body: some View {
        let now = progress.snapshot
        VStack(alignment: .leading, spacing: 3) {
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(UD.border)
                    Capsule().fill(UD.accent).frame(width: max(4, proxy.size.width * now.fraction))
                }
            }
            .frame(width: 260, height: 4)
            Text(verbatim: "\(size(now.doneBytes)) / \(size(now.totalBytes))")
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(UD.text2)
        }
    }

    private func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
}
