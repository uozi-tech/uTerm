import AppKit
import UDesignKit

/// 一台 SSH 主机在 Tolo 里的状态和能做的事。主机详情里、设置里是同一个。
final class ToloHostControl: SettingsSectionView {
    @MainActor @Observable
    fileprivate final class State {
        var failure: String?
        var isWorking = false
    }

    private let server: UUID
    private let name: String
    private let hosts: ToloSSHHosts
    private let state = State()

    private var host: ToloSSHHost? { hosts.host(server) }

    init(server: UUID, name: String, hosts: ToloSSHHosts = .shared, title: String = "Tolo") {
        self.server = server
        self.name = name
        self.hosts = hosts
        super.init()
        let dot = UDStatusDotView(color: UDNSColor.text4, diameter: 7), status = UDLabel(style: .note, yieldsWidth: true), bar = UDIndeterminateBarView().pinned(width: 40)
        status.isSelectable = true
        let more = UDMoreButtonView(help: String(localized: "更多")) { [weak self] in self?.menuItems ?? [] }
        let text = UDDialogStack.group([UDLabel(title, style: UDTextStyle(size: 12.5, line: 17, weight: .medium), yieldsWidth: true), status], spacing: 2)
        fill(with: BorderedBox(UDDialogStack.row([dot, text, bar, more], spacing: 8), insets: NSEdgeInsets(top: 9, left: 12, bottom: 9, right: 8), radius: 9))
        observe { [weak self] in
            guard let self else { return }
            let phase = host?.phase ?? .idle
            dot.color = Self.tint(phase)
            status.text = state.failure ?? phase.summary(isUpdateWaiting: host?.isUpdateWaiting == true)
            status.color = state.failure == nil && !phase.isProblem ? UDNSColor.text3 : UDNSColor.danger
            bar.isHidden = !state.isWorking
            more.isHidden = state.isWorking
        }
    }

    private var menuItems: [UDMenuItem] {
        var items: [UDMenuItem] = []
        if host?.phase == .connected { items.append(UDMenuItem(label: String(localized: "打开 Tolo"), systemImage: ToloEntry.icon) { ToloHost.openWindow?() }) }
        if host?.isUpdateWaiting == true {
            items.append(UDMenuItem(label: String(localized: "更新"), systemImage: "arrow.down.circle") { [weak self] in self?.askToUpdate() })
        }
        if host?.isActive == true {
            items.append(UDMenuItem(label: String(localized: "断开"), systemImage: "bolt.horizontal.circle") { [weak self, hosts, server] in self?.run { await hosts.disconnect(server) } })
        } else {
            items.append(UDMenuItem(label: String(localized: "重新连接"), systemImage: "arrow.clockwise") { [state, hosts, server] in
                state.failure = nil
                hosts.use(server)
            })
        }
        items.append(UDMenuItem(label: String(localized: "移除…"), systemImage: "trash", danger: true) { [weak self] in self?.askToRemove() })
        return items
    }

    private func askToUpdate() {
        confirm(String(localized: "更新「\(name)」上的 Tolo 连接器？"), String(localized: "这台主机上正在进行的会话会中断。"), action: String(localized: "更新")) { [weak self] in
            self?.run { [host = self?.host] in try await host?.updateNow() }
        }
    }

    private func askToRemove() {
        let alert = NSAlert()
        alert.messageText = String(localized: "从「\(name)」上移除 Tolo？")
        alert.informativeText = String(localized: "会停止连接器，删除主机上的 ~/.tolo-connect，并让它的登记和令牌失效。正在进行的会话会中断；项目文件和 Claude 的记录不会删除。\n\n主机连不上时，可以只在这台 Mac 上撤销：主机上的文件会留下，但再也连不上。")
        for title in [String(localized: "移除"), String(localized: "只在这台 Mac 上撤销")] {
            let button = alert.addButton(withTitle: title)
            button.hasDestructiveAction = true
            button.keyEquivalent = ""
        }
        alert.addButton(withTitle: String(localized: "取消")).keyEquivalent = "\r"
        present(alert) { [weak self, hosts, server] response in
            guard response != .alertThirdButtonReturn else { return }
            self?.run { try await hosts.remove(server, revokeOnly: response == .alertSecondButtonReturn) }
        }
    }

    private static func tint(_ phase: ToloSSHHost.Phase) -> NSColor {
        switch phase {
        case .connected: UDNSColor.success
        case .checking, .installing, .connecting, .reconnecting: UDNSColor.warning
        case .idle: UDNSColor.text4
        case .declined, .unsupported, .failed: UDNSColor.danger
        }
    }

    private func run(_ action: @escaping () async throws -> Void) {
        state.failure = nil
        state.isWorking = true
        Task { [state] in
            do { try await action() } catch { state.failure = error.localizedDescription }
            state.isWorking = false
        }
    }
}

extension ToloSSHHost.Phase {
    var isProblem: Bool {
        switch self {
        case .declined, .unsupported, .failed: true
        default: false
        }
    }

    func summary(isUpdateWaiting: Bool) -> String {
        switch self {
        case .idle: String(localized: "未连接")
        case .declined: String(localized: "没有同意安装，不能在这台主机上使用")
        case .checking, .connecting: String(localized: "正在连接…")
        case .installing: String(localized: "正在安装连接器，约 120 MB…")
        case .connected: isUpdateWaiting ? String(localized: "已连接，连接器有新版本") : String(localized: "已连接")
        case .reconnecting: String(localized: "连接断开，正在重新连接…")
        case .failed(let reason): reason
        case .unsupported(.home): String(localized: "不能使用：这台主机的主目录不能写入")
        case .unsupported(.space): String(localized: "不能使用：这台主机的可用空间不足 400 MB")
        case .unsupported: String(localized: "不能使用：只支持 x86-64 和 ARM64、使用 glibc 的 Linux 主机")
        }
    }
}

/// 主机详情里的那一块：没用过是一个按钮，用过是状态。功能没开时什么都没有。
final class ToloHostEntry: SettingsSectionView {
    private enum Shown { case nothing, button, state }

    init(server: UUID, name: String, hosts: ToloSSHHosts = .shared, isOffered: Bool = ToloSSHHosts.isOffered, store: UserDefaults) {
        super.init()
        let slot = SlotView(), isOn = Preference(DefaultsKey.toloUsesSSHHosts, default: false, store: store)
        fill(with: slot)
        observe(distinct: { !isOffered || !isOn.value ? .nothing : hosts.isKnown(server) ? .state : .button }, apply: { [weak self] (shown: Shown) in
            self?.isHidden = shown == .nothing
            switch shown {
            case .nothing: slot.show(nil)
            case .button: slot.show(DetailButton(String(localized: "在 Tolo 中使用"), symbol: "server.rack") { hosts.use(server) })
            case .state: slot.show(ToloHostControl(server: server, name: name, hosts: hosts))
            }
        })
    }
}
