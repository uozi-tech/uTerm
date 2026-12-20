# 远控设备组（「我的设备」）架构与信任规范

> 整合自原 `remote-device-group-design.md`、`remote-cross-account-group-research.md` 与 `remote-group-trust-research.md`（历史阶段流水账见 git 历史）。

## 1. 核心模型与硬约束

- **单一服务实例**：核心模型 `Features/Remote/RemoteDeviceGroup`（`+Join` / `+Hosts` / `+Revoke` / `+LocalHost` / `+Invite`，`@Observable`，双端共用）。全 App 只能有一个 `RemoteDeviceGroupService` 单例在后台 `refresh()`；页面不得自建 `RemoteDeviceGroup`（两个实例会互相清掉待核对状态）。后台不主动生成远控身份，已有身份时补齐签名私钥。
- **签名名册**：`Core/Remote/RemoteGroupRoster` 存 iCloud 钥匙串 `com.uozi.uTerm.remote.group`，所有记录带组员 Ed25519 签名（**被控端 `uTermRemoteHost` 从不读名册**）；本机状态与私钥在 `RemoteGroupLocalStore`，名单解析在 `RemoteGroupMembership`，加入握手用 CPace（`RemoteGroupJoinCrypto` / `CPace.swift`）。
- **操作前验证本人**：移除、输码加入、离开必须走 `RemoteDeviceGroupService` 的验证入口（`remove` / `submit` / `leave` → `RemoteGroupOwnerCheck`），界面不得直接调模型同名方法（由 `RemoteGroupOwnerCheckLintTests` 强制拦截）。
- **核对码方向**：核对码永远在「做信任决定」的一端输入（设备组：组员输入、新设备显示；单机配对审批：Mac 输入、主控端显示）。
- **UI 入口**：Mac 为 `RemoteMyDevicesGroup` + `RemoteDeviceGroupPrompt`（mac-only），iOS 为 `RemoteMyDevicesScreen` + `RemoteGroupJoinHandler`；文案与连带移除勾选共享 `RemoteDeviceGroupCopy`。

## 2. 组内 Mac 开通、担保与撤销（消息 50–53）

- **自动开通（G2）**：`RemoteDeviceGroup+Hosts` 每轮发布本机配对过的 Mac（`host` 记录），并行替其他组员向在线 Mac 担保（单台 Mac 串行），写出组员签名的 `grant`（中继配置仅加密封给对象设备，`Core/Remote/RemoteGroupHostRecords`）；收到给自己的 `grant` 后交 `RemoteMacDirectory` 的 `hosts.adopt`。
- **进组的 Mac（`+LocalHost`）**：组内 Mac 直接按签名名单将组员登记为自身主控端（`RemoteHostServer+DeviceGroup`，担保者记为本机）；远控进程服务时经 XPC `groupAddController` / `groupDropController` 转入，不读名册。
- **被控端担保与连带撤销规则（`Core/Remote/RemoteVouch.swift`）**：
  - 能力 `device-vouch` / `sibling-revoke`，担保来路存在独立钥匙串账号 `peerVouches`（**不可塞进 `RemotePeer`**，否则旧远控进程重写信任表会丢字段）。
  - 同组撤销（消息 52）与设备组撤掉被移除组员时**不拉黑**（`RemoteIdentityStore.revoke(id:blocks: false)`）；Mac 主人在本机手动撤销照旧拉黑。
  - 撤销按 `RemoteVouchPolicy.cascade` 级联移除由被撤设备担保的下游（保留一台并改挂 `reanchor`，手动配对的不受影响）。
  - **资历规则**：按 Mac 信任表的 `pairedAt`，请求者只能撤自己、上游或更晚加入的设备（否则回 `not-senior`）；撤上游时保留该链最早加入者（`survivor`）；请求者可能连自己一起被撤（回执 `requesterRevoked`，组员侧暂停该 Mac 等他人重新开通）。
- **组员侧撤销（G3，`+Revoke`）**：由本机移除记录派生 `RemoteGroupLocalState.revocations`（每台 Mac 一格，**撤销优先于开通**，同一 ID 未撤完不重开），并回滚仅凭被移除组员 `grant` 收下的 Mac（`dropAdoptedHost`，不拉黑）。重装设备（同 ID 新钥匙）由认下它的组员顺手移除旧身份。

## 3. 快通道同步（局域网 + 中继信箱）

- **叠加层存储**：`Core/Remote/RemoteGroupOverlayStorage.live`（全局内存单例）：读到的名册 = 钥匙串 ∪ 快通道收到的记录。
- **同步与选路**：`RemoteGroupFastSync` 抽象线路接口 `RemoteGroupPeerLink`，`RemoteGroupFastChannel` 由 `RemoteDeviceGroupService` 随 `start`/`stop` 启停（收到新记录立即 `refresh()`，别写第二套同步）。选路优先级 `RemoteGroupLinkKind.priority`：**局域网 > 中继**；局域网在时中继不拨，局域网断开后 `onLinkClosed` 立即触发中继补拨。
  - **局域网线路（G4a）**：`RemoteGroupLANLink`（Bonjour `_uterm-group._tcp`，两端 Info.plist 均需声明）+ `RemoteGroupLANService`。
  - **中继信箱（G4b）**：`RemoteGroupRelayLink`（`RemoteGroupRelaySession`）+ `RemoteGroupRelayService`。每台设备凭默认中继成员密钥以 `host` 注册信箱（ID 由设备 ID 派生，独立本机 P-256 私钥 `RemoteGroupMailbox`），往对端信箱投递 `signal`。

## 4. 跨 Apple ID 邀请入组

- **核心文件**：`Core/Remote/RemoteGroupInvitation.swift`（`uterm://join` 链接、`RemoteGroupInviteTicket`、`RemoteGroupInviteBook`、`RemoteGroupSyncScope`、`RemoteGroupRelayPass`、`RemoteGroupRelayCredential`）与 `Features/Remote/RemoteDeviceGroup+Invite.swift`。界面：`RemoteGroupInviteViews.swift`（Mac）/`RemoteGroupInviteScreens.swift`（iOS）。
- **握手与令牌**：邀请号 = `SHA-256("uTerm device-group invite id v1" ‖ token)[:16]`（令牌本身不上线）；会话密钥混入 `HKDF-SHA256(token, salt="uTerm device-group invite v1", info="handshake")`。只有**完成握手证明持有令牌**的首台设备才能占住邀请，防止局域网旁观者抢占。
- **同步范围**：钥匙串名册设备与已验签组员同步全集；尚未入组的受邀设备与新设备眼里的邀请人**仅同步入组所需 4 种记录**（`device` / `join` / `answer` / `done`），入组后 `resync()` 补齐全集。
- **有效期与中继通行证**：邀请有效 30 分钟（仅存内存，重启作废），内含中继证书有效 1 天；新设备收到 `admit` 后收起邀请，保留临时证书直至收到正式中继通行证。有默认中继的组员为不在本机钥匙串里的组员签发 1 年期（剩 60 天重签）仅限连接自身信箱的证书，加密封存为 `pass.<对象>.<签名者>`；对方入同一 Apple ID 钥匙串或被移出组后自动收回。

## 5. 已知信任边界

- 未进组的 Mac 仍依赖「担保 + 资历」模型：若某正常组员替攻击者设备担保后成为其上游，极端场景下锚点归属存在抢先边界；已通过「操作前验证本人（`RemoteGroupOwnerCheck`）」与「引导自有 Mac 进组走签名名单」收敛日常风险。
