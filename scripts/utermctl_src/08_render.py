MAC_COLUMNS = ["name", "role", "current", "onLocalNetwork", "onRelay", "connected", "path", "supportsFiles", "id"]


def mac_output(response, fmt, action):
    """`macs` / `mac …` 的人类可读输出；回 None 表示交给通用的表格逻辑。"""
    mac = response.get("mac") or {}
    if action == "macs":
        items = mac.get("macs") or []
        columns = MAC_COLUMNS
        if any(item.get("provider") for item in items):
            # Provider 列出的 Mac（role 为 provider）：多一列说明经哪个 Provider。
            columns = MAC_COLUMNS[:-1] + ["provider"] + MAC_COLUMNS[-1:]
        rows = [[cell(item.get(c)) for c in columns] for item in items]
        if not rows:
            return response.get("message") or _("没有配对过的 Mac")
        return render_table(columns, rows) if fmt == "table" else render_csv(columns, rows)
    if action == "mac-run":
        return run_output(response)
    if action == "mac-shares":
        roots = mac.get("roots")
        if not roots:
            return response.get("message") or ""
        rows = [[item.get("path", ""), _("读写") if item.get("writable") else _("只读")] for item in roots]
        return render_table(["path", "access"], rows) if fmt == "table" else render_csv(["path", "access"], rows)
    payload = response.get("file")
    if isinstance(payload, dict):
        if payload.get("text") is not None:
            return Payload(payload["text"])
        return _("-- {path} 不是 UTF-8 文本（{bytes} 字节）：用 `mac get` 下载后本地处理").format(
            path=payload.get("path", "?"), bytes=payload.get("bytes", "?"))
    if action == "mac-grep":
        matches = mac.get("matches") or []
        if fmt == "csv":
            return render_csv(["path", "line", "text"],
                              [[m.get("path", ""), str(m.get("line", "")), m.get("text", "")] for m in matches])
        lines = []
        for m in matches:
            first = m.get("line", 0) - len(m.get("before") or [])
            for offset, text in enumerate(m.get("before") or []):
                lines.append("%s-%d- %s" % (m.get("path"), first + offset, text))
            lines.append("%s:%d: %s" % (m.get("path"), m.get("line", 0), m.get("text", "")))
            for offset, text in enumerate(m.get("after") or []):
                lines.append("%s-%d- %s" % (m.get("path"), m.get("line", 0) + 1 + offset, text))
            if m.get("before") or m.get("after"):
                lines.append("--")
        lines.append("-- " + (response.get("message") or ""))
        return "\n".join(lines)
    if action == "mac-find":
        header = ["path", "kind", "size", "modifiedAt"]
        found = mac.get("found") or []
        if any(item.get("sha256") for item in found):
            header.append("sha256")
        rows = [[cell(item.get("path")), "dir" if item.get("isDirectory") else "file", cell(item.get("size")),
                 cell(item.get("modifiedAt"))] + ([cell(item.get("sha256"))] if "sha256" in header else [])
                for item in found]
        if not rows:
            return response.get("message") or ""
        body = render_table(header, rows, limit=200) if fmt == "table" else render_csv(header, rows)
        return body + ("\n-- " + response.get("message", "") if mac.get("truncated") else "")
    if action in ("mac-ls", "mac-stat"):
        return None
    if mac.get("text") is not None and action in ("mac-read", "mac-tree", "mac-patch", "mac-xattr"):
        body = mac["text"].rstrip("\n")
        note = "\n" + human_safe("-- " + (response.get("message") or "")) \
            if action == "mac-read" or mac.get("truncated") else ""
        # 读文件的正文原样给；目录树、补丁结果、扩展属性是对面报的名字，照常在出口消毒。
        return Payload(body + note) if action == "mac-read" else body + note
    if action == "mac-xattr" and mac.get("names") is not None:
        return "\n".join(mac["names"]) or _("（没有扩展属性）")
    if action == "mac-wait-change" and mac.get("names"):
        return "\n".join(mac["names"]) + "\n-- " + (response.get("message") or "")
    if action in ("mac-get", "mac-put", "mac-sync"):
        return as_json(response)
    return response.get("message") or as_json(response)


TRANSFER_COLUMNS = ["action", "localPath", "remotePath", "bytes", "totalBytes",
                    "parallel", "seconds", "mbps", "resumedFrom",
                    "sha256", "verified", "verifyNote",
                    "incomplete", "resumable", "statePath", "partPath"]


def render_transfer(response, fmt):
    # 失败响应一律原样打 JSON —— 与别的动作一致，模型要读 code / hostKey。
    if fmt == "json" or not response.get("ok"):
        return as_json(response)
    transfer = response.get("transfer") or {}
    header = [_("字段"), _("值")]
    rows = [[key, cell(transfer.get(key))] for key in TRANSFER_COLUMNS]
    return render_table(header, rows) if fmt == "table" else render_csv(header, rows)


def cell(value):
    if value is None:
        return "-"
    if isinstance(value, bool):
        # false 必须画成「否」而不是空白：空白与「字段缺失」（"-"）分不开，
        # hosts 的 sftpOnly / cliConnected、terminals 的 isKeyWindowFocused、
        # forward list 的 autostart 在表格里本来整列都是空的。
        return _("是") if value else _("否")
    if isinstance(value, (dict, list)):
        return json.dumps(value, ensure_ascii=False, sort_keys=True)
    return str(value)


def octal(value):
    if value is None:
        return "-"
    try:
        return format(int(value) & 0o7777, "04o")
    except (TypeError, ValueError):
        return str(value)


# `hosts` 里有 Provider 的目标时插在 id 前面的列（`kind` 为 `provider` 的行才有值）。
HOST_PROVIDER_COLUMNS = ["provider", "available", "unavailableReason"]

TABLES = [
    ("hosts", ["name", "host", "port", "username", "authMethod", "group", "jumpHost",
               "sftpOnly", "cliSudo", "cliConnected", "activeForwards", "id"]),
    ("keys", ["name", "type", "fingerprint", "comment", "hasPassphrase", "hostCount", "id"]),
    ("rules", ["name", "serverName", "kind", "listenHost", "listenPort", "destHost",
               "destPort", "status", "autostart", "bytesIn", "bytesOut", "id"]),
    ("terminals", ["title", "serverName", "windowKind", "isKeyWindowFocused",
                   "connectedAt", "id"]),
    ("quickCommands", ["name", "command", "serverNames", "lastRunAt", "id"]),
    ("results", ["host", "exitCode", "timedOut", "truncated", "durationMs",
                 "errorCode", "errorMessage"]),
    ("providers", ["name", "address", "authorized", "account", "ready", "targets", "problem", "id"]),
]


def rows_of(response):
    """把响应里可表格化的部分取成 (表头, 行) —— 没有就返回 None。"""
    entries = response.get("entries")
    if isinstance(entries, list):
        header = ["name", "kind", "size", "mode", "owner", "group", "modifiedAt"]
        rows = []
        for item in entries:
            kind = "dir" if item.get("isDirectory") else ("link" if item.get("isSymlink") else "file")
            rows.append([
                cell(item.get("name")), kind, cell(item.get("size")),
                octal(item.get("permissions")), cell(item.get("ownerName")),
                cell(item.get("groupName")), cell(item.get("modifiedAt")),
            ])
        return header, rows
    for key, columns in TABLES:
        items = response.get(key)
        if isinstance(items, list):
            if key == "hosts" and any(item.get("kind") == "provider" for item in items):
                # 有 Provider 的目标时多两列说明来源；只有 SSH 主机时表格和以前一字不差。
                columns = columns[:-1] + HOST_PROVIDER_COLUMNS + columns[-1:]
            return columns, [[cell(item.get(c)) for c in columns] for item in items]
    result = response.get("result")
    if isinstance(result, dict):
        columns = dict(TABLES)["results"]
        return columns, [[cell(result.get(c)) for c in columns]]
    stat = response.get("stat")
    if isinstance(stat, dict):
        # mode 与 ls 一样按 & 0o7777 的八进制显示（原始值含类型位，类型另立 kind 列）。
        header = ["path", "kind", "size", "mode", "modifiedAt"]
        row = [cell(stat.get("path")), cell(stat.get("kind")), cell(stat.get("size")),
               octal(stat.get("permissions")), cell(stat.get("modifiedAt"))]
        return header, [row]
    return None


def render_table(header, rows, limit=60):
    widths = [len(h) for h in header]
    clipped = []
    for row in rows:
        cells = []
        for index, value in enumerate(row):
            text = clip_safe(value, limit)
            cells.append(text)
            widths[index] = max(widths[index], len(text))
        clipped.append(cells)
    lines = ["  ".join(h.ljust(widths[i]) for i, h in enumerate(header)).rstrip()]
    lines.append("  ".join("-" * widths[i] for i in range(len(header))))
    for row in clipped:
        lines.append("  ".join(row[i].ljust(widths[i]) for i in range(len(header))).rstrip())
    return "\n".join(lines)


def render_csv(header, rows):
    buffer = io.StringIO()
    writer = csv.writer(buffer)
    writer.writerow(header)
    writer.writerows([[terminal_safe(cell) for cell in row] for row in rows])
    return buffer.getvalue().rstrip("\n")


def as_json(response):
    # C0 由 json 自己转义；C1 与 Cf（双向覆盖符等）在 ensure_ascii=False 下会原样落到终端里，
    # 这里也写成 \uXXXX。解析回来一字不差（JSON 字符串里本来就可以这样写）。
    # （C0 不在这里动：字符串里的 json 已经转义了，剩下的是缩进用的换行。）
    text = json.dumps(response, ensure_ascii=False, indent=2, sort_keys=True)
    if not any(_needs_json_escape(char) for char in text):
        return Payload(text)
    return Payload("".join(_json_escape(char) if _needs_json_escape(char) else char for char in text))


def _needs_json_escape(char):
    return ord(char) >= 0x7F and _is_unsafe_char(char)


def _json_escape(char):
    code = ord(char)
    if code <= 0xFFFF:
        return "\\u%04x" % code
    code -= 0x10000
    return "\\u%04x\\u%04x" % (0xD800 + (code >> 10), 0xDC00 + (code & 0x3FF))


def run_output(response):
    """run / run-many 的人类可读输出：逐主机一段，带退出码与超时提醒。"""
    results = response.get("results")
    if not isinstance(results, list):
        single = response.get("result")
        results = [single] if isinstance(single, dict) else []
    blocks = []
    for item in results:
        head = "── %s" % item.get("host", "?")
        if item.get("sudo"):
            head += "  sudo"
        if item.get("exitCode") is not None:
            head += "  exit=%s" % item["exitCode"]
        head += "  %sms" % item.get("durationMs", 0)
        if item.get("errorCode"):
            head += "  [%s] %s" % (item["errorCode"], item.get("errorMessage") or "")
        blocks.append(human_safe(head))
        # 命令的输出是正文：和 ssh 一样原样给（`emit` 不再动它）。
        body = item.get("output") or ""
        if body:
            blocks.append(body.rstrip("\n"))
        if item.get("truncated"):
            blocks.append(_("-- 输出已截断（--max-lines / --max-bytes 可放宽）"))
        if item.get("timedOut"):
            blocks.append(_("-- 已超时；**命令可能还在远端继续跑**"))
    return Payload("\n".join(blocks))


def terminal_run_output(response):
    """terminal open -- <命令> / terminal wait 的人类可读输出：命令的输出，末尾一行状态。"""
    run = response.get("run") or {}
    parts = []
    if run.get("output"):
        parts.append(run["output"])
    if run.get("truncated"):
        parts.append(_("-- 输出太长，只给了最后一段"))
    state = run.get("state", "?")
    if run.get("exitCode") is not None:
        state += "  exit=%s" % run["exitCode"]
    parts.append(human_safe("-- [%s] %s" % (str(run.get("terminal", "?"))[:8], state)))
    if response.get("message"):
        parts.append(human_safe("-- " + response["message"]))
    return Payload("\n".join(parts))


# 这两个码的响应带着完整的 results，人类可读格式照常逐主机渲染。
RUN_BATCH_CODES = ("run_failed", "run_partial_failure")


RELAY_FIELDS = ["name", "endpoint", "relayID", "managedHost", "internetEnabled", "registered",
                "latestVersion", "updateAvailable"]
RELAY_CHECK_FIELDS = ["tcp", "auth", "udp", "rttMs", "serverVersion", "onlineHosts", "mappedAddress"]


def relay_output(response, fmt):
    relay = response.get("relay") or {}
    check = relay.get("check") or {}
    rows = [[key, cell(relay.get(key))] for key in RELAY_FIELDS]
    rows += [["check." + key, cell(check.get(key))] for key in RELAY_CHECK_FIELDS if check]
    header = [_("字段"), _("值")]
    table = render_table(header, rows) if fmt == "table" else render_csv(header, rows)
    return (response.get("message") or "") + "\n\n" + table


def add_provider(args):
    """`provider add`：uTerm 停在「等浏览器里批准」就先回核对码，打到 stderr 上，再等到出结果。"""
    response = send_request(make_request(args))
    if args.no_wait:
        return response
    shown = None
    while response.get("ok") and (response.get("enrollment") or {}).get("state") == "awaiting_approval":
        enrollment = response["enrollment"]
        if enrollment.get("userCode") != shown:
            shown = enrollment.get("userCode")
            lines = [response.get("message") or "", _("核对码：{code}").format(code=shown)]
            if enrollment.get("approvalURL"):
                lines.append(_("浏览器没有打开时，访问 {url}").format(url=enrollment["approvalURL"]))
            # 逐行消毒：`terminal_safe` 会把换行也当成要处理的空白。
            for line in lines:
                sys.stderr.write(terminal_safe(line) + "\n")
            sys.stderr.flush()
        response = send_request(new_request("provider-wait", waitSeconds=60))
    return response


def render(response, fmt, args):
    if not response.get("ok"):
        # run-many / quick-run 失败时 results 才是有用的东西（逐台的 errorCode），
        # 一股脑打 JSON 等于把表格吞了。json 格式仍然原样输出。
        if (fmt != "json" and response.get("code") in RUN_BATCH_CODES
                and isinstance(response.get("results"), list)):
            return Payload(run_output(response) + "\n" + human_safe("-- " + (response.get("message") or "")))
        return as_json(response)
    action = resolved_action(args)

    # 结果就是一行 shell 命令：原样打印，好直接交给 `run -H <主机> -- …` / `terminal open`。
    if action == "relay-install-command":
        return response.get("message") or ""

    if fmt == "json":
        return as_json(response)

    if action in ("mac-screen", "mac-windows", "mac-cursor", "mac-release") or (
            action.startswith("mac-") and is_screen_leaf(args)):
        return screen_output(response, fmt, action)

    if action == "macs" or action.startswith("mac-"):
        text = mac_output(response, fmt, action)
        if text is not None:
            return text

    if action == "sftp-cat":
        payload = response.get("file") or {}
        if payload.get("text") is not None:
            body = payload["text"]
            if payload.get("truncated"):
                body += _("\n-- 内容不完整：读取期间远端文件变大了")
            return Payload(body)   # 文件正文，同 cat
        return _("-- {path} 不是 UTF-8 文本（{bytes} 字节）：用 `sftp get` 下载后本地处理").format(
            path=payload.get("path", "?"), bytes=payload.get("bytes", "?"))

    run = response.get("run")
    if isinstance(run, dict):
        return terminal_run_output(response)

    screen = response.get("screen")
    if isinstance(screen, dict):
        body = "\n".join(screen.get("lines") or [])
        if screen.get("truncated"):
            body += _("\n-- 读屏已截断")
        return Payload(body)   # 终端屏幕上就是这些字

    if action in ("run", "run-many", "quick-run"):
        return run_output(response)

    relay = response.get("relay")
    if isinstance(relay, dict):
        return relay_output(response, fmt)

    table = rows_of(response)
    if table is None:
        return as_json(response)
    header, rows = table
    # 空表就打服务端的说明。`terminal open` 会在窗口开了、但 6 秒内会话还没注册上来
    # 时回 `terminals: []` + 一句解释，只印表头等于把这句话吞了。
    if not rows:
        return response.get("message") or as_json(response)
    return render_table(header, rows) if fmt == "table" else render_csv(header, rows)
