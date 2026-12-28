import AppKit
import SwiftUI
import UDesignKit

/// 设置 ▸ 命令行与技能。
///
/// 两块：本机 IPC 的两个门禁开关（落 `ControlSettings`，`observe` 会顺带起停
/// `ControlServer`），以及把内置技能装进各 AI CLI 的 `~/.<tool>/skills`
/// （落 `SkillManagerModel`，直接链到 app 包内的符号链接）。
struct CLISettingsView: View {
    @Environment(ControlSettings.self) private var settings
    @Environment(BackgroundServiceSettings.self) private var background
    @Environment(\.preferencesStore) private var store

    var body: some View { AppKitHost { CLISettingsPage(settings: settings, background: background, store: store) } }
}

private final class CLISettingsPage: SettingsPage {
    private let settings: ControlSettings
    private let background: BackgroundServiceSettings
    /// 只链客户端到 PATH、不装技能的可选开关。默认关 —— 技能自带的那份才是主路径。
    private let linkToLocalBin: Preference<Bool>
    private let skills = SkillManagerModel()

    init(settings: ControlSettings, background: BackgroundServiceSettings, store: UserDefaults) {
        self.settings = settings
        self.background = background
        linkToLocalBin = Preference(BinLinkInstaller.enabledDefaultsKey, default: false, store: store)
        super.init(title: String(localized: "命令行与技能"), subtitle: String(localized: "让本机的 AI 工具经 uTerm 使用你保存的主机"))
        install([interfaceGroup(), backgroundGroup(), skillsGroup()])

        background.refreshLoginItemStatus()
        Task { [skills, linkToLocalBin] in
            await skills.load()
            await skills.reconcileBinLink(enabled: linkToLocalBin.value)
        }
        on(NSApplication.didBecomeActiveNotification) { background.refreshLoginItemStatus() }
        // 授权引导里也能装技能。
        on(NSWindow.didBecomeKeyNotification) { [weak self] in
            guard let skills = self?.skills else { return }
            Task { await skills.load() }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // MARK: - 接口

    private func interfaceGroup() -> NSView {
        let mutations = toggle(get: { [settings] in settings.allowMutations }, set: { [settings] in settings.allowMutations = $0 })
        observe { [weak mutations, settings] in mutations?.isEnabled = settings.isEnabled }
        let problem = SlotView()
        observe { [settings] in problem.show(settings.startupError.map { UDSettingsNoteView(tone: .danger, text: $0) }) }
        return UDSettingsGroupView(title: String(localized: "命令行接口"), rows: [
            UDSettingsRowView(String(localized: "启用命令行接口"),
                              trailing: toggle(get: { [settings] in settings.isEnabled }, set: { [settings] in settings.isEnabled = $0 })),
            UDSettingsRowView(String(localized: "允许执行命令与写入"), hint: String(localized: "含 SFTP 写入、端口转发启停与终端输入"),
                              trailing: mutations),
            UDSettingsRowView(String(localized: "接口地址"), hint: settings.socketPath, hintStyle: .monospaced,
                              trailing: UDButtonView.copy { [settings] in settings.socketPath }),
            problem,
        ], footer: String(localized: "密码与私钥不交给命令行工具。允许执行命令等同于授予对主机的完全访问。"))
    }

    // MARK: - 后台

    private func backgroundGroup() -> NSView {
        let note = SlotView()
        observe { [background] in note.show(Self.loginItemNote(background)) }
        return UDSettingsGroupView(title: String(localized: "后台服务"), rows: [
            UDSettingsRowView(String(localized: "登录后在后台启动"),
                              trailing: toggle(get: { [background] in background.launchAtLoginSwitch },
                                               set: { [background] in background.launchAtLoginSwitch = $0 })),
            UDSettingsRowView(String(localized: "允许 CLI 按需启动"), hint: String(localized: "uTerm 未运行时由 utermctl 在后台启动"),
                              trailing: toggle(get: { [background] in background.allowOnDemandLaunch },
                                               set: { [background] in background.allowOnDemandLaunch = $0 })),
            note,
        ], footer: String(localized: "后台实例不弹窗口，也不显示 Dock 图标。"))
    }

    private static func loginItemNote(_ background: BackgroundServiceSettings) -> NSView? {
        if let error = background.loginItemError { return UDSettingsNoteView(tone: .danger, text: error) }
        if background.needsLoginItemApproval {
            return UDSettingsNoteView(tone: .warning,
                                      text: String(localized: "等待系统批准：在「系统设置 › 通用 › 登录项与扩展」里允许 uTerm 在后台运行。"))
        }
        if background.loginItemStatus == .notFound {
            return UDSettingsNoteView(tone: .muted, text: String(localized: "登录项尚未注册。打开开关后重新注册。"))
        }
        return nil
    }

    // MARK: - 技能

    private struct SkillRow {
        let target: SkillTarget
        let status: SkillInstallStatus
        let busy: Bool
    }

    private func skillsGroup() -> NSView {
        // 可选的 PATH 链接。与技能安装分开：不装技能也能只要这条链接。只有用户拨开关才去建 / 删链接，偏好在别处变了
        //（另一扇设置窗口、启动时对齐）不跟着再做一次。
        let link = toggle(get: { [linkToLocalBin] in linkToLocalBin.value }, set: { [linkToLocalBin, skills] on in
            linkToLocalBin.value = on
            Task { await skills.setBinLinkEnabled(on) }
        })
        let linkRow = UDSettingsRowView(String(localized: "同时链接到 ~/.local/bin/utermctl"), hint: "", trailing: link)
        observe { [weak link, weak linkRow, skills] in
            link?.isEnabled = !skills.binLinkBusy
            linkRow?.hint = Self.binLinkHint(skills.binLinkStatus)
        }
        let problem = SlotView()
        observe { [skills] in problem.show(skills.lastError.map { UDSettingsNoteView(tone: .danger, text: $0) }) }

        let slugs = SkillDefinition.catalog.map(\.slug).joined(separator: String(localized: "、", comment: "并列名称之间的分隔符"))
        let group = UDSettingsGroupView(title: String(localized: "AI 技能"), rows: [],
                                        footer: String(localized: "安装 \(slugs) 技能与 utermctl，随 uTerm 自动更新。"))
        observe({ [skills] () -> [SkillRow]? in
            guard skills.didLoad else { return nil }
            return skills.availableTargets.map { SkillRow(target: $0, status: skills.status(for: $0), busy: skills.isBusy($0)) }
        }, apply: { [weak self, weak group] rows in
            guard let self else { return }
            let targets: [NSView]
            if let rows, !rows.isEmpty {
                targets = rows.map(self.row)
            } else {
                targets = [rows == nil
                    ? UDSettingsEmptyRowView(symbol: "magnifyingglass", text: String(localized: "正在检测本机的 AI 命令行工具…"))
                    : UDSettingsEmptyRowView(symbol: "sparkles",
                                             text: String(localized: "未检测到 Claude、Codex、Cursor、CodeBuddy 或 Antigravity 的命令行工具。"))]
            }
            group?.setRows(targets + [linkRow, problem])
        })
        return group
    }

    private func row(_ row: SkillRow) -> NSView {
        var trailing: [NSView] = []
        // 已安装不再挂「已安装」徽标：右侧已经有「卸载」，状态一目了然（user 要求去掉）。
        if case .installed = row.status {} else { trailing.append(UDBadgeView(chip: row.status.displayLabel, tint: Self.pillTint(row.status))) }
        if row.status.canInstall {
            let install = UDButtonView(String(localized: "安装", comment: "安装 AI 技能"), style: .primary, isLoading: row.busy) { [skills] in
                Task { await skills.install(row.target) }
            }
            trailing.append(install)
        } else if row.status.canUninstall {
            let uninstall = UDButtonView(String(localized: "卸载", comment: "卸载 AI 技能"), style: .secondary, isLoading: row.busy) { [skills] in
                Task { await skills.uninstall(row.target) }
            }
            trailing.append(uninstall)
        }
        return UDSettingsListRowView(icon: .symbol(row.target.iconSystemName), tint: Self.iconTint(row.status), title: row.target.displayName,
                                     subtitle: row.status.conflictReason ?? Self.statusHint(row.status), trailing: trailing)
    }

    private static func iconTint(_ status: SkillInstallStatus) -> NSColor {
        switch status {
        case .installed: UDNSColor.success
        case .brokenLink: UDNSColor.caution
        case .conflict: UDNSColor.danger
        case .notInstalled: UDNSColor.text2
        }
    }

    private static func pillTint(_ status: SkillInstallStatus) -> NSColor {
        switch status {
        case .installed: UDNSColor.accentInk
        case .brokenLink: UDNSColor.caution
        case .conflict: UDNSColor.danger
        case .notInstalled: UDNSColor.text4
        }
    }

    private static func binLinkHint(_ status: SkillInstallStatus) -> String {
        switch status {
        case .installed: String(localized: "已链接", comment: "utermctl 已链接到 ~/.local/bin")
        case .conflict(let reason): reason
        case .brokenLink: String(localized: "链接指向旧位置。关闭再打开开关即可修复。")
        case .notInstalled: String(localized: "可在终端里直接运行 utermctl")
        }
    }

    private static func statusHint(_ status: SkillInstallStatus) -> String {
        switch status {
        case .installed: String(localized: "已安装", comment: "AI 技能安装状态")
        case .notInstalled: String(localized: "尚未安装", comment: "AI 技能安装状态")
        case .brokenLink: String(localized: "链接失效或技能缺失。点「安装」修复。")
        case .conflict: String(localized: "目标位置被占用")
        }
    }
}
