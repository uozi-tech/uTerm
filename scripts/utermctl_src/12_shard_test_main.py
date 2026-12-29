def discover_xctest_classes(local_dir, target_name, only_filter=None):
    if only_filter:
        return sorted({c.split("/")[-1] for c in only_filter if c.strip()})
    target_dir = os.path.join(local_dir, target_name)
    if not os.path.isdir(target_dir):
        return []
    pat = re.compile(r"\bclass\s+([A-Za-z_][A-Za-z0-9_]*Tests)\s*:")
    classes = set()
    for cur, dirs, files in os.walk(target_dir):
        dirs[:] = [d for d in dirs if d not in WORKSPACE_SKIP_DIRS]
        for fname in files:
            if not fname.endswith(".swift"):
                continue
            try:
                with open(os.path.join(cur, fname), "r", encoding="utf-8", errors="ignore") as f:
                    for m in pat.finditer(f.read()):
                        classes.add(m.group(1))
            except OSError:
                continue
    return sorted(classes)


def partition_test_shards(classes, timing_map, remote_ratio=0.65):
    """按历史耗时 Longest-Processing-Time 贪心装箱，将测试类按 `remote_ratio : (1 - remote_ratio)` 分配到双机。"""
    ratio = min(0.95, max(0.05, float(remote_ratio)))
    weighted = [(cls, max(0.05, float(timing_map.get(cls, 1.0)))) for cls in classes]
    weighted.sort(key=lambda item: (-item[1], item[0]))
    remote_list, local_list = [], []
    remote_load, local_load = 0.0, 0.0
    for cls, cost in weighted:
        # 比较归一化负载：load / target_share
        if (remote_load / ratio) <= (local_load / (1.0 - ratio)):
            remote_list.append(cls)
            remote_load += cost
        else:
            local_list.append(cls)
            local_load += cost
    return sorted(remote_list), sorted(local_list), round(remote_load, 3), round(local_load, 3)


def parse_xctest_output_timings(output):
    suite_re = re.compile(
        r"Test Suite '([^']+Tests)' (passed|failed) at [^\n]+\n\s*Executed (\d+) tests?, with (\d+) failures? [^\n]*in ([0-9.]+) ")
    timings = {}
    executed = 0
    failures = 0
    for m in suite_re.finditer(output or ""):
        cls = m.group(1).split(".")[-1]
        executed += int(m.group(3))
        failures += int(m.group(4))
        timings[cls] = float(m.group(5))
    return timings, executed, failures


def xctest_executed_count(output):
    """这一片实际跑了几个用例：取汇总行 `Executed N tests` 的最大值，和逐条 `Test Case '…' passed/failed` 的条数，
    两者取大（输出只留了尾部，逐条可能不全）。都没有就是 0。"""
    totals = [int(n) for n in re.findall(r"Executed (\d+) tests?,", output or "")]
    cases = len(re.findall(r"Test [Cc]ase '[^']+' (?:passed|failed)", output or ""))
    return max(totals + [cases, 0])


def judge_shard(shard, classes):
    """一片算通过：退出码 0，且（分到了测试类的话）确实跑了用例。0 个用例照样报红。"""
    if not classes:
        return shard
    shard["executedDetected"] = xctest_executed_count(shard.get("output"))
    if shard.get("ok") and shard["executedDetected"] == 0:
        shard["ok"] = False
        shard["error"] = "no_tests_executed"
    return shard


def do_shard_test(args):
    reg_entry, local_dir, remote_dir = resolve_registered_workspace(args.dir)
    classes = discover_xctest_classes(local_dir, args.target, args.only)
    if not classes:
        fail(_("在 {path} 下没有找到任何 XCTestCase 测试类").format(path=os.path.join(local_dir, args.target)))

    timings_path = os.path.join(uterm_state_dir(), "test-timings.json")
    timings = load_json_file(timings_path, {})
    if not isinstance(timings, dict):
        timings = {}
    preferred = wanted_compute_mac(args, reg_entry)
    mac = discover_compute_mac(preferred)
    if mac is not None:
        require_remote_path(local_dir, remote_dir)

    if mac is None and compute_mac_policy()[1]:
        return {"id": None, "ok": False, "code": "connect_failed",
                "message": _("没有可用的算力 Mac，按 compute-macs.json 的设置不在本机执行")}
    if mac is None:
        remote_classes, local_classes = [], list(classes)
        remote_w, local_w = 0.0, sum(float(timings.get(c, 1.0)) for c in classes)
    else:
        remote_classes, local_classes, remote_w, local_w = partition_test_shards(
            classes, timings, args.remote_ratio)

    if args.dry_run:
        return {
            "id": None,
            "ok": True,
            "code": "ok",
            "message": _("分片计划：远端 {rn} 个类（权重 {rw:.2f}s）· 本机 {ln} 个类（权重 {lw:.2f}s）").format(
                rn=len(remote_classes), rw=remote_w, ln=len(local_classes), lw=local_w),
            "shards": {
                "online": mac is not None,
                "macName": (mac or {}).get("name"),
                "remoteRatio": args.remote_ratio,
                "remoteClasses": remote_classes,
                "localClasses": local_classes,
                "remoteWeight": remote_w,
                "localWeight": local_w,
            },
        }

    project = args.project
    if not project:
        projs = sorted(f for f in os.listdir(local_dir) if f.endswith(".xcodeproj"))
        if not projs:
            fail(_("没有找到 .xcodeproj，请用 --project 指定"))
        project = projs[0]

    build_number = os.environ.get("UTERM_BUILD_NUMBER")

    def build_xc_cmd(cls_list, derived_path, cas_dir, worktree_root):
        parts = [
            "xcodebuild", "test",
            "-project", project,
            "-scheme", args.scheme,
            "-destination", args.destination,
            "-derivedDataPath", derived_path,
            "-disableAutomaticPackageResolution",
            "-skipPackageUpdates",
        ]
        if args.configuration:
            parts += ["-configuration", args.configuration]
        if build_number:
            parts.append("UTERM_BUILD_NUMBER=" + build_number)
        if getattr(args, "cas", True) and cas_dir:
            parts += xcode_cas_build_args(cas_dir, worktree_root, derived_path=derived_path)
        for c in cls_list:
            parts.append("-only-testing:%s/%s" % (args.target, c))
        return shlex.join(parts)

    t0 = time.time()
    if mac is not None and remote_classes:
        s_resp = reconcile_workspace(local_dir, mac["id"], remote_dir, direction="auto",
                                     exclude=(reg_entry or {}).get("exclude"), on_conflict="stop")
        if not s_resp.get("ok"):
            return s_resp

    results = {}

    def run_remote_shard():
        if not remote_classes or mac is None:
            results["remote"] = {"ok": True, "exitCode": 0, "durationMs": 0, "output": ""}
            return
        canonical_root = (reg_entry or {}).get("canonicalRoot") or WORKSPACE_DEFAULT_CANONICAL_ROOT
        r_dd = canonical_root.rstrip("/") + "/.uterm/DerivedData-shard"
        use_cas = getattr(args, "cas", True)
        cas_dir = (canonical_root.rstrip("/") + "/.uterm/cas-cache") if use_cas else None
        r_exports = {"TEST_RUNNER_UTERM_REPO_ROOT": remote_dir}
        if use_cas:
            r_exports.update(cas_env_exports(cas_dir))
        exports = " ".join("%s=%s" % (k, shlex.quote(v)) for k, v in r_exports.items())
        xc = wrap_remote_developer_dir(build_xc_cmd(remote_classes, r_dd, cas_dir, remote_dir))
        if use_cas:
            rcmd = "mkdir -p %s && export %s && %s" % (shlex.quote(cas_dir), exports, xc)
        else:
            rcmd = "export %s && %s" % (exports, xc)
        r = send_request(new_request("mac-run", mac={"target": mac["id"]}, path=remote_dir,
                                     command=rcmd, timeoutSeconds=600, maxDurationSeconds=7200,
                                     maxLines=4000, maxBytes=1048576))
        res = r.get("result") or {}
        results["remote"] = {
            "ok": bool(r.get("ok")) and res.get("exitCode") == 0 and not res.get("timedOut"),
            "exitCode": res.get("exitCode"),
            "durationMs": res.get("durationMs", 0),
            "output": res.get("output") or r.get("message") or "",
        }

    def run_local_shard():
        if not local_classes:
            results["local"] = {"ok": True, "exitCode": 0, "durationMs": 0, "output": ""}
            return
        l0 = time.time()
        l_dd = os.path.join(local_dir, "build", "DerivedData-local-shard")
        env = dict(os.environ)
        use_cas = getattr(args, "cas", True)
        local_cas = local_cas_dir() if use_cas else None
        if use_cas:
            os.makedirs(local_cas, exist_ok=True)
            env.update(cas_env_exports(local_cas))
        env["TEST_RUNNER_UTERM_REPO_ROOT"] = local_dir
        proc = subprocess.run(build_xc_cmd(local_classes, l_dd, local_cas, local_dir),
                              shell=True, cwd=local_dir, env=env,
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        results["local"] = {
            "ok": proc.returncode == 0,
            "exitCode": proc.returncode,
            "durationMs": int((time.time() - l0) * 1000),
            "output": proc.stdout,
        }

    t_rem = threading.Thread(target=run_remote_shard)
    t_loc = threading.Thread(target=run_local_shard)
    t_rem.start()
    t_loc.start()
    t_rem.join()
    t_loc.join()
    # 线程里抛了异常就没有结果：按失败算，不能当成通过。
    for side in ("remote", "local"):
        results.setdefault(side, {"ok": False, "exitCode": None, "durationMs": 0, "output": "",
                                  "error": "shard_crashed"})
    judge_shard(results["remote"], remote_classes if mac is not None else [])
    judge_shard(results["local"], local_classes)

    wall_ms = int((time.time() - t0) * 1000)
    r_timings, r_exec, r_fail = parse_xctest_output_timings(results["remote"]["output"])
    l_timings, l_exec, l_fail = parse_xctest_output_timings(results["local"]["output"])
    timings.update(r_timings)
    timings.update(l_timings)
    save_json_atomic(timings_path, timings)

    both_ok = results["remote"]["ok"] and results["local"]["ok"]
    executed = (results["remote"].get("executedDetected") or 0) + (results["local"].get("executedDetected") or 0)
    message = (_("双机分片测试通过：共 {count} 项，总耗时 {wall} ms（远端 {rms} ms ∥ 本机 {lms} ms）") if both_ok
               else _("双机分片测试失败：共 {count} 项（失败 {failed}），总耗时 {wall} ms（远端 {rms} ms ∥ 本机 {lms} ms）"))
    return {
        "id": None,
        "ok": both_ok,
        "code": "ok" if both_ok else "nonzero_exit",
        "message": message.format(count=executed, failed=r_fail + l_fail, wall=wall_ms,
                                  rms=results["remote"]["durationMs"], lms=results["local"]["durationMs"]),
        "shards": {
            "mode": "dual_mac" if (mac is not None and remote_classes) else "local_fallback",
            "macName": (mac or {}).get("name"),
            "wallDurationMs": wall_ms,
            "totalExecuted": executed,
            "totalFailures": r_fail + l_fail,
            "remote": dict(results["remote"], classes=remote_classes, executed=r_exec, failures=r_fail),
            "local": dict(results["local"], classes=local_classes, executed=l_exec, failures=l_fail),
        },
    }


def render_shard_test_human(response):
    sh = response.get("shards") or {}
    lines = [human_safe("-- " + (response.get("message") or ""))]
    for side in ("remote", "local"):
        info = sh.get(side) or {}
        if info and not info.get("ok", True):
            lines.append("== %s FAILED (exit=%s%s) ==" % (
                side, info.get("exitCode"), ", " + info["error"] if info.get("error") else ""))
            lines.append((info.get("output") or "")[-4000:])
    return Payload("\n".join(lines))


def main():
    args = build_parser().parse_args()
    fmt = getattr(args, "format", "json")
    action = resolved_action(args)
    # 传输要打开本地文件、交 fd、收进度、续传、校验，自己走一条路；其余动作一请求一响应。
    if action == "mac-sync" or (action in ("mac-put", "mac-get") and args.recursive):
        try:
            if action == "mac-sync":
                parallel_for(args)
                response = do_mac_sync(args)
            else:
                response = do_mac_tree(args, "down" if action == "mac-get" else "up")
        except SystemExit:
            raise
        except BaseException as raised:      # noqa: BLE001
            response = {"id": None, "ok": False, "code": "local_failure",
                        "message": "%s: %s" % (type(raised).__name__, raised)}
        emit(as_json(response))
        return exit_code_for(response)
    if action in ("sftp-put", "sftp-get", "mac-put", "mac-get"):
        try:
            response = do_put(args) if action.endswith("-put") else do_get(args)
        except SystemExit:
            raise                     # `fail()` 的本地拒绝：消息已经在 stderr 上了
        except BaseException as raised:      # noqa: BLE001
            # 传输路径绝不能吐 traceback：调用方（模型 / 脚本）读的是 JSON + 退出码。
            response = {"id": None, "ok": False, "code": "local_failure",
                        "message": "%s: %s" % (type(raised).__name__, raised)}
        emit(render_transfer(response, fmt))
        return exit_code_for(response)
    if is_screen_leaf(args):
        response = save_screenshot(send_request(make_screen_request(args)), args)
        emit(render(response, fmt, args))
        return exit_code_for(response)
    if action == "provider-add":
        response = add_provider(args)
        emit(render(response, fmt, args))
        return exit_code_for(response)
    if action == "workspace-claude-hook":
        return run_claude_pretool_hook()
    if action.startswith("workspace-") or action in ("offload", "shard-test"):
        try:
            if action.startswith("workspace-"):
                response = do_workspace(args, action)
            elif action == "offload":
                response = do_offload(args)
            else:
                response = do_shard_test(args)
        except SystemExit:
            raise
        except BaseException as raised:      # noqa: BLE001
            response = {"id": None, "ok": False, "code": "local_failure",
                        "message": "%s: %s" % (type(raised).__name__, raised)}
        if fmt != "json" and action == "offload" and isinstance(response.get("result"), dict):
            emit(render_offload_human(response))
        elif fmt != "json" and action == "shard-test" and isinstance(response.get("shards"), dict):
            emit(render_shard_test_human(response))
        else:
            emit(as_json(response))
        return exit_code_for(response)
    request = make_mac_request(args) if action.startswith("mac-") else make_request(args)
    response = send_request(request)
    if action == "macs" and response.get("ok"):
        maybe_auto_reconcile_agent_rules(((response.get("mac") or {}).get("macs")) or [])
    emit(render(response, fmt, args))
    return exit_code_for(response)


if __name__ == "__main__":
    sys.exit(main())
