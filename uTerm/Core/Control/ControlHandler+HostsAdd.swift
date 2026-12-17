import Foundation
import SwiftData

/// 主机组的两个「建档」动作：`hosts-add`（新建主机档案）与 `keys`（列出密钥管理里的密钥）。
///
/// 凭据不经命令行进出（`ControlHandler` 的硬约束 1）：
/// - 密码登录的主机只建档案，密码由用户之后在界面里填；
/// - 私钥登录只能**引用**密钥管理里已有的一把密钥（名字 / UUID / 指纹），协议里没有私钥正文字段；
/// - `keys` 只回公开的元数据（算法、指纹、公钥注释），不回私钥与口令。
///
/// 写入走界面「新建主机」同一个 `HostDraft.save`（同一套校验、分组补建、排序、CloudKit 同步），
/// 命令行建的主机和界面建的没有区别。
extension ControlHandler {

    /// 测试用：替换 `hosts-add` 写钥匙串时用的 `KeychainStore`（私钥认证会顺手删掉同 id 的旧密码）。
    @MainActor static var hostsAddKeychainForTesting: KeychainStore?

    // MARK: - hosts-add

    func hostsAddResponse(
        _ request: ControlRequest,
        _ deps: Dependencies
    ) async throws -> ControlResponse {
        guard let spec = request.profile else {
            throw ControlFailure(
                code: .invalid_request,
                message: String(localized: "hosts-add 缺少主机内容（名字、地址、用户名）"))
        }
        let context = deps.modelContainer.mainContext
        let profiles = sortedProfiles(deps)
        var draft = try Self.hostDraft(from: spec)

        // 同名（忽略大小写）就拒绝：名字是命令行指主机的主要方式，重名之后谁都只能改用 UUID。
        let folded = draft.trimmedName.lowercased()
        let clashes = profiles.filter { $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == folded }
        if !clashes.isEmpty {
            throw ControlFailure(
                code: .host_exists,
                message: String(localized: "已有名为「\(draft.trimmedName)」的主机，换一个名字再建"),
                hosts: clashes.map { hostSnapshot($0, held: [], deps) })
        }

        if let needle = Self.trimmed(spec.key) {
            draft.keyID = try resolveKey(needle, deps).id
        }
        if let needle = Self.trimmed(spec.jumpHost) {
            let jump = try sshProfile(resolveHost(needle, in: hostCatalog(deps), deps), for: .jumpHost)
            draft.useJumpHost = true
            draft.jumpHostID = jump.id
        }

        let keychain = Self.hostsAddKeychainForTesting ?? KeychainStore()
        let saved: ServerProfile?
        do {
            saved = try draft.save(original: nil, to: nil, context: context, keychain: keychain)
        } catch {
            throw ControlFailure(code: .operation_failed, message: error.localizedDescription)
        }
        guard let saved else {
            throw ControlFailure(code: .operation_failed, message: String(localized: "主机没能保存"))
        }

        let message: String
        switch saved.authMethod {
        case .password:
            message = String(localized: "已新建主机「\(saved.name)」。它用密码登录，请在 uTerm 里编辑这台主机填上密码后再连接。")
        case .privateKey:
            message = String(localized: "已新建主机「\(saved.name)」")
        }
        return .success(id: request.id, message: message, hosts: [hostSnapshot(saved, held: [], deps)])
    }

    /// 协议里的档案内容 → 表单草稿，并做表单同样的校验（必填、地址、端口）。不碰数据库；
    /// 密钥与跳板机要查库，由调用方补。
    static func hostDraft(from spec: ControlHostSpec) throws(ControlFailure) -> HostDraft {
        let auth: AuthMethod
        switch trimmed(spec.auth) {
        case nil:
            auth = trimmed(spec.key) == nil ? .password : .privateKey
        case let raw?:
            guard let parsed = AuthMethod(rawValue: raw) else {
                throw ControlFailure(
                    code: .invalid_request,
                    message: String(localized: "认证方式只能是 password 或 privateKey，收到的是「\(raw)」"))
            }
            auth = parsed
        }
        switch auth {
        case .privateKey where trimmed(spec.key) == nil:
            throw ControlFailure(
                code: .invalid_request,
                message: String(localized: "私钥登录要用 --key 指定密钥管理里的一把密钥（`utermctl keys` 列出可用的）"))
        case .password where trimmed(spec.key) != nil:
            throw ControlFailure(
                code: .invalid_request,
                message: String(localized: "密码登录的主机不用 --key；要用密钥登录就去掉 --auth password"))
        default:
            break
        }

        var draft = HostDraft(auth: auth)
        draft.name = spec.name
        draft.host = spec.address
        draft.port = spec.port.map(String.init) ?? "22"
        draft.username = spec.username
        draft.group = spec.group ?? ""
        draft.sftpOnly = spec.sftpOnly ?? false

        guard !draft.trimmedName.isEmpty, !draft.trimmedHost.isEmpty, !draft.trimmedUsername.isEmpty else {
            throw ControlFailure(
                code: .invalid_request,
                message: String(localized: "新建主机要给齐名字、地址和用户名"))
        }
        if let error = draft.hostError ?? draft.portError {
            throw ControlFailure(code: .invalid_request, message: error)
        }
        return draft
    }

    // MARK: - keys

    func keysResponse(
        _ request: ControlRequest,
        _ deps: Dependencies
    ) -> ControlResponse {
        let usage = keyUsage(deps)
        let snapshots = sortedKeys(deps).map { keySnapshot($0, usage: usage) }
        return .success(
            id: request.id,
            message: snapshots.isEmpty
                ? String(localized: "密钥管理里还没有密钥（在 uTerm 的「密钥」里生成或导入一把后再试）")
                : String(localized: "密钥数：\(snapshots.count)"),
            keys: snapshots
        )
    }

    // MARK: - 密钥解析

    /// 名字 / UUID / 指纹 → `SSHKey`。
    ///
    /// 顺序：UUID → `SHA256:` 指纹逐字相同 → 名字三级（与主机同一套 `HostResolver`）。
    /// 指纹排在名字前面：密钥常有重名（同一台机器导入两次），指纹是不会歧义的那个写法。
    func resolveKey(_ needle: String, _ deps: Dependencies) throws(ControlFailure) -> SSHKey {
        let keys = sortedKeys(deps)
        let trimmed = needle.trimmingCharacters(in: .whitespacesAndNewlines)

        if UUID(uuidString: trimmed) == nil {
            let byFingerprint = keys.filter { $0.fingerprint == trimmed }
            if byFingerprint.count == 1 { return byFingerprint[0] }
            if byFingerprint.count > 1 { throw keyAmbiguous(trimmed, byFingerprint, deps) }
        }

        let candidates = keys.map { HostResolver.Candidate(id: $0.id, name: $0.name) }
        switch HostResolver.resolve(trimmed, in: candidates) {
        case .matched(let id):
            if let key = keys.first(where: { $0.id == id }) { return key }
        case .ambiguous(let matches):
            let ids = Set(matches.map(\.id))
            throw keyAmbiguous(trimmed, keys.filter { ids.contains($0.id) }, deps)
        case .notFound:
            break
        }
        throw ControlFailure(
            code: .key_not_found,
            message: String(localized: "密钥管理里没有「\(trimmed)」（跑 `utermctl keys` 看有哪些）"))
    }

    private func keyAmbiguous(_ needle: String, _ matches: [SSHKey], _ deps: Dependencies) -> ControlFailure {
        ControlFailure(
            code: .key_ambiguous,
            message: String(localized: "「\(needle)」匹配到不止一把密钥，改用响应里的 UUID 或指纹重试"),
            keys: matches.map { keySnapshot($0, usage: keyUsage(deps)) })
    }

    // MARK: - 取数

    /// 与密钥管理界面同序（新建的在前），同时间按名字定序。
    private func sortedKeys(_ deps: Dependencies) -> [SSHKey] {
        let all = (try? deps.modelContainer.mainContext.fetch(FetchDescriptor<SSHKey>())) ?? []
        return all.sorted {
            $0.createdAt != $1.createdAt ? $0.createdAt > $1.createdAt : $0.name < $1.name
        }
    }

    /// `keyID → 使用它的主机数`，一次取完（别逐把密钥查库）。
    private func keyUsage(_ deps: Dependencies) -> [UUID: Int] {
        SSHKeyLibrary.usageCounts(sortedProfiles(deps))
    }

    private func keySnapshot(_ key: SSHKey, usage: [UUID: Int]) -> ControlKeySnapshot {
        let users = usage[key.id] ?? 0
        return ControlKeySnapshot(
            id: key.id.uuidString,
            name: key.name,
            type: key.typeLabel,
            fingerprint: key.fingerprint,
            comment: key.comment.isEmpty ? nil : key.comment,
            hasPassphrase: key.hasPassphrase,
            hostCount: users)
    }
}
