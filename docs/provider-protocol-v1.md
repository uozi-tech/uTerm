# uTerm Provider 协议，版本 1

**状态**（2026-12-16）：草案。第 10–14 节（终端、文件、命令、链路）是这一天加上的，全是增补：只会第 1–9 节的客户端与 Provider 不受影响。数据面里的 `framed-ws-v1` 与 `input-v1` 的 `pointer` 档取自一套已经在运行的实现，字节上不改；控制面（发现、设备授权、目录、会话）与 `input-v1` 的 `touch` 档是新写的。uTerm 这一侧的客户端已经写出来（`uTerm/Core/Provider`，单测覆盖），请求签名与一个 Provider 实现双向核对过，画面的解码用真机录下的样本核对过；**客户端与 Provider 还没有连在一起跑过**。跑通之前，发现要改的地方直接改这份文档；跑通之后冻结，此后只加不改。

Provider 是一个网络服务，它告诉 uTerm「这个账户能远程控制哪些设备」，并为每次控制发放连接凭据。uTerm 里内置一个通用客户端，macOS 与 iOS 用同一份；添加 Provider 只需要一个地址。Provider 由用户自己或用户所在的组织运行，没有官方服务器。

这条路和 uTerm 自己的远控链路（配对、设备组、中继，见 `relay/PROTOCOL.md`）是两回事：

- 自己的链路在两台设备之间端到端加密，密钥只在两台设备上，中继看不到内容。
- Provider 的连接凭据由 Provider 发放，走它的网关时画面、输入、终端与文件都在 Provider 一侧终结。**运行 Provider 的人看得到、也碰得到这一切**，添加一个 Provider 等于信任它的运营者。界面在添加时要说清这一点。走第 13 节的链路时内容不经过网关，中继只看得到密文，但密钥仍是 Provider 发的，信任关系不变。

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
  "targetKinds": ["mac", "ios-vm", "host"]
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
| `UTerm-Token-Id` | 换到令牌时得到的 `tokenId`，每一对令牌一个；刷新时带的是那个刷新令牌所属的一对的。还没有令牌时（3.2 的前两个请求）不带 |
| `UTerm-Timestamp` | Unix 秒，十进制。与 Provider 的时钟相差超过 120 秒即拒绝 |
| `UTerm-Nonce` | 每个请求一个新的随机串（至少 16 字节随机数的 base64url，带不带填充都可以）。Provider 按 `deviceId` 记 5 分钟，重复即拒绝 |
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

3. **换令牌。** 客户端每 `intervalSeconds` 秒 `POST <base>/v1/device/token`，请求体 `{"deviceCode": "…"}`，同样用这把密钥签名（Provider 用第 1 步里的公钥验）、不带令牌，带 `Idempotency-Key`。Provider 只为成功的应答记住 `Idempotency-Key`，按设备记：428 之后同一个键照常继续轮询。不认识的 `deviceCode` 答 400。同一个 `deviceId` 重新授权成功后，它以前的公钥与令牌作废。一个设备码的整个轮询用同一个 `Idempotency-Key`：批准之后的那次应答丢了，重发仍能拿到一对可用的令牌。Provider 可以回同一对，也可以另发一对并让没送到的那一对作废；客户端只认最后收到的那一对。换了 `Idempotency-Key` 再发，已用掉的设备码答 410。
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
| `kind` | `mac`：一台 Mac 的桌面，用指针操作。`ios-vm`：一台 iOS 虚拟机，用直接触控操作。`host`：一台没有画面的机器（第 14 节）。不认识的取值照样列出，标成「需要更新的 uTerm」 |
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
| `terminal` | 有终端通道（第 10 节） |
| `files` | 有文件通道（第 11 节） |
| `exec` | 有命令通道（第 12 节） |

`terminal` 与 `exec` 只对 `privilege` 为 `control` 的目标列出；它们等于在目标上执行任意命令，Provider 应当单独授权。

`availability.code` 是可选的小写蛇形串，客户端对认识的几个显示自己的翻译，其余显示「暂不可用」并把 `reason` 作为补充：`offline`（连不上）、`not_ready`（在启动或没在运行）、`needs_attention`（要 Provider 的管理员处理）。

两条规则：

- **目录是最少信息的。** 不出地址、端口、凭据，也不出 `id` 之外的内部标识。地址只在打开会话之后、随第 13 节的 `links` 给出。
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

- 请求里 `want` 列出要开的通道，取 `screen`、`input`、`terminal`、`files`、`exec` 中的一个或几个；`input` 要和 `screen` 一起。只有目标的 `features` 里有对应的项时客户端才会要后三种；`transports` 列出客户端会的传输，Provider 从中选一种，一种都不会就答 400 `UNSUPPORTED_TRANSPORT`。
- `transport` 是带标签的联合，版本 1 只有 `framed-ws-v1`（第 6、7 节）。客户端遇到不认识的取值就说「这个目标需要更新的 uTerm」。
- `screen.url`、`input.url` 必须是 `wss://`，主机可以与 `<base>` 不同。客户端不拼地址，也不往上加查询串。
- `subprotocols` 是连接凭据，对客户端不透明：打开 WebSocket 时原样作为 `Sec-WebSocket-Protocol` 提出，要求服务端选中第一项，否则按打开失败处理。凭据不进 URL。每一项都要是合法的 HTTP token（RFC 9110 的 `token`：字母数字与 `!#$%&'*+-.^_`|~`）。客户端不把它写进日志。
- 同一份凭据在 `expiresAt` 之前可以打开画面与输入各一条连接（终端、文件、命令可以同时开多条，见第 10–12 节），也可以用来重连。`expiresAt` 之后要先续（5.2）。
- `maxLifetimeSeconds` 是一条连接最长能开多久，到点由服务端关闭（6.5 的 4408、`cause: "lifetime"`），客户端续过之后重连。命令断了接不回来（第 12 节），所以 Provider 给命令通道的寿命应当长得多，或者提供不受它限制的链路（第 13 节）。
- 只有 `view` 权限、或目标没有任何输入类的 `features` 时，应答里没有 `input`。
- `terminal`、`files`、`exec` 与 `screen` 一样是 `{"url": "wss://…"}`。应答里只有请求要了、这个账户又能用的通道；一个都给不了时答 403 `FORBIDDEN`；`want` 里有不认识的通道答 400。没有要 `screen` 时应答里没有 `screen`。
- 请求与应答里还可以有 `links`，见 13.1。
- `input.profile` 取 `pointer` 或 `touch`，见第 7 节。

### 5.2 续

`POST <base>/v1/sessions/<session>/renew`，没有请求体。应答与 5.1 相同（同一个 `session`，新的 `subprotocols` 与 `expiresAt`）。

续有两个作用：换一份新凭据，以及告诉 Provider 这次会话还在用。客户端在查看器开着、没有暂停时（终端、文件、命令则是有通道开着时），每过有效期的三分之二续一次，手里因此总有一份能立刻重连的凭据；每次重连之前，凭据所剩不足 30 秒时也先续。

Provider 在凭据过期后一段时间没有等到续，就把会话记为结束。之后再续答 404 `SESSION_NOT_FOUND`，客户端重新走 5.1。暂停在后台的查看器不续，回来时走的就是这条路。

每次打开与续，Provider 都要重新判定这个账户、这台设备、这份权限是否仍然有效，所以撤销在一个有效期加一个 `maxLifetimeSeconds` 之内生效。

### 5.3 结束

`DELETE <base>/v1/sessions/<session>`，应答 204，已经结束的也答 204。客户端在关闭查看器时调用；发不出去也无妨，会话会因为没有续而结束。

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
| 1 | `hello` | JSON `{protocol, version, codecs}`，`version` 是服务端自己的版本号，字符串。收到合法的 `start` 之后发出，`codecs` 是 `start.codecs` 里服务端认识的那些 |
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
- `stats` 的字段是诊断用的（最近一秒的取帧数、发出帧数、码率、是否静止、是否暂停、已确认的序号等），客户端可以显示，不能依赖其中任何一项。可选携带 `system` 对象（与原生远控的 `RemoteSystemStats` 同结构：`cpu`、`cores`、`load`、`memoryUsed`、`memoryTotal`、`diskAvailable`、`diskTotal`、`uptime` 等），供查看器在 HUD 里展示宿主或虚拟机性能读数。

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

### 6.6 终端、文件、命令通道的结束

第 10–12 节的通道在握手阶段的拒绝和输入通道一样用 HTTP 状态码表达（7.1）：401 续一次再连；403 没有权限；404 目标不存在；429 同时开的路数满了；503 目标暂时不可用；其余 5xx 退避重连。握手之后的结束方式与画面通道相同：先一条 `unavailable`（可以没有），再按上表的关闭码关闭。另外加三种 `code`：

| 关闭码 | `code` | 客户端怎么办 |
|---|---|---|
| 4404 | `terminal_gone` | 这个终端已经结束，不重连（10.3） |
| 4409 | `superseded` | 同一个终端在别处接上了，不自动重连（10.3） |
| 4500 | `exec_failed`、`terminal_failed` | 命令或终端没能起来，报告失败，不自动重试（第 12 节、10.3） |

这三种通道上 4429 表示这一种通道同时开的路数满了。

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
- 走网关时，画面、输入、终端、文件、命令都不是端到端加密的，Provider 的运营者看得到。走链路（第 13 节）时内容在客户端与端点之间加密，中继与网络上的人看不到；但密钥由 Provider 发放，它的运营者仍然能冒充端点。要连运营者都不信任的端到端远控，用 uTerm 自己的配对与设备组。
- `links` 里的地址来自 Provider。客户端只往这些地址发 13.2 的开头与握手，连不上、连上后发生了什么都不告诉 Provider；不连本机回环、组播与未指定地址，至多试 16 个。
- `links` 里的 `secret` 与 `key` 是凭据：只放内存，不落盘、不进日志。
- 终端与命令通道等于在目标上执行任意命令，文件通道等于账户能碰的所有文件。Provider 按目标、按账户决定列不列出，客户端在命令行里另有自己的「允许执行命令与写入」开关。
- 客户端可以在打开 `control` 会话之前做一次本机的生物识别。这是客户端自己的保护，Provider 验证不了，不算进 Provider 的安全边界。

## 10. `terminal-v1`：终端

只对 `features` 里有 `terminal` 的目标。一条连接是一个终端；同一份凭据可以同时开多条。两个方向都有文本消息（一条一个 JSON 对象）与二进制消息（终端的原始字节），二进制消息至多 64 KiB。

### 10.1 客户端发的消息

| `t` | 字段 | 含义 |
|---|---|---|
| `start` | `protocol`（必须为 1）、`cols`、`rows`，可选 `term`、`terminal`、`from`、`cwd`、`command`、`env` | 必须是第一条，握手后 5 秒内到 |
| `resize` | `cols`、`rows` | 窗口尺寸变了，1–4096 |
| `terminate` | | 结束这个终端。只断开连接不算结束，见 10.3 |

二进制消息是键盘输入，原样写进终端，不解释。`start` 之后就可以发，不必等 `hello`。

`start` 的字段：

- `term`：终端类型，不给按 `xterm-256color`。
- `cwd`：起始目录，不给或进不去就用账户的主目录。
- `command`：不给就起账户的登录 shell；给了就由登录 shell 以登录方式（`-l -c`）执行这一条，结束时终端结束。
- `env`：键值都是字符串。Provider 可以只收一部分（`LANG`、`LC_*`、`COLORTERM`、`TERM_PROGRAM`、`TERM_PROGRAM_VERSION` 应当收），其余忽略，不报错。
- `terminal`、`from`：接回一个已有的终端，见 10.3。带了 `terminal` 时 `cwd`、`command`、`env` 不起作用。

### 10.2 服务端发的消息

| `t` | 字段 | 含义 |
|---|---|---|
| `hello` | `terminal`、`offset`、`end`、`detachSeconds` | 第一条。之后才有二进制消息 |
| `state` | 可选 `busy`、`cwd`、`home` | 前台有没有 shell 以外的程序在跑、前台程序的当前目录、账户的主目录。有变化时发，没给的字段表示没变。这条消息可以不实现 |
| `exit` | 可选 `code`、`signal` | 终端结束了，输出已经发完。`signal` 不带 `SIG` 前缀（`HUP`、`KILL`）。随后以 1000 关闭 |

二进制消息是终端的输出。输出是一条从 0 起编号的字节流，这条连接上的第一个输出字节的编号是 `hello.offset`，此后双方各自往下数；消息的边界没有意义，可能切在一个字符或转义序列中间。

- `terminal`：这个终端的编号，不透明，至多 128 字节，只在这个会话所属的账户与目标之内有效。
- `end`：此刻输出流的末尾。编号在 `offset` 与 `end` 之间的字节是补发的，客户端照常显示，但不回答里面的查询、不为它发通知。新开的终端两者都是 0。
- `detachSeconds`：连接断开之后，这个终端至少还留多久等人接回。0 表示断开即结束。

### 10.3 断开与接回

连接断开时，服务端留着终端和它最近的输出（至少 1 MiB，建议 8 MiB），超过 `detachSeconds` 没有人接才结束它。客户端重连时在 `start` 里带上 `terminal` 与 `from`（自己收到了多少，也就是下一个要的字节的编号）：

- 服务端从 `from` 开始补发。它已经不留着那一段时从最早还有的那个字节开始，`hello.offset` 因此大于 `from`：中间缺了一段，客户端先把屏幕复位再显示。
- 不带 `from`：从最早还有的字节开始。`from` 大于 `end` 时按 `end`。客户端看到 `offset` 与自己要的不同，一律先复位屏幕。
- 断开期间终端自己结束了：它剩下的输出与退出码同样留到 `detachSeconds` 到期，接回时照常补发，随后发 `exit`。
- 断开期间客户端不攒输入；断开前发出、服务端没收到的输入就丢了，不重发。
- 终端不存在（过了期限，或已经有人收到过它的 `exit`）：以 4404 关闭，`code` 为 `terminal_gone`。客户端把它当作终端已结束，不自动另开一个。
- 同一个终端同时只有一条连接。新的来了，旧的那条以 4409 关闭，`code` 为 `superseded`；收到它的一方不自动重连。

终端起不来（没有可用的 shell、伪终端开不出来）时以 4500 关闭，`code` 为 `terminal_failed`。`cols`、`rows` 缺失或越界以 4400 关闭。

接回只认账户与设备，不要求是同一个 `session`：会话没有续上而重开之后，凭同一个 `terminal` 仍接得回来。别的账户、别的设备接不到，按不存在回答。

## 11. `files-v1`：文件

只对 `features` 里有 `files` 的目标。一条连接上跑一路 SFTP 版本 3（draft-ietf-secsh-filexfer-02），也就是 SSH 的 `sftp` 子系统在标准输入输出上说的那些字节：客户端先发 `SSH_FXP_INIT`，没有别的握手。

- 两个方向都只有二进制消息，各自连起来是一条字节流。消息的边界与 SFTP 的包没有对应关系，一条消息至多 256 KiB。收到文本消息时忽略。
- 服务端可以直接把这条流接到一个 `sftp-server` 进程上。
- 相对路径从账户的主目录算起，`SSH_FXP_REALPATH` 一个 `.` 得到主目录的绝对路径。
- 应当支持的扩展：`posix-rename@openssh.com`、`limits@openssh.com`。没有时客户端退回标准的改名与保守的包长。`statvfs@openssh.com` 有更好，客户端靠它报剩余空间。
- 目标的 `privilege` 为 `view` 时可以仍有 `files`，这时是只读的：改动类的请求一律答 `SSH_FX_PERMISSION_DENIED`。
- 同一份凭据至少能同时开 4 条（传输与浏览各用各的）。

断了就是断了：打开的句柄全部作废，客户端重连之后重新打开，续传靠 SFTP 自己的偏移。

## 12. `exec-v1`：跑一条命令

只对 `features` 里有 `exec` 的目标。一条连接跑一条命令，没有终端。同一份凭据至少能同时开 8 条。

| 方向 | 消息 | 含义 |
|---|---|---|
| 客户端 | `{"t": "start", "protocol": 1, "command": "…", "cwd": "…", "stdin": false, "sudo": false}` | 第一条，握手后 5 秒内到。由账户的登录 shell 以 `-c` 执行（不以登录方式，与 sshd 相同），`cwd` 可选、进不去按没能起来处理，`command` 至多 1 MiB；`sudo` 可选、缺省 `false`，仅对 `features` 里声明了 `sudo` 的目标可用，设为 `true` 时由服务端侧以 sudo 提权执行（服务端用自己托管的凭据或免密规则，客户端不经手密码；`sudo` 与 `stdin: true` 不能同用） |
| 客户端 | 二进制 | 标准输入的字节。只在 `stdin` 为 `true` 时 |
| 客户端 | `{"t": "eof"}` | 标准输入到头了 |
| 客户端 | `{"t": "signal", "name": "TERM"}` | 发给命令的整个进程组。`name` 取 `INT`、`TERM`、`KILL`、`HUP` |
| 服务端 | `{"t": "hello"}` | 命令起来了 |
| 服务端 | 二进制 | 第一个字节是来源（1 为标准输出，2 为标准错误），其后是内容。一条至多 64 KiB |
| 服务端 | `{"t": "exit", "code": 0}` | 命令结束、输出已经发完。被信号结束时是 `"signal": "KILL"`，没有 `code`。随后以 1000 关闭 |

- 命令跑在自己的进程组里，执行 `-c` 的那个 shell 是组长；环境与一次新登录相同（至少有 `HOME`、`USER`、`SHELL`、`PATH`）。
- `stdin` 为 `false` 时命令的标准输入是 `/dev/null`。
- 命令不存在、非零退出都是正常的结果（`exit` 里的 `code`），不是通道的错误。命令没能起来时以 4500 关闭，`code` 为 `exec_failed`。
- 连接断开时，服务端向整个进程组发 `HUP`，5 秒后还在的发 `KILL`。断开的命令接不回来。
- 服务端没有自己的时限；停不停由客户端决定。
- 命令退出了而它留下的后台进程还拿着输出：服务端最多再等 2 秒就发 `exit`，不等它们。

## 13. 链路：局域网、点对点、中继

前面各节的通道都可以各开一条 WebSocket 到 Provider 给的地址。这一节是另一种走法：客户端与**端点**（目标自己，或目标所在的主机上替它服务的进程）之间建一条加密的链路，所有通道都在这一条上。通道里的消息与前面各节一字不差，只是不再经过 Provider 的网关。

```text
            通道：screen / input / terminal / files / exec
            ─────────────────────────────────────────────
  WebSocket │  链路（13.3 握手与加密，13.4 复用）
  每通道一条 │  ─────────────────────────────────────────
            │  tcp 直连 │ ice + 13.5 │ relay-ws │ relay-uterm
```

支持链路是可选的，对 Provider 与客户端都是。不支持的一方完全不受影响。

### 13.1 拿到端点

客户端在打开会话的请求里带 `links`，列出它会的走法；Provider 认识 `links` 且这个目标有端点时，应答里带 `links`。请求里没有 `links` 时应答里不能有。

请求：

```json
{"want": ["terminal"], "transports": ["framed-ws-v1"], "links": {"kinds": ["tcp", "ice", "relay-ws", "relay-uterm"]}}
```

应答里的 `links`：

```json
{
  "ticket": "…",
  "secret": "<32 字节，base64>",
  "endpoints": [
    {"kind": "tcp", "scope": "lan", "host": "192.168.1.20", "port": 47320},
    {"kind": "ice", "stun": [{"host": "stun.example.com", "port": 3478}]},
    {"kind": "relay-ws", "url": "wss://relay.example.com/…", "subprotocols": ["…"]},
    {"kind": "relay-uterm", "host": "relay.example.com", "port": 47310, "relayID": "…", "hostID": "…",
     "key": "…", "cert": "…", "exp": 1790000000}
  ]
}
```

- `ticket` 告诉端点这是哪个会话，可见 ASCII，1–255 字节，不是秘密。`secret` 是这个会话的共享密钥，只给客户端与端点；它怎么到端点手里是 Provider 的事。两者在 `expiresAt` 之前都可以用来重新建链路。
- `endpoints` 至多 16 个，只列客户端在 `kinds` 里说会的走法。顺序不代表偏好，走哪条由客户端挑（13.6）。不认识的 `kind` 跳过。
- 目标只能经链路访问、而客户端没有给 `links` 或一种都不会时，答 400 `UNSUPPORTED_TRANSPORT`。
- 续会话（5.2）的应答同样带 `links`，`ticket` 与 `secret` 可以换新。已经建好的链路照旧用原来的密钥；客户端在它上面发一个 `RENEW`（13.4）带上新的 `ticket`，端点由此知道会话续到了什么时候。
- 给了 `links` 时，各通道的 `url` 可以不给：这个目标只能经链路访问。`screen`、`input` 等对象本身仍要有，表示允许开这个通道。一条 `url` 都没有时 `subprotocols` 可以不给。
- 会话结束、没有续上、或权限没了，Provider 要让端点断开属于它的链路。端点可以只靠 `ticket` 知道会话的期限（自己验得出 `ticket` 的真伪，不必联系 Provider）：在它知道的最后一个期限之后 60 秒断开。

各种走法：

| `kind` | 是什么 |
|---|---|
| `tcp` | 直接连端点的 TCP 端口。`scope` 取 `lan`（同一网络里才连得到）或 `wan`。`host` 是 IP 地址或域名 |
| `ice` | 打洞的 UDP，见 13.5。`stun` 可以为空 |
| `relay-ws` | 连一条 WebSocket，Provider 或它的中继把它与端点对接起来。`subprotocols` 与 5.1 的用法相同（选中第一项），二进制消息连起来是链路的字节流，一条至多 64 KiB（发送方按这个大小切开，不必与 Noise 消息对齐），边界没有意义 |
| `relay-uterm` | 经一台 uterm-relay（协议见 `relay/PROTOCOL.md`）。端点以 `hostID`（UUID）注册成主机；客户端拿这里的成员私钥 `key` 与证书 `cert`（`scope` 就是 `hostID`，到期时间 `exp`）发 `dial`，接通之后是链路的字节流。`key` 的编码与 uterm-relay 的配置相同（32 字节标量，base64），`member` 由它推出；`dial` 的 `session` 由客户端随机生成。证书应当只比会话的有效期略长 |

中继转发的都是 13.3 之后的密文。客户端不连本机回环、组播与未指定地址，以上各种走法都一样。

### 13.2 开头

字节流接通之后，客户端先发明文的开头，紧接着发 13.3 的第一条握手消息：

```text
"UTLK"  u8 版本（1）  u8 ticket 的字节数  ticket
```

端点在 5 秒内没有收到完整的开头与第一条握手消息，或 `ticket` 不认识、已经失效、握手消息解不开，一律不作声地断开。客户端把「握手没有应答就断开」当作凭据不被接受（和 4401 一样处理：续一次再试），等 5 秒没有应答当作这条路不通。

### 13.3 握手与加密

`Noise_NNpsk0_25519_ChaChaPoly_SHA256`（Noise 协议框架第 34 版），客户端是发起方：

- `psk` 是 `secret`，`prologue` 是 13.2 那段开头的原样字节。
- 第一条消息的负载是空的；第二条消息的负载也是空的。
- 每条 Noise 消息前面有两个字节的长度（大端，不含自己），握手消息与之后的传输消息都是。
- 端点在收到并解开客户端的第一条传输消息之前，不执行任何动作、不发传输消息：第一条握手消息可能是别人录下来重放的。客户端握手完就立刻发一个 `PING` 或 `OPEN`。
- 两个方向各用各的密钥与计数器，按 Noise 的规定，不换钥；一个方向用满 2^63 条之前要重建链路。

这样，录下流量的人日后拿到 `secret` 也解不开（有临时密钥）；没有 `secret` 的人冒充不了任何一方。`secret` 是 Provider 发的，所以这不防 Provider 的运营者自己（第 9 节）。

### 13.4 复用

每条 Noise 传输消息的明文恰好是一帧：

```text
u8 type   u8 flags   u32 channel（大端）   负载
```

| `type` | 名称 | 负载 |
|---|---|---|
| 1 | `OPEN` | JSON `{"channel": "terminal", "window": 1048576}`。只由客户端发 |
| 2 | `ACCEPT` | JSON `{"window": 1048576}` |
| 3 | `DATA` | 通道里一条消息的一段。`flags` bit0：1 为二进制、0 为文本；bit1：后面还有，这条消息没完 |
| 4 | `WINDOW` | u32（大端）：再允许对方发这么多字节 |
| 5 | `CLOSE` | u16（大端）关闭码，其后是 UTF-8 的说明，可以没有 |
| 6 | `PING` | 至多 32 字节，`channel` 为 0 |
| 7 | `PONG` | 把 `PING` 的负载原样送回，`channel` 为 0 |
| 8 | `RENEW` | 新的 `ticket`，原样的 ASCII，`channel` 为 0。只由客户端发 |

- 通道编号由客户端给，从 1 起递增，不重复使用；重复使用是协议错误。`channel` 的取值是 `screen`、`input`、`terminal`、`files`、`exec`。一个通道等于前面各节的一条 WebSocket：消息有边界、分文本与二进制、以关闭码结束。
- `OPEN` 之后等到 `ACCEPT` 才能发 `DATA`。端点拒绝时不发 `ACCEPT`，直接发 `CLOSE`，关闭码是 4000 加上原来握手会答的 HTTP 状态码：4401、4403、4404、4429、4503 等；不认识的通道名回 4404。
- **流量控制。** `window` 是对方在这个通道上还能发多少字节的 `DATA` 负载，不小于 65536，累计的余量不超过 2^31−1。余量用完就停，等 `WINDOW`。接收方处理掉多少就还多少；一条还没收完的消息的各段，收到就还，否则比窗口大的消息永远收不完。一条消息合起来至多 4 MiB。各通道自己更小的上限由通道管，超了只结束那个通道（4400）。超出余量、超出 4 MiB、`window` 小于 65536 都是协议错误。
- 一段 `DATA` 的负载建议不超过 16 KiB，至多 65000 字节。发送方在各通道之间轮着发，`input` 与 `terminal` 排在 `screen`、`files`、`exec` 前面。
- 任一方发过 `CLOSE` 之后不再发这个通道的 `DATA`，收到的也丢弃；收到 `CLOSE` 的一方没发过的话回一个 `CLOSE`，原样带回关闭码。对不认识的、已经关闭的通道的帧一律忽略，`OPEN` 除外。
- `channel` 为 0 的 `CLOSE` 结束整条链路：1000 客户端不用了，4401 会话不再有效，4409 目标换了归属，1001 端点在停机，4400 对方违反协议。
- `OPEN` 之后 10 秒没有答复，客户端当作打不开。空消息不占余量，所以接收方对攒着的消息条数、待发的 `PONG` 也要有自己的上限，超了按协议错误处理。
- **续期。** 客户端每次续到会话之后，在活着的链路上发一次 `RENEW`。端点认得出新的 `ticket`、它又属于同一个会话，就把期限换成新的；权限变了时以新的为准，不再允许的通道以 4403 关闭。认不出的忽略，不断开。靠别的办法知道期限的端点可以不理它。
- 不认识的 `type` 忽略。
- 协议错误：以通道 0 的 `CLOSE` 4400 结束整条链路。
- **保活。** 10 秒没有发过任何帧的一方发一个 `PING`；25 秒没有收到任何帧就当链路断了。有了它，6.4 与 7.1 里 WebSocket 层的 ping 在链路上都不需要。
- 链路断了，它上面的所有通道都按「没有关闭码就断了」处理。

5.1 的 `maxLifetimeSeconds` 与 4408 的 `lifetime` 不适用于链路：端点跟着会话的续与结束走。

### 13.5 `ice`：打洞的 UDP

**交换地址。** 客户端收集完自己的候选地址后 `POST <base>/v1/sessions/<session>/ice`：

```json
{"ticket": "…", "attempt": "<客户端生成的随机串，16–64 个可见 ASCII 字符>", "offer": "a=ice-ufrag:…\r\na=ice-pwd:…\r\na=candidate:…\r\n"}
```

应答 200：

```json
{"answer": "a=ice-ufrag:…\r\na=ice-pwd:…\r\na=candidate:…\r\n"}
```

- `ticket` 是客户端这次要用的那一份（数据报的密钥由与它配对的 `secret` 派生）。续过会话之后手里可能不止一份，端点按它取 `secret`。不属于这个会话、已经过期的答 400，客户端续一次再试。
- `offer` 与 `answer` 是 RFC 8839 的 SDP 属性行，各至多 4096 字节，只有一个 component（1）、只有 UDP。不做 trickle：发出去时地址已经收集完（客户端至多等 1.2 秒，端点也应当在这个量级）。不认识的行忽略。
- 客户端是 controlling。Provider 把 `offer` 原样转给端点、把端点的 `answer` 原样带回，至多 8 秒；端点不在线答 503 `TARGET_UNAVAILABLE`。
- Provider 看得到两边的地址，不参与打洞。

给实现者：端点只拿物理网卡上的地址作候选。去掉回环、点对点隧道（utun、ipsec 等）、虚拟机与容器的网桥、苹果设备之间的直连网卡（awdl、llw）和 IPv4 链路本地地址；IPv6 只要全局单播（不要 ULA 与链路本地），每块网卡留一个。macOS 上一块网卡常带好几个 IPv6 临时地址，不筛的话主叫方可能先提名一对实际源地址对不上的组合，要耗尽重试（约 2.5–3 秒）才换下一对，超过 13.6 的时限；筛过之后同一台机器上的连通实测从约 2.4 秒降到 10 毫秒以内。

**数据报。** ICE 连通之后，两边之间的每个数据报至多 1200 字节：

```text
u8 kind   u64 序号（大端）   密文   16 字节 tag
```

加密是 ChaCha20-Poly1305，附加数据是前 9 个字节，nonce 是 4 个零字节加 8 字节的序号。密钥由 `secret` 派生，`HKDF-SHA256(ikm = secret, salt = attempt 的 UTF-8, info, 32)`：

| `info` | 用途 |
|---|---|
| `uterm-ice-v1 data c2e` / `uterm-ice-v1 data e2c` | 客户端发往端点 / 端点发往客户端的业务数据报 |
| `uterm-ice-v1 check c2e` / `uterm-ice-v1 check e2c` | 同上，只用于 `kind` 6 |

业务的几种 `kind` 共用一个方向上的一个序号，从 1 起每个加 1；`check` 的序号另数。接收方丢掉解不开的、收过的、比最大序号旧 4096 以上的，不作声。

| `kind` | 负载 |
|---|---|
| 1 | 一个 KCP 输出包 |
| 2 | 接收报告，见下 |
| 3 | 空。对方要关了。发三遍，尽力而为 |
| 6 | 1175 个零字节。确认路径 |

**确认路径。** ICE 报连通之后，客户端每 30 毫秒发一个 `kind` 6，端点每收到一个回一个；客户端收到任何一个就算通了，1.5 秒没收到就算不通。它同时确认了 1200 字节的包过得去。端点从收到第一个起才算这条路建好，此后仍要回应重发的。

**可靠字节流。** `kind` 1 里是 KCP（`skywind3000/kcp` 的线格式），双方参数：`conv` 0x7554524D，消息模式（`stream` 0），`mtu` 1175，`nodelay(1, 10, 2, 1)`，接收窗口 2048，发送窗口自定、不超过 2048。发送方把字节流切成不超过一个 MSS（1151 字节）的消息，接收方按顺序连起来就是 13.2 开始的那条字节流，KCP 消息的边界没有意义。KCP 自己的拥塞控制是关着的，所以**发送方必须自己控制节奏**，按接收报告调整。

**接收报告。** 收到过 `kind` 2 以外的业务数据报之后 25 毫秒之内发一份，36 字节，全部大端：

| 偏移 | 类型 | 字段 |
|---|---|---|
| 0 | u64 | 收到过的最大序号 |
| 8 | u64 | 累计收到的数据报个数，业务的各种 `kind` 都算（它们共用一个序号，丢包靠序号差算） |
| 16 | u64 | 累计收到的字节数（整个数据报），同上 |
| 24 | u64 | 最近收到的那个数据报的序号 |
| 32 | u32 | 它到达之后过了多少微秒才写进这份报告 |

后面可能还有别的字节，忽略。发送方由它得到丢包、送达速率与往返。端点也必须发：客户端从不收到报告时，上传会停在起步的节奏（约 1 MB/s），更窄的链路上则一直超发。

### 13.6 客户端怎么挑

规则只约束客户端自己，写在这里让 Provider 知道会看到什么：

- 各走法同时开始。先接通的那条不立刻采用，给更好的走法至多 1.5 秒：`tcp`/`lan` 好于 `ice` 与 `tcp`/`wan`，好于两种中继。没采用的关掉，Provider 与端点因此会看到建到一半就断开的连接。
- 一条都没接通而通道有 `url` 时，走 Provider 的网关。从开始算起 2.5 秒内没有任何链路接通，且有 `url` 时，这一次就用网关，不再等。
- 选定之后用到断为止，中途不换。断了重新挑。

## 14. 没有画面的目标

`kind` 取 `host` 的目标是一台没有桌面可看的机器（服务器、容器），`features` 里只有 `terminal`、`files`、`exec` 中的几个。`mac` 与 `ios-vm` 也可以有这几个，和画面并列。客户端按 `features` 决定给用户哪些入口，不按 `kind` 推断。

## 15. `uterm-native-v1`：桥接目标 Mac 原生远控（可选）

当目标是一台已经运行着 uTerm 远控进程（`uTermRemoteHost`）的 Mac 时，Provider 可以在 `POST /v1/targets/<id>/sessions` 收到 `transports` 包含 `"uterm-native-v1"` 的桌面请求时，返回 `"transport": "uterm-native-v1"` 与 `native` 对象（含 `macId`、`publicKey`、16 字节临时 `token`、链路 `ticket` / `secret`、可选 `tcp` / `stun` 端点与 `relayUrl`），让客户端直接复用 uTerm 原生远控数据面（窗口模式、系统音频、性能读数与局域网 / ICE 打洞）。

- 目标 Mac 上的 `uTermRemoteHost` 在本机回环（`127.0.0.1:0`）提供受 `0600` 文件 `~/Library/Application Support/uTerm/ProviderBridge/bridge.json` 中 256-bit Bearer 令牌保护的桥接接口（`GET /v1/status`、`POST /v1/sessions`、`POST /v1/ice`、`GET /v1/relay` 升级 `uterm-remote-v1`）。
- 临时会话授权只驻留内存并在租约到期后自动回收，绝不写入 `trustedPeers`；且只按授权放行观看 / 控制，默认不开放终端、文件与跨屏拖拽通道。
- 若目标 Mac 未运行原生桥接或不可用，Provider 照常回退返回 `"transport": "framed-ws-v1"`。
