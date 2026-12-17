# uterm-provider-testserver

只照 `docs/provider-protocol-v1.md` 写的参考 Provider，用来证明协议写得清楚、并和 uTerm 的 Swift 客户端做互通测试。
**只用于测试，不要部署**：批准页不登录（谁打开都能批准），`-auto-approve` 时谁都能拿到令牌；终端与命令就是本机的 shell；
状态全在内存里。

实现了：控制面（meta、设备授权与批准页、请求签名、幂等、目录 ETag、会话开 / 续 / 结束、`/ice`）；网关（每通道一条
WebSocket）；`terminal-v1`、`files-v1`（进程内 SFTP，可用 `-root` 限定根目录，或 `-sftp-server` 接系统的 sftp-server）、
`exec-v1`；`screen` 只在给了 `-screen-fixture` 时有（回放录好的帧，不编码），`input` 只核对消息；第 13 节的链路
（Noise_NNpsk0、复用、流控、保活）与四种走法 `tcp`、`relay-ws`（自带一个极简中继）、`relay-uterm`（注册到一台真的
uterm-relay）、`ice`（pion/ice + KCP）。

```sh
GOWORK=off go run ./cmd/uterm-provider-testserver -auto-approve -link-tcp :0 -link-relay-ws 127.0.0.1:0 -link-ice
GOWORK=off go run ./cmd/uterm-provider-testserver -h        # 全部开关
```

- `-no-gateway`：不给各通道的 `url`，只能走链路。`-no-links`：像不认识 `links` 的老 Provider。
- `-link-ticket-only`：端点只靠 ticket 知道会话的期限（不理控制面的续与结束），客户端不发 `RENEW` 时链路在期限加
  `-link-ticket-grace` 之后以 4401 断开。每次续会话都发新的 ticket。
- `-link-relay-uterm <file>`：`uterm-relay config` 打出的配置，端点以随机的主机 ID 注册上去。
- `-ready-file <file>`：监听好之后写 `{"base": …}`，脚本靠它拿地址。
- 测试用的控制口（不属于协议）：`POST <base>/test/drop/<通道名>` 以 1011 掐断这种通道此刻开着的全部连接（终端留着等人接回），
  `GET <base>/test/terminals` 列出还在的终端编号。互通用例靠它们从外面断网、核对关掉的终端真被收掉了。
- 目录里有三个目标：`shell`（终端、文件、命令）、`readonly`（只读文件）、`parked`（一直不可用）；给了录像再加一台 `display`（`mac`）。

录像目录：`config.json` 是 6.2 的 `config` 负载，帧是 `*.au`（4 字节长度前缀的 NAL 单元），关键帧的文件名以 `.key.au` 结尾，按文件名排序循环回放。

测试：`make test-provider-server`（Go 自测），`make test-provider-e2e`（和 Swift 客户端的互通，见 `scripts/test-provider-e2e.sh`）。

依赖：coder/websocket（ISC）、creack/pty（MIT）、flynn/noise（BSD-3）、pion/ice 与 pion/stun（MIT）、pkg/sftp（BSD-2）、
xtaci/kcp-go（MIT，只用它的 `KCP` 对象）、golang.org/x/crypto 与 x/sys（BSD-3）。kcp-go 会连带拉进 juju/ratelimit
（LGPL-3.0 加静态链接例外）：这个测试工具不分发，接受；把 `internal/ice` 搬进要分发的程序时要重新看这一条。

`internal/msg`、`internal/channel`、`internal/link`、`internal/ice` 不依赖本目录的其他包（`msg` 不依赖任何第三方库），
可以整包拷走；WebSocket 的适配在 `internal/wsmsg`（coder/websocket），换库时只换它。
