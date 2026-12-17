---
name: uterm-provider
description: 照公开的 uTerm Provider 协议（版本 1）实现或排查一个 Provider：一个 HTTPS 服务，向 uTerm（macOS / iOS）列出某个账户可远程使用的设备（Mac 桌面、iOS 虚拟机、没有桌面的主机），做设备授权（P-256 请求签名、设备码、令牌刷新），发放短期会话凭据，并经 WebSocket 转送画面（framed-ws-v1：HEVC / H.264 帧）与输入（input-v1：指针、触控、键盘），提供终端（terminal-v1）、文件（files-v1：SFTP）、命令（exec-v1），以及局域网直连、打洞、中继的加密链路（Noise NNpsk0）。当用户要自己写 Provider 服务端、把已有的远程桌面 / 虚拟机平台接进 uTerm、核对签名或帧格式、或排查「添加 Provider 失败 / 目标不显示 / 画面或终端连不上 / 链路总是走网关」时使用。不用于 uTerm 自己的配对、设备组与中继（那是另一条端到端加密的链路）。
---

# 实现一个 uTerm Provider

Provider 是用户自己（或其组织）运行的网络服务：它告诉 uTerm「这个账户能远程控制哪些设备」，并为每次控制发放连接凭据。
uTerm 里内置通用客户端，macOS 与 iOS 用同一份；用户添加 Provider 只需要一个 `https://` 地址。没有官方服务器。

**协议全文在 [references/protocol.md](references/protocol.md)，动手前整份读完**：字段、状态码、关闭码都以它为准，本文只讲实现顺序、
容易错的地方和怎么自测。协议是「只加不改」的：忽略不认识的字段，不认识的枚举值按「不支持」处理。

先向用户说清一件事：Provider 的画面与输入在 Provider 一侧终结，**运行 Provider 的人看得到、也碰得到画面、输入、终端与文件**；加了第 13 节的链路，内容对中继加密，但密钥是 Provider 发的，这一点不变。
要端到端，用 uTerm 自己的配对与设备组，不需要 Provider。

## 先问清楚

- 目标是什么：Mac 的桌面（`kind: mac`，输入用 `pointer` 档）还是 iOS 虚拟机（`kind: ios-vm`，输入用 `touch` 档）。
- 画面从哪里来：服务端必须自己能出 HEVC Main 或 H.264 High 的码流（不重排帧、4 字节长度前缀的 NAL、参数集放在 `config.description`）。
  已有平台出的是别的格式（VNC、RDP、WebRTC）时，要在 Provider 一侧转码，客户端不会别的传输。
- 用户怎么登录：设备授权的「批准」一步是 Provider 自己的网页，账号体系、要不要二次确认都由 Provider 定。
- 部署在哪：地址必须是 `https://`、证书要过系统信任链（版本 1 不做证书固定）。前面有反向代理改写路径前缀时，签名要按客户端发出的原路径验。

## 实现顺序

每做完一步就能用 uTerm 验一步，不要一口气写完再连。

1. **发现**（协议第 2 节）：`GET <base>/v1/meta`，不鉴权。`protocolVersions` 要含 `1`，`transports` 要含 `framed-ws-v1`，
   否则 uTerm 在添加时就提示「需要更新的 uTerm」。
2. **请求签名**（3.1）：除 `meta` 外每个请求都要验。先把验签写成一个中间件，再写别的端点。
3. **设备授权**（3.2）：申请 → 用户在网页上批准 → 轮询换令牌 → 刷新 → 撤销。
4. **目标目录**（第 4 节）：`GET /v1/targets`，带 `ETag`，支持 `If-None-Match` 答 304。
5. **会话**（第 5 节）：打开、续、结束；可选的解锁动作。
6. **画面**（第 6 节）：WebSocket，客户端先发 `start`，服务端发 `hello` → `config` → 画面帧。
7. **输入**（第 7 节）：另一条 WebSocket，同一份凭据。
8. **错误**（第 8 节）：HTTP 错误体统一成 `{"code": "…", "message": "…"}`。
9. **终端、文件、命令**（第 10–12 节）：各是一条 WebSocket，凭据与会话照旧。目标的 `features` 列出来客户端才会要。
   文件最省事：把二进制消息直接接到一个 `sftp-server` 进程的标准输入输出上。
10. **链路**（第 13 节，可选）：目标上（或旁边）有一个能直接连到的进程时才值得做。先做 `tcp`，再做 `relay-ws`，最后 `ice`。

只想先看到画面的最小集合：1–6，目录里 `privilege` 给 `view`、会话应答不带 `input`。
只想给服务器开终端的最小集合：1–5、8、9，`kind` 用 `host`，`features` 列 `terminal`（再加 `files`、`exec`），不用碰画面与编码。

**有一份能跑的参考实现**：uTerm 源码仓库的 `provider-testserver/`（Go，只供测试，不要部署）实现了控制面、第 10–13 节的全部通道与走法，
没把握的地方对着它看，链路那几个包可以移植。

## 请求签名怎么验

被签名的是 UTF-8 文本，字段用 `\n` 连接、结尾没有换行：方法（大写）、路径、请求体 SHA-256（小写十六进制）、`deviceId`、
`tokenId`（没有时是空行）、`timestamp`、`nonce`，带 `Idempotency-Key` 头时再加一行 `idempotency-key:<值>`。

公钥是 X9.63 未压缩点（65 字节）的 base64，签名是 ECDSA over SHA-256 的 ASN.1 DER 再 base64。Python 里：

```python
import base64, hashlib
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import ec

def verify(public_key_b64, signature_b64, method, path, body, device_id, token_id, timestamp, nonce, idempotency_key=None):
    lines = [method.upper(), path, hashlib.sha256(body).hexdigest(), device_id, token_id or "", timestamp, nonce]
    if idempotency_key is not None:
        lines.append("idempotency-key:" + idempotency_key)
    key = ec.EllipticCurvePublicKey.from_encoded_point(ec.SECP256R1(), base64.b64decode(public_key_b64))
    # 验不过会抛 InvalidSignature
    key.verify(base64.b64decode(signature_b64), "\n".join(lines).encode(), ec.ECDSA(hashes.SHA256()))
```

Go 用 `ecdsa.VerifyASN1`，Node 用 `crypto.verify('sha256', …, {key, dsaEncoding: 'der'})`。验签之外还要做：

- `UTerm-Timestamp` 与服务器时钟相差超过 120 秒即拒绝。
- `UTerm-Nonce` 记 5 分钟，重复即拒绝。
- 路径按**收到的转义形式原样**取，含 `<base>` 的路径前缀。没有请求体时摘要是空串的 SHA-256。
- 申请与换令牌这两个请求还没有令牌：不带 `UTerm-Token-Id`，签名文本里那一行是空的，公钥取请求体里的（申请）或申请时登记的（换令牌）。
- 签名或令牌不被接受一律答 401 `DEVICE_AUTH_INVALID`。

## 容易错的地方

**授权与令牌**

- 换令牌与刷新都带 `Idempotency-Key`，客户端丢了应答会用同一个键重发：必须仍然给出一对可用的令牌（同一对或新发一对都行），
  刷新的重发至少认 10 分钟。做成「用过即废」会把设备锁在外面。
- 还没批准答 428 `AUTHORIZATION_PENDING`，拒绝答 403 `AUTHORIZATION_DENIED`，过期答 410 `AUTHORIZATION_EXPIRED`。
- 批准页要显示 `userCode` 让用户和 uTerm 里显示的核对，并显示设备名。
- 时间写 RFC 3339 的 UTC，秒带不带小数都可以。

**目录**

- 目录要给全。某个目标暂时用不了，用 `availability` 说明，**不要从目录里拿掉**：答回的目录里没有它，uTerm 就不再显示它。
- 目录是最少信息的：不出地址、端口、凭据。`id` 对客户端不透明，同一个目标的 `id` 不能变。
- `features` 决定客户端显示哪些控件、发哪些输入；没有输入类 `features` 或只有 `view` 权限时，会话应答里不给 `input`。

**会话与凭据**

- `screen.url`、`input.url` 必须是 `wss://`，主机可以和 `<base>` 不同。凭据只放在 `subprotocols` 里：客户端把它原样作为
  `Sec-WebSocket-Protocol` 提出，**服务端要选中第一项**，否则客户端按打开失败处理。凭据不要进 URL，不要写日志。
- 客户端打开 WebSocket 时不带 Cookie、`Authorization`、`Origin`：别按 `Origin` 拦。
- 每次打开与续都重新判定账户、设备、权限是否仍然有效；凭据过期后一段时间没等到续，就把会话记为结束，之后的续答 404 `SESSION_NOT_FOUND`。

**画面**

- 帧头 16 字节、全部大端；`seq` 从 1 起只给画面帧编号，非画面帧为 0。
- 每个 `config` 之后的第一帧必须是关键帧；源尺寸变了或 `resize` 生效就发新的 `config`（`epoch` 加 1）。
- 参数集只放在 `config.description`（hvcC / avcC 的 base64），`video` 的负载里不带。
- 要按确认窗口流控：未确认的帧数到了 `window` 就停止取帧，确认到了直接续上。不做流控，慢网络上延迟会越积越多。
- 画面不变时不发帧，但每秒仍发一个 `stats`；客户端 10 秒收不到任何消息就当断了。
- 结束时先发 `{"t":"unavailable","code":…}` 再用对应的关闭码关闭。**客户端按关闭码决定重不重连**（6.5 的表），关闭码给错，
  客户端要么死循环重连、要么不该停的时候停下。

**输入**

- 坐标是摆正后画面上的 0..1。键是 `KeyboardEvent.code`（键位，不是字符），修饰键也是普通的键，服务端自己记着哪些按着。
- 连接断开时服务端要放开这条连接按着的所有键与按钮，否则目标上会留下卡住的修饰键。
- 输入通道的拒绝发生在握手阶段，用 HTTP 状态码（401 / 403 / 429 / 5xx）。

**终端、文件、命令**

- 这三样等于把目标上的账户交出去：单独授权，别跟着「能看屏幕」一起给；日志里不记命令正文、输入输出与文件内容。
- 终端的输出按字节编号。断开不等于结束：留着终端和最近至少 1 MiB 的输出，按 `from` 补发，`hello` 里的 `offset` / `end` 要准，
  差一个字节屏幕就会重或缺。断开期间自己结束的终端，剩下的输出和退出码也要留到接回。
- 终端、命令都要有自己的进程组，用干净的环境起，别把服务端自己的环境变量漏进去。命令的连接断了要收掉整个进程组。
- `exit` 在输出全部发完之后才发；后台进程还占着输出时最多再等 2 秒。
- 给命令通道的连接寿命要长得多：断了接不回来，跑到一半的命令会被掐掉。

**链路**

- `secret` 每个会话一份，只给客户端与端点。端点离线验票的话，让 `ticket` 自己带上期限与权限并带 MAC，靠 `RENEW` 续期。
- 握手的 `prologue` 是开头那几个字节原样（含 `ticket`）；传输消息的 nonce 是小端（Noise 规定），打洞数据报的是大端。
- 开头不对、`ticket` 不认识、解不开，一律不作声地断开；收到第一条传输消息之前什么都不做。
- 流控按通道算；没收完的消息边收边还余量，收完的等上层取走再还，否则要么大消息卡死，要么内存没边。
- 打洞的端点只拿物理网卡的地址作候选（13.5），并且必须发接收报告。KCP 自己没有拥塞控制，发送节奏要自己管。
- 局域网端口谁都连得到：限制未认证连接的总数与每个来源的数量，5 秒不握手就断。

## 自测

1. `curl -s <base>/v1/meta` 能拿到合法的 JSON。
2. 在 uTerm 里添加：macOS 是欢迎窗口侧栏「Provider」页的「+」，iOS 是底部「Provider」标签；或者打开
   `uterm://provider?v=1&u=<base 的百分号编码>`（做成二维码可以给手机扫）。添加会依次走 `meta`、申请、打开批准页、轮询换令牌。
   在哪一步失败，就对照那一步的应答体、状态码与签名文本。
3. 添加成功后目标应当出现在 Provider 页；不出现时看 `GET /v1/targets` 的应答和 `ETag` / 304 的处理。
4. 点目标打开屏幕：先是会话，再是画面的 WebSocket。停在「正在连接」多半是子协议没选中第一项、`start` 之后没发 `hello`，
   或第一帧不是关键帧。
5. 有输入权限时试指针、键盘（含修饰键组合）、断开重连后有没有卡住的键。
6. 有终端、文件时：开一个终端跑 `top`，断网几秒再恢复，画面要接得上、不重不缺；传一个几百 MB 的文件核对 sha256；
   macOS 上还能用 `utermctl hosts` / `run` / `sftp` / `terminal open` 直接对目标跑，和 SSH 主机一样的写法。
   做了链路时，把目标与客户端放在同一局域网、不同网络、只能走中继三种情形各试一次。
7. 故意试几条失败路径：令牌过期后刷新、撤销设备后请求答 401、会话凭据过期后重连、把目标标成 `unavailable`。

手里有 uTerm 源码（公开仓库 `uozi-tech/uTerm`）时，还可以用客户端自己的互通用例对着在跑的 Provider 走一遍控制面：
`uTermTests/Core/Provider/ProviderInteropTests.swift`，文件头写了怎么把地址喂给它。客户端的实现在 `uTerm/Core/Provider/`，
终端、文件、链路的互通用例是同目录的
`ProviderChannelInteropTests` 与 `ProviderLinkInteropTests`。对协议有疑问时以协议文档为准，文档没写清的再看客户端怎么做。

## 给用户交代什么

- 实现了协议的哪些部分、哪些没做（例如只看不控、没有解锁、只支持 H.264）。
- 哪些路径实际连 uTerm 跑过，哪些只是照文档写的。
- 部署时要注意的：证书、反向代理的路径前缀与 WebSocket 子协议透传、服务器时钟（签名的 120 秒窗口）。
- 协议文档目前是草案，跑通之前可能还会改；发现文档和客户端行为对不上时，把差异报给用户，不要自己猜一边。
