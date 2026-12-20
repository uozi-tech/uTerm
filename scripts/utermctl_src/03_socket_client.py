ENV_SOCKET = "UTERM_CONTROL_SOCKET"
# uTerm 开本机终端时写进 shell 环境的终端编号（见 `mac_target`）。
ENV_SESSION = "UTERM_SESSION_ID"
OFFICIAL_BUNDLE_ID = "com.uozi.uTerm"


def _bundle_id():
    """uTerm 的 bundle id：UTERM_BUNDLE_ID 优先，其次读自己所在 .app 的 Info.plist（用自己团队签的构建会换
    bundle id 前缀，沙盒容器路径跟着变），都没有就是正式版。"""
    explicit = os.environ.get("UTERM_BUNDLE_ID", "").strip()
    if explicit:
        return explicit
    path = os.path.realpath(__file__)
    while path and path != os.path.dirname(path):
        if path.endswith(".app"):
            try:
                with open(os.path.join(path, "Contents", "Info.plist"), "rb") as handle:
                    value = plistlib.load(handle).get("CFBundleIdentifier")
                if isinstance(value, str) and value:
                    return value
            except (OSError, plistlib.InvalidFileException, ValueError):
                pass
            break
        path = os.path.dirname(path)
    return OFFICIAL_BUNDLE_ID


BUNDLE_ID = _bundle_id()
ON_DEMAND_KEY = "background.allowOnDemandLaunch"
CONTROL_ENABLED_KEY = "control.enabled"
PREFERENCE_CANDIDATES = [
    f"~/Library/Containers/{BUNDLE_ID}/Data/Library/Preferences/{BUNDLE_ID}.plist",
    f"~/Library/Preferences/{BUNDLE_ID}.plist",
]

# macOS 端 Debug 与 Release 都开沙盒，socket 只落在容器里。顺序与 uTerm 的
# `ControlProtocol.socketURL(applicationSupport:temporaryDirectory:)` 一致：默认在
# Application Support 下；那条路径超过 sun_path 上限（用户名超过 10 个字符）时 uTerm
# 改到容器的 Data/tmp/。最后一条是给「万一有人跑不带沙盒的构建」留的，成本为零。
SOCKET_CANDIDATES = [
    f"~/Library/Containers/{BUNDLE_ID}/Data/Library/Application Support/uTerm/control.sock",
    f"~/Library/Containers/{BUNDLE_ID}/Data/tmp/control.sock",
    "~/Library/Application Support/uTerm/control.sock",
]
# sockaddr_un.sun_path 104 字节，要给结尾 NUL 留 1 字节。
MAX_SOCKET_PATH_BYTES = 103

# `sftp get` / `sftp put` 让 uTerm 开几条 SFTP 通道并行搬（ControlProtocol 的
# defaultTransferChannels / maxTransferChannels）。实测 50 ms RTT 下 8–16 路是顶，
# 再多只会更慢，所以封顶 16。
DEFAULT_PARALLEL = 8
MAX_PARALLEL = 16

# 传输失败（连接断了之类）自动续传 2 次，只补缺的区间；仍失败就报错并留下续传状态。
RETRY_DELAYS = (0.5, 1.0)
# 服务端槽位满是**排队问题不是错误**，值得更有耐心：传输槽位被别的传输占满时，可能要
# 等其中一个跑完才空出来。退避到 4 秒封顶，前后约 1 分钟才放弃。
BUSY_RETRY_DELAYS = (0.5, 1.0, 2.0) + (4.0,) * 15
BUSY_CODES = frozenset(["server_busy", "empty_response"])

# 续传状态 sidecar（见 TransferState）与 get 的半成品后缀。v2 记的是已完成区间。
SIDECAR_SUFFIX = ".utermctl-transfer.json"
SIDECAR_VERSION = 2
PART_SUFFIX = ".part"

# 自测专用：指向一个文件时，重试退避只往里记一行秒数、不真的睡。
SLEEP_TRACE = os.environ.get("UTERMCTL_SLEEP_TRACE")

# 远端算 sha256：两个工具挑一个，都没有就跳过校验（不算失败）。
# `timeoutSeconds` 是**静默**超时，而 sha256sum 在算完之前一个字节都不输出 —— 大文件
# 要给足，否则算到一半就被当成卡死杀掉。取协议封顶。
REMOTE_SHA256_TIMEOUT = 1800
# 不小于这个大小的传输默认做 sha256 校验（见 verify_pair）。
VERIFY_MIN_BYTES = 8 * 1024 * 1024

# 等响应时 socket 的**静默**超时（秒）：uTerm 处理请求期间每 10 秒写一个 `\n` 心跳，
# 连续这么久一个字节都没收到，说明 uTerm 本身卡住了（不是命令慢）。命令 / 传输自己
# 跑多久由服务端的看门狗管，客户端不再需要猜「最长的命令要多久」。
# `UTERMCTL_IDLE_TIMEOUT` 只给自测用。
CLIENT_IDLE_TIMEOUT = float(os.environ.get("UTERMCTL_IDLE_TIMEOUT") or 60)
SHA256_RE = re.compile(r"\b([0-9a-fA-F]{64})\b")

FORMATS = ["json", "table", "csv"]

# 本地判定（服务端不会发出这几个码）
CODE_NOT_RUNNING = "uterm_not_running"
CODE_SOCKET_STALE = "uterm_socket_stale"
CODE_SOCKET_PATH_TOO_LONG = "socket_path_too_long"

# code → 退出码。技能文档里的错误码总表与这张表一一对应。
EXIT_OK = 0
EXIT_OTHER = 1
EXIT_LOCAL = 2       # 连不上 uTerm，或客户端自己的前置检查没过
EXIT_GATED = 3       # 门禁：两个开关 / 仅 SFTP 主机
EXIT_NOT_FOUND = 4   # 主机 / 规则 / 会话 / 文件找不到或有歧义
EXIT_REMOTE = 5      # 建连、认证、主机密钥、转发失败（run-many 全失败也算这一档）
EXIT_TIMEOUT = 6     # 超时
EXIT_PARTIAL = 7     # run-many / quick-run：有的主机成了、有的没成


def socket_paths():
    override = os.environ.get(ENV_SOCKET)
    if override:
        return [os.path.expanduser(override)]
    return [os.path.expanduser(p) for p in SOCKET_CANDIDATES]


def socket_path_too_long_response(request, paths, launch_error):
    """路径长度才是真正原因时给出 `socket_path_too_long`，否则返回 None。

    用户名超过 10 个字符时默认位置放不进 sun_path，uTerm 改用容器的 Data/tmp/（第二条候选）：
    - 第二条也放不下（用户名 40 个字符以上）：接口一定起不来，不管开关怎么设。
    - 第二条放得下却连不上，而 uTerm 确实被拉起来了（没被开关拒绝，只是接口没就绪）：
      装的是 2.1.6 及更早的版本，它不会改用短路径，接口在这台机器上起不来。
    被开关拒绝时照旧报开关的原因。显式指定了 UTERM_CONTROL_SOCKET 时不判。
    """
    if os.environ.get(ENV_SOCKET) or len(paths) < 2:
        return None
    primary, fallback = paths[0], paths[1]
    primary_bytes = len(primary.encode("utf-8"))
    if primary_bytes <= MAX_SOCKET_PATH_BYTES:
        return None
    if len(fallback.encode("utf-8")) > MAX_SOCKET_PATH_BYTES:
        message = _("macOS 用户名过长，uTerm 的 socket 路径连备用的短路径都超过系统上限 {limit} 字节（{path}），"
                    "命令行接口无法启动。").format(limit=MAX_SOCKET_PATH_BYTES, path=fallback)
    elif launch_error in (None, LAUNCH_NOT_READY_MESSAGE, RUNNING_NOT_READY_MESSAGE):
        message = _("macOS 用户名过长，uTerm 默认的 socket 路径（{bytes} 字节）超过系统上限 {limit} 字节：{path}。"
                    "uTerm 2.1.6 及更早的版本在这样的账户上无法启动命令行接口，"
                    "请把 uTerm 更新到最新版本（新版本会自动改用更短的路径）。"
                    ).format(bytes=primary_bytes, limit=MAX_SOCKET_PATH_BYTES, path=primary)
    else:
        return None
    return {"id": request.get("id"), "ok": False, "code": CODE_SOCKET_PATH_TOO_LONG, "message": message}


def preference_value(key):
    """读 uTerm 的一个布尔设置：True / False；读不到时返回 None（未知）。

    macOS 27 起，没给完全磁盘访问权限的进程读不了 uTerm 沙盒容器里的偏好 plist
    （EPERM）。这时不能当成「关」—— 交给 uTerm 自己按设置把关（见 start_background_and_wait）。
    """
    unreadable = False
    for candidate in PREFERENCE_CANDIDATES:
        path = os.path.expanduser(candidate)
        try:
            with open(path, "rb") as stream:
                value = plistlib.load(stream).get(key)
        except PermissionError:
            unreadable = True
            continue
        except (OSError, ValueError, plistlib.InvalidFileException):
            continue
        if value is not None:
            return bool(value)
    return None if unreadable else False


def on_demand_launch_allowed():
    return preference_value(ON_DEMAND_KEY)


def owning_app_bundle():
    path = os.path.realpath(__file__)
    while path and path != os.path.dirname(path):
        if path.endswith(".app"):
            return path
        path = os.path.dirname(path)
    return None


def launch_command():
    target = ["-a", owning_app_bundle()] if owning_app_bundle() else ["-b", BUNDLE_ID]
    # -W：等 uTerm 进程退出才返回。uTerm 按设置拒绝按需启动时会立刻退出，靠它区分
    # 「被拒绝」与「还在起」；接口就绪后这个等待进程直接结束掉，不影响 uTerm。
    return (["/usr/bin/open", "-gjW"] + target
            + ["--args", "--background", "--launch-source", "cli"])


def probe_socket_path(path):
    """检查单个 IPC socket 路径状态：'exists' / 'missing' / 'permission_denied'。

    不能用 `os.path.exists(path)`：它会把 macOS 容器权限拒绝（EPERM/EACCES）静默吞成
    False，让客户端误以为 uTerm 没运行而去 `open -gjW` 唤起已运行的实例（触发 reopen 抢前台）。
    """
    try:
        os.stat(path)
        return "exists"
    except PermissionError:
        return "permission_denied"
    except OSError:
        return "missing"


def is_uterm_running():
    """检查目标 uTerm 实例是否已经在运行。

    uTerm 已在运行时绝不能调用 `open -gjW`：macOS 会忽略 `--args`，直接向已有实例发送
    `aevt,rapp`（reopen），导致 uTerm 激活并把最前窗口弹到前台，同时 `-W` 还会白等 10 秒。
    """
    try:
        proc = subprocess.run(
            ["/usr/bin/lsappinfo", "find", f"bundleid={BUNDLE_ID}"],
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, timeout=2,
        )
        if proc.returncode == 0:
            return "ASN:" in proc.stdout
    except (OSError, subprocess.SubprocessError):
        pass
    try:
        proc = subprocess.run(
            ["/bin/ps", "-axo", "comm="],
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, timeout=2,
        )
        if proc.returncode == 0:
            bundle = owning_app_bundle()
            prefix = os.path.join(bundle, "Contents", "MacOS") + "/" if bundle else None
            for raw in proc.stdout.splitlines():
                comm = raw.strip()
                if prefix:
                    if comm.startswith(prefix) and "/" not in comm[len(prefix):]:
                        return True
                elif comm.endswith(".app/Contents/MacOS/uTerm"):
                    return True
            return False
    except (OSError, subprocess.SubprocessError):
        pass
    return False


LAUNCH_NOT_READY_MESSAGE = _("已请求后台启动 uTerm，但接口在 10 秒内没有就绪。若 uTerm 本来就在运行，"
                              "确认设置 ▸ 命令行与技能 里已打开「启用命令行接口」。")
RUNNING_NOT_READY_MESSAGE = _("uTerm 正在运行，但命令行接口没有就绪。"
                              "确认 uTerm 设置 ▸ 命令行与技能 里已打开「启用命令行接口」。")


def start_background_and_wait():
    if preference_value(CONTROL_ENABLED_KEY) is False:
        return False, _("uTerm 命令行接口未启用；按需启动设置不会绕过接口门禁。")
    # uTerm 已经在运行时不要调 `open -gjW`：macOS 会给已有实例发 `aevt,rapp`（reopen），
    # 强行激活并把 uTerm 最前窗口（如 Code 窗口）弹到最前，且 `-W` 还会干等 10 秒。
    if is_uterm_running():
        return False, RUNNING_NOT_READY_MESSAGE
    # 读得到设置就先在本地拦下，报得准、也不白起一次进程；读不到（None）照样请求启动，
    # uTerm 收到 `--launch-source cli` 会自己检查这两项，不满足就立刻退出。
    if on_demand_launch_allowed() is False:
        return False, _("uTerm 未运行，且设置中没有允许 CLI 按需启动。用户在 uTerm 设置 ▸ 命令行与技能 里"
                        "打开「允许 CLI 按需启动」之后，utermctl 会自己在后台把它起起来。")
    try:
        launcher = subprocess.Popen(
            launch_command(), stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
    except OSError as error:
        return False, _("无法唤起 uTerm 后台实例：{error}").format(error=error)

    try:
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            for path in socket_paths():
                if probe_socket_path(path) != "exists":
                    continue
                try:
                    exchange(path, {"id": str(uuid.uuid4()), "action": "ping"})
                    # 能回话就算就绪；门禁类错误留给真正的业务请求去报。
                    return True, None
                except (ConnectionRefusedError, OSError):
                    pass
            code = launcher.poll()
            if code is not None:
                if code != 0:
                    return False, _("无法唤起 uTerm 后台实例：{error}").format(
                        error=launcher.stderr.read().strip())
                return False, _("uTerm 拒绝了按需启动：需要在 uTerm 设置 ▸ 命令行与技能 里同时打开"
                                "「允许 CLI 按需启动」和「启用命令行接口」。")
            time.sleep(0.1)
        return False, LAUNCH_NOT_READY_MESSAGE
    finally:
        if launcher.poll() is None:
            launcher.terminate()
            try:
                launcher.wait(timeout=1)
            except subprocess.TimeoutExpired:
                launcher.kill()
