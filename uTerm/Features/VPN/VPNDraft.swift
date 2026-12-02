import Foundation
import Security
import SwiftData

/// 新建 / 编辑 VPN 表单的草稿，两端共用（macOS `VPNFormView`、iOS `MobileVPNForm`）。
/// 视图只持有 `@State var draft`，校验与写回都在这里。密钥字段是表单里的明文输入，保存时写进钥匙串。
struct VPNDraft: Equatable {
    var name = ""
    var kind: VPNKind = .ikev2SharedSecret
    var server = ""
    var remoteIdentifier = ""
    var localIdentifier = ""
    var username = ""
    var password = ""
    var sharedSecret = ""
    /// 客户端证书（.p12 原文）。
    var certificate: Data?
    var certificatePassword = ""
    /// 用户导入的根 CA（DER）。
    var trustedCertificate: Data?
    /// 确认过的服务器证书指纹（小写十六进制）。
    var pinnedFingerprints: Set<String> = []

    init() {}

    /// 用现有 VPN 预填（编辑）。密钥从钥匙串读，读不到就留空。
    init(from vpn: VPNProfile, keychain: any KeychainReading = KeychainStore()) {
        name = vpn.name
        kind = vpn.kind
        server = vpn.server
        remoteIdentifier = vpn.remoteIdentifier
        localIdentifier = vpn.localIdentifier
        username = vpn.username
        trustedCertificate = vpn.trustedCertificate
        pinnedFingerprints = vpn.fingerprintSet
        func load(_ kind: SecretKind) -> String { ((try? keychain.load(profileID: vpn.id, kind: kind)) ?? nil) ?? "" }
        password = load(.vpnPassword)
        sharedSecret = load(.vpnSharedSecret)
        certificate = Data(base64Encoded: load(.vpnCertificate))
        certificatePassword = load(.vpnCertificatePassword)
    }

    // MARK: - 规范化

    var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    var trimmedServer: String { server.trimmingCharacters(in: .whitespacesAndNewlines) }
    var trimmedRemoteIdentifier: String { remoteIdentifier.trimmingCharacters(in: .whitespacesAndNewlines) }
    var trimmedLocalIdentifier: String { localIdentifier.trimmingCharacters(in: .whitespacesAndNewlines) }
    var trimmedUsername: String { username.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// 这种 VPN 用得到的密钥（别的种类留下的不保存，保存时从钥匙串删掉）。
    var secrets: [SecretKind: String] {
        var result: [SecretKind: String] = [:]
        if kind.usesSharedSecret { result[.vpnSharedSecret] = sharedSecret }
        if kind.usesUsername, !trimmedUsername.isEmpty { result[.vpnPassword] = password }
        if kind.usesCertificate {
            result[.vpnCertificate] = certificate?.base64EncodedString() ?? ""
            result[.vpnCertificatePassword] = certificatePassword
        }
        return result.filter { !$0.value.isEmpty }
    }

    // MARK: - 校验

    /// 还缺什么（nil = 能保存）。表单页脚显示它，保存按钮据此可用。
    var missingField: String? {
        if trimmedName.isEmpty { return String(localized: "填写名称") }
        if trimmedServer.isEmpty { return String(localized: "填写服务器地址") }
        switch kind {
        case .ikev2SharedSecret:
            if sharedSecret.isEmpty { return String(localized: "填写共享密钥") }
        case .ikev2Password:
            if trimmedUsername.isEmpty { return String(localized: "填写用户名") }
            if password.isEmpty { return String(localized: "填写密码") }
        case .ikev2Certificate:
            if certificate == nil { return String(localized: "导入客户端证书") }
        case .ciscoIPSec:
            if sharedSecret.isEmpty { return String(localized: "填写组密码") }
            if !trimmedUsername.isEmpty, password.isEmpty { return String(localized: "填写密码") }
        }
        return nil
    }

    var isValid: Bool { missingField == nil }

    /// 服务器用证书证明自己（可导入 CA、要核对证书上的名字）。用户名密码那种填了共享密钥就改用共享密钥。
    var serverUsesCertificate: Bool {
        kind == .ikev2Certificate || (kind == .ikev2Password && sharedSecret.isEmpty)
    }

    /// 除名字外有没有改过（改过的话旧隧道作废，下次按新设置建）。
    func changesNegotiation(comparedTo other: VPNDraft?) -> Bool {
        guard let other else { return true }
        var a = self, b = other
        a.name = ""
        b.name = ""
        return a.normalized != b.normalized
    }

    private var normalized: VPNDraft {
        var copy = self
        copy.server = trimmedServer
        copy.remoteIdentifier = trimmedRemoteIdentifier
        copy.localIdentifier = trimmedLocalIdentifier
        copy.username = trimmedUsername
        // 不用的密钥不算：从共享密钥换到证书再换回来不该让隧道重建。
        copy.password = secrets[.vpnPassword] ?? ""
        copy.sharedSecret = secrets[.vpnSharedSecret] ?? ""
        copy.certificatePassword = secrets[.vpnCertificatePassword] ?? ""
        if !kind.usesCertificate { copy.certificate = nil }
        return copy
    }

    // MARK: - 快照（测试连接用：还没保存，从表单取值）

    func snapshot(id: UUID) -> VPNSnapshot {
        VPNSnapshot(id: id, name: trimmedName, kind: kind, server: trimmedServer,
                    remoteIdentifier: trimmedRemoteIdentifier, localIdentifier: trimmedLocalIdentifier,
                    username: trimmedUsername, trustedCertificate: trustedCertificate,
                    pinnedFingerprints: pinnedFingerprints)
    }

    /// 表单里的密钥，当钥匙串用（测试连接时还没保存）。
    var secretReader: any KeychainReading & Sendable { VPNDraftSecrets(values: secrets) }

    // MARK: - 保存

    /// 写回 `target`（nil = 新建并插入），返回保存的 VPN；`target` 在表单打开期间被删掉时返回 nil。
    /// 编辑时只写改过的字段（表单开着时 iCloud 可能改了别的）；密钥改过才写钥匙串，这种 VPN 用不到的删掉。
    ///
    /// - Throws: `VPNDraftSaveError`。`.secret`：设置存下了、密钥没写进钥匙串（钥匙串锁着）。
    @discardableResult
    func save(original: VPNDraft?, to target: VPNProfile?, context: ModelContext,
              keychain: KeychainStore = KeychainStore()) throws(VPNDraftSaveError) -> VPNProfile? {
        if let target, target.isDeleted || target.modelContext == nil { return nil }
        let vpn = target ?? VPNProfile()
        let old = target == nil ? nil : original

        if trimmedName != old?.trimmedName { vpn.name = trimmedName }
        if kind != old?.kind { vpn.kind = kind }
        if trimmedServer != old?.trimmedServer { vpn.server = trimmedServer }
        if trimmedRemoteIdentifier != old?.trimmedRemoteIdentifier { vpn.remoteIdentifier = trimmedRemoteIdentifier }
        if trimmedLocalIdentifier != old?.trimmedLocalIdentifier { vpn.localIdentifier = trimmedLocalIdentifier }
        if trimmedUsername != old?.trimmedUsername { vpn.username = trimmedUsername }
        if trustedCertificate != old?.trustedCertificate { vpn.trustedCertificate = trustedCertificate }
        if pinnedFingerprints != old?.pinnedFingerprints {
            vpn.pinnedFingerprints = pinnedFingerprints.sorted().joined(separator: ",")
        }
        if changesNegotiation(comparedTo: old) { vpn.modifiedAt = Date() }

        if target == nil {
            vpn.sortOrder = (VPNProfileStore(context: context).all().map(\.sortOrder).max() ?? -1) + 1
            context.insert(vpn)
        }
        do {
            try context.save()
        } catch {
            if target == nil { context.delete(vpn) }
            throw .store(error.localizedDescription)
        }

        let wanted = secrets
        let previous = old?.secrets ?? [:]
        do {
            for kind in SecretKind.vpnKinds {
                if let value = wanted[kind] {
                    if value != previous[kind] { try keychain.save(value, profileID: vpn.id, kind: kind) }
                } else if previous[kind] != nil {
                    try keychain.delete(profileID: vpn.id, kind: kind)
                }
            }
        } catch {
            throw .secret(error.localizedDescription)
        }
        return vpn
    }
}

/// 保存 VPN 表单时出的错。
nonisolated enum VPNDraftSaveError: LocalizedError, Equatable, Identifiable {
    case store(String)
    case secret(String)

    var id: String { errorDescription ?? "" }
    var profileWasSaved: Bool {
        if case .secret = self { return true }
        return false
    }

    var errorDescription: String? {
        switch self {
        case .store(let detail):
            return String(localized: "VPN 没能保存：\(detail)")
        case .secret(let detail):
            return String(localized: "VPN 已保存，但密钥没能存进钥匙串：\(detail)。请解锁钥匙串后重新编辑，再填一次。")
        }
    }
}

/// 表单里的密钥当钥匙串用（测试连接时还没保存）。
nonisolated struct VPNDraftSecrets: KeychainReading, Sendable {
    let values: [SecretKind: String]
    func load(profileID: UUID, kind: SecretKind) throws -> String? { values[kind] }
}

/// 证书的一句话说明（导入的 CA、客户端证书）。
nonisolated enum VPNCertificateSummary {
    /// DER 证书的主题（读不出来返回 nil）。
    static func subject(der: Data) -> String? {
        guard let certificate = SecCertificateCreateWithData(nil, der as CFData) else { return nil }
        return SecCertificateCopySubjectSummary(certificate) as String?
    }

    /// 读 CA 文件：DER 原样收，PEM 取第一张证书。不是证书返回 nil。
    static func der(fromCertificateFile data: Data) -> Data? {
        if SecCertificateCreateWithData(nil, data as CFData) != nil { return data }
        guard let text = String(data: data, encoding: .utf8),
              let begin = text.range(of: "-----BEGIN CERTIFICATE-----"),
              let end = text.range(of: "-----END CERTIFICATE-----", range: begin.upperBound..<text.endIndex)
        else { return nil }
        let body = text[begin.upperBound..<end.lowerBound].filter { !$0.isWhitespace }
        guard let der = Data(base64Encoded: String(body)),
              SecCertificateCreateWithData(nil, der as CFData) != nil else { return nil }
        return der
    }
}
