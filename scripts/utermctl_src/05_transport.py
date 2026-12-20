# 名字里正常会有、打到终端里也无害的格式字符（Unicode Cf）：ZWNJ（波斯文、印度诸文字）、ZWJ（emoji 组合）、
# 软连字符，以及 uTerm 给非 UTF-8 文件名转义时的结束符 WORD JOINER（`RemoteName`，去掉了那个名字就对不上了）。
_BENIGN_FORMAT = {0x200C, 0x200D, 0x00AD, 0x2060}


def _is_unsafe_char(char):
    """C0 / C1 控制字符、DEL 与其余 Unicode Cf（双向覆盖 / 隔离符、标签字符……）：打到终端里会被当成
    控制命令，或者把文字显示成别的样子、藏进看不见的字。规则同 USSHKit 的 `SSHPeerText.sanitize`，
    只是放过上面那几个正常名字里会有的格式字符。"""
    code = ord(char)
    if code in _BENIGN_FORMAT:
        return False
    return code < 0x20 or 0x7F <= code <= 0x9F or unicodedata.category(char) == "Cf"


def _safe_units(text, whitespace_as_space):
    """把文字拆成显示单位：安全的字符原样；不安全的写成看得见的 `<U+202E>`（一个单位，截断时不会从中间切开）。
    `whitespace_as_space`：给人读的提示把换行、制表换成空格；表格里的名字也一样（一格一行）。"""
    if not isinstance(text, str):
        text = str(text)
    units = []
    for char in text:
        if whitespace_as_space and char in "\t\n\r\v\f\x85\u2028\u2029":
            units.append(" ")
        elif _is_unsafe_char(char):
            units.append("<U+%04X>" % ord(char))
        else:
            units.append(char)
    return units


def terminal_safe(text):
    """服务器给的文字（远端文件名、SFTP 的报错原话）直接打到终端之前过一遍：空白类控制字符换成空格，
    其余控制字符与双向覆盖之类的格式字符写成看得见的 `<U+XXXX>`（不丢，也不起作用）。
    只用于给人看的表格与提示；JSON 走 `as_json`，那里一字不差。"""
    return "".join(_safe_units(text, whitespace_as_space=True))


def human_safe(text):
    """给人看的整段输出（多行）：同 `terminal_safe`，但换行与制表符留着（表格、提示都是多行的）。"""
    if not isinstance(text, str):
        text = str(text)
    out = []
    for char in text:
        if char in "\n\t":
            out.append(char)
        elif _is_unsafe_char(char):
            out.append("<U+%04X>" % ord(char))
        else:
            out.append(char)
    return "".join(out)


class Payload(str):
    """原样输出、边界上不动的内容：JSON（已经转义好）、远端命令的输出、文件正文、读屏。
    其余给人看的文字（提示、表格、服务器的报错原话、远端路径）都在 `emit` 那里过 `human_safe`。"""


def emit(text, stream=None):
    """stdout 的唯一出口：`Payload` 原样写，别的先过 `human_safe`。"""
    stream = stream or sys.stdout
    stream.write((text if isinstance(text, Payload) else human_safe(text)) + "\n")


def clip_safe(text, limit):
    """`terminal_safe` 之后最多 `limit` 个字符，超出的截掉、补「…」；不会把 `<U+XXXX>` 切成两半。"""
    units = _safe_units(text, whitespace_as_space=True)
    if sum(len(unit) for unit in units) <= limit:
        return "".join(units)
    kept, used = [], 0
    for unit in units:
        if used + len(unit) > limit - 1:
            break
        kept.append(unit)
        used += len(unit)
    return "".join(kept) + "…"


def fail(message):
    sys.stderr.write(terminal_safe(message) + "\n")
    sys.exit(EXIT_LOCAL)


def send_request(request, fd=None, on_progress=None):
    """发一条请求。`fd` 给了就随请求经 `SCM_RIGHTS` 交给 uTerm（`sftp-get` / `sftp-put`
    的本地文件）；`on_progress` 收传输期间的进度行。"""
    paths = socket_paths()
    stale = []
    permission_denied = []
    found_socket = False
    for path in paths:
        state = probe_socket_path(path)
        if state == "permission_denied":
            permission_denied.append(path)
            continue
        if state != "exists":
            continue
        found_socket = True
        try:
            return exchange(path, request, fd, on_progress)
        except ConnectionRefusedError:
            # 文件在、没人监听 = 上一个实例被强杀（Xcode 重新 Run、崩溃）留下的残留，
            # 它自己没机会 unlink。和「uTerm 没装/没开」是两回事，别混成一个错。
            stale.append(path)
        except PermissionError:
            permission_denied.append(path)
        except OSError as error:
            return {
                "id": request.get("id"),
                "ok": False,
                "code": "socket_error",
                "message": "%s: %s" % (path, error),
            }
    if permission_denied and not stale:
        return {
            "id": request.get("id"),
            "ok": False,
            "code": "socket_error",
            "message": _("当前进程无权访问 uTerm 的 IPC socket（{paths}）。"
                         "在系统设置 ▸ 隐私与安全性 里允许当前终端或应用访问其他 App 的数据，或检查沙盒权限。"
                         ).format(paths=_("、").join(permission_denied)),
        }
    # Only launch before the business request has been delivered. Once exchange() accepted
    # bytes, an unknown result is returned as-is and is never replayed automatically.
    launch_error = None
    if not found_socket or stale:
        started, launch_error = start_background_and_wait()
        if started:
            for path in paths:
                if probe_socket_path(path) == "exists":
                    try:
                        return exchange(path, request, fd, on_progress)
                    except (ConnectionRefusedError, OSError):
                        continue
        elif launch_error and not found_socket:
            return (socket_path_too_long_response(request, paths, launch_error)
                    or {"id": request.get("id"), "ok": False,
                        "code": CODE_NOT_RUNNING, "message": launch_error})
    if stale:
        return {
            "id": request.get("id"),
            "ok": False,
            "code": CODE_SOCKET_STALE,
            "message": (_("socket 文件还在但没有进程在监听（{paths}）。"
                          "uTerm 多半正在重启或刚被强制退出 —— 等它起来后重试一次；"
                          "若 uTerm 确实没在运行，这个文件会在下次启动时自动清掉。"
                          ).format(paths=_("、").join(stale))
                        # 残留 socket 时也试过按需启动：没起来的原因别吞掉，否则调用方只会干等。
                        + (_(" 按需启动没成功：{error}").format(error=launch_error)
                           if launch_error else "")),
        }
    too_long = socket_path_too_long_response(request, paths, launch_error)
    if too_long:
        return too_long
    return {
        "id": request.get("id"),
        "ok": False,
        "code": CODE_NOT_RUNNING,
        "message": _("uTerm 的 IPC socket 不存在（试过 {paths}）。"
                     "确认 uTerm 正在运行，且设置 ▸ 命令行与技能 里已打开「启用命令行接口」。"
                     ).format(paths=_("、").join(paths)),
    }


class ServerSilent(Exception):
    """uTerm 连续 `CLIENT_IDLE_TIMEOUT` 秒一个字节都没发（连心跳都没有）。"""


def show_notice(notice):
    """服务端处理途中的提示：只进 stderr，不混进 stdout 的 JSON。"""
    if notice == "awaiting_approval":
        sys.stderr.write(terminal_safe(_("等待你在这台 Mac 的 uTerm 里点「允许」，让程序操作那台 Mac 的屏幕（90 秒内）…")) + "\n")
        sys.stderr.flush()
    elif notice == "awaiting_consent":
        sys.stderr.write(terminal_safe(_("那台 Mac 屏上有系统授权框：等待你在这台 Mac 的 uTerm 里确认这次操作（90 秒内）…")) + "\n")
        sys.stderr.flush()
    elif notice == "awaiting_provider_confirm":
        sys.stderr.write(terminal_safe(_("等待你在 uTerm 里确认添加这个 Provider（90 秒内）…")) + "\n")
        sys.stderr.flush()


def read_response(sock, on_progress=None):
    """读到 EOF，一行一行处理：空行是心跳，`{"event":"progress"}` 交给 `on_progress`，
    其余那一行是最终响应。读不到响应返回 None。

    socket 超时是**每次 recv** 的，心跳 / 进度一到就重新计时。
    """
    buffered = b""
    final = [None]
    leftovers = []      # 不是单行 JSON 的行（兜底：多行格式的响应）

    def consume(line):
        line = line.strip()
        if not line:
            return
        try:
            body = json.loads(line.decode("utf-8"))
        except ValueError:
            leftovers.append(line)
            return
        if isinstance(body, dict) and body.get("event") == "progress":
            if on_progress is not None:
                on_progress(body)
        elif isinstance(body, dict) and body.get("event") == "notice":
            show_notice(body.get("notice"))
        elif isinstance(body, dict):
            final[0] = body

    try:
        while True:
            chunk = sock.recv(65536)
            if not chunk:
                break
            buffered += chunk
            while b"\n" in buffered:
                line, buffered = buffered.split(b"\n", 1)
                consume(line)
    except socket.timeout:
        raise ServerSilent()
    except OSError:
        # 对端已经把连接拆了；已经收到的那部分仍然可能是完整的一条响应。
        pass
    consume(buffered)
    if final[0] is None and leftovers:
        # 服务端一行一个 JSON；万一碰上把响应排成多行的实现，把剩下的行拼回去再解一次。
        try:
            body = json.loads(b"\n".join(leftovers).decode("utf-8"))
            if isinstance(body, dict):
                final[0] = body
        except ValueError:
            pass
    return final[0]


def exchange(path, request, fd=None, on_progress=None):
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    sock.settimeout(CLIENT_IDLE_TIMEOUT)
    try:
        return _exchange(sock, path, request, fd, on_progress)
    except ServerSilent:
        return {
            "id": request.get("id"),
            "ok": False,
            "code": "client_timeout",
            "message": _("uTerm 连续 {seconds} 秒没有任何回应（处理中每 10 秒一次的心跳也没有），"
                         "多半是 uTerm 本身卡住了；请求可能已经执行了一部分。"
                         ).format(seconds="%d" % CLIENT_IDLE_TIMEOUT),
        }
    finally:
        sock.close()


def _exchange(sock, path, request, fd=None, on_progress=None):
    try:
        sock.connect(path)
        payload = json.dumps(request).encode("utf-8")
        try:
            if fd is None:
                sock.sendall(payload)
            else:
                # fd 挂在第一段数据上（SCM_RIGHTS）；没发完的部分照常补。
                sent = sock.sendmsg(
                    [payload], [(socket.SOL_SOCKET, socket.SCM_RIGHTS, array.array("i", [fd]))])
                if sent < len(payload):
                    sock.sendall(payload[sent:])
            sock.shutdown(socket.SHUT_WR)
        except (BrokenPipeError, ConnectionResetError):
            # 服务端可能**在我们写完之前**就回了一条响应并关掉连接（请求体超限之类）。
            # AF_UNIX 上已经写回的数据不会因对端 close 而丢，所以先把它读出来：
            # 读到 JSON 就按正常响应处理，读不到才把 EPIPE 报成 socket_error。
            response = read_response(sock, on_progress)
            if response is not None:
                return response
            raise
        response = read_response(sock, on_progress)
    except socket.timeout:
        # connect / send 阶段的超时同样是「uTerm 不回应」。
        raise ServerSilent()
    if response is None:
        return {
            "id": request.get("id"),
            "ok": False,
            "code": "empty_response",
            "message": _("uTerm IPC 返回了空响应或读不懂的内容"),
        }
    return response


def exit_code_for(response):
    if response.get("ok"):
        return EXIT_OK
    code = response.get("code") or ""
    # `server_busy` 与 `empty_response` 是同一件事的两种表现（服务端槽位满，后者是它
    # 直接关连接）；`local_*` 是客户端自己的磁盘 / 本地文件问题 —— 都归「本地」这一档。
    if code in (CODE_NOT_RUNNING, CODE_SOCKET_STALE, CODE_SOCKET_PATH_TOO_LONG,
                "socket_error", "empty_response",
                "server_busy", "local_read_failed", "local_write_failed",
                "local_failure",
                # 运行 uTerm 的这台 Mac 锁着屏，签不了名：请求没有发出去过。
                "device_locked"):
        return EXIT_LOCAL
    if code in ("control_disabled", "mutations_disabled", "host_sftp_only", "rule_protected",
                "sudo_not_enabled", "sudo_password_unavailable",
                # 屏幕：人没允许 / 停掉了 / 没确认系统授权框上的动作，那台 Mac 没开远程桌面或没有授权。
                "authorization_denied", "consent_denied", "grant_stopped", "stopped_on_mac",
                "desktop_disabled", "screen_permission", "no_control"):
        return EXIT_GATED
    if code == "provider_busy":
        return EXIT_LOCAL
    if code == "provider_failed":
        return EXIT_REMOTE
    if code == "window_gone":
        return EXIT_NOT_FOUND
    if code == "mac_too_old":
        return EXIT_REMOTE
    if code == "authorization_timeout":
        return EXIT_TIMEOUT
    if code.endswith("_not_found") or code.endswith("_ambiguous"):
        return EXIT_NOT_FOUND
    if (code in ("connect_failed", "auth_failed", "weak_algorithms", "forward_failed", "relay_unreachable",
                 "sudo_password_rejected")
            or code.startswith("host_key_") or code.endswith("_refused")):
        return EXIT_REMOTE
    if code in ("command_timeout", "handler_timeout", "client_timeout"):
        return EXIT_TIMEOUT
    # run-many / quick-run：全失败按「远端失败」报，有成有败单独给一档，
    # 好让脚本能区分「一台都没成」和「大部分成了」。
    if code == "run_failed":
        return EXIT_REMOTE
    if code == "run_partial_failure":
        return EXIT_PARTIAL
    return EXIT_OTHER
