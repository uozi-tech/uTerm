import AppKit
import SwiftUI
import UDesignKit

/// 欢迎窗口里的「我的 Mac」：从这台 Mac 去控制别的 Mac。与「全部」「快捷命令」同构——左列表、右详情。
struct RemoteMacsPane: View {
    @Environment(RemoteMacDirectory.self) private var directory
    /// 下面几个预览、截图用例里没有注入，对应的入口点了没反应、共享文件夹那一节不显示。
    @Environment(RemoteFileSharingStore.self) private var sharing: RemoteFileSharingStore?
    @Environment(RemoteDeviceGroupService.self) private var devices: RemoteDeviceGroupService?
    @Environment(RemoteControlSettings.self) private var settings: RemoteControlSettings?
    @Environment(RemoteHostServer.self) private var server: RemoteHostServer?
    @Environment(\.preferencesStore) private var store
    /// 一进来先选中哪台（截图用例用）；nil = 第一台。
    var initialSelectionID: String?

    var body: some View {
        AppKitHost {
            RemoteMacsPage(directory: directory, sharing: sharing, devices: devices, host: settings.flatMap { settings in server.map { (settings, $0) } },
                           store: store, initialSelectionID: initialSelectionID)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(UD.panel)
        // 列表在看时按间隔问中继谁在线；关掉窗口、切走这一栏就不再问。
        .task { await directory.keepLiveStatusFresh() }
    }

    /// 一行状态：「在线 · 局域网」「在线 · 公网」「不在线」；没配对的是「局域网 · 未配对」。详情头像的读屏文字用它。
    static func status(of mac: RemoteMacDirectory.Mac) -> String {
        mac.reachabilityLabel(.status)
    }

    /// 列表行副标题：头像右下角已有在线圆点，不再重复写「在线 ·」，只写路径（如「局域网」「公网」「雷电 RDMA · 80G」）。
    static func rowSubtitle(of mac: RemoteMacDirectory.Mac) -> String {
        mac.source == .nearby ? mac.reachabilityLabel(.status) : mac.reachabilityLabel(.path)
    }

    /// 状态点的颜色：在线绿、没配对强调色、不在线灰。
    static func tint(of mac: RemoteMacDirectory.Mac) -> NSColor {
        if mac.source == .nearby { return UDNSColor.accentInk }
        return mac.isOnline ? UDNSColor.success : UDNSColor.text4
    }

    /// 图标的颜色：强调色；连不上的灰掉。在线与否由状态点表达，图标不再跟着变绿。
    static func iconTint(of mac: RemoteMacDirectory.Mac) -> NSColor {
        mac.source == .nearby || mac.canConnect ? UDNSColor.accentInk : UDNSColor.text4
    }
}

/// 左列配对过的（在上）与局域网里还没配对、登记在同一个 iCloud 账户里的（另起一组「附近的 Mac」），双击打开它的
/// 屏幕（没配对的在终端窗口的占位标签里走配对）。不在这个账户里的 Mac 不自动列出来：列表头的「配对其他 Mac」面板里粘贴
/// 邀请链接，或从同一局域网里挑一台（`RemotePairingOtherMacSheet`）。右栏是选中那台的详情。「忘记」只在列表的右键菜单里。
final class RemoteMacsPage: SettingsSectionView {
    typealias Mac = RemoteMacDirectory.Mac

    @MainActor @Observable
    fileprivate final class State {
        var selectedID: String?
    }

    fileprivate enum Row {
        case note(String), header(String), mac(Mac, isSelected: Bool)
    }

    private let directory: RemoteMacDirectory
    private let devices: RemoteDeviceGroupService?
    private let host: (RemoteControlSettings, RemoteHostServer)?
    private let state = State()
    private let openWindow = AppWindowOpener()

    init(directory: RemoteMacDirectory, sharing: RemoteFileSharingStore?, devices: RemoteDeviceGroupService?,
         host: (RemoteControlSettings, RemoteHostServer)?, store: UserDefaults, initialSelectionID: String?) {
        self.directory = directory
        self.devices = devices
        self.host = host
        super.init()
        let detail = NSView().pinned(width: 320)
        let list = listColumn()
        list.setContentHuggingPriority(.init(1), for: .horizontal)
        let columns = UDDialogStack.row([list, FillView.hairline(vertical: true), detail], spacing: 0)
        for view in columns.arrangedSubviews { view.heightAnchor.constraint(equalTo: columns.heightAnchor).isActive = true }
        let empty = Self.emptyState { [weak self] in self?.pairOther() }
        fill(with: UDDialogStack.group([columns, empty], spacing: 0))
        observe { [weak self] in
            let isEmpty = self?.macs.isEmpty != false
            columns.isHidden = isEmpty
            empty.isHidden = !isEmpty
        }
        observe({ [weak self, state] in (self?.macs.map(\.id) ?? [], state.selectedID) }, apply: { [weak self, state] ids, selected in
            if selected.map(ids.contains) != true { state.selectedID = ids.first { $0 == initialSelectionID } ?? ids.first }
            guard let self, let selected = state.selectedID, let mac = mac(selected) else { return }
            guard (detail.subviews.first as? RemoteMacDetailPage)?.key != RemoteMacDetailPage.Key(mac) else { return }
            detail.subviews.forEach { $0.removeFromSuperview() }
            detail.fill(with: RemoteMacDetailPage(mac: mac, directory: directory, sharing: sharing, store: store, current: { [weak self] in self?.mac(selected) },
                                                  perform: { [weak self] in self?.perform($0, on: selected) }))
        })
        observe({ directory.pendingInvitation }, apply: { [weak self] invitation in
            guard let self, let invitation, window != nil else { return }
            takeInvitation(invitation)
        })
        // 切回 uTerm 时马上问一次：在别的 App 里待着的这段时间，状态多半已经旧了。
        on(NSApplication.didBecomeActiveNotification) { directory.refreshLiveStatusNow() }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        if directory.isActivated { directory.startBrowsing() } else { directory.activate() }
        // 刚进窗口时窗口还不能弹单子。
        DispatchQueue.main.async { [weak self] in
            guard let self, let invitation = directory.pendingInvitation else { return }
            takeInvitation(invitation)
        }
    }

    private var macs: [Mac] { directory.macs + directory.nearbyMacs }
    private func mac(_ id: String) -> Mac? { macs.first { $0.id == id } }

    // MARK: - 动作

    fileprivate enum Action { case terminal, screen, window(RemoteDesktopWindowSummary), files, code, diagnose, address, forget }

    fileprivate func perform(_ action: Action, on id: String) {
        guard let mac = mac(id) else { return }
        switch action {
        // 没配对的在占位标签里走配对。有自定义地址时不要求已发现在线。
        case .terminal: if mac.source == .nearby || mac.canConnect { openWindow.openRemoteMac(id) }
        case .screen:
            if mac.source == .nearby { openWindow.openRemoteMac(id) } else if mac.canConnect { openWindow(value: RemoteDesktopWindowID(macID: id)) }
        case .window(let window): if mac.canConnect { openWindow.openRemoteWindow(window, macID: id, directory: directory) }
        case .files: openWindow(value: RemoteMacFilesWindowID(macID: id))
        case .code: CodeWindowRouter.shared.showCode(.pairedMac(id))
        case .diagnose: openWindow(value: RemoteDiagnosticsWindowID(macID: id))
        case .address: RemoteAddressSheet(mac: mac, directory: directory).present(on: window)
        case .forget:
            confirm(String(localized: "忘记「\(mac.name)」？"), String(localized: "忘记后需重新配对才能连接。那台 Mac 上的终端不受影响。"),
                    action: String(localized: "忘记"), destructive: true) { [directory] in directory.forget(mac) }
        }
    }

    private func takeInvitation(_ invitation: RemotePairingInvitation) {
        directory.pendingInvitation = nil
        pairOther(invitation.url.absoluteString)
    }

    private func pairOther(_ text: String = "") {
        RemotePairingOtherMacSheet(directory: directory, initialText: text) { [weak self] mac in
            guard let self, let mac else { return }
            // 从「附近的其他 Mac」挑的那台配上之前不在列表里：不改选中，只打开它的终端。
            if self.mac(mac.id) != nil { state.selectedID = mac.id }
            openWindow.openRemoteMac(mac.id)
        }.present(on: window)
    }

    private func connectPhone() {
        if let host { RemoteConnectPhoneSheet(settings: host.0, server: host.1).present(on: window) }
    }

    private func manageDevices() {
        if let devices { RemoteManageSheet(title: String(localized: "我的设备"), content: RemoteMyDevicesGroup(service: devices)).present(on: window) }
    }

    // MARK: - 左列表

    private func listColumn() -> NSView {
        // 侧栏已经写着「我的 Mac」，列表头直接是第一个分区「已配对」，几个钮跟它同一行。
        let title = Self.caption(String(localized: "已配对"))
        func button(_ symbol: String, _ name: String, _ action: @escaping () -> Void) -> NSView {
            let button = UDIconButtonView(systemImage: symbol, accessibilityName: name, onPress: action)
            button.toolTip = name
            return button
        }
        let header = NSView().pinned(height: 44)
        header.fill(with: UDDialogStack.row([
            title, UDDialogStack.spacer(),
            button("person.2", String(localized: "我的设备")) { [weak self] in self?.manageDevices() },
            button("iphone", String(localized: "连接手机")) { [weak self] in self?.connectPhone() },
            button("plus", String(localized: "配对其他 Mac")) { [weak self] in self?.pairOther() },
        ], spacing: 8), insets: NSEdgeInsets(top: 0, left: ServerRowLayout.contentPadding, bottom: 0, right: 16))

        let table = VariedListTable<Row, RemoteMacCell>(insets: NSEdgeInsets(top: 0, left: 0, bottom: 12, right: 0), height: {
            switch $0 {
            case .note: 36
            case .header: 36
            case .mac: 56
            }
        }, make: { [weak self] in
            let cell = RemoteMacCell()
            cell.onSelect = { self?.state.selectedID = $0 }
            cell.onOpen = {
                self?.state.selectedID = $0
                self?.perform(.screen, on: $0)
            }
            cell.menuItems = { self?.menuItems($0) ?? [] }
            return cell
        }, configure: { $0.show($1) })
        observe({ [directory, state] in
            let paired = directory.macs.map { Row.mac($0, isSelected: $0.id == state.selectedID) }
            let nearby = directory.nearbyMacs.map { Row.mac($0, isSelected: $0.id == state.selectedID) }
            return (paired.isEmpty ? [.note(String(localized: "还没有配对的 Mac"))] : paired) + (nearby.isEmpty ? [] : [.header(String(localized: "附近的 Mac"))] + nearby)
        }, apply: { table.show($0) })
        return UDDialogStack.group([header, table], spacing: 0)
    }

    fileprivate static func caption(_ text: String) -> UDLabel {
        let label = UDLabel(text, style: FormParts.sectionTitle, color: UDNSColor.text3, lines: 1)
        label.markAsHeading()
        return label
    }

    private func menuItems(_ mac: Mac) -> [NSMenuItem] {
        func item(_ title: String, _ action: Action, isEnabled: Bool = true) -> NSMenuItem {
            .run(title, isEnabled: isEnabled) { [weak self] in self?.perform(action, on: mac.id) }
        }
        if mac.source == .nearby { return [item(String(localized: "配对…"), .terminal)] }
        return (mac.source == .paired ? [item(String(localized: "自定义直连地址"), .address)] : []) + [
            item(String(localized: "屏幕控制"), .screen, isEnabled: mac.canConnect), item(String(localized: "打开终端"), .terminal, isEnabled: mac.canConnect),
            item(String(localized: "打开 Code"), .code, isEnabled: mac.canConnect), item(String(localized: "浏览文件"), .files, isEnabled: mac.canConnect),
            item(String(localized: "网络诊断"), .diagnose), .separator(), item(String(localized: "忘记这台 Mac…"), .forget),
        ]
    }

    /// 一台 Mac 都没有（没配对过、局域网里也没看到同一个 iCloud 账户里的）。
    static func emptyState(onPair: @escaping () -> Void) -> NSView {
        let hint = UDLabel(String(localized: "同一局域网内登录同一 iCloud 账户的 Mac 会自动出现。"), style: .note, color: UDNSColor.text3)
        hint.alignment = .center
        let action = NSStackView(views: [hint, UDButtonView(String(localized: "配对其他 Mac…"), systemImage: "plus", onPress: onPair)])
        action.orientation = .vertical
        action.spacing = 20
        return EmptyStateView(symbol: "desktopcomputer", title: String(localized: "还没有配对的 Mac"),
                              message: String(localized: "配对后可打开另一台 Mac 的终端、屏幕与文件。配对是单向的。"), action: action)
    }
}

// MARK: - 列表行

/// 一台 Mac：图标 + 名字 + 状态。选中 / 悬停与主机列表同样铺满整行的中性灰。
private final class RemoteMacCell: NSView {
    var onSelect: ((String) -> Void)?
    var onOpen: ((String) -> Void)?
    var menuItems: ((RemoteMacDirectory.Mac) -> [NSMenuItem])?

    private let caption = UDLabel(style: FormParts.sectionTitle, color: UDNSColor.text3, lines: 1)
    private let note = UDLabel(String(localized: "还没有配对的 Mac"), style: .note, color: UDNSColor.text3, lines: 1)
    private let button = HoverRow("")
    private let avatar = SymbolAvatarView()
    private let name = UDLabel(style: UDTextStyle(size: 13, line: 18, weight: .medium), lines: 1, yieldsWidth: true)
    private let subtitle = UDLabel(style: .note, color: UDNSColor.text3, lines: 1)
    private let bolt = UDSymbolView("bolt.horizontal.fill", size: 9, weight: .semibold, color: UDNSColor.success)
    private var mac: RemoteMacDirectory.Mac?

    init() {
        super.init(frame: .zero)
        button.radius = 0
        button.selectedFill = { HoverRow.neutralFill }
        // 单击选中、双击打开：读 clickCount，不让单击等着和双击消歧。
        button.onPress = { [weak self] in
            guard let self, let mac else { return }
            if NSApp.currentEvent?.clickCount == 2 { onOpen?(mac.id) } else { onSelect?(mac.id) }
        }
        button.setAccessibilityCustomActions([NSAccessibilityCustomAction(name: String(localized: "打开")) { [weak self] in
            guard let self, let mac else { return false }
            onOpen?(mac.id)
            return true
        }])
        let padding = ServerRowLayout.contentPadding
        let detail = UDDialogStack.row([subtitle, bolt, UDDialogStack.spacer()], spacing: 4)
        button.fill(with: UDDialogStack.row([avatar, UDDialogStack.group([name, detail], spacing: 2)], spacing: 12), insets: NSEdgeInsets(top: 0, left: padding, bottom: 0, right: padding))
        fill(with: button)
        caption.markAsHeading()
        for (label, bottom) in [(caption, CGFloat(6)), (note, 10)] {
            label.translatesAutoresizingMaskIntoConstraints = false
            addSubview(label)
            NSLayoutConstraint.activate([label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: padding), label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -bottom)])
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ row: RemoteMacsPage.Row) {
        mac = nil
        caption.isHidden = true
        note.isHidden = true
        button.isHidden = true
        switch row {
        case .note(let text):
            note.text = text
            note.isHidden = false
        case .header(let text):
            caption.text = text
            caption.isHidden = false
        case .mac(let mac, let isSelected):
            self.mac = mac
            button.isHidden = false
            button.isSelected = isSelected
            avatar.show("desktopcomputer", tint: RemoteMacsPane.iconTint(of: mac), dot: RemoteMacsPane.tint(of: mac))
            name.text = mac.name
            subtitle.text = RemoteMacsPane.rowSubtitle(of: mac)
            bolt.isHidden = !mac.isRDMAAvailable || mac.source == .nearby
            button.setAccessibilityLabel(mac.name)
            button.setAccessibilityValue(RemoteMacsPane.status(of: mac))
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let mac, let items = menuItems?(mac), !items.isEmpty else { return nil }
        let menu = NSMenu()
        menu.items = items
        return menu
    }
}

// MARK: - 详情

/// 选中那台 Mac 的详情：状态、路径与往返、配对时间，底部动作。
private final class RemoteMacDetailPage: SettingsSectionView {
    /// 变了就整页重建：换了一台、刚配上对、重新配对换了公钥。其余的就地刷新。
    struct Key: Equatable {
        let id: String
        let source: RemoteMacDirectory.Mac.Source
        let publicKey: Data?
        init(_ mac: RemoteMacDirectory.Mac) { (id, source, publicKey) = (mac.id, mac.source, mac.publicKey) }
    }

    @MainActor @Observable
    fileprivate final class State {
        /// 开着这台 Mac 窗口时的那条连接（目录里的 `clients` 不在观察跟踪里，见 `existingClient`）。
        var client: RemoteMacClient?
        var pairedAt: Date?
        /// 默认中继的名字。要读钥匙串，取一次。
        var relayServerName: String?
        var connected: RemoteMacClient? { client?.state == .connected ? client : nil }
    }

    let key: Key
    private let mac: RemoteMacDirectory.Mac
    private let directory: RemoteMacDirectory
    private let perform: (RemoteMacsPage.Action) -> Void
    private let state = State()
    private let independentInput: Preference<Bool>
    private var tracking: Task<Void, Never>?

    /// - Parameter current: 目录里此刻的这一台，名字、在线与否会变。
    init(mac: RemoteMacDirectory.Mac, directory: RemoteMacDirectory, sharing: RemoteFileSharingStore?, store: UserDefaults,
         current: @escaping () -> RemoteMacDirectory.Mac?, perform: @escaping (RemoteMacsPage.Action) -> Void) {
        key = Key(mac)
        self.mac = mac
        self.directory = directory
        self.perform = perform
        independentInput = Preference(DefaultsKey.remoteDesktopWindowIndependentInput, default: true, store: store)
        super.init()
        let now = { current() ?? mac }, state = state, isNearby = mac.source == .nearby

        // 在线与否由头像右下角的圆点表达；走哪条路看下面的「网络路径」，头部不再另写一行状态。
        let avatar = SymbolAvatarView(size: 28), name = UDLabel(style: FormParts.pageTitle, lines: 1, yieldsWidth: true)
        avatar.setAccessibilityElement(true)
        avatar.setAccessibilityRole(.image)
        let diagnose = UDIconButtonView(systemImage: "stethoscope", accessibilityName: String(localized: "网络诊断")) { perform(.diagnose) }
        diagnose.toolTip = String(localized: "网络诊断")
        var rows: [NSView] = [UDDialogStack.row([avatar, name] + (isNearby ? [] : [diagnose]), spacing: 10)]
        observe {
            let mac = now()
            avatar.show("desktopcomputer", tint: RemoteMacsPane.iconTint(of: mac), dot: RemoteMacsPane.tint(of: mac))
            avatar.setAccessibilityLabel(RemoteMacsPane.status(of: mac))
            name.text = mac.name
            name.toolTip = mac.name
        }

        if isNearby {
            rows.append(UDLabel(String(localized: "点「配对」后，在那台 Mac 上输入此处显示的 6 位数。"), style: .note, color: UDNSColor.text2, yieldsWidth: true))
        } else {
            let path = DetailMeta(String(localized: "网络路径")), roundTrip = DetailMeta(String(localized: "往返"), isMonospaced: true)
            let relay = DetailMeta(String(localized: "中继")), paired = DetailMeta(String(localized: "配对时间"))
            let note = SlotView()
            observe {
                path.show(Self.pathText(now(), state.connected))
                roundTrip.show(Self.roundTripText(state.connected))
                relay.show(mac.relay?.name ?? state.relayServerName ?? String(localized: "未设置"))
                paired.show(state.pairedAt.map { UTermFormat.date($0) } ?? "—")
            }
            // 填了自定义地址却走了别的路：说一声，不然用户以为直连生效了。
            observe(distinct: { state.connected?.routeNote }, apply: { note.show($0.map { UDSettingsNoteView(tone: .warning, text: $0) }) })
            rows += [DetailMeta.grid([path, roundTrip, relay, paired]), note]
            if mac.source == .paired {
                rows.append(UDDialogStack.row([UDButtonView(String(localized: "自定义直连地址"), style: .link, systemImage: "network") { perform(.address) }, UDDialogStack.spacer()]))
            }
            if let sharing { rows.append(RemoteSharedFoldersSection(mac: mac, store: sharing)) }
            if mac.source == .paired {
                let bridge = SlotView()
                observe(distinct: { now().endpoint != nil || state.connected?.path == .localNetwork }, apply: {
                    bridge.show($0 ? RemoteScreenBridgeSection(mac: mac) { state.connected } : nil)
                })
                rows.append(bridge)
            }
            let monitor = SlotView()
            observe(distinct: { now().isOnline || state.connected != nil }, apply: { monitor.show($0 ? RemoteSystemStatsSection(mac: mac, directory: directory) : nil) })
            rows.append(monitor)
        }

        // 窗口拉矮、共享的文件夹多时上面这段滚动，底下的按钮始终看得见。
        let actions = NSView()
        actions.fill(with: self.actions(isNearby: isNearby, canConnect: { now().canConnect }), insets: NSEdgeInsets(top: 0, left: 20, bottom: 16, right: 20))
        fill(with: UDDialogStack.group([ScrollColumn(UDDialogStack.group(rows, spacing: 22), insets: NSEdgeInsets(top: 22, left: 20, bottom: 16, right: 20)), actions], spacing: 0))

        // 连上 / 断开时列表里的「在线 · 公网」也该跟着变，不等中继下一拍。
        var last = state.client?.state
        observe({ state.client?.state }, apply: {
            guard $0 != last else { return }
            last = $0
            directory.refreshLiveStatusNow()
        })
    }

    deinit { tracking?.cancel() }

    /// 连接是开窗口时才建的、目录不通知：看着详情时每秒取一次。拿到之后它自己是 `@Observable`。
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        tracking?.cancel()
        guard window != nil else { return }
        if let deviceID = mac.deviceID { state.pairedAt = directory.identity.peer(id: deviceID)?.pairedAt }
        if mac.relay == nil { state.relayServerName = directory.relayServerName() }
        tracking = Task { [state, directory, id = mac.id] in
            while !Task.isCancelled {
                let current = directory.existingClient(macID: id)
                if current !== state.client { state.client = current }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// 连上了就是这条连接实际走的路；没连上时只知道目录看到的：局域网里在、中继上在，或都不在。
    private static func pathText(_ mac: RemoteMacDirectory.Mac, _ client: RemoteMacClient?) -> String {
        if let client, client.isRDMAActive {
            if let gbps = client.rdmaLinkGbps, gbps > 0 { return String(localized: "雷电 RDMA · \(gbps)G") }
            return String(localized: "雷电 RDMA")
        }
        return client?.path?.label ?? mac.reachabilityLabel(.path)
    }

    /// 没连上是「—」；连上了优先展示雷电 RDMA 微秒级实测往返，否则显示心跳往返。
    private static func roundTripText(_ client: RemoteMacClient?) -> String {
        guard let client else { return "—" }
        if client.isRDMAActive, let micros = client.rdmaRoundTripMicros, micros > 0 { return "\(micros) µs" }
        guard let millis = client.roundTripMillis else { return String(localized: "测量中…") }
        return "\(millis) ms"
    }

    private func actions(isNearby: Bool, canConnect: @escaping () -> Bool) -> NSView {
        let perform = perform
        func button(_ title: String, _ symbol: String, _ action: @escaping () -> Void) -> DetailButton { DetailButton(title, symbol: symbol, onPress: action) }
        if isNearby {
            let pair = DetailButton(String(localized: "配对…"), hint: "↵", fill: NSColor(UD.accent)) { perform(.terminal) }
            pair.keyEquivalent = "\r"
            return pair
        }
        let screen = DetailButton(String(localized: "屏幕控制"), symbol: "display", hint: "↵", fill: NSColor(UD.accent)) { perform(.screen) }
        screen.keyEquivalent = "\r"
        let open = [
            button(String(localized: "打开窗口"), "macwindow.on.rectangle") { [weak self] in self?.showWindowWall() }, button(String(localized: "打开终端"), "terminal") { perform(.terminal) },
            button(String(localized: "打开 Code"), CodeTabButton.icon) { perform(.code) }, button(String(localized: "浏览文件"), "folder") { perform(.files) },
        ]
        observe { for button in [screen] + open { button.isEnabled = canConnect() } }
        return UDDialogStack.group([screen, DetailButtonPair(Array(open[..<2])), DetailButtonPair(Array(open[2...]))], spacing: 8)
    }

    private func showWindowWall() {
        // 墙开着时占住连接：系统监控放手（窗口被盖住、换了选中）不能把它断掉。
        let client = directory.acquireClient(for: mac)
        var options: [RemoteWindowWallActions.Option] = []
        if client.state != .connected || client.supportsDesktopWindowInput {
            options.append(.init(title: String(localized: "独立键鼠"), detail: String(localized: "不移动 Mac 的指针"), isOn: { [independentInput] in independentInput.value }, set: { [independentInput] in
                independentInput.value = $0
                RemoteWindowProxyHub.shared.applyIndependentInputPreference($0)
            }))
        }
        RemoteWindowWallPanel.present(RemoteWindowWallModel(client: client), over: window,
                                      actions: .init(options: options, onPick: { [perform] in perform(.window($0)) }, onOpenScreen: { [perform] in perform(.screen) },
                                                     onDismiss: { [directory, id = mac.id] in directory.releaseClient(macID: id) }))
    }
}

/// 「配对其他 Mac」：不在本机 iCloud 账户里的 Mac 不自动出现在列表里，要配对都从这里走。两条路：
/// - 粘贴邀请链接（那台 Mac 的「设置 › 远程控制」里拷出来的）：先给人看是哪台 Mac、会不会带上中继，确认后配对；
/// - 同一局域网里打开了远程控制的其他 Mac（`RemoteMacDirectory.otherNearbyMacs`）：点「配对…」打开它的窗口，
///   在那台 Mac 上输入窗口里显示的 6 位数。打开链接带来的邀请（`initialText`）只确认那一张，不列这一段。
final class RemotePairingOtherMacSheet: SheetPage {
    private let directory: RemoteMacDirectory
    private let onDone: (RemoteMacDirectory.Mac?) -> Void
    private let field: UDTextFieldView
    private let hint = SlotView()
    private let failure = SlotView()
    private lazy var pairButton = defaultButton(String(localized: "配对")) { [weak self] in self?.pair() }

    init(directory: RemoteMacDirectory, initialText: String = "", onDone: @escaping (RemoteMacDirectory.Mac?) -> Void) {
        self.directory = directory
        self.onDone = onDone
        field = UDTextFieldView(placeholder: "uterm://pair?…", text: initialText)
        super.init(width: 440)
        let link = String(localized: "邀请链接")
        field.setAccessibilityLabel(link)
        field.onChange = { [weak self] _ in self?.textChanged() }
        var rows: [NSView] = [Self.title(String(localized: "配对其他 Mac")), UDDialogStack.group([RemoteMacsPage.caption(link), field, hint, failure], spacing: 8)]
        if initialText.isEmpty { rows.append(nearbySection()) }
        rows.append(Self.buttons([cancelButton { [weak self] in self?.finish(nil) }, pairButton]))
        setContent(rows)
        textChanged()
        guard initialText.isEmpty else { return }
        Task { [weak self] in
            guard let pasted = await Self.pastedInvitation(), let self, field.text.isEmpty else { return }
            field.text = pasted
            textChanged()
        }
    }

    private var invitation: RemotePairingInvitation? { RemotePairingInvitation(scanned: field.text) }

    private func textChanged() {
        pairButton.isEnabled = invitation != nil
        hint.show(invitation.map { UDSettingsNoteView(tone: .neutral, text: Self.summary($0)) }
            ?? (field.text.isEmpty ? UDLabel(String(localized: "在那台 Mac 上点「连接手机」并拷贝链接，粘贴到此处。"), style: .note, color: UDNSColor.text2, yieldsWidth: true)
                                   : UDSettingsNoteView(tone: .warning, text: String(localized: "这不是 uTerm 的邀请链接。"))))
    }

    private func finish(_ mac: RemoteMacDirectory.Mac?) {
        dismiss()
        onDone(mac)
    }

    /// 剪贴板里是邀请链接就预先填上。这一下不是用户操作：开着剪贴板隐私时直接读会弹权限框，
    /// 所以先用 `detectedPatterns` 看里面有没有链接（只看类型、不弹框），有才去读。macOS 15.4 之前没有剪贴板隐私，直接读。
    private static func pastedInvitation() async -> String? {
        if #available(macOS 15.4, *), NSPasteboard.general.accessBehavior != .alwaysAllow {
            guard let found = try? await NSPasteboard.general.detectedPatterns(for: [\.links, \.probableWebURL]),
                  !found.isEmpty else { return nil }
        }
        guard let pasted = NSPasteboard.general.string(forType: .string),
              RemotePairingInvitation(scanned: pasted) != nil else { return nil }
        return pasted
    }

    private func nearbySection() -> NSView {
        let note = UDLabel(style: .note, color: UDNSColor.text2, yieldsWidth: true)
        let table = ListTable<RemoteMacDirectory.Mac, NearbyRow>(rowHeight: 40, make: { [weak self] in
            let row = NearbyRow()
            row.onPair = { self?.finish($0) }
            return row
        }, configure: { $0.show($1) })
        let height = table.heightAnchor.constraint(equalToConstant: 0)
        height.isActive = true
        observe({ [directory] in directory.otherNearbyMacs }, apply: { macs in
            note.text = Self.nearbyNote(isEmpty: macs.isEmpty)
            table.isHidden = macs.isEmpty
            table.show(macs)
            height.constant = min(176, CGFloat(macs.count) * 40)
        })
        return UDDialogStack.group([RemoteMacsPage.caption(String(localized: "附近的其他 Mac")), note, table], spacing: 8)
    }

    private final class NearbyRow: NSView {
        var onPair: ((RemoteMacDirectory.Mac) -> Void)?
        private let name = UDLabel(style: .emphasis, lines: 1, yieldsWidth: true)
        private var mac: RemoteMacDirectory.Mac?

        init() {
            super.init(frame: .zero)
            let pair = UDButtonView(String(localized: "配对…"), style: .secondary, height: 26) { [weak self] in
                if let self, let mac { onPair?(mac) }
            }
            fill(with: UDDialogStack.row([SymbolTile("desktopcomputer", side: 26), name, pair], spacing: 10))
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        func show(_ mac: RemoteMacDirectory.Mac) {
            self.mac = mac
            name.text = mac.name
        }
    }

    /// 「附近的其他 Mac」下面那句说明（两端同一句话的 Mac 版）。
    static func nearbyNote(isEmpty: Bool) -> String {
        isEmpty
            ? String(localized: "未在局域网中发现其他开启远程控制的 Mac。")
            : String(localized: "点「配对…」后，在那台 Mac 上输入窗口中显示的 6 位数。")
    }

    private func pair() {
        guard let invitation else { return }
        guard invitation.macID != RemoteLocalDevice.id() else {
            failure.show(UDSettingsNoteView(tone: .warning, text: String(localized: "这是这台 Mac 自己的邀请。")))
            return
        }
        do {
            finish(try directory.pair(with: invitation))
        } catch {
            failure.show(UDSettingsNoteView(tone: .warning, text: String(localized: "保存到钥匙串失败：\(error.localizedDescription)")))
        }
    }

    static func summary(_ invitation: RemotePairingInvitation) -> String { invitation.summary }
}
