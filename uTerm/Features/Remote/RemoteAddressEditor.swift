import SwiftUI

/// 「我的 Mac」里逐台设置，仅保存在这台主控设备上。
struct RemoteAddressEditor: View {
    let mac: RemoteMacDirectory.Mac
    let directory: RemoteMacDirectory
    @Environment(\.dismiss) private var dismiss
    @State private var input = ""
    @State private var failed = false

    private var valid: Bool {
        let address = input.trimmingCharacters(in: .whitespacesAndNewlines)
        return address.isEmpty || RemoteMacDirectory.customEndpoint(address) != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("自定义直连地址").font(.headline)
            Text(mac.name).lineLimit(1)
            TextField(text: $input) { Text(verbatim: "macmini.sgponte:42863") }
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
                #endif
            Text("输入域名或 IP，默认端口为 \(String(RemoteConstants.customPort))。请先在目标 Mac 的「远程控制」中允许本设备自定义直连。留空可移除地址。")
                .font(.callout)
                .foregroundStyle(valid ? Color.secondary : Color.red)
                .fixedSize(horizontal: false, vertical: true)
            if failed { Text("保存到钥匙串失败。").foregroundStyle(.red) }
            HStack {
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("保存") {
                    do {
                        try directory.setCustomAddress(input, for: mac)
                        dismiss()
                    } catch { failed = true }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!valid)
            }
        }
        .padding(24)
        #if os(macOS)
        .frame(width: 390)
        #else
        .presentationDetents([.medium, .large])
        #endif
        .onAppear {
            if let id = mac.deviceID { input = directory.pairedPeer(id: id)?.customAddress ?? "" }
        }
    }
}
