import Foundation
import Observation
import UIPSecKit

/// 「测试连接」时服务器证书不受信任：把隧道那边的询问转成界面上的一个确认框（两端共用）。
/// 用户同意后由表单把指纹记进草稿，保存后正式连接直接放行这张证书。
@MainActor
@Observable
final class VPNCertificateApproval {
    struct Request: Identifiable {
        let id = UUID()
        let problem: IKEv2CertificateProblem
    }

    private(set) var request: Request?
    @ObservationIgnored private var continuation: CheckedContinuation<Bool, Never>?

    /// 交给 `VPNTester.run` 的 `approve`。
    var approver: @Sendable (IKEv2CertificateProblem) async -> Bool {
        { [weak self] problem in await self?.ask(problem) ?? false }
    }

    func ask(_ problem: IKEv2CertificateProblem) async -> Bool {
        answer(false)
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            request = Request(problem: problem)
        }
    }

    func answer(_ trusted: Bool) {
        continuation?.resume(returning: trusted)
        continuation = nil
        request = nil
    }
}

extension IKEv2CertificateProblem {
    /// 确认框的正文：哪里不对、证书是谁、指纹。
    nonisolated var explanation: String {
        var lines: [String] = []
        if let reason = untrustedReason {
            lines.append(String(localized: "服务器出示的证书不是这台设备信任的机构签发的（\(reason)）。"))
        }
        if let expectedName {
            let actual = names.isEmpty ? subject : names.joined(separator: ", ")
            lines.append(String(localized: "证书上的名字（\(actual)）和要连的服务器「\(expectedName)」对不上。"))
        }
        lines.append(String(localized: "证书：\(subject)"))
        lines.append(String(localized: "SHA-256 指纹：\(fingerprintText)"))
        lines.append(String(localized: "只有确认这就是你的 VPN 服务器时才信任它。信任后这张证书会记在这个 VPN 的设置里。"))
        return lines.joined(separator: "\n")
    }

    /// 冒号分隔的大写十六进制（和系统证书面板的写法一样）。
    nonisolated var fingerprintText: String { fingerprint.map { String(format: "%02X", $0) }.joined(separator: ":") }
    nonisolated var fingerprintKey: String { VPNConnector.hex(fingerprint) }
}
