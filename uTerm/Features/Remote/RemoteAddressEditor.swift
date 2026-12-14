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
        #if os(macOS)
        VStack(alignment: .leading, spacing: UD.Space.xxl) {
            header
            fields
            HStack(spacing: UD.Space.sm) {
                Spacer()
                actions
            }
        }
        .padding(20)
        .frame(width: 440)
        .udSheetSurface()
        #else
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
        #endif
    }

    private var header: some View {
        HStack(spacing: UD.Space.md) {
            UDSettingsListIcon.symbol("desktopcomputer", UD.accent)
            VStack(alignment: .leading, spacing: UD.Space.xxs) {
                Text("自定义直连地址")
                    #if os(macOS)
                    .font(UD.font(15, weight: .semibold))
                    #else
                    .font(.headline)
                    #endif
                    .accessibilityAddTraits(.isHeader)
                Text(mac.name)
                    #if os(macOS)
                    .font(UD.control)
                    #else
                    .font(.subheadline)
                    #endif
                    .foregroundStyle(UD.text2)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }

    private var fields: some View {
        VStack(alignment: .leading, spacing: UD.Space.sm) {
            #if os(macOS)
            UDTextField(placeholder: "macmini.sgponte", text: $input, errorMessage: fieldError,
                        autoFocus: true, monospaced: true)
                .accessibilityLabel(Text("自定义直连地址"))
            #else
            MInput(text: $input, placeholder: "macmini.sgponte", mono: true, keyboard: .URL)
                .accessibilityLabel(Text("自定义直连地址"))
                .submitLabel(.done)
                .onSubmit(save)
            if let fieldError {
                Text(fieldError).font(.footnote).foregroundStyle(UD.danger)
            }
            #endif
            Text("输入域名或 IP，默认端口为 \(String(RemoteConstants.customPort))。请先在目标 Mac 的「远程控制」中允许本设备自定义直连。留空可移除地址。")
                #if os(macOS)
                .font(UD.font(12))
                #else
                .font(.footnote)
                #endif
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
        #if os(macOS)
        let height: CGFloat = 32
        let full = false
        #else
        let height: CGFloat = 44
        let full = true
        #endif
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
