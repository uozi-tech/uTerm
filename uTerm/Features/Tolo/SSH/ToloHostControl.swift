import SwiftUI
import UDesignKit

/// 一台 SSH 主机在 Tolo 里的状态和能做的事。主机详情里、设置里是同一个。
struct ToloHostControl: View {
    let server: UUID
    let name: String
    var hosts: ToloSSHHosts = .shared
    var title = "Tolo"
    @State private var asking: Question?
    @State private var failure: String?
    @State private var isRemoving = false

    private enum Question { case remove, update }

    private var host: ToloSSHHost? { hosts.host(server) }
    private var phase: ToloSSHHost.Phase { host?.phase ?? .idle }

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(tint).frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title).font(.system(size: 12.5, weight: .medium)).foregroundStyle(UD.text)
                Text(failure ?? phase.summary(isUpdateWaiting: host?.isUpdateWaiting == true))
                    .font(.system(size: 11.5)).foregroundStyle(failure == nil && !phase.isProblem ? UD.text3 : UD.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 4)
            if isRemoving { UDIndeterminateBar().frame(width: 40) } else { actions }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(UD.border, lineWidth: 1) }
        .confirmationDialog(asking == .update ? String(localized: "更新「\(name)」上的 Tolo 连接器？") : String(localized: "从「\(name)」上移除 Tolo？"),
                            isPresented: Binding { asking != nil } set: { if !$0 { asking = nil } }, presenting: asking) { question in
            switch question {
            case .update: Button(String(localized: "更新")) { run { try await host?.updateNow() } }
            case .remove:
                Button(String(localized: "移除"), role: .destructive) { run { try await hosts.remove(server, revokeOnly: false) } }
                Button(String(localized: "只在这台 Mac 上撤销"), role: .destructive) { run { try await hosts.remove(server, revokeOnly: true) } }
            }
            Button(String(localized: "取消"), role: .cancel) {}
        } message: { question in
            Text(question == .update
                ? String(localized: "这台主机上正在进行的会话会中断。")
                : String(localized: "会停止连接器，删除主机上的 ~/.tolo-connect，并让它的登记和令牌失效。正在进行的会话会中断；项目文件和 Claude 的记录不会删除。\n\n主机连不上时，可以只在这台 Mac 上撤销：主机上的文件会留下，但再也连不上。"))
        }
    }

    private var actions: some View {
        Menu {
            if phase == .connected { Button(String(localized: "打开 Tolo")) { ToloHost.openWindow?() } }
            if host?.isUpdateWaiting == true { Button(String(localized: "更新")) { asking = .update } }
            if host?.isActive == true {
                Button(String(localized: "断开")) { run { await hosts.disconnect(server) } }
            } else {
                Button(String(localized: "重新连接")) { failure = nil; hosts.use(server) }
            }
            Divider()
            Button(String(localized: "移除…")) { asking = .remove }
        } label: { Image(systemName: "ellipsis").font(.system(size: 12, weight: .medium)).foregroundStyle(UD.text2) }
            .menuStyle(.button)
            .buttonStyle(.udPlain)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel(String(localized: "更多"))
    }

    private var tint: Color {
        switch phase {
        case .connected: UD.success
        case .checking, .installing, .connecting, .reconnecting: UD.warning
        case .idle: UD.text4
        case .declined, .unsupported, .failed: UD.danger
        }
    }

    private func run(_ action: @escaping () async throws -> Void) {
        failure = nil
        isRemoving = true
        Task {
            do { try await action() } catch { failure = error.localizedDescription }
            isRemoving = false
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
struct ToloHostEntry: View {
    let server: UUID
    let name: String
    var hosts: ToloSSHHosts = .shared
    var isOffered = ToloSSHHosts.isOffered
    @AppStorage(DefaultsKey.toloUsesSSHHosts) private var isOn = false

    var body: some View {
        if isOffered, isOn {
            if hosts.isKnown(server) {
                ToloHostControl(server: server, name: name, hosts: hosts)
            } else {
                DetailActionButton(title: "在 Tolo 中使用", systemImage: "server.rack") { hosts.use(server) }
            }
        }
    }
}

/// 设置里：开关，和用着的主机。主机已经从 uTerm 里删掉、还没撤销成的也在这里。
struct ToloHostsSettings: View {
    var hosts: ToloSSHHosts = .shared
    @AppStorage(DefaultsKey.toloUsesSSHHosts) private var isOn = false

    var body: some View {
        SettingsRow(label: String(localized: "在 SSH 主机上使用 Tolo（试验）"),
                    hint: String(localized: "打开后，主机详情里会有「在 Tolo 中使用」。安装前会先说明连接器能做什么，由你确认。")) {
            UDToggle($isOn)
        }
        .onChange(of: isOn) { _, on in if !on { hosts.turnedOff() } }
        if isOn {
            ForEach(hosts.records.keys.sorted { $0.uuidString < $1.uuidString }, id: \.self) { id in
                ToloHostControl(server: id, name: hosts.name(id), hosts: hosts, title: hosts.name(id)).padding(.horizontal, 12).padding(.bottom, 10)
            }
        }
    }
}
