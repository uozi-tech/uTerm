import AppKit
import SwiftData
import SwiftUI
import UDesignKit

enum ServerFormLayout {
    /// 表单内说明卡内容到边框的四周内边距。
    nonisolated static let infoCardPadding: CGFloat = UD.Space.lg
}

/// 新建 / 编辑一台服务器的模态表单（设计稿 `new-server.jsx`）。外观随全局主题。
///
/// 字段写入 `ServerProfile`；密码写钟匙串（按 profile.id）；私钥改为**引用密钥库**
/// （`profile.keyID` 指向一把 `SSHKey`，私钥正文由密钥库的钟匙串条目承载）；跳板机
/// 改为**引用一台已有服务器**（`profile.jumpHost` 指向用户选中的 profile）。
struct ServerFormView: View {
    /// nil = 新建；非 nil = 编辑现有 profile。
    let editing: ServerProfile?
    var duplicating: ServerProfile? = nil
    /// 界面画廊用：表单一出来就停在最底下（跳板机那一节在第一屏之外）。App 里走默认值。
    var catalogStartsAtBottom = false

    @Environment(\.modelContext) private var context

    var body: some View {
        ServerFormShell(model: ServerFormModel(editing: editing, duplicating: duplicating, context: context), startsAtBottom: catalogStartsAtBottom)
    }
}

/// 弹窗的外壳：信任弹窗、新建 VPN、保存失败。
private struct ServerFormShell: View {
    @State private var model: ServerFormModel
    @State private var creatingVPN = false
    @Environment(\.dismiss) private var dismiss
    let startsAtBottom: Bool

    init(model: @autoclosure @escaping () -> ServerFormModel, startsAtBottom: Bool) {
        _model = State(initialValue: model())
        self.startsAtBottom = startsAtBottom
    }

    var body: some View {
        AppKitHost {
            ServerFormPage(model: model, startsAtBottom: startsAtBottom, createVPN: { creatingVPN = true }, close: { dismiss() })
        }
        .frame(width: 540)
        .frame(minHeight: 420, idealHeight: 640, maxHeight: 640)
        .background(UD.bg)
        .background { WorkspaceWindowAppearance() }
        // 首连未知主机的信任弹窗 —— 测试连接走与正式连接一致的 host-key TOFU 流程。
        .hostKeySheet(model.hostKeyRelay)
        .onDisappear { model.close() }
        .sheet(isPresented: $creatingVPN) { VPNFormView(editing: nil) { model.draft.vpnID = $0.id } }
        .alert("保存失败", item: $model.saveError) { error in
            Button("好") {
                model.saveError = nil
                // 主机已存下（只是密码没存上）：留着表单再点保存会被当成新建，存出第二台。
                if error.profileWasSaved { dismiss() }
            }
        } message: { error in
            Text(error.localizedDescription)
        }
    }
}

private final class ServerFormPage: SettingsSectionView {
    private let model: ServerFormModel
    private let profiles: ModelQuery<ServerProfile>
    private let keys: ModelQuery<SSHKey>
    private let vpns: ModelQuery<VPNProfile>
    private let form: ScrollColumn
    private var startsAtBottom: Bool

    init(model: ServerFormModel, startsAtBottom: Bool, createVPN: @escaping () -> Void, close: @escaping () -> Void) {
        self.model = model
        self.startsAtBottom = startsAtBottom
        profiles = ModelQuery(model.context, sortBy: [SortDescriptor(\.sortOrder)])
        keys = ModelQuery(model.context, sortBy: [SortDescriptor(\.createdAt, order: .reverse)])
        vpns = ModelQuery(model.context, sortBy: [SortDescriptor(\.sortOrder), SortDescriptor(\.createdAt)])
        let sections = UDDialogStack.group([], spacing: 20)
        form = ScrollColumn(sections, insets: NSEdgeInsets(top: 20, left: 22, bottom: 20, right: 22))
        super.init()
        for section in [targetSection(), groupSection(), sftpSection(), sudoSection(), jumpSection(), componentsSection(), vpnSection(createVPN)] {
            sections.addArrangedSubview(section)
            section.widthAnchor.constraint(equalTo: sections.widthAnchor).isActive = true
        }
        fill(with: UDDialogStack.group([FormParts.sheetTitle(model.title, onClose: close), FillView.hairline(), form, FillView.hairline(), footer(close)],
                                       spacing: 0))
    }

    override func layout() {
        super.layout()
        guard startsAtBottom, let document = form.documentView, document.frame.height > form.contentSize.height else { return }
        form.contentView.scroll(to: NSPoint(x: 0, y: document.frame.height - form.contentSize.height))
        form.reflectScrolledClipView(form.contentView)
    }

    // MARK: - 各节

    private func targetSection() -> NSView {
        let model = self.model
        let host = text(\.host, "host.example.com", monospaced: true)
        host.onChange = {
            model.draft.host = $0
            model.hostTouched = true
        }
        let port = text(\.port, "22", monospaced: true)
        observe { [weak host, weak port] in
            host?.errorMessage = model.hostError
            port?.errorMessage = model.draft.portError
        }
        let address = UDDialogStack.row([
            FormParts.field(String(localized: "地址", comment: "主机地址"), host), FormParts.field(String(localized: "端口"), port).pinned(width: 96),
        ], spacing: 10)
        address.alignment = .top
        let auth = UDSegmentedView(selection: model.draft.auth, options: [
            (.password, String(localized: "密码", comment: "认证方式")), (.privateKey, String(localized: "私钥", comment: "认证方式")),
        ]) { model.draft.auth = $0 }
        let password = FormParts.field(String(localized: "密码"), hint: String(localized: "仅保存在系统钥匙串"), text(\.password, "••••••••", isSecure: true))
        let key = FormParts.field(String(localized: "hostForm.key", defaultValue: "密钥", comment: "主机表单字段：选用的那一把 SSH 密钥（单数）"),
                                  hint: String(localized: "从「密钥管理」中选择"), keySelector())
        observe { [weak auth] in
            auth?.selection = model.draft.auth
            password.isHidden = model.draft.auth != .password
            key.isHidden = model.draft.auth == .password
        }
        return FormParts.section(String(localized: "目标主机"), [
            FormParts.field(String(localized: "名称", comment: "主机名称"), text(\.name, String(localized: "例如：api-prod"))), address,
            FormParts.field(String(localized: "用户名"), text(\.username, "root", monospaced: true)),
            FormParts.field(String(localized: "认证方式"), auth), password, key,
        ])
    }

    private func groupSection() -> NSView {
        let chips = FlowView([])
        observe({ [profiles] in ServerGrouping.existingNames(profiles.items) }, apply: { [weak self] names in
            guard let self else { return }
            chips.isHidden = names.isEmpty
            chips.show(names.map { name in
                let chip = ChipButton(name) { [model = self.model] in model.draft.group = name }
                self.observe { [weak chip, model = self.model] in chip?.isSelected = model.draft.group == name }
                return chip
            })
        })
        return FormParts.section(String(localized: "分组"), [
            FormParts.field(String(localized: "分组"), hint: String(localized: "可选"), text(\.group, String(localized: "例如：prod"))), chips,
        ])
    }

    /// 关：提示默认开启终端会话；开：说明终端会话与命令执行均被禁用。
    private func sftpSection() -> NSView {
        let note = Self.note("")
        observe { [model] in
            note.text = model.draft.sftpOnly ? String(localized: "该主机将只能浏览与传输文件，终端会话与命令执行均被禁用。")
                                             : String(localized: "默认开启终端会话，并可随时打开 SFTP 文件浏览。")
        }
        return FormParts.section(String(localized: "仅 SFTP 连接"), [note], trailing: switchFor(\.sftpOnly, String(localized: "仅 SFTP 连接")))
    }

    /// 「命令行自动 sudo」：允许 `utermctl run --sudo` 在这台主机上用 sudo 执行，密码由 uTerm 从钥匙串送给 sudo。
    /// 授权只在这台 Mac 上（`CLISudoGrants`）；sudo 密码进钥匙串，没填时密码登录的主机用登录密码。
    private func sudoSection() -> NSView {
        let model = self.model, title = String(localized: "命令行自动 sudo")
        let note = Self.note(String(localized: "允许命令行（utermctl run --sudo）在这台主机上用 sudo 执行命令，密码由 uTerm 自动输入，不会交给调用方。只对这台 Mac 生效。"))
        let password = FormParts.field(String(localized: "sudo 密码"), text(\.sudoPassword, "••••••••", isSecure: true))
        let fallback = Self.note("")
        let grant = toggle(get: { model.sudoGrant }, set: { model.sudoGrant = $0 })
        grant.setAccessibilityLabel(title)
        let section = FormParts.section(title, [note, password, fallback], trailing: grant)
        observe {
            section.isHidden = model.draft.sftpOnly
            note.isHidden = model.sudoGrant
            password.isHidden = !model.sudoGrant
            fallback.isHidden = !model.sudoGrant
            fallback.text = model.draft.auth == .password ? String(localized: "可选，留空则用登录密码") : String(localized: "可选，留空则只能用于免密 sudo")
        }
        return section
    }

    private func jumpSection() -> NSView {
        let note = Self.note(String(localized: "目标主机在内网时，可以经跳板机连接。"))
        let picker = FormParts.field(String(localized: "跳板机"), hint: String(localized: "只能从已有主机中选择"), jumpSelector())
        observe { [model] in
            note.isHidden = model.draft.useJumpHost
            picker.isHidden = !model.draft.useJumpHost
        }
        return FormParts.section(String(localized: "跳板机"), [note, picker], trailing: switchFor(\.useJumpHost, String(localized: "跳板机")))
    }

    /// 「主机组件」：uTerm 往这台主机上装东西前怎么处理（`RemoteInstallConsentStore`，只存本机）。
    /// Mac 上是状态栏转接和 Code 的执行程序：会话保持程序只有 iOS 的终端用，选择又只对本设备生效，在这里设没有意义。
    private func componentsSection() -> NSView {
        let items = [RemoteInstallItem.agentRunner, .agentStatusLine] + (ToloSSHHosts.isOffered && ToloSSHHosts.shared.isOn ? [.toloConnector] : [])
        return FormParts.section(String(localized: "主机组件"), items.map { item in
            let decision = UDSegmentedView(selection: model.draft.installDecision(item), options: RemoteInstallDecision.allCases.map { ($0, $0.label) }) { [model] in
                model.draft.installDecisions[item] = $0
            }
            return FormParts.field(item.displayName, hint: item.settingsHint, decision)
        } + [Self.note(RemoteInstallItem.settingsFootnote)])
    }

    /// 「前置 VPN」：连这台主机（有跳板机时是连跳板机）之前先建的 IPsec 隧道。放在表单最后、默认收起成一个开关。
    private func vpnSection(_ createVPN: @escaping () -> Void) -> NSView {
        let model = self.model, vpns = self.vpns, title = String(localized: "前置 VPN")
        let selector = SelectField(String(localized: "VPN")) {
            var items = vpns.items.map { vpn in
                UDMenuItem(key: vpn.id.uuidString, label: vpn.name, systemImage: "lock.shield", active: vpn.id == model.draft.vpnID) { model.draft.vpnID = vpn.id }
            }
            if !items.isEmpty { items.append(.divider()) }
            return items + [UDMenuItem(key: "new-vpn", label: String(localized: "新建 VPN…"), systemImage: "plus", action: createVPN)]
        }
        let order = Self.note("")
        let warning = Self.note(String(localized: "经 VPN 的终端由 uTerm 自己持有连接，退出 uTerm 后不会保留。"))
        let picker = FormParts.field(String(localized: "VPN"), selector)
        observe {
            let selected = vpns.items.first { $0.id == model.draft.vpnID }
            if let selected {
                selector.show(selected.name, detail: selected.server, symbol: "lock.shield")
            } else if model.draft.vpnID != nil {
                // 引用的 VPN 被删了（或还没从 iCloud 同步过来）：连接时当作没有。
                selector.show(String(localized: "所选的 VPN 不存在"), color: UDNSColor.warning)
            } else {
                selector.show(String(localized: "选择 VPN"), color: UDNSColor.text3)
            }
            for view in [picker, order] as [NSView] { view.isHidden = !model.usesVPN }
            warning.isHidden = model.draft.vpnID == nil
            order.text = model.draft.useJumpHost ? String(localized: "先连 VPN，再经它连跳板机") : String(localized: "先连 VPN，再经它连这台主机")
        }
        let enabled = toggle(get: { model.usesVPN }, set: { model.setUsesVPN($0, first: vpns.items.first?.id) })
        enabled.setAccessibilityLabel(title)
        return FormParts.section(title, [picker, order, warning], trailing: enabled)
    }

    // MARK: - 选择器

    private func keySelector() -> SelectField {
        let model = self.model, keys = self.keys
        let selector = SelectField(String(localized: "密钥")) {
            var items = keys.items.map { key in
                UDMenuItem(key: key.id.uuidString, label: "\(key.name)  \(key.typeLabel)", systemImage: key.hasPassphrase ? "lock.fill" : "key.fill",
                           active: key.id == model.draft.keyID) { model.draft.keyID = key.id }
            }
            if !items.isEmpty { items.append(.divider()) }
            return items + [UDMenuItem(key: "manage", label: String(localized: "打开密钥管理…"), systemImage: "plus") { AppWindowOpener()(id: "keys") }]
        }
        observe { [weak selector] in
            if let key = keys.items.first(where: { $0.id == model.draft.keyID }) {
                selector?.show(key.name, detail: key.typeLabel, symbol: "key.fill", tint: key.type.tint)
            } else {
                selector?.show(String(localized: "未选择密钥"), color: UDNSColor.text3)
            }
        }
        return selector
    }

    /// 只能从已有主机里选（除自己外）。可能有上千台，用带搜索、只建露出来的行的那个列表。
    private func jumpSelector() -> SelectField {
        let model = self.model, profiles = self.profiles
        let selector = SelectField(String(localized: "跳板机"), panel: { close in
            let hosts = profiles.items.filter { $0.id != model.editing?.id }
            guard !hosts.isEmpty else {
                return EmptyStateView(symbol: "server.rack", title: String(localized: "没有可选的跳板机")).pinned(height: 120)
            }
            let rows = hosts.map { host in
                HostPickerList.Row.host(.init(id: host.id, name: host.name, endpoint: Self.endpoint(host), groupTag: host.group.flatMap { $0.isEmpty ? nil : $0 }))
            }
            return NSHostingView(rootView: HostPickerList(rows: rows, kind: .single, selected: Set([model.draft.jumpHostID].compactMap { $0 }), maxHeight: 240) {
                model.draft.jumpHostID = $0
                close()
            })
        })
        observe { [weak selector] in
            if let host = profiles.items.first(where: { $0.id == model.draft.jumpHostID && $0.id != model.editing?.id }) {
                selector?.show(host.name, detail: Self.endpoint(host), symbol: "circle.fill")
            } else {
                selector?.show(String(localized: "从已有主机中选择跳板机…"), color: UDNSColor.text3)
            }
        }
        return selector
    }

    private static func endpoint(_ host: ServerProfile) -> String {
        host.port == 22 ? "\(host.username)@\(host.host)" : "\(host.username)@\(host.host):\(host.port)"
    }

    // MARK: - 零件

    private func text(_ path: WritableKeyPath<HostDraft, String>, _ placeholder: String, monospaced: Bool = false, isSecure: Bool = false) -> UDTextFieldView {
        let field = UDTextFieldView(placeholder: placeholder, monospaced: monospaced, isSecure: isSecure, revealable: isSecure) { [model] in
            model.draft[keyPath: path] = $0
        }
        observe { [weak field, model] in field?.text = model.draft[keyPath: path] }
        return field
    }

    private func switchFor(_ path: WritableKeyPath<HostDraft, Bool>, _ name: String) -> UDToggleView {
        let view = toggle(get: { [model] in model.draft[keyPath: path] }, set: { [model] in model.draft[keyPath: path] = $0 })
        view.setAccessibilityLabel(name)
        return view
    }

    private static func note(_ text: String) -> UDLabel { UDLabel(text, style: .note, color: UDNSColor.text3, yieldsWidth: true) }

    // MARK: - 页脚

    private func footer(_ close: @escaping () -> Void) -> NSView {
        let model = self.model
        let test = UDButtonView("", style: .secondary) { if model.testInFlight { model.cancelTest() } else { model.startTest() } }
        test.toolTip = String(localized: "用已填写的地址与认证信息测试 SSH 连接，无需先保存")
        let cancel = UDButtonView(String(localized: "取消"), style: .secondary, trailingHint: "esc", onPress: close)
        cancel.keyEquivalent = "\u{1b}"
        let save = UDButtonView(String(localized: "保存"), trailingHint: "⌘↵") { if model.save() { close() } }
        save.keyEquivalent = "\r"
        save.keyEquivalentModifierMask = .command
        let status = FormParts.TestStatus()
        observe {
            test.title = model.testInFlight ? String(localized: "取消测试") : String(localized: "测试连接")
            test.isEnabled = model.testInFlight || model.canTest
            save.isEnabled = model.isValid
            status.show(inFlight: model.testInFlight, result: model.testResult)
        }
        let bar = NSView()
        bar.fill(with: UDDialogStack.row([test, status, cancel, save], spacing: 10), insets: NSEdgeInsets(top: 12, left: 18, bottom: 12, right: 18))
        return bar
    }
}
