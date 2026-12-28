import SwiftUI
import UDesignKit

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

    private var fieldError: String? {
        if !valid { return String(localized: "请检查域名、IP 地址或端口（1–65535）。") }
        return failed ? String(localized: "保存到钥匙串失败。") : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: UD.Space.xxl) {
            ScrollView {
                VStack(alignment: .leading, spacing: UD.Space.xxl) {
                    header
                    fields
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            MAdaptiveStack { actions }
        }
        .padding(UD.Space.xxxl)
        .udSheetSurface()
        .presentationBackground(UD.overlay)
        .presentationDetents([.height(300), .large])
        .presentationDragIndicator(.visible)
    }

    private var header: some View {
        HStack(spacing: UD.Space.md) {
            UDSettingsListIcon.symbol("desktopcomputer", UD.accentInk)
            VStack(alignment: .leading, spacing: UD.Space.xxs) {
                Text("自定义直连地址")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Text(mac.name)
                    .font(.subheadline)
                    .foregroundStyle(UD.text2)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }

    private var fields: some View {
        VStack(alignment: .leading, spacing: UD.Space.sm) {
            MInput(text: $input, placeholder: "macmini.sgponte", mono: true, keyboard: .URL)
                .accessibilityLabel(Text("自定义直连地址"))
                .submitLabel(.done)
                .onSubmit(save)
            if let fieldError {
                Text(fieldError).font(.footnote).foregroundStyle(UD.danger)
            }
            Text("域名或 IP，默认端口 \(String(RemoteConstants.customPort))。留空则移除。")
                .font(.footnote)
                .foregroundStyle(UD.text2)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .onAppear {
            if let id = mac.deviceID { input = directory.pairedPeer(id: id)?.customAddress ?? "" }
        }
        .onChange(of: input) { _, _ in failed = false }
    }

    @ViewBuilder private var actions: some View {
        let height: CGFloat = 44
        let full = true
        UDButton(title: String(localized: "取消"), style: .secondary, height: height, fillsWidth: full) { dismiss() }
            .keyboardShortcut(.cancelAction)
        UDButton(title: String(localized: "保存"), height: height, fillsWidth: full, action: save)
            .keyboardShortcut(.defaultAction)
            .disabled(!valid)
    }

    private func save() {
        guard valid else { return }
        do {
            try directory.setCustomAddress(input, for: mac)
            dismiss()
        } catch { failed = true }
    }
}
