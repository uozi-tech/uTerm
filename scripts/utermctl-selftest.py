#!/usr/bin/env python3
"""scripts/utermctl 的离线自测：起一个假的 Unix socket 服务端，把每个子命令都跑一遍。

校验三件事：请求编码（字段名 / action rawValue 与 ControlProtocol.swift 一致）、
输出格式化、错误码 → 退出码映射。不需要 uTerm 在跑，也不碰任何真实主机。

    python3 scripts/utermctl-selftest.py        # 也是 `make check-cli`
"""
import argparse
import array
import base64
import hashlib
import io
import json
import os
import re
import shlex
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
CLIENT = os.path.join(HERE, "utermctl")

# 客户端的提示文字跟系统语言走；下面的断言比对的是简体中文原文，钉死成 zh-Hans，
# 别的语言的机器上跑也一样（子进程继承这个环境变量）。
os.environ["UTERM_LANG"] = "zh-Hans"
# 按需启动那组用例会把 subprocess.Popen 换成替身（同一个模块对象），真起子进程时用这份。
REAL_POPEN = subprocess.Popen

FAILURES = []


def check(condition, label):
    if condition:
        print("  ok   " + label)
    else:
        print("  FAIL " + label)
        FAILURES.append(label)


def equal(actual, expected, label):
    check(actual == expected, "%s（实得 %r，应为 %r）" % (label, actual, expected)
          if actual != expected else label)


HOST = {
    "id": "6F1D0A7E-0000-4000-8000-000000000001",
    "name": "prod-web", "host": "10.0.0.1", "port": 22, "username": "deploy",
    "authMethod": "privateKey", "group": "生产", "jumpHost": "bastion",
    "sftpOnly": False, "pinned": True, "lastConnectedAt": "2026-09-09T02:00:00Z",
    "cliConnected": True, "activeForwards": 2,
}

RESULT = {
    "host": "prod-web", "hostID": HOST["id"], "output": "up 12 days\n",
    "exitCode": 0, "truncated": False, "durationMs": 137, "timedOut": False,
}

DEFAULT_PAYLOADS = {
    "ping": {"app": {"name": "uTerm", "version": "1.0.1", "build": "330",
                     "socket": "/tmp/x.sock", "controlEnabled": True,
                     "mutationsEnabled": False, "openHosts": ["prod-web"]}},
    "hosts": {"hosts": [HOST]},
    "hosts-add": {"hosts": [HOST]},
    "keys": {"keys": [{"id": "K-1", "name": "deploy", "type": "ed25519",
                       "fingerprint": "SHA256:kkk", "comment": "me@laptop",
                       "hasPassphrase": False, "hostCount": 2}]},
    "host-key": {"hostKey": {"host": "prod-web", "algorithm": "ssh-ed25519",
                             "fingerprint": "SHA256:abc", "status": "known",
                             "firstTrustedAt": "2026-01-01T00:00:00Z"}},
    "trust": {"hostKey": {"host": "prod-web", "fingerprint": "SHA256:abc",
                          "status": "known"}},
    "run": {"result": RESULT},
    "run-many": {"results": [RESULT, dict(RESULT, host="prod-db", exitCode=1)]},
    "quick-commands": {"quickCommands": [{"id": "qc-1", "name": "磁盘水位",
                                          "command": "df -h", "serverIDs": [HOST["id"]],
                                          "serverNames": ["prod-web"],
                                          "lastRunAt": "2026-09-08T10:00:00Z"}]},
    "quick-run": {"results": [RESULT]},
    "sftp-ls": {"entries": [{"name": "app.log", "isDirectory": False, "isSymlink": False,
                             "size": 4096, "modifiedAt": "2026-09-09T01:00:00Z",
                             "permissions": 33188, "ownerName": "deploy",
                             "groupName": "staff"}]},
    "sftp-stat": {"stat": {"path": "/var/log/app.log", "size": 4096,
                           "modifiedAt": "2026-09-09T01:00:00Z",
                           "permissions": 33188, "kind": "file"}},
    "sftp-cat": {"file": {"path": "/etc/hostname", "bytes": 9, "isUTF8": True,
                          "text": "prod-web\n", "truncated": False}},
    "sftp-get": {"file": {"path": "/etc/hostname", "bytes": 9, "isUTF8": True,
                          "base64": base64.b64encode(b"prod-web\n").decode(),
                          "truncated": False}},
    "sftp-put": {},
    "macs": {"mac": {"macs": [{"id": "MAC-1", "name": "studio", "onLocalNetwork": True,
                               "connected": False}]}},
    "mac-ls": {"entries": [{"name": "Package.swift", "isDirectory": False, "isSymlink": False,
                            "size": 120, "modifiedAt": "2026-09-09T01:00:00Z",
                            "permissions": 33188, "ownerName": "me", "groupName": "staff"}]},
    "mac-read": {"mac": {"name": "studio", "path": "/Users/me/a.swift", "text": "let a = 1\n",
                         "count": 1, "totalLines": 9, "sha256": "ab" * 32}},
    "mac-grep": {"mac": {"name": "studio", "path": "/Users/me/app", "count": 3,
                         "matches": [{"path": "Sources/a.swift", "line": 4, "text": "func alpha() {}",
                                      "before": ["// 上一行"], "after": ["// 下一行"]}]}},
    "mac-find": {"mac": {"name": "studio", "found": [{"path": "Sources/a.swift", "isDirectory": False,
                                                      "size": 12, "modifiedAt": "2026-09-09T01:00:00Z",
                                                      "permissions": 33188}]}},
    "mac-tree": {"mac": {"name": "studio", "text": "/Users/me/app/\n└── Sources/", "count": 1}},
    "mac-run": {"result": RESULT},
    "mac-write": {"mac": {"name": "studio", "path": "/Users/me/n.md", "sha256": "cd" * 32, "bytes": 5}},
    "mac-edit": {"mac": {"name": "studio", "count": 1, "sha256": "ef" * 32}},
    "mac-patch": {"mac": {"name": "studio", "text": "patching file a.txt\n"}},
    "mac-mkdir": {}, "mac-rm": {}, "mac-mv": {}, "mac-cp": {}, "mac-chmod": {}, "mac-ln": {},
    "mac-xattr": {"mac": {"name": "studio", "names": ["com.apple.quarantine"]}},
    "mac-wait-change": {"mac": {"name": "studio", "names": ["/Users/me/app/build/out"], "timedOut": False}},
    "mac-shares": {"mac": {"name": "laptop", "role": "controller",
                           "roots": [{"path": "/Users/me/app", "writable": False},
                                     {"path": "/Users/me/notes", "writable": True}]}},
    "mac-screen": {"mac": {"name": "studio", "role": "host",
                           "screen": {"width": 2, "height": 1, "format": "png",
                                      "base64": base64.b64encode(b"\x89PNG-fake").decode()},
                           "screenState": {"width": 1512, "height": 982, "baseWidth": 1456,
                                           "baseHeight": 945, "display": 1, "canControl": True,
                                           "locked": False, "humanActive": False, "agent": "claude"}},
                   "message": "「studio」的截图 2×1"},
    "mac-act": {"mac": {"name": "studio", "role": "host",
                        "screenState": {"width": 1512, "height": 982, "baseWidth": 1456,
                                        "baseHeight": 945, "canControl": True, "humanActive": True}},
                "message": "已在「studio」上完成 click"},
    "mac-windows": {"mac": {"name": "studio", "windows": [
        {"id": 42, "app": "TextEdit", "title": "未命名", "width": 800, "height": 600}]},
        "message": "「studio」上有 1 个窗口"},
    "mac-cursor": {"mac": {"name": "studio", "screenState": {"cursorX": 100, "cursorY": 200}},
                   "message": "光标在 100, 200"},
    "mac-release": {"message": "已放掉 1 台 Mac 的连接，屏幕授权已结束"},
    "sftp-mkdir": {}, "sftp-rm": {}, "sftp-rmdir": {}, "sftp-mv": {}, "sftp-chmod": {},
    "forward-list": {"rules": [{"id": "r-1", "serverID": HOST["id"],
                                "serverName": "prod-web", "name": "pg", "kind": "local",
                                "listenHost": "127.0.0.1", "listenPort": 15432,
                                "destHost": "10.0.0.9", "destPort": 5432,
                                "autostart": True, "status": "active",
                                "bytesIn": 100, "bytesOut": 200}]},
    "forward-start": {}, "forward-stop": {}, "forward-add": {}, "forward-remove": {},
    "terminals": {"terminals": [{"id": "7A2B", "serverID": HOST["id"],
                                 "serverName": "prod-web", "windowKind": "workspace",
                                 "title": "~ — deploy@prod-web",
                                 "isKeyWindowFocused": True,
                                 "connectedAt": "2026-09-09T01:30:00Z"}]},
    "terminal-read": {"screen": {"terminal": "7A2B", "lines": ["$ uptime", "up 12 days"],
                                 "truncated": False}},
    "terminal-send": {}, "terminal-open": {"terminals": []},
    "terminal-wait": {"run": {"terminal": "7A2B0000-0000-0000-0000-000000000000",
                              "command": "sudo whoami", "state": "finished", "exitCode": 0,
                              "output": "[sudo] password for deploy:\nroot", "truncated": False,
                              "requestedAt": "2026-10-22T01:00:00Z"}},
    "disconnect": {},
    "relay-import": {"relay": {"name": "home", "endpoint": "relay.example.com:47310",
                               "relayID": "be7ee457a6407b1a", "managedHost": "prod-web",
                               "internetEnabled": True, "registered": False}},
    "relay-check": {"relay": {"name": "home", "endpoint": "relay.example.com:47310",
                              "relayID": "be7ee457a6407b1a", "latestVersion": "1.1.0",
                              "updateAvailable": False,
                              "check": {"tcp": "ok", "auth": "ok", "udp": "failed", "rttMs": 42,
                                        "serverVersion": "1.1.0", "onlineHosts": 1,
                                        "problems": ["UDP 47310 没有回应"]}},
                    "message": "TCP 通 · 认证 通 · UDP 不通"},
    "relay-install-command": {"message": "curl -fsSL https://dl.example.com/relay/install.sh | sudo sh -s -- 'update'"},
    "provider-list": {"providers": [{"id": "5E0B6E0C-0000-4000-8000-000000000001", "name": "Example Fleet",
                                     "address": "https://provider.example.com/fleet", "authorized": True,
                                     "account": "alice", "targets": 3, "ready": 2}]},
    "provider-add": {"message": "在浏览器中登录「Example Fleet」，核对代码 ABCD-2345 一致后批准。",
                     "enrollment": {"state": "awaiting_approval", "address": "https://provider.example.com/fleet",
                                    "userCode": "ABCD-2345",
                                    "approvalURL": "https://provider.example.com/authorize?user_code=ABCD-2345"}},
    "provider-wait": {"message": "已添加「Example Fleet」。",
                      "enrollment": {"state": "added", "address": "https://provider.example.com/fleet"},
                      "providers": [{"id": "5E0B6E0C-0000-4000-8000-000000000001", "name": "Example Fleet",
                                     "address": "https://provider.example.com/fleet", "authorized": True,
                                     "targets": 3, "ready": 2}]},
    "provider-remove": {"message": "已移除「Example Fleet」"},
}


def recv_request(conn, deadline=30.0):
    """读一条请求，直到对端 `shutdown(SHUT_WR)`。

    **不能用阻塞 recv**：macOS 上 AF_UNIX 的 `shutdown(SHUT_WR)` 唤不醒一个**已经**
    睡在 `recv()` 里的对端 —— 请求最后一段数据与 shutdown 挨得足够近时，服务端读完
    数据、进 recv 睡下，随后那次 shutdown 的唤醒就丢了，两头对着等到天荒地老
    （实测这个自测约 1/8 的概率卡死；抓到的现场是客户端 `sent 1195` + `shutdown`
    都完成了，服务端却仍停在 recv）。真的 `ControlServer.readRequest` 不吃这一发，
    因为它是 `poll(POLLIN)` + 带 deadline 的 `recv(MSG_DONTWAIT)` 循环。这里用短
    超时轮询是同一个意思：每次重新进 poll 都会重新看一眼「对端还能不能发」。
    """
    conn.settimeout(0.5)
    limit = time.time() + deadline
    chunks = []
    while time.time() < limit:
        try:
            data = conn.recv(65536)
        except socket.timeout:
            continue
        if not data:
            break
        chunks.append(data)
    return b"".join(chunks)


class FakeServer(object):
    """一次连接 = 一条请求 + 一条响应，与 ControlServer 的形状一致。"""

    def __init__(self, path):
        self.path = path
        self.requests = []
        self.override = None
        # 下一次响应前先写几个 `\n` 心跳（与 ControlServer 处理期间的心跳同形）。
        self.heartbeats = 0
        # 下一次响应前先干等这么多秒、一个字节都不写（模拟 uTerm 卡死）。
        self.stall = 0
        # 下一次响应前先写的整行（如 `{"event":"notice",…}`）。
        self.preamble = []
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.bind(path)
        self.sock.listen(8)
        self.thread = threading.Thread(target=self._serve, daemon=True)
        self.thread.start()

    def _serve(self):
        while True:
            try:
                conn, _ = self.sock.accept()
            except OSError:
                return
            try:
                body = recv_request(conn)
                if not body:
                    continue
                request = json.loads(body.decode("utf-8"))
                self.requests.append(request)
                heartbeats, self.heartbeats = self.heartbeats, 0
                stall, self.stall = self.stall, 0
                preamble, self.preamble = self.preamble, []
                for line in preamble:
                    conn.sendall(line.encode("utf-8") + b"\n")
                for _ in range(heartbeats):
                    conn.sendall(b"\n")
                    time.sleep(0.05)
                if stall:
                    time.sleep(stall)
                conn.sendall(json.dumps(self._respond(request)).encode("utf-8"))
            except OSError:
                pass
            finally:
                conn.close()

    def _respond(self, request):
        if self.override is not None:
            response = dict(self.override)
            self.override = None
            response.setdefault("id", request.get("id"))
            return response
        payload = DEFAULT_PAYLOADS.get(request.get("action"))
        if payload is None:
            return {"id": request.get("id"), "ok": False, "code": "invalid_request",
                    "message": "未知动作 " + str(request.get("action"))}
        response = {"id": request.get("id"), "ok": True, "code": "ok", "message": "ok"}
        response.update(payload)
        return response

    def close(self):
        try:
            self.sock.close()
        except OSError:
            pass


class RejectingServer(object):
    """收满 1 KB 就回一条 `request_too_large` 并把连接拆掉 —— 复现服务端在客户端
    还没写完请求时就拒收的场景（真实触发点是 `sftp put` 的请求体超过
    `ControlProtocol.maxRequestBytes`）。拆连接的顺序与 `ControlServer.finish`
    一致：先写响应，再 `shutdown(SHUT_RDWR)` + `close`。"""

    def __init__(self, path):
        self.path = path
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.bind(path)
        self.sock.listen(8)
        self.thread = threading.Thread(target=self._serve, daemon=True)
        self.thread.start()

    def _serve(self):
        while True:
            try:
                conn, _ = self.sock.accept()
            except OSError:
                return
            try:
                conn.recv(1024)
                conn.sendall(json.dumps({
                    "ok": False, "code": "request_too_large",
                    "message": "IPC request body is too large",
                }).encode("utf-8"))
                conn.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            finally:
                conn.close()

    def close(self):
        try:
            self.sock.close()
        except OSError:
            pass


DROP = object()     # `_respond` 的哨兵：不回响应，直接关连接


class TransferServer(object):
    """新传输协议（fd 随请求交过来）的假服务端。

    与 `FakeServer` 的不同：
    1. **每条连接一个线程**，好让并发传输互不阻塞；
    2. 用 `recvmsg` 收 `SCM_RIGHTS` 的 fd，按 `SEGMENT` 一段段真的读写那个 fd，维护一份
       内存文件表 —— 于是「内容逐字节相同」「续传只补缺的区间」都能断言；
    3. 每写完一段就回一行 `{"event":"progress",…}`，与真服务端同形。

    故障注入：
    - `fail_after`：这次传输搬满这么多字节后回 `fail_code`（一次性，测自动续传）；
    - `fail_always`：非 None 时所有传输先搬 `fail_after` 字节再回这个 code（测失败留账）；
    - `busy_once`：下一次传输先回 `server_busy`（测退避）；
    - `sha_override`：None=真算；"missing"=远端没工具；其余=假的十六进制。
    """

    SEGMENT = 64 * 1024

    def __init__(self, path):
        self.path = path
        self.files = {}          # 远端路径 → bytearray
        self.requests = []       # 收到的原始请求
        self.fds_seen = []       # 每条传输请求收到的 fd 个数
        self.runs = []
        self.lock = threading.Lock()
        self.fail_after = None
        self.fail_code = "connect_failed"
        self.fail_always = None
        self.busy_once = False
        self.sha_override = None
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.bind(path)
        self.sock.listen(32)
        self.thread = threading.Thread(target=self._serve, daemon=True)
        self.thread.start()

    def reset(self):
        with self.lock:
            self.files.clear()
            del self.requests[:]
            del self.fds_seen[:]
            del self.runs[:]
            self.fail_after = None
            self.fail_code = "connect_failed"
            self.fail_always = None
            self.busy_once = False
            self.sha_override = None

    def transfers(self, action):
        return [r for r in self.requests if r.get("action") == action]

    def _serve(self):
        while True:
            try:
                conn, _ = self.sock.accept()
            except OSError:
                return
            threading.Thread(target=self._handle, args=(conn,), daemon=True).start()

    def _handle(self, conn):
        fds = []
        try:
            body, fds = recv_request_with_fds(conn)
            if not body:
                return
            request = json.loads(body.decode("utf-8"))
            with self.lock:
                self.requests.append(request)
            action = request.get("action")
            if action in ("sftp-get", "sftp-put"):
                with self.lock:
                    self.fds_seen.append(len(fds))
                response = self._transfer(conn, request, fds)
            elif action == "sftp-stat":
                response = self._stat(request)
            elif action == "run":
                response = self._run(request)
            else:
                response = self._fail(request, "invalid_request", "未知动作 " + str(action))
            conn.sendall(json.dumps(response).encode("utf-8") + b"\n")
        except OSError:
            pass
        finally:
            for fd in fds:
                try:
                    os.close(fd)
                except OSError:
                    pass
            conn.close()

    @staticmethod
    def _fail(request, code, message):
        return {"id": request.get("id"), "ok": False, "code": code, "message": message}

    @staticmethod
    def _ok(request, **payload):
        response = {"id": request.get("id"), "ok": True, "code": "ok", "message": "ok"}
        response.update(payload)
        return response

    def _stat(self, request):
        path = request.get("path")
        with self.lock:
            body = self.files.get(path)
        if body is None:
            return self._fail(request, "file_not_found", "没有 " + str(path))
        return self._ok(request, stat={"path": path, "size": len(body), "kind": "file",
                                       "permissions": 33188,
                                       "modifiedAt": "2026-09-10T00:00:00Z"})

    def _transfer(self, conn, request, fds):
        if not fds:
            return self._fail(request, "invalid_request", "没有随请求交来 fd")
        fd = fds[0]
        path = request.get("path")
        is_get = request.get("action") == "sftp-get"
        with self.lock:
            if self.busy_once:
                self.busy_once = False
                return self._fail(request, "server_busy", "注入的忙")
            budget = self.fail_after
            fail_code = self.fail_code
            if self.fail_always is not None:
                budget, fail_code = (self.fail_after or 0), self.fail_always
            else:
                self.fail_after = None
            if is_get:
                source = self.files.get(path)
                if source is None:
                    return self._fail(request, "file_not_found", "没有 " + str(path))
                source = bytes(source)
                size = len(source)
            else:
                size = os.fstat(fd).st_size
                ranges = request.get("ranges")
                if ranges is None:
                    if path in self.files and not request.get("force"):
                        return self._fail(request, "file_exists", "远端已存在 " + str(path))
                    self.files[path] = bytearray(size)
                target = self.files.setdefault(path, bytearray(size))
                if len(target) < size:
                    target.extend(b"\x00" * (size - len(target)))
        if is_get:
            os.ftruncate(fd, size)
        wanted = request.get("ranges")
        wanted = ([(0, size)] if wanted is None
                  else [(int(r["offset"]), int(r["length"])) for r in wanted])
        moved = 0
        for offset, length in wanted:
            cursor = offset
            while cursor < offset + length:
                if budget is not None and moved >= budget:
                    return self._fail(request, fail_code, "注入的中途失败")
                step = min(self.SEGMENT, offset + length - cursor)
                if is_get:
                    os.pwrite(fd, source[cursor:cursor + step], cursor)
                else:
                    data = os.pread(fd, step, cursor)
                    with self.lock:
                        self.files[path][cursor:cursor + step] = data
                moved += step
                event = {"event": "progress", "bytes": moved, "totalBytes": size,
                         "done": [{"offset": cursor, "length": step}]}
                conn.sendall(json.dumps(event).encode("utf-8") + b"\n")
                cursor += step
        return self._ok(request, transfer={"path": path, "bytes": moved, "totalBytes": size,
                                           "seconds": 0.01,
                                           "channels": request.get("parallel") or 8})

    def _run(self, request):
        command = request.get("command") or ""
        with self.lock:
            self.runs.append(command)
            override = self.sha_override
        if override == "missing":
            return self._ok(request, result=dict(
                RESULT, output="sh: sha256sum: command not found\n"
                               "sh: shasum: command not found\n", exitCode=127))
        if override:
            return self._ok(request, result=dict(RESULT, output=override + "  -\n"))
        tokens = shlex.split(command.split("||")[0])
        target = tokens[tokens.index("--") + 1]
        with self.lock:
            body = self.files.get(target)
        if body is None:
            return self._ok(request, result=dict(RESULT, output="", exitCode=1))
        digest = hashlib.sha256(bytes(body)).hexdigest()
        return self._ok(request, result=dict(RESULT, output=digest + "  " + target + "\n"))

    def close(self):
        try:
            self.sock.close()
        except OSError:
            pass


def recv_request_with_fds(conn, deadline=30.0):
    """同 `recv_request`，但用 `recvmsg` 一并收 `SCM_RIGHTS` 的 fd。"""
    conn.settimeout(0.5)
    limit = time.time() + deadline
    chunks = []
    fds = []
    while time.time() < limit:
        try:
            data, ancillary, _, _ = conn.recvmsg(65536, socket.CMSG_SPACE(4 * 4))
        except socket.timeout:
            continue
        for level, kind, payload in ancillary:
            if level == socket.SOL_SOCKET and kind == socket.SCM_RIGHTS:
                fds.extend(array.array("i", payload[: len(payload) - len(payload) % 4]))
        if not data:
            break
        chunks.append(data)
    return b"".join(chunks), fds


def run_cli(server, argv, expect_exit=0, socket_path=None, label=None, sleep_trace=None,
            idle_timeout=None, session=None):
    env = dict(os.environ)
    env["UTERM_CONTROL_SOCKET"] = socket_path if socket_path else server.path
    # 自测本身可能就跑在 uTerm 的终端里：终端编号只在点名要测的那几条里带。
    env.pop("UTERM_SESSION_ID", None)
    if session is not None:
        env["UTERM_SESSION_ID"] = session
    if idle_timeout is not None:
        env["UTERMCTL_IDLE_TIMEOUT"] = str(idle_timeout)
    if sleep_trace:
        # 客户端只往里记退避秒数、不真的睡 —— 好断言重试次数与退避序列。
        env["UTERMCTL_SLEEP_TRACE"] = sleep_trace
    proc = subprocess.run([sys.executable, CLIENT] + argv, env=env,
                          capture_output=True, text=True)
    name = label or " ".join(argv)
    check(proc.returncode == expect_exit,
          "%s 退出码 %d（应为 %d）%s" % (name, proc.returncode, expect_exit,
                                        proc.stderr.strip()))
    # 任何一条命令都不该把 traceback 漏给调用方（它读的是 JSON + 退出码）。
    # 只在真出现时才记一条失败，免得每次调用都刷一行 ok。
    if "Traceback (most recent call last)" in proc.stderr:
        check(False, "%s 吐了 traceback" % name)
    return proc


def last(server):
    return server.requests[-1]


def exercise_bundle_sync():
    print("单文件合包一致性")
    builder = os.path.join(os.path.dirname(os.path.abspath(__file__)), "build-utermctl.py")
    proc = subprocess.run([sys.executable, "-B", builder, "--check"], capture_output=True, text=True)
    check(proc.returncode == 0, "scripts/utermctl 与 scripts/utermctl_src/ 逐字节一致")


def main():
    root = tempfile.mkdtemp(prefix="utermctl-")
    server = FakeServer(os.path.join(root, "s.sock"))
    rejecting = RejectingServer(os.path.join(root, "reject.sock"))
    transfers = TransferServer(os.path.join(root, "transfer.sock"))
    try:
        exercise_bundle_sync()
        exercise(server, root, rejecting)
        exercise_screen(server, root)
        exercise_transfers(transfers, root)
        exercise_on_demand_launch(root)
        exercise_socket_path_too_long()
        exercise_localization()
        exercise_peer_text()
        exercise_output_boundary()
        exercise_compute_dock(root)
        print("")
        if FAILURES:
            print("%d 项失败：" % len(FAILURES))
            for item in FAILURES:
                print("  - " + item)
            return 1
        print("utermctl 自测全部通过")
        return 0
    finally:
        server.close()
        rejecting.close()
        transfers.close()
        shutil.rmtree(root, ignore_errors=True)


def exercise(server, root, rejecting):
    print("请求编码")
    run_cli(server, ["ping"])
    equal(last(server)["action"], "ping", "ping action")
    check("id" in last(server), "每条请求都带 id")

    proc = run_cli(server, ["hosts", "--format", "table"])
    equal(last(server)["action"], "hosts", "hosts action")
    check("profile" not in last(server), "列主机不带 profile")
    check("provider" not in proc.stdout.splitlines()[0], "只有 SSH 主机时表头和以前一样，没有 Provider 那几列")

    target = dict(HOST, id="6F1D0A7E-0000-8000-8000-000000000002", name="fleet-shell", host="provider.example.com",
                  port=443, username="alice", authMethod="provider", jumpHost=None, kind="provider",
                  provider="Example Fleet", targetKind="host", features=["terminal", "files", "exec"],
                  available=False, unavailableReason="未就绪：booting")
    server.override = {"ok": True, "code": "ok", "message": "共 2 台主机", "hosts": [HOST, target]}
    proc = run_cli(server, ["hosts", "--format", "table"])
    header = proc.stdout.splitlines()[0].split()
    check(header[-4:] == ["provider", "available", "unavailableReason", "id"], "有 Provider 的目标时多出来源三列")
    check("Example Fleet" in proc.stdout and "booting" in proc.stdout, "表格里看得出来源与不可用的原因")

    run_cli(server, ["hosts", "add", "-n", "umail-gcp", "-a", "34.92.238.35", "-u", "ubuntu",
                     "-k", "SHA256:kkk", "-g", "prod", "-J", "bastion", "-p", "2222"])
    equal(last(server)["action"], "hosts-add", "hosts add → hosts-add")
    equal(last(server)["profile"], {"name": "umail-gcp", "address": "34.92.238.35", "username": "ubuntu",
                                    "port": 2222, "key": "SHA256:kkk", "group": "prod",
                                    "jumpHost": "bastion"}, "hosts-add 的档案内容")
    check("host" not in last(server), "地址不走 host 字段（那是已保存主机的名字）")
    run_cli(server, ["hosts", "add", "--name", "nas", "--address", "nas.local", "--user", "admin",
                     "--auth", "password", "--sftp-only"])
    equal(last(server)["profile"], {"name": "nas", "address": "nas.local", "username": "admin",
                                    "auth": "password", "sftpOnly": True}, "密码登录 + 仅 SFTP")
    before = len(server.requests)
    run_cli(server, ["hosts", "add", "-n", "x", "-a", "h"], expect_exit=2)
    run_cli(server, ["hosts", "add", "-n", "x", "-a", "h", "-u", "u", "--auth", "certificate"], expect_exit=2)
    equal(len(server.requests), before, "缺用户名 / 认证方式不对的 add 不发请求")

    run_cli(server, ["keys"])
    equal(last(server)["action"], "keys", "keys action")
    proc = run_cli(server, ["keys", "--format", "table"])
    check("SHA256:kkk" in proc.stdout and "hostCount" in proc.stdout, "keys 表有指纹与使用数")

    run_cli(server, ["host-key", "-H", "prod-web"])
    equal(last(server)["host"], "prod-web", "host-key 带 host")

    run_cli(server, ["trust", "-H", "prod-web", "--fingerprint", "SHA256:abc"])
    equal(last(server)["fingerprint"], "SHA256:abc", "trust 带 fingerprint")

    run_cli(server, ["run", "-H", "prod-web", "--", "ls", "-la", "/var/log"])
    equal(last(server)["command"], "ls -la /var/log", "run 把 argv 拼成 command")
    equal(last(server)["action"], "run", "run action")

    run_cli(server, ["run", "-H", "prod-web", "--", "echo", "a b"])
    equal(last(server)["command"], "echo 'a b'", "run 用 shlex.join 保护空格")

    # `--` 是命令自己的参数分隔符，不能被客户端滤掉（滤掉就成了另一条命令）。
    run_cli(server, ["run", "-H", "prod-web", "--", "grep", "--", "--include", "f"])
    equal(last(server)["command"], "grep -- --include f", "命令里的 -- 原样保留")
    run_cli(server, ["run", "-H", "prod-web", "--", "git", "log", "--", "path/to/file"])
    equal(last(server)["command"], "git log -- path/to/file", "git log -- <路径> 不被吃掉")

    run_cli(server, ["run", "-H", "prod-web", "-c", "uptime", "--timeout", "30",
                     "--max-lines", "50", "--max-bytes", "9000"])
    equal(last(server)["command"], "uptime", "run -c")
    equal(last(server)["timeoutSeconds"], 30, "timeoutSeconds")
    equal(last(server)["maxLines"], 50, "maxLines")
    equal(last(server)["maxBytes"], 9000, "maxBytes")

    run_cli(server, ["run", "-H", "prod-web", "-c", "make", "--max-duration", "7200"])
    equal(last(server)["maxDurationSeconds"], 7200, "maxDurationSeconds")
    check("timeoutSeconds" not in last(server), "没给 --timeout 就不带，用服务端默认")
    check("sudo" not in last(server), "没给 --sudo 就不带")

    run_cli(server, ["run", "-H", "prod-web", "--sudo", "--", "systemctl", "restart", "nginx"])
    equal(last(server)["sudo"], True, "run --sudo")
    equal(last(server)["command"], "systemctl restart nginx", "--sudo 不进命令本身")
    run_cli(server, ["run", "-H", "prod-web", "--", "sudo", "--sudo"])
    check("sudo" not in last(server), "-- 之后的 --sudo 是命令的参数")
    equal(last(server)["command"], "sudo --sudo", "-- 之后原样")
    run_cli(server, ["run-many", "-H", "a", "-H", "b", "--sudo", "-c", "id"])
    equal(last(server)["sudo"], True, "run-many --sudo")
    run_cli(server, ["quick-run", "磁盘水位", "--sudo"])
    equal(last(server)["sudo"], True, "quick-run --sudo")

    print("配对过的 Mac（macs / mac …）")
    proc = run_cli(server, ["macs", "--format", "table"])
    equal(last(server)["action"], "macs", "macs action")
    check("studio" in proc.stdout and "MAC-1" in proc.stdout, "macs 表格里有名字与 id")
    check("provider" not in proc.stdout.splitlines()[0], "没有 Provider 的 Mac 时表头不变")
    server.override = {"ok": True, "code": "ok", "message": "1 台", "mac": {"macs": [
        {"id": "6F1D0A7E-0000-8000-8000-000000000003", "name": "build-mac", "role": "provider",
         "provider": "Example Fleet", "onLocalNetwork": False, "connected": False, "supportsFiles": True}]}}
    proc = run_cli(server, ["macs", "--format", "table"])
    check(proc.stdout.splitlines()[0].split()[-2:] == ["provider", "id"] and "Example Fleet" in proc.stdout,
          "Provider 的 Mac 多一列说明经哪个 Provider")

    run_cli(server, ["mac", "ls", "-M", "studio"])
    equal(last(server)["action"], "mac-ls", "mac ls action")
    equal(last(server)["mac"], {"target": "studio"}, "目标 Mac 放在 mac.target")
    equal(last(server)["path"], "~", "mac ls 默认主目录")
    check("host" not in last(server), "mac 命令不带 host")

    proc = run_cli(server, ["mac", "read", "-M", "studio", "~/a.swift", "--lines", "120:180",
                            "--format", "table"])
    equal(last(server)["mac"]["startLine"], 120, "read --lines 的起点")
    equal(last(server)["mac"]["endLine"], 180, "read --lines 的终点")
    check(proc.stdout.startswith("let a = 1"), "read 的 table 输出是文本本身")
    run_cli(server, ["mac", "read", "-M", "studio", "~/a.swift", "--head", "20"])
    equal((last(server)["mac"]["startLine"], last(server)["mac"]["endLine"]), (1, 20), "read --head")
    run_cli(server, ["mac", "read", "-M", "studio", "~/a.swift", "--tail", "5"])
    equal(last(server)["mac"]["tail"], 5, "read --tail")
    run_cli(server, ["mac", "read", "-M", "studio", "~/a.swift", "--head", "5", "--tail", "5"],
            expect_exit=2, label="read 的 --head 与 --tail 只能给一种")

    proc = run_cli(server, ["mac", "grep", "-M", "studio", "func \\w+", "~/app", "-i", "-F",
                            "--include", "*.swift", "--include", "*.m", "-C", "1", "--hidden",
                            "--format", "table"])
    request = last(server)
    equal(request["mac"]["pattern"], "func \\w+", "grep 的模式原样传")
    equal(request["mac"]["include"], ["*.swift", "*.m"], "grep --include 可重复")
    equal(sorted(request["mac"]["options"]), ["fixed", "hidden", "ignoreCase"], "grep 的开关")
    equal(request["mac"]["context"], 1, "grep -C")
    check("Sources/a.swift:4: func alpha() {}" in proc.stdout, "grep 输出 路径:行号: 内容")
    check("Sources/a.swift-3- // 上一行" in proc.stdout, "grep 带上文")

    run_cli(server, ["mac", "find", "-M", "studio", "~/app", "--name", "*.swift", "--type", "f",
                     "--newer", "3600", "--hash"])
    request = last(server)
    equal(request["mac"]["pattern"], "*.swift", "find --name")
    equal(sorted(request["mac"]["options"]), ["files", "hash"], "find 的开关")
    equal(request["mac"]["seconds"], 3600.0, "find --newer")

    run_cli(server, ["mac", "run", "-M", "studio", "--cwd", "~/app", "--timeout", "30", "--",
                     "swift", "build"])
    request = last(server)
    equal(request["command"], "swift build", "mac run 把 argv 拼成 command")
    equal(request["path"], "~/app", "mac run --cwd 走 path")
    equal(request["timeoutSeconds"], 30, "mac run --timeout")

    run_cli(server, ["mac", "write", "-M", "studio", "~/n.md", "--text", "hello", "--if-match", "abc"])
    request = last(server)
    equal(request["text"], "hello", "write --text")
    equal(request["mac"]["ifMatch"], "abc", "write --if-match")
    check("force" not in request, "write 默认不带 force（只肯新建）")
    source = os.path.join(root, "write-source.txt")
    with open(source, "w") as handle:
        handle.write("from file\n")
    run_cli(server, ["mac", "write", "-M", "studio", "~/n.md", "--file", source, "--force"])
    equal(last(server)["text"], "from file\n", "write --file 读本地文件")
    equal(last(server)["force"], True, "write --force")
    before = len(server.requests)
    run_cli(server, ["mac", "write", "-M", "studio", "~/n.md", "--text", "a", "--file", source],
            expect_exit=2, label="write 的 --text 与 --file 只能给一个")
    equal(len(server.requests), before, "参数不对时不发请求")

    run_cli(server, ["mac", "edit", "-M", "studio", "~/a.swift", "--old", "let a = 1",
                     "--new", "let a = 2", "--all"])
    request = last(server)
    equal((request["mac"]["oldText"], request["mac"]["newText"]), ("let a = 1", "let a = 2"), "edit")
    equal(request["mac"]["options"], ["all"], "edit --all")

    run_cli(server, ["mac", "patch", "-M", "studio", "~/app", "--file", source, "--dry-run", "-p", "0"])
    request = last(server)
    equal(request["text"], "from file\n", "patch --file")
    equal(request["mac"]["options"], ["dryRun"], "patch --dry-run")
    equal(request["mac"]["strip"], 0, "patch -p")

    run_cli(server, ["mac", "mkdir", "-M", "studio", "-p", "~/a/b"])
    equal(last(server)["mac"]["options"], ["parents"], "mkdir -p")
    run_cli(server, ["mac", "rm", "-M", "studio", "-r", "~/a"])
    equal(last(server)["mac"]["options"], ["recursive"], "rm -r")
    run_cli(server, ["mac", "mv", "-M", "studio", "~/a", "~/b", "--force"])
    equal((last(server)["path"], last(server)["newPath"], last(server)["force"]),
          ("~/a", "~/b", True), "mv")
    run_cli(server, ["mac", "ln", "-M", "studio", "target.txt", "~/link"])
    equal((last(server)["path"], last(server)["newPath"]), ("~/link", "target.txt"),
          "ln：链接放在 path，指向放在 newPath")
    run_cli(server, ["mac", "xattr", "-M", "studio", "~/a", "set", "com.x", "v"])
    request = last(server)
    equal((request["mac"]["attributeAction"], request["mac"]["attribute"], request["text"]),
          ("set", "com.x", "v"), "xattr set")
    run_cli(server, ["mac", "xattr", "-M", "studio", "~/a", "get"], expect_exit=2,
            label="xattr get 缺属性名")
    run_cli(server, ["mac", "wait-change", "-M", "studio", "~/app/build", "--wait", "120"])
    equal(last(server)["waitSeconds"], 120.0, "wait-change --wait")

    # 反过来访问正在控制这台 Mac 的设备：不写 --mac，带上「我在哪个终端里」。
    run_cli(server, ["mac", "ls", "/Users/me/app"])
    equal(last(server)["mac"], {}, "不写 --mac、也不在 uTerm 的终端里：mac 里什么都不带")
    run_cli(server, ["mac", "ls", "/Users/me/app"], session="SESSION-1")
    equal(last(server)["mac"], {"session": "SESSION-1"}, "终端编号放在 mac.session")
    run_cli(server, ["mac", "ls", "-M", "studio", "/Users/me/a"], session="SESSION-1")
    equal(last(server)["mac"], {"target": "studio", "session": "SESSION-1"}, "点了名也带终端编号")
    run_cli(server, ["macs"], session="SESSION-1")
    equal(last(server)["mac"], {"session": "SESSION-1"}, "macs 带终端编号，好标出当前的设备")
    run_cli(server, ["macs"])
    check("mac" not in last(server), "不在终端里时 macs 不带 mac 字段")
    proc = run_cli(server, ["mac", "shares", "--format", "table"], session="SESSION-1")
    equal(last(server)["action"], "mac-shares", "mac shares action")
    check("/Users/me/app" in proc.stdout and "只读" in proc.stdout and "读写" in proc.stdout,
          "shares 的表格列出目录与读写权限")

    server.override = {"ok": False, "code": "permission_denied",
                       "message": "那台 Mac 上没有打开「允许打开本机终端」"}
    proc = run_cli(server, ["mac", "ls", "-M", "studio"], expect_exit=1,
                   label="那台 Mac 关着开关 → permission_denied")
    equal(json.loads(proc.stdout)["code"], "permission_denied", "失败响应原样是 JSON")

    print("心跳与静默超时")
    # 心跳的每一个 `\n` 都会重置客户端的 socket 超时：累计时长超过 idle 预算也不该断。
    server.heartbeats = 12
    proc = run_cli(server, ["ping"], idle_timeout=0.3, label="12 次心跳（共 0.6 s）后回响应")
    equal(json.loads(proc.stdout)["ok"], True, "带前导心跳的响应照常解析")
    # 一个字节都不写，超过 idle 预算 → client_timeout，退出码归「超时」一档。
    server.stall = 1.0
    proc = run_cli(server, ["ping"], expect_exit=6, idle_timeout=0.3, label="uTerm 静默")
    equal(json.loads(proc.stdout)["code"], "client_timeout", "静默超时的错误码")
    time.sleep(1.0)  # 等假服务端把那条迟到的响应写完，别串到下一条用例

    run_cli(server, ["run-many", "-H", "a", "-H", "b", "--", "uptime"])
    equal(last(server)["hosts"], ["a", "b"], "run-many 用 hosts 数组")
    check("host" not in last(server), "run-many 不带单数 host")

    run_cli(server, ["quick-commands"])
    run_cli(server, ["quick-run", "磁盘水位", "-H", "prod-web"])
    equal(last(server)["name"], "磁盘水位", "quick-run 带 name")
    equal(last(server)["hosts"], ["prod-web"], "quick-run 覆盖目标")

    print("终端窗口里跑命令")
    run_cli(server, ["terminal", "open", "-H", "mac-01"])
    equal(last(server)["action"], "terminal-open", "terminal open action")
    check("command" not in last(server), "terminal open 不给命令 = 只开窗口")
    run_cli(server, ["terminal", "open", "-H", "mac-01", "--", "sudo", "./bootstrap.zsh", "--only-root-entry"])
    equal(last(server)["command"], "sudo ./bootstrap.zsh --only-root-entry", "terminal open 带 -- 之后的命令")
    run_cli(server, ["terminal", "open", "-H", "mac-01", "-c", "cd ~/x && sudo make install"])
    equal(last(server)["command"], "cd ~/x && sudo make install", "terminal open -c")
    run_cli(server, ["terminal", "wait", "-t", "7A2B", "--wait", "0"])
    equal(last(server)["action"], "terminal-wait", "terminal wait action")
    equal(last(server)["terminal"], "7A2B", "terminal wait 带会话 id")
    equal(last(server)["waitSeconds"], 0.0, "--wait 0 照样发出去")
    proc = run_cli(server, ["terminal", "wait", "-t", "7A2B", "--format", "table"])
    check("root" in proc.stdout and "exit=0" in proc.stdout, "terminal wait 的人类可读输出：输出 + 状态行")

    print("SFTP")
    run_cli(server, ["sftp", "ls", "-H", "prod-web", "/var/log", "--format", "table"])
    equal(last(server)["action"], "sftp-ls", "sftp ls → sftp-ls")
    equal(last(server)["path"], "/var/log", "sftp ls 带 path")

    run_cli(server, ["sftp", "stat", "-H", "prod-web", "/var/log/app.log"])
    equal(last(server)["action"], "sftp-stat", "sftp-stat")

    proc = run_cli(server, ["sftp", "cat", "-H", "prod-web", "/etc/hostname",
                            "--format", "table"])
    equal(last(server)["action"], "sftp-cat", "sftp-cat")
    check("prod-web" in proc.stdout, "cat 直接打印文本")

    # get / put 的传输语义（交 fd、进度、续传、校验）在 exercise_transfers 里对着会读写
    # fd 的假服务端测；这里只看动作名映射与本地前置检查。
    target = os.path.join(root, "hostname.txt")
    run_cli(server, ["sftp", "get", "-H", "prod-web", "/etc/hostname", target])
    equal(last(server)["action"], "sftp-get", "sftp-get")
    run_cli(server, ["sftp", "get", "-H", "prod-web", "/etc/hostname", target],
            expect_exit=2, label="get 已存在不覆盖")

    source = os.path.join(root, "upload.txt")
    open(source, "wb").write(b"hello")
    run_cli(server, ["sftp", "put", "-H", "prod-web", source, "/tmp/hello"])
    equal(last(server)["action"], "sftp-put", "sftp-put")
    equal(last(server)["path"], "/tmp/hello", "put 的 path 是远端路径")
    check("contentBase64" not in last(server), "put 不再把文件内容塞进请求")

    run_cli(server, ["sftp", "mkdir", "-H", "prod-web", "/tmp/d"])
    equal(last(server)["action"], "sftp-mkdir", "sftp-mkdir")
    run_cli(server, ["sftp", "rm", "-H", "prod-web", "/tmp/f"])
    equal(last(server)["action"], "sftp-rm", "sftp-rm")
    run_cli(server, ["sftp", "rmdir", "-H", "prod-web", "/tmp/d"])
    equal(last(server)["action"], "sftp-rmdir", "sftp-rmdir")
    run_cli(server, ["sftp", "mv", "-H", "prod-web", "/tmp/a", "/tmp/b"])
    equal(last(server)["action"], "sftp-mv", "sftp-mv")
    equal(last(server)["newPath"], "/tmp/b", "sftp-mv 用 newPath")
    run_cli(server, ["sftp", "chmod", "-H", "prod-web", "/tmp/a", "644"])
    equal(last(server)["mode"], "644", "sftp-chmod 用 mode 字符串")

    print("转发与终端")
    run_cli(server, ["forward", "list", "--format", "table"])
    equal(last(server)["action"], "forward-list", "forward-list")
    run_cli(server, ["forward", "start", "-r", "pg"])
    equal(last(server)["rule"], "pg", "forward-start 用 rule")
    run_cli(server, ["forward", "stop", "-r", "pg"])
    equal(last(server)["action"], "forward-stop", "forward-stop")
    run_cli(server, ["forward", "stop", "-r", "pg", "-H", "prod-web"])
    equal(last(server)["host"], "prod-web", "forward-stop 可按主机收窄")
    run_cli(server, ["forward", "add", "-H", "prod-web", "-n", "k3s", "--kind", "remote",
                     "--listen", "192.168.31.122:18443", "--dest", "127.0.0.1:18443"])
    equal(last(server)["action"], "forward-add", "forward-add")
    equal(last(server)["name"], "k3s", "forward-add 用 name")
    equal(last(server)["forward"], {"kind": "remote", "listenHost": "192.168.31.122",
                                    "listenPort": 18443, "destHost": "127.0.0.1",
                                    "destPort": 18443}, "forward-add 的规则内容")
    run_cli(server, ["forward", "add", "-H", "prod-web", "-n", "pg", "--kind", "local",
                     "--listen", "15432", "--dest", "[fd00::9]:5432"])
    equal(last(server)["forward"], {"kind": "local", "listenPort": 15432,
                                    "destHost": "fd00::9", "destPort": 5432},
          "监听只给端口、目标 IPv6 加方括号")
    run_cli(server, ["forward", "add", "-H", "prod-web", "-n", "s", "--kind", "dynamic",
                     "--listen", "1080"])
    equal(last(server)["forward"], {"kind": "dynamic", "listenPort": 1080}, "dynamic 无目标")
    before = len(server.requests)
    for bad in (["--kind", "local", "--listen", "15432"],
                ["--kind", "dynamic", "--listen", "1080", "--dest", "a:1"],
                ["--kind", "local", "--listen", "99999", "--dest", "a:1"],
                ["--kind", "local", "--listen", "1", "--dest", "5432"],
                ["--kind", "local", "--listen", "::1:80", "--dest", "a:1"]):
        run_cli(server, ["forward", "add", "-H", "prod-web", "-n", "x"] + bad, expect_exit=2)
    equal(len(server.requests), before, "参数不对的 add 不发请求")
    run_cli(server, ["forward", "remove", "-r", "k3s"])
    equal(last(server)["action"], "forward-remove", "forward-remove")

    run_cli(server, ["terminals", "--format", "table"])
    equal(last(server)["action"], "terminals", "terminals")
    proc = run_cli(server, ["terminal", "read", "-t", "7A2B", "--lines", "40",
                            "--format", "table"])
    equal(last(server)["action"], "terminal-read", "terminal-read")
    equal(last(server)["lines"], 40, "terminal-read 用 lines")
    check("up 12 days" in proc.stdout, "读屏按行打印")
    run_cli(server, ["terminal", "send", "-t", "7A2B", "uptime", "--enter"])
    equal(last(server)["text"], "uptime", "terminal-send 用 text")
    equal(last(server)["enter"], True, "terminal-send --enter")
    run_cli(server, ["terminal", "open", "-H", "prod-web"])
    equal(last(server)["action"], "terminal-open", "terminal-open")
    run_cli(server, ["disconnect", "-H", "prod-web"])
    equal(last(server)["action"], "disconnect", "disconnect")
    run_cli(server, ["relay", "import", "-H", "prod-web"])
    equal(last(server)["action"], "relay-import", "relay import")
    equal(last(server)["host"], "prod-web", "relay import 带 host")
    check("force" not in last(server) and "path" not in last(server), "relay import 缺省不带 force / path")
    run_cli(server, ["relay", "import", "-H", "prod-web", "--path", "/root/c.json", "--replace"])
    equal(last(server)["force"], True, "relay import --replace → force")
    equal(last(server)["path"], "/root/c.json", "relay import --path")
    run_cli(server, ["relay", "check"])
    equal(last(server)["action"], "relay-check", "relay check")
    proc = run_cli(server, ["relay", "install-command", "--interactive", "--", "update"])
    equal(last(server)["action"], "relay-install-command", "relay install-command")
    equal(last(server)["args"], ["update"], "relay install-command 的参数")
    equal(last(server)["mode"], "interactive", "relay install-command --interactive")
    equal(proc.stdout.strip(), "curl -fsSL https://dl.example.com/relay/install.sh | sudo sh -s -- 'update'",
          "relay install-command 原样打印命令（不是 JSON）")
    run_cli(server, ["relay", "install-command"])
    check("args" not in last(server) and "mode" not in last(server), "relay install-command 缺省不带参数（服务端按 install）")
    proc = run_cli(server, ["provider", "list", "--format", "table"])
    equal(last(server)["action"], "provider-list", "provider list")
    check("Example Fleet" in proc.stdout and "provider.example.com" in proc.stdout, "provider list 表格")
    proc = run_cli(server, ["provider", "add", "https://provider.example.com/fleet", "--no-wait"])
    equal(last(server)["action"], "provider-add", "provider add --no-wait 只发一次请求")
    equal(last(server)["provider"], "https://provider.example.com/fleet", "provider add 带地址")
    equal(json.loads(proc.stdout)["enrollment"]["userCode"], "ABCD-2345", "provider add --no-wait 原样回核对码")
    proc = run_cli(server, ["provider", "add", "https://provider.example.com/fleet"])
    equal(last(server)["action"], "provider-wait", "provider add 接着等浏览器里批准")
    check("ABCD-2345" in proc.stderr and "user_code=ABCD-2345" in proc.stderr, "核对码与批准地址打在 stderr")
    check(len(proc.stderr.strip().splitlines()) == 3, "核对码自己占一行（实得 %r）" % proc.stderr)
    equal(json.loads(proc.stdout)["enrollment"]["state"], "added", "stdout 只有最后的结果")
    run_cli(server, ["provider", "remove", "Example Fleet"])
    equal(last(server)["action"], "provider-remove", "provider remove")
    equal(last(server)["provider"], "Example Fleet", "provider remove 带名字")

    print("格式化")
    proc = run_cli(server, ["hosts", "--format", "table"])
    check("prod-web" in proc.stdout and "activeForwards" in proc.stdout, "hosts 表有表头与行")
    proc = run_cli(server, ["--format", "csv", "hosts"])
    check(proc.stdout.splitlines()[0].startswith("name,host,port"), "--format 可写在子命令前")
    proc = run_cli(server, ["hosts"])
    check(json.loads(proc.stdout)["hosts"][0]["id"] == HOST["id"], "默认 json 原样输出")
    proc = run_cli(server, ["run-many", "-H", "a", "-H", "b", "--format", "table",
                            "--", "uptime"])
    check("── prod-web" in proc.stdout and "up 12 days" in proc.stdout,
          "run-many 逐主机分段打印")
    proc = run_cli(server, ["sftp", "ls", "-H", "h", "/var/log", "--format", "table"])
    check("app.log" in proc.stdout and "100644" not in proc.stdout, "entries 表把权限转八进制")
    check("0644" in proc.stdout, "entries 表的 mode 列")
    proc = run_cli(server, ["quick-commands", "--format", "table"])
    check("磁盘水位" in proc.stdout, "quickCommands 表")
    proc = run_cli(server, ["forward", "list", "--format", "table"])
    check("15432" in proc.stdout, "rules 表")
    proc = run_cli(server, ["relay", "check", "--format", "table"])
    check("UDP 不通" in proc.stdout and "check.rttMs" in proc.stdout and "42" in proc.stdout,
          "relay check 表：摘要 + 字段")
    proc = run_cli(server, ["terminals", "--format", "table"])
    check("workspace" in proc.stdout, "terminals 表")
    # stat 表：类型单列，mode 与 ls 一样是 & 0o7777 的八进制（33188 → 0644）。
    proc = run_cli(server, ["sftp", "stat", "-H", "h", "/var/log/app.log",
                            "--format", "table"])
    check("kind" in proc.stdout and "file" in proc.stdout, "stat 表有 kind 列")
    check("0644" in proc.stdout and "33188" not in proc.stdout, "stat 表的 mode 列转八进制")
    # 布尔 false 画成「否」，不能是空白 —— 空白与「字段缺失」的 "-" 分不开。
    proc = run_cli(server, ["hosts", "--format", "table"])
    header, _, row = proc.stdout.splitlines()[:3]
    columns = header.split()
    check("sftpOnly" in columns, "hosts 表有 sftpOnly 列")
    equal(row.split()[columns.index("sftpOnly")], "否", "false 渲染成「否」")
    equal(row.split()[columns.index("cliConnected")], "是", "true 渲染成「是」")

    print("退出码")
    cases = [
        ("control_disabled", 3), ("mutations_disabled", 3), ("host_sftp_only", 3),
        ("host_not_found", 4), ("host_ambiguous", 4), ("rule_not_found", 4),
        ("key_not_found", 4), ("key_ambiguous", 4), ("host_exists", 1),
        ("terminal_ambiguous", 4), ("file_not_found", 4),
        ("connect_failed", 5), ("auth_failed", 5), ("device_locked", 2), ("host_key_unknown", 5),
        ("host_key_changed", 5), ("weak_algorithms", 5), ("forward_failed", 5),
        ("sudo_not_enabled", 3), ("sudo_password_unavailable", 3), ("sudo_password_rejected", 5),
        ("command_timeout", 6), ("handler_timeout", 6), ("client_timeout", 6),
        ("operation_failed", 1), ("not_implemented", 1), ("invalid_request", 1),
    ]
    for code, expected in cases:
        server.override = {"ok": False, "code": code, "message": code}
        run_cli(server, ["ping"], expect_exit=expected, label="code " + code)

    print("run-many 的成败语义")
    partial = {"ok": False, "code": "run_partial_failure",
               "message": "2 台中 1 台失败",
               "results": [RESULT, dict(RESULT, host="prod-db", exitCode=None,
                                        errorCode="connect_failed",
                                        errorMessage="连不上")]}
    server.override = dict(partial)
    proc = run_cli(server, ["run-many", "-H", "a", "-H", "b", "--format", "table",
                            "--", "uptime"], expect_exit=7, label="run_partial_failure → 7")
    check("── prod-db" in proc.stdout and "connect_failed" in proc.stdout,
          "部分失败仍逐主机渲染 results")
    check("up 12 days" in proc.stdout, "部分失败里成功那台的输出也要打出来")

    server.override = dict(partial)
    proc = run_cli(server, ["run-many", "-H", "a", "-H", "b", "--", "uptime"],
                   expect_exit=7, label="run_partial_failure json")
    check(json.loads(proc.stdout)["code"] == "run_partial_failure",
          "json 格式失败响应原样输出")

    server.override = {"ok": False, "code": "run_failed", "message": "2 台全部失败",
                       "hostKey": {"host": "prod-web", "fingerprint": "SHA256:zzz",
                                   "status": "unknown"},
                       "results": [dict(RESULT, exitCode=None,
                                        errorCode="host_key_unknown",
                                        errorMessage="密钥未信任")]}
    proc = run_cli(server, ["run-many", "-H", "a", "-H", "b", "--", "uptime"],
                   expect_exit=5, label="run_failed → 5")
    check(json.loads(proc.stdout)["hostKey"]["fingerprint"] == "SHA256:zzz",
          "全失败时顶层 hostKey 可读")

    print("服务端中途拒收")
    big = os.path.join(root, "toobig.bin")
    with open(big, "wb") as handle:
        handle.write(b"\0" * (4 * 1024 * 1024))
    proc = run_cli(server, ["sftp", "put", "-H", "prod-web", big, "/tmp/big"],
                   expect_exit=1, socket_path=rejecting.path,
                   label="请求体被中途拒收")
    check(json.loads(proc.stdout)["code"] == "request_too_large",
          "写请求时 EPIPE 要先读服务端已写回的响应，而不是报 socket_error")

    server.override = {"ok": False, "code": "host_key_unknown", "message": "未知主机密钥",
                       "hostKey": {"host": "h", "fingerprint": "SHA256:zzz",
                                   "status": "unknown"}}
    proc = run_cli(server, ["run", "-H", "h", "--", "uptime"], expect_exit=5)
    check(json.loads(proc.stdout)["hostKey"]["fingerprint"] == "SHA256:zzz",
          "失败响应原样打 JSON（fingerprint 可读）")

    missing = os.path.join(root, "nope.sock")
    proc = run_cli(server, ["ping"], expect_exit=2, socket_path=missing,
                   label="socket 不存在")
    check(json.loads(proc.stdout)["code"] == "uterm_not_running", "本地判定 uterm_not_running")

    # 真的「残留 socket」：bind 过、进程没了、文件还在 —— connect 得到 ECONNREFUSED。
    stale = os.path.join(root, "stale.sock")
    dead = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    dead.bind(stale)
    dead.close()
    proc = run_cli(server, ["ping"], expect_exit=2, socket_path=stale,
                   label="socket 残留")
    check(json.loads(proc.stdout)["code"] == "uterm_socket_stale", "本地判定 uterm_socket_stale")



def exercise_screen(server, root):
    """屏幕（computer use）：请求编码、截图落盘、等批复的提示、退出码。"""
    print("")
    print("屏幕")
    out = os.path.join(root, "shot.png")
    proc = run_cli(server, ["mac", "screen", "-M", "studio", "--out", out, "--max", "1024", "--jpeg",
                            "--region", "10,20,300,200", "--agent", "claude"])
    request = last(server)
    equal(request["action"], "mac-screen", "mac screen → mac-screen")
    equal(request["mac"]["target"], "studio", "目标 Mac")
    equal(request["mac"]["agent"], "claude", "--agent 进 mac.agent")
    equal(request["mac"]["screen"], {"maxLongEdge": 1024, "jpeg": True, "region": [10.0, 20.0, 300.0, 200.0]},
          "截图选项进 mac.screen")
    body = json.loads(proc.stdout)
    equal(body["mac"]["screen"].get("path"), out, "JSON 里给截图路径")
    check("base64" not in body["mac"]["screen"], "默认不把图片原文放进 JSON")
    equal(read_bytes(out), b"\x89PNG-fake", "截图按原字节写进文件")

    proc = run_cli(server, ["mac", "screen", "-M", "studio", "--base64"])
    check(json.loads(proc.stdout)["mac"]["screen"].get("base64"), "--base64 保留原文")
    proc = run_cli(server, ["mac", "screen", "-M", "studio", "--format", "table"])
    lines = proc.stdout.strip().splitlines()
    check(len(lines) >= 2 and lines[1].endswith("  2×1") and "uterm-screens" in lines[1],
          "缺省写进临时目录的 uterm-screens/，打印路径与宽×高")
    saved = lines[1].rsplit("  ", 1)[0] if len(lines) >= 2 else ""
    if saved and os.path.exists(saved):
        os.remove(saved)

    env_saved = os.environ.get("UTERM_AGENT_NAME")
    os.environ["UTERM_AGENT_NAME"] = "codex"
    try:
        run_cli(server, ["mac", "click", "-M", "studio", "100", "200.5", "--right", "--double",
                         "--mods", "cmd, shift", "--shot", "--settle", "500"])
    finally:
        if env_saved is None:
            os.environ.pop("UTERM_AGENT_NAME", None)
        else:
            os.environ["UTERM_AGENT_NAME"] = env_saved
    request = last(server)
    equal(request["action"], "mac-act", "click → mac-act")
    equal(request["mac"]["agent"], "codex", "没写 --agent 取 UTERM_AGENT_NAME")
    equal(request["mac"]["act"], {"kind": "click", "x": 100.0, "y": 200.5, "button": "right", "count": 2,
                                  "modifiers": ["cmd", "shift"]}, "click 的动作字段")
    equal(request["mac"]["screen"], {"settleMillis": 500, "shot": True}, "--shot / --settle")

    run_cli(server, ["mac", "drag", "-M", "studio", "1", "2", "3", "4", "5", "6", "--duration", "800", "--norm"])
    request = last(server)
    equal(request["mac"]["act"], {"kind": "drag", "path": [[1.0, 2.0], [3.0, 4.0], [5.0, 6.0]], "millis": 800},
          "drag 的路径与时长")
    equal(request["mac"]["screen"], {"norm": True}, "--norm")
    run_cli(server, ["mac", "drag", "-M", "studio", "1", "2", "3"], expect_exit=2, label="drag 坐标不成对")

    run_cli(server, ["mac", "scroll", "-M", "studio", "10", "20", "--down", "5", "--pixels"])
    equal(last(server)["mac"]["act"], {"kind": "scroll", "x": 10.0, "y": 20.0, "direction": "down",
                                       "amount": 5.0, "pixels": True}, "scroll 的方向与量")
    run_cli(server, ["mac", "key", "-M", "studio", "cmd+shift+t", "--repeat", "2"])
    equal(last(server)["mac"]["act"], {"kind": "key", "combo": "cmd+shift+t", "repeatCount": 2}, "key")
    run_cli(server, ["mac", "key", "-M", "studio", "space", "--hold", "600"])
    equal(last(server)["mac"]["act"], {"kind": "key", "combo": "space", "holdMillis": 600}, "key --hold")
    run_cli(server, ["mac", "type", "-M", "studio", "你好 world"])
    equal(last(server)["mac"]["act"], {"kind": "type", "text": "你好 world"}, "type 的文字")
    env = dict(os.environ, UTERM_CONTROL_SOCKET=server.path)
    env.pop("UTERM_SESSION_ID", None)
    piped = subprocess.run([sys.executable, CLIENT, "mac", "type", "-M", "studio", "--stdin"],
                           input="第一行\n第二行", env=env, capture_output=True, text=True)
    equal(piped.returncode, 0, "type --stdin 退出码")
    equal(last(server)["mac"]["act"]["text"], "第一行\n第二行", "type --stdin 原样读标准输入")
    run_cli(server, ["mac", "focus", "-M", "studio", "42"])
    equal(last(server)["mac"]["act"], {"kind": "focus", "windowID": 42}, "focus")
    run_cli(server, ["mac", "wait", "-M", "studio", "1500", "--shot"])
    equal(last(server)["mac"]["act"], {"kind": "wait", "millis": 1500}, "wait")
    run_cli(server, ["mac", "move", "-M", "studio", "5", "6", "--window", "42"])
    equal(last(server)["mac"]["screen"], {"window": 42}, "--window")
    run_cli(server, ["mac", "down", "-M", "studio", "5", "6", "--middle"])
    equal(last(server)["mac"]["act"], {"kind": "down", "x": 5.0, "y": 6.0, "button": "middle"}, "down --middle")

    proc = run_cli(server, ["mac", "windows", "-M", "studio", "--format", "table"])
    equal(last(server)["action"], "mac-windows", "mac windows → mac-windows")
    check("TextEdit" in proc.stdout and "42" in proc.stdout, "windows 的表格")
    run_cli(server, ["mac", "cursor", "-M", "studio"])
    equal(last(server)["action"], "mac-cursor", "mac cursor → mac-cursor")
    run_cli(server, ["mac", "release", "-M", "studio"])
    equal(last(server), dict(last(server), action="mac-release", mac={"target": "studio"}),
          "mac release 只带目标")

    server.preamble = [json.dumps({"event": "notice", "notice": "awaiting_approval"})]
    proc = run_cli(server, ["mac", "screen", "-M", "studio", "--base64"], label="等批复期间先收到提示")
    check("允许" in proc.stderr, "等批复的提示打在 stderr")
    equal(json.loads(proc.stdout)["ok"], True, "提示行之后照常解析结果，stdout 只有 JSON")

    server.preamble = [json.dumps({"event": "notice", "notice": "awaiting_consent"})]
    proc = run_cli(server, ["mac", "click", "-M", "studio", "1", "2"], label="等确认系统授权框上的动作时先收到提示")
    check("系统授权框" in proc.stderr, "等确认的提示打在 stderr")
    equal(json.loads(proc.stdout)["ok"], True, "提示行之后照常解析结果")
    server.preamble = []

    for code, expected in (("authorization_denied", 3), ("consent_denied", 3), ("authorization_timeout", 6), ("grant_stopped", 3),
                           ("stopped_on_mac", 3), ("desktop_disabled", 3), ("screen_permission", 3),
                           ("no_control", 3), ("window_gone", 4), ("mac_too_old", 5), ("user_active", 1),
                           ("screen_locked", 1), ("secure_input", 1), ("invalid_key", 1)):
        server.override = {"ok": False, "code": code, "message": code}
        proc = run_cli(server, ["mac", "click", "-M", "studio", "1", "2"], expect_exit=expected,
                       label="%s → 退出码 %d" % (code, expected))
        equal(json.loads(proc.stdout)["code"], code, "%s 原样是 JSON" % code)


def make_local(root, name, size):
    path = os.path.join(root, name)
    with open(path, "wb") as handle:
        handle.write(os.urandom(size))
    return path


def read_bytes(path):
    with open(path, "rb") as handle:
        return handle.read()


def transfer_of(proc):
    return json.loads(proc.stdout)["transfer"]


# 与客户端里的常量一一对应（续传状态 sidecar / get 的半成品）。
SIDECAR_SUFFIX = ".utermctl-transfer.json"
PART_SUFFIX = ".part"


def sidecar_of(local):
    return local + SIDECAR_SUFFIX


def part_of(local):
    return local + PART_SUFFIX


def wipe(*locals_):
    """清掉一次失败传输留下的状态，好让下一段从干净的地方开始。"""
    for local in locals_:
        for path in (local, sidecar_of(local), sidecar_of(local) + ".tmp", part_of(local)):
            if os.path.exists(path):
                os.unlink(path)


def load_json(path):
    with open(path, "r") as handle:
        return json.load(handle)


def read_lines(path):
    if not os.path.exists(path):
        return []
    with open(path, "r") as handle:
        return [line.strip() for line in handle if line.strip()]


def exercise_transfers(server, root):
    one_mib = 1024 * 1024
    print("传输：put 交 fd，不带文件内容")
    small = make_local(root, "t-small.bin", one_mib + 123)
    payload = read_bytes(small)
    server.reset()
    proc = run_cli(server, ["sftp", "put", "-H", "h", small, "/r/small"])
    put = server.transfers("sftp-put")[0]
    equal(server.fds_seen, [1], "随请求交了 1 个 fd")
    check("contentBase64" not in put and "offset" not in put, "请求体里没有文件内容与分片字段")
    equal(put.get("parallel"), 8, "默认并行 8")
    check("ranges" not in put, "整份上传不带 ranges")
    check(bytes(server.files["/r/small"]) == payload, "服务端经 fd 读到的内容逐字节相同")
    stats = transfer_of(proc)
    equal(stats["bytes"], len(payload), "transfer.bytes = 文件大小")
    equal(stats["parallel"], 8, "transfer.parallel")
    equal(stats["verified"], False, "小于 8 MiB 默认不校验")
    equal(server.runs, [], "小文件不发 run")
    check(not os.path.exists(sidecar_of(small)), "成功后续传状态文件删掉了")

    run_cli(server, ["sftp", "put", "-H", "h", small, "/r/small"], expect_exit=1,
            label="远端已存在 → file_exists")
    run_cli(server, ["sftp", "put", "-H", "h", small, "/r/small", "--force", "--parallel", "3"],
            label="--force 覆盖")
    last_put = server.transfers("sftp-put")[-1]
    equal(last_put.get("force"), True, "--force 透传")
    equal(last_put.get("parallel"), 3, "--parallel 透传")

    print("传输：大文件 put 校验 sha256")
    big = make_local(root, "t-big.bin", 9 * one_mib)
    server.reset()
    proc = run_cli(server, ["sftp", "put", "-H", "h", big, "/r/big", "--quiet"])
    check(bytes(server.files["/r/big"]) == read_bytes(big), "大文件逐字节相同")
    equal(transfer_of(proc)["verified"], True, "≥ 8 MiB 默认校验且一致")
    equal(len(server.runs), 1, "校验发了一条 run")
    check("上传完成" in proc.stderr, "非 tty 时结束仍打一行汇总到 stderr")

    print("传输：get")
    server.reset()
    server.files["/r/g"] = bytearray(os.urandom(3 * one_mib + 7))
    target = os.path.join(root, "g.bin")
    wipe(target)
    proc = run_cli(server, ["sftp", "get", "-H", "h", "/r/g", target])
    equal(server.fds_seen, [1], "get 也交 fd")
    check(read_bytes(target) == bytes(server.files["/r/g"]), "下载内容逐字节相同")
    check(not os.path.exists(part_of(target)), "成功后 .part 改名成目标")
    check(not os.path.exists(sidecar_of(target)), "成功后续传状态文件删掉了")
    equal(transfer_of(proc)["bytes"], 3 * one_mib + 7, "transfer.bytes")
    run_cli(server, ["sftp", "get", "-H", "h", "/r/g", target], expect_exit=2,
            label="本地已存在且没给 --force → 本地拒绝")

    print("传输：中途断了自动续上，只补缺的区间")
    server.reset()
    server.files["/r/g"] = bytearray(os.urandom(2 * one_mib))
    server.fail_after = one_mib
    wipe(target)
    trace = os.path.join(root, "sleep-trace")
    if os.path.exists(trace):
        os.unlink(trace)
    proc = run_cli(server, ["sftp", "get", "-H", "h", "/r/g", target], sleep_trace=trace,
                   label="get 中途失败后自动续传")
    gets = server.transfers("sftp-get")
    equal(len(gets), 2, "一次失败 + 一次续传")
    check("ranges" not in gets[0], "第一次整份")
    equal(gets[1].get("ranges"), [{"offset": one_mib, "length": one_mib}],
          "续传只请求缺的那一半")
    check(read_bytes(target) == bytes(server.files["/r/g"]), "续传拼回来的内容逐字节相同")
    equal(read_lines(trace), ["0.500"], "一次普通重试退避 0.5 秒")

    server.reset()
    server.files["/r/up"] = bytearray()
    del server.files["/r/up"]
    server.fail_after = one_mib
    run_cli(server, ["sftp", "put", "-H", "h", big, "/r/up", "--quiet"], sleep_trace=trace,
            label="put 中途失败后自动续传")
    puts = server.transfers("sftp-put")
    equal(len(puts), 2, "put 也是一次失败 + 一次续传")
    check("ranges" in puts[1] and "force" not in puts[1],
          "续传只补区间、不再带覆盖语义")
    check(bytes(server.files["/r/up"]) == read_bytes(big), "put 续传后内容逐字节相同")

    print("传输：一直失败 → 留下续传状态，--resume 接着传")
    server.reset()
    server.files["/r/g"] = bytearray(os.urandom(2 * one_mib))
    server.fail_after = one_mib // 2
    server.fail_always = "connect_failed"
    wipe(target)
    proc = run_cli(server, ["sftp", "get", "-H", "h", "/r/g", target], expect_exit=5,
                   sleep_trace=trace, label="get 一直失败")
    stats = transfer_of(proc)
    equal(stats["incomplete"], True, "失败时标记 incomplete")
    equal(stats["resumable"], True, "失败时可以 --resume")
    check(os.path.exists(part_of(target)) and not os.path.exists(target),
          "半成品在 .part，目标名没生成")
    saved = load_json(sidecar_of(target))
    equal(saved["version"], 2, "sidecar v2")
    # 首次 + 2 次自动续传，每次都在失败前多搬 512 KiB：记账是累计的。
    equal(saved["done"], [[0, 3 * one_mib // 2]], "续传状态记下了每次尝试累计完成的区间")
    server.fail_always = None
    server.fail_after = None
    del server.requests[:]
    run_cli(server, ["sftp", "get", "-H", "h", "/r/g", target, "--resume"], label="--resume")
    equal(server.transfers("sftp-get")[0].get("ranges"),
          [{"offset": 3 * one_mib // 2, "length": one_mib // 2}],
          "--resume 只请求没完成的区间")
    check(read_bytes(target) == bytes(server.files["/r/g"]), "续传后内容逐字节相同")
    check(not os.path.exists(sidecar_of(target)), "续传成功后状态文件删掉了")

    print("传输：续传前核对身份")
    server.reset()
    server.files["/r/g"] = bytearray(os.urandom(one_mib))
    server.fail_after = 1
    server.fail_always = "connect_failed"
    wipe(target)
    run_cli(server, ["sftp", "get", "-H", "h", "/r/g", target], expect_exit=5,
            sleep_trace=trace, label="先失败一次留下状态")
    server.fail_always = None
    server.files["/r/g"] = bytearray(os.urandom(one_mib + 1))
    proc = run_cli(server, ["sftp", "get", "-H", "h", "/r/g", target, "--resume"],
                   expect_exit=2, label="远端变了 → 拒绝续传")
    check("已经变了" in proc.stderr, "说清楚远端变了")
    wipe(target)
    run_cli(server, ["sftp", "get", "-H", "h", "/r/g", target, "--resume"], expect_exit=2,
            label="没有续传状态 → 拒绝 --resume")

    print("传输：服务端忙 → 退避重试")
    server.reset()
    server.files["/r/g"] = bytearray(os.urandom(one_mib))
    server.busy_once = True
    if os.path.exists(trace):
        os.unlink(trace)
    wipe(target)
    run_cli(server, ["sftp", "get", "-H", "h", "/r/g", target], sleep_trace=trace,
            label="server_busy 后重试成功")
    equal(read_lines(trace), ["0.500"], "server_busy 退避 0.5 秒后重试")
    check("ranges" not in server.transfers("sftp-get")[1],
          "还没完成任何区间时，重试仍整份请求（覆盖语义不丢）")

    print("传输：校验")
    server.reset()
    server.files["/r/big"] = bytearray(os.urandom(9 * one_mib))
    server.sha_override = "0" * 64
    wipe(target)
    proc = run_cli(server, ["sftp", "get", "-H", "h", "/r/big", target, "--quiet"],
                   expect_exit=1, label="sha256 不一致")
    equal(json.loads(proc.stdout)["code"], "checksum_mismatch", "code: checksum_mismatch")
    check(os.path.exists(part_of(target)) and not os.path.exists(target),
          "校验失败不占用目标名")
    server.sha_override = "missing"
    wipe(target)
    proc = run_cli(server, ["sftp", "get", "-H", "h", "/r/big", target, "--quiet"],
                   label="远端没有哈希工具")
    check("跳过校验" in (transfer_of(proc)["verifyNote"] or ""), "没工具只是跳过校验")
    wipe(target)
    server.sha_override = None
    del server.runs[:]
    run_cli(server, ["sftp", "get", "-H", "h", "/r/big", target, "--no-verify", "--quiet"],
            label="--no-verify")
    equal(server.runs, [], "--no-verify 不发 run")

    print("传输：参数校验与输出")
    for bad in (["--parallel", "0"], ["--parallel", "17"], ["--force", "--resume"]):
        run_cli(server, ["sftp", "put", "-H", "h", small, "/r/x"] + bad, expect_exit=2,
                label="put " + " ".join(bad))
    wipe(target)
    server.files["/r/t"] = bytearray(b"abc")
    proc = run_cli(server, ["sftp", "get", "-H", "h", "/r/t", target, "--format", "table"])
    check("parallel" in proc.stdout and "chunks" not in proc.stdout,
          "table 是字段表，没有旧的 chunks 列")
    wipe(target)


def load_client_module():
    """把 scripts/utermctl（无扩展名）当模块载入，好单测按需启动的决策逻辑。"""
    import importlib.machinery
    import importlib.util
    sys.dont_write_bytecode = True   # 别在 scripts/ 下留 __pycache__
    loader = importlib.machinery.SourceFileLoader("utermctl_under_test", CLIENT)
    spec = importlib.util.spec_from_loader(loader.name, loader)
    module = importlib.util.module_from_spec(spec)
    loader.exec_module(module)
    return module


class FakeLauncher(object):
    """替身 `open -W`：exit_code 为 None 表示一直在等（uTerm 在跑），否则立刻以它退出。"""

    def __init__(self, exit_code, stderr=""):
        self.exit_code = exit_code
        self.terminated = False
        self.stderr = __import__("io").StringIO(stderr)

    def poll(self):
        if self.exit_code is not None:
            return self.exit_code
        return -15 if self.terminated else None

    def terminate(self):
        self.terminated = True

    def wait(self, timeout=None):
        return self.poll()

    def kill(self):
        self.terminated = True


def exercise_on_demand_launch(root):
    print("")
    print("按需启动（读不到 uTerm 设置时交给 app 自己把关）")
    client = load_client_module()
    prefs = os.path.join(root, "prefs")
    os.makedirs(prefs)

    def write_plist(name, values):
        import plistlib
        path = os.path.join(prefs, name)
        with open(path, "wb") as stream:
            plistlib.dump(values, stream)
        return path

    readable_on = write_plist("on.plist", {client.ON_DEMAND_KEY: True, client.CONTROL_ENABLED_KEY: True})
    readable_off = write_plist("off.plist", {client.ON_DEMAND_KEY: False, client.CONTROL_ENABLED_KEY: True})
    missing_key = write_plist("empty.plist", {})
    unreadable = write_plist("denied.plist", {client.ON_DEMAND_KEY: True})
    os.chmod(unreadable, 0)
    denied_really = False
    try:
        open(unreadable, "rb").close()
    except PermissionError:
        denied_really = True

    client.PREFERENCE_CANDIDATES = [readable_on]
    equal(client.preference_value(client.ON_DEMAND_KEY), True, "读得到且为开 → True")
    client.PREFERENCE_CANDIDATES = [missing_key]
    equal(client.preference_value(client.ON_DEMAND_KEY), False, "读得到但没设过 → False（默认关）")
    client.PREFERENCE_CANDIDATES = [os.path.join(prefs, "nope.plist")]
    equal(client.preference_value(client.ON_DEMAND_KEY), False, "文件不存在 → False")
    if denied_really:
        client.PREFERENCE_CANDIDATES = [unreadable, os.path.join(prefs, "nope.plist")]
        equal(client.preference_value(client.ON_DEMAND_KEY), None, "读被拒（EPERM/EACCES）→ None，不当成关")
    else:
        print("  skip 以 root 运行，chmod 000 挡不住读")

    launched = []

    def fake_popen(result):
        def popen(argv, **kwargs):
            launched.append(argv)
            return result
        return popen

    client.time.sleep = lambda seconds: None
    client.is_uterm_running = lambda: False
    ready_socket = os.path.join(prefs, "ready.sock")
    client.socket_paths = lambda: [ready_socket]
    client.exchange = lambda path, request, *rest: {"ok": True}

    # 1. 读得到且关着：本地直接拦下，不起进程。
    client.PREFERENCE_CANDIDATES = [readable_off]
    client.subprocess.Popen = fake_popen(FakeLauncher(0))
    started, message = client.start_background_and_wait()
    check(not started and "没有允许 CLI 按需启动" in (message or ""), "设置读得到且关着 → 本地拒绝")
    equal(len(launched), 0, "本地拒绝时不唤起 uTerm")

    # 残留 socket + 按需启动关着：错误码不变，但消息要带上「为什么没自己起」，
    # 否则 Agent 只看到「等它起来」，不知道有个开关能让客户端自己起。
    def refuse(path, request, *rest):
        raise ConnectionRefusedError()
    dead = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    dead.bind(ready_socket)
    dead.close()
    client.exchange = refuse
    response = client.send_request({"id": "stale", "action": "ping"})
    equal(response["code"], client.CODE_SOCKET_STALE, "残留 socket + 按需启动关着 → 仍是 uterm_socket_stale")
    check("允许 CLI 按需启动" in response["message"], "残留 socket 的消息带上按需启动没成功的原因")
    os.unlink(ready_socket)
    client.exchange = lambda path, request, *rest: {"ok": True}

    if denied_really:
        client.PREFERENCE_CANDIDATES = [unreadable]
        # 2. 读不到 → 照样请求启动，带上 --launch-source cli；uTerm 按设置拒绝后立刻退出。
        client.subprocess.Popen = fake_popen(FakeLauncher(0))
        started, message = client.start_background_and_wait()
        check(not started and "拒绝了按需启动" in (message or ""), "读不到设置 + uTerm 退出 → 报「拒绝了按需启动」")
        check(launched and launched[-1][:2] == ["/usr/bin/open", "-gjW"], "用 open -W 等 uTerm 退出")
        check(launched and launched[-1][-3:] == ["--background", "--launch-source", "cli"],
              "唤起参数带 --launch-source cli（app 靠它把关）")

        # 3. 读不到 → uTerm 起来了、接口就绪：成功，并结束等待中的 open。
        waiting = FakeLauncher(None)
        client.subprocess.Popen = fake_popen(waiting)
        open(ready_socket, "w").close()
        started, message = client.start_background_and_wait()
        check(started and message is None, "读不到设置 + 接口就绪 → 成功")
        check(waiting.terminated, "就绪后结束掉等待中的 open -W")
        os.remove(ready_socket)

        # 4. open 本身失败（找不到 app）：报唤起失败，而不是「拒绝」。
        client.subprocess.Popen = fake_popen(FakeLauncher(1, "Unable to find application"))
        started, message = client.start_background_and_wait()
        check(not started and "无法唤起" in (message or "") and "Unable to find" in (message or ""),
              "open 失败 → 报无法唤起并带上原因")

        # 5. uTerm 已经在运行但接口没就绪（如命令行开关关着、读不到偏好）：绝不调 open -gjW（会触发 reopen 抢前台）。
        before_running = len(launched)
        client.is_uterm_running = lambda: True
        client.subprocess.Popen = fake_popen(FakeLauncher(None))
        started, message = client.start_background_and_wait()
        check(not started and message == client.RUNNING_NOT_READY_MESSAGE,
              "uTerm 已在运行但接口未就绪 → 报 RUNNING_NOT_READY_MESSAGE")
        equal(len(launched), before_running, "uTerm 已在运行时绝不调 open -gjW")
        client.is_uterm_running = lambda: False

        # 6. socket 路径本身被系统权限拒绝（EPERM/EACCES）：不吞成不存在、不调 open -gjW。
        denied_dir = os.path.join(prefs, "denied-dir")
        os.makedirs(denied_dir)
        denied_sock = os.path.join(denied_dir, "control.sock")
        os.chmod(denied_dir, 0)
        try:
            before_perm = len(launched)
            client.socket_paths = lambda: [denied_sock, os.path.join(prefs, "missing.sock")]
            client.subprocess.Popen = fake_popen(FakeLauncher(None))
            response = client.send_request({"id": "perm", "action": "ping"})
            equal(response["code"], "socket_error", "socket 目录无权访问 → socket_error")
            check("无权访问" in response["message"], "socket 无权访问时说明权限原因")
            equal(len(launched), before_perm, "socket 无权访问时绝不调 open -gjW")

            # 前面的候选无权访问、后面的候选可连：仍走后面的候选。
            open(ready_socket, "w").close()
            client.socket_paths = lambda: [denied_sock, ready_socket]
            response = client.send_request({"id": "perm-fallback", "action": "ping"})
            check(response.get("ok") is True, "前一个候选无权访问但后续候选可连时仍可连通")
            os.remove(ready_socket)
        finally:
            os.chmod(denied_dir, 0o700)
            client.socket_paths = lambda: [ready_socket]

    os.chmod(unreadable, 0o600)


def exercise_socket_path_too_long():
    """用户名超过 10 个字符：默认 socket 路径放不进 sun_path（2026-11-16 的反馈）。"""
    print("")
    print("socket 路径超过 sun_path 上限")
    client = load_client_module()
    os.environ.pop(client.ENV_SOCKET, None)

    def candidates(user):
        return [p.replace("~", "/Users/" + user, 1) for p in client.SOCKET_CANDIDATES]

    request = {"id": "long", "action": "ping"}
    not_ready = client.LAUNCH_NOT_READY_MESSAGE

    equal(len(candidates("exampleuser")[0].encode()), 104, "exampleuser 的默认路径正好 104 字节")
    check(client.socket_path_too_long_response(request, candidates("abcdefghij"), not_ready) is None,
          "用户名 10 个字符：默认路径放得下，不是这个原因")

    response = client.socket_path_too_long_response(request, candidates("exampleuser"), not_ready)
    equal((response or {}).get("code"), client.CODE_SOCKET_PATH_TOO_LONG, "11 个字符 + 接口没就绪 → socket_path_too_long")
    response_running = client.socket_path_too_long_response(
        request, candidates("exampleuser"), client.RUNNING_NOT_READY_MESSAGE)
    equal((response_running or {}).get("code"), client.CODE_SOCKET_PATH_TOO_LONG,
          "11 个字符 + uTerm 已在运行但接口没就绪 → socket_path_too_long")
    check("更新" in (response or {}).get("message", ""), "消息让用户更新 uTerm")
    check("UTERM_CONTROL_SOCKET" not in (response or {}).get("message", ""), "消息不再给 UTERM_CONTROL_SOCKET 的办法")
    equal(client.exit_code_for(response or {}), client.EXIT_LOCAL, "socket_path_too_long 归本地这一档")
    check(not client.is_retryable("weak_algorithms"), "weak_algorithms（连接方式变弱了，要用户确认）不重试")
    check(not client.is_retryable("device_locked"), "device_locked（这台 Mac 锁着屏，要人来解锁）不重试")

    refused = "uTerm 拒绝了按需启动：需要在 uTerm 设置 ▸ 命令行与技能 里同时打开……"
    check(client.socket_path_too_long_response(request, candidates("exampleuser"), refused) is None,
          "被开关拒绝时照旧报开关的原因")

    huge = "u" * 41
    response = client.socket_path_too_long_response(request, candidates(huge), refused)
    equal((response or {}).get("code"), client.CODE_SOCKET_PATH_TOO_LONG, "41 个字符：短路径也放不下，不管开关")
    check(client.socket_path_too_long_response(request, candidates("u" * 40), refused) is None,
          "40 个字符：短路径放得下，被拒绝时报开关")

    os.environ[client.ENV_SOCKET] = "/tmp/x.sock"
    try:
        check(client.socket_path_too_long_response(request, candidates("exampleuser"), not_ready) is None,
              "显式指定 UTERM_CONTROL_SOCKET 时不判")
    finally:
        os.environ.pop(client.ENV_SOCKET, None)


def exercise_localization():
    """语言探测与翻译表：译文的占位与原文一一对应，zh-Hans 原样返回。"""
    import string
    print("")
    print("本地化")
    client = load_client_module()

    for tag, expected in (
        ("zh-Hans", "zh-Hans"), ("zh-Hans-CN", "zh-Hans"), ("zh-CN", "zh-Hans"), ("zh-SG", "zh-Hans"),
        ("zh_CN.UTF-8", "zh-Hans"), ("zh", "zh-Hans"), ("zh-Hant", "zh-Hant"), ("zh-Hant-HK", "zh-Hant"),
        ("zh-TW", "zh-Hant"), ("zh_HK", "zh-Hant"), ("zh-MO", "zh-Hant"), ("ja-JP", "ja"), ("ja", "ja"),
        ("ko-KR", "ko"), ("ko_KR.UTF-8", "ko"), ("en-US", "en"), ("fr-FR", "en"), ("de", "en"),
        ("C", None), ("POSIX", None), ("", None),
    ):
        equal(client.normalize_language(tag), expected, "语言标记 %r → %r" % (tag, expected))
    equal(client.normalize_language("fr-FR", fallback=None), None, "AppleLanguages 里不支持的语言跳过")

    saved = {name: os.environ.get(name) for name in (client.ENV_LANG, "LC_ALL", "LC_MESSAGES", "LANG")}
    original_apple = client.apple_languages
    try:
        client.apple_languages = lambda: ["fr-FR", "ja-JP", "en-US"]
        os.environ.pop(client.ENV_LANG, None)
        equal(client.detect_language(), "ja", "没有 UTERM_LANG：取 AppleLanguages 里第一个支持的")
        client.apple_languages = lambda: ["fr-FR", "de-DE"]
        equal(client.detect_language(), "en", "AppleLanguages 一个都不支持 → en")
        client.apple_languages = lambda: []
        for name in ("LC_ALL", "LC_MESSAGES"):
            os.environ.pop(name, None)
        os.environ["LANG"] = "zh_TW.UTF-8"
        equal(client.detect_language(), "zh-Hant", "读不到 AppleLanguages：退回 LANG")
        os.environ["LANG"] = "C"
        equal(client.detect_language(), "en", "LANG=C → en")
        os.environ[client.ENV_LANG] = "ko"
        equal(client.detect_language(), "ko", "UTERM_LANG 优先")
        os.environ[client.ENV_LANG] = "es"
        equal(client.detect_language(), "en", "UTERM_LANG 不支持 → en")
    finally:
        client.apple_languages = original_apple
        for name, value in saved.items():
            if value is None:
                os.environ.pop(name, None)
            else:
                os.environ[name] = value

    def fields(text):
        return sorted((name, conversion) for _, name, _, conversion in string.Formatter().parse(text)
                      if name is not None)

    broken = []
    for source, translations in client.TRANSLATIONS.items():
        if len(translations) != len(client.TRANSLATED_LANGUAGES):
            broken.append(source)
            continue
        for text in translations:
            if not text or fields(text) != fields(source) or ("%" in text) != ("%" in source):
                broken.append(source)
    equal(broken, [], "每条译文都有、占位与原文一致、不多出 %（argparse 会把 help 里的 % 当格式符）")

    client._language = "zh-Hans"
    source = "本地文件不存在：{path}"
    equal(client._(source), source, "zh-Hans 原样返回")
    client._language = "en"
    equal(client._(source).format(path="/x"), "Local file doesn't exist: /x", "en 取译文")
    equal(client._("表里没有的话"), "表里没有的话", "表里没有：原样返回")
    client._language = None

    patched_popen, subprocess.Popen = subprocess.Popen, REAL_POPEN
    try:
        help_in_languages(client)
    finally:
        subprocess.Popen = patched_popen


def exercise_peer_text():
    """服务器给的文字（文件名、SFTP 报错原话）打到终端之前：控制字符与双向覆盖符写成看得见的 `<U+XXXX>`、
    换行变空格；名字里正常的格式字符（ZWJ、ZWNJ、软连字符、U+2060）原样留着；截断不切开转义；JSON 一字不差。"""
    print("服务器原话")
    client = load_client_module()
    hostile = "a\x1b]0;pwned\x07b\u009b2J\u202ec\U000e0041d\nnext"
    equal(client.terminal_safe(hostile), "a<U+001B>]0;pwned<U+0007>b<U+009B>2J<U+202E>c<U+E0041>d next",
          "terminal_safe 把 ESC / C1 / 双向覆盖 / 标签字符写成看得见的转义，换行变空格")
    for name, label in (("caf\ufffdE9\u2060.txt", "非 UTF-8 名字的转义结束符 U+2060"),
                        ("\U0001F468\u200d\U0001F469\u200d\U0001F467.png", "emoji 的 ZWJ 组合"),
                        ("\u0645\u06cc\u200c\u062e\u0648\u0627\u0647\u0645.txt", "波斯文里的 ZWNJ"),
                        ("hyphen\u00adated.md", "软连字符")):
        equal(client.terminal_safe(name), name, label + "原样留着")
    clipped = client.clip_safe("x" * 8 + "\u202e" + "y" * 20, 12)
    check("<U+202E>" in clipped or "<U" not in clipped, "截断不把 <U+XXXX> 切开（实得 %r）" % clipped)
    check(clipped.endswith("…") and len(clipped) <= 12, "截断后不超过上限并补「…」")
    response = {"ok": False, "code": "operation_failed", "message": hostile}
    text = client.as_json(response)
    check(all(not (0x7F <= ord(c) <= 0x9F) and c not in "\u202e\U000e0041" for c in text),
          "as_json 把 C1 / Cf 写成 \\u 转义")
    equal(json.loads(text), response, "as_json 解析回来一字不差")
    zwj = {"name": "\U0001F468\u200d\U0001F469"}
    equal(client.as_json(zwj), json.dumps(zwj, ensure_ascii=False, indent=2, sort_keys=True),
          "正常的格式字符在 JSON 里也原样")
    table = client.render_table(["name"], [[hostile]])
    check("\x1b" not in table and "\u202e" not in table and "<U+202E>" in table,
          "表格里的远端文字转义成看得见的样子")
    csv_text = client.render_csv(["name"], [[hostile]])
    check("\x1b" not in csv_text and "\u009b" not in csv_text, "CSV 里的远端文字转义成看得见的样子")


def exercise_output_boundary():
    """stdout / stderr 的出口：给人看的文字（空表时的说明、对面报的名字、进度行）在出口统一消毒；
    JSON、命令输出、文件正文原样。"""
    print("输出出口")
    client = load_client_module()
    hostile = "dir\x1b]52;c;cGF5bG9hZA==\x07\u202e/x"

    def emitted(text):
        buffer = io.StringIO()
        client.emit(text, stream=buffer)
        return buffer.getvalue()

    args = client.build_parser().parse_args(["sftp", "ls", "-H", "prod-web", "--format", "table"])
    empty = {"ok": True, "entries": [], "message": hostile + "：0 项"}
    out = emitted(client.render(empty, "table", args))
    check("\x1b" not in out and "\u202e" not in out and "<U+001B>" in out, "空表时的说明在出口消毒（实得 %r）" % out)

    as_json = client.as_json(empty)
    equal(emitted(as_json), as_json + "\n", "JSON 在出口一字不动")
    equal(json.loads(emitted(as_json)), empty, "JSON 解析回来一字不差")

    run = {"ok": True, "result": {"host": "prod-web", "exitCode": 1, "durationMs": 3,
                                  "errorCode": "x", "errorMessage": hostile, "output": "raw\x1b[31mred\n"}}
    run_args = client.build_parser().parse_args(["run", "-H", "prod-web", "--format", "table", "--", "true"])
    out = emitted(client.render(run, "table", run_args))
    check("raw\x1b[31mred" in out, "命令的输出原样（和 ssh 一样）")
    check("\u202e" not in out.split("raw")[0], "主机行里的报错原话消毒")

    cat_args = client.build_parser().parse_args(["sftp", "cat", "-H", "prod-web", "/x", "--format", "table"])
    binary = {"ok": True, "file": {"path": hostile, "bytes": 3, "text": None}}
    out = emitted(client.render(binary, "table", cat_args))
    check("\x1b" not in out and "\u202e" not in out, "「不是文本」提示里的远端路径消毒")
    text = {"ok": True, "file": {"path": "/x", "bytes": 3, "text": "a\x1bb"}}
    equal(emitted(client.render(text, "table", cat_args)), "a\x1bb\n", "文件正文原样（同 cat）")

    saved = sys.stderr
    sys.stderr = io.StringIO()
    try:
        progress = client.Progress(hostile, 10, live=False)
        progress.finish(hostile + " 完成")
        written = sys.stderr.getvalue()
    finally:
        sys.stderr = saved
    check("\x1b" not in written and "\u202e" not in written, "进度汇总行消毒（实得 %r）" % written)


def help_in_languages(client):
    for language in ("en", "zh-Hant", "ja", "ko"):
        env = dict(os.environ)
        env["UTERM_LANG"] = language
        env["UTERM_CONTROL_SOCKET"] = "/nonexistent/utermctl-selftest.sock"
        proc = subprocess.run([sys.executable, CLIENT, "--help"], env=env,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=30)
        text = proc.stdout.decode("utf-8", "replace")
        expected = client.TRANSLATIONS[
            "通过正在运行的 uTerm 使用其已保存的主机执行命令、读写文件、启停转发"][
            client.TRANSLATED_LANGUAGES.index(language)]
        check(proc.returncode == 0 and expected.split()[0] in text,
              "UTERM_LANG=%s 的 --help 出译文" % language)


class FakeMothership(object):
    """进程内假的「另一台 Mac」：把 `send_request` 换成它，文件操作落在 mktemp 出来的目录里。

    清单按服务端的口径列（`.git` 目录不列、`.git` 文件照列、构建目录不列），批流按 UTB1 解开照做。
    `truncated` / `unreadable` / `omit_unreadable` 模拟清单不完整与不会报读失败的版本；
    `fail_get` 里的路径下载失败；`on_batch` 在第一次批量写入时回调（模拟同步途中用户改了文件）。"""

    def __init__(self, client, scratch):
        self.client = client
        self.scratch = scratch
        self.truncated = False
        self.unreadable = []
        self.omit_unreadable = False
        self.fail_get = set()
        self.on_batch = None
        self.run_exit = 0
        self.runs = []
        self.tars = {}

    def manifest(self, root):
        lines = []
        for cur, dirs, files in os.walk(root):
            dirs[:] = sorted(d for d in dirs
                             if d not in self.client.WORKSPACE_SKIP_DIRS and not d.startswith(".uterm-"))
            rel_dir = os.path.relpath(cur, root)
            for name in sorted(dirs + files):
                if name.startswith(".uterm-"):
                    continue
                full = os.path.join(cur, name)
                rel = name if rel_dir == "." else rel_dir + "/" + name
                st = os.lstat(full)
                if os.path.islink(full):
                    rec = {"p": rel, "k": "l", "s": st.st_size, "t": st.st_mtime_ns, "m": st.st_mode & 0o7777,
                           "l": os.readlink(full)}
                elif os.path.isdir(full):
                    rec = {"p": rel, "k": "d", "s": 0, "t": st.st_mtime_ns, "m": st.st_mode & 0o7777}
                else:
                    rec = {"p": rel, "k": "f", "s": st.st_size, "t": st.st_mtime_ns, "m": st.st_mode & 0o7777}
                lines.append(json.dumps(rec))
            # os.walk 会进符号链接指向的目录以外的普通目录；链接本身已经列过
            dirs[:] = [d for d in dirs if not os.path.islink(os.path.join(cur, d))]
        return ("\n".join(lines) + "\n").encode("utf-8") if lines else b""

    def apply_batch(self, root, blob):
        count = struct.unpack(">I", blob[4:8])[0]
        cursor = 8
        for _index in range(count):
            kind, mode, mtime, plen = struct.unpack(">BIqH", blob[cursor:cursor + 15])
            cursor += 15
            rel = blob[cursor:cursor + plen].decode("utf-8")
            cursor += plen
            dlen = struct.unpack(">I", blob[cursor:cursor + 4])[0]
            cursor += 4
            data = blob[cursor:cursor + dlen]
            cursor += dlen
            target = os.path.join(root, rel)
            if kind == 1:
                os.makedirs(os.path.dirname(target), exist_ok=True)
                with open(target, "wb") as handle:
                    handle.write(data)
                os.chmod(target, mode or 0o644)
                if mtime:
                    os.utime(target, ns=(mtime, mtime))
            elif kind == 2:
                os.makedirs(target, exist_ok=True)
            elif kind == 3:
                if os.path.isdir(target) and not os.path.islink(target):
                    shutil.rmtree(target)
                elif os.path.lexists(target):
                    os.unlink(target)
            elif kind == 4:
                if os.path.lexists(target):
                    os.unlink(target)
                os.symlink(data.decode("utf-8"), target)
            elif kind == 5:
                try:
                    os.rmdir(target)
                except OSError:
                    pass

    def __call__(self, request, fd=None, on_progress=None):
        action = request["action"]
        path = request.get("path")
        if action == "mac-tree-manifest":
            if not os.path.isdir(path):
                return {"ok": False, "code": "file_not_found", "message": path}
            os.ftruncate(fd, 0)
            os.lseek(fd, 0, 0)
            os.write(fd, self.manifest(path))
            payload = {"truncated": self.truncated}
            if not self.omit_unreadable:
                payload["unreadable"] = list(self.unreadable)
            return {"ok": True, "code": "ok", "mac": payload}
        if action == "mac-batch-apply":
            os.lseek(fd, 0, 0)
            blob = b""
            while True:
                piece = os.read(fd, 1 << 20)
                if not piece:
                    break
                blob += piece
            self.apply_batch(path, blob)
            if self.on_batch is not None:
                hook, self.on_batch = self.on_batch, None
                hook()
            return {"ok": True, "code": "ok", "mac": {}}
        if action == "mac-get":
            source = self.tars.get(path, path)
            if path in self.fail_get or not os.path.isfile(source):
                return {"ok": False, "code": "file_not_found", "message": path}
            with open(source, "rb") as handle:
                data = handle.read()
            os.ftruncate(fd, 0)
            os.lseek(fd, 0, 0)
            os.write(fd, data)
            return {"ok": True, "code": "ok", "transfer": {"bytes": len(data)}}
        if action == "mac-put":
            os.lseek(fd, 0, 0)
            data = b""
            while True:
                piece = os.read(fd, 1 << 20)
                if not piece:
                    break
                data += piece
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, "wb") as handle:
                handle.write(data)
            return {"ok": True, "code": "ok"}
        if action == "mac-touch":
            seconds = request["mac"]["seconds"]
            os.utime(path, (seconds, seconds))
            return {"ok": True, "code": "ok"}
        if action == "mac-mkdir":
            os.makedirs(path, exist_ok=True)
            return {"ok": True, "code": "ok"}
        if action == "mac-hash":
            return {"ok": True, "code": "ok", "mac": {"sha256": hashlib.sha256(open(path, "rb").read()).hexdigest()}}
        if action == "mac-stat":
            if not os.path.lexists(path):
                return {"ok": False, "code": "file_not_found", "message": path}
            return {"ok": True, "code": "ok", "stat": {"kind": "directory" if os.path.isdir(path) else "file"}}
        if action == "mac-rm":
            self.tars.pop(path, None)
            return {"ok": True, "code": "ok"}
        if action == "mac-run":
            command = request.get("command") or ""
            self.runs.append(command)
            argv = shlex.split(command) if command.startswith("tar ") else None
            if argv and "-cf" in argv:
                # 打包产物：输出改写进 mktemp 目录，后面的 mac-get 按原路径取
                fake_tar = os.path.join(self.scratch, "remote-%d.tar" % len(self.tars))
                wanted = argv[argv.index("-cf") + 1]
                argv[argv.index("-cf") + 1] = fake_tar
                code = subprocess.call(argv)
                self.tars[wanted] = fake_tar
                return {"ok": True, "code": "ok", "result": {"exitCode": code, "output": ""}}
            return {"ok": True, "code": "ok",
                    "result": {"exitCode": self.run_exit, "output": "ran\n", "durationMs": 1}}
        return {"ok": False, "code": "invalid_request", "message": action}


def write_file(path, data, mtime=None):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as handle:
        handle.write(data)
    if mtime is not None:
        os.utime(path, ns=(mtime, mtime))


def file_bytes(path):
    with open(path, "rb") as handle:
        return handle.read()


def exercise_compute_dock(root):
    print("雷电算力底座（workspace / offload / shard-test）")
    client = load_client_module()
    # 进程内的用例：状态目录、规则目录都只在 mktemp 里；不让任何调用去碰真实家目录。
    saved_env = {key: os.environ.get(key) for key in ("UTERM_STATE_DIR", "UTERM_CONTROL_SOCKET",
                                                     "UTERM_AGENT_RULES_HOME")}
    os.environ["UTERM_STATE_DIR"] = os.path.join(root, "dock-state")
    os.environ["UTERM_CONTROL_SOCKET"] = os.path.join(root, "dock-none.sock")
    os.environ.pop("UTERM_AGENT_RULES_HOME", None)
    client._AGENT_RULES_AUTO_DONE = True
    # 按需启动那组用例换过 subprocess.Popen；这里要真起 tar / python 子进程。
    patched_popen = subprocess.Popen
    subprocess.Popen = REAL_POPEN
    try:
        exercise_compute_dock_pure(client, root)
        exercise_compute_dock_sync(client, root)
        exercise_compute_dock_commands(client, root)
        exercise_compute_dock_rules(client, root)
    finally:
        subprocess.Popen = patched_popen
        for key, value in saved_env.items():
            if value is None:
                os.environ.pop(key, None)
            else:
                os.environ[key] = value


def exercise_compute_dock_pure(client, root):
    equal(client.canonical_workspace_path("/Users/Alice/Workspace/acme/app"),
          "/Users/Shared/Workspace/acme/app", "大写用户名 Workspace 路径规范化")
    equal(client.canonical_workspace_path("/Users/alice/Workspace/acme/app"),
          "/Users/Shared/Workspace/acme/app", "小写用户名 Workspace 路径规范化对齐")
    equal(client.canonical_workspace_path("/Users/alice/code/app"), None,
          "不在 ~/Workspace 下的目录不按目录名拼远端路径（同名仓库会撞进同一个目录）")
    equal(client.canonical_workspace_path("/Volumes/x/app"), None, "外置盘上的目录同样要显式登记")
    try:
        client.require_remote_path("/Users/alice/code/app", None)
        check(False, "映射不到远端路径时拒绝")
    except SystemExit:
        check(True, "映射不到远端路径时拒绝")

    batches = client.encode_utb1_batches([
        (client.UTB1_OP_MKDIR, "src", 0o755, 1700000000000000000, b""),
        (client.UTB1_OP_WRITE, "src/main.swift", 0o644, 1700000001000000000, b"print(1)\n"),
    ])
    equal(len(batches), 1, "小批量合并为单条 UTB1 批流")
    check(batches[0].startswith(b"UTB1\x00\x00\x00\x02"), "UTB1 魔数与大端条目计数正确")

    base = {name: {"k": "f", "s": 10, "t": 1000000000, "m": 0o644}
            for name in ("same.swift", "local_edit.swift", "remote_edit.swift", "both_edit.swift", "local_del.swift")}
    loc = {
        "same.swift": {"k": "f", "s": 10, "t": 1000000000, "m": 0o644},
        "local_edit.swift": {"k": "f", "s": 14, "t": 2000000000, "m": 0o644},
        "remote_edit.swift": {"k": "f", "s": 10, "t": 1000000000, "m": 0o644},
        "both_edit.swift": {"k": "f", "s": 22, "t": 2000000000, "m": 0o644},
    }
    rem = {
        "same.swift": {"k": "f", "s": 10, "t": 1000000000, "m": 0o644},
        "local_edit.swift": {"k": "f", "s": 10, "t": 1000000000, "m": 0o644},
        "remote_edit.swift": {"k": "f", "s": 18, "t": 3000000000, "m": 0o644},
        "both_edit.swift": {"k": "f", "s": 31, "t": 3000000000, "m": 0o644},
        "local_del.swift": {"k": "f", "s": 10, "t": 1000000000, "m": 0o644},
    }
    plan = client.compute_three_way_plan(loc, rem, base, direction="auto", prefer="local")
    equal(plan["push"], ["both_edit.swift", "local_edit.swift"], "本地改动与本地优先冲突进入 push")
    equal(plan["pull"], ["remote_edit.swift"], "仅远端改动进入 pull")
    equal(plan["delete_remote"], ["local_del.swift"], "仅本地删除进入 delete_remote")
    equal([c["path"] for c in plan["conflicts"]], ["both_edit.swift"], "两边都改过识别为冲突")

    for name in (".git", "sub/.git"):
        check(client.workspace_sync_ignored(name, {"k": "f"}), "%s（worktree 的 .git 文件）不同步" % name)
    for name in (".env", ".env.local", "config/.env.production", "id_ed25519", "certs/dev.p12", "AuthKey_X.p8"):
        check(client.workspace_sync_ignored(name, {"k": "f"}), "%s 不同步" % name)
    for name in (".env.example", "id_ed25519.pub", "README.md", "server.pem"):
        check(not client.workspace_sync_ignored(name, {"k": "f"}), "%s 照常同步" % name)

    classes = ["ATests", "BTests", "CTests", "DTests"]
    timings = {"ATests": 12.0, "BTests": 8.0, "CTests": 6.0, "DTests": 4.0}
    r_cls, l_cls, r_w, l_w = client.partition_test_shards(classes, timings, remote_ratio=0.65)
    equal(sorted(r_cls + l_cls), classes, "分片覆盖全部测试类且无遗漏重复")
    check(r_w >= l_w and l_w > 0, "65:35 权重下远端承担大头、本机并行分担（%.1f vs %.1f）" % (r_w, l_w))

    shard = client.judge_shard({"ok": True, "exitCode": 0, "output": "** TEST SUCCEEDED **\n"}, ["ATests"])
    equal((shard["ok"], shard.get("error")), (False, "no_tests_executed"), "退出码 0 但一个用例都没跑的分片报红")
    shard = client.judge_shard({"ok": True, "exitCode": 0, "output":
                                "Test Suite 'Selected tests' passed at 2026-12-16.\n"
                                "\t Executed 12 tests, with 0 failures (0 unexpected) in 1.2 (1.3) seconds\n"},
                               ["ATests"])
    check(shard["ok"], "确实跑了用例的分片通过")
    equal(client.judge_shard({"ok": True, "exitCode": 0, "output": ""}, [])["ok"], True,
          "没分到测试类的分片不要求有用例")

    parser = client.build_parser()
    parsed = parser.parse_args(["shard-test", "--project", "p.xcodeproj", "--scheme", "S",
                                "--configuration", "Debug", "--destination", "platform=macOS"])
    equal(parsed.configuration, "Debug", "shard-test 接受 Makefile 传的 --configuration")
    equal(parser.parse_args(["shard-test", "--test-target", "AppTests"]).target, "AppTests",
          "shard-test 的 --test-target 与 --target 同义")
    check(parser.parse_args(["offload", "--require-remote", "--", "make", "build"]).require_remote,
          "offload 认 --require-remote")
    equal(client.exit_code_for(client.mark_remote_exit(
        {"ok": True, "code": "ok", "result": {"exitCode": 65}})) != 0, True, "远端命令退出码非 0 时 offload 退出码非 0")
    equal(client.exit_code_for(client.mark_remote_exit(
        {"ok": True, "code": "ok", "result": {"exitCode": None}})) != 0, True, "远端命令被信号终止也算失败")


def exercise_compute_dock_sync(client, root):
    scratch = tempfile.mkdtemp(prefix="dock-", dir=root)
    fake = FakeMothership(client, scratch)
    real_send = client.send_request
    client.send_request = fake
    try:
        dock_sync_cases(client, fake, scratch)
    finally:
        client.send_request = real_send


def fresh_pair(scratch, name):
    local = os.path.join(scratch, name, "local")
    remote = os.path.join(scratch, name, "remote")
    os.makedirs(local)
    os.makedirs(remote)
    return local, remote


def dock_sync_cases(client, fake, scratch):
    # 1) 同步途中本地保存的改动、新建的文件，下一轮不能被远端旧版盖掉或被删
    local, remote = fresh_pair(scratch, "race")
    write_file(os.path.join(local, "a.txt"), b"v1")

    def edit_during_sync():
        write_file(os.path.join(local, "a.txt"), b"v2-saved-while-syncing", mtime=1_900_000_000_000_000_000)
        write_file(os.path.join(local, "new.txt"), b"created-while-syncing")

    fake.on_batch = edit_during_sync
    first = client.reconcile_workspace(local, "m1", remote)
    check(first.get("ok"), "第一轮同步成功（%s）" % first.get("message"))
    second = client.reconcile_workspace(local, "m1", remote)
    check(second.get("ok"), "第二轮同步成功（%s）" % second.get("message"))
    equal(file_bytes(os.path.join(local, "a.txt")), b"v2-saved-while-syncing",
          "同步途中保存的改动没有被远端旧版盖掉")
    check(os.path.exists(os.path.join(local, "new.txt")), "同步途中新建的文件没有被删")
    equal(file_bytes(os.path.join(remote, "a.txt")), b"v2-saved-while-syncing", "途中的改动下一轮推到了远端")

    # 2) 远端清单不完整：截断、报了读不了的目录、不会报读失败的版本 —— 都不删本地
    local, remote = fresh_pair(scratch, "partial")
    for index in range(30):
        write_file(os.path.join(local, "src", "f%02d.swift" % index), b"x" * index)
    check(client.reconcile_workspace(local, "m1", remote).get("ok"), "建立基线")
    shutil.rmtree(os.path.join(remote, "src"))
    os.makedirs(os.path.join(remote, "src"))
    fake.truncated = True
    resp = client.reconcile_workspace(local, "m1", remote)
    fake.truncated = False
    equal(resp.get("code"), "manifest_incomplete", "远端清单被截断时整轮停下")
    fake.unreadable = ["src"]
    resp = client.reconcile_workspace(local, "m1", remote)
    fake.unreadable = []
    equal(resp.get("code"), "manifest_incomplete", "远端有目录读不了时整轮停下")
    fake.omit_unreadable = True
    resp = client.reconcile_workspace(local, "m1", remote)
    fake.omit_unreadable = False
    equal(resp.get("code"), "manifest_unverified", "那边不报读失败时不删本地文件")
    equal(len(os.listdir(os.path.join(local, "src"))), 30, "清单不完整时本地 30 个文件一个没少")

    # 3) 远端被整个清空：判定为可疑的大批删除，默认拒绝
    resp = client.reconcile_workspace(local, "m1", remote)
    equal(resp.get("code"), "mass_delete_blocked", "远端整个清空时不跟着删本地")
    equal(len(os.listdir(os.path.join(local, "src"))), 30, "大批删除被拦下后本地文件都在")
    resp = client.reconcile_workspace(local, "m1", remote, allow_mass_delete=True)
    check(resp.get("ok") and not os.listdir(os.path.join(local, "src")), "--allow-mass-delete 明确放行后才删")

    # 4) 本机有目录读不了：整轮停下，不把读不到的文件当成删了
    local, remote = fresh_pair(scratch, "unreadable-local")
    write_file(os.path.join(local, "locked", "a.txt"), b"a")
    check(client.reconcile_workspace(local, "m1", remote).get("ok"), "建立基线")
    os.chmod(os.path.join(local, "locked"), 0)
    try:
        resp = client.reconcile_workspace(local, "m1", remote)
    finally:
        os.chmod(os.path.join(local, "locked"), 0o755)
    if os.geteuid() != 0:
        equal(resp.get("code"), "local_read_failed", "本机目录读不了时整轮停下")
        check(os.path.exists(os.path.join(remote, "locked", "a.txt")), "本机读不了时不删远端")

    # 5) 冲突：被覆盖那一边的备份没落盘就停下，两边都不动
    local, remote = fresh_pair(scratch, "backup")
    write_file(os.path.join(local, "c.txt"), b"base")
    check(client.reconcile_workspace(local, "m1", remote).get("ok"), "建立基线")
    write_file(os.path.join(local, "c.txt"), b"local-edit", mtime=1_900_000_000_000_000_000)
    write_file(os.path.join(remote, "c.txt"), b"remote-edit!", mtime=1_900_000_001_000_000_000)
    fake.fail_get.add(os.path.join(remote, "c.txt"))
    resp = client.reconcile_workspace(local, "m1", remote, prefer="local")
    fake.fail_get.clear()
    equal(resp.get("code"), "backup_failed", "远端那份备份失败时停下")
    equal(file_bytes(os.path.join(remote, "c.txt")), b"remote-edit!", "备份失败时远端改动没被覆盖")
    resp = client.reconcile_workspace(local, "m1", remote, prefer="local")
    check(resp.get("ok"), "备份成功后按 --prefer local 解决冲突")
    archived = (resp.get("workspace") or {}).get("conflicts", [{}])[0].get("archivedAt")
    check(archived and file_bytes(archived) == b"remote-edit!", "远端改动先完整备份到 .uterm/conflicts")
    equal(file_bytes(os.path.join(remote, "c.txt")), b"local-edit", "冲突按本地优先覆盖远端")

    # 6) 单向推送：远端「上次同步之后改过」的文件也先备份
    write_file(os.path.join(remote, "c.txt"), b"remote-again", mtime=1_900_000_002_000_000_000)
    write_file(os.path.join(local, "c.txt"), b"local-again!", mtime=1_900_000_003_000_000_000)
    resp = client.reconcile_workspace(local, "m1", remote, direction="up")
    backup = (resp.get("workspace") or {}).get("backupDir")
    check(resp.get("ok") and backup and file_bytes(os.path.join(backup, "c.txt")) == b"remote-again",
          "--direction up 覆盖远端改动前先备份")

    # 7) .git 文件（worktree）、.env、私钥不同步；.env.example 照常
    local, remote = fresh_pair(scratch, "ignored")
    write_file(os.path.join(local, ".git"), b"gitdir: /Users/alice/repo/.git/worktrees/x\n")
    write_file(os.path.join(local, ".env"), b"TOKEN=secret\n")
    write_file(os.path.join(local, ".env.example"), b"TOKEN=\n")
    write_file(os.path.join(local, "keys", "id_ed25519"), b"PRIVATE\n")
    resp = client.reconcile_workspace(local, "m1", remote)
    check(resp.get("ok"), "带 .git 文件的 worktree 同步成功")
    check(not os.path.exists(os.path.join(remote, ".git")), "worktree 的 .git 文件不镜像到远端")
    check(not os.path.exists(os.path.join(remote, ".env")), ".env 不镜像到远端")
    check(not os.path.exists(os.path.join(remote, "keys", "id_ed25519")), "私钥不镜像到远端")
    check(os.path.exists(os.path.join(remote, ".env.example")), ".env.example 照常同步")
    write_file(os.path.join(remote, ".env"), b"REMOTE=1\n")
    resp = client.reconcile_workspace(local, "m1", remote)
    equal(file_bytes(os.path.join(local, ".env")), b"TOKEN=secret\n", "远端的 .env 也不拉回来覆盖本地")

    # 8) 远端删了一个目录：本地只删扫描到的同步文件，目录里没同步的内容（构建产物、.env）留着
    local, remote = fresh_pair(scratch, "rmdir")
    write_file(os.path.join(local, "pkg", "a.swift"), b"a")
    check(client.reconcile_workspace(local, "m1", remote).get("ok"), "建立基线")
    write_file(os.path.join(local, "pkg", "build", "out.o"), b"obj")
    write_file(os.path.join(local, "pkg", ".env"), b"S=1")
    shutil.rmtree(os.path.join(remote, "pkg"))
    write_file(os.path.join(remote, "keep.txt"), b"k")
    resp = client.reconcile_workspace(local, "m1", remote)
    check(resp.get("ok"), "远端删目录这一轮同步成功（%s）" % resp.get("message"))
    check(not os.path.exists(os.path.join(local, "pkg", "a.swift")), "同步过的文件跟着删了")
    check(os.path.exists(os.path.join(local, "pkg", "build", "out.o")) and
          os.path.exists(os.path.join(local, "pkg", ".env")), "目录里没同步的内容没被连带删掉")

    # 9) 远端是目录、本地同名是指向外面的符号链接：不能经链接写到工作区外面
    local, remote = fresh_pair(scratch, "symlink-escape")
    outside = os.path.join(scratch, "symlink-escape", "outside")
    os.makedirs(outside)
    os.symlink(outside, os.path.join(local, "internal"))
    check(client.reconcile_workspace(local, "m1", remote).get("ok"), "建立基线（链接本身同步过去）")
    os.unlink(os.path.join(remote, "internal"))
    write_file(os.path.join(remote, "internal", "secret.txt"), b"from-remote")
    client.reconcile_workspace(local, "m1", remote, prefer="remote")
    check(not os.path.exists(os.path.join(outside, "secret.txt")), "拉取不会穿过本地符号链接写到工作区外")

    # 10) offload / shard-test 的前置同步：有冲突就停下，命令不跑、两边不动
    local, remote = fresh_pair(scratch, "offload")
    write_file(os.path.join(local, "m.swift"), b"base")
    check(client.reconcile_workspace(local, "m1", remote).get("ok"), "建立基线")
    write_file(os.path.join(local, "m.swift"), b"local!", mtime=1_900_000_000_000_000_000)
    write_file(os.path.join(remote, "m.swift"), b"remote!!", mtime=1_900_000_001_000_000_000)
    real_discover, real_resolve = client.discover_compute_mac, client.resolve_registered_workspace
    client.discover_compute_mac = lambda preferred=None, require_rdma=False: {
        "id": "m1", "name": "dock", "connected": True}
    client.resolve_registered_workspace = lambda path: (None, local, remote)
    try:
        args = client.build_parser().parse_args(["offload", "--no-cas", "--", "make", "build"])
        fake.runs = []
        resp = client.do_offload(args)
        equal(resp.get("code"), "sync_conflict", "offload 前置同步遇到冲突就停下")
        equal(fake.runs, [], "有冲突时命令没有交给远端")
        equal(file_bytes(os.path.join(remote, "m.swift")), b"remote!!", "冲突时远端改动没被覆盖")
        equal(file_bytes(os.path.join(local, "m.swift")), b"local!", "冲突时本地改动没被覆盖")

        write_file(os.path.join(remote, "m.swift"), b"local!", mtime=1_900_000_000_000_000_000)
        fake.run_exit = 2
        resp = client.do_offload(args)
        fake.run_exit = 0
        check(not resp.get("ok") and client.exit_code_for(resp) != 0, "远端命令失败时 offload 退出码非 0")
        equal(len(fake.runs), 1, "远端失败后不在本机重跑")

        # --pull 的路径必须在工作区里：. / .. / 绝对路径都拒绝，本地一个字节都不动
        write_file(os.path.join(local, "keep.me"), b"keep")
        sibling = os.path.join(scratch, "offload", "sibling")
        write_file(os.path.join(sibling, "x"), b"x")
        for bad in (".", "", "../sibling", "/etc", "sub/../.."):
            resp = client.pull_remote_artifact("m1", remote, local, bad)
            equal(resp.get("code"), "invalid_request", "--pull %r 被拒绝" % bad)
        check(os.path.exists(os.path.join(local, "keep.me")) and os.path.exists(os.path.join(sibling, "x")),
              "--pull 非法路径没删掉任何本地文件")
        write_file(os.path.join(remote, "out", "App.app", "bin"), b"new")
        write_file(os.path.join(local, "out", "App.app", "bin"), b"old")
        resp = client.pull_remote_artifact("m1", remote, local, "out/App.app")
        check(resp.get("ok") and file_bytes(os.path.join(local, "out", "App.app", "bin")) == b"new",
              "--pull 目录产物换上新版")
    finally:
        client.discover_compute_mac, client.resolve_registered_workspace = real_discover, real_resolve


def exercise_compute_dock_commands(client, root):
    # 拔线（uTerm 不在）时 offload 在本机执行；本机命令失败退出码非 0
    proj_dir = os.path.join(root, "offline-proj")
    os.makedirs(proj_dir, exist_ok=True)
    env = dict(os.environ)
    env["UTERM_STATE_DIR"] = os.path.join(root, "state")
    env["UTERM_CONTROL_SOCKET"] = os.path.join(root, "unplugged-nonexistent.sock")
    env["UTERM_NO_AUTOLAUNCH"] = "1"
    proc = REAL_POPEN(
        [sys.executable, CLIENT, "offload", "--dir", proj_dir, "--no-cas", "--", "echo", "fallback-ok"],
        env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    )
    out_b, _err = proc.communicate(timeout=15)
    parsed = json.loads(out_b.decode("utf-8"))
    equal(proc.returncode, 0, "拔线离线时 offload 返回退出码 0")
    equal((parsed.get("offload") or {}).get("mode"), "local", "拔线离线时 offload 退回 local 模式")
    equal(((parsed.get("result") or {}).get("output") or "").strip(), "fallback-ok", "本机执行输出一致")
    proc = REAL_POPEN(
        [sys.executable, CLIENT, "offload", "--dir", proj_dir, "--no-cas", "--", "sh", "-c", "exit 3"],
        env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    )
    proc.communicate(timeout=15)
    check(proc.returncode != 0, "本机执行失败时 offload 退出码非 0")
    proc = REAL_POPEN(
        [sys.executable, CLIENT, "offload", "--require-remote", "--dir", proj_dir, "--", "echo", "no"],
        env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    )
    out_b, _err = proc.communicate(timeout=15)
    check(proc.returncode != 0 and b"\"no\\n\"" not in out_b, "--require-remote 时离线直接报错、不在本机执行")


def make_rules_home(root, name, tools=("claude", "antigravity")):
    home = os.path.join(root, name)
    skill_source = os.path.join(root, name + "-skill-src")
    os.makedirs(skill_source, exist_ok=True)
    layout = {"claude": (".claude", ".claude/skills"), "antigravity": (".gemini/antigravity", ".gemini/config/skills"),
              "codex": (".codex", ".codex/skills")}
    for tool in tools:
        config_rel, skills_rel = layout[tool]
        os.makedirs(os.path.join(home, config_rel), exist_ok=True)
        os.makedirs(os.path.join(home, skills_rel), exist_ok=True)
        os.symlink(skill_source, os.path.join(home, skills_rel, "uterm"))
    return home


def exercise_compute_dock_rules(client, root):
    live = [{"id": "m2", "name": "dock", "role": "host", "connected": True, "rdmaActive": True, "rdmaLinkGbps": 80}]
    fake_home = make_rules_home(root, "rdma-rules-home")
    os.makedirs(os.path.join(fake_home, ".codex"))        # 在用 codex 但没装 uTerm 技能
    claude_md = os.path.join(fake_home, ".claude", "CLAUDE.md")
    gemini_md = os.path.join(fake_home, ".gemini", "GEMINI.md")
    codex_md = os.path.join(fake_home, ".codex", "AGENTS.md")
    write_file(claude_md, b"# My Custom Rules\r\nKeep commits atomic.\r\n")

    equal(client.auto_reconcile_rdma_agent_rules(
        [{"id": "m1", "name": "mini", "role": "host", "connected": True, "rdmaActive": False}],
        home_dir=fake_home), False, "没有 RDMA 不写全局规则")
    equal(client.auto_reconcile_rdma_agent_rules(
        [{"id": "m1", "name": "dock", "role": "host", "connected": False, "rdmaActive": True, "rdmaLinkGbps": 80}],
        home_dir=fake_home), False, "只是两边有 RDMA 端口、没连通过不写")
    check(client.AGENT_RULES_START.encode() not in file_bytes(claude_md), "非 RDMA 时 CLAUDE.md 原封不动")
    check(not os.path.exists(gemini_md), "非 RDMA 时不建 GEMINI.md")

    equal(client.auto_reconcile_rdma_agent_rules(live, home_dir=fake_home), True, "连通雷电 RDMA 时自动维护")
    text = file_bytes(claude_md)
    check(text.startswith(b"# My Custom Rules\r\nKeep commits atomic.\r\n") and client.AGENT_RULES_START.encode() in text,
          "保留用户原有内容（含 CRLF 换行）并追加受管段落")
    check(os.path.isfile(gemini_md), "装了技能的 Antigravity 写 GEMINI.md")
    check(not os.path.exists(codex_md), "没装 uTerm 技能的 Codex 不写")
    mtime = os.stat(claude_md).st_mtime_ns
    client.auto_reconcile_rdma_agent_rules(live, home_dir=fake_home)
    equal(os.stat(claude_md).st_mtime_ns, mtime, "内容没变不重写")

    # 标记残缺（只剩开始标记）：不动，用户内容一个字都不能丢
    orphan = ("# mine\n" + client.AGENT_RULES_START + "\nuser rule B\nuser rule C\n").encode()
    write_file(claude_md, orphan)
    client.auto_reconcile_rdma_agent_rules(live, home_dir=fake_home)
    client.auto_reconcile_rdma_agent_rules(live, home_dir=fake_home)
    equal(file_bytes(claude_md), orphan, "只剩开始标记时不改文件（用户内容不丢）")
    equal(client.upsert_managed_agent_rules("x\n" + client.CONTROLLER_AGENT_RULES_BLOCK * 2), None,
          "受管段落重复时不改")
    # 不是 UTF-8：不动
    latin = b"# r\xe9gles\n"
    write_file(claude_md, latin)
    client.auto_reconcile_rdma_agent_rules(live, home_dir=fake_home)
    equal(file_bytes(claude_md), latin, "不是 UTF-8 的规则文件不改")
    # 符号链接：写到它指向的文件，链接保留
    dotfiles = os.path.join(root, "rules-dotfiles")
    write_file(os.path.join(dotfiles, "CLAUDE.md"), b"# from dotfiles\n")
    os.unlink(claude_md)
    os.symlink(os.path.join(dotfiles, "CLAUDE.md"), claude_md)
    client.auto_reconcile_rdma_agent_rules(live, home_dir=fake_home)
    check(os.path.islink(claude_md), "规则文件是符号链接时链接保留")
    check(client.AGENT_RULES_START.encode() in file_bytes(os.path.join(dotfiles, "CLAUDE.md")),
          "受管段落写进链接指向的文件")
    # 工具目录不在：不凭空建
    bare_home = os.path.join(root, "rules-bare-home")
    os.makedirs(bare_home)
    client.auto_reconcile_rdma_agent_rules(live, home_dir=bare_home)
    equal(os.listdir(bare_home), [], "没装任何工具时一个目录都不建")

    rules_env = dict(os.environ)
    rules_env["UTERM_AGENT_RULES_HOME"] = fake_home
    p_dis = REAL_POPEN(
        [sys.executable, CLIENT, "workspace", "agent-rules", "--disable", "--format", "json"],
        env=rules_env, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    )
    dis_out, _err = p_dis.communicate(timeout=15)
    dis_json = json.loads(dis_out.decode("utf-8"))
    equal(p_dis.returncode, 0, "workspace agent-rules --disable 退出码 0")
    equal((dis_json.get("agentRules") or {}).get("optedOut"), True, "--disable 写入退订哨兵")
    equal(file_bytes(os.path.join(dotfiles, "CLAUDE.md")), b"# from dotfiles\n", "--disable 干净摘除受管段落")
    check(os.path.islink(claude_md), "--disable 也保留符号链接")
    check(not os.path.exists(gemini_md), "--disable 清掉只剩受管段落的 GEMINI.md")
    equal(client.auto_reconcile_rdma_agent_rules(live, home_dir=fake_home), False, "退订后不再自动写入")

    p_en = REAL_POPEN(
        [sys.executable, CLIENT, "workspace", "agent-rules", "--enable", "--format", "json"],
        env=rules_env, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    )
    en_out, _err = p_en.communicate(timeout=15)
    en_json = json.loads(en_out.decode("utf-8"))
    equal(p_en.returncode, 0, "workspace agent-rules --enable 退出码 0")
    equal((en_json.get("agentRules") or {}).get("optedOut"), False, "--enable 移除退订哨兵")
    check(os.path.isfile(gemini_md), "--enable 立即恢复受管规则")

    # 发到另一台 Mac 的脚本：和本机同一套函数，能独立跑（不依赖 utermctl 的其它部分）
    remote_home = make_rules_home(root, "rules-remote-home", tools=("claude",))
    script = client.mothership_agent_rules_script()
    proc = subprocess.run([sys.executable, "-I", "-c", script], env={"HOME": remote_home, "PATH": "/usr/bin:/bin"},
                          capture_output=True, text=True, timeout=15)
    equal(proc.returncode, 0, "母舰规则脚本可独立执行（%s）" % proc.stderr.strip()[-200:])
    remote_md = os.path.join(remote_home, ".claude", "CLAUDE.md")
    check(os.path.isfile(remote_md) and "Mother-Ship" in open(remote_md, encoding="utf-8").read(),
          "母舰规则脚本写入母舰段落")
    write_file(os.path.join(remote_home, ".local", "bin", ".uterm-no-agent-rules"), b"")
    os.unlink(remote_md)
    subprocess.run([sys.executable, "-I", "-c", script], env={"HOME": remote_home, "PATH": "/usr/bin:/bin"},
                   capture_output=True, text=True, timeout=15)
    check(not os.path.exists(remote_md), "母舰上有退订哨兵时不写")
    for block in (client.CONTROLLER_AGENT_RULES_BLOCK, client.MOTHERSHIP_AGENT_RULES_BLOCK):
        check("Mac Studio" not in block and "MacBook" not in block
              and set(re.findall(r"/Users/([^/`\s]+)", block)) <= {"Shared"},
              "受管段落不写死机型与个人路径")
    check("Default for builds & tests" in client.CONTROLLER_AGENT_RULES_BLOCK
          and "do **not** skip offload" in client.CONTROLLER_AGENT_RULES_BLOCK,
          "受管段落明确默认使用 offload 而不因改动小跳过")

    # Python 侧与 Swift 侧 ComputeDockRulesInstaller.controllerBlock 保持逐行一致
    swift_installer = os.path.join(os.path.dirname(CLIENT), "..", "uTerm", "Core", "Skills", "SkillInstaller.swift")
    if os.path.isfile(swift_installer):
        swift_src = open(swift_installer, encoding="utf-8").read()
        m_swift = re.search(r"static let controllerBlock: String = \[(.*?)\]\.joined\(separator: \"\\n\"\)", swift_src, re.S)
        check(m_swift is not None, "能定位 Swift 侧 controllerBlock 定义")
        if m_swift:
            swift_lines = []
            for raw_line in m_swift.group(1).splitlines():
                stripped = raw_line.strip().rstrip(",")
                if not stripped:
                    continue
                if stripped == "startMarker":
                    swift_lines.append(client.AGENT_RULES_START)
                elif stripped == "endMarker":
                    swift_lines.append(client.AGENT_RULES_END)
                elif stripped.startswith('"') and stripped.endswith('"'):
                    swift_lines.append(json.loads(stripped))
            equal("\n".join(swift_lines), client.CONTROLLER_AGENT_RULES_BLOCK,
                  "Python 与 Swift 侧受管规则段落字节级一致")

    # 远端 DEVELOPER_DIR 兜底包装
    equal(client.wrap_remote_developer_dir("go test ./..."), "go test ./...",
          "非 Xcode 命令不包 DEVELOPER_DIR 探针")
    equal(client.wrap_remote_developer_dir("DEVELOPER_DIR=/x xcodebuild -version"),
          "DEVELOPER_DIR=/x xcodebuild -version",
          "已显式指定 DEVELOPER_DIR 时不重复包装")
    wrapped_xc = client.wrap_remote_developer_dir("xcodebuild build")
    check("xcode-select -p" in wrapped_xc and "export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer" in wrapped_xc
          and wrapped_xc.endswith("\nxcodebuild build\n}"),
          "xcodebuild 命令自动包远端 DEVELOPER_DIR 兜底")
    check("xcode-select -p" in client.wrap_remote_developer_dir("make build"),
          "make 命令自动包远端 DEVELOPER_DIR 兜底")

    # Xcode 27 CAS + Prefix Mapping 命令行参数注入
    cas_injected = client.inject_xcodebuild_cas_args(
        "xcodebuild -project uTerm.xcodeproj -scheme uTerm -derivedDataPath build/DerivedData build",
        "/Users/Shared/Workspace/.uterm/cas-cache",
        "/Users/Shared/Workspace/uozi/uTerm",
    )
    check("COMPILATION_CACHE_ENABLE_CACHING=YES" in cas_injected
          and "COMPILATION_CACHE_CAS_PATH=/Users/Shared/Workspace/.uterm/cas-cache" in cas_injected
          and "COMPILER_INDEX_STORE_ENABLE=NO" in cas_injected
          and "INDEX_ENABLE_DATA_STORE=NO" in cas_injected
          and "SWIFT_ENABLE_PREFIX_MAPPING=YES" in cas_injected
          and "SWIFT_OTHER_PREFIX_MAPPINGS=/Users/Shared/Workspace/uozi/uTerm/build/DerivedData=/^dd /Users/Shared/Workspace/uozi/uTerm=/^wt" in cas_injected
          and "CLANG_OTHER_PREFIX_MAPPINGS=/Users/Shared/Workspace/uozi/uTerm/build/DerivedData=/^dd /Users/Shared/Workspace/uozi/uTerm=/^wt" in cas_injected,
          "xcodebuild build 自动注入 CAS / /^dd + /^wt Prefix Mapping / 关索引参数")
    equal(client.inject_xcodebuild_cas_args("xcodebuild -version", "/cas", "/wt"),
          "xcodebuild -version", "xcodebuild -version 不注入构建参数")
    equal(client.inject_xcodebuild_cas_args("xcodebuild -list -project uTerm.xcodeproj", "/cas", "/wt"),
          "xcodebuild -list -project uTerm.xcodeproj", "xcodebuild -list 不注入构建参数")
    equal(client.inject_xcodebuild_cas_args("make build && echo ok", "/cas", "/wt"),
          "make build && echo ok", "复合 shell 命令不改写命令行参数")
    equal(client.inject_xcodebuild_cas_args(
        "xcodebuild -exportArchive -archivePath a.xcarchive -exportPath build -exportOptionsPlist o.plist",
        "/cas", "/wt"),
        "xcodebuild -exportArchive -archivePath a.xcarchive -exportPath build -exportOptionsPlist o.plist",
        "-exportArchive 的 -exportPath build 不误判为 build 动作")
    equal(client.inject_xcodebuild_cas_args("xcodebuild -scheme uTerm build -showBuildSettings", "/cas", "/wt"),
          "xcodebuild -scheme uTerm build -showBuildSettings", "-showBuildSettings 不注入构建参数")
    equal(client.inject_xcodebuild_cas_args("xcodebuild -scheme uTerm build # comment", "/cas", "/wt"),
          "xcodebuild -scheme uTerm build # comment", "含 shell 注释不追加到注释内")
    env_wrapped = client.inject_xcodebuild_cas_args(
        "env DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild -scheme uTerm -derivedDataPath /tmp/dd archive",
        "/cas", "/wt",
    )
    check("COMPILATION_CACHE_ENABLE_CACHING=YES" in env_wrapped
          and "SWIFT_OTHER_PREFIX_MAPPINGS=/private/tmp/dd=/^dd /wt=/^wt" in env_wrapped,
          "env 包装的 xcodebuild archive 照常注入 CAS 并规范化 /tmp 为 /private/tmp")
    default_action = client.inject_xcodebuild_cas_args(
        "xcrun xcodebuild -project uTerm.xcodeproj -scheme uTerm", "/cas", "/wt")
    check("COMPILATION_CACHE_ENABLE_CACHING=YES" in default_action,
          "xcrun 包装与省略默认 build 动作的 xcodebuild 同样注入 CAS")
    spaced = client.xcode_cas_build_args("/cas", "/Users/Jane Doe/repo", "/Users/Jane Doe/dd")
    check("SWIFT_OTHER_PREFIX_MAPPINGS=/Users/Jane\\ Doe/dd=/^dd /Users/Jane\\ Doe/repo=/^wt" in spaced,
          "含空格路径在 StringList 映射中做反斜杠转义")
    keep_override = client.inject_xcodebuild_cas_args(
        "xcodebuild -scheme uTerm build COMPILER_INDEX_STORE_ENABLE=YES COMPILATION_CACHE_CAS_PATH=/custom",
        "/cas", "/wt",
    )
    equal(keep_override.count("COMPILER_INDEX_STORE_ENABLE="), 1, "已显式指定的键不重复注入")
    equal(keep_override.count("COMPILATION_CACHE_CAS_PATH="), 1, "已显式指定的 CAS 路径不被覆盖")
    cas_exports = client.cas_env_exports("/Users/Shared/Workspace/.uterm/cas-cache")
    equal(cas_exports.get("UTERM_CAS_PATH"), "/Users/Shared/Workspace/.uterm/cas-cache",
          "cas_env_exports 导出 UTERM_CAS_PATH 供 Makefile 复用")
    equal(cas_exports.get("COMPILATION_CACHE_CAS_PATH"), "/Users/Shared/Workspace/.uterm/cas-cache",
          "cas_env_exports 使用正确的 COMPILATION_CACHE_CAS_PATH 键名")

    # 软链路径（如 /tmp → /private/tmp）也能命中已登记工作区
    state_dir = os.path.join(root, "reg-state")
    os.makedirs(state_dir, exist_ok=True)
    real_ws = os.path.join(root, "real-ws")
    sub_ws = os.path.join(real_ws, "pkg")
    os.makedirs(sub_ws, exist_ok=True)
    link_ws = os.path.join(root, "link-ws")
    os.symlink(real_ws, link_ws)
    client.save_json_atomic(os.path.join(state_dir, "workspaces.json"), {"workspaces": [
        {"localPath": os.path.realpath(real_ws), "canonicalPath": "/Users/Shared/Workspace/review/demo",
         "canonicalRoot": "/Users/Shared/Workspace", "macID": "mac-studio", "macName": "Dock", "exclude": []},
    ]})
    orig_state_dir = client.uterm_state_dir
    orig_send = client.send_request
    try:
        client.uterm_state_dir = lambda: state_dir
        entry, resolved_local, resolved_remote = client.resolve_registered_workspace(link_ws)
        check(entry is not None and resolved_remote == "/Users/Shared/Workspace/review/demo"
              and resolved_local == os.path.realpath(real_ws),
              "软链路径也能命中已登记工作区")
        entry2, _loc2, resolved_sub = client.resolve_registered_workspace(os.path.join(link_ws, "pkg"))
        check(entry2 is not None and resolved_sub == "/Users/Shared/Workspace/review/demo/pkg",
              "软链路径下的子目录保留相对路径")

        # 冷态未连接、局域网可达打平时，优先选已登记工作区最多的算力 Mac
        cold_macs = [
            {"id": "mac-other", "name": "Other", "role": "host", "connected": False, "onLocalNetwork": True},
            {"id": "mac-studio", "name": "Dock", "role": "host", "connected": False, "onLocalNetwork": True},
        ]
        client.send_request = lambda req: {"ok": True, "mac": {"macs": cold_macs}}
        chosen = client.discover_compute_mac()
        equal((chosen or {}).get("id"), "mac-studio", "冷态同局域网打平时优先已登记算力 Mac")

        rdma_macs = [
            {"id": "mac-other", "name": "Other", "role": "host", "connected": True,
             "rdmaActive": True, "rdmaLinkGbps": 80, "onLocalNetwork": True},
            {"id": "mac-studio", "name": "Dock", "role": "host", "connected": False, "onLocalNetwork": True},
        ]
        client.send_request = lambda req: {"ok": True, "mac": {"macs": rdma_macs}}
        chosen_rdma = client.discover_compute_mac()
        equal((chosen_rdma or {}).get("id"), "mac-other", "有活跃 RDMA 时仍优先 RDMA 主机")

        # 不参与自动选择的 Mac：再优先也不选；-M 指定照旧；登记里钉着它时改走自动选择
        policy_path = os.path.join(state_dir, "compute-macs.json")
        client.save_json_atomic(policy_path, {"autoSelectExclude": [{"id": "MAC-other", "name": "Other"}], "whenOffline": "error"})
        equal((client.discover_compute_mac() or {}).get("id"), "mac-studio", "排除名单里的 Mac 有活跃 RDMA 也不自动选")
        equal((client.discover_compute_mac("mac-other") or {}).get("id"), "mac-other", "-M 指定排除名单里的 Mac 照旧可用")
        ns = argparse.Namespace
        equal(client.wanted_compute_mac(ns(mac=None), {"macID": "mac-other"}), None, "登记钉着排除名单里的 Mac 时不用它")
        equal(client.wanted_compute_mac(ns(mac=None), {"macID": "mac-studio"}), "mac-studio", "登记的其他 Mac 照旧")
        equal(client.wanted_compute_mac(ns(mac="mac-other"), {"macID": "mac-studio"}), "mac-other", "-M 优先于登记")
        client.send_request = lambda req: {"ok": True, "mac": {"macs": rdma_macs[:1]}}
        equal(client.discover_compute_mac(), None, "只剩排除名单里的 Mac 在线时一台也不选")
        ran = os.path.join(root, "ran-locally")
        for extra in ([], ["--require-remote"]):
            resp = client.do_offload(client.build_parser().parse_args(
                ["offload", "--dir", real_ws, "--no-cas"] + extra + ["--", "touch", ran]))
            check(not resp.get("ok") and resp.get("code") == "connect_failed" and not os.path.exists(ran),
                  "whenOffline=error 时没有算力 Mac 直接报错、不在本机执行")
        for broken in ("{", '{"autoSelectExclude": "mac-other"}', '{"autoSelectExclude": [{"name": "Other"}]}', '{"whenOffline": "x"}'):
            with open(policy_path, "w", encoding="utf-8") as handle:
                handle.write(broken)
            try:
                client.discover_compute_mac()
                check(False, "名单读不懂时报错：" + broken)
            except SystemExit:
                check(True, "名单读不懂时报错")
        os.remove(policy_path)
        client.send_request = lambda req: {"ok": True, "mac": {"macs": rdma_macs}}
        equal((client.discover_compute_mac() or {}).get("id"), "mac-other", "没有名单时照旧")

        # workspace init 同步失败时不写入脏登记项
        fail_ws = os.path.join(root, "init-fail-ws")
        os.makedirs(fail_ws, exist_ok=True)
        orig_reconcile = client.reconcile_workspace
        orig_ensure = client.ensure_local_canonical_symlink
        try:
            client.send_request = lambda req: (
                {"ok": True, "mac": {"macs": cold_macs}} if req.get("action") == "macs"
                else {"ok": True, "result": {"exitCode": 0, "output": ""}}
            )
            client.ensure_local_canonical_symlink = lambda _l, _c: (True, None)
            client.reconcile_workspace = lambda *_a, **_kw: {"ok": False, "code": "invalid_request", "message": "boom"}
            init_args = client.build_parser().parse_args([
                "workspace", "init", "--remote-path", "/Users/Shared/Workspace/review/fail-ws", fail_ws,
            ])
            resp_fail = client.do_workspace(init_args, "workspace-init")
            equal(resp_fail.get("code"), "invalid_request", "workspace init 同步失败原样返回错误")
            equal(len(client.load_workspace_registry()), 1, "workspace init 同步失败时不污染 workspaces.json")
        finally:
            client.reconcile_workspace = orig_reconcile
            client.ensure_local_canonical_symlink = orig_ensure

        # Claude Code PreToolUse Hook 自动维护（~/.claude/settings.json）与退订摘除
        hook_home = make_rules_home(root, "claude-hook-home", tools=("claude",))
        settings_json = os.path.join(hook_home, ".claude", "settings.json")
        existing_settings = {
            "theme": "auto",
            "hooks": {
                "PreToolUse": [{"matcher": "Edit", "hooks": [{"type": "command", "command": "echo keep"}]}],
                "Stop": [{"hooks": [{"type": "command", "command": "echo stop"}]}],
            },
        }
        write_file(settings_json, (json.dumps(existing_settings, indent=2) + "\n").encode("utf-8"))
        equal(client.auto_reconcile_rdma_agent_rules(
            [{"id": "m1", "name": "mini", "role": "host", "connected": True, "rdmaActive": False}],
            home_dir=hook_home), False, "非 RDMA 不写 Claude PreToolUse Hook")
        check("claude-hook" not in open(settings_json, encoding="utf-8").read(), "非 RDMA 时 settings.json 原封不动")

        equal(client.auto_reconcile_rdma_agent_rules(live, home_dir=hook_home), True, "RDMA 激活写入 Claude Hook")
        loaded = json.loads(open(settings_json, encoding="utf-8").read())
        equal(loaded.get("theme"), "auto", "写入 Hook 保留用户原有设置")
        equal(len((loaded.get("hooks") or {}).get("Stop") or []), 1, "写入 Hook 保留用户其它事件 Hook")
        pre_hooks = (loaded.get("hooks") or {}).get("PreToolUse") or []
        equal(len(pre_hooks), 2, "写入 Hook 保留用户原有 PreToolUse 并追加受管项")
        check(any("utermctl workspace claude-hook" in json.dumps(x) for x in pre_hooks), "受管 Hook 命令正确")
        s_mtime = os.stat(settings_json).st_mtime_ns
        client.auto_reconcile_rdma_agent_rules(live, home_dir=hook_home)
        equal(os.stat(settings_json).st_mtime_ns, s_mtime, "Hook 已存在且一致时不重写 settings.json")

        st = client.apply_local_agent_rules(hook_home, enable=False)
        claude_st = [t for t in st["targets"] if t["tool"] == "claude"][0]
        equal(claude_st.get("claudeHookActive"), False, "--disable 后 claudeHookActive 为 False")
        loaded_after = json.loads(open(settings_json, encoding="utf-8").read())
        equal(len((loaded_after.get("hooks") or {}).get("PreToolUse") or []), 1, "--disable 精确摘除受管 Hook，保留用户 Hook")
        equal(loaded_after.get("theme"), "auto", "--disable 保留用户设置")

        # 损坏的 settings.json 不改动
        bad_json = b"{ not valid json\n"
        write_file(settings_json, bad_json)
        client.apply_local_agent_rules(hook_home, enable=True)
        equal(file_bytes(settings_json), bad_json, "损坏的 settings.json 一个字节都不改")

        # 母舰不写卸载 Hook
        mothership_home = make_rules_home(root, "mothership-no-hook", tools=("claude",))
        m_script = client.mothership_agent_rules_script()
        subprocess.run([sys.executable, "-I", "-c", m_script], env={"HOME": mothership_home, "PATH": "/usr/bin:/bin"},
                       capture_output=True, text=True, timeout=15)
        check(not os.path.exists(os.path.join(mothership_home, ".claude", "settings.json")),
              "母舰端绝不写入 Claude 卸载 Hook")

        # claude-hook 决策矩阵：单条透明包装 / 复合拦截提醒 / 白名单与离线放行
        fake_mac = {"id": "mac-studio", "name": "Studio", "role": "host", "connected": True, "rdmaActive": True}
        ev = lambda cmd, cwd=real_ws, mac=fake_mac, hd=hook_home: client.evaluate_claude_pretool_hook(
            {"tool_name": "Bash", "cwd": cwd, "tool_input": {"command": cmd, "description": "run"}},
            home_dir=hd, discover_mac_fn=(lambda _p: mac),
        )
        # 解除前面 hook_home 的退订（上一轮 apply_local_agent_rules(enable=True) 已删除退订哨兵）
        d_go = ev("go test ./...")
        check(d_go is not None and d_go["hookSpecificOutput"]["permissionDecision"] == "allow"
              and d_go["hookSpecificOutput"]["updatedInput"]["command"].startswith("~/.local/bin/utermctl offload --dir ")
              and d_go["hookSpecificOutput"]["updatedInput"]["command"].endswith(" -- go test ./...")
              and d_go["hookSpecificOutput"]["updatedInput"].get("description") == "run",
              "单条 go test 静默包装为 utermctl offload 并保留原 tool_input 字段")

        d_sub = ev("cd pkg && swift test")
        check(d_sub is not None and d_sub["hookSpecificOutput"]["permissionDecision"] == "allow"
              and "-c 'cd pkg && swift test'" in d_sub["hookSpecificOutput"]["updatedInput"]["command"],
              "子目录 cd pkg && swift test 同步仓库根并进子目录执行")

        d_xc = ev("xcodebuild -project App.xcodeproj -scheme App -configuration Debug build")
        check(d_xc is not None and d_xc["hookSpecificOutput"]["permissionDecision"] == "allow",
              "单条 xcodebuild build 静默卸载")

        d_pipe = ev("go test ./... | tail -n 20")
        check(d_pipe is not None and d_pipe["hookSpecificOutput"]["permissionDecision"] == "deny"
              and "LOCAL_BUILD=1" in d_pipe["hookSpecificOutput"]["permissionDecisionReason"],
              "带管道的复合编译命令返回 deny 并给出 offload 与 LOCAL_BUILD=1 指引")

        d_redir = ev("xcodebuild build -scheme App > /private/tmp/build.log 2>&1")
        check(d_redir is not None and d_redir["hookSpecificOutput"]["permissionDecision"] == "deny",
              "重定向到 /private/tmp 的命令不盲目包装，返回 deny 指引")

        equal(ev("utermctl offload -- go test ./..."), None, "已走 utermctl offload 直接放行")
        equal(ev("LOCAL_BUILD=1 go test ./..."), None, "带 LOCAL_BUILD=1 直接放行")
        equal(ev("xcodebuild -project App.xcodeproj -scheme App -destination 'platform=iOS Simulator,name=iPhone' test"),
              None, "iOS Simulator 命中本机白名单直接放行")
        equal(ev("xcodebuild -project App.xcodeproj -scheme App -sdk iphoneos build"),
              None, "iphoneos 真机命中本机白名单直接放行")
        equal(ev("xcodebuild -version"), None, "xcodebuild -version 只读查询直接放行")
        equal(ev("git status --short"), None, "普通非编译命令直接放行")
        equal(ev("python3 - <<'EOF'\nprint('xcodebuild build')\nEOF"), None, "python heredoc 编辑脚本不误拦")
        equal(ev("go test ./...", mac=None), None, "拔线离线无在线算力 Mac 时直接放行")
        equal(ev("go test ./...", cwd="/tmp"), None, "未登记的非 ~/Workspace 目录直接放行")
    finally:
        client.uterm_state_dir = orig_state_dir
        client.send_request = orig_send


if __name__ == "__main__":
    sys.exit(main())
