import AppKit
import UDesignKit

/// 别的设备想加入你的设备组时单独弹的面板（组员一侧）：输入它屏幕上的 6 位数，或「拒绝」。
///
/// 输了以后组员这边当场不知道对错（要等那台设备回话），面板转成「正在核对…」，可以关掉、后台继续。
/// 输错了那台设备会换一个新数，面板再弹出来请你输新的。核对通过、请求没了（别的组员输对了、对方取消了）就自己关。
/// 和配对审批面板（`RemotePairingPrompt`）一样是独立的浮动面板，没开任何窗口也能弹。
/// 状态都在 `RemoteDeviceGroupService`（App 一直在后台读名册），这里只管显示。
@MainActor
final class RemoteDeviceGroupPrompt {
    private let service: RemoteDeviceGroupService
    private var panel: FloatingPromptPanel?
    /// 面板此刻问的是哪台设备。换了就重开。
    private var shown: UUID?

    init(service: RemoteDeviceGroupService) {
        self.service = service
        observe()
    }

    private func observe() {
        withObservationTracking {
            _ = service.pendingRequest
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.update()
                    self?.observe()
                }
            }
        }
        update()
    }

    private func update() {
        guard let request = service.pendingRequest else {
            close()
            return
        }
        guard shown != request.id else { return }
        close()
        shown = request.id
        panel = FloatingPromptPanel(RemoteDeviceGroupPage(service: service, request: request) { [weak self] in self?.panel?.refocus() })
    }

    private func close() {
        panel?.close()
        panel = nil
        shown = nil
    }
}

final class RemoteDeviceGroupPage: RemoteCodePage {
    private let service: RemoteDeviceGroupService
    private let candidateID: UUID
    private let refocus: () -> Void
    /// 在验证本人 / 核对：这期间再输满、按回车都不再提交。
    private var isSubmitting = false
    private var shownStatus: RemoteDeviceGroup.JoinRequest.Status?

    /// - Parameter refocus: 验证本人之后让面板重新拿到键盘。
    init(service: RemoteDeviceGroupService, request: RemoteDeviceGroup.JoinRequest, refocus: @escaping () -> Void = {}) {
        self.service = service
        self.refocus = refocus
        candidateID = request.id
        let waiting = UDIndeterminateBarView(), button = SlotView()
        super.init(symbol: settingsDeviceSymbol(for: request.candidate), length: RemoteGroupJoinCrypto.codeLength,
                   below: [waiting, Self.buttons([button])])
        button.setHuggingPriority(.required, for: .horizontal)
        observe({ [weak self] in self?.request }, apply: { [weak self] request in
            guard let self, let request else { return }
            let status = request.status, acceptsCode = RemoteDeviceGroupCopy.acceptsCode(status)
            show(status == .verifying ? RemoteDeviceGroupCopy.verifyingTitle : RemoteDeviceGroupCopy.requestTitle(request.candidate),
                 RemoteDeviceGroupCopy.requestDetail(request), isWarning: RemoteDeviceGroupCopy.isWarning(status))
            code.isHidden = !acceptsCode
            waiting.isHidden = status != .verifying
            button.show(acceptsCode
                ? UDButtonView(String(localized: "拒绝", comment: "拒绝加入设备组的请求"), style: .secondary) { service.reject(request) }
                : UDButtonView(String(localized: "关闭", comment: "关闭弹窗"), style: .secondary) { service.hidePrompt(request) })
            guard status != shownStatus else { return }
            shownStatus = status
            code.clear()
            if case .wrongCode = status { markWrong() }
        })
    }

    private var request: RemoteDeviceGroup.JoinRequest? { service.pendingRequest.flatMap { $0.id == candidateID ? $0 : nil } }

    /// 先验证本人（`service.submit` 里），再核对。发出去了、验证没过都清掉输入：没过时面板留着，重输即再验一次。
    override func check(_ value: String) {
        guard let request, !isSubmitting, RemoteGroupJoinCrypto.normalizedCode(value) != nil else { return }
        isSubmitting = true
        Task {
            _ = await service.submit(value, for: request)
            isSubmitting = false
            if code.code == value { code.clear() }
            refocus()
        }
    }
}
