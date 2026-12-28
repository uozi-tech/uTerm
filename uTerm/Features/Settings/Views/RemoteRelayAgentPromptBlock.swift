import AppKit
import SwiftData
import UDesignKit

/// 设置 › 远程控制 › 公网接入：「让 AI 部署 / 更新中继」展开的那一块。
///
/// Agent 靠 uterm 技能经 utermctl 操作用户已保存的主机，所以先把它要的前提列出来（命令行接口、
/// 写入开关、技能装没装），再给一段可以直接复制的提示词。提示词里没有任何密钥：配置由 uTerm
/// 自己经 SFTP 读取（`utermctl relay import`）。
final class RemoteRelayAgentPromptBlock: SettingsSectionView {
    enum Purpose {
        case deploy
        case update
    }

    @MainActor @Observable
    fileprivate final class State {
        /// nil = 让 AI 问用户装在哪台。
        var hostID: UUID?
    }

    private let purpose: Purpose
    private let control: ControlSettings
    private let hosts: ModelQuery<ServerProfile>
    private let skills = SkillManagerModel()
    private let state = State()

    init(purpose: Purpose, control: ControlSettings, hosts: ModelQuery<ServerProfile>, store: UserDefaults) {
        self.purpose = purpose
        self.control = control
        self.hosts = hosts
        super.init()
        let notes = UDDialogStack.group([], spacing: 0)
        let open = UDSettingsRowView(String(localized: "命令行与技能"),
                                     trailing: UDButtonView(String(localized: "前往", comment: "前往对应设置页"), style: .secondary) {
            store.set(SettingsSection.cli.rawValue, forKey: SettingsTabSelection.key)
        })
        observe({ [weak self] in self?.missingPrerequisites ?? [] }, apply: { missing in
            notes.arrangedSubviews.forEach { $0.removeFromSuperview() }
            for text in missing {
                let note = UDSettingsNoteView(tone: .warning, text: text)
                notes.addArrangedSubview(note)
                note.widthAnchor.constraint(equalTo: notes.widthAnchor).isActive = true
            }
            notes.isHidden = missing.isEmpty
            open.isHidden = missing.isEmpty
        })
        fill(with: UDDialogStack.group([notes, open, hostRow(), promptBox()], spacing: 0))
        Task { [skills] in await skills.load() }
    }

    private func hostRow() -> NSView {
        let picker = UDPickerView<UUID?>(selection: nil, options: [], menuWidth: 240, menuAlignment: .trailing) { [state] in state.hostID = $0 }
        let row = UDSettingsRowView(String(localized: "装在哪台主机"), trailing: picker)
        observe { [weak picker, weak row, state, hosts, purpose] in
            // 只传文件的主机装不了服务。
            let candidates = hosts.items.filter { !$0.sftpOnly }
            picker?.options = [(nil, String(localized: "让 AI 问我"))] + candidates.map { (Optional($0.id), $0.name) }
            picker?.selection = state.hostID
            row?.isHidden = purpose != .deploy || candidates.isEmpty
        }
        return row
    }

    private func promptBox() -> NSView {
        let label = UDLabel(style: .code, yieldsWidth: true)
        label.isSelectable = true
        observe { [weak self, weak label] in label?.text = self?.prompt ?? "" }
        let box = BorderedBox(label, insets: NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12))
        let copy = UDButtonView.copy(title: String(localized: "拷贝提示词"), style: .primary, systemImage: "doc.on.doc") { [weak self] in
            self?.prompt ?? ""
        }
        let hint = UDLabel(String(localized: "粘贴到已安装 uterm 技能的 AI 工具中。"), style: .note, color: UDNSColor.text3, yieldsWidth: true)
        let content = NSView()
        content.fill(with: UDDialogStack.group([box, UDDialogStack.row([hint, copy], spacing: 12)], spacing: 10),
                     insets: NSEdgeInsets(top: 12, left: UDSettingsMetrics.rowInset, bottom: 12, right: UDSettingsMetrics.rowInset))
        return content
    }

    private var prompt: String {
        let name = state.hostID.flatMap { id in hosts.items.first { $0.id == id }?.name }
        switch purpose {
        case .deploy: return RemoteRelayAgentPrompt.deploy(hostName: name)
        case .update: return RemoteRelayAgentPrompt.update(hostName: name)
        }
    }

    private var missingPrerequisites: [String] {
        var missing: [String] = []
        if !control.isEnabled { missing.append(String(localized: "未启用命令行接口。")) }
        if !control.allowMutations { missing.append(String(localized: "未开启「允许执行命令与写入」。")) }
        let installed = skills.availableTargets.contains { skills.status(for: $0) == .installed }
        if skills.didLoad, !installed { missing.append(String(localized: "尚未给 AI 工具安装 uterm 技能。")) }
        return missing
    }
}
