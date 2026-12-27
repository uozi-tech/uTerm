import Foundation
import Observation
import SwiftData
import USSHKit

/// 新建 / 编辑 / 复制主机表单的状态：草稿、校验、测试连接、保存。界面在 `ServerFormPage`。
@MainActor
@Observable
final class ServerFormModel {
    /// nil = 新建；非 nil = 编辑现有 profile。
    @ObservationIgnored let editing: ServerProfile?
    /// 表单字段（校验与写回见 `HostDraft`）。新建默认私钥认证。
    var draft = HostDraft(auth: .privateKey)
    /// 编辑时打开表单那一刻的值：保存只写真正改过的字段。新建 / 复制为 nil。
    @ObservationIgnored private var original: HostDraft?
    /// 主机字段是否已被用户编辑过——避免开屏即把必填项标红。
    var hostTouched = false
    /// 「前置 VPN」默认收起（这功能不往前摆）：主机已经选了 VPN，或者用户打开开关才展开。
    private var vpnExpanded = false
    /// 「命令行自动 sudo」：本机的授权（`CLISudoGrants`），不在 `HostDraft` 里，因为它不随主机同步。
    var sudoGrant = false

    /// 是否有一次测试连接正在进行（驱动按钮文案与进度条）。
    private(set) var testInFlight = false
    /// 最近一次测试结果：成功 / 失败 + 文案。nil = 尚未测过。
    private(set) var testResult: (ok: Bool, message: String)?
    @ObservationIgnored private var testTask: Task<Void, Never>?
    /// 测试「世代」：每次开始 / 取消 +1。陈旧任务据此丢弃自己的结果与收尾，
    /// 避免取消后或开新测试时，旧任务异步返回覆盖最新 UI 状态。
    @ObservationIgnored private var testGeneration = 0
    /// host-key TOFU 征询桥接：首连未知主机时弹信任窗（与正式连接一致的体验）。
    @ObservationIgnored let hostKeyRelay = HostKeyChallengeRelay()
    /// 保存出错（数据库写不进 / 钥匙串锁着存不了密码）。弹出说明；主机已存下的那种，确认后关表单。
    var saveError: HostDraftSaveError?

    @ObservationIgnored let title: String
    @ObservationIgnored let context: ModelContext
    @ObservationIgnored private let keychain = KeychainStore()

    /// - Parameter duplicating: 「复制」：用它预填字段（名字加「副本」），但保存为**新**主机（`editing` 须为 nil）。
    init(editing: ServerProfile?, duplicating: ServerProfile? = nil, context: ModelContext) {
        self.editing = editing
        self.context = context
        if let editing {
            title = String(localized: "编辑主机")
            draft = HostDraft(from: editing, keychain: keychain)
            original = draft
            sudoGrant = CLISudoGrants.standard.allows(editing.id)
        } else if let duplicating {
            title = String(localized: "复制主机")
            draft = HostDraft(duplicating: duplicating, keychain: keychain)
        } else {
            title = String(localized: "新建主机")
        }
    }

    /// 关表单：取消进行中的测试，并放掉可能挂起的 host-key 续延，避免任务 / 续延泄漏。
    func close() {
        testTask?.cancel()
        hostKeyRelay.abandon()
    }

    private func selectedJump() -> ServerProfile? {
        guard let id = draft.jumpHostID, id != editing?.id else { return nil }
        return try? context.fetch(FetchDescriptor<ServerProfile>(predicate: #Predicate { $0.id == id })).first
    }

    var usesVPN: Bool { draft.vpnID != nil || vpnExpanded }

    /// 打开时直接选上第一个 VPN（多数人只有一个）；还没有 VPN 时下拉里只有「新建 VPN…」。关掉即清掉所选的。
    func setUsesVPN(_ on: Bool, first: UUID?) {
        vpnExpanded = on
        draft.vpnID = on ? (draft.vpnID ?? first) : nil
    }

    // MARK: - 校验

    /// 共享校验之外再加一条：主机字段编辑过又清空时的 inline 报错也拦住保存。
    var isValid: Bool { draft.isValid && hostError == nil }

    /// 主机名 inline 校验：编辑过又清空时提示必填（避免开屏 / 编辑态即红）；不合法的 IP 写法随时提示（见 `HostDraft.hostError`）。
    var hostError: String? {
        if let error = draft.hostError { return error }
        guard hostTouched else { return nil }
        return draft.trimmedHost.isEmpty ? String(localized: "填写主机地址") : nil
    }

    // MARK: - 测试连接

    /// 是否具备发起测试的最小条件：必填项齐、端口合法、认证材料就绪、跳板机已选。
    /// 测试进行中时由 footer 单独判定（按钮转「取消测试」），此处不含 inFlight。
    var canTest: Bool {
        guard !draft.trimmedHost.isEmpty, !draft.trimmedUsername.isEmpty,
              draft.hostError == nil, draft.portError == nil else { return false }
        if draft.useJumpHost, draft.jumpHostID == nil { return false }
        switch draft.auth {
        case .password: return !draft.password.isEmpty
        case .privateKey: return draft.keyID != nil
        }
    }

    /// 发起一次测试。bump 世代使任何在途旧任务作废，再起新任务。
    func startTest() {
        testGeneration &+= 1
        let gen = testGeneration
        testResult = nil
        testInFlight = true
        testTask = Task { await runTest(generation: gen) }
    }

    /// 取消进行中的测试：bump 世代作废在途任务的收尾 / 结果，取消任务，
    /// 放掉可能挂起的 host-key 续延，并立即给 UI 反馈。
    func cancelTest() {
        testGeneration &+= 1
        testTask?.cancel()
        testTask = nil
        // 「没人回答」而不是「拒绝」：别替同时在问同一台主机的标签答掉（`HostKeyApprovalCoalescer`）。
        hostKeyRelay.abandon()
        testInFlight = false
        testResult = nil
    }

    /// 用**当前表单输入**（而非已保存的 profile）建立一次 SSH 连接以验证可达性 +
    /// 认证，随即断开。跳板机鉴权仍从钥匙串按所选的已有 profile 读取。
    private func runTest(generation gen: Int) async {
        defer { if gen == testGeneration { testInFlight = false } }
        func publish(_ ok: Bool, _ message: String) {
            guard gen == testGeneration else { return }
            testResult = (ok, message)
        }

        // 1. 认证材料：密码取表单输入；私钥按所选密钥库条目从钥匙串读正文 + 口令。
        let auth: ResolvedAuth
        do {
            auth = try resolvedAuthFromForm()
        } catch {
            publish(false, describe(error)); return
        }

        // 2. 跳板机鉴权：跳板机只能选已有 profile，凭据已在钥匙串。
        //    与新建连接同一条规则：选了跳板机就必须读到它的凭据。
        let jumpAuth: ResolvedAuth?
        let jump = draft.useJumpHost ? selectedJump() : nil
        do {
            jumpAuth = try SSHAuthResolver.resolveJump(
                jump.map(SSHAuthResolver.Lookup.init), keychain: keychain)
        } catch {
            publish(false, String(localized: "跳板机认证读取失败：\(describe(error))")); return
        }

        // 3. 用表单标量字段建快照（尚未保存，无 profile 可摘）。
        let snapshot = SSHConnection.ProfileSnapshot(
            host: draft.trimmedHost,
            port: draft.portValue,
            jumpHost: jump.map {
                SSHConnection.ProfileSnapshot.JumpHostSnapshot(host: $0.host, port: $0.port)
            },
            vpn: draft.vpnID.flatMap { VPNProfileStore(context: context).profile(id: $0) }.map(VPNSnapshot.init))

        // 4. 连接 → 开一次性通道确认认证 + 通道可用 → 断开。仅 SFTP 的主机开 SFTP，其余开 exec。
        let verifier = HostKeyVerifier(modelContainer: context.container)
        let approver = hostKeyRelay.makeApprover()
        do {
            let connected = try await SSHClientFactory.connect(
                profile: snapshot, auth: auth, jumpHostAuth: jumpAuth,
                hostKeyVerifier: verifier, hostKeyApprover: approver,
                // 测试连接不和标签合并连接方式那一问：取消测试不能替正在弹框的标签答掉。
                approvesInteractively: false)
            // 通道开不了（认证过了，但服务端限制了会话）也算没测通，不能报「连接成功」。
            do {
                try await HostConnectionCheck.verifyChannel(on: connected, sftpOnly: draft.sftpOnly)
            } catch {
                await connected.close()
                throw error
            }
            await connected.close()
            guard !Task.isCancelled else { return }
            publish(true, String(localized: "连接成功"))
        } catch {
            guard !Task.isCancelled else { return }
            publish(false, describe(error))
        }
    }

    /// 由当前表单输入解析认证材料。复用 `SSHAuthResolver` 的纯函数变体 ——
    /// 用一个临时 `ServerProfile`（不插入 context）承载 username / authMethod，
    /// 密码取表单输入，私钥正文 / 口令按所选密钥库条目从钥匙串读出。
    private func resolvedAuthFromForm() throws -> ResolvedAuth {
        let probe = ServerProfile()
        probe.username = draft.trimmedUsername
        probe.authMethod = draft.auth
        var pem: String?
        var passphrase: String?
        if draft.auth == .privateKey, let keyID = draft.keyID {
            pem = try keychain.load(profileID: keyID, kind: .privateKey)
            passphrase = try keychain.load(profileID: keyID, kind: .passphrase)
        }
        return try SSHAuthResolver.resolve(
            profile: probe, password: draft.password,
            privateKey: pem, passphrase: passphrase)
    }

    /// 取 `LocalizedError` 的本地化描述（SSH / 认证错误都给了中文文案），否则兜底。
    private func describe(_ error: Error) -> String {
        if let e = error as? LocalizedError, let d = e.errorDescription { return d }
        // 兜底交给 FriendlyError，避免把 NIOCore.IOError/NSError 的「未能完成操作（…错误N）」
        // 这类技术串直接显示给用户。
        return FriendlyError.describe(error)
    }

    /// 存好了返回 true，可以关表单。
    func save() -> Bool {
        do {
            let saved = try draft.save(original: original, to: editing, context: context, keychain: keychain)
            if let saved { applySudoGrant(to: saved.id) }
            return true
        } catch {
            // 主机已存下、只是钥匙串没写上：授权照样落下，和主机的其余改动一致。
            if error.profileWasSaved, let id = editing?.id { applySudoGrant(to: id) }
            saveError = error
            return false
        }
    }

    /// 仅 SFTP 的主机不能执行命令，授权一并收回。
    private func applySudoGrant(to hostID: UUID) {
        CLISudoGrants.standard.set(sudoGrant && !draft.sftpOnly, for: hostID)
    }
}
