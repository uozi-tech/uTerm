import AppKit
import SwiftUI
import UDesignKit
import USSHKit

/// 单把密钥的详情（设计稿 `keys.jsx` 的 `KeyDetail`）：头部（头像 + 可重命名
/// 名称 + 算法/创建时间）、指纹、公钥、元信息三格、使用此密钥的主机、危险区删除。
final class KeyDetailPage: SettingsSectionView {
    private let key: SSHKey
    private let profiles: ModelQuery<ServerProfile>
    private let onRename: (String) -> Void

    init(key: SSHKey, profiles: ModelQuery<ServerProfile>, onRename: @escaping (String) -> Void, onDelete: @escaping () -> Void) {
        self.key = key
        self.profiles = profiles
        self.onRename = onRename
        super.init()
        fill(with: FormParts.page([header(), fingerprintBlock(), publicKeyBlock(), metaGrid(), usageBlock(), dangerZone(onDelete)]))
    }

    /// 用这把密钥的主机，按名称排好。
    private var users: [ServerProfile] {
        SSHKeyLibrary.users(of: key, in: profiles.items).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    // MARK: - 头部

    private func header() -> NSView {
        let name = UDLabel(style: FormParts.pageTitle, lines: 1, yieldsWidth: true)
        observe { [key, imports = profiles.imports] in
            _ = imports.revision(of: SSHKey.self)
            name.text = key.name
        }
        let field = UDTextFieldView(placeholder: String(localized: "名称")).pinned(width: 260)
        field.isHidden = true
        let rename = UDButtonView(String(localized: "重命名"), style: .secondary)
        let finish = { [weak self] in
            let trimmed = field.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { self?.onRename(trimmed) }
            field.isHidden = true
            name.isHidden = false
            rename.title = String(localized: "重命名")
        }
        rename.onPress = { [key] in
            guard field.isHidden else { return finish() }
            field.text = key.name
            field.isHidden = false
            name.isHidden = true
            rename.title = String(localized: "完成", comment: "结束重命名")
            field.focus()
        }
        field.onSubmit = finish
        let avatar = SymbolTile("key.fill", side: 32)
        avatar.tint = key.type.tint
        let row = UDDialogStack.row([avatar, UDDialogStack.group([
            UDDialogStack.row([name, field, UDDialogStack.spacer()], spacing: 0),
            UDLabel(metaLine, style: .code, color: UDNSColor.text3, lines: 1, yieldsWidth: true),
        ], spacing: 4), rename], spacing: 14)
        row.alignment = .top
        return row
    }

    private var metaLine: String {
        let algo: String = switch key.type {
        case .ed25519: "ed25519 · 256 bit"
        case .rsa: "rsa · \(key.bits) bit"
        case .ecdsaP256: "ecdsa p256 · 256 bit"
        case .ecdsaP384: "ecdsa p384 · 384 bit"
        case .ecdsaP521: "ecdsa p521 · 521 bit"
        }
        return String(localized: "\(algo) · 创建于 \(UFormat.dateTime(key.createdAt))",
                      comment: "密钥详情：算法与位数 · 创建时间")
    }

    // MARK: - 指纹与公钥

    private func fingerprintBlock() -> NSView {
        let value = UDLabel(key.fingerprint.isEmpty ? "—" : key.fingerprint, style: .code, color: UDNSColor.text2, lines: 1,
                            truncation: .byTruncatingMiddle, yieldsWidth: true)
        value.isSelectable = true
        if !key.fingerprint.isEmpty { value.toolTip = key.fingerprint }
        let copy = UDButtonView.copy(style: .ghost) { [key] in key.fingerprint }
        return block(String(localized: "指纹", comment: "SSH 密钥指纹"),
                     BorderedBox(UDDialogStack.row([value, copy], spacing: 10), insets: NSEdgeInsets(top: 4, left: 12, bottom: 4, right: 6)))
    }

    private func publicKeyBlock() -> NSView {
        let value = UDLabel(key.publicKey.isEmpty ? "—" : key.publicKey, style: .code, color: UDNSColor.text2, yieldsWidth: true)
        value.isSelectable = true
        value.lineBreakMode = .byCharWrapping
        return block(String(localized: "公钥"), BorderedBox(value, insets: NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)),
                     trailing: .copy(title: String(localized: "拷贝公钥")) { [key] in key.publicKey })
    }

    private func block(_ title: String, _ content: NSView, trailing: UDButtonView? = nil) -> NSView {
        let label = UDLabel(title.uppercased(), style: FormParts.sectionTitle, color: UDNSColor.text3, lines: 1, yieldsWidth: true)
        label.markAsHeading()
        return UDDialogStack.group([UDDialogStack.row([label] + (trailing.map { [$0] } ?? [])), content], spacing: 6)
    }

    // MARK: - 元信息

    private func metaGrid() -> NSView {
        let cells = [
            cell(String(localized: "注释", comment: "SSH 密钥的注释字段"), key.comment.isEmpty ? "—" : key.comment, style: .code),
            cell(String(localized: "口令", comment: "私钥口令"),
                 key.hasPassphrase ? String(localized: "已设置", comment: "私钥口令已设置") : String(localized: "未设置", comment: "私钥口令未设置")),
            cell(String(localized: "上次使用"), UTermFormat.relative(key.lastUsedAt)),
        ]
        let row = NSStackView(views: [cells[0], FillView.hairline(vertical: true), cells[1], FillView.hairline(vertical: true), cells[2]])
        row.spacing = 0
        row.distribution = .fill
        for view in row.arrangedSubviews { view.heightAnchor.constraint(equalTo: row.heightAnchor).isActive = true }
        for other in cells.dropFirst() { other.widthAnchor.constraint(equalTo: cells[0].widthAnchor).isActive = true }
        return BorderedBox(row, radius: 10)
    }

    private func cell(_ title: String, _ value: String, style: UDTextStyle = .body) -> NSView {
        let label = UDLabel(value, style: style, lines: 1, yieldsWidth: true)
        label.toolTip = value
        let view = NSView()
        view.fill(with: UDDialogStack.group([UDLabel(title.uppercased(), style: .label, color: UDNSColor.text3, lines: 1, yieldsWidth: true), label],
                                            spacing: 4), insets: NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14))
        return view
    }

    // MARK: - 使用此密钥的主机

    private func usageBlock() -> NSView {
        let title = UDLabel(style: FormParts.sectionTitle, color: UDNSColor.text3, lines: 1)
        title.markAsHeading()
        let empty = UDLabel(String(localized: "暂未被任何主机使用"), style: .note, color: UDNSColor.text3)
        let chips = FlowView([])
        observe({ [weak self] in self?.users.map(\.name) ?? [] }, apply: { names in
            title.text = String(localized: "使用此密钥的主机 · \(names.count)").uppercased()
            chips.show(names.map { UDBadgeView(chip: $0, tint: UDNSColor.accentInk) })
            chips.isHidden = names.isEmpty
            empty.isHidden = !names.isEmpty
        })
        return UDDialogStack.group([title, empty, chips], spacing: 8)
    }

    // MARK: - 危险区

    private func dangerZone(_ onDelete: @escaping () -> Void) -> NSView {
        let detail = UDLabel(style: .note, color: UDNSColor.text2, yieldsWidth: true)
        observe { [weak self] in
            detail.text = String(localized: "密钥将从钥匙串删除，使用它的 \(self?.users.count ?? 0) 台主机将无法连接，需重新选择密钥。")
        }
        let text = UDDialogStack.group([UDLabel(String(localized: "删除此密钥"), style: .emphasis, color: UDNSColor.danger), detail], spacing: 4)
        return BorderedBox(UDDialogStack.row([text, UDButtonView(String(localized: "删除"), style: .danger, onPress: onDelete)], spacing: 14),
                           insets: NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16), border: UDNSColor.danger.withAlphaComponent(0.3))
    }
}
