import AppKit
import UDesignKit

/// 远控配对审批：设备第一次连上来时，在 Mac 上弹一个浮动面板，请人输入那台设备上显示的 6 位核对码：
/// 输对就是允许，输错 `RemotePairingCopy.attempts` 次或点「拒绝」就拒绝。要人输入而不是看一眼点「一致」，
/// 才算真的核对过（中间人替换了公钥，两边的数就对不上）。
///
/// 做成独立的 `NSPanel` 而不是某个场景里的 sheet：uTerm 常以无窗口的后台模式运行，
/// 那时根本没有可挂 sheet 的窗口。面板不阻塞主线程，终端照常刷新。
@MainActor
final class RemotePairingPrompt {
    private let server: RemoteHostServer
    private var panel: FloatingPromptPanel?
    private var shownID: UUID?

    init(server: RemoteHostServer) {
        self.server = server
        observe()
    }

    private func observe() {
        withObservationTracking {
            _ = server.pairingRequests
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
        guard let request = server.pairingRequests.first else {
            close()
            return
        }
        guard request.id != shownID else { return }
        show(request)
    }

    private func show(_ request: RemoteHostServer.PairingRequest) {
        close()
        shownID = request.id
        panel = FloatingPromptPanel(RemotePairingPage(request: request, onAllow: { [server] in server.approvePairing(request.id) },
                                                      onReject: { [server] in server.rejectPairing(request.id) }))
    }

    private func close() {
        panel?.close()
        panel = nil
        shownID = nil
    }
}

/// 一个输码的面板：设备图标、标题与说明、六个格子。
class RemoteCodePage: SheetPage {
    let code: UCodeKeyView
    private let title = UDLabel(style: UDTextStyle(size: 14, line: 20, weight: .semibold), yieldsWidth: true)
    private let detail = UDLabel(style: .note, yieldsWidth: true)
    private var checking: Task<Void, Never>?

    init(symbol: String, length: Int = 6, below: [NSView]) {
        code = UCodeKeyView(length: length)
        super.init(width: 400)
        let header = UDDialogStack.row([UDSymbolView(symbol, size: 22, color: UDNSColor.accentInk), UDDialogStack.group([title, detail], spacing: 2)], spacing: 10)
        header.alignment = .top
        setContent([header, code] + below)
        // 输满六位自动核对，不用再点按钮；让最后一位显示出来再核对。面板关掉时取消。
        code.onComplete = { [weak self] value in
            self?.checking?.cancel()
            self?.checking = Task { [weak self] in
                guard (try? await Task.sleep(for: .milliseconds(180))) != nil else { return }
                self?.check(value)
            }
        }
        code.onChange = { [weak code] in if !$0.isEmpty { code?.isError = false } }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil { checking?.cancel() }
    }

    final func show(_ title: String, _ detail: String, isWarning: Bool) {
        self.title.text = title
        self.detail.text = detail
        self.detail.color = isWarning ? UDNSColor.danger : UDNSColor.text2
    }

    /// 上一次输的不对：清掉、描红、晃一下。
    final func markWrong() {
        code.clear()
        code.isError = true
        code.shake()
    }

    func check(_ value: String) {}
}

private final class RemotePairingPage: RemoteCodePage {
    private let request: RemoteHostServer.PairingRequest
    private let onAllow: () -> Void
    private let onReject: () -> Void
    private var attemptsLeft = RemotePairingCopy.attempts

    init(request: RemoteHostServer.PairingRequest, onAllow: @escaping () -> Void, onReject: @escaping () -> Void) {
        self.request = request
        self.onAllow = onAllow
        self.onReject = onReject
        let reject = UDButtonView(String(localized: "拒绝", comment: "拒绝配对请求"), style: .secondary, onPress: onReject)
        super.init(symbol: request.deviceSymbol == "iphone" ? "iphone.radiowaves.left.and.right" : request.deviceSymbol, below: [Self.buttons([reject])])
        show(RemotePairingCopy.panelTitle(request.deviceName), RemotePairingCopy.panelDetail, isWarning: false)
    }

    /// 对了就是「允许」。
    override func check(_ value: String) {
        if value == request.code { return onAllow() }
        attemptsLeft -= 1
        markWrong()
        show(RemotePairingCopy.panelTitle(request.deviceName), RemotePairingCopy.panelWrong(attemptsLeft: attemptsLeft), isWarning: true)
        if attemptsLeft <= 0 { onReject() }
    }
}
