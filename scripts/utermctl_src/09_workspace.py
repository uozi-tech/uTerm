# ---------------------------------------------------------------------------
# 雷电跨机算力底座：workspace（三向增量镜像 + Agent Worktree）/ offload / shard-test
#
# 同步的数据安全底线（改这一段之前先读）：
# - 基线只记「这一轮确实两边一致」的条目：传过去的记传输那一刻的快照，没动成的沿用旧基线。
#   不能在同步结束后重扫本地当基线 —— 同步途中保存的改动会被当成「已同步」，下一轮被远端的旧版盖掉，
#   途中新建的文件下一轮被删。
# - 任何一边的清单不完整（截断、有目录读不了）就整轮停下，不删、不覆盖。
# - 覆盖或删除「上次同步之后改过」的文件之前，先备份到 `.uterm/conflicts/<时间>/`，备份没落盘就停。
# - 动本地文件前再核一次它还是扫描时的样子，变了就跳过这一条（下一轮再对账）。
# - 删目录只删空目录，目录里没同步的内容（构建产物、嵌套仓库、.env）不跟着删。
# - 一次删一大批、或者一边整个空了，默认拒绝（`--allow-mass-delete` 放行）。
# - `.git`（不论是目录还是 worktree 的 `.git` 文件）、`.env*`（`.env.example` 除外）、常见私钥两边都不同步。
# ---------------------------------------------------------------------------

WORKSPACE_SKIP_DIRS = frozenset({
    ".git", ".svn", ".hg", "node_modules", ".build", "build", "DerivedData", "Index.noindex",
    "Pods", "__pycache__", ".venv", "venv", ".gradle", ".next", "dist", "target", ".cache",
    ".uterm", ".uterm-sync",
})
# 名字就说明是密钥 / 凭据的文件：两边都不同步（母舰的 /Users/Shared 对那台 Mac 上的其他账号可读）。
WORKSPACE_SECRET_NAMES = frozenset({
    "id_rsa", "id_dsa", "id_ecdsa", "id_ed25519", "id_ecdsa_sk", "id_ed25519_sk",
})
WORKSPACE_SECRET_GLOBS = ("*.p12", "*.pfx", "*.p8", "*.key")
WORKSPACE_ENV_KEEP = frozenset({".env.example"})
WORKSPACE_DEFAULT_CANONICAL_ROOT = "/Users/Shared/Workspace"
# 一次删掉超过这么多个文件、且超过基线文件数的这个比例，就要 `--allow-mass-delete`。
WORKSPACE_MASS_DELETE_MIN = 20
WORKSPACE_MASS_DELETE_RATIO = 0.3

UTB1_MAGIC = b"UTB1"
UTB1_OP_WRITE = 1
UTB1_OP_MKDIR = 2
UTB1_OP_REMOVE = 3
UTB1_OP_SYMLINK = 4
UTB1_OP_RMDIR = 5          # 只删空目录；非空就留着
BATCH_SMALL_FILE_LIMIT = 1024 * 1024      # >= 1 MiB 单文件单独走 mac-put（雷电直连时走 RDMA）
BATCH_STREAM_MAX_BYTES = 1800 * 1024      # 单次 batchApply 未压缩流上限（LZFSE 压后远小于 4 MiB）


def build_compute_dock_parser(sub, shared):
    ws = sub.add_parser("workspace", parents=[shared],
                        help=_("双机工作区热镜像、路径规范化与 Agent Worktree 沙箱池"))
    ws_sub = ws.add_subparsers(dest="workspace_action", required=True)

    p = ws_sub.add_parser("init", parents=[shared],
                          help=_("登记工作区：对齐两台 Mac 上的路径并做第一次同步"))
    p.add_argument("local", nargs="?", default=".", help=_("本地工作区目录（默认当前目录）"))
    p.add_argument("--mac", "-M", help=_("算力 Mac（缺省自动挑雷电 RDMA 在线的那台）"))
    p.add_argument("--canonical-root", default=WORKSPACE_DEFAULT_CANONICAL_ROOT,
                   help=_("两台 Mac 共用的规范根目录"))
    p.add_argument("--remote-path",
                   help=_("那台 Mac 上的绝对路径；工作区不在 ~/Workspace 下时必须给"))
    p.add_argument("--exclude", action="append", default=[], help=_("额外排除的通配符，可重复"))

    p = ws_sub.add_parser("sync", parents=[shared],
                          help=_("三向增量同步（两边都改过的文件按 --prefer 保留一边，另一边先备份）"))
    p.add_argument("local", nargs="?", default=".", help=_("本地工作区目录（默认当前目录）"))
    p.add_argument("--mac", "-M", help=_("算力 Mac"))
    p.add_argument("--direction", choices=("auto", "up", "down"), default="auto",
                   help=_("同步方向（默认 auto 三向对账）"))
    p.add_argument("--prefer", choices=("local", "remote"), default="local",
                   help=_("两边都改过时保留哪一边（另一边先备份到 .uterm/conflicts/）"))
    p.add_argument("--exclude", action="append", default=[], help=_("额外排除的通配符，可重复"))
    p.add_argument("--dry-run", action="store_true", help=_("只预览变更与冲突，不落盘"))
    p.add_argument("--allow-mass-delete", action="store_true",
                   help=_("允许一次删掉一大批文件（默认拒绝，防止一边被清空时连累另一边）"))
    p.add_argument("--watch", action="store_true", help=_("常驻监听本地变更并同步，拔线时自动等待"))
    p.add_argument("--interval", type=float, default=0.2, help=_("--watch 轮询间隔秒数（默认 0.2）"))

    p = ws_sub.add_parser("status", parents=[shared],
                          help=_("查看工作区对应的算力 Mac、雷电 RDMA 速率与待同步的变更"))
    p.add_argument("local", nargs="?", default=".", help=_("本地工作区目录（默认当前目录）"))
    p.add_argument("--mac", "-M", help=_("算力 Mac"))

    p = ws_sub.add_parser("spawn-agent", parents=[shared],
                          help=_("在算力 Mac 上开一个独立的 Git Worktree 给 Agent 用"))
    p.add_argument("--repo", default=".", help=_("本地 Git 仓库路径（默认当前目录）"))
    p.add_argument("--mac", "-M", help=_("算力 Mac"))
    p.add_argument("--branch", "-b", required=True, help=_("要创建或切换到的分支名"))
    p.add_argument("--command", "-c", help=_("建好 Worktree 后在里面执行的命令"))

    p = ws_sub.add_parser("agent-rules", parents=[shared],
                          help=_("查看、启用或停用对 CLAUDE.md / GEMINI.md / AGENTS.md 的自动维护"))
    mode = p.add_mutually_exclusive_group()
    mode.add_argument("--status", action="store_const", dest="rules_mode", const="status",
                      help=_("查看各工具全局规则文件的受管状态（默认）"))
    mode.add_argument("--enable", action="store_const", dest="rules_mode", const="enable",
                      help=_("解除退订并立即写入或更新受管段落"))
    mode.add_argument("--disable", action="store_const", dest="rules_mode", const="disable",
                      help=_("摘除受管段落并记下退订（之后检测到 RDMA 也不再自动写入）"))
    p.set_defaults(rules_mode="status")

    ws_sub.add_parser("claude-hook", parents=[shared],
                      help=_("Claude Code PreToolUse Hook：在线时自动将编译与测试卸载到算力 Mac"))

    p = sub.add_parser("offload", parents=[shared],
                       help=_("雷电在位感知的算力卸载（在线走远端 Mac + 共享 CAS 缓存，拔线自动本机执行）"))
    p.add_argument("--mac", "-M", help=_("算力 Mac（缺省优先选雷电 RDMA 在线的那台）"))
    p.add_argument("--dir", default=".", help=_("项目工作目录（默认当前目录）"))
    p.add_argument("--pull", action="append", default=[],
                   help=_("命令成功后拉回本机的相对路径（文件或目录），可重复"))
    p.add_argument("--no-sync", action="store_true", help=_("跳过执行前的增量同步"))
    p.add_argument("--no-cas", dest="cas", action="store_false", default=True,
                   help=_("不注入共享编译缓存的环境变量"))
    p.add_argument("--require-rdma", action="store_true",
                   help=_("只有雷电 RDMA 连通时才卸载，否则在本机执行"))
    p.add_argument("--require-remote", action="store_true",
                   help=_("没有在线的算力 Mac 时直接报错，不在本机执行"))
    p.add_argument("--timeout", type=int, default=300, help=_("远端静默超时（秒），默认 300"))
    p.add_argument("--max-duration", type=int, default=7200, help=_("远端总时长上限（秒），默认 7200"))
    p.add_argument("--command", "-c", help=_("要执行的整串 shell 命令"))
    p.add_argument("argv", nargs="*", help=_("-- 之后的命令与参数"))

    p = sub.add_parser("shard-test", parents=[shared],
                       help=_("双机按历史耗时权重并联分片运行 XCTest 测试套件"))
    p.add_argument("--mac", "-M", help=_("算力 Mac（离线时整套在本机运行）"))
    p.add_argument("--dir", default=".", help=_("工程根目录（默认当前目录）"))
    p.add_argument("--project", help=_(".xcodeproj 路径（缺省自动探测当前目录）"))
    p.add_argument("--scheme", default="uTerm", help=_("Xcode Scheme 名（默认 uTerm）"))
    p.add_argument("--configuration", help=_("xcodebuild 的 -configuration（缺省用 Scheme 的设置）"))
    p.add_argument("--target", "--test-target", dest="target", default="uTermTests",
                   help=_("测试 Target 名与目录（默认 uTermTests）"))
    p.add_argument("--destination", default="platform=macOS,arch=arm64", help=_("xcodebuild 的 -destination"))
    p.add_argument("--remote-ratio", type=float, default=0.65,
                   help=_("分给远端的测试耗时比例（0..1，默认 0.65）"))
    p.add_argument("--only", action="append", default=[],
                   help=_("只跑这些测试类（如 RemoteMacDesktopTests），可重复"))
    p.add_argument("--no-cas", dest="cas", action="store_false", default=True,
                   help=_("不注入共享编译缓存的环境变量"))
    p.add_argument("--dry-run", action="store_true", help=_("只打印分片计划，不执行测试"))


def uterm_state_dir():
    root = os.environ.get("UTERM_STATE_DIR") or os.path.expanduser("~/.uterm")
    os.makedirs(root, exist_ok=True)
    return root


def load_json_file(path, default):
    try:
        with open(path, "r", encoding="utf-8") as handle:
            return json.load(handle)
    except (OSError, ValueError):
        return default


def save_json_atomic(path, obj):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = "%s.tmp-%d" % (path, os.getpid())
    with open(tmp, "w", encoding="utf-8") as handle:
        json.dump(obj, handle, ensure_ascii=False, indent=2, sort_keys=True)
        handle.flush()
        os.fsync(handle.fileno())
    os.replace(tmp, path)


def canonical_workspace_path(local_dir, canonical_root=WORKSPACE_DEFAULT_CANONICAL_ROOT):
    """把 `/Users/alice/Workspace/foo/bar` 或 `/Users/Alice/Workspace/foo/bar` 统一映射为
    `<规范根>/foo/bar`，消除两台 Mac 用户名不同导致的编译缓存失配。

    不在 `~/Workspace` 下、也不在规范根下的目录映射不出来，回 None：只拿目录名去拼会让两个同名仓库
    撞进同一个远端目录、互相覆盖。这种目录要 `workspace init --remote-path` 显式登记。"""
    abs_local = os.path.abspath(os.path.expanduser(local_dir))
    norm_root = canonical_root.rstrip("/")
    if abs_local == norm_root or abs_local.startswith(norm_root + "/"):
        return abs_local
    real_local = os.path.realpath(abs_local)
    m = re.match(r"^/Users/[^/]+/Workspace(?:/(.*))?$", real_local)
    if m and m.group(1):
        return norm_root + "/" + m.group(1).rstrip("/")
    return None


def workspace_registry_path():
    return os.path.join(uterm_state_dir(), "workspaces.json")


def load_workspace_registry():
    reg = load_json_file(workspace_registry_path(), {"workspaces": []})
    entries = reg.get("workspaces") if isinstance(reg, dict) else None
    return [e for e in (entries or []) if isinstance(e, dict) and e.get("localPath") and e.get("canonicalPath")]


def resolve_registered_workspace(local_dir):
    """(登记项, 本地绝对路径, 远端路径)。登记过的用登记的路径；没登记的按 ~/Workspace 自动映射，
    映射不出来时远端路径是 None（调用方用 `require_remote_path` 报错）。"""
    abs_local = os.path.realpath(os.path.expanduser(local_dir))
    best = None
    best_root = None
    for entry in load_workspace_registry():
        root = os.path.realpath(os.path.expanduser(entry["localPath"]))
        if abs_local == root or abs_local.startswith(root.rstrip("/") + "/"):
            if best is None or len(root) > len(best_root):
                best = entry
                best_root = root
    if best:
        rel = os.path.relpath(abs_local, best_root)
        rel = "" if rel == "." else rel.replace(os.sep, "/")
        remote = best["canonicalPath"].rstrip("/") + ("/" + rel if rel else "")
        return best, abs_local, remote
    return None, abs_local, canonical_workspace_path(abs_local)


def require_remote_path(local_dir, remote_dir):
    if not remote_dir:
        fail(_("{path} 不在 ~/Workspace 下，没法自动对应到另一台 Mac 上的路径。先运行 "
               "`utermctl workspace init --remote-path <那台 Mac 上的绝对路径>` 登记一次").format(path=local_dir))
    return remote_dir


_AGENT_RULES_AUTO_DONE = False


def maybe_auto_reconcile_agent_rules(macs):
    """一个进程只做一次（`--watch` 每 0.2 秒探一次母舰，不能每次都去读写规则文件）。"""
    global _AGENT_RULES_AUTO_DONE
    if _AGENT_RULES_AUTO_DONE:
        return
    _AGENT_RULES_AUTO_DONE = True
    try:
        auto_reconcile_rdma_agent_rules(macs)
    except Exception:      # noqa: BLE001 —— 规则文件维护出任何问题都不能挡住正事
        pass


def compute_mac_policy():
    """`<状态目录>/compute-macs.json`：哪些 Mac 不参与自动选择，没有算力 Mac 时怎么办。

    `{"autoSelectExclude": [{"id": "…", "name": "…"}], "whenOffline": "error"}`。没有这个文件就照旧。
    文件在但读不懂时报错，不能当成没有名单：名单里的可能是线上机器，漏掉一次就会把编译跑上去。"""
    path = os.path.join(uterm_state_dir(), "compute-macs.json")
    if not os.path.lexists(path):
        return set(), False
    policy = load_json_file(path, None)
    items = policy.get("autoSelectExclude", []) if isinstance(policy, dict) else None
    ids = [i.get("id") if isinstance(i, dict) else i for i in items] if isinstance(items, list) else [None]
    offline = policy.get("whenOffline", "local") if isinstance(policy, dict) else None
    if not all(isinstance(i, str) and i.strip() for i in ids) or offline not in ("local", "error"):
        fail(_("{path} 读不懂，没有选择算力 Mac。修好它，或用 -M 指定").format(path=path))
    return {i.strip().lower() for i in ids}, offline == "error"


def wanted_compute_mac(args, reg_entry):
    """用户用 -M 指定的那台；没指定时是工作区登记的那台，除非它不参与自动选择。"""
    if args.mac:
        return args.mac
    pinned = (reg_entry or {}).get("macID")
    return pinned if pinned and pinned.lower() not in compute_mac_policy()[0] else None


def registered_compute_mac_counts():
    counts = {}
    for entry in load_workspace_registry():
        mid = entry.get("macID")
        if mid:
            counts[mid] = counts.get(mid, 0) + 1
    return counts


def discover_compute_mac(preferred=None, require_rdma=False):
    """非破坏性探测可用的算力 Mac；uTerm 未启动或已拔线离线时静默返回 None。"""
    try:
        resp = send_request(new_request("macs"))
    except SystemExit:
        return None
    except OSError:
        return None
    if not resp.get("ok"):
        return None
    macs = [m for m in ((resp.get("mac") or {}).get("macs") or [])
            if (m.get("role") or "host") == "host"]
    if not macs:
        return None
    maybe_auto_reconcile_agent_rules(macs)

    chosen = None
    if preferred:
        needle = preferred.strip()
        exact = [m for m in macs if m.get("id") == needle or m.get("name") == needle]
        ci = [m for m in macs if (m.get("id") or "").lower() == needle.lower()
              or (m.get("name") or "").lower() == needle.lower()]
        pref = [m for m in macs if (m.get("id") or "").lower().startswith(needle.lower())
                or (m.get("name") or "").lower().startswith(needle.lower())]
        candidates = exact or ci or (pref if len(pref) == 1 else [])
        chosen = candidates[0] if candidates else None
    else:
        excluded = compute_mac_policy()[0]
        online = [m for m in macs if (m.get("rdmaActive") or m.get("connected") or m.get("onLocalNetwork"))
                  and (m.get("id") or "").lower() not in excluded]
        if online:
            reg_counts = registered_compute_mac_counts()
            online.sort(key=lambda m: (
                bool(m.get("rdmaActive")),
                int(m.get("rdmaLinkGbps") or 0),
                bool(m.get("connected")),
                bool(m.get("onLocalNetwork")),
                reg_counts.get(m.get("id"), 0),
            ), reverse=True)
            chosen = online[0]

    if chosen is None:
        return None
    reachable = bool(chosen.get("rdmaActive") or chosen.get("connected")
                     or chosen.get("onLocalNetwork") or chosen.get("onRelay"))
    if not reachable:
        return None
    if require_rdma and not chosen.get("rdmaActive"):
        return None
    return chosen


def iter_utb1_batches(ops, max_bytes=BATCH_STREAM_MAX_BYTES):
    """把批操作打包成 1..N 个 `UTB1` 二进制流（与 Swift `RemoteFileBatchCodec` 严格对齐），
    逐批产出 `(流, 这一批里的下标)`。每项 op 为 `(kind_u8, rel_path, mode_u32, mtime_ns_i64, payload_bytes)`。"""
    cur_records = []
    cur_indices = []
    cur_bytes = 8
    for index, (kind, rel_path, mode, mtime_ns, payload) in enumerate(ops):
        p_bytes = rel_path.encode("utf-8")
        data = payload or b""
        rec = (struct.pack(">BIqH", int(kind), int(mode) & 0o7777, int(mtime_ns), len(p_bytes))
               + p_bytes + struct.pack(">I", len(data)) + data)
        if cur_records and cur_bytes + len(rec) > max_bytes:
            yield UTB1_MAGIC + struct.pack(">I", len(cur_records)) + b"".join(cur_records), cur_indices
            cur_records, cur_indices, cur_bytes = [], [], 8
        cur_records.append(rec)
        cur_indices.append(index)
        cur_bytes += len(rec)
    if cur_records:
        yield UTB1_MAGIC + struct.pack(">I", len(cur_records)) + b"".join(cur_records), cur_indices


def encode_utb1_batches(ops, max_bytes=BATCH_STREAM_MAX_BYTES):
    return [blob for blob, _indices in iter_utb1_batches(ops, max_bytes)]


def workspace_secret_name(name):
    if name == ".env" or (name.startswith(".env.") and name not in WORKSPACE_ENV_KEEP):
        return True
    if name in WORKSPACE_SECRET_NAMES:
        return True
    return any(fnmatch.fnmatchcase(name, pattern) for pattern in WORKSPACE_SECRET_GLOBS)


def workspace_sync_ignored(rel, item):
    """两边的清单（还有基线）都按这一条过滤 —— 必须对称：只滤一边，另一边就会被当成「删了」。"""
    name = rel.rsplit("/", 1)[-1]
    if name == ".git":
        # worktree 里的 `.git` 是一个指向本机路径的文件，镜像过去那边的 git 全坏。
        return True
    if (item or {}).get("k") == "d":
        return False
    return workspace_secret_name(name)


def filter_sync_map(entries):
    if not isinstance(entries, dict):
        return {}
    return {rel: item for rel, item in entries.items()
            if isinstance(item, dict) and not workspace_sync_ignored(rel, item)}


def scan_local_workspace_manifest(root, exclude_patterns=None, unreadable=None):
    """扫描本地工作树，返回 `{rel_path: {"k": "f"|"d"|"l", "s": size, "t": mtime_ns, "m": mode, "l": link}}`。

    读不了的目录记进 `unreadable`（给了的话）：调用方据此整轮停下，不能把读不到的文件当成删了。"""
    entries = {}
    if not os.path.isdir(root):
        return entries

    def is_excluded(rel, name):
        for pat in exclude_patterns or []:
            if fnmatch.fnmatch(rel if "/" in pat else name, pat):
                return True
        return False

    def walk_dir(abs_dir, rel_prefix):
        try:
            names = sorted(os.listdir(abs_dir))
        except OSError:
            if unreadable is not None:
                unreadable.append(rel_prefix or ".")
            return
        for name in names:
            if name.startswith(".uterm-") or name == ".git":
                continue
            rel = name if not rel_prefix else rel_prefix + "/" + name
            if rel == ".claude/worktrees" or is_excluded(rel, name):
                continue
            full = os.path.join(abs_dir, name)
            try:
                st = os.lstat(full)
            except OSError:
                continue
            mode = st.st_mode & 0o7777
            mtime_ns = int(st.st_mtime_ns)
            if stat.S_ISLNK(st.st_mode):
                try:
                    target = os.readlink(full)
                except OSError:
                    if unreadable is not None:
                        unreadable.append(rel)
                    continue
                entries[rel] = {"k": "l", "s": int(st.st_size), "t": mtime_ns, "m": mode, "l": target}
            elif stat.S_ISDIR(st.st_mode):
                if name in WORKSPACE_SKIP_DIRS:
                    continue
                entries[rel] = {"k": "d", "s": 0, "t": mtime_ns, "m": mode}
                walk_dir(full, rel)
            elif stat.S_ISREG(st.st_mode):
                entries[rel] = {"k": "f", "s": int(st.st_size), "t": mtime_ns, "m": mode}

    walk_dir(root, "")
    return entries


def fetch_remote_workspace_manifest(mac_id, remote_root, exclude_patterns=None):
    """拉远端整棵工作区清单，返回 `(清单, 远端目录不存在, 清单可信, 失败响应)`。

    清单被截断、或那边报了读不了的目录，直接回失败（这一轮不同步）。那边没回 `unreadable` 字段
    （不会报告读失败的版本）时「清单可信」为 False：调用方据此不删本地文件。"""
    mac_arg = {"target": mac_id}
    if exclude_patterns:
        mac_arg["exclude"] = list(exclude_patterns)
    with tempfile.TemporaryFile() as tmp:
        req = new_request("mac-tree-manifest", mac=mac_arg, path=remote_root)
        resp = send_with_retry(lambda previous: send_request(req, fd=tmp.fileno()))
        if not resp.get("ok"):
            if resp.get("code") == "file_not_found":
                return {}, True, True, None
            return None, False, False, resp
        tmp.seek(0)
        raw = tmp.read().decode("utf-8", "replace")
    payload = resp.get("mac") or {}
    unreadable = payload.get("unreadable")
    if payload.get("truncated") or unreadable:
        return None, False, False, {
            "id": None, "ok": False, "code": "manifest_incomplete",
            "message": _("那台 Mac 上的清单不完整（被截断或有目录读不了），这一轮不同步，两边都没动。"
                         "可以用 --exclude 排除读不了的目录：{paths}").format(
                             paths=", ".join((unreadable or [])[:10]) or "-"),
            "workspace": {"remotePath": remote_root, "truncated": bool(payload.get("truncated")),
                          "unreadableRemote": unreadable or []},
        }
    if not raw:
        raw = payload.get("text") or ""
    manifest = {}
    for line in raw.splitlines():
        line = line.strip()
        if not line:
            continue
        rec = json.loads(line)
        rel = rec["p"]
        item = {"k": rec["k"], "s": int(rec.get("s") or 0),
                "t": int(rec.get("t") or 0), "m": int(rec.get("m") or 0o644)}
        if rec.get("l") is not None:
            item["l"] = rec["l"]
        if rec.get("h") is not None:
            item["h"] = rec["h"]
        manifest[rel] = item
    return manifest, False, unreadable is not None, None


def entry_same(a, b):
    if a is None or b is None:
        return a is b
    if a.get("k") != b.get("k"):
        return False
    kind = a.get("k")
    if kind == "d":
        return True
    if kind == "l":
        return a.get("l") == b.get("l")
    if int(a.get("s") or 0) != int(b.get("s") or 0):
        return False
    # 允许文件传输后秒级或微秒截断容差（<= 1 ms 视为同一时间戳）
    return abs(int(a.get("t") or 0) - int(b.get("t") or 0)) <= 1_000_000


def compute_three_way_plan(local_map, remote_map, base_map, direction="auto", prefer="local"):
    """纯函数三向对账，返回 `{"push": [...], "pull": [...], "delete_remote": [...], "delete_local": [...], "conflicts": [...]}`。"""
    plan = {"push": [], "pull": [], "delete_remote": [], "delete_local": [], "conflicts": []}
    all_paths = sorted(set(local_map) | set(remote_map) | set(base_map))

    if direction == "up":
        for rel in all_paths:
            loc, rem = local_map.get(rel), remote_map.get(rel)
            if loc is not None and not entry_same(loc, rem):
                plan["push"].append(rel)
            elif loc is None and rem is not None:
                plan["delete_remote"].append(rel)
        return plan

    if direction == "down":
        for rel in all_paths:
            loc, rem = local_map.get(rel), remote_map.get(rel)
            if rem is not None and not entry_same(loc, rem):
                plan["pull"].append(rel)
            elif rem is None and loc is not None:
                plan["delete_local"].append(rel)
        return plan

    for rel in all_paths:
        loc = local_map.get(rel)
        rem = remote_map.get(rel)
        base = base_map.get(rel)
        if entry_same(loc, rem):
            continue
        loc_changed = not entry_same(loc, base)
        rem_changed = not entry_same(rem, base)

        if loc_changed and not rem_changed:
            if loc is None:
                if rem is not None:
                    plan["delete_remote"].append(rel)
            else:
                plan["push"].append(rel)
        elif rem_changed and not loc_changed:
            if rem is None:
                if loc is not None:
                    plan["delete_local"].append(rel)
            else:
                plan["pull"].append(rel)
        else:
            # 两边都改了同一路径（或没有基线且两边内容不同）
            if loc is not None and rem is not None and loc.get("k") == "d" and rem.get("k") == "d":
                continue
            plan["conflicts"].append({"path": rel, "winner": prefer,
                                      "localExists": loc is not None, "remoteExists": rem is not None})
            if prefer == "remote":
                if rem is None:
                    plan["delete_local"].append(rel)
                else:
                    plan["pull"].append(rel)
            else:
                if loc is None:
                    plan["delete_remote"].append(rel)
                else:
                    plan["push"].append(rel)
    return plan


def manifest_cache_path(local_dir, mac_id, remote_root):
    key = hashlib.sha256(("%s|%s|%s" % (local_dir, mac_id, remote_root)).encode("utf-8")).hexdigest()[:16]
    return os.path.join(uterm_state_dir(), "manifests", key + ".json")


def load_workspace_base(path):
    cached = load_json_file(path, {})
    entries = cached.get("entries") if isinstance(cached, dict) else None
    return filter_sync_map(entries if isinstance(entries, dict) else {})


def local_entry_now(full):
    """按扫描时的口径读一个本地条目；不存在回 None。"""
    try:
        st = os.lstat(full)
    except FileNotFoundError:
        return None
    except OSError:
        return {"k": "?"}
    if stat.S_ISLNK(st.st_mode):
        try:
            return {"k": "l", "l": os.readlink(full)}
        except OSError:
            return {"k": "?"}
    if stat.S_ISDIR(st.st_mode):
        return {"k": "d"}
    if stat.S_ISREG(st.st_mode):
        return {"k": "f", "s": int(st.st_size), "t": int(st.st_mtime_ns)}
    return {"k": "?"}


def local_unchanged(full, snapshot):
    """本地这一条还是不是扫描时的样子（动它之前核一次：途中被改过就跳过，下一轮再对账）。"""
    now = local_entry_now(full)
    if snapshot is None:
        return now is None
    if now is None or now.get("k") != snapshot.get("k"):
        return False
    if now["k"] == "d":
        return True
    if now["k"] == "l":
        return now.get("l") == snapshot.get("l")
    return now["s"] == int(snapshot.get("s") or 0) and now["t"] == int(snapshot.get("t") or 0)


def local_path_contained(local_dir, rel):
    """`rel` 是工作区里的普通相对路径，且已存在的每一级父目录都不是符号链接（否则写进去会落到工作区外面）。"""
    parts = (rel or "").split("/")
    if not rel or rel.startswith("/") or any(p in ("", ".", "..") for p in parts):
        return False
    cur = local_dir
    for part in parts[:-1]:
        cur = os.path.join(cur, part)
        if os.path.islink(cur):
            return False
    return True


def read_local_snapshot(full, snapshot):
    """读出文件内容；读之前、读之后都必须还是扫描时的样子，否则回 None（这条跳过）。"""
    try:
        with open(full, "rb") as handle:
            before = os.fstat(handle.fileno())
            if before.st_size != snapshot["s"] or before.st_mtime_ns != snapshot["t"]:
                return None
            data = handle.read()
            after = os.fstat(handle.fileno())
    except OSError:
        return None
    if after.st_size != snapshot["s"] or after.st_mtime_ns != snapshot["t"] or len(data) != snapshot["s"]:
        return None
    return data


def mac_put_single_file(mac_id, local_file, remote_file, mtime_ns=None):
    if mtime_ns is None:
        mtime_ns = os.stat(local_file).st_mtime_ns
    with open(local_file, "rb") as handle:
        req = new_request("mac-put", mac={"target": mac_id}, path=remote_file, force=True)
        resp = send_with_retry(lambda previous: send_request(req, fd=handle.fileno()))
    if not resp.get("ok"):
        return resp
    touch = send_request(new_request("mac-touch", mac={"target": mac_id, "seconds": mtime_ns / 1e9},
                                     path=remote_file))
    return resp if touch.get("ok") else touch


def mac_get_single_file(mac_id, remote_file, local_file, mtime_ns=None, mode=0o644, guard=None):
    """下载到同目录的临时文件，换上去之前（给了 `guard` 的话）再核一次本地没被改过。"""
    os.makedirs(os.path.dirname(local_file), exist_ok=True)
    tmp = "%s.uterm-dl-%d" % (local_file, os.getpid())
    try:
        with open(tmp, "wb+") as handle:
            req = new_request("mac-get", mac={"target": mac_id}, path=remote_file)
            resp = send_with_retry(lambda previous: send_request(req, fd=handle.fileno()))
        if not resp.get("ok"):
            try:
                os.unlink(tmp)
            except OSError:
                pass
            return resp
        os.chmod(tmp, mode & 0o7777)
        if mtime_ns:
            os.utime(tmp, ns=(int(mtime_ns), int(mtime_ns)))
        if guard is not None and not guard():
            os.unlink(tmp)
            return {"ok": True, "code": "ok", "skipped": True}
        os.replace(tmp, local_file)
        return resp
    except OSError as exc:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        return {"ok": False, "code": "local_write_failed", "message": str(exc)}


def workspace_remote_sha256(mac_id, remote_root, rel):
    resp = send_request(new_request("mac-hash", mac={"target": mac_id}, path=remote_join(remote_root, rel)))
    if not resp.get("ok"):
        return None
    return ((resp.get("mac") or {}).get("sha256") or "").lower() or None


def local_sha256_or_none(path):
    try:
        return local_sha256(path)
    except OSError:
        return None


def workspace_backup_root(local_dir):
    stamp = datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
    return os.path.join(local_dir, ".uterm", "conflicts", "%s-%d" % (stamp, os.getpid()))


def archive_local_entry(local_dir, rel, snapshot, backup_root):
    """把本地这一条完整复制到备份目录；成功（并核过大小）才回 True。"""
    src = os.path.join(local_dir, rel)
    dst = os.path.join(backup_root, rel)
    try:
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        if snapshot.get("k") == "l":
            os.symlink(os.readlink(src), dst)
            return True
        shutil.copy2(src, dst, follow_symlinks=False)
        return os.path.getsize(dst) == os.path.getsize(src)
    except OSError:
        return False


def archive_remote_entry(mac_id, remote_root, rel, item, backup_root):
    dst = os.path.join(backup_root, rel)
    try:
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        if item.get("k") == "l":
            os.symlink(item.get("l") or "", dst)
            return True
    except OSError:
        return False
    resp = mac_get_single_file(mac_id, remote_join(remote_root, rel), dst, mtime_ns=item.get("t"))
    return bool(resp.get("ok")) and os.path.isfile(dst)


def workspace_failure(code, message, **details):
    response = {"id": None, "ok": False, "code": code, "message": message}
    if details:
        response["workspace"] = details
    return response


def mass_delete_blocked(deleted, source_map, base_map):
    """一次删这么多个文件算不算「可疑的大批删除」：源头那一边一个文件都没有了，
    或删的数目超过下限且超过基线文件数的一定比例。"""
    if deleted == 0:
        return False
    if not any(item.get("k") != "d" for item in source_map.values()):
        return True
    tracked = sum(1 for item in base_map.values() if item.get("k") != "d")
    return deleted > WORKSPACE_MASS_DELETE_MIN and deleted > WORKSPACE_MASS_DELETE_RATIO * max(tracked, 1)


def path_depth(rel):
    return rel.count("/")


def _resolve_identical_conflicts(plan, local_dir, local_map, mac_id, remote_root, remote_map):
    """两边大小相同的冲突：内容（sha256）一样就不算冲突，只对齐时间戳。"""
    identical = []
    still = []
    for conflict in plan["conflicts"]:
        rel = conflict["path"]
        loc, rem = local_map.get(rel), remote_map.get(rel)
        if loc and rem and loc.get("k") == "f" and rem.get("k") == "f" and loc["s"] == rem["s"]:
            r_sha = workspace_remote_sha256(mac_id, remote_root, rel)
            if r_sha and local_sha256_or_none(os.path.join(local_dir, rel)) == r_sha:
                identical.append(rel)
                for key in ("push", "pull"):
                    if rel in plan[key]:
                        plan[key].remove(rel)
                continue
        still.append(conflict)
    plan["conflicts"] = still
    return identical


def _collect_archive_targets(plan, direction, local_map, remote_map, base_map):
    """要备份的：冲突里输掉的那一边；单向同步时目标那边「上次同步之后改过」的条目。"""
    archive = []
    for conflict in plan["conflicts"]:
        rel = conflict["path"]
        if conflict["winner"] == "local" and conflict["remoteExists"]:
            archive.append(("remote", rel))
        elif conflict["winner"] == "remote" and conflict["localExists"]:
            archive.append(("local", rel))
    if direction == "up":
        for rel in plan["push"] + plan["delete_remote"]:
            rem = remote_map.get(rel)
            if rem is not None and rem.get("k") != "d" and not entry_same(rem, base_map.get(rel)):
                archive.append(("remote", rel))
    elif direction == "down":
        for rel in plan["pull"] + plan["delete_local"]:
            loc = local_map.get(rel)
            if loc is not None and loc.get("k") != "d" and not entry_same(loc, base_map.get(rel)):
                archive.append(("local", rel))
    return sorted(set(archive), key=lambda pair: pair[1])


def _backup_archive_targets(archive, local_dir, local_map, mac_id, remote_root, remote_map, summary):
    """先备份，全部落盘了才开始动两边。"""
    archived = {}
    if not archive:
        return archived, None
    backup_root = workspace_backup_root(local_dir)
    for side, rel in archive:
        if side == "local":
            ok = archive_local_entry(local_dir, rel, local_map[rel], backup_root)
        else:
            ok = archive_remote_entry(mac_id, remote_root, rel, remote_map[rel], backup_root)
        if not ok:
            return archived, workspace_failure(
                "backup_failed",
                _("备份 {path} 没成功，已停下、两边都没动").format(path=rel),
                backupDir=backup_root, **summary)
        archived[rel] = os.path.join(backup_root, rel)
    summary["backupDir"] = backup_root
    return archived, None


def _apply_remote_push_and_delete(plan, local_dir, local_map, mac_id, remote_root, remote_map, done, skipped):
    """推到远端：删除（深的先删，目录只删空的）+ 建目录 + 小文件合进 UTB1 批流；大文件单独传。"""
    batch_ops, batch_meta = [], []
    for rel in sorted(plan["delete_remote"], key=path_depth, reverse=True):
        op = UTB1_OP_RMDIR if (remote_map.get(rel) or {}).get("k") == "d" else UTB1_OP_REMOVE
        batch_ops.append((op, rel, 0, 0, b""))
        batch_meta.append(("delete_remote", rel))
    large_pushes = []
    for rel in sorted(plan["push"], key=path_depth):
        item = local_map[rel]
        full = os.path.join(local_dir, rel)
        if item["k"] == "d":
            batch_ops.append((UTB1_OP_MKDIR, rel, item["m"], item["t"], b""))
        elif item["k"] == "l":
            if not local_unchanged(full, item):
                skipped.append(rel)
                continue
            batch_ops.append((UTB1_OP_SYMLINK, rel, item["m"], item["t"], item["l"].encode("utf-8")))
        elif item["s"] >= BATCH_SMALL_FILE_LIMIT:
            large_pushes.append(rel)
            continue
        else:
            data = read_local_snapshot(full, item)
            if data is None:
                skipped.append(rel)
                continue
            batch_ops.append((UTB1_OP_WRITE, rel, item["m"], item["t"], data))
        batch_meta.append(("push", rel))

    for blob, indices in iter_utb1_batches(batch_ops):
        with tempfile.TemporaryFile() as tmp:
            tmp.write(blob)
            tmp.flush()
            tmp.seek(0)
            req = new_request("mac-batch-apply", mac={"target": mac_id}, path=remote_root)
            resp = send_with_retry(lambda previous: send_request(req, fd=tmp.fileno()))
        if not resp.get("ok"):
            return resp
        for index in indices:
            kind, rel = batch_meta[index]
            done[kind].add(rel)

    if large_pushes:
        send_request(new_request("mac-mkdir", mac={"target": mac_id, "options": ["parents"]}, path=remote_root))
        for rel in large_pushes:
            item = local_map[rel]
            full = os.path.join(local_dir, rel)
            if not local_unchanged(full, item):
                skipped.append(rel)
                continue
            r_file = remote_join(remote_root, rel)
            parent = os.path.dirname(r_file)
            if parent and parent != remote_root:
                send_request(new_request("mac-mkdir", mac={"target": mac_id, "options": ["parents"]}, path=parent))
            resp = mac_put_single_file(mac_id, full, r_file, mtime_ns=item["t"])
            if not resp.get("ok"):
                return resp
            if local_unchanged(full, item):
                done["push"].add(rel)
            else:
                skipped.append(rel)      # 传的途中被改了：下一轮按冲突处理（远端那份会先备份）
    return None


def _apply_local_delete_and_pull(plan, local_dir, local_map, mac_id, remote_root, remote_map, identical, done, skipped):
    """本机这边：删除（只删扫描时的那份；目录只删空的）、拉取（换上去之前再核一次）、对齐相同文件时间戳。"""
    for rel in sorted(plan["delete_local"], key=path_depth, reverse=True):
        full = os.path.join(local_dir, rel)
        snapshot = local_map.get(rel)
        if not local_path_contained(local_dir, rel) or not local_unchanged(full, snapshot):
            skipped.append(rel)
            continue
        try:
            if snapshot.get("k") == "d":
                os.rmdir(full)
            else:
                os.unlink(full)
            done["delete_local"].add(rel)
        except OSError:
            skipped.append(rel)

    unsafe_paths = []
    for rel in sorted(plan["pull"], key=path_depth):
        rem = remote_map[rel]
        dst = os.path.join(local_dir, rel)
        snapshot = local_map.get(rel)
        if not local_path_contained(local_dir, rel):
            unsafe_paths.append(rel)
            continue
        if not local_unchanged(dst, snapshot):
            skipped.append(rel)
            continue
        if rem["k"] == "d":
            if snapshot is not None and snapshot.get("k") != "d":
                skipped.append(rel)
                continue
            os.makedirs(dst, exist_ok=True)
            done["pull"].add(rel)
        elif rem["k"] == "l":
            if snapshot is not None and snapshot.get("k") == "d":
                skipped.append(rel)
                continue
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            tmp_link = "%s.uterm-ln-%d" % (dst, os.getpid())
            try:
                os.symlink(rem.get("l") or "", tmp_link)
                os.replace(tmp_link, dst)
                done["pull"].add(rel)
            except OSError:
                try:
                    os.unlink(tmp_link)
                except OSError:
                    pass
                skipped.append(rel)
        elif rem["k"] == "f":
            if snapshot is not None and snapshot.get("k") == "d":
                skipped.append(rel)
                continue
            resp = mac_get_single_file(mac_id, remote_join(remote_root, rel), dst,
                                       mtime_ns=rem.get("t"), mode=rem.get("m") or 0o644,
                                       guard=lambda d=dst, s=snapshot: local_unchanged(d, s))
            if not resp.get("ok"):
                return resp, unsafe_paths
            if resp.get("skipped"):
                skipped.append(rel)
            else:
                done["pull"].add(rel)

    for rel in identical:
        full = os.path.join(local_dir, rel)
        rem = remote_map[rel]
        if local_unchanged(full, local_map[rel]):
            try:
                os.utime(full, ns=(int(rem["t"]), int(rem["t"])), follow_symlinks=False)
                done["identical"].add(rel)
            except OSError:
                skipped.append(rel)
    return None, unsafe_paths


def _build_reconciled_base(plan, local_map, remote_map, base_map, identical, done):
    """新基线：做成了的记传输时的快照；两边本来就一样的记当前；其余沿用旧基线（下一轮重新对账）。"""
    pending = (set(plan["push"]) | set(plan["pull"]) | set(plan["delete_local"])
               | set(plan["delete_remote"]) | set(identical))
    new_base = {}
    for rel in set(local_map) | set(remote_map) | set(base_map):
        loc, rem = local_map.get(rel), remote_map.get(rel)
        if rel in done["push"]:
            new_base[rel] = local_map[rel]
        elif rel in done["pull"] or rel in done["identical"]:
            new_base[rel] = remote_map[rel]
        elif rel in done["delete_local"] or rel in done["delete_remote"]:
            continue
        elif rel in pending:
            if rel in base_map:
                new_base[rel] = base_map[rel]
        elif entry_same(loc, rem):
            if loc is not None:
                new_base[rel] = loc
        elif rel in base_map:
            new_base[rel] = base_map[rel]
    return new_base


def reconcile_workspace(local_dir, mac_id, remote_root, direction="auto", prefer="local",
                        exclude=None, dry_run=False, on_conflict="resolve", allow_mass_delete=False):
    """一轮三向同步。`on_conflict="stop"`：有冲突就停下并列出来（offload / shard-test / spawn-agent 用）。"""
    t0 = time.time()
    if not os.path.isdir(local_dir):
        return workspace_failure("local_read_failed",
                                 _("本地工作区目录不存在：{path}").format(path=local_dir))
    unreadable = []
    local_map = filter_sync_map(scan_local_workspace_manifest(local_dir, exclude, unreadable))
    if unreadable:
        return workspace_failure(
            "local_read_failed",
            _("本机有目录读不了，这一轮不同步（避免把读不到的文件当成已删除）：{paths}").format(
                paths=", ".join(unreadable[:10])),
            unreadableLocal=unreadable)
    remote_map, remote_missing, listing_verified, err = fetch_remote_workspace_manifest(
        mac_id, remote_root, exclude)
    if err is not None:
        return err
    remote_map = filter_sync_map(remote_map)
    m_path = manifest_cache_path(local_dir, mac_id, remote_root)
    base_map = {} if remote_missing else load_workspace_base(m_path)
    plan = compute_three_way_plan(local_map, remote_map, base_map, direction=direction, prefer=prefer)

    identical = _resolve_identical_conflicts(plan, local_dir, local_map, mac_id, remote_root, remote_map)
    # 冲突里有目录（一边是目录、另一边是文件或链接）：说不清该保留什么，停下让人处理。
    unsafe = [c["path"] for c in plan["conflicts"]
              if any(e is not None and e.get("k") == "d"
                     for e in (local_map.get(c["path"]), remote_map.get(c["path"])))]
    archive = _collect_archive_targets(plan, direction, local_map, remote_map, base_map)

    deleted_local = sum(1 for rel in plan["delete_local"] if (local_map.get(rel) or {}).get("k") != "d")
    deleted_remote = sum(1 for rel in plan["delete_remote"] if (remote_map.get(rel) or {}).get("k") != "d")
    mass_delete = (mass_delete_blocked(deleted_local, remote_map, base_map)
                   or mass_delete_blocked(deleted_remote, local_map, base_map))

    summary = {
        "localPath": local_dir,
        "remotePath": remote_root,
        "macID": mac_id,
        "direction": direction,
        "pushed": len(plan["push"]),
        "pulled": len(plan["pull"]),
        "deletedRemote": len(plan["delete_remote"]),
        "deletedLocal": len(plan["delete_local"]),
        "conflicts": plan["conflicts"],
        "unsafeConflicts": unsafe,
        "identical": len(identical),
        "toArchive": len(archive),
        "massDelete": mass_delete,
        "dryRun": bool(dry_run),
    }
    if dry_run:
        summary["durationMs"] = int((time.time() - t0) * 1000)
        return {"id": None, "ok": True, "code": "ok",
                "message": _("预览：推 {push} · 拉 {pull} · 远端删 {rdel} · 本机删 {ldel} · 冲突 {conflicts}").format(
                    push=summary["pushed"], pull=summary["pulled"], rdel=summary["deletedRemote"],
                    ldel=summary["deletedLocal"], conflicts=len(plan["conflicts"])),
                "workspace": summary}

    conflict_paths = [c["path"] for c in plan["conflicts"]]
    if unsafe:
        return workspace_failure(
            "sync_conflict",
            _("有目录和文件互相顶替的冲突，已停下、两边都没动，请手动处理后再同步：{paths}").format(
                paths=", ".join(unsafe[:10])),
            **summary)
    if on_conflict == "stop" and conflict_paths:
        return workspace_failure(
            "sync_conflict",
            _("两台 Mac 上有 {count} 个文件都改过，已停下、两边都没动。先运行 `utermctl workspace sync` "
              "决定保留哪一边（--prefer local|remote，被覆盖的一边会先备份）：{paths}").format(
                count=len(conflict_paths), paths=", ".join(conflict_paths[:10])),
            **summary)
    if not listing_verified:
        risky = plan["delete_local"] + [c["path"] for c in plan["conflicts"] if not c["remoteExists"]]
        if risky:
            return workspace_failure(
                "manifest_unverified",
                _("那台 Mac 上的 uTerm 版本不会报告读不了的目录，没法确认这些文件真的被删了，已停下、两边都没动。"
                  "请把那台 Mac 上的 uTerm 更新到最新版本：{paths}").format(paths=", ".join(risky[:10])),
                **summary)
    if mass_delete and not allow_mass_delete:
        return workspace_failure(
            "mass_delete_blocked",
            _("这一轮要删掉本机 {local} 个、那台 Mac 上 {remote} 个文件，数量异常，已停下、两边都没动。"
              "确认无误后加 --allow-mass-delete 再运行 `utermctl workspace sync`").format(
                local=deleted_local, remote=deleted_remote),
            **summary)

    archived, backup_err = _backup_archive_targets(
        archive, local_dir, local_map, mac_id, remote_root, remote_map, summary)
    if backup_err is not None:
        return backup_err
    for conflict in plan["conflicts"]:
        if conflict["path"] in archived:
            conflict["archivedAt"] = archived[conflict["path"]]

    done = {"push": set(), "pull": set(), "delete_local": set(), "delete_remote": set(), "identical": set()}
    skipped = []
    failure = _apply_remote_push_and_delete(
        plan, local_dir, local_map, mac_id, remote_root, remote_map, done, skipped)
    unsafe_paths = []
    if failure is None:
        failure, unsafe_paths = _apply_local_delete_and_pull(
            plan, local_dir, local_map, mac_id, remote_root, remote_map, identical, done, skipped)

    new_base = _build_reconciled_base(plan, local_map, remote_map, base_map, identical, done)
    save_json_atomic(m_path, {
        "localPath": local_dir,
        "remotePath": remote_root,
        "macID": mac_id,
        "updatedAt": time.time(),
        "entries": new_base,
    })

    summary["skipped"] = sorted(set(skipped))
    summary["durationMs"] = int((time.time() - t0) * 1000)
    summary["totalTracked"] = len(new_base)
    if failure is not None:
        failure = dict(failure)
        failure["workspace"] = summary
        return failure
    if unsafe_paths:
        return workspace_failure(
            "unsafe_path",
            _("这些路径在本机要穿过符号链接或越出工作区，没有拉取：{paths}").format(
                paths=", ".join(unsafe_paths[:10])),
            **summary)
    return {
        "id": None,
        "ok": True,
        "code": "ok",
        "message": _("工作区已同步（推 {push} · 拉 {pull} · 冲突 {conflicts}，耗时 {ms} ms）").format(
            push=len(done["push"]), pull=len(done["pull"]), conflicts=len(plan["conflicts"]),
            ms=summary["durationMs"]),
        "workspace": summary,
    }
