import SwiftUI
import UIKit

/// 配对 Mac 的向导：先选方式（附近的 Mac、扫描二维码、粘贴链接），三条路在同一个确认页汇合。
///
/// 各页在同一个导航栏下切换，不往导航栈里推（sheet 里推系统导航栏会掉帧）。配上之后把那台 Mac 交给
/// `onOpen`，由主机页在向导收完后打开它的面板。
struct RemotePairingWizard: View {
    let directory: RemoteMacDirectory
    /// 向导收起后打开这台 Mac 的面板。
    let onOpen: (RemoteMacDirectory.Mac) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var step: RemotePairingWizardStep = .methods
    @State private var linkText = ""
    /// 链接页、方式页上的一行错误（链接无效、保存失败）。
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            page
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .background(M.canvas)
                .navigationTitle(step.title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        if step == .methods {
                            Button("取消") { dismiss() }.tint(M.text)
                        } else if step.canGoBack {
                            Button { problem = nil; step = .methods } label: {
                                Image(systemName: "chevron.backward")
                            }
                            .tint(M.text)
                            .accessibilityLabel(Text("返回"))
                        }
                    }
                }
        }
        .presentationDetents([.large])
        .presentationBackground(M.canvas)
        .onAppear {
            // 已经开过浏览的，进来就接着找，方式页上能直接看到附近有几台；没开过的等用户点「附近的 Mac」
            // 再开（那一下系统会问本地网络权限）。
            if directory.isActivated { directory.startBrowsing() }
        }
    }

    @ViewBuilder private var page: some View {
        switch step {
        case .methods: methods
        case .nearby: nearby
        case .scan:
            RemotePairingCameraPane(onScanned: { pair($0) }, onRelayConfig: { config in
                if directory.importRelayConfig(config) { dismiss() } else { fail(String(localized: "无法导入中继")) }
            })
        case .link: link
        case .connect(let id):
            RemotePairingConnectPane(directory: directory, macID: id,
                                     onOpen: { mac in dismiss(); onOpen(mac) },
                                     onDone: { dismiss() })
        }
    }

    // MARK: - 选择方式

    private var methods: some View {
        ScrollView {
            VStack(spacing: 12) {
                MInsetGroup(footer: problem) {
                    MInsetRow(icon: "wifi", label: String(localized: "附近的 Mac"), sub: String(localized: "同一局域网"), subMono: false,
                              value: nearbyCount > 0 ? String(localized: "\(nearbyCount) 台") : nil, chevron: true, last: false) {
                        if !directory.isActivated { directory.activate() }
                        problem = nil
                        step = .nearby
                    }
                    MInsetRow(icon: "qr", label: String(localized: "扫描二维码"), sub: String(localized: "在 Mac 的 uTerm 中点「连接手机」"), subMono: false,
                              chevron: true, last: false) {
                        problem = nil
                        step = .scan
                    }
                    MInsetRow(icon: "link", label: String(localized: "粘贴链接"), sub: "uterm://pair…",
                              chevron: true, last: true) {
                        pasteLink()
                    }
                }
            }
            .padding(16)
        }
    }

    private var nearbyCount: Int { directory.nearbyMacs.count + directory.otherNearbyMacs.count }

    // MARK: - 附近的 Mac

    private var nearby: some View {
        let macs = directory.nearbyMacs + directory.otherNearbyMacs
        return ScrollView {
            VStack(spacing: 12) {
                if macs.isEmpty {
                    MInsetGroup {
                        MInsetRow(icon: "mac", iconColor: M.text3, label: String(localized: "未发现 Mac"),
                                  sub: String(localized: "Mac 需在同一局域网并已开启远程控制"), subMono: false, wraps: true, last: false)
                        MInsetRow(icon: "qr", label: String(localized: "扫描二维码"), chevron: true, last: true) { step = .scan }
                    }
                } else {
                    MInsetGroup {
                        ForEach(macs) { mac in
                            MInsetRow(icon: "mac", label: mac.name,
                                      value: String(localized: "配对", comment: "行尾动作：与这台 Mac 配对"),
                                      chevron: true, last: mac.id == macs.last?.id) {
                                step = .connect(mac.id)
                            }
                        }
                    }
                }
            }
            .padding(16)
        }
        // 这一页开着时隔一会儿重读名册和中继：刚同步到的自家 Mac、刚上线的 Mac 会出现在这里。
        .task { await directory.keepLiveStatusFresh() }
    }

    // MARK: - 粘贴链接

    private var link: some View {
        ScrollView {
            VStack(spacing: 12) {
                MInsetGroup(footer: problem) {
                    TextField(String(localized: "配对链接"), text: $linkText, axis: .vertical)
                        .font(M.mono(13))
                        .foregroundStyle(M.text)
                        .lineLimit(2...5)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .padding(.horizontal, 14).padding(.vertical, 12)
                }
                MBtn(title: String(localized: "配对", comment: "按钮：用填入的链接与 Mac 配对"), kind: .primary, full: true,
                     disabled: linkText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
                    submitLink(linkText)
                }
            }
            .padding(16)
        }
    }

    /// 点「粘贴链接」：剪贴板里就是配对链接时直接配对，否则进链接页让用户自己填。
    private func pasteLink() {
        problem = nil
        if let text = UIPasteboard.general.string, let invitation = RemotePairingWizardLink.invitation(in: text) {
            pair(invitation)
        } else {
            step = .link
        }
    }

    private func submitLink(_ text: String) {
        guard let invitation = RemotePairingWizardLink.invitation(in: text) else {
            problem = String(localized: "配对链接无效")
            return
        }
        pair(invitation)
    }

    // MARK: - 用邀请配对

    private func pair(_ invitation: RemotePairingInvitation) {
        guard let mac = try? directory.pair(with: invitation) else {
            fail(String(localized: "无法配对。保存到钥匙串失败。"))
            return
        }
        problem = nil
        step = .connect(mac.id)
    }

    private func fail(_ message: String) {
        problem = message
        if step == .scan { step = .methods }
    }
}

/// 向导走到哪一页。
nonisolated enum RemotePairingWizardStep: Equatable {
    case methods, nearby, scan, link
    /// 与这台 Mac（`RemoteMacDirectory.Mac.id`）建立连接、核对验证码、给出结果。
    case connect(String)

    /// 连接页不给返回：配对已经记下或正在进行，只能「完成」或「重试」。
    var canGoBack: Bool {
        switch self {
        case .nearby, .scan, .link: true
        case .methods, .connect: false
        }
    }
}

extension RemotePairingWizardStep {
    @MainActor var title: Text {
        switch self {
        case .methods, .connect: Text("配对 Mac")
        case .nearby: Text("附近的 Mac")
        case .scan: Text("扫描二维码")
        case .link: Text("粘贴链接")
        }
    }
}

/// 从一段粘贴来的文字里取配对邀请：整段就是链接，或者链接夹在别的文字里（聊天里转发时常带一句话）。
nonisolated enum RemotePairingWizardLink {
    static func invitation(in text: String) -> RemotePairingInvitation? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let invitation = RemotePairingInvitation(scanned: trimmed) { return invitation }
        for word in trimmed.split(whereSeparator: \.isWhitespace) {
            if let invitation = RemotePairingInvitation(scanned: String(word)) { return invitation }
        }
        return nil
    }
}

/// 向导的最后一页：等那台 Mac 上线、连接、（没带邀请时）显示验证码，然后给出结果。
struct RemotePairingConnectPane: View {
    let directory: RemoteMacDirectory
    let macID: String
    let onOpen: (RemoteMacDirectory.Mac) -> Void
    let onDone: () -> Void

    /// 等 Mac 上线等够了：改成「当前离线」，不一直转圈。
    @State private var waitedOut = false
    /// 点「重试」加一，重新开始等和连。
    @State private var attempt = 0

    /// 凭邀请配上之后，等 Mac 出现在局域网或中继上的时间。
    static let onlineWait: Duration = .seconds(10)

    private var mac: RemoteMacDirectory.Mac? {
        directory.macs.first { $0.id == macID }
            ?? directory.nearbyMacs.first { $0.id == macID }
            ?? directory.otherNearbyMacs.first { $0.id == macID }
    }

    var body: some View {
        VStack(spacing: 0) {
            if let mac, mac.isOnline {
                Connecting(client: directory.client(for: mac), attempt: attempt,
                           onOpen: { onOpen(self.mac ?? mac) }, onDone: onDone, onRetry: retry)
            } else if waitedOut {
                RemotePairingResult(symbol: "moon.zzz", tint: M.text3,
                                    title: String(localized: "已配对。Mac 当前离线"),
                                    detail: mac?.name,
                                    primary: (String(localized: "重试"), retry),
                                    secondary: (String(localized: "完成"), onDone))
            } else {
                RemotePairingProgress(title: String(localized: "正在查找 Mac…"), detail: mac?.name)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: attempt) {
            waitedOut = false
            try? await Task.sleep(for: Self.onlineWait)
            if !Task.isCancelled { waitedOut = true }
        }
        .task { await directory.keepLiveStatusFresh() }
    }

    private func retry() { attempt += 1 }

    /// Mac 在线之后的部分：读客户端的状态。
    private struct Connecting: View {
        let client: RemoteMacClient
        let attempt: Int
        let onOpen: () -> Void
        let onDone: () -> Void
        let onRetry: () -> Void

        var body: some View {
            Group {
                switch client.state {
                case .idle, .connecting:
                    RemotePairingProgress(title: client.connectProgress?.title ?? String(localized: "正在连接…"),
                                          detail: client.macName)
                case .failed where client.isAutoRetrying:
                    RemotePairingProgress(title: client.connectProgress?.title ?? String(localized: "正在连接…"),
                                          detail: client.macName)
                case .awaitingApproval(let code):
                    VStack(spacing: 14) {
                        Text(verbatim: client.macName).font(M.sans(18, weight: .bold)).foregroundStyle(M.text)
                            .multilineTextAlignment(.center)
                        Text(RemotePairingCode.grouped(code))
                            .font(.system(size: 40, weight: .semibold, design: .monospaced))
                            .foregroundStyle(M.text)
                        Text("在 Mac 上输入此验证码").font(M.sans(13)).foregroundStyle(M.text3)
                        ProgressView().padding(.top, 4)
                    }
                    .padding(24)
                case .failed(let message):
                    RemotePairingResult(symbol: "exclamationmark.triangle", tint: M.danger,
                                        title: String(localized: "配对失败"), detail: message,
                                        primary: (String(localized: "重试"), onRetry),
                                        secondary: (String(localized: "完成"), onDone))
                case .connected:
                    RemotePairingResult(symbol: "checkmark.circle.fill", tint: M.success,
                                        title: String(localized: "已配对"), detail: client.macName,
                                        primary: (String(localized: "打开这台 Mac"), onOpen),
                                        secondary: (String(localized: "完成"), onDone))
                }
            }
            .task(id: attempt) { await client.connectInteractively() }
        }
    }
}

private struct RemotePairingProgress: View {
    let title: String
    let detail: String?

    var body: some View {
        VStack(spacing: 10) {
            ProgressView()
            Text(verbatim: title).font(M.sans(15)).foregroundStyle(M.text2)
            if let detail {
                Text(verbatim: detail).font(M.sans(13)).foregroundStyle(M.text3)
            }
        }
        .multilineTextAlignment(.center)
        .padding(24)
    }
}

/// 结果页：图标、一句结论、可选的一行细节，下面一主一次两个按钮。
private struct RemotePairingResult: View {
    let symbol: String
    let tint: Color
    let title: String
    let detail: String?
    let primary: (String, () -> Void)
    let secondary: (String, () -> Void)

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 44)).foregroundStyle(tint)
                .accessibilityHidden(true)
            Text(verbatim: title).font(M.sans(18, weight: .bold)).foregroundStyle(M.text)
            if let detail {
                Text(verbatim: detail).font(M.sans(13)).foregroundStyle(M.text3)
            }
            VStack(spacing: 10) {
                MBtn(title: primary.0, kind: .primary, full: true, action: primary.1)
                MBtn(title: secondary.0, kind: .secondary, full: true, action: secondary.1)
            }
            .padding(.top, 12)
        }
        .multilineTextAlignment(.center)
        .padding(24)
        .frame(maxWidth: 420)
    }
}
