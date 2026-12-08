# 不在同一 Apple ID 下的设备怎么配对（调研，2026-12-08）

接 `docs/remote-device-group-design.md`。只是调研，没有改代码。

## 结论

- **主控端配对 Mac，本来就能跨 Apple ID**：Mac 出示邀请（二维码 / `uterm://pair` 链接，可带中继成员证书），或者在同一局域网里配对、Mac 上输码。邀请里没有任何和账号有关的东西（`RemotePairing.swift`，见 `remote-shared-pairing-research.md` §1.5）。给别人用你的 Mac、用公司账号的 iPhone 控制自己的 Mac，现在都走这条路，只是每台设备都要对每台 Mac 单独配对一次。
- **跨不过去的是设备组**：入组、组员名单、Mac 目录、开通结果都靠 iCloud 钥匙串传。快通道（局域网、中继信箱）也只认「钥匙串名册里有 `device.<id>` 的设备」。所以另一个 Apple ID 的设备看不到加入请求，也进不了快通道。关着 iCloud 钥匙串的设备也是同样的情况。
- **推荐：邀请入组**。组员出示一份入组邀请（二维码 / `uterm://join` 链接），里面放着自己的公开身份、一次性令牌和一张只能连自己信箱的中继证书。新设备凭这份邀请进快通道，然后照旧跑 CPace 6 位数核对。签名记录、组员名单、担保、撤销这些上层逻辑都不改，改的只是「谁能进快通道」和「名册记录落在哪」两处。中继服务端也不用改。

## 1. 依赖 iCloud 的环节

| 环节 | 现在怎么传 | 另一个 Apple ID 的设备 |
|---|---|---|
| 列出「你的其它设备」 | 钥匙串 `device.<id>` | 看不到 |
| 加入四趟（`join` / `answer` / `done` / `admit`） | 钥匙串，快通道加速 | 两边互相看不到 |
| 进快通道的资格 | 钥匙串名册里有 `device` 记录（`RemoteGroupFastChannel.swift:30`、`RemoteGroupLANService.swift:10`、`RemoteGroupRelayService.swift:149`） | 被拒 |
| 中继信箱 | 默认中继的成员密钥，存在 iCloud 钥匙串 | 没有这把钥匙，注册不了信箱，也拨不了别人的信箱 |
| 名册落盘 | 只落钥匙串；叠加层只在内存（`RemoteGroupOverlayStorage`，512 条，App 重启就没了） | 收到的记录留不住 |
| 担保、撤销（消息 50–53） | 远控链路 | 不受影响 |

签名、CPace、组员名单算法都不看账号，设计时就把钥匙串当成「只负责传话」的通道（§2「不变的原则」）。所以要跨 Apple ID，换掉传话通道就够了，信任模型不用动。

## 2. 可选方案

### A. 不进组，每台设备各自配对（现状）

不用改。缺点是每台 Mac 都要配一遍，组里的 Mac 也不会自动认它当主控端。别人的设备本来就应该走这条路：设备组的意思是「这些设备都是我的」，把别人的设备拉进组，等于把组里所有的 Mac 都交出去。

### B. 邀请入组（推荐，针对你自己的、但登录了另一个 Apple ID 的设备）

1. **组员出示邀请**：设置 › 远程控制 › 我的设备 ›「邀请其它 Apple ID 的设备…」，显示二维码，也可以拷贝链接。邀请包含：
   - 组员的设备 ID、X25519 公钥、Ed25519 公钥；
   - 16 字节一次性令牌，10 分钟到期；
   - 组员自己拿默认中继的根成员密钥签的证书，范围是**自己信箱的主机 ID**（`RemoteRelayConfig.certificate(for: RemoteGroupMailbox.hostID(for: 自己))`）。现在的代码就能签，中继 1.3.0 也认这种证书。有效期和配对邀请一样是 1 天。
2. **新设备打开邀请**：凭令牌连邀请人。在同一局域网时走 Bonjour，否则拿那张证书以 client 身份拨邀请人的信箱。握手时带上 `HMAC(令牌, 用途 ‖ 新设备两把公钥)`，做法和配对邀请的 `pairingProof` 一样。
3. **照旧核对 6 位数**：新设备显示数字，邀请人输入，CPace 协议一字不改。只是 `join` / `answer` / `done` 只走快通道，不写钥匙串。
4. **进组之后**：
   - 进快通道的资格改成「钥匙串名册里有 `device` 记录，**或者**是当前组员（有我认的签名 `admit`）」。这样跨账号的组员进组后可以一直同步。
   - 收到的名册记录要能长期保存：跨账号组员那一侧的钥匙串里根本没有这些记录。
   - 跨账号组员没有根成员密钥，所以不能开自己的信箱，只能去拨别人的。组员给它签发「只能连我信箱」的证书，封进一条新记录（做法同 `grant`），续期规则沿用成员证书的。

为什么还要核对 6 位数：链接可能经聊天工具发出去，令牌会泄露。令牌只决定「能不能进快通道发起加入」，最后进不进组仍然靠屏幕上的数字。同一 Wi-Fi 上的陌生人没有令牌，弹不出输码框，这一点和现在一样。

**要定的设计点**

- **名册存在哪**。有两种做法：
  - (a) 收到的记录写进本机的钥匙串名册。这样跨账号的设备会把记录同步给它自己 Apple ID 下的其它设备，那一侧也能顺带进组。但两侧都会持有同一个 account，删除的时候两边都要删，墓碑要改成能落盘。
  - (b) 收到的记录只存在本机（`RemoteSecretStorage`，ThisDeviceOnly），另一侧的每台设备都要各自凭邀请进组。
  - 倾向 (b)：改动小，删除只有一个来源，也和「每台设备进组都要你亲手核对一次」一致。
- **同步要有一座桥**：两侧之间只有快通道相连，至少要有一个组员和跨账号设备同时在线，名单才会更新。移除跨账号设备时，向 Mac 撤销不受影响（组员直接走消息 52）；但它本机要等到下次连上，才会显示「已被移出」。
- **「你的其它设备」列表**：跨账号设备不出现在这里，只能通过邀请加入。邀请人那边在弹出的输码框里写清楚「通过邀请加入」。
- **iCloud 钥匙串关着的设备**也能用这条路，提示文案可以合并成一句：「不在同一 Apple ID、或者没开 iCloud 钥匙串时，用邀请加入」。

**改动范围（粗估）**

- 邀请编解码 + 令牌证明：约 150 行，可参照 `RemotePairingInvitation`。
- 快通道入口规则（局域网 + 中继两处）+ 令牌握手：约 200 行。
- 名册持久层（方案 (b)）+ 叠加层接入：约 150 行。
- 信箱证书记录、签发和续期：约 150 行。
- 两端界面（出示二维码、扫码 / 粘贴链接、`uterm://join`）+ 多语言文案。
- 测试：内存假中继覆盖跨账号入组、令牌过期或重放、错码作废、移除后断开快通道；`make test-relay-e2e` 加一例。
- 协议：全是新增。旧版本不认 `uterm://join`，局域网握手看不认识的令牌也只会拒绝，不影响已有设备。

### C. CloudKit 共享区（CKShare）

建一个共享 zone，用系统的共享界面邀请对方 Apple ID 接受，名册记录写在 zone 里。

- 好处：离线也能送达，不需要「桥」。
- 坏处：
  - 要新增 record type 并部署到 Production（见 CLAUDE.md「CloudKit schema」：漏部署会让整条同步停掉）；
  - 两边都得登录 iCloud；
  - 接受共享的系统流程在 Mac 和 iPhone 上并不顺；
  - 延迟要靠推送，不比钥匙串快；
  - 共享区的成员名单是 Apple 管的，和组员名单是两套，还要处理退出共享。
- 判断：代价比 B 大，好处只有离线送达这一条。B 跑起来以后，确实需要再考虑。

### D. iCloud 钥匙串的共享密码组

iOS 17 / macOS 14 起，「密码」App 可以和别人共享一组密码。苹果公开的钥匙串共享机制（access group）只能在同一个开发者团队的 App 之间用。这次没查到第三方 App 写入共享密码组的接口，按「用不了」处理。

## 3. 建议

1. 别人的设备：继续用 A（Mac 邀请配对），不进组。
2. 你自己、但登录了另一个 Apple ID 的设备：做 B，名册按 (b) 存在本机。
3. C 等 B 上线后，确实遇到「两侧长期没有同时在线的设备」再说。

## 参考

- [Sharing access to keychain items among a collection of apps](https://developer.apple.com/tutorials/data/documentation/security/sharing-access-to-keychain-items-among-a-collection-of-apps.md)
- [kSecAttrAccessGroup](https://developer.apple.com/documentation/security/ksecattraccessgroup.md)

## 4. 落地（2026-12-08，方案 B）

### 文件

- `uTerm/Core/Remote/RemoteGroupInvitation.swift`：邀请（`RemoteGroupInvitation`，`uterm://join` 链接）、新设备手里的邀请
  （`RemoteGroupInviteTicket`）、组员发出去的邀请（`RemoteGroupInviteBook`，只在内存）、线路的同步范围（`RemoteGroupSyncScope`）、
  中继通行证（`RemoteGroupRelayPass`，名册新记录 `pass`）、只拨的中继线路（`RemoteGroupRelayCredential`）。
- `uTerm/Features/Remote/RemoteDeviceGroup+Invite.swift`：出示邀请、凭邀请加入、邀请什么时候收起、发与收通行证。
- 握手：`RemoteGroupLANLink.swift`（hello 多带 `invite` 与 `device`）、`RemoteGroupRelayLink.swift`（新盒子 `invite`）。
- 线路：`RemoteGroupLANService`（拿着邀请时由本机先连邀请人）、`RemoteGroupRelayService`（`Options.dialOnly`：凭证书只拨，
  不开信箱；信箱收 `invite` 时查邀请簿）、`RemoteGroupFastSync`（按线路的同步范围收发，`resync()`）、`RemoteGroupFastChannel`
  （谁能进、同步什么，`update(members:invitations:credentials:)`，每张证书一个只拨的中继服务）。
- 界面：Mac `Features/Settings/Views/RemoteGroupInviteViews.swift`（mac-only），iOS `uTermMobile/Screens/Remote/RemoteGroupInviteScreens.swift`；
  `uterm://join` 在 Mac 由 `UTermLifecycleDelegate.openGroupInvitation` 接（开设置的「远程控制」），iOS 由根视图上的
  `RemoteGroupInviteLinkHandler` 接。

### 握手

- 邀请号 = SHA-256(`"uTerm device-group invite id v1"` ‖ 令牌) 的前 16 字节，令牌本身不上线。
- 混进会话密钥的秘密 = HKDF-SHA256(令牌, salt `"uTerm device-group invite v1"`, info `"handshake"`)，接在 X25519 共享秘密后面
  一起进 HKDF，HKDF 的 info 多一个 `invite` 标记。没有令牌的一方算不出密钥、过不了证明帧。
- 发起方（新设备）报邀请号与自己的整份条目；接受方只按邀请认（带了邀请号就不再按名册认），邀请簿里找不到、过期了、被别的设备
  占住了一律拒绝。第一台凭邀请**握手做完**（证明了手里有令牌）的设备按设备 ID 与两把钥匙占住它，之后同一台断了重连照样能用；只看到邀请号（局域网上是明文）、算不出密钥的连接占不住，不能借此把真正的新设备挡在外面。
- 老版本不认 `invite` 键和 `invite` 盒子：凭邀请的连接被拒，已有设备之间不受影响。

### 谁能进、同步什么

- 能进快通道：钥匙串名册里登记过的设备（同以前）、本机认的组员（签名验过的，跨账号的组员在这里）、本机拿着邀请时的邀请人，
  另加凭本机发出去的邀请连进来的设备。
- 钥匙串名册里登记过、或是组员的对端：全集。其余（还没进组的凭邀请设备、新设备眼里的邀请人）：只同步加入要用的四种记录
  （新设备的 `device` / `join`、给它的 `answer`、它回的 `done`）。所以令牌被截走的人看不到名单、Mac 目录、开通结果。
- 组员一变就 `resync()`，下一次 `sync` 补齐全集。

### 邀请的有效期

- 邀请 30 分钟，带的中继证书 1 天（`RemoteRelayConfig.invitationCertificateLifetime`）。邀请簿只在内存，App 重开就作废。
- 新设备进组、而且看到组员签的、认本机这次加入的 `admit` 之后收起邀请，之后按组员身份连。邀请里的证书（不带邀请）留着，
  直到邀请人的通行证到了或证书过期：不然中继这条在通行证送到之前就断了，通行证也就送不过来（只在内存）。

### 中继通行证

- 有默认中继（成员密钥）的组员，给每台钥匙串名册里看不到的组员签一张只能连自己信箱的证书（1 年，剩 60 天重签，换了中继重签），
  封给对方（`RemoteGroupRelaySeal`，附加数据绑签名者、对象、签名者信箱的主机 ID），写成 `pass.<对象>.<签名者>`。
  对方在本机钥匙串里出现了（之后登了同一个 Apple ID）、或不再是组员，就删掉。
- 对象设备收下组员签的、打得开的、证书确实只能连签名者信箱的，交给快通道，每张证书一个只拨的中继服务。本机的默认中继和通行证
  是同一台中继时不用通行证（主中继本来就拨得到）。
- 证书没有吊销：被移除的设备凭它只能连到那台组员的信箱，握手时组员已经不认它（不在名册、不是组员），拨不进来。

### 与第 2 节不同、或第 2 节没说的地方

- 名册没有另做持久层（第 2 节倾向的 (b)）：收到的记录仍只进叠加层（内存）。本机认的组员、移除记录本来就存在本机，
  App 重开后快通道连上就补齐，所以没加。
- 邀请有效期定为 30 分钟（第 2 节写 10 分钟）：链接常经聊天工具转发，10 分钟太紧；进不进组仍看 6 位数。
- 出示邀请的入口在「我的设备」的「其他 Apple ID 的设备」一组里，没进组的设备也能出示（它就是组里的第一台）。

### 测试

- `RemoteGroupLANLinkTests` 加 1 例：只知道邀请号、没有令牌，Mac 回了 hello 但证明帧过不了，邀请没被占住。
- `RemoteGroupInvitationTests`（12）：链接来回、证书不是邀请人信箱的丢掉、根密钥不进链接、坏链接；邀请簿占住、过期、收回、上限；
  同步范围；通行证签名、篡改、只有对象打得开、证书范围不对打不开；中继 `invite` 盒子；令牌改变会话密钥。
- `RemoteGroupInviteJoinTests`（8）：两台各自一份钥匙串、什么都不同步，经真的局域网回环凭邀请进组，进组前只同步加入的记录、
  进组后全集，断开后不凭邀请按组员重连；邀请被占住后别的设备进不来；伪造令牌、没有邀请的都连不上；过期、自己的邀请被拒；
  取消即收起；经假中继凭邀请证书进组、通行证到了改凭通行证、不重复发；对象进了本机钥匙串后收回通行证。
- 没做：真机上两个 Apple ID 的走查、经真中继的端到端（`make test-relay-e2e` 没加用例）。
