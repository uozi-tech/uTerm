import Foundation
import UIPSecKit

/// 建 VPN 失败。文案带 VPN 名字，经 SSH 层原样转述到连接失败页。
nonisolated struct VPNConnectError: Error, LocalizedError, Sendable {
    enum Reason: Sendable {
        case unavailable
        case missingServer
        case missingUsername
        case missingCredential(SecretKind)
        case keychain(String)
        case unresolvedServer(String)
        /// 服务器域名被代理工具（Surge 等的增强模式）解析成了 198.18.x.x 的假地址。
        case proxyFakeAddress(String)
        case unresolvedInTunnel(String)
        case certificateImport(IKEv2ClientIdentity.ImportError)
        case tunnel(IPSecError)
    }

    let vpnName: String
    let reason: Reason

    /// 服务器证书不受信任（要用户去 VPN 设置里确认）。
    var certificateProblem: IKEv2CertificateProblem? {
        if case .tunnel(.serverCertificateRejected(let problem)) = reason { return problem }
        return nil
    }

    var errorDescription: String? {
        String(localized: "VPN「\(vpnName)」：\(detail)", comment: "前置 VPN 建立失败；第一个参数是 VPN 名字，第二个是原因")
    }

    /// 不带 VPN 名字的原因（VPN 设置页的「测试连接」直接显示它）。
    var detail: String {
        switch reason {
        case .unavailable:
            return String(localized: "这个地区的 uTerm 不提供 VPN 功能")
        case .missingServer:
            return String(localized: "没有填服务器地址")
        case .missingUsername:
            return String(localized: "没有填用户名")
        case .missingCredential(let kind):
            switch kind {
            case .vpnSharedSecret: return String(localized: "没有保存共享密钥")
            case .vpnPassword: return String(localized: "没有保存密码")
            case .vpnCertificate: return String(localized: "没有导入客户端证书")
            default: return String(localized: "缺少登录凭据")
            }
        case .keychain(let message):
            return message
        case .unresolvedServer(let host):
            return String(localized: "解析不了服务器地址 \(host)")
        case .proxyFakeAddress(let host):
            return String(localized: "\(host) 被代理工具（如 Surge 的增强模式）解析成了 198.18 开头的假地址，VPN 连不上：把它加进代理的直连规则，或者服务器地址直接填 IP")
        case .unresolvedInTunnel(let host):
            return String(localized: "在 VPN 里解析不了主机名 \(host)：VPN 没有提供 DNS，或者它的 DNS 不认识这个名字")
        case .certificateImport(let error):
            switch error {
            case .wrongPassword: return String(localized: "客户端证书的密码不对")
            case .noIdentity: return String(localized: "证书文件里没有私钥（要导入带私钥的 .p12）")
            case .unsupported(let status): return String(localized: "打不开客户端证书（错误 \(String(status))）")
            }
        case .tunnel(let error):
            return Self.describe(error)
        }
    }

    static func describe(_ error: IPSecError) -> String {
        switch error {
        case .noResponse:
            return String(localized: "服务器没有回应：检查服务器地址，以及所在的网络是否放行 UDP 500 和 4500")
        case .noProposalChosen, .invalidProposalReply:
            return String(localized: "服务器不接受 uTerm 支持的加密算法")
        case .authenticationFailed:
            return String(localized: "服务器拒绝了登录：检查共享密钥、组名、用户名密码或证书")
        case .eapFailed:
            return String(localized: "用户名或密码不对")
        case .eapPasswordExpired:
            return String(localized: "密码已过期，改了密码再连")
        case .peerAuthenticationFailed:
            return String(localized: "服务器的身份验证没有通过：共享密钥和服务器上的不一致，或者连到的不是你要的服务器")
        case .peerIdentityMismatch(let expected, let actual):
            return String(localized: "服务器自称「\(actual)」，和设置里的服务器标识「\(expected)」不一致")
        case .noVirtualAddress:
            return String(localized: "服务器没有给本机分配地址（uTerm 只支持给客户端分配地址的 VPN）")
        case .trafficSelectorsUnacceptable:
            return String(localized: "服务器不接受转发全部流量的请求")
        case .notify(let code):
            return String(localized: "服务器报告错误（代码 \(String(code))）")
        case .malformed(let detail):
            return String(localized: "协商失败：\(detail)")
        case .deletedByPeer:
            return String(localized: "服务器断开了 VPN")
        case .deadPeer:
            return String(localized: "服务器不再回应，VPN 已断开")
        case .unsupportedAuthenticationMethod, .missingServerCertificate, .unsupportedEAPMethod:
            return String(localized: "服务器要求的认证方式 uTerm 不支持")
        case .serverCertificateRejected(let problem):
            if let expected = problem.expectedName {
                let names = problem.names.joined(separator: String(localized: "、", comment: "并列项之间的分隔符"))
                return String(localized: "服务器证书上的名字（\(names)）和「\(expected)」对不上")
            }
            return String(localized: "服务器证书不受信任：在 VPN 设置里点「测试连接」核对并信任它，或者导入签发它的根证书")
        }
    }
}
