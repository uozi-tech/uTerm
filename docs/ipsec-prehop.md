# 前置 IPSec VPN

有的主机只能经公司或机房的 IPSec VPN 连到。主机可以选一个「前置 VPN」：连它（有跳板机时是连跳板机）之前，
uTerm 自己在用户态建一条 IPsec 隧道，SSH 的第一跳 TCP 走这条隧道。不用系统 VPN（NetworkExtension）：

- 只有 uTerm 自己的连接走隧道，别的 App 和用户自己的 VPN（Surge 等）不受影响；
- 不同 VPN 后面的主机可以同时连；
- 不用 NetworkExtension 的权限，也不在系统设置里留一份 VPN 配置。

## 分层

| 层 | 位置 | 说明 |
|---|---|---|
| 隧道 | uAppKit `UIPSecKit`（2.3.0 起） | IKEv2 / IKEv1 协商、ESP、NAT-T（一律走 UDP 4500）、lwIP 用户态 TCP/IP、隧道表（按键共用、空闲断开） |
| TCP/IP 栈 | uAppKit `CLwIP` | lwIP 2.2.1 原样拷入（BSD），`NO_SYS=1` 单线程，跑在一个 NIO EventLoop 上 |
| SSH 接口 | uAppKit `USSHKit` | `SSHEndpoint.firstHop`：第一跳的 TCP 由拨号器给（socketpair 的一端），其余照旧 |
| 设置与密钥 | `Core/Models/VPNProfile`、`Core/Persistence/VPNProfileStore`、`KeychainStore` | `@Model` 经 CloudKit 同步；共享密钥、密码、.p12 与它的密码按 VPN 的 id 存钥匙串（iCloud 钥匙串同步） |
| 建连 | `Services/VPN/VPNConnector` | `SSHClientFactory` 给第一跳挂 `VPNConnector.firstHop`；建隧道的参数在真要建时才从钥匙串读 |
| 界面 | Mac `Features/VPN/Views/`（欢迎窗口的「VPN」页、主机表单的「前置 VPN」），iOS `Screens/Settings/Library/VPN*`（设置 › 连接 › VPN、主机表单） | 表单草稿两端共用（`Features/VPN/VPNDraft`），「测试连接」是 `Services/VPN/VPNTester` |

## 协议覆盖

| 种类 | 协议 | 认证 |
|---|---|---|
| IKEv2 · 共享密钥 | IKEv2（RFC 7296） | PSK |
| IKEv2 · 用户名和密码 | IKEv2 + EAP-MSCHAPv2 | 用户名密码；服务器出示证书（系统信任 / 导入的根证书 / 确认过的指纹），或者填了选填的共享密钥时网关用它证明自己（FortiGate / FortiClient 那种拨号网关） |
| IKEv2 · 证书 | IKEv2 | 客户端证书（.p12，RSA / ECDSA，RFC 7427 签名）；服务器同上 |
| Cisco IPSec | IKEv1：有组名走 Aggressive Mode（ID = KEY_ID 组名），没有走 Main Mode | 组密码，可加 XAuth；Mode Config 取地址与 DNS |

算法（`UIPSecKit` 的 `IKEv2Proposals`、`IKEv1Session.phase1Transforms`）：
IKEv2 是 AES-GCM-128/256，或 AES-CBC-128/256 + HMAC-SHA2-256/384/512 / SHA1；PRF SHA2-256/384/512 / SHA1；
DH 19（P-256）/ 31（Curve25519）/ 20（P-384）/ 14，服务器要别的组时按 INVALID_KE 换。
IKEv1 第一阶段 AES-CBC-128/256 + SHA2-256 / SHA1，或 3DES + SHA1；DH 14 / 2。CHILD SA / IKE SA 重协商（服务器发起与自己发起）、存活检测、Cookie、INVALID_KE 都处理。

不支持：MOBIKE（网络切换时丢掉 SA 重建，靠上层重连）、隧道里的 IPv6、L2TP / PPTP / OpenVPN / WireGuard、分流
（主机的全部流量都走隧道）。IKEv1 的第一阶段到期只重建第二阶段，服务器要求重新认证第一阶段时隧道断开、下次连接重建。

## 规则

- **凭据不全一律报错，绝不退回直连**（同跳板机）。证书不受信任时报错，提示去 VPN 设置里「测试连接」确认。
- 隧道按「VPN 的 id + 设置修改时间」共用（`VPNSnapshot.tunnelKey`）：改了影响协商的设置（含密钥）就换新隧道，旧的空闲后断开；只改名字不换。
- 最后一个经隧道的连接断开 30 秒后隧道断开（`VPNConnector.idleTimeout`）。
- **一个进程一条隧道**：同一个 VPN 身份在网关上只能有一个 SA（strongSwan `uniqueids`），所以 Mac 上经 VPN 的终端
  不交给 `uterm-ssh`（保持进程）而留在 App 进程里，代价是活不过 uTerm 重启（`PaneModel`）。
- 主机列表的在线圆点（`HostReachability`）对经 VPN 的主机经隧道握手：隧道没建就先建，探完空闲 30 秒断开；同时还经跳板机的不探。
  复用的隧道握不上时换一条新的再试一次才算离线（有连接在用的隧道不动），原因记进日志（`reachability` 类别）；
  SSH 真连上了直接标在线。
- **隧道跟着它的 UDP socket 走**：iOS 挂起 App 会收走 socket，切网络时发送出错 NIO 也会关掉它。socket 一没隧道立刻结束，
  下次拨号新建（uAppKit `IPSecTunnel.socketClosed`）。App 回到前台 / Mac 睡醒时先丢掉没人用的隧道，3 秒后重探离线和陈旧的可见行
  （`HostReachabilityMonitor.resumed`）。
- 服务器域名解析到 198.18.0.0/15（Surge 等代理「增强模式」的假地址）时直接报错，IKE 发过去不会有回应。
- EAP-MSCHAPv2：先核过网关 Success 里的 `S=` 才接受 EAP-Success；`E=648` 报「密码已过期」，其余按用户名或密码不对。
  不发 INITIAL_CONTACT（拨号网关上会踢掉同一账号的其他会话，比如用户本机的 FortiClient）。
- 不往前摆：Mac 侧栏有了 VPN 才出现「VPN」，主机表单的「前置 VPN」排最后、默认收起成开关；iOS 主机表单里排最后、
  加过 VPN 才出现。更新日志、README、官网、商店介绍、命令行表格、技能文档都不提。
- 持久化名字中性：`@Model` 类是 `HostGateway`（代码里 `typealias VPNProfile`），CloudKit 里是 `CD_HostGateway`；主机上的外键
  存成 `gatewayID`（`CD_gatewayID`，代码用计算属性 `vpnID`）；钥匙串 account 后缀 `gatewaySecret` / `gatewayPassword` /
  `gatewayCertificate` / `gatewayCertificatePassword`。界面文字与二进制里的类型名照样叫 VPN。
- 局域网同步（快通道）暂不带 VPN 设置与主机的 `vpnID`，这两样只走 iCloud。

## 测试

- 单测：`VPNDraftTests`（各种类缺什么、只存用得到的密钥、改名不换隧道、删 VPN 级联）、`VPNConnectorTests`（建连参数、缺凭据报错）。
- 端到端：`VPNPrehopLiveTests`，经真 strongSwan 网关连只在内网的 sshd，四种 VPN、证书确认、隧道共用与空闲断开。
  夹具在 uAppKit 的 `Tools/ipsec-e2e`，IKE 端口要映射成 500 / 4500，跑法见用例头注释。默认跳过。
- uAppKit 自己的互通用例（`IPSecInteropTests`，16 个）另外覆盖重协商、服务器重启、16 MiB 吞吐。

## 合规

- 出口合规：IPsec 的协议是自己实现的，密码学原语来自 swift-crypto / CryptoKit、CommonCrypto 与 Security 框架，
  和 SSH 栈同一依据，iOS 的 `ITSAppUsesNonExemptEncryption` 维持 `NO`（2026-12-03 维护者定，依据见 Info.plist 注释）；
  每年仍要提交自分类报告（由维护者办）。
- App Store 审核指南 5.4 要求 VPN App 用 NEVPNManager：这里不提供设备级 VPN，只承载 uTerm 自己的 SSH 连接，审核备注里要写清楚。
- lwIP 是 BSD 许可，声明在 uAppKit 的 `THIRD_PARTY_NOTICES.md`。
