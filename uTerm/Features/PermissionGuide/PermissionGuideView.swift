import AppKit
import SwiftUI
import UDesignKit

/// 授权引导窗口：系统授权和跟授权有关的开关都在这一处（user 定：不用在设置页、系统设置和引导之间来回找）。
/// 第一次启动自动弹一次（见 `PermissionGuideWindow.shouldPresentAtLaunch`），之后从「uTerm › 授权引导…」打开。
/// 设置页里的原开关照旧留着，两边读写同一份设置。
///
/// 版式：双栏放在**一张卡**里（四周留 `cardInset`），收尾栏在卡内最下方，卡的圆角下沿告诉人「到底了」。
/// 总开关没开时下级项不出现，第一次打开只有几行；等用户去系统设置里操作的那一项，步骤就地展开。
/// 27.3 起与更早的系统给「键盘与鼠标」授权的步骤不同，见 `SystemControlPermission`。
struct PermissionGuideView: View {
    @State private var model: PermissionGuideModel
    @State private var lockUnlock = RemoteDesktopPermissionState()
    @State private var appLock: AppLockToggleModel
    @State private var skills: SkillManagerModel
    @Environment(RemoteHostServer.self) private var server
    @Environment(RemoteControlSettings.self) private var remote
    @Environment(ControlSettings.self) private var cli
    @Environment(BackgroundServiceSettings.self) private var background
    @Environment(AppUpdater.self) private var updater
    @Environment(\.closeWindow) private var closeWindow

    init(model: PermissionGuideModel = PermissionGuideModel(environment: .live),
         appLock: AppLockToggleModel = AppLockToggleModel(), skills: SkillManagerModel = SkillManagerModel()) {
        _model = State(initialValue: model)
        _appLock = State(initialValue: appLock)
        _skills = State(initialValue: skills)
    }

    private var needsRemotePermissions: Bool { remote.isEnabled && remote.isDesktopEnabled }

    var body: some View {
        AppKitFittingHost {
            PermissionGuidePage(PermissionGuideContext(model: model, lockUnlock: lockUnlock, appLock: appLock, skills: skills,
                                                       remote: remote, cli: cli, background: background, updater: updater),
                                server: server, close: { closeWindow() })
        }
        .frame(width: PermissionGuideMetrics.windowWidth)
        .fixedSize(horizontal: false, vertical: true)
        .background(UD.pageBg)
        .contentSizedUnderTitleBar()
        // 开着系统的「键盘导航」时，窗口一打开就会选中第一个开关并画上焦点框；按 Tab 仍可逐项选。
        .disablesInitialAutoFocus()
        .background { WorkspaceWindowChrome(serverName: String(localized: "授权引导"), background: WS.canvasNSColor) }
        .onAppear {
            model.start()
            background.refreshLoginItemStatus()
        }
        .onDisappear { model.stop() }
        .task(id: needsRemotePermissions) {
            await model.setNeedsRemotePermissions(needsRemotePermissions)
            if needsRemotePermissions { await lockUnlock.refreshLockUnlock() }
        }
        .task(id: cli.isEnabled) {
            if cli.isEnabled { await skills.load() }
        }
        .task(id: model.shouldPoll) {
            while model.shouldPoll, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                await model.refresh()
            }
        }
        // 从系统设置切回来时重新读一遍。
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            background.refreshLoginItemStatus()
            Task { await model.appBecameActive() }
        }
        // 设置页也能改这几项，它们不是共享的可观察对象：窗口重新成为焦点时对齐。
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            appLock.reload()
            if cli.isEnabled { Task { await skills.load() } }
        }
        .onReceive(NotificationCenter.default.publisher(for: .remoteLockUnlockStateDidChange)) { _ in
            guard needsRemotePermissions else { return }
            Task { await lockUnlock.refreshLockUnlock() }
        }
    }
}

/// 引导页要读写的全部状态。
struct PermissionGuideContext {
    let model: PermissionGuideModel
    let lockUnlock: RemoteDesktopPermissionState
    let appLock: AppLockToggleModel
    let skills: SkillManagerModel
    let remote: RemoteControlSettings
    let cli: ControlSettings
    let background: BackgroundServiceSettings
    let updater: AppUpdater

    var needsRemotePermissions: Bool { remote.isEnabled && remote.isDesktopEnabled }
}

/// 引导窗口的内容。两栏里的行一次建好，按状态显示；说明与步骤随状态重建。
private final class PermissionGuidePage: SettingsSectionView {
    private let context: PermissionGuideContext
    private var model: PermissionGuideModel { context.model }
    private let leading = UDDialogStack.group([], spacing: 0)
    private let trailing = UDDialogStack.group([], spacing: 0)

    init(_ context: PermissionGuideContext, server: RemoteHostServer, close: @escaping () -> Void) {
        self.context = context
        super.init()
        let remote = remoteSection(), cli = cliSection(), startup = startupSection(), basic = basicSection()
        let columns = UDDialogStack.row([leading, trailing], spacing: PermissionGuideMetrics.columnSpacing)
        columns.alignment = .top
        leading.widthAnchor.constraint(equalTo: trailing.widthAnchor).isActive = true
        let padded = NSView()
        padded.fill(with: columns, insets: NSEdgeInsets(top: 0, left: PermissionGuideMetrics.inset, bottom: 14, right: PermissionGuideMetrics.inset))
        let card = CardView(UDDialogStack.group([padded, FillView.hairline(), footer(context.remote, server, close)], spacing: 0))
        let inset = UD.Layout.cardInset
        let body = NSView()
        body.fill(with: card, insets: NSEdgeInsets(top: 0, left: inset, bottom: inset, right: inset))
        let titleBar = WindowTitleBarView(title: String(localized: "授权引导"), fill: WS.canvasNSColor, separator: false)
        fill(with: UDDialogStack.group([titleBar.pinned(height: WindowTitleBarView.height), body], spacing: 0))

        // 命令行那组没开时只有一行，放左栏下面；开了行数多，挪到右栏最上面，两栏差不多高。
        observe({ context.cli.isEnabled }, apply: { [leading, trailing] enabled in
            for column in [leading, trailing] { column.arrangedSubviews.forEach { $0.removeFromSuperview() } }
            for (column, sections) in [(leading, enabled ? [remote] : [remote, cli]), (trailing, enabled ? [cli, startup, basic] : [startup, basic])] {
                for section in sections {
                    column.addArrangedSubview(section)
                    section.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
                }
            }
        })
        observe({ context.appLock.unavailableAlert }, apply: { [weak self] shown in
            guard shown else { return }
            self?.explain(AppLockToggleModel.unavailableTitle, AppLockToggleModel.unavailableMessage)
            context.appLock.unavailableAlert = false
        })
    }

    // MARK: - 远程控制

    private func remoteSection() -> NSView {
        let remote = context.remote, lockUnlock = context.lockUnlock
        let master = PermissionGuideRow(String(localized: "允许远程控制这台 Mac"),
                                        trailing: toggle(get: { remote.isEnabled }, set: { remote.isEnabled = $0 }))
        let screen = permissionRow(.screenCapture, hint: String(localized: "让配对过的设备看到屏幕"), nested: true)
        let control = permissionRow(.control, hint: "", nested: true)
        let screenNote = SlotView(), controlNote = SlotView()
        let install = guideButton("", .secondary) { lockUnlock.requestLockUnlock() }
        let lock = PermissionGuideRow(String(localized: "锁屏接入（可选）"), hint: "", nested: true, trailing: install)
        let shell = PermissionGuideRow(String(localized: "允许打开本机终端"), nested: true,
                                       trailing: toggle(get: { remote.isLocalShellEnabled }, set: { remote.isLocalShellEnabled = $0 }))
        observe { [context] in
            let needed = context.needsRemotePermissions
            master.hint = remote.isEnabled ? nil : String(localized: "打开后再列出它需要的授权")
            screen.isHidden = !needed
            control.isHidden = !needed
            shell.isHidden = !remote.isEnabled
            lock.isHidden = !(needed && lockUnlock.lockUnlockNeedsAttention)
            let outdated = lockUnlock.lockUnlockState == .outdated
            lock.hint = lockUnlock.lockUnlockError ?? (outdated ? String(localized: "插件版本过旧或未通过校验，请更新")
                                                                : String(localized: "锁屏时免密解锁并开启帘幕"))
            install.title = outdated ? String(localized: "更新插件") : String(localized: "安装", comment: "安装 AI 技能")
            install.isLoading = lockUnlock.installingLockUnlock
            install.isEnabled = !lockUnlock.installingLockUnlock
        }
        observe { [weak self] in
            guard let self else { return }
            let needed = context.needsRemotePermissions
            control.hint = controlHint
            screenNote.show(needed && model.isWaiting(for: .screenCapture) ? screenCaptureNote() : nil)
            if needed, model.hostUnavailable {
                controlNote.show(PermissionGuideNote([Self.text(String(localized: "远程控制组件还没启动，请稍后再试。"))], isWarning: true))
            } else {
                controlNote.show(needed && model.isWaiting(for: .control) ? controlSteps() : nil)
            }
        }
        return section(String(localized: "远程控制"), [master, screen, screenNote, control, controlNote, lock, shell])
    }

    private var controlHint: String {
        if model.status(of: .control) == .partial {
            return String(localized: "只授权了部分 App，还不能操作整台 Mac")
        }
        return model.isWaiting(for: .control)
            ? String(localized: "系统设置里叫「\(model.controlPermission.name)」")
            : String(localized: "不授权时只能查看，不能操作")
    }

    /// 屏幕录制：各版本都由系统弹框带过去，这里只留「再打开一次」和做不到自动更新时的说明。
    private func screenCaptureNote() -> NSView {
        let message = model.isHeldByConnectedDevice(.screenCapture)
            ? String(localized: "有设备正在连接，断开后再回到这里，状态会更新。")
            : String(localized: "在系统设置里打开「uTerm」，再回到这里。")
        return PermissionGuideNote([Self.text(message)] + noteActions(.screenCapture))
    }

    /// 控制授权的步骤：27.3 起要自己添加并选「覆盖系统保护」；更早的系统在列表里打开开关就行。
    private func controlSteps() -> NSView {
        guard model.controlPermission == .protectionOverride else {
            return PermissionGuideNote([Self.text(String(localized: "在系统设置里打开「uTerm 远程控制」，再回到这里。"))] + noteActions(.control))
        }
        let isPartial = model.status(of: .control) == .partial
        let steps = isPartial ? [
            String(localized: "选中「uTerm 远程控制」，点「移除」（−）"),
            String(localized: "点「添加」（+），重新选「uTerm 远程控制」"),
            String(localized: "这次点「覆盖系统保护」，不要点「选取 App」"),
        ] : [
            String(localized: "点「添加」（+），选「uTerm 远程控制」"),
            String(localized: "点「覆盖系统保护」，逐条确认。不要点「选取 App」"),
            String(localized: "点「允许系统与 App 保护覆盖」，输入密码"),
        ]
        // 序号对齐，换行后文字不缩到序号下面。
        let list = UDDialogStack.group(steps.enumerated().map { index, step in
            let number = UDLabel("\(index + 1).", style: .note, color: UDNSColor.text3, lines: 1)
            number.setContentHuggingPriority(.required, for: .horizontal)
            let row = UDDialogStack.row([number, Self.text(step)], spacing: 6)
            row.alignment = .firstBaseline
            return row
        }, spacing: 5)
        return PermissionGuideNote([list] + noteActions(.control), isWarning: isPartial)
    }

    private func noteActions(_ kind: PermissionKind) -> [NSView] {
        let model = self.model, relaunches = model.offersRelaunch(for: kind)
        var buttons = [guideButton(String(localized: "打开系统设置"), .secondary) { model.openSettings(kind) }]
        if relaunches { buttons.append(guideButton(String(localized: "重新启动"), .secondary) { model.relaunch() }) }
        let row = UDDialogStack.row(buttons + [UDDialogStack.spacer()], spacing: 8)
        return relaunches ? [Self.text(String(localized: "已经打开了，状态还没变？重新启动 uTerm 后生效。"), color: UDNSColor.text3), row] : [row]
    }

    // MARK: - 权限行

    private func permissionRow(_ kind: PermissionKind, hint: String, nested: Bool = false) -> PermissionGuideRow {
        let slot = SlotView()
        observe { [weak self] in slot.show(self?.permissionAction(kind)) }
        return PermissionGuideRow(kind.title, hint: hint, nested: nested, trailing: slot)
    }

    private func permissionAction(_ kind: PermissionKind) -> NSView {
        let model = self.model
        let request = { _ = Task { await model.request(kind) } }
        switch model.status(of: kind) {
        case .checking: return Self.state(String(localized: "检测中", comment: "权限状态"))
        case .granted: return Self.state(String(localized: "已允许", comment: "权限状态"), isGranted: true)
        case .notAsked: return guideButton(String(localized: "允许", comment: "授权引导：请求系统权限"), .primary, action: request)
        case .notGranted, .partial:
            if model.isWaiting(for: kind) { return Self.state(String(localized: "等待授权", comment: "权限状态：等用户在系统设置里打开")) }
            if kind == .notifications || kind == .localNetwork {
                // 拒绝过就不再弹框了，只能去系统设置里开。
                return guideButton(String(localized: "打开系统设置"), .secondary) { model.openSettings(kind) }
            }
            return guideButton(String(localized: "去授权", comment: "授权引导：开始给一项系统授权的按钮"), .primary, action: request)
        }
    }

    // MARK: - 命令行与 AI

    private func cliSection() -> NSView {
        let cli = context.cli, background = context.background, skills = context.skills
        let master = PermissionGuideRow(String(localized: "启用命令行接口"),
                                        trailing: toggle(get: { cli.isEnabled }, set: { cli.isEnabled = $0 }))
        let mutations = PermissionGuideRow(String(localized: "允许执行命令与写入"), hint: String(localized: "含 SFTP 写入、端口转发启停与终端输入"),
                                           nested: true, trailing: toggle(get: { cli.allowMutations }, set: { cli.allowMutations = $0 }))
        let onDemand = PermissionGuideRow(String(localized: "允许 CLI 按需启动"), nested: true,
                                          trailing: toggle(get: { background.allowOnDemandLaunch }, set: { background.allowOnDemandLaunch = $0 }))
        let targets = SlotView(), problem = SlotView()
        observe {
            master.hint = cli.isEnabled ? nil : String(localized: "让本机的 AI 工具经 uTerm 使用你保存的主机")
            mutations.isHidden = !cli.isEnabled
            onDemand.isHidden = !cli.isEnabled
            let error = cli.isEnabled ? cli.startupError ?? skills.lastError : nil
            problem.show(error.map { PermissionGuideNote([Self.text($0)], isWarning: true) })
        }
        observe { [weak self] in
            guard let self, cli.isEnabled, !skills.availableTargets.isEmpty else {
                targets.show(nil)
                return
            }
            targets.show(UDDialogStack.group(skills.availableTargets.map(self.skillRow), spacing: 0))
        }
        return section(String(localized: "命令行与 AI", comment: "授权引导分组"), [master, mutations, onDemand, targets, problem])
    }

    private func skillRow(_ target: SkillTarget) -> NSView {
        let skills = context.skills, status = skills.status(for: target), busy = skills.isBusy(target)
        let action: NSView
        if status.canInstall {
            let install = guideButton(String(localized: "安装", comment: "安装 AI 技能"), .secondary) { Task { await skills.install(target) } }
            install.isLoading = busy
            install.isEnabled = !busy
            action = install
        } else {
            action = Self.state(status.displayLabel, isGranted: status == .installed)
        }
        return PermissionGuideRow(String(localized: "\(target.displayName) 技能", comment: "AI 工具的 uTerm 技能，占位符是工具名"),
                                  hint: status.conflictReason, nested: true, trailing: action)
    }

    // MARK: - 启动与安全、常用

    private func startupSection() -> NSView {
        let background = context.background, appLock = context.appLock
        let login = PermissionGuideRow(String(localized: "登录后在后台启动"),
                                       trailing: toggle(get: { background.launchAtLoginSwitch }, set: { background.launchAtLoginSwitch = $0 }))
        let approval = SlotView()
        observe { [weak self] in
            login.hint = background.loginItemError
            guard let self, background.needsLoginItemApproval else {
                approval.show(nil)
                return
            }
            approval.show(PermissionGuideNote([
                Self.text(String(localized: "等待系统批准：在「系统设置 › 通用 › 登录项与扩展」里允许 uTerm 在后台运行。")),
                UDDialogStack.row([guideButton(String(localized: "打开系统设置"), .secondary) { BackgroundServiceSettings.openLoginItemSettings() },
                                   UDDialogStack.spacer()]),
            ], isWarning: true))
        }
        return section(String(localized: "启动与安全", comment: "授权引导分组"), [
            login, approval,
            PermissionGuideRow(String(localized: "启动时验证身份"),
                               trailing: toggle(get: { appLock.isOnSwitch }, set: { appLock.isOnSwitch = $0 })),
        ])
    }

    private func basicSection() -> NSView {
        let updater = context.updater
        var rows: [NSView] = [
            permissionRow(.notifications, hint: String(localized: "命令执行完毕或等待输入时提醒你")),
            permissionRow(.localNetwork, hint: String(localized: "局域网同步与远程控制要用到")),
        ]
        if updater.isAvailable {
            rows.append(PermissionGuideRow(String(localized: "自动检查更新"),
                                           trailing: toggle(get: { updater.automaticallyChecksForUpdates },
                                                            set: { updater.automaticallyChecksForUpdates = $0 })))
        }
        return section(String(localized: "常用"), rows)
    }

    // MARK: - 收尾栏

    private func footer(_ settings: RemoteControlSettings, _ server: RemoteHostServer, _ close: @escaping () -> Void) -> NSView {
        let text = UDLabel(style: .note, color: UDNSColor.text3, lines: 1, yieldsWidth: true)
        let connect = UDButtonView(String(localized: "连接手机…", comment: "授权引导：打开配对二维码"), style: .secondary) { [weak self] in
            RemoteConnectPhoneSheet(settings: settings, server: server).present(on: self?.window)
        }
        let done = UDButtonView(String(localized: "完成"), onPress: close)
        done.keyEquivalent = "\r"
        observe { [weak self, context] in
            text.text = self?.footerText ?? ""
            connect.isHidden = !context.remote.isEnabled
        }
        let bar = NSView()
        bar.fill(with: UDDialogStack.row([text, connect, done], spacing: 10),
                 insets: NSEdgeInsets(top: 0, left: PermissionGuideMetrics.inset - 4, bottom: 0, right: PermissionGuideMetrics.inset - 4))
        return bar.pinned(height: 52)
    }

    private var footerText: String {
        let missing = model.missingKinds.map(\.title)
        guard !missing.isEmpty else { return String(localized: "以后从菜单「uTerm › 授权引导…」随时回来。") }
        let names = missing.joined(separator: String(localized: "、", comment: "并列项之间的分隔符"))
        return String(localized: "还没授权：\(names)", comment: "授权引导底部，占位符是几项权限名")
    }

    // MARK: - 零件

    private func section(_ title: String, _ rows: [NSView]) -> NSView {
        let header = NSView()
        let label = UDLabel(title, style: .label, color: UDNSColor.text3, lines: 1)
        label.markAsHeading()
        header.fill(with: label, insets: NSEdgeInsets(top: 16, left: 0, bottom: 2, right: 0))
        return UDDialogStack.group([header] + rows, spacing: 0)
    }

    private func guideButton(_ title: String, _ style: UDButtonView.Style, action: @escaping () -> Void) -> UDButtonView {
        UDButtonView(title, style: style, height: PermissionGuideMetrics.buttonHeight, onPress: action)
    }

    /// 行右侧的文字状态。检测中也只写字：本地网络在断网时会一直停在检测中，转圈会让整窗每帧重绘。
    private static func state(_ text: String, isGranted: Bool = false) -> NSView {
        UDLabel(text, style: .note, color: isGranted ? UDNSColor.success : UDNSColor.text3, lines: 1)
    }

    private static func text(_ text: String, color: NSColor = UDNSColor.text) -> UDLabel {
        UDLabel(text, style: .note, color: color, yieldsWidth: true)
    }
}
