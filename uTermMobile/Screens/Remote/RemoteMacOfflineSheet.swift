import SwiftUI

/// 点一台不在线的 Mac：说明原因和先查什么，给出重试、网络诊断、自定义直连地址。Mac 一上线就自己收起、打开它的面板。
///
/// 以前点离线的 Mac 直接弹地址编辑器，用户看不出为什么连不上（2026-12 用户反馈）。
struct RemoteMacOfflineSheet: View {
    let macID: String
    let directory: RemoteMacDirectory
    /// Mac 上线了：收起这一页，打开它的面板。
    let onOnline: (RemoteMacDirectory.Mac) -> Void
    let onDiagnose: (RemoteMacDirectory.Mac) -> Void
    let onEditAddress: (RemoteMacDirectory.Mac) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var checking = false

    private var mac: RemoteMacDirectory.Mac? { directory.mac(id: macID) }
    private var hasRelay: Bool { mac?.relay != nil || directory.relayServerName() != nil }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 12) {
                    MInsetGroup(footer: RemoteMacOfflineCopy.checklist(hasRelay: hasRelay)) {
                        MInsetRow(icon: "mac", iconColor: M.text3, label: RemoteMacOfflineCopy.title,
                                  sub: RemoteMacOfflineCopy.reason(hasRelay: hasRelay), subMono: false, wraps: true, last: true)
                    }
                    MInsetGroup {
                        MInsetRow(icon: "refresh", label: checking ? String(localized: "正在查找 Mac…") : String(localized: "重试"),
                                  chevron: false, last: false) { retry() }
                        if hasRelay, let mac {
                            MInsetRow(icon: "diag", label: String(localized: "网络诊断"), chevron: true, last: false) {
                                dismiss(); onDiagnose(mac)
                            }
                        }
                        if let mac, mac.source == .paired {
                            MInsetRow(icon: "network", label: String(localized: "自定义直连地址"), chevron: true, last: true) {
                                dismiss(); onEditAddress(mac)
                            }
                        }
                    }
                }
                .padding(16)
            }
            .background(M.canvas)
            .navigationTitle(mac?.name ?? "")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationBackground(M.canvas)
        .task { await directory.keepLiveStatusFresh() }
        .onChange(of: mac?.canConnect ?? false) { _, online in
            guard online, let mac else { return }
            dismiss()
            onOnline(mac)
        }
    }

    private func retry() {
        guard !checking else { return }
        checking = true
        directory.startBrowsing()
        directory.refreshLiveStatusNow()
        Task {
            try? await Task.sleep(for: .seconds(3))
            checking = false
        }
    }
}
