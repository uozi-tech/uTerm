import SwiftUI

/// 打开 `uterm://provider?v=1&u=…` 链接：先让用户看是哪台主机、经它走的画面与输入谁看得到，
/// 同意了才切到 Provider 标签，在它推出的管理页里开始添加（`MobileStore.openProviderLink`）。链接本身不触发任何请求。
/// 加好之后返回一步就是这个 Provider 的目标卡片。
struct ProviderLinkHandler: ViewModifier {
    let store: MobileStore
    @State private var pending: PendingLink?

    func body(content: Content) -> some View {
        content
            .onOpenURL { url in
                guard let endpoint = ProviderEndpoint.fromLink(url) else { return }
                pending = PendingLink(endpoint: endpoint)
            }
            .alert("添加 Provider「\(pending?.endpoint.host ?? "")」？", item: $pending) { link in
                Button {
                    pending = nil
                    store.openProviderLink(link.endpoint)
                } label: {
                    Text("添加", comment: "添加 Provider 的按钮")
                }
                Button("取消", role: .cancel) { pending = nil }
            } message: { _ in
                Text(ProviderCopy.trustNotice)
            }
    }

    private struct PendingLink: Identifiable {
        let id = UUID()
        let endpoint: ProviderEndpoint
    }
}
