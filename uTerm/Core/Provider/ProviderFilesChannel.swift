import Foundation
import NIOCore
import NIOPosix
import USSHKit

/// 把一条通道（消息有边界的 `ProviderSocket`）接成一条以 `ByteBuffer` 收发字节流的 NIO `Channel`，好让 uAppKit 的
/// `SFTPClient.start(on:)` 直接跑在 Provider 的文件通道（协议第 11 节）上。
///
/// 做法是一对本机 socket（`socketpair`）：一头交给 NIO 当普通的已连接 socket（SFTP 挂在它上面），另一头也由 NIO 包成
/// `NIOAsyncChannel`，两个任务在它和通道之间搬字节：
/// - **背压**：两个方向都是等着写完才读下一块（`NIOAsyncChannelOutboundWriter` 在对面不可写时挂起、入站序列有水位），
///   内核里的缓冲加 NIO 的水位就是全部的在途数据，内存有界。SFTP 的大批 WRITE 在对面窗口用完时排在它自己的 backlog 里。
/// - **关闭双向传导**：通道没了 → 往 SFTP 那头发 EOF，SFTP 通道关闭、在途请求以 `connectionClosed` 失败；
///   SFTP 关了（`SFTPClient.close()`）→ 这头读到 EOF → 关掉通道。
/// - **fd**：socketpair 的两头建好就交给 NIO，由它的通道关掉；任一头没交出去之前失败就自己关。
nonisolated enum ProviderSocketBridge {
    /// 发出去的一条消息至多这么大（第 11 节：256 KiB）。
    static let maxMessageBytes = 256 * 1024
    /// 本机 socket 两头的内核缓冲。默认只有 8 KiB，大文件要来回几万次系统调用。
    static let kernelBufferBytes: Int32 = 256 * 1024

    /// 返回接好的那条 NIO 通道（pipeline 是空的）。在 SFTP 装上之前对方不会说话（SFTP 是客户端先发 INIT），所以不会丢字节。
    static func channel(over socket: any ProviderSocket, group: any EventLoopGroup = MultiThreadedEventLoopGroup.singleton)
        async throws -> any Channel {
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
            let code = errno
            socket.close()
            throw IOError(errnoCode: code, reason: "socketpair")
        }
        for fd in fds { prepare(fd) }

        let channel: any Channel
        do {
            channel = try await ClientBootstrap(group: group).withConnectedSocket(fds[0]).get()
        } catch {
            // fds[0] 已经交给 NIO（它在建通道失败时自己关）；fds[1] 还在手上。
            Darwin.close(fds[1])
            socket.close()
            throw error
        }
        let pump: NIOAsyncChannel<ByteBuffer, ByteBuffer>
        do {
            pump = try await ClientBootstrap(group: group).withConnectedSocket(fds[1]) { channel in
                channel.eventLoop.makeCompletedFuture {
                    try NIOAsyncChannel<ByteBuffer, ByteBuffer>(
                        wrappingChannelSynchronously: channel,
                        configuration: .init(isOutboundHalfClosureEnabled: true))
                }
            }
        } catch {
            channel.close(promise: nil)
            socket.close()
            throw error
        }
        Task { await relay(pump, socket) }
        return channel
    }

    private static func prepare(_ fd: Int32) {
        var size = kernelBufferBytes
        let length = socklen_t(MemoryLayout<Int32>.size)
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &size, length)
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, length)
        // App 会起子进程（本机 shell、辅助程序），别把这对 socket 漏给它们。
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    }

    /// 两个方向各一个任务；任一个结束就把另一个也收掉，最后关掉本机这头（`executeThenClose`）。
    private static func relay(_ pump: NIOAsyncChannel<ByteBuffer, ByteBuffer>, _ socket: any ProviderSocket) async {
        try? await pump.executeThenClose { inbound, outbound in
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    // 通道 → SFTP。文本消息按第 11 节忽略。
                    while let message = try? await socket.receive() {
                        guard case .binary(let data) = message else { continue }
                        guard (try? await outbound.write(ByteBuffer(bytes: data))) != nil else { break }
                    }
                    outbound.finish()
                }
                group.addTask {
                    // SFTP → 通道。
                    do {
                        for try await var buffer in inbound {
                            while buffer.readableBytes > 0,
                                  let slice = buffer.readSlice(length: min(buffer.readableBytes, maxMessageBytes)) {
                                try await socket.send(Data(slice.readableBytesView))
                            }
                        }
                    } catch {}
                }
                await group.next()
                // 一个方向停了，整条就到此为止：关掉通道让另一头的 `receive` 返回，取消让入站序列返回。
                socket.close()
                group.cancelAll()
            }
        }
        socket.close()
    }
}

/// Provider 文件通道下面的那条连接（`SFTPSession` 用）。`exec` 另开命令通道；目标没有命令通道时抛
/// `ProviderChannelError.execUnavailable`（同 `SFTPProviding.exec` 的契约：调用方按失败处理，界面上不给那几个靠命令做的功能）。
nonisolated struct ProviderFilesLink: SFTPSessionLink {
    let socket: any ProviderSocket
    let commands: ProviderExec?

    func exec(_ command: String) async throws -> String {
        guard let commands else { throw ProviderChannelError.execUnavailable }
        return try await commands.exec(command)
    }

    func close() async {
        socket.close()
    }

    func closeTransport() async {
        socket.close()
    }
}

extension SFTPSession {
    /// 在一条新开的 Provider 文件通道上建 SFTP 会话。每次调用各开一条（传输与浏览各用各的，第 11 节保证至少 4 条）。
    ///
    /// 不按节奏传：通道与终端不共用一条 SSH 连接；走链路（13.4）时终端在发送端排在文件前面。
    nonisolated static func open(provider opener: any ProviderChannelOpener, commands: ProviderExec?) async throws -> SFTPSession {
        let (sftp, socket) = try await opener.openChannel(.files) { socket -> (SFTPClient, any ProviderSocket) in
            do {
                let channel = try await ProviderSocketBridge.channel(over: socket)
                return (try await SFTPClient.start(on: channel), socket)
            } catch SFTPError.connectionClosed {
                // 版本应答之前通道就没了：和其它通道在 `hello` 之前断了一样处理。
                throw ProviderChannelNotReady(code: nil, notice: nil)
            }
        }
        return SFTPSession(sftp: sftp, link: ProviderFilesLink(socket: socket, commands: commands), pacesUploads: false)
    }
}
