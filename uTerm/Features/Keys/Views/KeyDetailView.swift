import UDesignKit
import SwiftUI
import AppKit
import USSHKit

/// 单把密钥的详情面板（设计稿 `keys.jsx` 的 `KeyDetail`）：头部（头像 + 可重命名
/// 名称 + 算法/创建时间）、指纹、公钥、元信息三宫格、使用此密钥的主机、危险区删除。
struct KeyDetailView: View {
    static let publicKeyBlockBackground = UD.panelHi

    let key: SSHKey
    /// 使用这把密钥的主机（已按名称排好）。传主机本身而不是名字：标签按主机 ID 区分，两台同名主机各画一个。
    let usedBy: [ServerProfile]
    let onRename: (String) -> Void
    let onDelete: () -> Void

    @State private var renaming = false
    @State private var draftName = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                header
                fingerprintBlock
                publicKeyBlock
                metaGrid
                usageBlock
                dangerZone
            }
            .padding(.horizontal, 28).padding(.vertical, 24)
        }
    }

    // MARK: - 头部

    private var header: some View {
        HStack(alignment: .top, spacing: 14) {
            KeyAvatarLarge(type: key.type)
            VStack(alignment: .leading, spacing: 4) {
                if renaming {
                    UDTextField(placeholder: String(localized: "名称"), text: $draftName)
                        .frame(maxWidth: 260)
                        .onSubmit(commitRename)
                } else {
                    Text(key.name)
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(UD.text)
                }
                Text(metaLine).font(UD.mono(12)).foregroundStyle(UD.text3)
            }
            Spacer(minLength: 0)
            UDButton(title: renaming ? String(localized: "完成", comment: "结束重命名")
                                     : String(localized: "重命名"), style: .secondary) {
                if renaming {
                    commitRename()
                } else {
                    startRename()
                }
            }
        }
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

    private func startRename() { draftName = key.name; renaming = true }
    private func commitRename() {
        let trimmed = draftName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { onRename(trimmed) }
        renaming = false
    }

    // MARK: - 指纹

    private var fingerprintBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionLabel(String(localized: "指纹", comment: "SSH 密钥指纹"))
            HStack(spacing: 10) {
                Text(key.fingerprint.isEmpty ? "—" : key.fingerprint)
                    .font(UD.mono(11.5)).foregroundStyle(UD.text2)
                    .lineLimit(1).truncationMode(.middle)
                    .help(key.fingerprint.isEmpty ? "" : key.fingerprint)
                Spacer(minLength: 0)
                CopyButton(text: key.fingerprint)
            }
            .padding(.horizontal, 12).padding(.vertical, 9)
            .background { RoundedRectangle(cornerRadius: 7).fill(UD.fillFaint) }
        }
    }

    // MARK: - 公钥

    private var publicKeyBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                sectionLabel(String(localized: "公钥"))
                Spacer()
                CopyButton(text: key.publicKey, label: String(localized: "拷贝公钥"), bordered: true)
            }
            Text(key.publicKey.isEmpty ? "—" : key.publicKey)
                .font(UD.mono(11.5)).foregroundStyle(UD.text2)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12).padding(.vertical, 10)
                .background { RoundedRectangle(cornerRadius: 7).fill(Self.publicKeyBlockBackground) }
        }
    }

    // MARK: - 三宫格

    private var metaGrid: some View {
        HStack(spacing: 1) {
            metaCell(String(localized: "注释", comment: "SSH 密钥的注释字段"), key.comment.isEmpty ? "—" : key.comment, mono: true)
            metaCell(String(localized: "口令", comment: "私钥口令"),
                     key.hasPassphrase ? String(localized: "已设置", comment: "私钥口令已设置")
                                       : String(localized: "未设置", comment: "私钥口令未设置"))
            metaCell(String(localized: "上次使用"), UTermFormat.relative(key.lastUsedAt))
        }
        .background(UD.border)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(UD.border, lineWidth: 1) }
    }

    private func metaCell(_ label: String, _ value: String, mono: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label.uppercased()).font(.system(size: 10.5)).tracking(0.5).foregroundStyle(UD.text4)
            Text(value).font(mono ? UD.mono(13) : .system(size: 13)).foregroundStyle(UD.text)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14).padding(.vertical, 12)
        .background(UD.bg)
    }

    // MARK: - 使用此密钥的主机

    private var usageBlock: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionLabel(String(localized: "使用此密钥的主机 · \(usedBy.count)"))
            if usedBy.isEmpty {
                Text("暂未被任何主机使用")
                    .font(.system(size: 12)).foregroundStyle(UD.text4)
                    .frame(maxWidth: .infinity).padding(.vertical, 14)
                    .overlay { RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [4]))
                        .foregroundStyle(UD.border) }
            } else {
                WrapChips(hosts: usedBy)
            }
        }
    }

    // MARK: - 危险区

    private var dangerZone: some View {
        let danger = UD.danger   // 主题 token：日间跟随低饱和红
        return HStack(alignment: .top, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("删除此密钥").font(.system(size: 13, weight: .medium)).foregroundStyle(danger)
                Text("密钥将从钥匙串删除，使用它的 \(usedBy.count) 台主机将无法连接，需重新选择密钥。")
                    .font(.system(size: 11.5)).foregroundStyle(UD.text2).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            UDButton(title: String(localized: "删除"), style: .danger, action: onDelete)
        }
        .padding(.horizontal, 16).padding(.vertical, 14)
        .background { RoundedRectangle(cornerRadius: 8).fill(danger.opacity(0.06)) }
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(danger.opacity(0.22), lineWidth: 1) }
    }

    private func sectionLabel(_ t: String) -> some View {
        Text(t.uppercased()).font(.system(size: 10.5, weight: .medium)).tracking(0.6).foregroundStyle(UD.text4)
            .accessibilityAddTraits(.isHeader)
    }
}

// MARK: - 复制按钮

private struct CopyButton: View {
    let text: String
    var label: String = String(localized: "拷贝")
    var bordered: Bool = false
    @State private var copied = false
    /// 每拷贝一次加一：复位计时挂在 `.task(id:)` 上，连点时上一次的计时被取消，不会提前把「已拷贝」复位。
    @State private var copyToken = 0

    var body: some View {
        UDButton(title: copied ? String(localized: "已拷贝") : label, style: bordered ? .secondary : .ghost) {
            guard !text.isEmpty else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            copied = true
            AccessibilityNotification.Announcement(String(localized: "已拷贝")).post()
            copyToken += 1
        }
        .accessibilityLabel(label)
        .help(label)
        .task(id: copyToken) {
            guard copyToken > 0 else { return }
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled else { return }
            copied = false
        }
    }
}

private struct WrapChips: View {
    let hosts: [ServerProfile]
    var body: some View {
        FlowLayout(spacing: 6) {
            // 按主机 ID：同名的两台主机各画一个标签，增删主机时标签也不会按位置错位。
            ForEach(hosts, id: \.id) { host in
                HStack(spacing: 5) {
                    Circle().fill(UD.accentInk).frame(width: 6, height: 6)
                    Text(host.name).font(UD.mono(11.5)).foregroundStyle(UD.text2)
                }
                .padding(.leading, 8).padding(.trailing, 9).padding(.vertical, 4)
                .background { Capsule().fill(UD.fillFaint) }
            }
        }
    }
}

private struct KeyAvatarLarge: View {
    let type: SSHKeyKind
    var body: some View {
        let tint: Color = switch type {
        case .ed25519: UD.accentInk
        case .rsa: Color(hex: 0xFBBF24)
        case .ecdsaP256, .ecdsaP384, .ecdsaP521: Color(hex: 0x34D399)
        }
        RoundedRectangle(cornerRadius: 8)
            .fill(tint.opacity(0.14))
            .frame(width: 32, height: 32)
            .overlay { Image(systemName: "key.fill").font(.system(size: 15)).foregroundStyle(tint) }
    }
}
