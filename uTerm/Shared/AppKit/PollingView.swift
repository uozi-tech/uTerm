import AppKit

/// 在窗口里时隔几秒刷新一次的一块（后台程序的状态这类没有通知可听的）。
class PollingView: SettingsSectionView {
    private var polling: Task<Void, Never>?

    func refresh() async {}

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        polling?.cancel()
        polling = window == nil ? nil : Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }
}
