def _do_workspace_init(args):
    local_dir = os.path.realpath(os.path.expanduser(args.local))
    if not os.path.isdir(local_dir):
        fail(_("本地工作区目录不存在：{path}").format(path=local_dir))
    canonical_root = args.canonical_root.rstrip("/")
    if args.remote_path:
        canonical = os.path.normpath(args.remote_path)
        if not canonical.startswith("/") or canonical == "/":
            fail(_("--remote-path 必须是那台 Mac 上的绝对路径：{path}").format(path=args.remote_path))
    else:
        canonical = canonical_workspace_path(local_dir, canonical_root)
        require_remote_path(local_dir, canonical)
    for entry in load_workspace_registry():
        entry_real = os.path.realpath(os.path.expanduser(entry["localPath"]))
        if entry_real != local_dir and entry["canonicalPath"].rstrip("/") == canonical.rstrip("/"):
            fail(_("那台 Mac 上的 {remote} 已经登记给了 {local}，两个工作区不能共用一个远端目录。"
                   "用 --remote-path 换一个").format(remote=canonical, local=entry["localPath"]))
    mac = discover_compute_mac(args.mac)
    if mac is None:
        fail(_("没有找到在线的算力 Mac（确认雷电或局域网连着，或用 -M 指定）"))
    linked, link_note = ensure_local_canonical_symlink(local_dir, canonical)
    # 在那台 Mac 上建规范目录、共享编译缓存与 Agent Worktree 的根目录
    cas_dir = canonical_root + "/.uterm/cas-cache"
    wt_root = canonical_root + "/.worktrees"
    init_cmd = "mkdir -p %s %s %s" % (
        shlex.quote(canonical), shlex.quote(cas_dir), shlex.quote(wt_root))
    r_init = send_request(new_request("mac-run", mac={"target": mac["id"]}, command=init_cmd))
    if not r_init.get("ok"):
        return r_init
    if (r_init.get("result") or {}).get("exitCode") != 0:
        return workspace_failure("nonzero_exit", _("在那台 Mac 上建目录失败：{output}").format(
            output=((r_init.get("result") or {}).get("output") or "").strip()[-400:]))

    sync_resp = reconcile_workspace(local_dir, mac["id"], canonical,
                                    direction="auto", exclude=args.exclude)
    if not sync_resp.get("ok"):
        return sync_resp
    entries = [w for w in load_workspace_registry()
               if os.path.realpath(os.path.expanduser(w.get("localPath") or "")) != local_dir]
    entries.append({
        "localPath": local_dir,
        "canonicalPath": canonical,
        "canonicalRoot": canonical_root,
        "macID": mac["id"],
        "macName": mac["name"],
        "exclude": list(args.exclude or []),
    })
    save_json_atomic(workspace_registry_path(), {"workspaces": entries})
    sync_resp["workspace"]["canonicalLinked"] = linked
    if link_note:
        sync_resp["workspace"]["canonicalLinkNote"] = link_note
    sync_resp["workspace"]["macName"] = mac["name"]
    sync_resp["workspace"]["rdmaActive"] = bool(mac.get("rdmaActive"))
    sync_resp["workspace"]["rdmaLinkGbps"] = mac.get("rdmaLinkGbps")
    if rdma_live([mac]):
        rules = sync_remote_mothership_agent_rules(mac["id"])
        sync_resp["workspace"]["mothershipAgentRules"] = rules
        if rules.get("changed"):
            sync_resp["message"] = (sync_resp.get("message") or "") + "\n" + _(
                "已在 {mac} 的 {files} 里加入 uTerm 算力底座的说明段落。不想要的话，在那台 Mac 上运行 "
                "`utermctl workspace agent-rules --disable`，或建一个空文件 ~/.local/bin/.uterm-no-agent-rules").format(
                    mac=mac["name"], files=", ".join(rules["changed"]))
    return sync_resp


def _do_workspace_agent_rules(args):
    home_dir = resolve_agent_rules_home(allow_in_mock=True)
    mode = getattr(args, "rules_mode", "status") or "status"
    if mode == "enable":
        st = apply_local_agent_rules(home_dir, enable=True)
        msg = _("已启用全局规则自动维护（{count} 个工具已写入）").format(
            count=sum(1 for t in st["targets"] if t["managedBlockActive"]))
    elif mode == "disable":
        st = apply_local_agent_rules(home_dir, enable=False)
        msg = _("已停用并摘除受管段落（已记下退订）")
    else:
        st = agent_rules_status(home_dir)
        active_n = sum(1 for t in st["targets"] if t["managedBlockActive"])
        msg = (_("已退订自动维护") if st["optedOut"]
               else _("自动维护已就绪（{count} 个工具已写入）").format(count=active_n))
    if st.get("skipped"):
        msg += "\n" + _("这些文件没有动（读不了、不是 UTF-8 或标记不成对）：{paths}").format(
            paths=", ".join(item["path"] for item in st["skipped"]))
    return {"id": None, "ok": True, "code": "ok", "message": msg, "agentRules": st}


def _do_workspace_status(args):
    reg_entry, local_dir, remote_dir = resolve_registered_workspace(args.local)
    require_remote_path(local_dir, remote_dir)
    preferred = wanted_compute_mac(args, reg_entry)
    mac = discover_compute_mac(preferred)
    status = {
        "localPath": local_dir,
        "canonicalPath": remote_dir,
        "registered": reg_entry is not None,
        "canonicalLinkReady": (os.path.exists(remote_dir)
                               and os.path.realpath(remote_dir) == os.path.realpath(local_dir)),
        "online": mac is not None,
        "macID": (mac or reg_entry or {}).get("id") or (reg_entry or {}).get("macID"),
        "macName": (mac or reg_entry or {}).get("name") or (reg_entry or {}).get("macName"),
        "rdmaActive": bool((mac or {}).get("rdmaActive")),
        "rdmaLinkGbps": (mac or {}).get("rdmaLinkGbps"),
    }
    if mac is not None:
        preview = reconcile_workspace(local_dir, mac["id"], remote_dir,
                                      direction="auto",
                                      exclude=(reg_entry or {}).get("exclude"),
                                      dry_run=True)
        if preview.get("ok"):
            status["pending"] = preview.get("workspace")
        else:
            status["pendingError"] = {"code": preview.get("code"), "message": preview.get("message")}
    if status["online"]:
        speed = ""
        if status["rdmaActive"]:
            speed = " · RDMA %sG" % status["rdmaLinkGbps"] if status["rdmaLinkGbps"] else " · RDMA"
        message = _("在线（{mac}{speed}）").format(mac=status["macName"], speed=speed)
    else:
        message = _("离线（只用本机）")
    return {"id": None, "ok": True, "code": "ok", "message": message, "workspace": status}


def _do_workspace_sync(args):
    reg_entry, local_dir, remote_dir = resolve_registered_workspace(args.local)
    require_remote_path(local_dir, remote_dir)
    preferred = wanted_compute_mac(args, reg_entry)
    excludes = list((reg_entry or {}).get("exclude") or []) + list(args.exclude or [])
    if not args.watch:
        mac = discover_compute_mac(preferred)
        if mac is None:
            return {"id": None, "ok": False, "code": "connect_failed",
                    "message": _("算力 Mac 不在线，这次没有同步（本机照常可用）")}
        return reconcile_workspace(local_dir, mac["id"], remote_dir,
                                   direction=args.direction, prefer=args.prefer,
                                   exclude=excludes, dry_run=args.dry_run,
                                   allow_mass_delete=args.allow_mass_delete)
    # 常驻：本地有变化就同步一轮；拔线时等着，插回来再对账。
    last_sig = None
    while True:
        mac = discover_compute_mac(preferred)
        if mac is None:
            last_sig = None
            time.sleep(max(1.0, args.interval))
            continue
        cur_map = scan_local_workspace_manifest(local_dir, excludes)
        sig = hash(tuple((k, v["k"], v["s"], v["t"]) for k, v in sorted(cur_map.items())))
        if sig != last_sig:
            resp = reconcile_workspace(local_dir, mac["id"], remote_dir,
                                       direction=args.direction, prefer=args.prefer,
                                       exclude=excludes, dry_run=False,
                                       allow_mass_delete=args.allow_mass_delete)
            last_sig = sig
            sys.stderr.write(terminal_safe(resp.get("message") or "") + "\n")
            sys.stderr.flush()
        time.sleep(max(0.05, args.interval))


def _sync_git_bundle_to_remote(local_dir, mac_id, remote_dir):
    """把本机 Git 对象打包并导入远端目录；无 `.git` 或成功时返回 None。"""
    if not os.path.lexists(os.path.join(local_dir, ".git")):
        return None
    with tempfile.NamedTemporaryFile(suffix=".bundle", delete=False) as btmp:
        bundle_local = btmp.name
    try:
        b_proc = subprocess.run(["git", "-C", local_dir, "bundle", "create", bundle_local, "--all"],
                                capture_output=True, text=True)
        if b_proc.returncode != 0:
            return workspace_failure("local_failure", _("git bundle 失败：{output}").format(
                output=b_proc.stderr.strip()[-400:]))
        remote_bundle = remote_dir.rstrip("/") + "/.uterm-sync.bundle"
        put_r = mac_put_single_file(mac_id, bundle_local, remote_bundle)
        if not put_r.get("ok"):
            return put_r
        init_git = (
            "set -e; cd %s; "
            "if [ ! -d .git ]; then git init -q; fi; "
            "git bundle unbundle %s >/dev/null; "
            "HEAD_REF=$(git bundle list-heads %s | awk '$2 == \"HEAD\" {print $1; exit}'); "
            "if [ -n \"$HEAD_REF\" ]; then git update-ref HEAD \"$HEAD_REF\"; fi; "
            "rm -f %s"
        ) % (shlex.quote(remote_dir), shlex.quote(remote_bundle),
             shlex.quote(remote_bundle), shlex.quote(remote_bundle))
        g_resp = send_request(new_request("mac-run", mac={"target": mac_id}, command=init_git))
        if not g_resp.get("ok"):
            return g_resp
        if (g_resp.get("result") or {}).get("exitCode") != 0:
            return workspace_failure("nonzero_exit", _("在那台 Mac 上导入 Git 对象失败：{output}").format(
                output=((g_resp.get("result") or {}).get("output") or "").strip()[-400:]))
        return None
    finally:
        try:
            os.unlink(bundle_local)
        except OSError:
            pass


def _do_workspace_spawn_agent(args):
    reg_entry, local_dir, remote_dir = resolve_registered_workspace(args.repo)
    require_remote_path(local_dir, remote_dir)
    preferred = wanted_compute_mac(args, reg_entry)
    mac = discover_compute_mac(preferred)
    if mac is None:
        fail(_("算力 Mac 不在线，没法在那边建 Agent Worktree"))
    # 先把工作区三向对齐（有冲突就停下）、再把 Git 对象打包过去
    sync_resp = reconcile_workspace(local_dir, mac["id"], remote_dir, direction="auto",
                                    exclude=(reg_entry or {}).get("exclude"), on_conflict="stop")
    if not sync_resp.get("ok"):
        return sync_resp
    git_err = _sync_git_bundle_to_remote(local_dir, mac["id"], remote_dir)
    if git_err is not None:
        return git_err

    canonical_root = (reg_entry or {}).get("canonicalRoot") or WORKSPACE_DEFAULT_CANONICAL_ROOT
    safe_branch = re.sub(r"[^A-Za-z0-9._-]+", "-", args.branch).strip("-") or "agent"
    wt_path = "%s/.worktrees/%s-%s" % (canonical_root.rstrip("/"),
                                       os.path.basename(local_dir), safe_branch)
    wt_cmd = (
        "set -e; mkdir -p %s; cd %s; "
        "git worktree prune >/dev/null 2>&1 || true; "
        "if [ -d %s ]; then cd %s && git checkout -B %s; "
        "else git worktree add -B %s %s; fi"
    ) % (shlex.quote(os.path.dirname(wt_path)), shlex.quote(remote_dir),
         shlex.quote(wt_path), shlex.quote(wt_path), shlex.quote(args.branch),
         shlex.quote(args.branch), shlex.quote(wt_path))
    if args.command:
        cas_dir = canonical_root.rstrip("/") + "/.uterm/cas-cache"
        wt_exports = dict(cas_env_exports(cas_dir), TEST_RUNNER_UTERM_REPO_ROOT=wt_path)
        wt_export_str = " ".join("%s=%s" % (k, shlex.quote(v)) for k, v in wt_exports.items())
        wt_user_cmd = wrap_remote_developer_dir(
            inject_xcodebuild_cas_args(args.command, cas_dir, wt_path, is_local=False)
        )
        wt_cmd += " && mkdir -p %s && export %s && cd %s && (%s)" % (
            shlex.quote(cas_dir), wt_export_str, shlex.quote(wt_path), wt_user_cmd)
    run_resp = send_request(new_request("mac-run", mac={"target": mac["id"]},
                                        command=wt_cmd, timeoutSeconds=300, maxDurationSeconds=3600))
    mark_remote_exit(run_resp)
    run_resp["worktree"] = {
        "macID": mac["id"],
        "macName": mac["name"],
        "branch": args.branch,
        "worktreePath": wt_path,
        "sourceRepo": remote_dir,
    }
    return run_resp


def do_workspace(args, action):
    handlers = {
        "workspace-init": _do_workspace_init,
        "workspace-agent-rules": _do_workspace_agent_rules,
        "workspace-status": _do_workspace_status,
        "workspace-sync": _do_workspace_sync,
        "workspace-spawn-agent": _do_workspace_spawn_agent,
    }
    handler = handlers.get(action)
    if handler is not None:
        return handler(args)
    fail(_("未知的 workspace 子命令：{action}").format(action=action))


def mark_remote_exit(response):
    """`mac-run` 只要命令跑完就回 ok；退出码非 0、被信号终止（exitCode 为空）也要算失败。"""
    if not response.get("ok"):
        return response
    result = response.get("result") or {}
    exit_code = result.get("exitCode")
    if exit_code == 0 and not result.get("timedOut"):
        return response
    response["ok"] = False
    response["code"] = "nonzero_exit"
    response["message"] = _("那台 Mac 上的命令失败（退出码 {code}），不会在本机重跑").format(
        code=str(exit_code) if exit_code is not None else _("无（被信号终止）"))
    return response


DEFAULT_LOCAL_CAS_DIR = os.path.expanduser("~/Library/Developer/Xcode/DerivedData/CompilationCache.noindex")

_XCODEBUILD_BUILD_ACTIONS = frozenset({
    "build", "build-for-testing", "test", "test-without-building", "analyze", "archive",
})
_XCODEBUILD_NO_SETTINGS_FLAGS = frozenset({
    "-list", "-version", "-showsdks", "-help", "-usage", "-license", "-checkFirstLaunchStatus",
    "-exportArchive", "-exportNotarizedApp", "-resolvePackageDependencies", "-create-xcframework",
    "-showBuildSettings", "-showdestinations", "-exportLocalizations", "-importLocalizations",
    "-downloadPlatform", "-downloadAllPlatforms", "-find-executable", "-find-library", "clean",
})
_XCODEBUILD_VALUE_FLAGS = frozenset({
    "-project", "-workspace", "-scheme", "-target", "-configuration", "-destination",
    "-derivedDataPath", "-archivePath", "-exportPath", "-exportOptionsPlist",
    "-resultBundlePath", "-clonedSourcePackagesDirPath", "-xcconfig", "-sdk", "-arch",
    "-jobs", "-testPlan", "-xctestrun", "-destination-timeout", "-maximum-concurrent-test-device-destinations",
    "-maximum-concurrent-test-simulator-destinations", "-parallel-testing-worker-count",
    "-parallel-testing-enabled", "-enableCodeCoverage", "-packageCachePath",
    "-scmProvider", "-authenticationKeyPath", "-authenticationKeyID", "-authenticationKeyIssuerID",
})
_XCODEBUILD_PROJECT_FLAGS = frozenset({"-project", "-workspace", "-scheme", "-target"})
_SHELL_META_RE = re.compile(r"(&&|\|\||[;|\n`&#<>]|[$]\()")


def local_cas_dir():
    return os.environ.get("UTERM_CAS_PATH") or DEFAULT_LOCAL_CAS_DIR


def canonicalize_mac_path(path, is_local=False):
    """对齐 macOS 常见符号链接前缀（/tmp → /private/tmp、/var → /private/var），本机路径额外解符号链接。"""
    if is_local:
        return os.path.realpath(os.path.expanduser(path))
    norm = os.path.normpath(path)
    if norm == "/tmp" or norm.startswith("/tmp/"):
        return "/private" + norm
    if norm == "/var" or norm.startswith("/var/"):
        return "/private" + norm
    return norm


def cas_env_exports(cas_dir):
    return {
        "UTERM_CAS_PATH": cas_dir,
        "COMPILATION_CACHE_ENABLE_CACHING": "YES",
        "COMPILATION_CACHE_CAS_PATH": cas_dir,
        "LLVM_CAS_PATH": cas_dir,
        "SCCACHE_DIR": cas_dir + "-sccache",
    }


def xcode_cas_build_args(cas_dir, worktree_root=None, derived_path=None):
    """Xcode 27 CAS + Prefix Mapping + 关 Index Store 的命令行构建参数。
    xcodebuild 不认同名环境变量，必须以 KEY=VALUE 命令行参数传入才会生效。
    SWIFT_ENABLE_PROJECT_PREFIX_MAPPING 只覆盖 PROJECT_TEMP_DIR / BUILT_PRODUCTS_DIR，
    需额外映射 derived_path=/^dd 覆盖 GeneratedModuleMaps 与 SourcePackages。"""
    args = [
        "COMPILATION_CACHE_ENABLE_CACHING=YES",
        "COMPILATION_CACHE_CAS_PATH=" + cas_dir,
        "COMPILER_INDEX_STORE_ENABLE=NO",
        "INDEX_ENABLE_DATA_STORE=NO",
    ]
    mappings = []
    for raw, alias in ((derived_path, "/^dd"), (worktree_root, "/^wt")):
        if not raw or "=" in raw:
            continue
        escaped = raw.rstrip("/").replace(" ", r"\ ")
        mappings.append(escaped + "=" + alias)
    if mappings:
        mapping = " ".join(mappings)
        args += [
            "SWIFT_ENABLE_PREFIX_MAPPING=YES",
            "SWIFT_ENABLE_PROJECT_PREFIX_MAPPING=YES",
            "CLANG_ENABLE_PREFIX_MAPPING=YES",
            "CLANG_ENABLE_PROJECT_PREFIX_MAPPING=YES",
            "SWIFT_OTHER_PREFIX_MAPPINGS=" + mapping,
            "CLANG_OTHER_PREFIX_MAPPINGS=" + mapping,
        ]
    return args


def _skip_xcodebuild_wrappers(tokens):
    """跳过前置 KEY=VALUE、env、nice、xcrun 包装，返回指向 xcodebuild 的下标；不是则返回 None。"""
    idx = 0
    n = len(tokens)
    while idx < n:
        tok = tokens[idx]
        if re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", tok):
            idx += 1
            continue
        base = os.path.basename(tok)
        if base == "env":
            idx += 1
            while idx < n:
                t = tokens[idx]
                if t in ("-u", "-P", "-S", "-C") and idx + 1 < n:
                    idx += 2
                elif t.startswith("-") and t != "--":
                    idx += 1
                elif t == "--":
                    idx += 1
                    break
                elif re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", t):
                    idx += 1
                else:
                    break
            continue
        if base == "nice":
            idx += 1
            if idx < n and tokens[idx] == "-n" and idx + 1 < n:
                idx += 2
            elif idx < n and re.match(r"^-[0-9]+$", tokens[idx]):
                idx += 1
            continue
        if base == "xcrun":
            idx += 1
            while idx < n and tokens[idx].startswith("-"):
                if tokens[idx] in ("--sdk", "--toolchain", "-sdk") and idx + 1 < n:
                    idx += 2
                else:
                    idx += 1
            continue
        return idx if base == "xcodebuild" else None
    return None


def inject_xcodebuild_cas_args(cmd, cas_dir, worktree_root=None, is_local=False):
    """单条 xcodebuild 构建/测试命令：把 CAS / Prefix Mapping / 关索引以命令行参数补齐。
    复合 shell 命令（含 && / | / # / 重定向）或非构建子模式（-version / -list / -exportArchive 等）原样不动；
    支持 env / nice / xcrun 包装；调用方已显式传的键不覆盖。"""
    if not cmd or _SHELL_META_RE.search(cmd):
        return cmd
    try:
        tokens = shlex.split(cmd)
    except ValueError:
        return cmd
    idx = _skip_xcodebuild_wrappers(tokens)
    if idx is None:
        return cmd
    rest = tokens[idx + 1:]
    derived_path = None
    existing_keys = set()
    has_build_action = False
    has_project_flag = False
    has_other_action = False
    i = 0
    while i < len(rest):
        t = rest[i]
        if t in _XCODEBUILD_NO_SETTINGS_FLAGS:
            return cmd
        if t.startswith("-derivedDataPath="):
            raw_dd = t.split("=", 1)[1]
            i += 1
        elif t == "-derivedDataPath" and i + 1 < len(rest):
            raw_dd = rest[i + 1]
            i += 2
        else:
            raw_dd = None
            if t in _XCODEBUILD_PROJECT_FLAGS:
                has_project_flag = True
            if t in _XCODEBUILD_VALUE_FLAGS and i + 1 < len(rest):
                i += 2
                continue
            if t.startswith("-"):
                i += 1
                continue
            if "=" in t:
                existing_keys.add(t.split("=", 1)[0])
            elif t in _XCODEBUILD_BUILD_ACTIONS:
                has_build_action = True
            else:
                has_other_action = True
            i += 1
            continue
        if raw_dd:
            if raw_dd.startswith("~"):
                derived_path = canonicalize_mac_path(raw_dd, is_local=True) if is_local else None
            elif os.path.isabs(raw_dd):
                derived_path = canonicalize_mac_path(raw_dd, is_local=is_local)
            elif worktree_root:
                derived_path = canonicalize_mac_path(os.path.join(worktree_root, raw_dd), is_local=is_local)
            else:
                derived_path = canonicalize_mac_path(raw_dd, is_local=is_local)
    if not has_build_action and not (has_project_flag and not has_other_action):
        return cmd
    norm_wt = canonicalize_mac_path(worktree_root, is_local=is_local) if worktree_root else None
    extra = [
        a for a in xcode_cas_build_args(cas_dir, norm_wt, derived_path=derived_path)
        if a.split("=", 1)[0] not in existing_keys
    ]
    if not extra:
        return cmd
    return cmd + " " + " ".join(shlex.quote(a) for a in extra)


def safe_pull_relative(local_root, rel_item):
    """`--pull` 的路径：只能是工作区里的相对路径，不能是 `.`、`..`、绝对路径，也不能穿过符号链接。"""
    raw = (rel_item or "").strip()
    if not raw or raw.startswith("/") or raw.startswith("~"):
        return None
    norm = os.path.normpath(raw)
    if norm in (".", "..") or norm.startswith("../"):
        return None
    return norm if local_path_contained(local_root, norm) else None


def pull_remote_artifact(mac_id, remote_root, local_root, rel_item):
    rel = safe_pull_relative(local_root, rel_item)
    if rel is None:
        return {"id": None, "ok": False, "code": "invalid_request",
                "message": _("--pull 只能是工作区里的相对路径（不能是 .、..、绝对路径，也不能穿过符号链接）：{path}").format(
                    path=rel_item)}
    r_target = remote_join(remote_root, rel)
    l_target = os.path.join(local_root, rel)
    st_resp = send_request(new_request("mac-stat", mac={"target": mac_id}, path=r_target))
    if not st_resp.get("ok"):
        return st_resp
    kind = ((st_resp.get("stat") or {}).get("kind")) or "file"
    if kind != "directory":
        if os.path.isdir(l_target) and not os.path.islink(l_target):
            return {"id": None, "ok": False, "code": "local_write_failed",
                    "message": _("本机的 {path} 是目录，那台 Mac 上是文件，没有覆盖").format(path=l_target)}
        return mac_get_single_file(mac_id, r_target, l_target)
    # 目录（如 .app 包）：那边打成一个 tar → 传过来 → 解到同目录的临时目录 → 改名换上去（失败时原来的还在）
    tmp_remote_tar = "/tmp/uterm-pull-%s.tar" % uuid.uuid4().hex[:10]
    pack_cmd = "tar -C %s -cf %s %s" % (
        shlex.quote(os.path.dirname(r_target)), shlex.quote(tmp_remote_tar),
        shlex.quote(os.path.basename(r_target)))
    p_resp = mark_remote_exit(send_request(new_request("mac-run", mac={"target": mac_id}, command=pack_cmd)))
    if not p_resp.get("ok"):
        send_request(new_request("mac-rm", mac={"target": mac_id}, path=tmp_remote_tar))
        return p_resp
    parent = os.path.dirname(l_target)
    os.makedirs(parent, exist_ok=True)
    stage = tempfile.mkdtemp(prefix=".uterm-pull-", dir=parent)
    try:
        local_tar = os.path.join(stage, "payload.tar")
        dl = mac_get_single_file(mac_id, tmp_remote_tar, local_tar)
        send_request(new_request("mac-rm", mac={"target": mac_id}, path=tmp_remote_tar))
        if not dl.get("ok"):
            return dl
        extract_dir = os.path.join(stage, "x")
        os.mkdir(extract_dir)
        u_proc = subprocess.run(["tar", "-C", extract_dir, "-xf", local_tar], capture_output=True, text=True)
        extracted = os.path.join(extract_dir, os.path.basename(r_target))
        if u_proc.returncode != 0 or not os.path.lexists(extracted):
            return {"id": None, "ok": False, "code": "local_write_failed",
                    "message": u_proc.stderr.strip() or _("解包后没有找到 {path}").format(path=rel)}
        old = os.path.join(stage, "old")
        had_old = os.path.lexists(l_target)
        if had_old:
            os.rename(l_target, old)
        try:
            os.rename(extracted, l_target)
        except OSError:
            if had_old:
                os.rename(old, l_target)
            raise
        return {"id": None, "ok": True, "code": "ok"}
    finally:
        shutil.rmtree(stage, ignore_errors=True)


def wrap_remote_developer_dir(cmd):
    """远端若 xcode-select 仍指着 CommandLineTools 且装有 Xcode.app，自动补 DEVELOPER_DIR。
    命令里已显式指定 DEVELOPER_DIR、不涉及 Xcode/Swift/Make 工具链、或远端已切好 Xcode 时原样不动。"""
    if "DEVELOPER_DIR=" in cmd:
        return cmd
    if not re.search(r"\b(xcodebuild|xcrun|swift|swiftc|make)\b", cmd):
        return cmd
    probe = (
        'if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app/Contents/Developer ] '
        '&& [ "$(xcode-select -p 2>/dev/null)" = "/Library/Developer/CommandLineTools" ]; then '
        'export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer; fi'
    )
    return "{ %s\n%s\n}" % (probe, cmd)


def do_offload(args):
    cmd = command_string(args)
    reg_entry, local_dir, remote_dir = resolve_registered_workspace(args.dir)
    preferred = wanted_compute_mac(args, reg_entry)
    mac = discover_compute_mac(preferred, require_rdma=args.require_rdma)
    t0 = time.time()

    if mac is None:
        if args.require_remote:
            return {"id": None, "ok": False, "code": "connect_failed",
                    "message": _("没有在线的算力 Mac，且指定了 --require-remote：不在本机执行")}
        if compute_mac_policy()[1]:
            return {"id": None, "ok": False, "code": "connect_failed",
                    "message": _("没有可用的算力 Mac，按 compute-macs.json 的设置不在本机执行")}
        # 拔线或那台 Mac 不在：命令还没在任何地方跑过，原样在本机执行
        env = dict(os.environ)
        env["TEST_RUNNER_UTERM_REPO_ROOT"] = local_dir
        local_cmd = cmd
        if args.cas:
            local_cas = local_cas_dir()
            os.makedirs(local_cas, exist_ok=True)
            env.update(cas_env_exports(local_cas))
            local_cmd = inject_xcodebuild_cas_args(cmd, local_cas, local_dir, is_local=True)
        proc = subprocess.run(local_cmd, shell=True, cwd=local_dir, env=env,
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        dur = int((time.time() - t0) * 1000)
        ok = proc.returncode == 0
        return {
            "id": None,
            "ok": ok,
            "code": "ok" if ok else "nonzero_exit",
            "message": _("在本机执行完（退出码 {code}，{ms} ms）").format(code=str(proc.returncode), ms=dur),
            "offload": {"mode": "local", "reason": "thunderbolt_peer_offline"},
            "result": {
                "host": "local",
                "hostID": "local",
                "exitCode": proc.returncode,
                "durationMs": dur,
                "output": proc.stdout,
                "timedOut": False,
                "truncated": False,
            },
        }

    require_remote_path(local_dir, remote_dir)
    offload_info = {
        "mode": "remote",
        "macID": mac["id"],
        "macName": mac["name"],
        "rdmaActive": bool(mac.get("rdmaActive")),
        "rdmaLinkGbps": mac.get("rdmaLinkGbps"),
        "remotePath": remote_dir,
        "syncDurationMs": 0,
        "pulled": [],
    }
    if not args.no_sync:
        s0 = time.time()
        s_resp = reconcile_workspace(local_dir, mac["id"], remote_dir, direction="auto",
                                     exclude=(reg_entry or {}).get("exclude"), on_conflict="stop")
        if not s_resp.get("ok"):
            s_resp["offload"] = offload_info
            return s_resp
        offload_info["syncDurationMs"] = int((time.time() - s0) * 1000)

    effective_cmd = cmd
    remote_exports = {"TEST_RUNNER_UTERM_REPO_ROOT": remote_dir}
    cas_dir = None
    if args.cas:
        canonical_root = (reg_entry or {}).get("canonicalRoot") or WORKSPACE_DEFAULT_CANONICAL_ROOT
        cas_dir = canonical_root.rstrip("/") + "/.uterm/cas-cache"
        remote_exports.update(cas_env_exports(cas_dir))
        effective_cmd = inject_xcodebuild_cas_args(cmd, cas_dir, remote_dir, is_local=False)
    remote_cmd = wrap_remote_developer_dir(effective_cmd)
    exports = " ".join("%s=%s" % (k, shlex.quote(v)) for k, v in remote_exports.items())
    if cas_dir:
        remote_cmd = "mkdir -p %s && export %s && %s" % (shlex.quote(cas_dir), exports, remote_cmd)
    else:
        remote_cmd = "export %s && %s" % (exports, remote_cmd)

    # 从这里起命令已经交给那台 Mac：不管成败都不再在本机重跑。
    run_resp = send_request(new_request(
        "mac-run",
        mac={"target": mac["id"]},
        path=remote_dir,
        command=remote_cmd,
        timeoutSeconds=args.timeout,
        maxDurationSeconds=args.max_duration,
        maxLines=2000,
        maxBytes=1048576,
    ))
    mark_remote_exit(run_resp)
    if run_resp.get("ok"):
        for item in args.pull or []:
            pr = pull_remote_artifact(mac["id"], remote_dir, local_dir, item)
            if not pr.get("ok"):
                run_resp["ok"] = False
                run_resp["code"] = pr.get("code") or "local_write_failed"
                run_resp["message"] = pr.get("message") or ""
                break
            offload_info["pulled"].append(item)
    run_resp["offload"] = offload_info
    return run_resp


def render_offload_human(response):
    off = response.get("offload") or {}
    res = response.get("result") or {}
    if off.get("mode") == "remote":
        tag = "%s%s" % (off.get("macName"),
                        " (%sG RDMA)" % off["rdmaLinkGbps"] if off.get("rdmaActive") and off.get("rdmaLinkGbps") else "")
    else:
        tag = _("本机")
    head = "-- %s · exit=%s · %s ms" % (human_safe(tag), res.get("exitCode"), res.get("durationMs"))
    out = res.get("output") or ""
    if not response.get("ok") and response.get("message"):
        out = out.rstrip("\n") + "\n" + response["message"]
    return Payload((head + "\n" + out).rstrip("\n"))
