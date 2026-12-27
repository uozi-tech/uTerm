import AppKit
import UDesignKit

/// 欢迎窗口「我的 Mac」› 我的设备：设备组（docs/remote-device-group-design.md §6）。
///
/// - 还没进组：一句说明、这台设备一行带「加入」、你的其它设备（只显示）。
/// - 点了「加入」：这一行下面大字显示 6 位数和「取消」，作废过就说一声；失败写原因。
/// - 已进组：组员名单，每行一个操作（别的设备「移除…」，这台「离开…」）；下面是组里这台设备还不能用的 Mac
///   （「还没通的 Mac」，有才显示），再下面是还没进组的设备。
/// - 被移除的设备还有 Mac 没撤完时：一组「已移除的设备」，每台一行（还有几台 Mac 没撤）。
/// - 这台被移出了：说一声，再给「加入」。
///
/// 状态在 App 级的 `RemoteDeviceGroupService`（全 App 一个、后台一直在读名册）；别的设备想加入时由
/// `RemoteDeviceGroupPrompt` 单独弹面板输码，不在这一页。页面开着时轮询改快。
final class RemoteMyDevicesGroup: SettingsSectionView {
    private let service: RemoteDeviceGroupService
    private var polling: Task<Void, Never>?
    private var isAsking = false

    init(service: RemoteDeviceGroupService) {
        self.service = service
        super.init()
        let main = UDSettingsGroupView(title: RemoteDeviceGroupCopy.title, rows: [])
        let pending = UDSettingsGroupView(title: RemoteDeviceGroupCopy.pendingHostsHeader, rows: [], footer: RemoteDeviceGroupCopy.pendingHostsFooter)
        let removed = UDSettingsGroupView(title: RemoteDeviceGroupCopy.removedHeader, rows: [], footer: RemoteDeviceGroupCopy.removedFooter)
        let outside = UDSettingsGroupView(title: RemoteDeviceGroupCopy.outsideHeader, rows: [], footer: RemoteDeviceGroupCopy.outsideFooter)
        let invite = RemoteGroupInviteGroup(service: service)
        install([main, pending, removed, outside, invite])
        observe { [weak self] in
            guard let self else { return }
            guard let model = service.model else {
                main.footer = RemoteDeviceGroupCopy.intro + RemoteDeviceGroupCopy.howToJoin
                main.setRows([UDSettingsEmptyRowView(symbol: "exclamationmark.triangle", text: RemoteDeviceGroupCopy.unavailable)])
                for group in [pending, removed, outside, invite] as [NSView] { group.isHidden = true }
                return
            }
            let isMember = model.isInGroup && !model.isSelfRemoved
            main.footer = isMember ? RemoteDeviceGroupCopy.groupFooter : RemoteDeviceGroupCopy.intro + RemoteDeviceGroupCopy.howToJoin
            main.setRows(rows(model, isMember: isMember))
            invite.isHidden = false
            Self.show(isMember ? model.pendingHosts : [], in: pending) { host in
                Self.row("desktopcomputer", host.name, trailing: RemoteDeviceGroupCopy.pendingHostStatus(host.status), isWarning: RemoteDeviceGroupCopy.isWarning(host.status))
            }
            Self.show(model.isSelfRemoved ? [] : model.removedDevices, in: removed) { Self.row("minus.circle", $0.name, trailing: RemoteDeviceGroupCopy.removedStatus($0)) }
            Self.show(isMember ? model.otherDevices : [], in: outside) {
                Self.row(settingsDeviceSymbol(for: $0), $0.name, subtitle: RemoteDeviceGroupCopy.outsideSubtitle($0, pairedHosts: model.pairedHostIDs))
            }
        }
        observe({ service.pendingInvitation }, apply: { [weak self] _ in self?.confirmInvitation() })
    }

    /// 页面开着时轮询改快。
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        polling?.cancel()
        guard window != nil else { return }
        service.ensureModel()
        polling = Task { [service] in await service.keepActive() }
        DispatchQueue.main.async { [weak self] in self?.confirmInvitation() }
    }

    private static func show<Item>(_ items: [Item], in group: UDSettingsGroupView, row: (Item) -> NSView) {
        group.isHidden = items.isEmpty
        group.setRows(items.map(row))
    }

    private static func row(_ symbol: String, _ title: String, subtitle: String? = nil, trailing: String? = nil, isWarning: Bool = false) -> NSView {
        let status = trailing.map { UDLabel($0, style: .note, color: isWarning ? UDNSColor.warning : UDNSColor.text3, lines: 1) }
        return UDSettingsListRowView(icon: .symbol(symbol), tint: UDNSColor.text3, title: title, subtitle: subtitle, trailing: status.map { [$0] } ?? [])
    }

    // MARK: - 第一组

    private func rows(_ model: RemoteDeviceGroup, isMember: Bool) -> [NSView] {
        var rows: [NSView] = []
        if let error = model.storageError { rows.append(UDSettingsNoteView(tone: .danger, text: error)) }
        if model.isSelfRemoved { rows.append(UDSettingsNoteView(tone: .warning, text: RemoteDeviceGroupCopy.selfRemoved)) }
        if isMember {
            if let waiting = model.awaitingAcknowledgement { rows.append(UDSettingsNoteView(tone: .neutral, text: RemoteDeviceGroupCopy.awaiting(waiting))) }
            return rows + model.members.map { member in
                UDSettingsListRowView(icon: .symbol(settingsDeviceSymbol(for: member.device)), tint: UDNSColor.accentInk, title: member.device.name,
                                      subtitle: RemoteDeviceGroupCopy.memberSubtitle(member), trailing: [UDMoreButtonView(help: String(localized: "更多")) { [weak self] in self?.menuItems(member, model) ?? [] }])
            }
        }
        if model.suggestsJoiningLocalMac { rows.append(UDSettingsNoteView(tone: .neutral, text: RemoteDeviceGroupCopy.joinThisMacHint)) }
        rows.append(joinRow(model))
        if let progress = joinProgress(model) { rows.append(progress) }
        rows += model.listedOtherDevices.map { Self.row(settingsDeviceSymbol(for: $0), $0.name, subtitle: $0.modelDetail) }
        if model.listedOtherDevices.isEmpty { rows.append(UDSettingsEmptyRowView(symbol: "laptopcomputer.and.iphone", text: RemoteDeviceGroupCopy.noOtherDevices)) }
        return rows
    }

    private func joinRow(_ model: RemoteDeviceGroup) -> NSView {
        let isShowingCode = if case .showingCode = model.joinState { true } else { false }
        let join = UDButtonView(String(localized: "加入", comment: "加入设备组"), style: .secondary) { [service] in
            model.startJoin()
            service.poke()
        }
        return UDSettingsListRowView(icon: .symbol(settingsDeviceSymbol(for: model.local)), tint: UDNSColor.accentInk, title: model.local.name,
                                     subtitle: [RemoteDeviceGroupCopy.thisDevice, RemoteDeviceGroupCopy.notJoined].joined(separator: " · "), trailing: isShowingCode ? [] : [join])
    }

    private func joinProgress(_ model: RemoteDeviceGroup) -> NSView? {
        switch model.joinState {
        case .showingCode(let code, let attemptsLeft):
            let digits = UDLabel(RemotePairingCode.grouped(code), style: UDTextStyle(size: 34, line: 42, weight: .semibold, isMonospaced: true), lines: 1)
            digits.isSelectable = true
            return SettingsCenteredBlockView([
                UDLabel(RemoteDeviceGroupCopy.codeTitle, style: .emphasis), digits,
                UDButtonView(String(localized: "取消", comment: "取消操作的按钮"), style: .secondary) { model.cancelJoin() },
            ], caption: model.invitation.map(RemoteDeviceGroupCopy.joiningVia) ?? RemoteDeviceGroupCopy.codeCaption(attemptsLeft: attemptsLeft))
        case .failed(let reason):
            return SettingsCenteredBlockView([
                UDLabel(RemoteDeviceGroupCopy.failedTitle, style: .emphasis),
                UDButtonView(String(localized: "好", comment: "确认提示的按钮（OK）"), style: .secondary) { model.cancelJoin() },
            ], caption: reason)
        case .joined, nil: return nil
        }
    }

    private func menuItems(_ member: RemoteDeviceGroup.MemberRow, _ model: RemoteDeviceGroup) -> [UDMenuItem] {
        guard !member.isLocal else {
            return [UDMenuItem(label: String(localized: "离开…"), systemImage: "rectangle.portrait.and.arrow.right", danger: true) { [weak self, service] in
                self?.confirm(RemoteDeviceGroupCopy.leaveTitle, RemoteDeviceGroupCopy.leaveMessage, action: String(localized: "离开"), destructive: true) {
                    Task { await service.leave() }
                }
            }]
        }
        return [UDMenuItem(label: String(localized: "移除…"), systemImage: "minus.circle", danger: true) { [weak self, service] in
            let plan = RemoteGroupRemovalPlan(target: member.device, cascade: model.devicesAdmitted(by: member.device.id))
            RemoteGroupRemoveSheet(plan: plan) { await service.remove($0) }.present(on: self?.window)
        }]
    }

    // MARK: - 打开了一份邀请

    /// 「通过「X」的邀请加入设备组？」。确认后验证码就显示在这一页。
    private func confirmInvitation() {
        guard !isAsking, let window, window.attachedSheet == nil, let invitation = service.pendingInvitation else { return }
        isAsking = true
        let alert = NSAlert()
        alert.messageText = RemoteDeviceGroupCopy.acceptTitle(invitation)
        alert.informativeText = RemoteDeviceGroupCopy.acceptMessage(invitation, leavesCurrentGroup: service.model?.isInGroup ?? false)
        alert.addButton(withTitle: String(localized: "加入", comment: "加入设备组"))
        alert.addButton(withTitle: String(localized: "取消"))
        present(alert) { [weak self] response in
            guard let self else { return }
            isAsking = false
            guard response == .alertFirstButtonReturn else {
                service.pendingInvitation = nil
                return
            }
            do throws(RemoteDeviceGroup.InvitationError) {
                try service.acceptInvitation(invitation)
            } catch {
                explain(RemoteDeviceGroupCopy.failedTitle, RemoteDeviceGroupCopy.invitationError(error, inviter: invitation.inviter.name))
            }
        }
    }
}

/// 移除前的确认：列出由它加进来的设备（默认一起移除，可以取消勾选）。先验证本人，移除做了才关；没过单子留着，
/// 可以再点或取消。
final class RemoteGroupRemoveSheet: SheetPage {
    private var plan: RemoteGroupRemovalPlan

    /// - Parameter onRemove: 返回移除做了没有。
    init(plan: RemoteGroupRemovalPlan, onRemove: @escaping ([UUID]) async -> Bool) {
        self.plan = plan
        super.init(width: 400)
        var rows: [NSView] = [Self.title(RemoteDeviceGroupCopy.removeTitle(plan.target)),
                              UDLabel(RemoteDeviceGroupCopy.removeMessage + RemoteDeviceGroupCopy.removeRevokesMacs, style: .note, color: UDNSColor.text2, yieldsWidth: true)]
        if !plan.cascade.isEmpty {
            rows.append(UDDialogStack.group([UDLabel(RemoteDeviceGroupCopy.cascadeHeader, style: .note, color: UDNSColor.text2, yieldsWidth: true)] + plan.cascade.map { device in
                let box = UDCheckboxView(device.name, isOn: plan.includes(device.id))
                box.onChange = { [weak self] in self?.plan.set(device.id, included: $0) }
                return box
            }, spacing: 8))
        }
        // 破坏性的「移除」不当默认按钮：回车不能直接把设备移出组。
        let remove = UDButtonView(String(localized: "移除", comment: "从设备组移除设备"), style: .danger)
        remove.onPress = { [weak self, weak remove] in
            guard let self else { return }
            remove?.isEnabled = false
            Task {
                if await onRemove(self.plan.ids) { self.dismiss() } else { remove?.isEnabled = true }
            }
        }
        rows.append(Self.buttons([cancelButton(), remove]))
        setContent(rows)
    }
}
