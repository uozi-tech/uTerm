import Foundation
import Observation
import SwiftData
import UniformTypeIdentifiers

/// 新建 / 编辑前置 VPN 表单的共享状态与动作（macOS `VPNFormView` 与 iOS `VPNFormSheet` 共用）。
/// 承接草稿加载/保存、证书文件导入、测试连接（含取消与代际防竞态）以及服务器证书信任确认。
@MainActor
@Observable
final class VPNFormModel {
    enum ImportTarget: Identifiable {
        case client, authority
        var id: Self { self }

        var allowedContentTypes: [UTType] {
            switch self {
            case .client: VPNCertificateFile.clientTypes
            case .authority: VPNCertificateFile.authorityTypes
            }
        }
    }

    var draft = VPNDraft()
    private(set) var testInFlight = false
    private(set) var testResult: (ok: Bool, message: String)?
    let approval = VPNCertificateApproval()
    var importing: ImportTarget? {
        didSet {
            if let importing { lastImportTarget = importing }
        }
    }
    var importError: String?
    var saveError: VPNDraftSaveError?

    @ObservationIgnored private var original: VPNDraft?
    @ObservationIgnored private var loadedProfileID: UUID?
    @ObservationIgnored private var lastImportTarget: ImportTarget?
    /// 测试连接用的 ID：新建时还没有 VPN，固定一个，免得每次测试换一条隧道键。
    @ObservationIgnored private var testID = UUID()
    @ObservationIgnored private var testTask: Task<Void, Never>?
    @ObservationIgnored private var testGeneration = 0
    @ObservationIgnored private let keychain: KeychainStore

    init(keychain: KeychainStore = KeychainStore()) {
        self.keychain = keychain
    }

    var allowedImportTypes: [UTType] {
        (importing ?? .client).allowedContentTypes
    }

    func load(from profile: VPNProfile?) {
        guard let profile, loadedProfileID != profile.id else { return }
        loadedProfileID = profile.id
        draft = VPNDraft(from: profile, keychain: keychain)
        original = draft
        testID = profile.id
    }

    /// 写回草稿；成功返回 `true`（调用方可关闭表单），失败时将错误写入 `saveError` 并返回 `false`。
    @discardableResult
    func save(to profile: VPNProfile?, context: ModelContext,
              onSaved: ((VPNProfile) -> Void)? = nil) -> Bool {
        do {
            if let vpn = try draft.save(original: original, to: profile, context: context, keychain: keychain) {
                onSaved?(vpn)
            }
            return true
        } catch {
            saveError = error
            return false
        }
    }

    func handleImport(_ result: Result<URL, Error>) {
        // SwiftUI `.fileImporter` 可能在 `onCompletion` 之前先把 `isPresented` 置回 `false`（清掉 `importing`），
        // 用 `lastImportTarget` 兜底，避免刚选中的证书被静默丢弃。
        let target = importing ?? lastImportTarget
        importing = nil
        lastImportTarget = nil
        guard case .success(let url) = result else { return }
        do {
            switch target {
            case .client: draft.certificate = try VPNCertificateFile.read(url)
            case .authority: draft.trustedCertificate = try VPNCertificateFile.readAuthority(url)
            case nil: break
            }
        } catch {
            importError = FriendlyError.describe(error)
        }
    }

    func toggleTest() {
        if testInFlight { cancelTest() } else { startTest() }
    }

    func startTest() {
        testTask?.cancel()
        approval.answer(false)
        testGeneration &+= 1
        let generation = testGeneration
        testResult = nil
        testInFlight = true
        let snapshot = draft.snapshot(id: testID)
        let secrets = draft.secretReader
        let approver = approval.approver
        testTask = Task {
            let outcome: (Bool, String)
            do {
                outcome = (true, try await VPNTester.run(snapshot, secrets: secrets, approve: approver).message)
            } catch let error as VPNConnectError {
                outcome = (false, error.detail)
            } catch {
                outcome = (false, FriendlyError.describe(error))
            }
            guard generation == testGeneration, !Task.isCancelled else { return }
            testInFlight = false
            testResult = outcome
        }
    }

    func cancelTest() {
        testGeneration &+= 1
        testTask?.cancel()
        testTask = nil
        approval.answer(false)
        testInFlight = false
        testResult = nil
    }

    func approveServerCertificate(_ request: VPNCertificateApproval.Request) {
        // 记进草稿：保存后正式连接直接放行这张证书。
        draft.pinnedFingerprints.insert(request.problem.fingerprintKey)
        approval.answer(true)
    }

    func rejectServerCertificate() {
        approval.answer(false)
    }

    func cleanup() {
        testTask?.cancel()
        approval.answer(false)
    }
}
