import AppKit
import SwiftUI
import UDesignKit

/// 欢迎窗口里的「我的 Mac」：从这台 Mac 去控制别的 Mac。与「全部」「快捷命令」同构——左列表、右详情。
///
/// 左列配对过的（在上）与局域网里还没配对、登记在同一个 iCloud 账户里的（另起一组「附近的 Mac」），双击打开它的
/// 终端：送进终端窗口成为一种标签（`OpenWindowAction.openRemoteMac`，没配对的在它的占位标签里走配对）。不在这个账户里的 Mac 不自动列出来：列表头的「配对其他
/// Mac」面板里粘贴那台 Mac 设置里拷出的邀请链接，或从同一局域网里挑一台（`RemotePairingOtherMacSheet`）。
/// 右栏是选中那台的详情：在线状态与路径、打开终端 / 屏幕、网络诊断。「忘记」只在列表的右键菜单里。
struct RemoteMacsPane: View {
    @Environment(RemoteMacDirectory.self) private var directory
    @Environment(\.openWindow) private var openWindow
    @State private var pasting = false
    /// 「连接手机」面板（让手机接入这台 Mac）开着。
    @State private var connectingPhone = false
    /// 「我的设备」（设备组）面板开着。
    @State private var managingDevices = false
    /// 打开链接带来的邀请：预先填进粘贴框。
    @State private var linkText = ""
    @State private var forgetting: RemoteMacDirectory.Mac?
    @State private var editingAddress: RemoteMacDirectory.Mac?
    @State private var selectedID: String?
    /// 一进来先选中哪台（截图用例用）；nil = 第一台。
    var initialSelectionID: String?

    private var allMacs: [RemoteMacDirectory.Mac] { directory.macs + directory.nearbyMacs }

    private var selected: RemoteMacDirectory.Mac? {
        guard let selectedID else { return nil }
        return allMacs.first { $0.id == selectedID }
    }

    var body: some View {
        Group {
            if allMacs.isEmpty {
                RemoteMacsEmptyState { pasting = true }
            } else {
                HStack(spacing: 0) {
                    listColumn
                    if let selected {
                        RemoteMacDetailPanel(mac: selected,
                                             onOpenTerminal: { open(selected) },
                                             onEditAddress: { editingAddress = selected },
                                             onOpenScreen: { openScreen(selected) },
                                             onOpenWindow: { openRemoteWindow($0, on: selected) },
                                             onOpenFiles: { openWindow(value: RemoteMacFilesWindowID(macID: selected.id)) },
                                             onDiagnose: { openWindow(value: RemoteDiagnosticsWindowID(macID: selected.id)) })
                            .id(selected.id)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // 欢迎窗口整窗一块卡面色，主从两栏同底色、靠竖线分开（分区方案 v3.4）。
        .background(UD.panel)
        .onAppear { selectFirstIfNeeded() }
        .onChange(of: allMacs.map(\.id)) { _, _ in selectFirstIfNeeded() }
        // 列表在看时按间隔问中继谁在线；关掉窗口、切走这一栏就不再问。
        .task { await directory.keepLiveStatusFresh() }
        // 切回 uTerm 时马上问一次：在别的 App 里待着的这段时间，状态多半已经旧了。
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            directory.refreshLiveStatusNow()
        }
        .onAppear {
            if directory.isActivated { directory.startBrowsing() } else { directory.activate() }
            takePendingInvitation()
        }
        .onChange(of: directory.pendingInvitation) { _, _ in takePendingInvitation() }
        .sheet(isPresented: $connectingPhone) { RemoteConnectPhoneSheet() }
        .sheet(isPresented: $managingDevices) {
            RemoteManageSheet(title: String(localized: "我的设备")) { RemoteMyDevicesGroup() }
        }
        .sheet(item: $editingAddress) { mac in
            RemoteAddressEditor(mac: mac, directory: directory)
        }
        .sheet(isPresented: $pasting, onDismiss: { linkText = "" }) {
            RemotePairingOtherMacSheet(initialText: linkText) { mac in
                pasting = false
                if let mac {
                    // 从「附近的其他 Mac」挑的那台配上之前不在列表里：不改选中，只打开它的终端。
                    if allMacs.contains(where: { $0.id == mac.id }) { selectedID = mac.id }
                    openWindow.openRemoteMac(mac.id)
                }
            }
        }
        .alert("忘记「\(forgetting?.name ?? "")」？", item: $forgetting) { mac in
            Button("忘记", role: .destructive) { directory.forget(mac) }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("忘记后需重新配对才能连接。那台 Mac 上的终端不受影响。")
        }
    }

    private func takePendingInvitation() {
        guard let invitation = directory.pendingInvitation else { return }
        directory.pendingInvitation = nil
        linkText = invitation.url.absoluteString
        pasting = true
    }

    private func selectFirstIfNeeded() {
        if let selectedID, allMacs.contains(where: { $0.id == selectedID }) { return }
        selectedID = allMacs.first { $0.id == initialSelectionID }?.id ?? allMacs.first?.id
    }

    /// 打开这台 Mac 的终端：配对过的直接连，没配对的在占位标签里走配对。有自定义地址时不要求已发现在线。
    private func open(_ mac: RemoteMacDirectory.Mac) {
        guard mac.source == .nearby || mac.canConnect else { return }
        openWindow.openRemoteMac(mac.id)
    }

    /// 打开这台 Mac 的屏幕控制（列表双击与主按钮默认优先入口；未配对的附近 Mac 仍走配对）。
    private func openScreen(_ mac: RemoteMacDirectory.Mac) {
        if mac.source == .nearby {
            open(mac)
            return
        }
        guard mac.canConnect else { return }
        openWindow(value: RemoteDesktopWindowID(macID: mac.id))
    }

    /// 直接打开远端指定窗口：优先走融合模式独立 Dock / ⌘Tab 代理壳，回退内嵌单窗口。
    private func openRemoteWindow(_ window: RemoteDesktopWindowSummary, on mac: RemoteMacDirectory.Mac) {
        guard mac.canConnect else { return }
        let useDockProxy = UserDefaults.standard.object(forKey: DefaultsKey.remoteDesktopIndependentDockApp) as? Bool ?? true
        if useDockProxy {
            Task {
                let ok = await RemoteWindowProxyHub.shared.openProxy(
                    macID: mac.id,
                    windowID: window.id,
                    appNameHint: window.app,
                    appPIDHint: window.pid,
                    appBundleIDHint: window.bundleID,
                    windowTitleHint: window.title,
                    initialSizeHint: CGSize(width: window.width, height: window.height),
                    directory: directory,
                    onBringBack: { openWindow(value: $0) }
                )
                if !ok {
                    openWindow(value: RemoteDesktopWindowID(macID: mac.id, windowID: window.id))
                }
            }
        } else {
            openWindow(value: RemoteDesktopWindowID(macID: mac.id, windowID: window.id))
        }
    }

    // MARK: 左列表

    private var listColumn: some View {
        VStack(spacing: 0) {
            // 分区方案 v3：列表头并入卡顶，无底线（同快捷命令列表）。侧栏已经写着「我的 Mac」，
            // 列表头不再重复，直接是第一个分区「已配对」，邀请链接钮跟它同一行。
            HStack(spacing: 8) {
                sectionTitle("已配对")
                Spacer()
                // 列表头只放一个图标钮（同表单头的关闭钮），说明放悬停提示；空态里才是带字的大按钮。
                UDIconButton(systemImage: "person.2") { managingDevices = true }
                    .help(Text("我的设备"))
                    .accessibilityLabel(Text("我的设备"))
                UDIconButton(systemImage: "iphone") { connectingPhone = true }
                    .help(Text("连接手机"))
                    .accessibilityLabel(Text("连接手机"))
                UDIconButton(systemImage: "plus") { pasting = true }
                    .help(Text("配对其他 Mac"))
                    .accessibilityLabel(Text("配对其他 Mac"))
            }
            .padding(.leading, ServerRowLayout.contentPadding)
            .padding(.trailing, 16)
            .frame(height: 44)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if directory.macs.isEmpty {
                        Text("还没有配对的 Mac")
                            .font(.system(size: 12))
                            .foregroundStyle(UD.text3)
                            .padding(.horizontal, ServerRowLayout.contentPadding)
                            .padding(.vertical, 10)
                    } else {
                        ForEach(directory.macs) { row($0) }
                    }
                    if !directory.nearbyMacs.isEmpty {
                        sectionHeader("附近的 Mac").padding(.top, 10)
                        ForEach(directory.nearbyMacs) { row($0) }
                    }
                }
                .padding(.bottom, 12)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func sectionTitle(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(UD.text4)
            .tracking(0.3)
            .accessibilityAddTraits(.isHeader)
    }

    private func sectionHeader(_ title: LocalizedStringKey) -> some View {
        sectionTitle(title)
            .padding(.horizontal, ServerRowLayout.contentPadding)
            .padding(.top, 4)
            .padding(.bottom, 6)
    }

    private func row(_ mac: RemoteMacDirectory.Mac) -> some View {
        RemoteMacRow(mac: mac, isSelected: selectedID == mac.id,
                     onSelect: { selectedID = mac.id },
                     onOpen: {
                         selectedID = mac.id
                         openScreen(mac)
                     })
            .contextMenu { contextMenu(for: mac) }
    }

    @ViewBuilder
    private func contextMenu(for mac: RemoteMacDirectory.Mac) -> some View {
        if mac.source == .nearby {
            Button("配对…") { open(mac) }
        } else {
            if mac.source == .paired {
                Button("自定义直连地址") { editingAddress = mac }
            }
            Button("屏幕控制") { openScreen(mac) }.disabled(!mac.canConnect)
            Button("打开终端") { open(mac) }.disabled(!mac.canConnect)
            Button(CodeTabButton.title) { CodeWindowRouter.shared.showCode(.pairedMac(mac.id)) }.disabled(!mac.canConnect)
            Button("浏览文件") { openWindow(value: RemoteMacFilesWindowID(macID: mac.id)) }.disabled(!mac.canConnect)
            Button("网络诊断") { openWindow(value: RemoteDiagnosticsWindowID(macID: mac.id)) }
            Divider()
            Button("忘记这台 Mac…", role: .destructive) { forgetting = mac }
        }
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
    static func tint(of mac: RemoteMacDirectory.Mac) -> Color {
        if mac.source == .nearby { return UD.accent }
        return mac.isOnline ? UD.success : UD.text4
    }

    /// 图标的颜色：强调色（蓝）；不在线的灰掉，跟状态点一致。在线与否由状态点表达，图标不再跟着变绿。
    static func iconTint(of mac: RemoteMacDirectory.Mac) -> Color {
        mac.source == .nearby || mac.canConnect ? UD.accent : UD.text4
    }
}

// MARK: - 列表行

/// 一台 Mac：图标 + 名字 + 状态。选中 / 悬停与主机列表同样铺满整行的中性灰。
///
/// 单击选中、双击打开：只挂一个单击手势，在里面读 `NSApp.currentEvent?.clickCount`。
/// 不用 `onTapGesture(count: 2)`——它会让单击也等满系统双击间隔才响应。
/// Mac 的头像（列表行与详情头部）：与 `HostAvatar` 一致的圆角方块 + 右下角镂空在线圆点。
private struct RemoteMacAvatar: View {
    let mac: RemoteMacDirectory.Mac
    var size: CGFloat = HostAvatar.defaultSize

    var body: some View {
        let m = HostAvatarMetrics(size: size)
        let iconTint = RemoteMacsPane.iconTint(of: mac)
        Image(systemName: "desktopcomputer")
            .font(.system(size: size * 0.45, weight: .medium))
            .foregroundStyle(iconTint)
            .frame(width: size, height: size)
            .background(iconTint.opacity(0.14),
                        in: HostAvatarShape(cornerRadius: m.cornerRadius,
                                            cutoutDiameter: m.cutoutDiameter,
                                            cutoutOffset: m.cutoutOffset))
            .overlay(alignment: .bottomTrailing) {
                Circle()
                    .fill(RemoteMacsPane.tint(of: mac))
                    .frame(width: m.badge, height: m.badge)
                    .offset(x: m.badgeOffset, y: m.badgeOffset)
            }
    }
}

private struct RemoteMacRow: View {
    let mac: RemoteMacDirectory.Mac
    let isSelected: Bool
    let onSelect: () -> Void
    let onOpen: () -> Void

    @State private var hover = false

    var body: some View {
        HStack(spacing: 12) {
            RemoteMacAvatar(mac: mac).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(mac.name)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(UD.text)
                    .lineLimit(1)
                    .truncationMode(.tail)
                HStack(spacing: 4) {
                    Text(RemoteMacsPane.rowSubtitle(of: mac))
                        .font(.system(size: 12))
                        .foregroundStyle(UD.text3)
                        .lineLimit(1)
                    if mac.isRDMAAvailable, mac.source != .nearby {
                        Image(systemName: "bolt.horizontal.fill")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(UD.success)
                    }
                }
            }
            Spacer(minLength: 6)
        }
        .padding(ServerRowLayout.contentPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(rowBackground)
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .onTapGesture {
            onSelect()
            if (NSApp.currentEvent?.clickCount ?? 1) >= 2 { onOpen() }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { onSelect() }
        .accessibilityAction(named: Text("打开")) { onOpen() }
    }

    private var rowBackground: Color {
        if isSelected { return Color.primary.opacity(0.06) }
        if hover { return Color.primary.opacity(0.028) }
        return .clear
    }
}

// MARK: - 详情

/// 选中那台 Mac 的详情：状态、路径与往返、配对时间，底部动作。宽度与主机详情一致。
private struct RemoteMacDetailPanel: View {
    let mac: RemoteMacDirectory.Mac
    let onOpenTerminal: () -> Void
    let onEditAddress: () -> Void
    let onOpenScreen: () -> Void
    let onOpenWindow: (RemoteDesktopWindowSummary) -> Void
    let onOpenFiles: () -> Void
    let onDiagnose: () -> Void

    @Environment(RemoteMacDirectory.self) private var directory
    /// 共享文件夹的设置。预览、截图用例里没有注入时这一节不显示。
    @Environment(RemoteFileSharingStore.self) private var sharing: RemoteFileSharingStore?
    /// 开着这台 Mac 窗口时的那条连接（目录里的 `clients` 不在观察跟踪里，见 `existingClient`）。
    @State private var client: RemoteMacClient?
    @State private var pairedAt: Date?
    /// 默认中继的名字。要读钥匙串，在 `track()` 里取一次，不在 body 里读。
    @State private var relayServerName: String?
    /// 「打开窗口」弹层开关。
    @State private var pickingWindow = false

    private var isNearby: Bool { mac.source == .nearby }
    private var connectedClient: RemoteMacClient? { client?.state == .connected ? client : nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if isNearby {
                Text("点「配对」后，在那台 Mac 上输入此处显示的 6 位数。")
                    .font(.system(size: 12))
                    .foregroundStyle(UD.text3)
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 18)
            } else {
                metaGrid.padding(.top, 22)
                // 填了自定义地址却走了别的路：说一声，不然用户以为直连生效了。
                if let note = connectedClient?.routeNote {
                    SettingsInlineNote(tone: .warning, text: note).padding(.top, UD.Space.xl)
                }
                if mac.source == .paired {
                    UDButton(title: String(localized: "自定义直连地址"), style: .link,
                             systemImage: "network", action: onEditAddress)
                        .padding(.top, UD.Space.xl)
                }
                if let sharing {
                    RemoteSharedFoldersSection(mac: mac, store: sharing).padding(.top, 22)
                }
            }
            Spacer(minLength: 16)
            actions
        }
        .padding(EdgeInsets(top: 22, leading: 20, bottom: 16, trailing: 20))
        .frame(width: 320)
        .frame(maxHeight: .infinity)
        // 分区方案 v3.3：与左侧列表同为卡面色，靠 1pt 竖线分开（同主机详情）。
        .overlay(alignment: .leading) { Rectangle().fill(UD.border).frame(width: 1) }
        .task(id: mac.id) { await track() }
        // 连上 / 断开时列表里的「在线 · 公网」也该跟着变，不等中继下一拍。
        .onChange(of: client?.state) { _, _ in directory.refreshLiveStatusNow() }
    }

    /// 连接是开窗口时才建的、目录不通知：看着详情时每秒取一次。拿到之后它自己是 `@Observable`。
    private func track() async {
        if let deviceID = mac.deviceID { pairedAt = directory.identity.peer(id: deviceID)?.pairedAt }
        if mac.relay == nil { relayServerName = directory.relayServerName() }
        while !Task.isCancelled {
            let current = directory.existingClient(macID: mac.id)
            if current !== client { client = current }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    /// 在线与否由头像右下角的圆点表达（同主机详情）；走哪条路看下面的「网络路径」，头部不再另写一行状态。
    private var header: some View {
        HStack(spacing: 10) {
            RemoteMacAvatar(mac: mac, size: 28)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(RemoteMacsPane.status(of: mac))
            Text(mac.name)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(UD.text)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(mac.name)
            Spacer(minLength: 0)
        }
    }

    private var metaGrid: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 18) {
            GridRow {
                DetailMetaCell(label: String(localized: "网络路径"), value: pathText)
                DetailMetaCell(label: String(localized: "往返"), value: roundTripText, mono: true)
            }
            GridRow {
                DetailMetaCell(label: String(localized: "中继"), value: relayText)
                DetailMetaCell(label: String(localized: "配对时间"),
                               value: pairedAt.map { UTermFormat.date($0) } ?? "—", mono: pairedAt != nil)
            }
        }
    }

    /// 连上了就是这条连接实际走的路；没连上时只知道目录看到的：局域网里在、中继上在，或都不在。
    private var pathText: String {
        if let connectedClient, connectedClient.isRDMAActive {
            if let gbps = connectedClient.rdmaLinkGbps, gbps > 0 {
                return String(localized: "雷电 RDMA · \(gbps)G")
            }
            return String(localized: "雷电 RDMA")
        }
        return connectedClient?.path?.label ?? mac.reachabilityLabel(.path)
    }

    /// 没连上是「—」；连上了优先展示雷电 RDMA 微秒级实测往返，否则显示心跳往返。
    private var roundTripText: String {
        guard let connectedClient else { return "—" }
        if connectedClient.isRDMAActive, let micros = connectedClient.rdmaRoundTripMicros, micros > 0 {
            return "\(micros) µs"
        }
        guard let millis = connectedClient.roundTripMillis else { return String(localized: "测量中…") }
        return "\(millis) ms"
    }

    private var relayText: String {
        mac.relay?.name ?? relayServerName ?? String(localized: "未设置")
    }

    @ViewBuilder
    private var actions: some View {
        if isNearby {
            DetailActionButton(title: "配对…", shortcutHint: "↵", prominent: true, action: onOpenTerminal)
                .keyboardShortcut(.return, modifiers: [])
        } else {
            VStack(spacing: 8) {
                DetailActionButton(title: "屏幕控制", systemImage: "display", shortcutHint: "↵", prominent: true,
                                   action: onOpenScreen)
                    .keyboardShortcut(.return, modifiers: [])
                    .disabled(!mac.canConnect)
                HStack(spacing: 8) {
                    DetailActionButton(title: "打开窗口", systemImage: "macwindow.on.rectangle") {
                        pickingWindow = true
                    }
                    .disabled(!mac.canConnect)
                    .popover(isPresented: $pickingWindow, arrowEdge: .top) {
                        RemoteMacWindowPickerPopover(
                            mac: mac,
                            onPickWindow: { window in
                                pickingWindow = false
                                onOpenWindow(window)
                            },
                            onOpenScreen: {
                                pickingWindow = false
                                onOpenScreen()
                            }
                        )
                    }
                    DetailActionButton(title: "打开终端", systemImage: "terminal", action: onOpenTerminal)
                        .disabled(!mac.canConnect)
                }
                HStack(spacing: 8) {
                    DetailActionButton(title: "浏览文件", systemImage: "folder", action: onOpenFiles)
                        .disabled(!mac.canConnect)
                    Button(action: onDiagnose) {
                        Image(systemName: "stethoscope")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(UD.text2)
                            .frame(width: 38, height: 38)
                            .background { RoundedRectangle(cornerRadius: 9).fill(UD.fillSoft) }
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.udPlain)
                    .help(Text("网络诊断"))
                    .accessibilityLabel(Text("网络诊断"))
                }
            }
        }
    }
}

/// 详情面板「打开窗口」弹层：连接目标 Mac 并列出可独立投射的远端应用窗口，点选即以融合模式独立窗口弹出。
private struct RemoteMacWindowPickerPopover: View {
    let mac: RemoteMacDirectory.Mac
    let onPickWindow: (RemoteDesktopWindowSummary) -> Void
    let onOpenScreen: () -> Void

    @Environment(RemoteMacDirectory.self) private var directory
    @State private var windows: [RemoteDesktopWindowSummary] = []
    @State private var icons = RemoteDesktopWindowIcons()
    @State private var loading = true
    @State private var note: String?
    @State private var query = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text("打开窗口")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(UD.text)
                Spacer()
                UDIconButton(systemImage: "arrow.clockwise") {
                    Task { await reload() }
                }
                .disabled(loading)
                .help(Text("刷新"))
                .accessibilityLabel(Text("刷新"))
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 8)

            if RemoteDesktopWindowGrouping.needsSearch(windows) {
                UDSearchField(text: $query, placeholder: String(localized: "搜索 App 或窗口"), showsHotkeyChip: false)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 8)
            }

            Divider()

            let groups = RemoteDesktopWindowGrouping.groups(windows, matching: query)
            if loading, windows.isEmpty {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在读取窗口…")
                        .font(.system(size: 12))
                        .foregroundStyle(UD.text3)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 14)
            } else if !groups.isEmpty {
                let estimatedHeight = CGFloat(groups.count) * 28 + CGFloat(groups.reduce(0) { $0 + $1.windows.count }) * 32 + 12
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(groups.enumerated()), id: \.element.id) { index, group in
                            HStack(spacing: 6) {
                                RemoteDesktopWindowIconView(image: icons[group.app], side: 16)
                                Text(verbatim: group.app)
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(UD.text3)
                            }
                            .padding(.horizontal, 10)
                            .padding(.top, index == 0 ? 6 : 10)
                            .padding(.bottom, 2)

                            ForEach(group.windows, id: \.id) { window in
                                RemoteMacWindowPickerRow(window: window) {
                                    onPickWindow(window)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.bottom, 8)
                }
                .frame(height: min(320, max(80, estimatedHeight)))
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Text(note ?? String(localized: "没有可单独查看的窗口"))
                        .font(.system(size: 12))
                        .foregroundStyle(UD.text3)
                        .fixedSize(horizontal: false, vertical: true)
                    UDButton(title: String(localized: "整个屏幕"), style: .secondary, systemImage: "display", action: onOpenScreen)
                }
                .padding(12)
            }
        }
        .frame(width: 320)
        .background(UD.panel)
        .task(id: mac.id) { await reload() }
    }

    private func reload() async {
        loading = true
        note = nil
        defer { loading = false }
        let client = directory.acquireClient(for: mac)
        if client.state != .connected {
            await client.connect()
        }
        guard client.state == .connected else {
            note = String(localized: "无法连接到这台 Mac。")
            return
        }
        do {
            let list = try await client.desktopWindows()
            windows = list.windows
            note = list.message
            icons = RemoteDesktopWindowIcons(list)
        } catch {
            note = error.localizedDescription
        }
    }
}

private struct RemoteMacWindowPickerRow: View {
    let window: RemoteDesktopWindowSummary
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(verbatim: window.menuTitle)
                    .font(.system(size: 12.5))
                    .foregroundStyle(UD.text)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 6)
                Text(verbatim: window.sizeText)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(UD.text4)
                Image(systemName: "arrow.up.right.square")
                    .font(.system(size: 11))
                    .foregroundStyle(hover ? UD.accent : UD.text4)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background {
                RoundedRectangle(cornerRadius: 6)
                    .fill(hover ? Color.primary.opacity(0.06) : .clear)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.udPlain)
        .onHover { hover = $0 }
    }
}

// MARK: - 空态

/// 一台 Mac 都没有（没配对过、局域网里也没看到同一个 iCloud 账户里的）时的大空态。
struct RemoteMacsEmptyState: View {
    let onPaste: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Image(systemName: "desktopcomputer")
                .font(.system(size: 36, weight: .light))
                .foregroundStyle(UD.text4)
            Text("还没有配对的 Mac")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(UD.text)
                .padding(.top, 16)
            Text("配对后可打开另一台 Mac 的终端、屏幕与文件。配对是单向的。")
                .font(.system(size: 12.5))
                .foregroundStyle(UD.text3)
                .multilineTextAlignment(.center)
                .lineSpacing(3)
                .frame(maxWidth: 380)
                .padding(.top, 8)
            Text("同一局域网内登录同一 iCloud 账户的 Mac 会自动出现。")
                .font(.system(size: 12))
                .foregroundStyle(UD.text4)
                .multilineTextAlignment(.center)
                .lineSpacing(3)
                .frame(maxWidth: 380)
                .padding(.top, 10)
            UDButton(title: String(localized: "配对其他 Mac…"), style: .primary, systemImage: "plus", action: onPaste)
                .padding(.top, 22)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }
}

/// 「配对其他 Mac」：不在本机 iCloud 账户里的 Mac 不自动出现在列表里，要配对都从这里走。两条路：
/// - 粘贴邀请链接（那台 Mac 的「设置 › 远程控制」里拷出来的）：先给人看是哪台 Mac、会不会带上中继，确认后配对；
/// - 同一局域网里打开了远程控制的其他 Mac（`RemoteMacDirectory.otherNearbyMacs`）：点「配对…」打开它的窗口，
///   在那台 Mac 上输入窗口里显示的 6 位数。打开链接带来的邀请（`initialText`）只确认那一张，不列这一段。
struct RemotePairingOtherMacSheet: View {
    var initialText = ""
    let onDone: (RemoteMacDirectory.Mac?) -> Void

    @Environment(RemoteMacDirectory.self) private var directory
    @State private var text = ""
    @State private var failure: String?

    private var invitation: RemotePairingInvitation? { RemotePairingInvitation(scanned: text) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("配对其他 Mac").font(.system(size: 15, weight: .semibold)).foregroundStyle(UD.text)
            VStack(alignment: .leading, spacing: 8) {
                sectionTitle("邀请链接")
                UDTextField(placeholder: "uterm://pair?…", text: $text)
                if let invitation {
                    SettingsInlineNote(tone: .neutral, text: Self.summary(invitation))
                } else if !text.isEmpty {
                    SettingsInlineNote(tone: .warning, text: String(localized: "这不是 uTerm 的邀请链接。"))
                } else {
                    Text("在那台 Mac 上点「连接手机」并拷贝链接，粘贴到此处。")
                        .font(.system(size: 12))
                        .foregroundStyle(UD.text3)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let failure {
                    SettingsInlineNote(tone: .warning, text: failure)
                }
            }
            if initialText.isEmpty {
                nearbySection
            }
            HStack {
                Spacer()
                UDButton(title: String(localized: "取消"), style: .secondary) { onDone(nil) }
                    .keyboardShortcut(.cancelAction)
                UDButton(title: String(localized: "配对")) { pair() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(invitation == nil)
            }
        }
        .padding(20)
        .frame(width: 440)
        .background(UD.bg)
        .onAppear {
            if !initialText.isEmpty { text = initialText }
        }
        .task {
            guard initialText.isEmpty, let pasted = await Self.pastedInvitation(), text.isEmpty else { return }
            text = pasted
        }
    }

    /// 剪贴板里是邀请链接就预先填上。这一下不是用户操作：开着剪贴板隐私时直接读会弹权限框，
    /// 所以先用 `detectedPatterns` 看里面有没有链接（只看类型、不弹框），有才去读。
    private static func pastedInvitation() async -> String? {
        if NSPasteboard.general.accessBehavior != .alwaysAllow {
            guard let found = try? await NSPasteboard.general.detectedPatterns(for: [\.links, \.probableWebURL]),
                  !found.isEmpty else { return nil }
        }
        guard let pasted = NSPasteboard.general.string(forType: .string),
              RemotePairingInvitation(scanned: pasted) != nil else { return nil }
        return pasted
    }

    private var nearbySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("附近的其他 Mac")
            Text(Self.nearbyNote(isEmpty: directory.otherNearbyMacs.isEmpty))
                .font(.system(size: 12))
                .foregroundStyle(UD.text3)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
            if !directory.otherNearbyMacs.isEmpty {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(directory.otherNearbyMacs) { mac in
                            HStack(spacing: 10) {
                                SettingsListIcon.symbol("desktopcomputer", UD.accent)
                                Text(mac.name)
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(UD.text)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Spacer(minLength: 8)
                                UDButton(title: String(localized: "配对…"), style: .secondary) { onDone(mac) }
                            }
                            .padding(.vertical, 6)
                            .accessibilityElement(children: .contain)
                        }
                    }
                }
                .frame(maxHeight: 176)
            }
        }
        .padding(.top, 4)
    }

    private func sectionTitle(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(UD.text4)
            .tracking(0.3)
            .accessibilityAddTraits(.isHeader)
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
            failure = String(localized: "这是这台 Mac 自己的邀请。")
            return
        }
        do {
            onDone(try directory.pair(with: invitation))
        } catch {
            failure = String(localized: "保存到钥匙串失败：\(error.localizedDescription)")
        }
    }

    static func summary(_ invitation: RemotePairingInvitation) -> String { invitation.summary }
}
