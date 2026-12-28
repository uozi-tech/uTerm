import AppKit
import UDesignKit

/// 「我的 Mac」里逐台设置的自定义直连地址，仅保存在这台主控设备上。iOS 的同一张是 `RemoteAddressEditor`。
final class RemoteAddressSheet: SheetPage {
    private let mac: RemoteMacDirectory.Mac
    private let directory: RemoteMacDirectory
    private let field: UDTextFieldView

    init(mac: RemoteMacDirectory.Mac, directory: RemoteMacDirectory) {
        self.mac = mac
        self.directory = directory
        field = UDTextFieldView(placeholder: "macmini.sgponte", text: mac.deviceID.flatMap { directory.pairedPeer(id: $0)?.customAddress } ?? "", monospaced: true)
        super.init(width: 440)
        let title = String(localized: "自定义直连地址")
        field.setAccessibilityLabel(title)
        let header = UDDialogStack.row([SymbolTile("desktopcomputer", side: 32), UDDialogStack.group([
            Self.title(title), UDLabel(mac.name, style: .note, color: UDNSColor.text2, lines: 1, truncation: .byTruncatingMiddle, yieldsWidth: true),
        ], spacing: 2)], spacing: 10)
        let hint = UDLabel(String(localized: "域名或 IP，默认端口 \(String(RemoteConstants.customPort))。留空则移除。"), style: .note, color: UDNSColor.text2, yieldsWidth: true)
        let save = defaultButton(String(localized: "保存")) { [weak self] in self?.save() }
        field.onChange = { [weak self, weak save] _ in
            guard let self else { return }
            save?.isEnabled = isValid
            field.errorMessage = isValid ? nil : String(localized: "请检查域名、IP 地址或端口（1–65535）。")
        }
        setContent([header, UDDialogStack.group([field, hint], spacing: 8), Self.buttons([cancelButton(), save])], spacing: 18)
    }

    private var isValid: Bool {
        let address = field.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return address.isEmpty || RemoteMacDirectory.customEndpoint(address) != nil
    }

    private func save() {
        guard isValid else { return }
        do {
            try directory.setCustomAddress(field.text, for: mac)
            dismiss()
        } catch {
            field.errorMessage = String(localized: "保存到钥匙串失败。")
        }
    }
}
