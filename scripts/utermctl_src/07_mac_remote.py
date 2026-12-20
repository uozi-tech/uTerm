# ---------------------------------------------------------------------------
# 配对过的 Mac（`macs` / `mac …`）
#
# 对象是 uTerm 里配对过的另一台 Mac，走远控链路（局域网、直连或中继），那台 Mac 不用开 SSH。
# 单文件的 get / put 复用上面的传输（fd 交给 uTerm、并行、续传、校验）；整个目录的
# get -r / put -r / sync 由这里编排：本地这一半只有客户端碰得到（uTerm 在沙盒里）。
# ---------------------------------------------------------------------------

# 一条请求上限 1 MiB：直接写进请求里的文本留出 JSON 转义的余量，再大就走 put。
MAX_INLINE_TEXT = 512 * 1024
TREE_WORKERS = 4


def inline_text(args, missing):
    """`mac write` / `mac patch` 的内容：--text、--file 或标准输入。"""
    text = getattr(args, "text", None)
    source = getattr(args, "source", None)
    if text is not None and source:
        fail(_("--text 与 --file 只能给一个"))
    if text is None:
        if source:
            try:
                with open(os.path.expanduser(source), "rb") as handle:
                    data = handle.read()
            except OSError as error:
                fail(_("读不了 {path}：{error}").format(path=source, error=error))
        elif not sys.stdin.isatty():
            data = sys.stdin.buffer.read()
        else:
            fail(missing)
        try:
            text = data.decode("utf-8")
        except UnicodeDecodeError:
            fail(_("内容不是 UTF-8 文本：二进制文件用 `mac put`"))
    if len(text.encode("utf-8")) > MAX_INLINE_TEXT:
        fail(_("内容超过 {size}：先写到本地文件，再用 `mac put` 传").format(size=human(MAX_INLINE_TEXT)))
    return text


def make_mac_request(args):
    leaf = args.mac_action
    mac = mac_target(args)
    request = {"id": str(uuid.uuid4()), "action": "mac-" + leaf, "mac": mac}

    options = []
    for name, option in (("hidden", "hidden"), ("no_ignore", "noIgnore"),
                         ("ignore_case", "ignoreCase"), ("fixed", "fixed"),
                         ("parents", "parents"), ("recursive", "recursive"),
                         ("all", "all"), ("dry_run", "dryRun"), ("hash", "hash")):
        if getattr(args, name, False) is True:
            options.append(option)
    kind = getattr(args, "type", None)
    if kind:
        options.append("files" if kind == "f" else "directories")
    if options:
        mac["options"] = options

    for field, key in (("path", "path"), ("new_path", "newPath"), ("mode", "mode"),
                       ("max_bytes", "maxBytes"), ("wait", "waitSeconds"),
                       ("timeout", "timeoutSeconds"), ("max_duration", "maxDurationSeconds"),
                       ("max_lines", "maxLines")):
        value = getattr(args, field, None)
        if value is not None and value != "":
            request[key] = value
    for field, key in (("include", "include"), ("exclude", "exclude"), ("limit", "limit"),
                       ("depth", "depth"), ("context", "context"), ("tail", "tail"),
                       ("offset", "offset"), ("length", "length"), ("if_match", "ifMatch"),
                       ("strip", "strip"), ("newer", "seconds")):
        value = getattr(args, field, None)
        if value is not None:
            mac[key] = value
    if getattr(args, "force", False):
        request["force"] = True

    if leaf == "grep":
        mac["pattern"] = args.pattern
    elif leaf == "find":
        if args.name:
            mac["pattern"] = args.name
    elif leaf == "read":
        picked = [x for x in (args.line_range, args.head, args.tail, args.offset) if x is not None]
        if len(picked) > 1:
            fail(_("--lines / --head / --tail / --offset 只能给一种"))
        if args.line_range:
            first, _sep, last = args.line_range.partition(":")
            try:
                mac["startLine"] = int(first) if first else 1
                if last:
                    mac["endLine"] = int(last)
            except ValueError:
                fail(_("--lines 要写成 A:B（如 120:180），实得 {value}").format(value=args.line_range))
        if args.head is not None:
            mac["startLine"], mac["endLine"] = 1, args.head
    elif leaf == "ln":
        request["newPath"] = args.target
    elif leaf == "write":
        request["text"] = inline_text(args, _("缺少要写的内容：用 --text、--file，或从标准输入给"))
    elif leaf == "edit":
        mac["oldText"], mac["newText"] = args.old, args.new
    elif leaf == "patch":
        request["text"] = inline_text(args, _("缺少补丁：用 --text、--file，或从标准输入给"))
    elif leaf == "xattr":
        mac["attributeAction"] = args.attribute_action
        if args.attribute:
            mac["attribute"] = args.attribute
        if args.attribute_action != "list" and not args.attribute:
            fail(_("xattr {action} 要给属性名").format(action=args.attribute_action))
        if args.attribute_action == "set":
            if args.value is None:
                fail(_("xattr set 要给值"))
            request["text"] = args.value
    elif leaf == "run":
        request["command"] = command_string(args)
        if args.cwd:
            request["path"] = args.cwd
    return request


# ---------------------------------------------------------------------------
# 屏幕（computer use）：`mac screen` / `mac click` / `mac type` …
#
# 坐标默认是这台 Mac 最近一次整屏截图的像素（uTerm 记着那张图有多大），`--norm` 改收 0…1。
# 截图默认写成文件（临时目录的 uterm-screens/），JSON 里只给路径与宽高；`--base64` 才带原文。
# 第一次用（或授权结束后再用）时 uTerm 弹面板等人点「允许」：期间服务端先回一行
# `{"event":"notice","notice":"awaiting_approval"}`，这里在 stderr 提示一句。
# ---------------------------------------------------------------------------

ENV_AGENT = "UTERM_AGENT_NAME"
SCREEN_LEAVES = frozenset(["screen", "windows", "cursor", "click", "move", "down", "up", "drag",
                           "scroll", "key", "type", "focus", "wait", "release"])
SCREEN_DIRECT = {"screen": "mac-screen", "windows": "mac-windows", "cursor": "mac-cursor",
                 "release": "mac-release"}


def is_screen_leaf(args):
    return getattr(args, "action", None) == "mac" and getattr(args, "mac_action", None) in SCREEN_LEAVES


def parse_region(text):
    parts = [item.strip() for item in (text or "").split(",")]
    try:
        values = [float(item) for item in parts]
    except ValueError:
        values = []
    if len(values) != 4 or values[2] <= 0 or values[3] <= 0:
        fail(_("--region 要写成 X,Y,W,H（宽高大于 0），实得 {value}").format(value=text))
    return values


def make_screen_request(args):
    leaf = args.mac_action
    mac = mac_target(args)
    request = {"id": str(uuid.uuid4()), "action": SCREEN_DIRECT.get(leaf, "mac-act"), "mac": mac}
    if leaf == "release":
        return request
    agent = getattr(args, "agent", None) or os.environ.get(ENV_AGENT)
    if agent:
        mac["agent"] = agent
    screen = {}
    for field, key in (("window", "window"), ("display", "display"), ("max", "maxLongEdge"),
                       ("settle", "settleMillis")):
        value = getattr(args, field, None)
        if value is not None:
            screen[key] = value
    for field, key in (("jpeg", "jpeg"), ("no_cursor", "noCursor"), ("norm", "norm"), ("shot", "shot")):
        if getattr(args, field, False):
            screen[key] = True
    if getattr(args, "region", None):
        screen["region"] = parse_region(args.region)
    if screen:
        mac["screen"] = screen
    if leaf in SCREEN_DIRECT:
        return request

    act = {"kind": leaf}
    if leaf in ("click", "move", "down", "up", "scroll"):
        act["x"], act["y"] = args.x, args.y
    if getattr(args, "button", None):
        act["button"] = args.button
    if getattr(args, "count", None):
        act["count"] = args.count
    if getattr(args, "mods", None):
        act["modifiers"] = [item.strip() for item in args.mods.split(",") if item.strip()]
    if leaf == "drag":
        if len(args.points) < 4 or len(args.points) % 2:
            fail(_("drag 要成对给坐标，至少起点和终点两个点：X1 Y1 X2 Y2 [X3 Y3 …]"))
        act["path"] = [[args.points[i], args.points[i + 1]] for i in range(0, len(args.points), 2)]
        if args.duration is not None:
            act["millis"] = args.duration
    elif leaf == "scroll":
        act["direction"] = args.direction
        act["amount"] = args.amount
        if args.pixels:
            act["pixels"] = True
    elif leaf == "key":
        act["combo"] = args.combo
        if args.repeat is not None:
            act["repeatCount"] = args.repeat
        if args.hold is not None:
            act["holdMillis"] = args.hold
    elif leaf == "type":
        if args.stdin and args.text is not None:
            fail(_("要输入的文字和 --stdin 只能给一个"))
        if args.stdin:
            data = sys.stdin.buffer.read()
            try:
                text = data.decode("utf-8")
            except UnicodeDecodeError:
                fail(_("标准输入不是 UTF-8 文本"))
        elif args.text is not None:
            text = args.text
        else:
            fail(_("缺少要输入的文字：写在参数里，或用 --stdin"))
        if not text:
            fail(_("要输入的文字是空的"))
        act["text"] = text
    elif leaf == "focus":
        act["windowID"] = args.window_id
    elif leaf == "wait":
        act["millis"] = args.millis
    mac["act"] = act
    return request


def screenshot_path(args, name, fmt):
    """截图落在哪：`--out` 给了就用它，否则临时目录的 uterm-screens/<Mac>-<时间>.<格式>。"""
    if getattr(args, "out", None):
        return os.path.abspath(os.path.expanduser(args.out))
    folder = os.path.join(tempfile.gettempdir(), "uterm-screens")
    os.makedirs(folder, exist_ok=True)
    safe = "".join(ch if ch.isalnum() or ch in "-_" else "-" for ch in (name or "mac")).strip("-") or "mac"
    stamp = time.strftime("%Y%m%d-%H%M%S") + "-%03d" % int((time.time() % 1) * 1000)
    return os.path.join(folder, "%s-%s.%s" % (safe, stamp, "jpg" if fmt == "jpeg" else "png"))


def save_screenshot(response, args):
    """把响应里的截图写成文件，JSON 里换成路径（`--base64` 时原样保留，不写文件）。"""
    mac = response.get("mac") if response.get("ok") else None
    screen = (mac or {}).get("screen")
    if not isinstance(screen, dict) or not screen.get("base64") or getattr(args, "base64", False):
        return response
    try:
        data = base64.b64decode(screen["base64"])
        path = screenshot_path(args, mac.get("name"), screen.get("format"))
        with open(path, "wb") as handle:
            handle.write(data)
    except (OSError, ValueError, TypeError) as error:
        return {"id": response.get("id"), "ok": False, "code": "local_write_failed",
                "message": _("截图写不进本地文件：{error}").format(error=error)}
    del screen["base64"]
    screen["path"] = path
    return response


def screen_output(response, fmt, action):
    """屏幕动作的人类可读输出；回 None 表示交给通用逻辑。"""
    mac = response.get("mac") or {}
    if action == "mac-windows":
        header = ["id", "app", "title", "width", "height"]
        rows = [[cell(item.get(c)) for c in header] for item in mac.get("windows") or []]
        if not rows:
            return response.get("message") or ""
        return render_table(header, rows) if fmt == "table" else render_csv(header, rows)
    lines = [response.get("message") or ""]
    screen = mac.get("screen")
    if isinstance(screen, dict):
        size = "%s×%s" % (screen.get("width"), screen.get("height"))
        if screen.get("path"):
            lines.append("%s  %s" % (screen["path"], size))
        else:
            lines.append(size)
    state = mac.get("screenState") or {}
    if state.get("humanActive"):
        lines.append(_("-- 那台 Mac 前面有人在操作"))
    if state.get("locked"):
        lines.append(_("-- 那台 Mac 停在锁屏界面上"))
    return "\n".join(line for line in lines if line)


def mac_call(args, action, mac=None, **fields):
    target = mac_target(args)
    target.update(mac or {})
    return send_with_retry(lambda previous: send_request(new_request(action, mac=target, **fields)))


def remote_join(root, relative):
    return root.rstrip("/") + "/" + relative if relative else root


def excluded(name, patterns):
    return any(fnmatch.fnmatch(name, pattern) for pattern in patterns or [])


def epoch_of(stamp):
    """ISO8601（`2026-11-11T08:00:00Z`）→ 距 1970 的整秒；读不懂回 None。"""
    if not stamp:
        return None
    try:
        return int(datetime.datetime.fromisoformat(stamp.replace("Z", "+00:00")).timestamp())
    except ValueError:
        return None


def remote_tree(args, root, patterns):
    """逐层列一棵远端目录树。回 (目录相对路径列表, {文件相对路径: 条目}, 跳过的符号链接, 失败响应)。"""
    directories, files, links = [], {}, []
    queue = [""]
    while queue:
        relative = queue.pop(0)
        response = mac_call(args, "mac-ls", path=remote_join(root, relative))
        if not response.get("ok"):
            return None, None, None, response
        for entry in response.get("entries") or []:
            name = entry.get("name") or ""
            if name in ("", ".", "..") or excluded(name, patterns):
                continue
            child = relative + "/" + name if relative else name
            if entry.get("isSymlink"):
                links.append(child)
            elif entry.get("isDirectory"):
                directories.append(child)
                queue.append(child)
            else:
                files[child] = entry
    return directories, files, links, None


def local_tree(root, patterns):
    """回 (目录相对路径列表, {文件相对路径: os.stat_result}, 跳过的符号链接)。"""
    directories, files, links = [], {}, []
    for current, names, leaves in os.walk(root):
        names[:] = sorted(n for n in names if not excluded(n, patterns))
        base = os.path.relpath(current, root)
        base = "" if base == "." else base
        for name in list(names):
            child = os.path.join(base, name) if base else name
            if os.path.islink(os.path.join(current, name)):
                links.append(child)
                names.remove(name)
            else:
                directories.append(child)
        for name in sorted(leaves):
            if excluded(name, patterns):
                continue
            child = os.path.join(base, name) if base else name
            full = os.path.join(current, name)
            if os.path.islink(full):
                links.append(child)
            elif os.path.isfile(full):
                files[child] = os.stat(full)
    return directories, files, links


def transfer_one(args, direction, local, remote, force=True):
    """整棵目录里的一个文件。回 None（成了）或 {path, code, message}。"""
    one = argparse.Namespace(mac=args.mac, is_mac=True, host=None, path=remote, local=local, force=force,
                             resume=False, parallel=getattr(args, "parallel", DEFAULT_PARALLEL),
                             verify=False, quiet=True, in_tree=True)
    try:
        if direction == "down":
            os.makedirs(os.path.dirname(os.path.abspath(local)), exist_ok=True)
            response = do_get(one)
        else:
            response = do_put(one)
    except SystemExit:
        return {"code": "local_failure", "message": _("本地这边没法传（已存在且没给 --force，或读写不了）")}
    except BaseException as raised:      # noqa: BLE001
        return {"code": "local_failure", "message": "%s: %s" % (type(raised).__name__, raised)}
    if response.get("ok"):
        return None
    return {"code": response.get("code") or "operation_failed", "message": response.get("message") or ""}


def transfer_many(args, direction, jobs, label, after=None):
    """并行传一批文件。`jobs` 是 [(相对路径, 本地路径, 远端路径, 字节数)]。回 (成了的相对路径, 失败列表, 字节数)。"""
    force = getattr(args, "force", True)
    total = sum(job[3] for job in jobs)
    progress = Progress(label, total, sys.stderr.isatty() and not getattr(args, "quiet", False))
    lock = threading.Lock()
    done, failed, moved = [], [], [0]

    def work(job):
        relative, local, remote, size = job
        failure = transfer_one(args, direction, local, remote, force=force)
        if failure is None and after is not None:
            after(job)
        with lock:
            if failure is None:
                done.append(relative)
                moved[0] += size
            else:
                failure["path"] = relative
                failed.append(failure)
            progress.update(moved[0])

    if jobs:
        with concurrent.futures.ThreadPoolExecutor(max_workers=TREE_WORKERS) as pool:
            list(pool.map(work, jobs))
    progress.finish(None)
    return sorted(done), sorted(failed, key=lambda item: item["path"]), moved[0]


def tree_response(verb, summary, failed, **payload):
    payload["failed"] = failed
    ok = not failed
    message = summary if ok else summary + _("；{count} 个没成，见 failed").format(count=len(failed))
    sys.stderr.write(terminal_safe(_("{verb}：{message}").format(verb=verb, message=message)) + "\n")
    return {"id": str(uuid.uuid4()), "ok": ok, "code": "ok" if ok else "operation_failed",
            "message": message, "tree": payload}


def do_mac_tree(args, direction):
    """`mac get -r` / `mac put -r`。"""
    if args.resume:
        fail(_("整个目录不用 --resume：重跑一遍（加 --force）或用 `mac sync`，已经一样的文件不会重传"))
    local = os.path.abspath(os.path.expanduser(args.local))
    started = time.time()
    if direction == "down":
        if os.path.exists(local) and not os.path.isdir(local):
            fail(_("本地 {path} 不是目录").format(path=local))
        directories, files, links, error = remote_tree(args, args.path, None)
        if error is not None:
            return error
        os.makedirs(local, exist_ok=True)
        for relative in directories:
            os.makedirs(os.path.join(local, relative), exist_ok=True)
        jobs = [(relative, os.path.join(local, relative), remote_join(args.path, relative),
                 int(entry.get("size") or 0)) for relative, entry in sorted(files.items())]
    else:
        if not os.path.isdir(local):
            fail(_("本地目录不存在：{path}").format(path=local))
        directories, files, links = local_tree(local, None)
        for relative in [""] + directories:
            response = mac_call(args, "mac-mkdir", mac={"options": ["parents"]},
                                path=remote_join(args.path, relative))
            if not response.get("ok"):
                return response
        jobs = [(relative, os.path.join(local, relative), remote_join(args.path, relative), info.st_size)
                for relative, info in sorted(files.items())]
    done, failed, moved = transfer_many(args, direction, jobs,
                                        ("↓ " if direction == "down" else "↑ ") + os.path.basename(local))
    seconds = round(time.time() - started, 3)
    summary = _("{files} 个文件，{size}，{directories} 个目录，{seconds}s").format(
        files=len(done), size=human(moved), directories=len(directories), seconds="%.1f" % seconds)
    if links:
        summary += _("；跳过 {count} 个符号链接").format(count=len(links))
    return tree_response(_("下载完成") if direction == "down" else _("上传完成"), summary, failed,
                         localPath=local, remotePath=args.path, files=len(done), bytes=moved,
                         directories=len(directories), skippedLinks=links, seconds=seconds)


def do_mac_sync(args):
    """`mac sync up|down`：只传大小或修改时间不一样的文件，传完把修改时间对齐。"""
    local = os.path.abspath(os.path.expanduser(args.local))
    up = args.direction == "up"
    started = time.time()
    if up and not os.path.isdir(local):
        fail(_("本地目录不存在：{path}").format(path=local))
    if not up and os.path.exists(local) and not os.path.isdir(local):
        fail(_("本地 {path} 不是目录").format(path=local))

    local_dirs, local_files, local_links = local_tree(local, args.exclude) if os.path.isdir(local) else ([], {}, [])
    remote_dirs, remote_files, remote_links, error = remote_tree(args, args.path, args.exclude)
    if error is not None:
        if error.get("code") != "file_not_found" or not up:
            return error
        remote_dirs, remote_files, remote_links = [], {}, []    # 目标还不存在：整份传过去

    def remote_hash(relative):
        response = mac_call(args, "mac-hash", path=remote_join(args.path, relative))
        return ((response.get("mac") or {}).get("sha256") or "").lower() if response.get("ok") else None

    source = local_files if up else remote_files
    target = remote_files if up else local_files
    changed, unchanged, retime = [], 0, []
    for relative in sorted(source):
        local_info, remote_entry = local_files.get(relative), remote_files.get(relative)
        if relative not in target:
            changed.append(relative)
            continue
        if local_info.st_size != int(remote_entry.get("size") or 0):
            changed.append(relative)
            continue
        if int(local_info.st_mtime) == epoch_of(remote_entry.get("modifiedAt")):
            unchanged += 1
            continue
        if args.checksum and local_sha256(os.path.join(local, relative)) == remote_hash(relative):
            retime.append(relative)      # 内容一样，只是时间不同：对齐时间，不传
            unchanged += 1
            continue
        changed.append(relative)
    extra = sorted(set(target) - set(source)) if args.delete else []

    if args.dry_run:
        message = _("要传 {changed} 个文件，{unchanged} 个不用动").format(changed=len(changed), unchanged=unchanged)
        if extra:
            message += _("，要删 {count} 个").format(count=len(extra))
        return {"id": str(uuid.uuid4()), "ok": True, "code": "ok",
                "message": message + _("（--dry-run，没有动文件）"),
                "sync": {"direction": args.direction, "dryRun": True, "transfer": changed,
                         "delete": extra, "unchanged": unchanged}}

    def align(relative):
        """把目标的修改时间设成和源一样：下次同步靠它判断「没变」。"""
        if up:
            mac_call(args, "mac-touch", mac={"seconds": int(local_files[relative].st_mtime)},
                     path=remote_join(args.path, relative))
        else:
            stamp = epoch_of(remote_files[relative].get("modifiedAt"))
            if stamp is not None:
                os.utime(os.path.join(local, relative), (stamp, stamp))

    if up:
        for relative in [""] + local_dirs:
            response = mac_call(args, "mac-mkdir", mac={"options": ["parents"]},
                                path=remote_join(args.path, relative))
            if not response.get("ok"):
                return response
    else:
        os.makedirs(local, exist_ok=True)
        for relative in remote_dirs:
            os.makedirs(os.path.join(local, relative), exist_ok=True)

    def size_of(relative):
        return local_files[relative].st_size if up else int(remote_files[relative].get("size") or 0)

    jobs = [(relative, os.path.join(local, relative), remote_join(args.path, relative), size_of(relative))
            for relative in changed]
    args.force = True
    done, failed, moved = transfer_many(args, "up" if up else "down", jobs,
                                        ("↑ " if up else "↓ ") + os.path.basename(local),
                                        after=lambda job: align(job[0]))
    for relative in retime:
        align(relative)

    deleted = []
    for relative in extra:
        if up:
            response = mac_call(args, "mac-trash", path=remote_join(args.path, relative))
            if response.get("ok"):
                deleted.append(relative)
            else:
                failed.append({"path": relative, "code": response.get("code"), "message": response.get("message")})
        else:
            try:
                os.remove(os.path.join(local, relative))
                deleted.append(relative)
            except OSError as raised:
                failed.append({"path": relative, "code": "local_write_failed", "message": str(raised)})

    seconds = round(time.time() - started, 3)
    summary = _("传了 {files} 个文件（{size}），{unchanged} 个没变").format(
        files=len(done), size=human(moved), unchanged=unchanged)
    if deleted:
        summary += (_("，删了 {count} 个（在那台 Mac 的废纸篓里）") if up
                    else _("，删了 {count} 个")).format(count=len(deleted))
    links = local_links if up else remote_links
    if links:
        summary += _("；跳过 {count} 个符号链接").format(count=len(links))
    ok = not failed
    message = summary if ok else summary + _("；{count} 个没成，见 failed").format(count=len(failed))
    sys.stderr.write(terminal_safe(_("同步完成：{message}").format(message=message)) + "\n")
    return {"id": str(uuid.uuid4()), "ok": ok, "code": "ok" if ok else "operation_failed", "message": message,
            "sync": {"direction": args.direction, "dryRun": False, "transferred": done, "deleted": deleted,
                     "unchanged": unchanged, "bytes": moved, "failed": failed, "skippedLinks": links,
                     "seconds": seconds}}
