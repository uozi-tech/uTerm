import Foundation
import USSHKit

/// 主机表单「测试连接」认证通过之后的那一步：按主机的用途开一条通道，确认真的能用。
///
/// 只认证通过还不够（服务端可能限制了会话），所以要开一条通道；但开哪种通道要看主机：
/// 「仅 SFTP」的主机（常见的是 `ForceCommand internal-sftp`、chroot 的上传账号）本来就不给 exec，
/// 拿 exec 去试必然失败，用户看到的是一句与他无关的「exec 通道失败」。这类主机只开 SFTP 子系统。
nonisolated enum HostConnectionCheck {
    static func verifyChannel(on connected: ConnectedClient, sftpOnly: Bool) async throws {
        if sftpOnly {
            let sftp = try await connected.target.openSFTP()
            await sftp.close()
        } else {
            _ = try await connected.exec("true")
        }
    }
}
