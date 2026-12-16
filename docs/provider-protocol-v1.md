# uTerm Provider 协议，版本 1

**状态**（2026-12-14）：草案。数据面里的 `framed-ws-v1` 与 `input-v1` 的 `pointer` 档取自一套已经在运行的实现，字节上不改；控制面（发现、设备授权、目录、会话）与 `input-v1` 的 `touch` 档是新写的。uTerm 这一侧的客户端已经写出来（`uTerm/Core/Provider`，单测覆盖），请求签名与一个 Provider 实现双向核对过，画面的解码用真机录下的样本核对过；**客户端与 Provider 还没有连在一起跑过**。跑通之前，发现要改的地方直接改这份文档；跑通之后冻结，此后只加不改。

Provider 是一个网络服务，它告诉 uTerm「这个账户能远程控制哪些设备」，并为每次控制发放连接凭据。uTerm 里内置一个通用客户端，macOS 与 iOS 用同一份；添加 Provider 只需要一个地址。Provider 由用户自己或用户所在的组织运行，没有官方服务器。

这条路和 uTerm 自己的远控链路（配对、设备组、中继，见 `relay/PROTOCOL.md`）是两回事：

- 自己的链路在两台设备之间端到端加密，中继看不到内容。
- Provider 的画面与输入在 Provider 一侧终结。**运行 Provider 的人看得到画面与输入**，添加一个 Provider 等于信任它的运营者。界面在添加时要说清这一点。

## 1. 约定

- `<base>` 是用户添加的 Provider 地址，必须是 `https://`，可以带路径前缀，结尾不带 `/`。下文的路径都接在它后面。
- 证书按系统信任链校验，版本 1 不做证书固定。
- 请求体与应答体都是 UTF-8 的 JSON，时间是 RFC 3339 的 UTC 时刻，字段名用小驼峰。秒可以带小数、位数不定（`2026-12-14T08:10:00.123456789Z`），接收方两种都要收。
- **只加不改**：接收方忽略不认识的字段、不认识的枚举值按「不支持」处理。加字段不升版本；改字段的含义、删字段、改必填，都要换成 `/v2` 路径。
- 客户端在每个请求上带 `Accept-Language`。Provider 可以按它给出 `message`、`reason` 这类给人看的文字，也可以只给一种语言；客户端对认识的 `code` 用自己的翻译，这些文字只作补充。
- 版本 1 的端点都不带查询串。

## 2. 发现

`GET <base>/v1/meta`，不鉴权。

```json
{
  "name": "Example Fleet",
  "protocolVersions": [1],
  "transports": ["framed-ws-v1"],
  "targetKinds": ["mac", "ios-vm"]
}
```

- `name`：给人看的名字，客户端用它作这个 Provider 账户的默认显示名。
- `protocolVersions` 里没有 1、或 `transports` 里没有客户端会的传输时，客户端在添加时就说「这个 Provider 需要更新的 uTerm」，不留到连接时。

添加入口有两个：在设置里填地址；或打开链接 `uterm://provider?v=1&u=<base，百分号编码>`（Provider 的网页可以把它做成二维码给手机扫）。打开链接只是把地址填好，客户端要显示主机名并等用户确认，之后才取 `meta`、开始设备授权。macOS 上 Provider 自己的命令行工具也可以调 `utermctl provider add <base>`：效果与打开链接相同，另外会等到批准完成并把结果交回。

## 3. 设备授权

每个 Provider 账户在每台设备上各有一把密钥，不随 iCloud 同步，不在 Provider 之间共用：

- 密钥是 P-256，生成在安全隔区里（`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`）。没有安全隔区的环境（模拟器）退回钥匙串里的软件密钥。
- `deviceId` 是客户端为这个账户生成的随机 UUID，至多 100 字节。
- 公钥是 X9.63 未压缩点（65 字节，`04‖X‖Y`）的 base64（标准字母表，带填充），也就是 `SecKeyCopyExternalRepresentation` 的原样输出。
- 签名是 ECDSA over SHA-256，ASN.1 DER，再 base64（标准字母表，带填充），也就是 `.ecdsaSignatureMessageX962SHA256`。

### 3.1 请求签名

除 `meta` 外，每个请求都带这几个头：

| 头 | 含义 |
|---|---|
| `UTerm-Device-Id` | `deviceId` |
| `UTerm-Token-Id` | 换到令牌时得到的 `tokenId`；还没有令牌时（3.2 的前两个请求）不带 |
| `UTerm-Timestamp` | Unix 秒，十进制。与 Provider 的时钟相差超过 120 秒即拒绝 |
| `UTerm-Nonce` | 每个请求一个新的随机串（至少 16 字节随机数的 base64url）。Provider 记 5 分钟，重复即拒绝 |
| `UTerm-Signature` | 对下面这段文本的签名 |
| `UTerm-Client-Version` | 可选，uTerm 的版本号。不在签名里，Provider 只拿它作诊断 |

被签名的是 UTF-8 文本，字段用 `\n` 连接，结尾没有换行：

```text
<方法，大写>
<路径>
<请求体的 SHA-256，小写十六进制>
<deviceId>
<tokenId，没有时为空行>
<timestamp>
<nonce>
idempotency-key:<Idempotency-Key 的值>
```

- 最后一行只在请求带 `Idempotency-Key` 头时才有。
- 路径是请求 URL 的路径部分，含 `<base>` 的路径前缀，按发出去的转义形式原样取。Provider 前面的反向代理改写了路径前缀的话，Provider 要按客户端发出的那个路径验。
- 没有请求体时，摘要是空串的 SHA-256。
- 以后的版本如果有带查询串的端点，路径后接 `?` 与查询串：键按字典序、同键的值按字典序，`application/x-www-form-urlencoded` 编码。

### 3.2 流程

1. **申请。** `POST <base>/v1/device/authorizations`，用新密钥签名（证明持有私钥），不带令牌：

   ```json
   {"deviceId": "…", "deviceName": "Alice 的 iPhone", "publicKey": "…", "platform": "ios", "appVersion": "3.2.0"}
   ```

   `platform` 取 `macos` 或 `ios`。应答 201：

   ```json
   {
     "deviceCode": "…",
     "userCode": "ABCD-2345",
     "verificationUri": "https://provider.example.com/authorize",
     "verificationUriComplete": "https://provider.example.com/authorize?user_code=ABCD-2345",
     "expiresAt": "2026-12-14T08:10:00Z",
     "intervalSeconds": 5
   }
   ```

2. **批准。** 客户端在系统浏览器里打开 `verificationUriComplete`，同时显示 `userCode` 供用户核对。用户在 Provider 的网页上登录并批准这台设备；怎么登录、要不要更强的确认，是 Provider 的事。

3. **换令牌。** 客户端每 `intervalSeconds` 秒 `POST <base>/v1/device/token`，请求体 `{"deviceCode": "…"}`，同样用这把密钥签名、不带令牌，带 `Idempotency-Key`。一个设备码的整个轮询用同一个 `Idempotency-Key`：批准之后的那次应答丢了，重发仍能拿到一对可用的令牌。Provider 可以回同一对，也可以另发一对并让没送到的那一对作废；客户端只认最后收到的那一对。换了 `Idempotency-Key` 再发，已用掉的设备码答 410。
   - 428 `AUTHORIZATION_PENDING`：还没批准，继续等。
   - 403 `AUTHORIZATION_DENIED`、410 `AUTHORIZATION_EXPIRED`：结束，回到第 1 步要用户重新发起。
   - 200：

     ```json
     {
       "tokenId": "…",
       "accessToken": "…",
       "accessTokenExpiresAt": "2026-12-14T08:15:00Z",
       "refreshToken": "…",
       "refreshTokenExpiresAt": "2027-01-13T08:05:00Z",
       "accountName": "alice"
     }
     ```

     `accountName` 是批准这台设备的那个账户的显示名，只用来显示。

4. **此后的每个请求**带 `Authorization: Bearer <accessToken>` 与 3.1 的签名头。

5. **刷新。** 访问令牌快到期时 `POST <base>/v1/device/refresh`：`Authorization: Bearer <refreshToken>`，带签名头与 `Idempotency-Key`，没有请求体。应答与第 3 步的 200 相同，两个令牌都换新，旧的作废。应答丢了的话，客户端用同一个刷新令牌、同一个 `Idempotency-Key` 重发，仍会得到一对可用的令牌（同样可以是同一对，也可以是另发的一对），所以不会把设备锁在外面；这样的重发 Provider 至少认 10 分钟。客户端在确认新令牌已存进钥匙串之前不换 `Idempotency-Key`，换了之后旧的刷新令牌就不再被接受。

6. **撤销本机。** `DELETE <base>/v1/device`，带访问令牌、签名头与 `Idempotency-Key`，应答 204。客户端随后删掉本机的密钥与令牌；请求发不出去时本机照删，Provider 一侧留给它的运营者清理。重发时 Provider 可能已经不认这台设备而答 401，客户端把它当作已撤销。

令牌对客户端是不透明的字符串，存在钥匙串里、不同步。有效期由 Provider 定，客户端只看应答里的两个到期时刻。

## 4. 目标目录

`GET <base>/v1/targets`，应答带 `ETag`；客户端带 `If-None-Match` 时没有变化答 304。

```json
{
  "revision": "…",
  "targets": [
    {
      "id": "…",
      "kind": "mac",
      "name": "studio-01",
      "group": "Build",
      "detail": "Mac mini (M4) · macOS 27.2",
      "privilege": "control",
      "features": ["screen", "pointer", "keyboard", "clipboard", "unlock"],
      "availability": {"state": "ready"}
    }
  ]
}
```

| 字段 | 含义 |
|---|---|
| `id` | 不透明字符串，客户端不解析，只用来请求会话。同一个目标的 `id` 不变 |
| `kind` | `mac`：一台 Mac 的桌面，用指针操作。`ios-vm`：一台 iOS 虚拟机，用直接触控操作。不认识的取值照样列出，标成「需要更新的 uTerm」 |
| `name`、`group` | 显示名与分组名。`group` 可以没有 |
| `detail` | 一行只读文字，可以没有 |
| `privilege` | `view`（只看）或 `control`（可以输入） |
| `features` | 这个目标现在支持什么，见下 |
| `availability` | `{"state": "ready"}`，或 `{"state": "unavailable", "code": "…", "reason": "…"}` |

`features` 的取值：

| 取值 | 含义 |
|---|---|
| `screen` | 有画面通道 |
| `pointer` | 输入通道收 `move`、`button`、`wheel` |
| `touch` | 输入通道收 `touch` |
| `keyboard` | 输入通道收 `key` |
| `hardware` | 输入通道收 `hardware`（主屏、电源、音量） |
| `text` | 输入通道收 `text` |
| `clipboard` | 输入通道收 `clipboard` |
| `unlock` | 支持 5.4 的解锁动作 |
| `rotate` | 输入通道收 `rotate`（把目标的界面转四分之一圈） |

`availability.code` 是可选的小写蛇形串，客户端对认识的几个显示自己的翻译，其余显示「暂不可用」并把 `reason` 作为补充：`offline`（连不上）、`not_ready`（在启动或没在运行）、`needs_attention`（要 Provider 的管理员处理）。

两条规则：

- **目录是最少信息的。** 不出地址、端口、凭据，也不出 `id` 之外的内部标识。
- **连不上不算删除。** Provider 连不上时，客户端留着上一次的目录，只把目标标成不可用。Provider 答回一份目录而其中没有某个目标，就是它不再列出这个目标：客户端不再显示它。所以目录要给全，不要因为某个目标暂时不可用就把它从目录里拿掉，用 `availability` 说明。

客户端在打开列表、回到前台、用户手动刷新时取目录；列表开着时至多每 60 秒取一次。

## 5. 会话

### 5.1 打开

`POST <base>/v1/targets/<id>/sessions`

```json
{
  "want": ["screen", "input"],
  "transports": ["framed-ws-v1"],
  "client": {"platform": "ios", "appVersion": "3.2.0"}
}
```

应答 201：

```json
{
  "session": "…",
  "transport": "framed-ws-v1",
  "privilege": "control",
  "screen": {"url": "wss://console.example.com/…/screen"},
  "input": {"url": "wss://console.example.com/…/input", "profile": "pointer"},
  "subprotocols": ["…", "…"],
  "expiresAt": "2026-12-14T08:10:00Z",
  "maxLifetimeSeconds": 900
}
```

- 请求里 `want` 必须有 `screen`，可以再有 `input`；`transports` 列出客户端会的传输，Provider 从中选一种，一种都不会就答 400 `UNSUPPORTED_TRANSPORT`。
- `transport` 是带标签的联合，版本 1 只有 `framed-ws-v1`（第 6、7 节）。客户端遇到不认识的取值就说「这个目标需要更新的 uTerm」。
- `screen.url`、`input.url` 必须是 `wss://`，主机可以与 `<base>` 不同。客户端不拼地址，也不往上加查询串。
- `subprotocols` 是连接凭据，对客户端不透明：打开 WebSocket 时原样作为 `Sec-WebSocket-Protocol` 提出，要求服务端选中第一项，否则按打开失败处理。凭据不进 URL。客户端不把它写进日志。
- 同一份凭据在 `expiresAt` 之前可以打开画面与输入各一条连接，也可以用来重连。`expiresAt` 之后要先续（5.2）。
- `maxLifetimeSeconds` 是一条连接最长能开多久，到点由服务端关闭（6.5 的 4408、`cause: "lifetime"`），客户端续过之后重连。
- 只有 `view` 权限、或目标没有任何输入类的 `features` 时，应答里没有 `input`。
- `input.profile` 取 `pointer` 或 `touch`，见第 7 节。

### 5.2 续

`POST <base>/v1/sessions/<session>/renew`，没有请求体。应答与 5.1 相同（同一个 `session`，新的 `subprotocols` 与 `expiresAt`）。

续有两个作用：换一份新凭据，以及告诉 Provider 这次会话还在用。客户端在查看器开着、没有暂停时，每过有效期的三分之二续一次，手里因此总有一份能立刻重连的凭据；每次重连之前，凭据所剩不足 30 秒时也先续。

Provider 在凭据过期后一段时间没有等到续，就把会话记为结束。之后再续答 404 `SESSION_NOT_FOUND`，客户端重新走 5.1。暂停在后台的查看器不续，回来时走的就是这条路。

每次打开与续，Provider 都要重新判定这个账户、这台设备、这份权限是否仍然有效，所以撤销在一个有效期加一个 `maxLifetimeSeconds` 之内生效。

### 5.3 结束

`DELETE <base>/v1/sessions/<session>`，应答 204。客户端在关闭查看器时调用；发不出去也无妨，会话会因为没有续而结束。

### 5.4 解锁

`POST <base>/v1/sessions/<session>/actions/unlock`，没有请求体，只对 `features` 里有 `unlock` 的目标。它让 Provider 用自己保管的凭据解开目标的锁屏，凭据不经过客户端。

```json
{"outcome": "ok", "reason": ""}
```

`outcome` 取 `ok`、`still_locked`、`skipped`（没锁，或不该由它解）、`no_account`（Provider 没有这个目标的凭据）、`failed`。客户端在画面的第一帧到达之后调用一次；等应答期间（至多 10 秒）不发输入。不是 `ok` 时画面照开，由用户自己输入密码。

## 6. `framed-ws-v1`：画面

一条 WebSocket。服务端发二进制消息（帧）与一种文本消息，客户端只发文本消息。

打开时客户端不带 Cookie、不带 `Authorization`、不带 `Origin`，凭据只在子协议里。握手之后的一切拒绝都用一条消息加一个关闭码表达（6.5）。

### 6.1 客户端发的消息

每条是一个 JSON 对象，至多 2048 字节，每秒至多 200 条。

| `t` | 字段 | 含义 |
|---|---|---|
| `start` | `protocol`（必须为 1）、`codecs`、`box`、`maxFps`、`bitrateBps`、`window` | 必须是第一条，握手后 5 秒内到 |
| `ack` | `seq` | 累积确认：序号不大于它的画面帧都处理完了，不论是显示了还是丢弃了 |
| `resize` | `w`、`h` | 新的显示区域，设备像素 |
| `fps` | `max` | 帧率上限，1–120。服务端可以钳得更低 |
| `bitrate` | `bps` | 平均码率上限，至多 12 Mbit/s |
| `pause` / `resume` | | 暂停与恢复 |
| `key` | | 请求关键帧 |
| `refresh` | | 刚有输入：立即取一帧，此后 3 秒内画面静止也按上限取帧。不是请求关键帧 |
| `ping` | `id`（非负整数） | 服务端立即回一个 `pong` |

`start` 的字段：

- `codecs`：有序，取值 `hevc`、`h264`、`jpeg`，服务端用其中第一个自己编得出来的。客户端只列自己解得了的；uTerm 不列 `jpeg`。
- `box`：`{"w", "h"}`，显示区域的设备像素，16–8192。不给表示还没量出来，随后用 `resize` 补。
- `maxFps`：1–120，不给按 30。服务端可以钳得更低，生效的值在 `config.maxFps` 里。
- `bitrateBps`：0 或不给取服务端的默认值。
- `window`：确认窗口，0 或不给取默认值（6.3）。

数值越界一律钳到合法范围，不报错。

### 6.2 服务端发的帧

每条二进制消息是一帧：16 字节的头加负载，全部大端。

| 偏移 | 类型 | 字段 |
|---|---|---|
| 0 | u8 | `type` |
| 1 | u8 | `flags`：bit0 为关键帧 |
| 2 | u16 | `epoch`：所属 `config` 的编号 |
| 4 | u32 | `seq`：画面帧的序号，从 1 起每帧加 1；非画面帧为 0 |
| 8 | u64 | `captureUs`：这一帧取自什么时刻，服务端的墙上时钟，Unix 微秒；非画面帧为 0 |
| 16 | | 负载 |

一帧连头至多 4 MiB。

| `type` | 名称 | 负载 |
|---|---|---|
| 1 | `hello` | JSON `{protocol, version, codecs}`。收到合法的 `start` 之后发出，`codecs` 是 `start.codecs` 里服务端认识的那些 |
| 2 | `config` | JSON，见下。每建立一个编码会话发一次 |
| 3 | `video` | 一个访问单元：4 字节大端长度前缀的 NAL 单元，不带参数集 |
| 4 | `jpeg` | 一个完整的 JFIF 文件 |
| 5 | `stats` | JSON，每秒一次，不论有没有画面帧 |
| 6 | `error` | JSON `{code, message}`，随后连接关闭 |
| 7 | `pong` | JSON `{id, us}`，`us` 是服务端的时钟（Unix 微秒） |

`config` 的字段：`codec`、`codecString`、`description`（base64 的 hvcC 或 avcC）、`codedWidth`、`codedHeight`、`colorSpace`、`source`（`{width, height, coordinateScale}`，源画面的像素尺寸与点像素比）、`maxFps`、`bitrateBps`、`window`。JPEG 的没有 `codecString`、`description`、`colorSpace`、`bitrateBps`，多一项 `quality`。

- `epoch` 在发 `config` 时加 1，每个 `config` 之后的第一个画面帧是关键帧。源画面的尺寸变了（设备转向、显示器换了模式）或 `resize` 生效，就是新的 `config`。
- `hello` 与 `config` 之间可能夹着 `pong` 或 `stats`：`config` 要等第一帧编出来才有。
- 参数集只在 `description` 里，级别由编码器自己选，客户端不能写死。
- 视频是 HEVC Main 或 H.264 High，不重排帧，没有周期关键帧：关键帧只出现在新 `config` 之后、`key` 请求、`resume` 之后，或编码器自己决定时。色彩是 P3 原色、BT.709 矩阵、视频范围，属性写在码流里。
- `stats` 的字段是诊断用的（最近一秒的取帧数、发出帧数、码率、是否静止、是否暂停、已确认的序号等），客户端可以显示，不能依赖其中任何一项。

给实现者：从 `description` 里取出参数集建 `CMVideoFormatDescription`；`video` 的负载已经是 AVCC / HVCC 的长度前缀格式，可以直接包成 `CMSampleBuffer`。用 `ping` 的往返与 `pong.us` 估出两边时钟的差，就能把 `captureUs` 换成端到端延迟。

### 6.3 流控、静止、暂停

- **确认窗口。** `window` 是允许「已发出、未确认」的画面帧数，默认 `clamp(ceil(maxFps × 0.3), 3, 36)`。未确认的达到窗口时服务端不取帧、不编码；确认到了直接续上，不需要关键帧。欠着一帧关键帧时（来了 `key`，或刚 `resume`）可以越过满窗口一帧。客户端每处理完一帧就确认；解码器出错重建时，被丢掉的帧同样要确认，再发 `key`。
- **静止。** 画面不变时服务端不发帧，并逐步降低取帧的频率；画面一变或收到 `refresh` 立即恢复。客户端每次发出输入之后发一条 `refresh`（合并到至多每 100 毫秒一条即可）。
- **暂停。** 暂停期间只剩每秒一个 `stats`。`resume` 之后的第一帧是关键帧。暂停超过 10 分钟由服务端关闭（4408、`cause: "paused"`）。
- **尺寸。** 输出是把源尺寸等比放进 `box` 之后向下取偶，不放大。`resize` 至少隔 300 毫秒才生效一次。

### 6.4 保活

- 服务端每 8 秒发一次 WebSocket 层的 ping，客户端的网络栈要回 pong。20 秒里既没有消息也没有 pong，服务端以 4408 关闭。
- 服务端每秒有一个 `stats`。客户端 10 秒没有收到任何消息，就当连接已断，按 6.5 的「退避重连」处理。

### 6.5 结束

服务端结束一路画面时，先发一条文本消息 `{"t": "unavailable", "code": "…", "message": "…"}`，再以对应的关闭码关闭。消息里可能还有 `cause`、`exitCode`、`helperCode`。**客户端按关闭码决定怎么办**；`code` 是开放的集合，只用来显示与诊断。

| 关闭码 | 含义 | 已知的 `code` | 客户端怎么办 |
|---|---|---|---|
| 4400 | 客户端发的消息不合法、发得太多，或 `start` 超时 | `bad_request` | 不重连，这是客户端的错 |
| 4401 | 凭据不被接受（过期、不是这个目标的、不含这个通道） | `ticket_invalid` | 续一次再连；仍是 4401 就停下并刷新目录 |
| 4404 | 目标不存在了 | `machine_not_found` | 停下，刷新目录 |
| 4408 | `cause: "lifetime"`：连接到了最长寿命。`cause: "paused"`：暂停太久。没有 `cause`：客户端没了动静 | `client_timeout` | `lifetime`：续，立即重连。`paused`：等用户回来再连。其余：退避重连 |
| 4409 | 目标现在不归这个 Provider 管 | `host_held` | 停下，刷新目录。重连不会变 |
| 4429 | 这个目标或它所在的主机同时在看的路数满了 | `too_many_streams` | 停下，告诉用户已有别处在看。不自动重连 |
| 4500 | 取帧或编码的进程失败 | `helper_failed` | `helperCode` 为 `encoder_unavailable`：从 `codecs` 里去掉当前这种再连。其余：退避重连 |
| 4502 | 连不上目标所在的主机，或中途断了 | `host_unreachable` | 退避重连 |
| 4503 | 目标没在运行或还没就绪 | `machine_not_ready` | 退避重连 |
| 4510 | Provider 一侧的组件没装好或版本不对 | `helper_missing`、`helper_outdated`、`root_entry_outdated`、`helper_unbundled` | 停下，显示原因，要管理员处理 |
| 4511 | 这台 Mac 的桌面现在采集不了（代理没装、没在跑、缺屏幕录制权限） | `desktop_unavailable` | 停下，显示原因 |
| 1011 | Provider 内部错误 | `internal_error` | 退避重连，至多三次 |
| 1000 | 取帧的进程被人结束了。没有 `unavailable` 消息 | | 退避重连 |
| 1001 | Provider 正在停机。没有 `unavailable` 消息 | | 立即重连 |

没有关闭码就断了（网络断开、应用被挂起）按退避重连处理。退避从 1 秒起翻倍，封顶 30 秒，连上并收到一帧画面后清零。每次重连都是一路新的流：新的 `start`、新的 `hello` 与 `config`，第一帧是关键帧。

## 7. `input-v1`：输入

另一条 WebSocket，同一份凭据。两个方向都是文本消息，一条一个 JSON 对象，至多 1 MiB。

坐标 `x`、`y` 是当前画面上的 0..1：左上角是 `(0, 0)`，以客户端看到的、已经摆正的画面为准。超出范围的钳到边上。

### 7.1 握手与结束

- 输入通道的拒绝发生在握手阶段，用 HTTP 状态码表达：401 凭据不被接受（续一次再连）；403 这个目标现在不能输入（退成只看，隔一阵再试）；429 输入的路数满了；5xx 退避重连。
- 握手之后服务端先发 `{"t": "hello", "display": [宽, 高]}`，`display` 是目标的显示尺寸（点），可以没有。别的字段忽略。
- 一条消息不被接受时，服务端回 `{"t": "error", "message": "…"}`，连接照留；连续 50 条都不被接受则断开。
- 输入通道没有应用层的保活。客户端在 20 秒没有发过消息时发一次 WebSocket 层的 ping，服务端回 pong；服务端也可以自己发 ping，客户端的网络栈回 pong。
- 连接断开时，服务端自己放开这条连接按着的所有键与按钮。连接到了最长寿命、目标换了归属、目标一侧断了、或客户端发的一直不合格时，服务端断开：可能带 6.5 那张表里的关闭码（4408、4409、4502、4400），也可能什么都不带。客户端不靠输入通道的关闭码做决定，跟着画面通道的结果决定要不要重连。

### 7.2 `pointer` 档

给 `kind` 为 `mac` 的目标。

| `t` | 字段 | 含义 |
|---|---|---|
| `move` | `x`、`y` | 指针移到这里。有按钮按着时就是拖动 |
| `button` | `button`（`left` / `right` / `middle`）、`down`，可选 `x`、`y` | 按下或抬起。带坐标时先移过去。连击由服务端按时间与距离自己数 |
| `wheel` | `dx`、`dy`，可选 `x`、`y` | 滚动，单位是像素，符号与浏览器 `WheelEvent` 的 `deltaX`、`deltaY` 相同：正的 `dy` 是往下翻。单次至多 4000 |
| `key` | `code`、`down` | 一个键按下或抬起，见 7.4 |
| `clipboard` | `text` | 把文字放进目标的剪贴板，至多 256 KiB。要粘贴再发 ⌘V 的按键 |
| `release` | | 放开这条连接按着的所有键与按钮 |

`move` 每个显示帧至多发一条。

### 7.3 `touch` 档

给 `kind` 为 `ios-vm` 的目标。版本 1 只有单指。

| `t` | 字段 | 含义 |
|---|---|---|
| `touch` | `phase`（`down` / `move` / `up` / `cancel`）、`x`、`y` | 一根手指的一次触摸，从 `down` 到 `up` 或 `cancel` |
| `hardware` | `name`（`home` / `power` / `volumeUp` / `volumeDown`）、`down` | 机身按键。客户端按下与抬起各发一条；有的 Provider 只做得到整次按键，在按下时按一下、抬起不起作用，长按因此不一定有效 |
| `key` | `code`、`down` | 外接键盘的一个键，见 7.4 |
| `text` | `text` | 把一段文字输入到当前的输入框 |
| `rotate` | `direction`（`left` / `right`） | 把目标的界面转四分之一圈，`left` 是逆时针。只发给 `features` 里有 `rotate` 的目标 |
| `release` | | 结束进行中的触摸，放开按着的键 |

目标转向之后画面是新的 `config`，坐标照旧以摆正后的新画面为准，换算由服务端做。转向时客户端先发 `release`，等新画面到了再接着发触摸。

`rotate` 转的是目标自己的界面，不是客户端怎么摆画面。Provider 自己问目标现在朝哪边、自己放开按着的触摸与键；前台应用不支持转到的那个方向（手机的倒置、主屏幕的横屏）时，Provider 可以改转半圈。转成了就是上面说的新 `config`；哪个方向都转不了，或这个目标此刻转不了，回 `error`。客户端发过 `rotate` 之后短时间内收到的 `error` 可以当成「没转成」告诉用户。

从画面边上起手的触摸（底边上划回主屏幕、顶边下拉）要不要当成系统的边缘手势，由 Provider 判断，客户端照常发坐标，不另作标记。手指按着时又来一个 `down`，Provider 先替它抬起再按下；没有手指按着时的 `move` 回 `error`。

### 7.4 键码

`code` 是 W3C UI Events 的 `KeyboardEvent.code` 字符串，表示键位而不是字符：`KeyA`、`Digit1`、`Enter`、`Space`、`ArrowLeft`、`ShiftLeft`、`MetaLeft`、`F1`、`NumpadEnter` 等。修饰键也是普通的键，按下与抬起各发一条，服务端自己记着哪些按着。服务端不认识的 `code` 回 `error`。

客户端在失去焦点、退到后台、关闭查看器之前发 `release`。

## 8. 错误

HTTP 的错误体：

```json
{"code": "TARGET_UNAVAILABLE", "message": "…"}
```

`code` 是稳定的大写蛇形串，`message` 给人看。客户端要分清的：

| 状态 | `code` | 客户端怎么办 |
|---|---|---|
| 400 | `INVALID_REQUEST`、`IDEMPOTENCY_KEY_REQUIRED`、`UNSUPPORTED_TRANSPORT` | 不重试。`UNSUPPORTED_TRANSPORT` 显示「需要更新的 uTerm」 |
| 401 | `DEVICE_AUTH_INVALID` | 访问令牌失效或签名不被接受：刷新一次再试。刷新也是 401：这台设备已被撤销或过期，要用户重新授权 |
| 403 | `AUTHORIZATION_DENIED` | 只在换令牌时：用户拒绝了 |
| 403 | `FORBIDDEN` | 没有这个目标或这个操作的权限：刷新目录 |
| 404 | `TARGET_NOT_FOUND`、`SESSION_NOT_FOUND` | 刷新目录；会话不在了就重新打开 |
| 409 | `IDEMPOTENCY_CONFLICT` | 同一个 `Idempotency-Key` 配了不同的请求：客户端的错 |
| 410 | `AUTHORIZATION_EXPIRED` | 设备码过期，重新发起 |
| 425 | `IDEMPOTENCY_IN_PROGRESS` | 同一个请求还在处理，稍后用同一个 `Idempotency-Key` 重发 |
| 428 | `AUTHORIZATION_PENDING` | 继续轮询 |
| 429 | `RATE_LIMITED` | 按 `Retry-After` 等 |
| 429 | `SESSION_LIMIT_REACHED` | 同时在看的路数满了：告诉用户，不自动重试 |
| 503 | `TARGET_UNAVAILABLE` | 目标暂时不可用，`message` 是原因：退避，刷新目录 |
| 503 | `PROVIDER_UNAVAILABLE` | Provider 自己的问题：退避 |

不认识的 `code` 按状态码的大类处理：4xx 不重试，5xx 退避。

## 9. 安全

- Provider 的地址由用户自己添加，客户端不内置、不推荐任何 Provider。
- 令牌与私钥都不出这台设备。私钥出不了安全隔区，所以偷走令牌的人签不出请求。
- 连接凭据寿命短、只在子协议里、不进 URL 与日志。它开得了什么由 Provider 决定，客户端不解读。
- 画面与输入不是端到端加密的，Provider 的运营者看得到。要端到端的远控，用 uTerm 自己的配对与设备组。
- 客户端可以在打开 `control` 会话之前做一次本机的生物识别。这是客户端自己的保护，Provider 验证不了，不算进 Provider 的安全边界。
