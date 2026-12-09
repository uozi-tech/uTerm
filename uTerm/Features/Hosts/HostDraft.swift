import Foundation
import SwiftData

/// 新建 / 编辑 / 复制主机表单的草稿，两端共用（macOS `ServerFormView`、iOS `HostFormSheet`）。
/// 视图只持有 `@State var draft` 与纯 UI 状态，字段校验与写回都在这里。
///
/// 字段保存的是表单里的**原始输入**（视图直接绑定）；比较与写回用规范化后的值
/// （去首尾空白、端口转数字、非私钥认证时不带 `keyID`）。
struct HostDraft {
    var name = ""
    var host = ""
    var port = "22"
    var username = ""
    var group = ""
    var auth: AuthMethod
    var password = ""
    /// 命令行 `run --sudo` 回答 sudo 提示用的密码，单独存在钥匙串里。只有 macOS 表单编辑它；空 = 密码登录的主机用登录密码。
    var sudoPassword = ""
    var keyID: UUID?
    var sftpOnly = false
    /// 跳板机开关 + 所选跳板机。只有 macOS 表单编辑它们；iOS 不碰，保存时也就不会改动主机的跳板机。
    var useJumpHost = false
    var jumpHostID: UUID?
    /// 前置 VPN（`VPNProfile.id`，nil = 不经 VPN）。两端表单都编辑它。
    var vpnID: UUID?
    /// 「主机组件」：往这台主机上装东西前怎么处理（`RemoteInstallConsentStore`，只存本机，不进 `ServerProfile`、不同步）。
    /// 缺的项 = 安装前询问。随「保存」写入，「取消」不动。
    var installDecisions: [RemoteInstallItem: RemoteInstallDecision] = [:]

    /// 新建空表单。两端默认的认证方式不同（iOS 密码、macOS 私钥），由调用方给。
    init(auth: AuthMethod = .password) {
        self.auth = auth
    }

    /// 用现有主机预填（编辑）。密码从钥匙串读，读不到就留空。
    init(from profile: ServerProfile, keychain: KeychainStore = KeychainStore(),
         consentStore: RemoteInstallConsentStore = RemoteInstallConsentStore()) {
        auth = profile.authMethod
        name = profile.name
        host = profile.host
        port = String(profile.port)
        username = profile.username
        group = profile.group ?? ""
        keyID = profile.keyID
        sftpOnly = profile.sftpOnly
        password = (try? keychain.load(profileID: profile.id, kind: .password)) ?? ""
        sudoPassword = (try? keychain.load(profileID: profile.id, kind: .sudoPassword)) ?? ""
        if let jump = profile.jumpHost {
            useJumpHost = true
            jumpHostID = jump.id
        }
        vpnID = profile.vpnID
        let consentHost = RemoteInstallHost.server(profile.id, name: profile.installPromptName)
        for item in RemoteInstallItem.allCases {
            installDecisions[item] = consentStore.decision(for: item, on: consentHost)
        }
    }

    /// 某一项的选择（缺 = 安装前询问）。
    func installDecision(_ item: RemoteInstallItem) -> RemoteInstallDecision {
        installDecisions[item] ?? .ask
    }

    /// 用源主机预填、存为**新**主机（复制）：名字加「副本」后缀，避免与源同名混淆。
    init(duplicating profile: ServerProfile, keychain: KeychainStore = KeychainStore()) {
        self.init(from: profile, keychain: keychain)
        name = Self.duplicateName(of: profile.name)
    }

    /// 复制时的默认新名：`原名 副本`（原名为空则只 "副本"）。
    static func duplicateName(of original: String) -> String {
        let trimmed = original.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty
            ? String(localized: "副本", comment: "复制主机时新主机的默认名称")
            : String(localized: "\(trimmed) 副本", comment: "复制主机时新主机的默认名称：原名 + 副本")
    }

    // MARK: - 规范化

    var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    var trimmedHost: String { host.trimmingCharacters(in: .whitespacesAndNewlines) }
    var trimmedUsername: String { username.trimmingCharacters(in: .whitespacesAndNewlines) }
    var trimmedGroup: String { group.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// 端口数值：留空按 22。非法值由 `portError` 拦在保存之前。
    var portValue: Int { Int(port.trimmingCharacters(in: .whitespaces)) ?? 22 }
    /// 实际生效的密钥：只有私钥认证才带。
    var effectiveKeyID: UUID? { auth == .privateKey ? keyID : nil }
    /// 实际生效的跳板机：开关关着就没有。
    var effectiveJumpHostID: UUID? { useJumpHost ? jumpHostID : nil }

    // MARK: - 校验

    /// 端口 inline 校验：留空（= 22）或 1–65535 的整数。
    var portError: String? {
        let trimmed = port.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return nil }
        guard let p = Int(trimmed) else { return String(localized: "端口必须是数字") }
        guard (1...65535).contains(p) else { return String(localized: "端口需在 1–65535 之间") }
        return nil
    }

    /// 地址 inline 校验：像 IPv4 却不合法（`10.31.102`、`256.1.1.1`、`1.2.3.4.5`、`010.0.0.1`）当场报错。
    /// 这类写法交给系统会被按老式简写解析成另一台机器，或者当域名去查，见 `HostAddressValidation`。
    /// 留空不在这里报（必填由各端自己提示）。
    var hostError: String? {
        HostAddressValidation.isInvalidIPv4(trimmedHost) ? HostAddressValidation.message(for: trimmedHost) : nil
    }

    /// 能否保存：名称 / 主机 / 用户名必填、地址与端口合法、私钥认证须选密钥、开了跳板机须选一台。
    var isValid: Bool {
        guard !trimmedName.isEmpty, !trimmedHost.isEmpty, !trimmedUsername.isEmpty,
              hostError == nil, portError == nil else { return false }
        if auth == .privateKey, keyID == nil { return false }
        if useJumpHost, jumpHostID == nil { return false }
        return true
    }

    // MARK: - 保存

    /// 写回 `target`（nil = 新建并插入），返回保存的主机；`target` 在表单打开期间被同步删掉时
    /// 什么都不写，返回 nil。
    ///
    /// 编辑时**只写与 `original` 相比真正改过的字段**：表单开着期间 CloudKit / 局域网同步
    /// 可能改了这台主机的分组、密钥等，整份写回会悄悄把它们改回旧值。新建时没有基准，全部写。
    ///
    /// - 分组非空时 `GroupStore.ensure` 补建 `ServerGroup` 行；
    /// - 密码认证：密码非空且改过才写钥匙串（钥匙串 save 是 delete + add，并会经 iCloud 钥匙串广播）；
    /// - 切到私钥认证：删掉这台主机按 `profile.id` 存的旧密码。
    ///
    /// - Throws: `HostDraftSaveError`。`.store`：主机没写进数据库（新建的那条已撤回，可以原样重试）；
    ///   `.password`：主机已存下，密码没写进钥匙串（典型是钥匙串锁着，-25308）。不能吞掉：
    ///   否则之后每次连这台主机都认证失败，用户却不知道是密码没存上。
    @discardableResult
    func save(
        original: HostDraft?,
        to target: ServerProfile?,
        context: ModelContext,
        keychain: KeychainStore = KeychainStore(),
        consentStore: RemoteInstallConsentStore = RemoteInstallConsentStore()
    ) throws(HostDraftSaveError) -> ServerProfile? {
        if let target, target.isDeleted || target.modelContext == nil { return nil }
        let profile = target ?? ServerProfile()
        let old = target == nil ? nil : original

        if trimmedName != old?.trimmedName { profile.name = trimmedName }
        if trimmedHost != old?.trimmedHost { profile.host = trimmedHost }
        if portValue != old?.portValue { profile.port = portValue }
        if trimmedUsername != old?.trimmedUsername { profile.username = trimmedUsername }
        if auth != old?.auth { profile.authMethod = auth }
        if effectiveKeyID != old?.effectiveKeyID || auth != old?.auth { profile.keyID = effectiveKeyID }
        if trimmedGroup != old?.trimmedGroup { profile.group = trimmedGroup.isEmpty ? nil : trimmedGroup }
        if sftpOnly != old?.sftpOnly { profile.sftpOnly = sftpOnly }
        if effectiveJumpHostID != old?.effectiveJumpHostID {
            profile.jumpHost = Self.jumpHost(id: effectiveJumpHostID, excluding: profile.id, in: context)
        }
        if vpnID != old?.vpnID || target == nil { profile.vpnID = vpnID }
        if !trimmedGroup.isEmpty {
            GroupStore(context: context).ensure(name: trimmedGroup)
        }

        if target == nil {
            profile.sortOrder = ServerProfileStore(context: context).nextSortOrder()
            context.insert(profile)
        }
        do {
            try context.save()
        } catch {
            // 新建的那条撤回，免得之后某次自动保存把一台半截的主机写进去、重试时又多出一台。
            if target == nil { context.delete(profile) }
            throw HostDraftSaveError.store(error.localizedDescription)
        }

        // 主机组件：改过的项才写（新建的主机，非「询问」的才写）。
        let consentHost = RemoteInstallHost.server(profile.id, name: profile.installPromptName)
        for item in RemoteInstallItem.allCases where installDecision(item) != (old?.installDecision(item) ?? .ask) {
            consentStore.set(installDecision(item), item, on: consentHost)
        }

        switch auth {
        case .password:
            if !password.isEmpty, password != old?.password {
                do {
                    try keychain.save(password, profileID: profile.id, kind: .password)
                } catch {
                    throw HostDraftSaveError.password(error.localizedDescription)
                }
            }
        case .privateKey:
            // 私钥正文由密钥库承载；切过来时清掉这台主机可能存在的旧密码。删不掉不影响用私钥连接，不报。
            if old?.auth != .privateKey {
                try? keychain.delete(profileID: profile.id, kind: .password)
            }
        }
        // sudo 密码：改过才动钥匙串，清空就删掉（之后密码登录的主机回到用登录密码）。
        if sudoPassword != (old?.sudoPassword ?? "") {
            do {
                if sudoPassword.isEmpty {
                    try keychain.delete(profileID: profile.id, kind: .sudoPassword)
                } else {
                    try keychain.save(sudoPassword, profileID: profile.id, kind: .sudoPassword)
                }
            } catch {
                throw HostDraftSaveError.password(error.localizedDescription)
            }
        }
        return profile
    }

    private static func jumpHost(id: UUID?, excluding selfID: UUID, in context: ModelContext) -> ServerProfile? {
        guard let id, id != selfID else { return nil }
        let descriptor = FetchDescriptor<ServerProfile>(predicate: #Predicate { $0.id == id })
        return try? context.fetch(descriptor).first
    }
}

/// 保存主机表单时出的错（`HostDraft.save`）。
nonisolated enum HostDraftSaveError: LocalizedError, Equatable {
    /// 主机没能写进数据库，什么都没存下。
    case store(String)
    /// 主机已存下，密码没能写进钥匙串。
    case password(String)

    /// 主机本身是不是已经存下了（存下了表单就该关掉，再点保存会改成新建出第二台）。
    var profileWasSaved: Bool {
        if case .password = self { return true }
        return false
    }

    var errorDescription: String? {
        switch self {
        case .store(let detail):
            return String(localized: "主机没能保存：\(detail)")
        case .password(let detail):
            return String(localized: "主机已保存，但密码没能存进钥匙串：\(detail)。请解锁钥匙串后重新编辑这台主机，再填一次密码。")
        }
    }
}
