import Foundation
import UniformTypeIdentifiers

/// 表单里导入证书文件（两端共用）：文件选择器给的是沙盒外的 URL，读之前要开安全作用域。
nonisolated enum VPNCertificateFile {
    /// 客户端证书（.p12 / .pfx）。
    static let clientTypes: [UTType] = [.pkcs12] + ["pfx"].compactMap { UTType(filenameExtension: $0) }
    /// 根 CA（DER 或 PEM）。
    static let authorityTypes: [UTType] = [.x509Certificate]
        + ["pem", "crt", "cer", "der"].compactMap { UTType(filenameExtension: $0) }

    enum ReadError: LocalizedError {
        case unreadable(String)
        case notCertificate

        var errorDescription: String? {
            switch self {
            case .unreadable(let detail): String(localized: "读不了这个文件：\(detail)")
            case .notCertificate: String(localized: "这个文件不是证书（要 DER 或 PEM 格式的 X.509 证书）")
            }
        }
    }

    static func read(_ url: URL) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            return try Data(contentsOf: url)
        } catch {
            throw ReadError.unreadable(FriendlyError.describe(error))
        }
    }

    /// 读根 CA，转成 DER。
    static func readAuthority(_ url: URL) throws -> Data {
        guard let der = VPNCertificateSummary.der(fromCertificateFile: try read(url)) else { throw ReadError.notCertificate }
        return der
    }
}
