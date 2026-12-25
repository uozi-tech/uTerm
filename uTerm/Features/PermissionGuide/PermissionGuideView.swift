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
    @State private var connectingPhone = false
    @Environment(RemoteControlSettings.self) private var remote
    @Environment(ControlSettings.self) private var cli
    @Environment(BackgroundServiceSettings.self) private var background
    @Environment(AppUpdater.self) private var updater
    @Environment(\.dismiss) private var dismiss

    init(model: PermissionGuideModel = PermissionGuideModel(environment: .live),
         appLock: AppLockToggleModel = AppLockToggleModel(), skills: SkillManagerModel = SkillManagerModel()) {
        _model = State(initialValue: model)
        _appLock = State(initialValue: appLock)
        _skills = State(initialValue: skills)
    }

    private var needsRemotePermissions: Bool { remote.isEnabled && remote.isDesktopEnabled }

    var body: some View {
        VStack(spacing: 0) {
            PermissionGuideTitleBar()
            // 内容本身就放得下，不套 ScrollView；窗口高度跟着内容走（Scene 上是 .contentSize）。
            VStack(spacing: 0) {
                HStack(alignment: .top, spacing: PermissionGuideMetrics.columnSpacing) {
                    VStack(spacing: 0) {
                        remoteSection
                        if !cli.isEnabled { cliSection }
                    }
                    VStack(spacing: 0) {
                        if cli.isEnabled { cliSection }
                        startupSection
                        basicSection
                    }
                }
                .padding(.horizontal, PermissionGuideMetrics.inset)
                .padding(.bottom, 14)
                UDPaneDivider(.horizontal)
                footer
            }
            .udCard()
            .padding([.horizontal, .bottom], UD.Layout.cardInset)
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
        .alert(AppLockToggleModel.unavailableTitle, isPresented: $appLock.unavailableAlert) {
            Button("好", role: .cancel) {}
        } message: {
            Text(AppLockToggleModel.unavailableMessage)
        }
        .sheet(isPresented: $connectingPhone) { RemoteConnectPhoneSheet() }
    }

    // MARK: - 远程控制

    private var remoteSection: some View {
        PermissionGuideSection(title: String(localized: "远程控制")) {
            PermissionGuideRow(title: String(localized: "允许远程控制这台 Mac"),
                               hint: remote.isEnabled ? nil : String(localized: "打开后再列出它需要的授权")) {
                UDToggle(Bindable(remote).isEnabled)
            }
            if needsRemotePermissions {
                PermissionGuideRow(title: String(localized: "屏幕录制", comment: "系统权限名称"),
                                   hint: String(localized: "让配对过的设备看到屏幕"), nested: true) {
                    permissionAction(.screenCapture)
                }
                if model.isWaiting(for: .screenCapture) { screenCaptureNote }
                PermissionGuideRow(title: String(localized: "键盘与鼠标", comment: "授权引导：允许远程操作这台 Mac 的键盘和鼠标"),
                                   hint: controlHint, nested: true) {
                    permissionAction(.control)
                }
                if model.hostUnavailable {
                    PermissionGuideNote(tone: .warning) {
                        Text("远程控制组件还没启动，请稍后再试。")
                    }
                } else if model.isWaiting(for: .control) {
                    controlSteps
                }
                if lockUnlock.lockUnlockNeedsAttention { lockUnlockRow }
            }
            if remote.isEnabled {
                PermissionGuideRow(title: String(localized: "允许打开本机终端"), nested: true) {
                    UDToggle(Bindable(remote).isLocalShellEnabled)
                }
            }
        }
    }

    private var controlHint: String {
        if model.status(of: .control) == .partial {
            return String(localized: "只授权了部分 App，还不能操作整台 Mac")
        }
        return model.isWaiting(for: .control)
            ? String(localized: "系统设置里叫「\(model.controlPermission.name)」")
            : String(localized: "不授权时只能查看，不能操作")
    }

    @ViewBuilder private func permissionAction(_ kind: PermissionKind) -> some View {
        switch model.status(of: kind) {
        case .checking:
            PermissionStateLabel(text: String(localized: "检测中", comment: "权限状态"))
        case .granted:
            PermissionStateLabel(text: String(localized: "已允许", comment: "权限状态"), isGranted: true)
        case .notAsked:
            guideButton(String(localized: "允许", comment: "授权引导：请求系统权限"), .primary) { request(kind) }
        case .notGranted, .partial:
            if model.isWaiting(for: kind) {
                PermissionStateLabel(text: String(localized: "等待授权", comment: "权限状态：等用户在系统设置里打开"))
            } else if kind == .notifications || kind == .localNetwork {
                // 拒绝过就不再弹框了，只能去系统设置里开。
                guideButton(String(localized: "打开系统设置"), .secondary) { model.openSettings(kind) }
            } else {
                guideButton(String(localized: "去授权", comment: "授权引导：开始给一项系统授权的按钮"), .primary) { request(kind) }
            }
        }
    }

    /// 屏幕录制：各版本都由系统弹框带过去，这里只留「再打开一次」和做不到自动更新时的说明。
    private var screenCaptureNote: some View {
        PermissionGuideNote {
            if model.isHeldByConnectedDevice(.screenCapture) {
                Text("有设备正在连接，断开后再回到这里，状态会更新。")
            } else {
                Text("在系统设置里打开「uTerm」，再回到这里。")
            }
            noteActions(.screenCapture)
        }
    }

    /// 控制授权的步骤：27.3 起要自己添加并选「覆盖系统保护」；更早的系统在列表里打开开关就行。
    @ViewBuilder private var controlSteps: some View {
        if model.controlPermission == .protectionOverride {
            let isPartial = model.status(of: .control) == .partial
            PermissionGuideNote(tone: isPartial ? .warning : .muted) {
                VStack(alignment: .leading, spacing: 5) {
                    if isPartial {
                        PermissionGuideStep(1, "选中「uTerm 远程控制」，点「移除」（−）")
                        PermissionGuideStep(2, "点「添加」（+），重新选「uTerm 远程控制」")
                        PermissionGuideStep(3, "这次点「覆盖系统保护」，不要点「选取 App」")
                    } else {
                        PermissionGuideStep(1, "点「添加」（+），选「uTerm 远程控制」")
                        PermissionGuideStep(2, "点「覆盖系统保护」，逐条确认。不要点「选取 App」")
                        PermissionGuideStep(3, "点「允许系统与 App 保护覆盖」，输入密码")
                    }
                }
                noteActions(.control)
            }
        } else {
            PermissionGuideNote {
                Text("在系统设置里打开「uTerm 远程控制」，再回到这里。")
                noteActions(.control)
            }
        }
    }

    @ViewBuilder private func noteActions(_ kind: PermissionKind) -> some View {
        if model.offersRelaunch(for: kind) {
            Text("已经打开了，状态还没变？重新启动 uTerm 后生效。")
                .foregroundStyle(UD.text3)
        }
        HStack(spacing: 8) {
            guideButton(String(localized: "打开系统设置"), .secondary) { model.openSettings(kind) }
            if model.offersRelaunch(for: kind) {
                guideButton(String(localized: "重新启动"), .secondary) { model.relaunch() }
            }
        }
    }

    private var lockUnlockRow: some View {
        PermissionGuideRow(title: String(localized: "锁屏接入（可选）"),
                           hint: lockUnlock.lockUnlockError ?? (lockUnlock.lockUnlockState == .outdated
                               ? String(localized: "插件版本过旧或未通过校验，请更新")
                               : String(localized: "锁屏时免密解锁并开启帘幕")), nested: true) {
            guideButton(lockUnlock.lockUnlockState == .outdated
                        ? String(localized: "更新插件") : String(localized: "安装", comment: "安装 AI 技能"),
                        .secondary, isLoading: lockUnlock.installingLockUnlock) {
                lockUnlock.requestLockUnlock()
            }
            .disabled(lockUnlock.installingLockUnlock)
        }
    }

    // MARK: - 命令行与 AI

    private var cliSection: some View {
        PermissionGuideSection(title: String(localized: "命令行与 AI", comment: "授权引导分组")) {
            PermissionGuideRow(title: String(localized: "启用命令行接口"),
                               hint: cli.isEnabled ? nil : String(localized: "让本机的 AI 工具经 uTerm 使用你保存的主机")) {
                UDToggle(Bindable(cli).isEnabled)
            }
            if cli.isEnabled {
                PermissionGuideRow(title: String(localized: "允许执行命令与写入"),
                                   hint: String(localized: "含 SFTP 写入、端口转发启停与终端输入"), nested: true) {
                    UDToggle(Bindable(cli).allowMutations)
                }
                PermissionGuideRow(title: String(localized: "允许 CLI 按需启动"), nested: true) {
                    UDToggle(Bindable(background).allowOnDemandLaunch)
                }
                ForEach(skills.availableTargets, id: \.self) { skillRow($0) }
                if let error = cli.startupError ?? skills.lastError {
                    PermissionGuideNote(tone: .warning) { Text(verbatim: error) }
                }
            }
        }
    }

    private func skillRow(_ target: SkillTarget) -> some View {
        let status = skills.status(for: target)
        return PermissionGuideRow(title: String(localized: "\(target.displayName) 技能", comment: "AI 工具的 uTerm 技能，占位符是工具名"),
                                  hint: status.conflictReason, nested: true) {
            if status.canInstall {
                guideButton(String(localized: "安装", comment: "安装 AI 技能"), .secondary, isLoading: skills.isBusy(target)) {
                    Task { await skills.install(target) }
                }
                .disabled(skills.isBusy(target))
            } else {
                PermissionStateLabel(text: status.displayLabel, isGranted: status == .installed)
            }
        }
    }

    // MARK: - 启动与安全、基本

    private var startupSection: some View {
        PermissionGuideSection(title: String(localized: "启动与安全", comment: "授权引导分组")) {
            PermissionGuideRow(title: String(localized: "登录后在后台启动"), hint: background.loginItemError) {
                UDToggle(Bindable(background).launchAtLoginSwitch)
            }
            if background.needsLoginItemApproval {
                PermissionGuideNote(tone: .warning) {
                    Text("等待系统批准：在「系统设置 › 通用 › 登录项与扩展」里允许 uTerm 在后台运行。")
                    guideButton(String(localized: "打开系统设置"), .secondary) { BackgroundServiceSettings.openLoginItemSettings() }
                }
            }
            PermissionGuideRow(title: String(localized: "启动时验证身份")) {
                UDToggle($appLock.isOnSwitch)
            }
        }
    }

    private var basicSection: some View {
        PermissionGuideSection(title: String(localized: "常用")) {
            PermissionGuideRow(title: String(localized: "通知", comment: "系统权限名称"),
                               hint: String(localized: "命令执行完毕或等待输入时提醒你")) {
                permissionAction(.notifications)
            }
            PermissionGuideRow(title: String(localized: "本地网络", comment: "系统权限名称"),
                               hint: String(localized: "局域网同步与远程控制要用到")) {
                permissionAction(.localNetwork)
            }
            if updater.isAvailable {
                PermissionGuideRow(title: String(localized: "自动检查更新")) {
                    UDToggle(Bindable(updater).automaticallyChecksForUpdates)
                }
            }
        }
    }

    // MARK: - 收尾栏

    private var footer: some View {
        HStack(spacing: 10) {
            Text(footerText)
                .font(.system(size: 12))
                .foregroundStyle(UD.text3)
                .lineLimit(1)
            Spacer(minLength: 12)
            if remote.isEnabled {
                UDButton(title: String(localized: "连接手机…", comment: "授权引导：打开配对二维码"), style: .secondary) { connectingPhone = true }
            }
            UDButton(title: String(localized: "完成"), style: .primary) { dismiss() }
                .keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, PermissionGuideMetrics.inset - 4)
        .frame(height: 52)
    }

    private var footerText: String {
        let missing = model.missingKinds.map(\.title)
        guard !missing.isEmpty else { return String(localized: "以后从菜单「uTerm › 授权引导…」随时回来。") }
        let names = missing.joined(separator: String(localized: "、", comment: "并列项之间的分隔符"))
        return String(localized: "还没授权：\(names)", comment: "授权引导底部，占位符是几项权限名")
    }

    private func request(_ kind: PermissionKind) {
        Task { await model.request(kind) }
    }

    private func guideButton(_ title: String, _ style: UDButton.Style, isLoading: Bool = false,
                             action: @escaping () -> Void) -> some View {
        UDButton(title: title, style: style, height: PermissionGuideMetrics.buttonHeight, isLoading: isLoading, action: action)
            .fixedSize()
    }
}
