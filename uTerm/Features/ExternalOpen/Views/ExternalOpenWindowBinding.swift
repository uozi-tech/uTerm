import AppKit

/// 窗口级的「打开 / 下载…」接线（工作区窗口与独立 SFTP 窗口共用），盖在页面最上面，没有提示的地方鼠标穿过去：
/// - 接 `.remoteFileCommand`（预览区、预览标签右键发出；只在 key window 上执行）；
/// - 右下角的提示；
/// - 关窗前检查没上传的改动。
final class ExternalOpenLayer: SettingsSectionView {
    /// 窗口当前负责执行命令、显示提示的那一份（独立 SFTP 窗口 = 当前标签的），和「下载…」进哪条传输队列。
    struct Target {
        let coordinator: ExternalOpenCoordinator
        let files: FileBrowserModel
    }

    private let all: () -> [ExternalOpenCoordinator]

    /// - Parameter all: 关窗时要检查的全部（独立 SFTP 窗口 = 所有标签的）。
    init(target: @escaping () -> Target?, all: @escaping () -> [ExternalOpenCoordinator]) {
        self.all = all
        super.init()
        observe(distinct: { target().map { ObjectIdentifier($0.coordinator) } }, apply: { [weak self] _ in
            guard let self else { return }
            subviews.forEach { $0.removeFromSuperview() }
            if let target = target() { fill(with: ToastStack(coordinator: target.coordinator)) }
        })
        // 通知广播到所有窗口，只让发起操作的前台窗口处理。
        on(.remoteFileCommand, userInfo: { [weak self] info in
            guard self?.window?.isKeyWindow == true, let target = target(), let command = info[RemoteFileCommand.userInfoKey] as? RemoteFileCommand else { return }
            switch command {
            case .open(let path, let route): Task { await target.coordinator.open(remotePath: path, route: route) }
            case .download(let path, let size): RemoteFileDownload.saveAs(remotePath: path, size: size, using: target.files)
            }
        })
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window { WindowCloseProxy.installed(on: window).coordinators = all }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }
}
