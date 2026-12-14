import SwiftUI

/// 打开 `uterm://provider?v=1&u=…` 链接：先让用户看是哪台主机、经它走的画面与输入谁看得到，
/// 同意了才在弹出的 Provider 设置页里开始添加。链接本身不触发任何请求。
///
/// 设置页的导航栈由设置标签自己持有（iPad 上还在分栏里），从根上推进去要改它的路由，所以这里用单子盖一份设置页。
struct ProviderLinkHandler: ViewModifier {
    @State private var pending: PendingLink?
    @State private var adding: PendingLink?

    func body(content: Content) -> some View {
        content
            .onOpenURL { url in
                guard let endpoint = ProviderEndpoint.fromLink(url) else { return }
                pending = PendingLink(endpoint: endpoint)
            }
            .alert("添加 Provider「\(pending?.endpoint.host ?? "")」？", item: $pending) { link in
                Button {
                    pending = nil
                    adding = link
                } label: {
                    Text("添加", comment: "添加 Provider 的按钮")
                }
                Button("取消", role: .cancel) { pending = nil }
            } message: { _ in
                Text(ProviderCopy.trustNotice)
            }
            .sheet(item: $adding) { link in
                NavigationStack {
                    ProviderSettingsScreen(initialEndpoint: link.endpoint)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("完成") { adding = nil }
                            }
                        }
                }
            }
    }

    private struct PendingLink: Identifiable {
        let id = UUID()
        let endpoint: ProviderEndpoint
    }
}
