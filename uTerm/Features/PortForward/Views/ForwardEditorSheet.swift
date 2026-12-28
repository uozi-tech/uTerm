import AppKit
import SwiftData
import UDesignKit

/// 端口转发编辑器的保存载荷（纯值类型）。`ForwardEditor` 校验通过后产出，
/// 由转发列表写入 `modelContext`/`ForwardingRuleStore`。
/// `editingID` 非 nil = 编辑既有规则，nil = 新建。
struct ForwardEditorDraft: Equatable {
    let editingID: UUID?
    let name: String
    let kind: ForwardKind
    let listenHost: String
    let listenPort: Int
    let destHost: String?
    let destPort: Int
    let autostart: Bool
}

extension ForwardEditorDraft {
    /// 端口框的输入只留半角数字。`Character.isNumber` 会放过全角数字（中文 / 日文输入法打出来的）
    /// 和别的文字里的数字，`Int(…)` 解不出来，框里显示「８０８０」却报端口不合法；全角换成半角，其余丢掉。
    nonisolated static func portDigits(_ text: String) -> String {
        CodeFieldInput.normalize(text, length: text.unicodeScalars.count)
    }

    /// 草稿里决定隧道怎么建的那几项（类型、监听地址、目标地址）和规则现在的值不一样。
    /// 名称和「连接时自动启动」不算：改它们不影响已经建好的隧道。
    func rewiresTunnel(of rule: ForwardingRule) -> Bool {
        kind != rule.kind
            || listenHost != rule.listenHost
            || listenPort != rule.listenPort
            || destHost != rule.destHost
            || destPort != rule.destPort
    }

    /// 把草稿写进既有规则并存盘。返回 true 表示隧道相关的配置变了，
    /// 在跑的旧隧道是按旧配置建的，调用方要把它停掉；返回 false 时隧道不用动。
    @discardableResult
    func commit(to rule: ForwardingRule, in context: ModelContext) -> Bool {
        let rewires = rewiresTunnel(of: rule)
        rule.name = name
        rule.typeRaw = kind.rawValue
        rule.listenHost = listenHost
        rule.listenPort = listenPort
        rule.destHost = destHost
        rule.destPort = destPort
        rule.autostart = autostart
        do {
            try context.save()
        } catch {
            AppLogger.error("保存端口转发规则失败：\(error)", category: "forwarding")
        }
        return rewires
    }
}

/// 新建、编辑一条转发规则的卡片，盖在整页上。
///
/// 端口边填边查：被别的规则或系统服务占了就标红、给一个可用的，没换掉之前不能保存；小于 1024 只提醒。
final class ForwardEditor: SettingsSectionView {
    @MainActor @Observable
    fileprivate final class State {
        var kind = ForwardKind.local
        var name = ""
        var listenHost = "127.0.0.1"
        var listenPort = ""
        var destHost = ""
        var destPort = ""
        var autostart = false

        init(_ rule: ForwardingRule?) {
            guard let rule else { return }
            kind = rule.kind
            name = rule.name
            listenHost = rule.listenHost
            listenPort = rule.listenPort > 0 ? String(rule.listenPort) : ""
            destHost = rule.destHost ?? ""
            destPort = rule.destPort > 0 ? String(rule.destPort) : ""
            autostart = rule.autostart
        }
    }

    static let width: CGFloat = 460
    private let state: State
    private let existing: ForwardingRule?
    private let allRules: [ForwardingRuleSnapshot]
    private let hostName: String

    init(server: ServerProfile, existing: ForwardingRule?, allRules: [ForwardingRuleSnapshot],
         onCancel: @escaping () -> Void, onSave: @escaping (ForwardEditorDraft) -> Void) {
        self.existing = existing
        self.allRules = allRules
        hostName = server.name.isEmpty ? server.host : server.name
        state = State(existing)
        super.init()
        let state = state

        let title = UDLabel(existing == nil ? String(localized: "新建端口转发") : String(localized: "编辑转发规则"), style: .section, lines: 1)
        title.setContentHuggingPriority(.required, for: .horizontal)
        let header = padded(UDDialogStack.row([title, UDLabel("· \(hostName)", style: .code, color: UDNSColor.text3, lines: 1, yieldsWidth: true)], spacing: 8), 16)

        let kind = UDSegmentedView(selection: state.kind, options: [
            (value: ForwardKind.local, label: String(localized: "本地 -L")), (value: .remote, label: String(localized: "远程 -R")),
            (value: .dynamic, label: String(localized: "动态 -D")),
        ]) { state.kind = $0 }
        let about = UDLabel(style: .note, color: UDNSColor.text3, yieldsWidth: true)
        let name = UDTextFieldView(placeholder: String(localized: "例如：生产数据库"), text: state.name) { state.name = $0 }

        let listen = Endpoint(hostTitle: String(localized: "地址", comment: "端口转发：监听地址"), host: state.listenHost, port: state.listenPort,
                              onHost: { state.listenHost = $0 }, onPort: { state.listenPort = $0 })
        let dest = Endpoint(hostTitle: String(localized: "主机", comment: "端口转发：目标主机"), host: state.destHost, port: state.destPort,
                            onHost: { state.destHost = $0 }, onPort: { state.destPort = $0 })
        let problem = UDLabel(style: .note, color: UDNSColor.danger, yieldsWidth: true)
        let suggest = UDButtonView("", style: .secondary, height: 24)
        suggest.onPress = { [weak self] in
            guard let port = self?.suggestedPort else { return }
            state.listenPort = String(port)
            listen.port.text = state.listenPort
        }
        let problemRow = UDDialogStack.row([UDSymbolView("exclamationmark.triangle", size: 11), problem, suggest], spacing: 8)
        let destProblem = FormParts.problem()

        let toggle = toggle(get: { state.autostart }, set: { state.autostart = $0 })
        toggle.setAccessibilityLabel(String(localized: "连接时自动启动"))
        let autostart = UDDialogStack.row([UDDialogStack.group([
            UDLabel(String(localized: "连接时自动启动"), yieldsWidth: true),
            UDLabel(String(localized: "每次连接 \(hostName) 时自动建立"), style: .note, color: UDNSColor.text3, yieldsWidth: true),
        ], spacing: 2), toggle], spacing: 12)

        let preview = UDLabel(style: .code, color: UDNSColor.text2, lines: 1, yieldsWidth: true)
        let destSection = UDDialogStack.group([dest, destProblem], spacing: 8)
        let form = UDDialogStack.group([
            FormParts.field(String(localized: "转发类型"), kind), about, FormParts.field(String(localized: "备注名称"), name),
            UDDialogStack.group([listen, problemRow], spacing: 8), destSection, autostart,
            BorderedBox(preview, insets: NSEdgeInsets(top: 9, left: 12, bottom: 9, right: 12)),
        ], spacing: 18)
        form.setCustomSpacing(8, after: form.arrangedSubviews[0])
        // 窗口矮时表单在中间滚，标题和按钮一直在。
        let scroll = ScrollColumn(form, insets: NSEdgeInsets(top: 18, left: 22, bottom: 18, right: 22))
        let natural = scroll.heightAnchor.constraint(equalTo: scroll.documentView!.heightAnchor)
        natural.priority = .init(400)
        natural.isActive = true

        let hint = UDLabel(String(localized: "端口冲突，改用其他端口后再保存"), style: .note, color: UDNSColor.danger, yieldsWidth: true)
        let cancel = UDButtonView(String(localized: "取消"), style: .secondary, onPress: onCancel)
        cancel.keyEquivalent = "\u{1b}"
        let save = UDButtonView(existing == nil ? String(localized: "创建", comment: "创建端口转发规则") : String(localized: "保存")) { [weak self] in
            if let self, isValid { onSave(draft) }
        }
        save.keyEquivalent = "\r"
        let footer = padded(UDDialogStack.row([hint, UDDialogStack.spacer(), cancel, save], spacing: 8), 14)
        fill(with: UDDialogStack.group([header, FillView.hairline(), scroll, FillView.hairline(), footer], spacing: 0))

        observe { [weak self] in
            guard let self else { return }
            let kind = state.kind, isRemote = kind == .remote, conflict = conflict
            about.text = kind.desc
            listen.show(title: kind.srcLabel, hint: kind.srcHint, placeholder: isRemote ? "0.0.0.0" : "127.0.0.1")
            dest.show(title: kind.dstLabel ?? "", hint: kind.dstHint, placeholder: isRemote ? "localhost" : "10.0.0.1")
            destSection.isHidden = !kind.needsDest

            let rangeError = Self.rangeError(state.listenPort), privileged = isPrivileged
            problem.text = rangeError ?? conflict.map { String(localized: "端口 \(String($0.port)) 已被「\($0.occupant)」占用") }
                ?? (privileged ? String(localized: "端口低于 1024，绑定可能需要管理员权限") : "")
            problem.color = rangeError == nil && conflict == nil ? UDNSColor.caution : UDNSColor.danger
            (problemRow.arrangedSubviews.first as? UDSymbolView)?.color = problem.color
            problemRow.isHidden = problem.text.isEmpty
            listen.port.errorMessage = rangeError == nil && conflict == nil ? nil : ""
            let suggested = suggestedPort
            suggest.isHidden = suggested == nil
            if let suggested { suggest.title = String(localized: "改用 \(String(suggested))") }

            let destError = Self.rangeError(state.destPort)
            dest.port.errorMessage = destError == nil ? nil : ""
            FormParts.show(destError, in: destProblem)
            preview.text = "$ \(command)"
            preview.toolTip = command
            preview.setAccessibilityLabel(String(localized: "命令预览：\(command)"))
            hint.isHidden = conflict == nil
            save.isEnabled = isValid
        }
    }

    private func padded(_ content: NSView, _ vertical: CGFloat) -> NSView {
        let view = NSView()
        view.fill(with: content, insets: NSEdgeInsets(top: vertical, left: 22, bottom: vertical, right: 22))
        return view
    }

    /// 小标题加一行：地址占两份、端口占一份，端口框不窄于 104。
    final class Endpoint: NSView {
        let host: UDTextFieldView
        let port: UDTextFieldView
        private let title = UDLabel(style: FormParts.fieldTitle, color: UDNSColor.text2, lines: 1)
        private let hint = UDLabel(style: .label, color: UDNSColor.text3, lines: 1, yieldsWidth: true)

        init(hostTitle: String, host: String, port: String, onHost: @escaping (String) -> Void, onPort: @escaping (String) -> Void) {
            self.host = UDTextFieldView(text: host, monospaced: true, onChange: onHost)
            self.port = UDTextFieldView(placeholder: String(localized: "端口"), text: port, monospaced: true)
            super.init(frame: .zero)
            self.port.onChange = { [weak self] text in
                let digits = ForwardEditorDraft.portDigits(text)
                if digits != text { self?.port.text = digits }
                onPort(digits)
            }
            self.host.setAccessibilityLabel(hostTitle)
            self.port.setAccessibilityLabel(String(localized: "端口"))
            title.setContentHuggingPriority(.required, for: .horizontal)
            let row = UDDialogStack.row([self.host, self.port], spacing: 10)
            row.alignment = .top
            let share = self.host.widthAnchor.constraint(equalTo: self.port.widthAnchor, multiplier: 2)
            share.priority = .init(700)
            NSLayoutConstraint.activate([share, self.port.widthAnchor.constraint(greaterThanOrEqualToConstant: 104)])
            fill(with: UDDialogStack.group([UDDialogStack.row([title, hint], spacing: 8), row], spacing: 6))
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        func show(title: String, hint: String?, placeholder: String) {
            self.title.text = title
            self.hint.text = hint ?? ""
            host.placeholder = placeholder
        }
    }

    // MARK: - 校验

    private var listenPort: Int { Int(state.listenPort) ?? 0 }
    private var destPort: Int { Int(state.destPort) ?? 0 }

    /// 空着不报错，按钮不能按、命令里写 `?`。
    private static func rangeError(_ text: String) -> String? {
        text.isEmpty || (1...65535).contains(Int(text) ?? 0) ? nil : String(localized: "端口需在 1–65535 之间")
    }

    private var conflict: PortConflictChecker.Conflict? {
        guard listenPort > 0 else { return nil }
        return PortConflictChecker.conflict(kind: state.kind, listenPort: listenPort, excluding: existing?.id, against: allRules)
    }

    private var suggestedPort: Int? {
        conflict == nil ? nil : PortConflictChecker.suggestFreePort(after: listenPort, kind: state.kind, against: allRules)
    }

    private var isPrivileged: Bool { listenPort > 0 && PortConflictChecker.isPrivileged(listenPort, hasConflict: conflict != nil) }

    private var isValid: Bool {
        !state.name.trimmingCharacters(in: .whitespaces).isEmpty && (1...65535).contains(listenPort) && conflict == nil
            && (!state.kind.needsDest || (!state.destHost.trimmingCharacters(in: .whitespaces).isEmpty && (1...65535).contains(destPort)))
    }

    private var defaultListenHost: String { state.kind == .remote ? "0.0.0.0" : "127.0.0.1" }

    private var command: String {
        let listen = "\(state.listenHost.isEmpty ? defaultListenHost : state.listenHost):\(state.listenPort.isEmpty ? "?" : state.listenPort)"
        guard state.kind != .dynamic else { return "ssh -D \(listen) \(hostName)" }
        return "ssh \(state.kind.flag) \(listen):\(state.destHost.isEmpty ? "?" : state.destHost):\(state.destPort.isEmpty ? "?" : state.destPort) \(hostName)"
    }

    private var draft: ForwardEditorDraft {
        let host = state.listenHost.trimmingCharacters(in: .whitespaces), needsDest = state.kind.needsDest
        return ForwardEditorDraft(editingID: existing?.id, name: state.name.trimmingCharacters(in: .whitespaces), kind: state.kind,
                                  listenHost: host.isEmpty ? defaultListenHost : host, listenPort: listenPort,
                                  destHost: needsDest ? state.destHost.trimmingCharacters(in: .whitespaces) : nil,
                                  destPort: needsDest ? destPort : 0, autostart: state.autostart)
    }
}
