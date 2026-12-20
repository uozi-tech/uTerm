# ---------------------------------------------------------------------------
# 大文件传输：本地文件交给 uTerm，由它并行搬
#
# 客户端只做本地那一半：`get` 建好 `<目标>.part`、`put` 打开本地文件，然后把 fd 随请求
# 经 `SCM_RIGHTS` 交给 uTerm（沙盒 app 打不开任意本地路径）。沙盒进程往 fd 里写过的文件
# 会被系统打上 quarantine，下载成功后由这里去掉（`strip_quarantine`）。uTerm 在里面开 `--parallel` 条 SFTP 通道并行读写这个 fd，文件字节不走
# socket；同一条连接上每 0.5 秒回一行进度 `{"event":"progress","bytes",…,"done":[…]}`，
# 最后一行是结果。
#
# 断点续传：进度行里的 `done` 是新完成的段，客户端把它们并进 sidecar
# （`<本地路径>.utermctl-transfer.json`）。`--resume` 只请求缺的区间（`ranges`）；传到一半
# 撞上可重试的错误（连接断了、服务端忙）也是这样自动续上的，不从头来。
# ---------------------------------------------------------------------------

# 这些码重试没有意义：门禁、找不到、参数不对、远端已存在、密钥没信任、连接方式变弱了（要用户在
# uTerm 里确认）、这台 Mac 锁着屏（要人来解锁），以及本地磁盘 / 本地文件问题（重试改变不了事实）。
PERMANENT_CODES = frozenset([
    "control_disabled", "mutations_disabled", "host_sftp_only",
    "sudo_not_enabled", "sudo_password_unavailable", "sudo_password_rejected",
    "invalid_request", "not_implemented", "file_exists", "file_too_large",
    "permission_denied", "is_directory", "auth_failed", "device_locked", "weak_algorithms", "request_too_large",
    "local_read_failed", "local_write_failed", "local_failure",
    CODE_NOT_RUNNING, CODE_SOCKET_STALE,
])


def new_request(action, **fields):
    """带 id 的请求体；值为 None 的字段不出现在 JSON 里。"""
    body = {"id": str(uuid.uuid4()), "action": action}
    for key, value in fields.items():
        if value is not None:
            body[key] = value
    return body


def is_retryable(code):
    if code in PERMANENT_CODES:
        return False
    if code.endswith("_not_found") or code.endswith("_ambiguous"):
        return False
    return not code.startswith("host_key_")


def backoff(seconds):
    """退避。`UTERMCTL_SLEEP_TRACE`（自测专用）指向一个文件时只记账、不真的睡。"""
    if SLEEP_TRACE:
        try:
            with open(SLEEP_TRACE, "a") as handle:
                handle.write("%.3f\n" % seconds)
        except OSError:
            pass
        return
    time.sleep(seconds)


def send_with_retry(attempt):
    """把「一次尝试」按错误码退避重试。

    `attempt(previous)` 返回一条响应，`previous` 是上一次的失败响应（第一次是 None）。
    槽位满（`server_busy` / 服务端直接关连接时看到的 `empty_response`）更耐心：
    退避 0.5/1/2 s 后每 4 s 一次，约 1 分钟；其余可重试码 2 次（0.5 / 1 s）。
    """
    response = attempt(None)
    tries = 0
    while not response.get("ok"):
        code = response.get("code") or ""
        if not is_retryable(code):
            break
        delays = BUSY_RETRY_DELAYS if code in BUSY_CODES else RETRY_DELAYS
        if tries >= len(delays):
            break
        backoff(delays[tries])
        tries += 1
        response = attempt(response)
    return response


def parallel_for(args):
    value = getattr(args, "parallel", DEFAULT_PARALLEL)
    if value < 1 or value > MAX_PARALLEL:
        fail(_("--parallel 要在 1–{max} 之间，实得 {value}").format(max=MAX_PARALLEL, value="%d" % value))
    return value


def human(count):
    value = float(count)
    for unit in ("B", "KiB", "MiB"):
        if value < 1024:
            return "%d %s" % (count, unit) if unit == "B" else "%.1f %s" % (value, unit)
        value /= 1024.0
    return "%.2f GiB" % value


def clock(seconds):
    seconds = int(max(seconds, 0))
    return "%d:%02d" % (seconds // 60, seconds % 60)


class Progress(object):
    """stderr 上的一行进度。tty 上原地刷新；非 tty 或 `--quiet` 时不刷，只在结束
    打一行汇总（stdout 留给 JSON，进度绝不能污染它）。"""

    def __init__(self, label, total, live, silent=False):
        self.label = label
        self.total = total
        self.live = live and not silent
        self.silent = silent
        self.done = 0
        self.started = time.time()
        self.drawn = False
        self.last = 0.0

    def update(self, done):
        self.done = done
        now = time.time()
        if not self.live or now - self.last < 0.2:
            return
        self.last = now
        self.drawn = True
        sys.stderr.write("\r\033[K" + terminal_safe(self._line(now)))
        sys.stderr.flush()

    def _line(self, now):
        seconds = max(now - self.started, 0.001)
        speed = self.done / 1048576.0 / seconds
        remaining = (self.total - self.done) / 1048576.0 / speed if speed > 0 else 0
        return "%s %s / %s  %.1f MiB/s  ETA %s" % (
            self.label, human(self.done), human(self.total), speed, clock(remaining))

    def finish(self, note):
        if self.drawn:
            sys.stderr.write("\r\033[K")
            self.drawn = False
        if note and not self.silent:
            sys.stderr.write(terminal_safe(note) + "\n")
        sys.stderr.flush()


def merge_ranges(ranges):
    """[(offset, length)] → 按起点排序、相邻/重叠合并后的列表。"""
    merged = []
    for offset, length in sorted((int(o), int(n)) for o, n in ranges if int(n) > 0):
        if merged and offset <= merged[-1][0] + merged[-1][1]:
            end = max(merged[-1][0] + merged[-1][1], offset + length)
            merged[-1] = (merged[-1][0], end - merged[-1][0])
        else:
            merged.append((offset, length))
    return merged


def missing_ranges(done, total):
    """[0, total) 里还没完成的区间。"""
    gaps = []
    cursor = 0
    for offset, length in merge_ranges(done):
        if offset > cursor:
            gaps.append((cursor, offset - cursor))
        cursor = max(cursor, offset + length)
    if cursor < total:
        gaps.append((cursor, total - cursor))
    return gaps


class TransferState(object):
    """续传状态 sidecar：`<本地路径>.utermctl-transfer.json`（put / get 都写在本地）。

    为什么要它：并行传输失败留下的是**带空洞的文件**（get 那边还是满尺寸的 NUL 洞），
    按大小续传会永远跳过空洞、拼出一个悄悄错掉的文件。所以哪些区间成了必须显式记账：
    进度行一到就并进来、节流落盘（写 `.tmp` 再 rename），整趟成功后删掉。

    落盘的字段：version / direction（put|get）/ remotePath / localPath / totalBytes /
    identity（远端或本地文件的身份，续传前核对）/ done（已完成区间 [[offset, length], …]）
    """

    def __init__(self, path, direction, remote, local, total, identity, done=None):
        self.path = path
        self.direction = direction
        self.remote = remote
        self.local = local
        self.total = int(total)
        self.identity = identity
        self.done = merge_ranges(done or [])
        self.disabled = False
        self.armed = False
        self.note = None
        self.saved_at = 0.0

    @staticmethod
    def load(path):
        """读一份 sidecar；不存在 / 读不懂 / 版本对不上都当没有。"""
        try:
            with open(path, "r") as handle:
                body = json.load(handle)
        except (OSError, ValueError):
            return None
        if not isinstance(body, dict) or body.get("version") != SIDECAR_VERSION:
            return None
        return body

    @property
    def completed(self):
        return sum(length for _, length in self.done)

    def missing(self):
        return missing_ranges(self.done, self.total)

    def add(self, ranges):
        self.done = merge_ranges(self.done + [(r.get("offset", 0), r.get("length", 0))
                                             for r in ranges])
        now = time.time()
        if now - self.saved_at >= 0.5:
            self.save()

    def save(self):
        if self.disabled:
            return
        self.saved_at = time.time()
        body = {
            "version": SIDECAR_VERSION,
            "direction": self.direction,
            "remotePath": self.remote,
            "localPath": self.local,
            "totalBytes": self.total,
            "identity": self.identity,
            "done": [[offset, length] for offset, length in self.done],
            "updatedAt": round(self.saved_at, 3),
        }
        tmp = self.path + ".tmp"
        try:
            with open(tmp, "w") as handle:
                json.dump(body, handle)
                handle.flush()
                os.fsync(handle.fileno())
            os.replace(tmp, self.path)      # 原子：读的人要么看到旧的、要么看到新的
            self.armed = True
        except OSError as error:
            # 写不了状态文件（目录只读之类）不该让传输失败，但要说清「这趟不能续传」。
            self.disabled = True
            self.note = _("续传状态文件写不了（{error}）—— 这趟传完之前断了就没法 --resume").format(error=error)
            try:
                os.unlink(tmp)
            except OSError:
                pass

    def remove(self):
        for path in (self.path + ".tmp", self.path):
            try:
                os.unlink(path)
            except OSError:
                pass

    def hint(self, target):
        """失败时给用户的续传提示。"""
        if self.disabled:
            return _("没有续传状态（{note}）—— 删掉 {target} 整份重传").format(note=self.note, target=target)
        if not self.armed:
            return _("还没有任何区间完成 —— 整份重传（目标已存在时加 --force）")
        return _("续传状态在 {path}，加 --resume 接着传（别去动 {target}）").format(path=self.path, target=target)


def sidecar_path(local):
    return local + SIDECAR_SUFFIX


def local_identity(path):
    """put 的身份：本地源文件的大小 + mtime（纳秒）。"""
    info = os.stat(path)
    return {"size": info.st_size, "mtimeNs": info.st_mtime_ns}


def remote_identity(stat):
    """get 的身份：远端的大小 + mtime。"""
    return {"size": int((stat or {}).get("size") or 0),
            "modifiedAt": (stat or {}).get("modifiedAt")}


def identity_matches(saved, current):
    """大小必须一样；两边都有的时间戳也必须一样（少了一边就只认大小）。"""
    try:
        if int(saved.get("size", -1)) != int(current.get("size", -2)):
            return False
    except (TypeError, ValueError):
        return False
    for key in ("mtimeNs", "modifiedAt"):
        left, right = saved.get(key), current.get(key)
        if left is not None and right is not None and left != right:
            return False
    return True


def state_for(direction, args, local, total, identity):
    """按 `--resume` 与 sidecar 决定这趟从哪起。前置拒绝一律 `fail()`（退出码 2）。"""
    path = sidecar_path(local)
    if not args.resume:
        return TransferState(path, direction, args.path, local, total, identity)
    saved = TransferState.load(path)
    if saved is None:
        fail(_("没有续传状态文件 {path} —— 上一趟没留下可续的记录，去掉 --resume 整份重传").format(path=path))
    if saved.get("direction") != direction or saved.get("remotePath") != args.path:
        fail(_("续传状态文件 {path} 记的是 {saved_direction} {saved_remote}，与这次的 {direction} {remote} 不是一回事 —— "
               "删掉它，或换一个本地路径").format(
                   path=path, saved_direction=saved.get("direction"), saved_remote=saved.get("remotePath"),
                   direction=direction, remote=args.path))
    if not identity_matches(saved.get("identity") or {}, identity):
        fail(_("续传状态文件 {path} 记的文件已经变了（记的 {saved!r}，现在 {current!r}）—— 接着传会拼出一个"
               "错的文件。删掉它再整份重传").format(path=path, saved=saved.get("identity"), current=identity))
    return TransferState(path, direction, args.path, local, total, identity,
                         done=saved.get("done") or [])


def strip_quarantine(path):
    """去掉 uTerm 写入时系统打上的 `com.apple.quarantine`。

    文件虽然是这里建的，但沙盒进程经 fd 往里写，系统照样给它打上隔离标记（实测
    `0086;…;uTerm;`）—— 下载下来的脚本 / 可执行文件会因此被 Gatekeeper 拦。这个进程
    不在沙盒里，删得掉。没有这个属性（ENOATTR）或平台不支持都不是错。
    """
    try:
        import ctypes
        import ctypes.util
        libc = ctypes.CDLL(ctypes.util.find_library("c"), use_errno=True)
        libc.removexattr(os.fsencode(path), b"com.apple.quarantine", 0)
    except (OSError, AttributeError):
        pass


def local_sha256(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for block in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def is_mac(args):
    """这条命令的对象是不是一台 Mac（`mac …`）。`--mac` 可以不写，所以不能拿它有没有值来判断。"""
    return getattr(args, "mac_action", None) is not None or getattr(args, "is_mac", False)


def mac_target(args):
    """`mac` 字段里指明对象的那部分：点名的 Mac，加上「我在哪个终端里」。

    uTerm 开本机终端时把终端的编号写进 `UTERM_SESSION_ID`。带上它，uTerm 才能在没写 `--mac` 时现查
    「此刻是哪台设备在用这个终端」——设备会换（手机接管之后 Mac 又接管），所以环境变量里只有终端的编号，
    没有设备名。"""
    target = {}
    name = getattr(args, "mac", None)
    if name:
        target["target"] = name
    session = os.environ.get(ENV_SESSION)
    if session:
        target["session"] = session
    return target


def target_fields(args):
    """这次传输 / 查询的对象：一台 Mac（`mac …`）或 SSH 主机（`sftp …`）。"""
    if is_mac(args):
        return {"mac": mac_target(args)}
    return {"host": args.host}


def transfer_action(args, verb):
    return ("mac-" if is_mac(args) else "sftp-") + verb


def remote_sha256(args, path):
    """回 (十六进制, None) 或 (None, 说明)。远端两个工具都没有不算失败。"""
    if is_mac(args):
        response = send_request(new_request("mac-hash", path=path, **target_fields(args)))
        if not response.get("ok"):
            return None, _("那台 Mac 算 sha256 没成（{code}：{message}），跳过校验").format(
                code=response.get("code"), message=response.get("message") or "")
        return ((response.get("mac") or {}).get("sha256") or "").lower() or None, None
    host = args.host
    quoted = shlex.quote(path)
    command = ("sha256sum -- %s 2>/dev/null || shasum -a 256 -- %s"
               % (quoted, quoted))
    response = send_request(new_request(
        "run", host=host, command=command,
        timeoutSeconds=REMOTE_SHA256_TIMEOUT, maxLines=5))
    if not response.get("ok"):
        return None, _("远端算 sha256 没跑成（{code}：{message}），跳过校验").format(
            code=response.get("code"), message=response.get("message") or "")
    match = SHA256_RE.search((response.get("result") or {}).get("output") or "")
    if match is None:
        return None, _("远端既没有 sha256sum 也没有 shasum，跳过校验")
    return match.group(1).lower(), None


def verify_pair(args, local_path, total):
    """校验缺省开，但只对不小于 `VERIFY_MIN_BYTES` 的文件做：`run` 归「允许执行命令与
    写入」开关管，小文件的只读下载不该被它拖下水；大文件才值得多花一次远端哈希。"""
    verdict = {"sha256": None, "verified": False, "note": None, "remote": None}
    if not getattr(args, "verify", True):
        verdict["note"] = _("已用 --no-verify 关掉校验")
        return verdict
    if total < VERIFY_MIN_BYTES:
        verdict["note"] = _("小于 {size}，默认不做 sha256 校验").format(size=human(VERIFY_MIN_BYTES))
        return verdict
    verdict["sha256"] = local_sha256(local_path)
    remote, note = remote_sha256(args, args.path)
    verdict["remote"] = remote
    if remote is None:
        verdict["note"] = note
        return verdict
    verdict["verified"] = remote == verdict["sha256"]
    if not verdict["verified"]:
        verdict["note"] = _("sha256 不一致：本地 {local}，远端 {remote}").format(
            local=verdict["sha256"], remote=remote)
    return verdict


def remote_stat(args, path):
    """回 (stat 字典, None) 或 (None, 失败响应)。"""
    response = send_request(new_request(transfer_action(args, "stat"), path=path,
                                        **target_fields(args)))
    if not response.get("ok"):
        return None, response
    return (response.get("stat") or {}), None


def transfer_stats(kind, args, **fields):
    seconds = round(max(time.time() - fields["started"], 0.0), 3)
    moved = fields["bytes"]
    speed = round(moved / 1048576.0 / seconds, 2) if seconds > 0 and moved else 0.0
    return {
        "action": kind,
        "localPath": os.path.abspath(os.path.expanduser(args.local)),
        "remotePath": args.path,
        "bytes": moved,
        "totalBytes": fields["total"],
        "parallel": fields["parallel"],
        "seconds": seconds,
        "mbps": speed,                       # MiB/s
        "resumedFrom": fields["resumed"],
        "sha256": fields.get("sha256"),
        "verified": fields.get("verified", False),
        "verifyNote": fields.get("verifyNote"),
        # 失败后的恢复账：目标是不是半截的、还能不能 --resume、状态文件与半成品在哪。
        "incomplete": fields.get("incomplete", False),
        "resumable": fields.get("resumable", False),
        "statePath": fields.get("statePath"),
        "partPath": fields.get("partPath"),
    }


def transfer_failure(response, stats):
    """传输失败：保留服务端的 code / message（退出码沿用既有映射），附上已传的账。"""
    return {
        "id": response.get("id"),
        "ok": False,
        "code": response.get("code") or "operation_failed",
        "message": response.get("message") or _("传输失败"),
        "hostKey": response.get("hostKey"),
        "transfer": stats,
    }


def run_transfer(action, args, fd, state, workers, progress, base_fields):
    """发传输请求（带 fd），收进度、记账；可重试的失败按缺的区间自动续上。

    第一次按 `base_fields` 原样发（`put` 的覆盖语义就在这一次定）；之后的每次重试只要
    记账里有任何完成的区间，就改成只补 `ranges`，服务端不再动已有内容。
    """
    started_with = state.completed

    def on_progress(event):
        state.add(event.get("done") or [])
        progress.update(state.completed - started_with)

    def attempt(previous):
        fields = dict(base_fields)
        if previous is not None and state.done:
            fields["ranges"] = [{"offset": o, "length": n} for o, n in state.missing()]
            fields.pop("force", None)
        elif args.resume:
            fields["ranges"] = [{"offset": o, "length": n} for o, n in state.missing()]
        fields.update(target_fields(args))
        return send_request(new_request(action, path=args.path,
                                        parallel=workers, **fields),
                            fd=fd, on_progress=on_progress)

    response = send_with_retry(attempt)
    state.save()
    return response


def do_put(args):
    local = os.path.expanduser(args.local)
    if not os.path.isfile(local):
        fail(_("本地文件不存在：{path}").format(path=local))
    total = os.path.getsize(local)
    workers = parallel_for(args)
    started = time.time()
    state = state_for("put", args, local, total, local_identity(local))
    resumed = state.completed
    if args.resume and not state.missing():
        fail(_("续传状态文件 {path} 说这份文件已经传完了 —— 要重传就删掉它，或去掉 --resume "
               "加 --force").format(path=state.path))
    in_tree = getattr(args, "in_tree", False)
    if in_tree:
        state.disabled = True     # 整棵目录里的单个文件不留续传状态：重跑一遍就是续传
    progress = Progress("↑ " + os.path.basename(local), total - resumed,
                        sys.stderr.isatty() and not args.quiet, silent=in_tree)

    def stats(**extra):
        fields = dict(started=started, bytes=state.completed - resumed, total=total,
                      parallel=workers, resumed=resumed)
        fields.update(extra)
        return transfer_stats("put", args, **fields)

    try:
        fd = os.open(local, os.O_RDONLY)
    except OSError as error:
        progress.finish(_("上传失败（local_read_failed）：{error}").format(error=error))
        return transfer_failure(
            {"code": "local_read_failed", "message": _("{path}：{error}").format(path=local, error=error)},
            stats())
    try:
        response = run_transfer(transfer_action(args, "put"), args, fd, state, workers, progress,
                                {"force": True if args.force else None})
    finally:
        os.close(fd)

    if not response.get("ok") and response.get("code") == "file_exists" and not state.done:
        # 根本没开始传：不留续传状态，也不提 --resume（接着传的前提是上一趟传了一半）。
        state.remove()
        progress.finish(_("上传失败（file_exists）：远端已存在 {path}，要覆盖请加 --force").format(path=args.path))
        return transfer_failure(response, stats())
    if not response.get("ok"):
        moved = state.completed - resumed
        incomplete = state.completed > 0
        progress.finish(_("上传失败（{code}）：已传 {moved} / {total}。{incomplete}{hint}").format(
            code=response.get("code"), moved=human(moved), total=human(total),
            incomplete=(_("远端 {path} 现在是**不完整**的文件；").format(path=args.path)
                        if incomplete else ""),
            hint=state.hint(args.path)))
        return transfer_failure(response, stats(
            incomplete=incomplete, resumable=state.armed and not state.disabled,
            statePath=state.path if state.armed else None))

    if (response.get("transfer") or {}).get("rdmaVerified") is True:
        verdict = {"sha256": None, "verified": True, "note": "RDMA QP2 Merkle-SHA256", "remote": None}
    else:
        verdict = verify_pair(args, local, total)
    if state.note and verdict["note"] is None:
        verdict["note"] = state.note
    # 全部区间都成了：内容对不上是**内容**的问题，补区间补不回来，删掉状态文件整份重传。
    state.remove()
    return finish_transfer(_("上传"), args.path, progress, stats(
        bytes=total - resumed, sha256=verdict["sha256"], verified=verdict["verified"],
        verifyNote=verdict["note"]), verdict)


def do_get(args):
    local = os.path.expanduser(args.local)
    directory = os.path.dirname(os.path.abspath(local))
    if directory and not os.path.isdir(directory):
        fail(_("本地目录不存在：{path}").format(path=directory))
    if os.path.exists(local) and not (args.force or args.resume):
        fail(_("本地已存在 {path}；要覆盖请加 --force，要接着传请加 --resume").format(path=local))
    workers = parallel_for(args)
    started = time.time()
    # 成功之前绝不占用目标名：半截文件写在 `<目标>.part`，校验过了才 rename 过去。
    part = local + PART_SUFFIX

    stat, error = remote_stat(args, args.path)
    if error is not None:
        return transfer_failure(error, transfer_stats(
            "get", args, started=started, bytes=0, total=0, parallel=workers, resumed=0))
    size = int(stat.get("size") or 0)
    state = state_for("get", args, local, size, remote_identity(stat))
    resumed = state.completed
    if args.resume:
        if not os.path.exists(part):
            fail(_("续传状态文件 {path} 在，但半成品 {part} 不见了 —— 删掉状态文件重新下载").format(
                path=state.path, part=part))
        if not state.missing():
            fail(_("续传状态文件 {path} 说这份文件已经下完了 —— 要重下就删掉它，或去掉 --resume "
                   "加 --force").format(path=state.path))
    in_tree = getattr(args, "in_tree", False)
    if in_tree:
        state.disabled = True
    progress = Progress("↓ " + os.path.basename(local), size - resumed,
                        sys.stderr.isatty() and not args.quiet, silent=in_tree)

    def stats(**extra):
        fields = dict(started=started, bytes=state.completed - resumed, total=size,
                      parallel=workers, resumed=resumed)
        fields.update(extra)
        return transfer_stats("get", args, **fields)

    try:
        flags = os.O_RDWR | os.O_CREAT | (0 if args.resume else os.O_TRUNC)
        fd = os.open(part, flags, 0o644)
    except OSError as raised:
        progress.finish(_("下载失败（local_write_failed）：{error}").format(error=raised))
        return transfer_failure(
            {"code": "local_write_failed", "message": _("{path}：{error}").format(path=part, error=raised)},
            stats())
    try:
        response = run_transfer(transfer_action(args, "get"), args, fd, state, workers, progress, {})
    finally:
        os.close(fd)

    if not response.get("ok"):
        progress.finish(
            _("下载失败（{code}）：已收 {moved} / {total}。半成品在 {part}（目标 {target} 还没生成，内容**不完整**）；{hint}"
              ).format(code=response.get("code"), moved=human(state.completed - resumed), total=human(size),
                       part=part, target=local, hint=state.hint(part)))
        return transfer_failure(response, stats(
            incomplete=state.completed > 0, resumable=state.armed and not state.disabled,
            partPath=part, statePath=state.path if state.armed else None))

    strip_quarantine(part)
    if (response.get("transfer") or {}).get("rdmaVerified") is True:
        verdict = {"sha256": None, "verified": True, "note": "RDMA QP2 Merkle-SHA256", "remote": None}
    else:
        verdict = verify_pair(args, part, size)
    if state.note and verdict["note"] is None:
        verdict["note"] = state.note
    state.remove()
    mismatched = verdict["remote"] is not None and not verdict["verified"]
    if not mismatched:
        try:
            os.replace(part, local)       # 校验过了才占用目标名
        except OSError as raised:
            progress.finish(_("下载失败（local_write_failed）：{error}").format(error=raised))
            return transfer_failure(
                {"code": "local_write_failed",
                 "message": _("把 {part} 改名成 {target} 失败：{error}").format(
                     part=part, target=local, error=raised)},
                stats(partPath=part))
    return finish_transfer(_("下载"), local, progress, stats(
        bytes=size - resumed, sha256=verdict["sha256"], verified=verdict["verified"],
        verifyNote=verdict["note"], partPath=part if mismatched else None), verdict)


def finish_transfer(verb, target, progress, stats, verdict):
    summary = _("{verb}完成：{moved} → {target}，{total}，{parallel} 路，{seconds}s，{speed} MiB/s").format(
        verb=verb, moved=human(stats["bytes"]), target=target, total=human(stats["totalBytes"]),
        parallel="%d" % stats["parallel"], seconds="%.1f" % stats["seconds"], speed="%.2f" % stats["mbps"])
    if stats["resumedFrom"]:
        summary += _("（从 {size} 续传）").format(size=human(stats["resumedFrom"]))
    if verdict["remote"] is not None and not verdict["verified"]:
        # 区间都传完了，内容却对不上 —— 补区间补不回来，只能整份重传。
        where = (_("半成品留在 {part}（目标名没生成）").format(part=stats["partPath"])
                 if stats.get("partPath") else _("远端是完整大小但内容不对"))
        progress.finish(summary + "\n" + (verdict["note"] or ""))
        return {
            "id": str(uuid.uuid4()), "ok": False, "code": "checksum_mismatch",
            "message": ((verdict["note"] or _("sha256 不一致"))
                        + _(" —— {where}；续传状态已清掉，整份重传（去掉 --resume，"
                            "目标已存在时加 --force）").format(where=where)),
            "transfer": stats,
        }
    if stats["verified"]:
        summary += _("，sha256 已校验")
    elif verdict["note"]:
        summary += _("，未校验：{note}").format(note=verdict["note"])
    progress.finish(summary)
    return {"id": str(uuid.uuid4()), "ok": True, "code": "ok",
            "message": summary, "transfer": stats}
