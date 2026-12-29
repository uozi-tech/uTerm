# ---------------------------------------------------------------------------
# 全局规则文件（~/.claude/CLAUDE.md 等）里的受管段落。Swift 侧 `ComputeDockRulesInstaller` 同一口径：
# - 只给「目录已存在、且装了 uTerm 技能」的工具写，不建目录；
# - 读不了、不是 UTF-8、标记不成对（缺一个或重复）一律不动；
# - 规则文件是符号链接时写到它指向的文件（链接保留），临时文件 + 改名替换；
# - 内容没变不写；退订哨兵在就不自动写。
# 下面几个函数会原样发到另一台 Mac 上执行（`workspace init`），只能用 os / json。
# ---------------------------------------------------------------------------

AGENT_RULES_START = "<!-- uterm-compute-dock -->"
AGENT_RULES_END = "<!-- /uterm-compute-dock -->"
AGENT_RULES_OPTOUT_REL = ".local/bin/.uterm-no-agent-rules"
CLAUDE_SETTINGS_REL = ".claude/settings.json"
CLAUDE_HOOK_COMMAND = "~/.local/bin/utermctl workspace claude-hook"
CLAUDE_HOOK_MARKER = "utermctl workspace claude-hook"
CLAUDE_HOOK_TIMEOUT_SECONDS = 5
# (工具, 必须已存在的配置目录, 装技能的目录, 规则文件)
AGENT_RULE_TARGETS = (
    ("claude", ".claude", ".claude/skills", ".claude/CLAUDE.md"),
    ("antigravity", ".gemini/antigravity", ".gemini/config/skills", ".gemini/GEMINI.md"),
    ("codex", ".codex", ".codex/skills", ".codex/AGENTS.md"),
)

CONTROLLER_AGENT_RULES_BLOCK = "\n".join([
    AGENT_RULES_START,
    "## Thunderbolt 5 RDMA Compute & Storage Dock (uTerm)",
    "",
    "This Mac is paired with a Thunderbolt (RDMA zero-copy) compute & storage Mac via `utermctl` (`~/.local/bin/utermctl` or the `uterm` skill). All compute dock commands **automatically fall back to local execution with 0 errors when unplugged/offline**.",
    "",
    "- **Default for builds & tests**: Run compilation and test commands (`xcodebuild`, `swift build`/`test`, `go build`/`test`, `cargo build`/`test`, `make build`/`test`, `pnpm`/`npm` build & test, etc.) via `utermctl offload -- <command>` by default — do **not** skip offload just because a change looks small or targets a single module/test. Works for any repository under `~/Workspace` (auto delta-syncs to `/Users/Shared/Workspace/<org>/<repo>` and shares `/Users/Shared/Workspace/.uterm/cas-cache`; pass `--pull <rel-path>` to pull artifacts back via RDMA).",
    "- **When to run locally instead**: Only bypass `utermctl offload` when a command requires local-only resources — e.g. local code-signing certificates/Keychain, an attached physical device, a local iOS Simulator / interactive GUI window, or inspecting local-only runtime state.",
    "- **Full XCTest suites**: Use `utermctl shard-test --scheme <Scheme>` to shard test classes 65:35 across the remote + local Mac concurrently using historical timings (`~/.uterm/test-timings.json`).",
    "- **Workspace management**: `utermctl workspace status` / `utermctl workspace init` / `utermctl workspace sync` (if a repository is outside `~/Workspace`, register it once with `utermctl workspace init --remote-path /Users/Shared/Workspace/<org>/<repo>`).",
    "- **Parallel background agent sandboxes**: Use `utermctl workspace spawn-agent --branch <branch> [--command \"<cmd>\"]` to spin up an isolated APFS CoW `git worktree` on the remote Mac without touching the local working tree.",
    "- For full flags & JSON schemas, read the `uterm` skill (`references/compute-dock.md`).",
    AGENT_RULES_END,
])

MOTHERSHIP_AGENT_RULES_BLOCK = "\n".join([
    AGENT_RULES_START,
    "## Thunderbolt 5 RDMA Compute Mother-Ship (uTerm)",
    "",
    "This Mac serves as a Thunderbolt (RDMA zero-copy) compute & storage mother-ship controlled via `uTerm` from a controller Mac or iOS client:",
    "",
    "- **Canonical workspaces & caches**: Mirrored projects live under `/Users/Shared/Workspace/<org>/<repo>`, isolated agent sandboxes under `/Users/Shared/Workspace/.worktrees/`, and the shared Xcode/LLVM CAS compilation cache at `/Users/Shared/Workspace/.uterm/cas-cache`.",
    "- **Accessing the controlling Mac's shared files**: When controlled remotely (`UTERM_SESSION_ID` set), run `utermctl mac shares` and `utermctl mac ls|read|grep|get|put` (see the `uterm` skill `references/mac.md`) to inspect files shared by the controller Mac without SSH.",
    AGENT_RULES_END,
])


def agent_rules_block_state(text):
    """受管段落的状态：absent 没有；single 正好一对、顺序对；malformed 缺一个、重复或颠倒（不动它）。"""
    starts, ends = text.count(AGENT_RULES_START), text.count(AGENT_RULES_END)
    if starts == 0 and ends == 0:
        return "absent"
    if starts == 1 and ends == 1 and text.find(AGENT_RULES_START) < text.find(AGENT_RULES_END):
        return "single"
    return "malformed"


def upsert_managed_agent_rules(existing, block=None):
    """写入或替换受管段落；标记残缺时回 None（调用方不写）。"""
    block = block if block is not None else CONTROLLER_AGENT_RULES_BLOCK
    state = agent_rules_block_state(existing)
    if state == "malformed":
        return None
    if state == "single":
        start_idx = existing.find(AGENT_RULES_START)
        end_after = existing.find(AGENT_RULES_END) + len(AGENT_RULES_END)
        merged = existing[:start_idx] + block + existing[end_after:]
        if not merged.endswith("\n"):
            merged += "\n"
        return merged
    if not existing.strip():
        return block + "\n"
    if existing.endswith("\n\n"):
        sep = ""
    elif existing.endswith("\n"):
        sep = "\n"
    else:
        sep = "\n\n"
    return existing + sep + block + "\n"


def remove_managed_agent_rules(existing):
    """摘掉受管段落（顺带吞掉追加时多出来的一个空行）；标记残缺时回 None。"""
    state = agent_rules_block_state(existing)
    if state == "malformed":
        return None
    if state == "absent":
        return existing
    start_idx = existing.find(AGENT_RULES_START)
    end_after = existing.find(AGENT_RULES_END) + len(AGENT_RULES_END)
    if end_after < len(existing) and existing[end_after] == "\n":
        end_after += 1
    if start_idx >= 2 and existing[start_idx - 2:start_idx] == "\n\n":
        start_idx -= 1
    return existing[:start_idx] + existing[end_after:]


def agent_rule_tool_ready(home_dir, config_rel, skills_rel):
    """这个工具用户在用（配置目录在），而且装了 uTerm 技能（技能目录里有 `uterm` 链接）。"""
    return (os.path.isdir(os.path.join(home_dir, config_rel))
            and os.path.islink(os.path.join(home_dir, skills_rel, "uterm")))


def read_agent_rules_file(path):
    """`(内容, 实际要写的路径)`；不存在且父目录在时回 `("", path)`；不能动时回 `(None, 原因)`。"""
    if not os.path.lexists(path):
        return ("", path) if os.path.isdir(os.path.dirname(path)) else (None, "missing_parent")
    real = os.path.realpath(path)
    if not os.path.isfile(real):
        return None, "not_a_file"
    try:
        with open(real, "rb") as handle:
            raw = handle.read()
    except OSError:
        return None, "unreadable"
    try:
        return raw.decode("utf-8"), real
    except UnicodeDecodeError:
        return None, "not_utf8"


def write_agent_rules_file(real, text):
    tmp = "%s.uterm-tmp-%d" % (real, os.getpid())
    try:
        mode = os.stat(real).st_mode & 0o7777
    except OSError:
        mode = 0o644
    try:
        with open(tmp, "w", encoding="utf-8", newline="") as handle:
            handle.write(text)
            handle.flush()
            os.fsync(handle.fileno())
        os.chmod(tmp, mode)
        os.replace(tmp, real)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def apply_agent_rules(home_dir, enable, block, auto=False, manage_claude_hook=False):
    """启用（写入 / 更新）或停用（摘掉 + 记退订）受管段落。`auto`：自动维护，退订了就什么都不做。"""
    opt_out_path = os.path.join(home_dir, AGENT_RULES_OPTOUT_REL)
    changed, skipped = [], []
    if enable:
        if os.path.lexists(opt_out_path):
            if auto:
                return {"changed": changed, "skipped": skipped, "optedOut": True}
            os.unlink(opt_out_path)
    else:
        os.makedirs(os.path.dirname(opt_out_path), exist_ok=True)
        with open(opt_out_path, "w", encoding="utf-8") as handle:
            handle.write("disabled\n")
    for _tool, config_rel, skills_rel, rules_rel in AGENT_RULE_TARGETS:
        path = os.path.join(home_dir, rules_rel)
        if enable and not agent_rule_tool_ready(home_dir, config_rel, skills_rel):
            continue
        text, real = read_agent_rules_file(path)
        if text is None:
            if os.path.lexists(path):
                skipped.append({"path": path, "reason": real})
            continue
        if enable:
            updated = upsert_managed_agent_rules(text, block)
        elif AGENT_RULES_START in text or AGENT_RULES_END in text:
            updated = remove_managed_agent_rules(text)
        else:
            continue
        if updated is None:
            skipped.append({"path": path, "reason": "malformed"})
            continue
        if updated == text:
            continue
        if not enable and not updated.strip() and not os.path.islink(path):
            os.unlink(path)
        else:
            write_agent_rules_file(real, updated)
        changed.append(path)
    if manage_claude_hook:
        apply_claude_settings_hook(home_dir, enable, changed, skipped)
    return {"changed": changed, "skipped": skipped, "optedOut": not enable}


def _is_managed_claude_hook_entry(entry):
    if not isinstance(entry, dict) or entry.get("matcher") != "Bash":
        return False
    inner = entry.get("hooks")
    if not isinstance(inner, list):
        return False
    return any(
        isinstance(item, dict) and CLAUDE_HOOK_MARKER in str(item.get("command") or "")
        for item in inner
    )


def _managed_claude_hook_entry():
    return {
        "matcher": "Bash",
        "hooks": [{
            "type": "command",
            "command": CLAUDE_HOOK_COMMAND,
            "timeout": CLAUDE_HOOK_TIMEOUT_SECONDS,
        }],
    }


def parse_claude_settings_json(text):
    """返回 `(dict, state)`；无法安全编辑时返回 `(None, 'malformed')`。"""
    if not text.strip():
        return {}, "absent"
    try:
        data = json.loads(text)
    except (ValueError, TypeError):
        return None, "malformed"
    if not isinstance(data, dict):
        return None, "malformed"
    hooks = data.get("hooks")
    if hooks is None:
        return data, "absent"
    if not isinstance(hooks, dict):
        return None, "malformed"
    pre = hooks.get("PreToolUse")
    if pre is None:
        return data, "absent"
    if not isinstance(pre, list):
        return None, "malformed"
    has_managed = any(_is_managed_claude_hook_entry(e) for e in pre)
    return data, ("present" if has_managed else "absent")


def upsert_claude_settings_hook(existing_text):
    """往 ~/.claude/settings.json 写入受管 PreToolUse Hook；已有且一致返回 None（无需重写），损坏返回 False。"""
    data, state = parse_claude_settings_json(existing_text)
    if data is None:
        return False
    desired = _managed_claude_hook_entry()
    hooks = data.get("hooks")
    if hooks is None:
        hooks = {}
        data["hooks"] = hooks
    pre = hooks.get("PreToolUse")
    if pre is None:
        pre = []
        hooks["PreToolUse"] = pre
    managed_indices = [i for i, e in enumerate(pre) if _is_managed_claude_hook_entry(e)]
    if len(managed_indices) == 1 and pre[managed_indices[0]] == desired:
        return None
    new_pre = [e for e in pre if not _is_managed_claude_hook_entry(e)]
    new_pre.append(desired)
    hooks["PreToolUse"] = new_pre
    return json.dumps(data, ensure_ascii=False, indent=2) + "\n"


def remove_claude_settings_hook(existing_text):
    """从 ~/.claude/settings.json 摘除受管 PreToolUse Hook；本来没有返回 None（无需重写），损坏返回 False。"""
    data, state = parse_claude_settings_json(existing_text)
    if data is None:
        return False
    if state != "present":
        return None
    hooks = data.get("hooks") or {}
    pre = [e for e in (hooks.get("PreToolUse") or []) if not _is_managed_claude_hook_entry(e)]
    if pre:
        hooks["PreToolUse"] = pre
    else:
        hooks.pop("PreToolUse", None)
    if hooks:
        data["hooks"] = hooks
    else:
        data.pop("hooks", None)
    return json.dumps(data, ensure_ascii=False, indent=2) + "\n"


def apply_claude_settings_hook(home_dir, enable, changed, skipped):
    """同步维护 ~/.claude/settings.json 里的 PreToolUse Hook（与 Swift ComputeDockRulesInstaller 同口径）。"""
    path = os.path.join(home_dir, CLAUDE_SETTINGS_REL)
    if enable and not agent_rule_tool_ready(home_dir, ".claude", ".claude/skills"):
        return
    if not enable and not os.path.lexists(path):
        return
    text, real = read_agent_rules_file(path)
    if text is None:
        if os.path.lexists(path):
            skipped.append({"path": path, "reason": real})
        return
    updated = upsert_claude_settings_hook(text) if enable else remove_claude_settings_hook(text)
    if updated is False:
        skipped.append({"path": path, "reason": "malformed"})
        return
    if updated is None or updated == text:
        return
    write_agent_rules_file(real, updated)
    changed.append(path)


def resolve_agent_rules_home(allow_in_mock=False):
    explicit = os.environ.get("UTERM_AGENT_RULES_HOME")
    if explicit:
        return os.path.abspath(os.path.expanduser(explicit))
    # 离线自测注入了假 socket 时默认不碰开发机真实家目录。
    if not allow_in_mock and os.environ.get("UTERM_CONTROL_SOCKET"):
        return None
    return os.path.expanduser("~")


def agent_rules_status(home_dir):
    opt_out_path = os.path.join(home_dir, AGENT_RULES_OPTOUT_REL)
    targets = []
    for name, config_rel, skills_rel, rules_rel in AGENT_RULE_TARGETS:
        file_path = os.path.join(home_dir, rules_rel)
        text, _real = read_agent_rules_file(file_path)
        state = agent_rules_block_state(text) if text is not None else None
        item = {
            "tool": name,
            "toolPresent": os.path.isdir(os.path.join(home_dir, config_rel)),
            "skillInstalled": os.path.islink(os.path.join(home_dir, skills_rel, "uterm")),
            "path": file_path,
            "managedBlockActive": state == "single",
            "blockMalformed": state == "malformed",
        }
        if name == "claude":
            settings_path = os.path.join(home_dir, CLAUDE_SETTINGS_REL)
            s_text, _s_real = read_agent_rules_file(settings_path)
            _s_data, s_state = parse_claude_settings_json(s_text) if s_text is not None else (None, None)
            item["settingsPath"] = settings_path
            item["claudeHookActive"] = s_state == "present"
            item["claudeHookMalformed"] = s_state == "malformed"
        targets.append(item)
    return {"optedOut": os.path.lexists(opt_out_path), "optOutPath": opt_out_path, "targets": targets}


def apply_local_agent_rules(home_dir, enable=True, block=CONTROLLER_AGENT_RULES_BLOCK):
    result = apply_agent_rules(home_dir, enable, block, auto=False, manage_claude_hook=True)
    status = agent_rules_status(home_dir)
    status["changed"] = result["changed"]
    status["skipped"] = result["skipped"]
    return status


def rdma_live(macs_list):
    """真的连着一台、且这条连接走通了雷电 RDMA（只是「两边都有 RDMA 端口」不算）。"""
    return any(
        isinstance(m, dict) and (m.get("role") or "host") == "host"
        and m.get("connected") and m.get("rdmaActive")
        for m in (macs_list or [])
    )


def auto_reconcile_rdma_agent_rules(macs_list, home_dir=None):
    """对确实连通过雷电 RDMA 的用户自动维护全局规则文件；没有 RDMA、或退订了的用户零改动。"""
    if not rdma_live(macs_list):
        return False
    target_home = home_dir or resolve_agent_rules_home(allow_in_mock=False)
    if not target_home:
        return False
    try:
        result = apply_agent_rules(target_home, True, CONTROLLER_AGENT_RULES_BLOCK,
                                   auto=True, manage_claude_hook=True)
    except OSError:
        return False
    return not result["optedOut"]


def mothership_agent_rules_script():
    """发到另一台 Mac 上跑的脚本：和本机同一套函数（原样取源码），用 MOTHERSHIP 段落、尊重那边的退订。"""
    names = (agent_rules_block_state, upsert_managed_agent_rules, remove_managed_agent_rules,
             agent_rule_tool_ready, read_agent_rules_file, write_agent_rules_file, apply_agent_rules)
    lines = ["import json", "import os",
             "AGENT_RULES_START = %r" % AGENT_RULES_START,
             "AGENT_RULES_END = %r" % AGENT_RULES_END,
             "AGENT_RULES_OPTOUT_REL = %r" % AGENT_RULES_OPTOUT_REL,
             "AGENT_RULE_TARGETS = %r" % (AGENT_RULE_TARGETS,),
             "CONTROLLER_AGENT_RULES_BLOCK = %r" % MOTHERSHIP_AGENT_RULES_BLOCK,
             "BLOCK = %r" % MOTHERSHIP_AGENT_RULES_BLOCK]
    for function in names:
        lines.append(inspect.getsource(function))
    lines.append("print(json.dumps(apply_agent_rules(os.path.expanduser('~'), True, BLOCK, auto=True)))")
    return "\n".join(lines)


def sync_remote_mothership_agent_rules(mac_id):
    """只在用户显式 `workspace init`、且这条连接确实走着雷电 RDMA 时调用。回 `{"changed": [...], ...}`。"""
    try:
        script = mothership_agent_rules_script()
    except (OSError, TypeError):
        return {"ok": False, "changed": []}
    resp = send_request(new_request("mac-run", mac={"target": mac_id},
                                    command="python3 -c %s" % shlex.quote(script)))
    result = resp.get("result") or {}
    if not resp.get("ok") or result.get("exitCode") != 0:
        return {"ok": False, "changed": []}
    try:
        parsed = json.loads((result.get("output") or "").strip().splitlines()[-1])
    except (ValueError, IndexError):
        return {"ok": False, "changed": []}
    parsed["ok"] = True
    return parsed


_CLAUDE_HOOK_LOCAL_ONLY_MARKERS = (
    "LOCAL_BUILD=1",
    "UTERM_NO_OFFLOAD=1",
    "utermctl",
    "iphoneos",
    "iOS Simulator",
    "platform=iOS,",
    "devicectl",
    "simctl",
    "DerivedDataDevice",
    "-exportArchive",
    "-exportNotarizedApp",
    "codesign",
    "notarytool",
    "stapler",
    "altool",
    "test-without-building",
    "open -a",
    "osascript",
    "launchctl",
    "lsregister",
)

_CLAUDE_HOOK_LOCAL_MAKE_TARGETS = frozenset({
    "offload-build", "shard-test", "test-dock", "archive-dock", "export-app-dock",
    "install", "release", "distribute", "dmg", "notarize", "staple", "publish",
    "clean", "help", "print-version", "print-build",
})

_CLAUDE_HOOK_OFFLOAD_MAKE_EXACT = frozenset({
    "build", "test", "test-fast", "test-mobile", "test-mobile-fast", "check",
    "engine", "mdcore", "holder", "all", "lint", "vet", "bench", "relay-dist",
})

_CLAUDE_HOOK_COMPOUND_BUILD_RE = re.compile(
    r"(?:^|[;&|\n]\s*)"
    r"(?:(?:[A-Za-z_][A-Za-z0-9_]*=[^\s]*|env|nice(?:\s+-n\s+\d+)?|time|xcrun)\s+)*"
    r"(xcodebuild\b|swift\s+(?:build|test)\b|go\s+(?:build|test|vet)\b"
    r"|cargo\s+(?:build|test|check|clippy|bench)\b|pytest\b|vitest\b|jest\b"
    r"|(?:pnpm|npm|yarn|bun)\s+(?:run\s+)?(?:build|test|typecheck|lint)\b"
    r"|make\s+(?:-[A-Za-z0-9]+\s+)*(?:build|test|test-[\w-]+|check|check-[\w-]+|engine|mdcore|holder|all)\b)"
)


def _split_leading_cd(command):
    """若命令形如 `cd <dir> && <rest>`，拆出 `(dir_token, rest)`；否则回 `(None, command)`。"""
    m = re.match(r"^\s*cd\s+((?:'[^']*'|\"[^\"]*\"|\S+))\s*&&\s*(.+)$", command, re.S)
    if not m:
        return None, command.strip()
    raw_dir = m.group(1)
    try:
        parts = shlex.split(raw_dir)
        target = parts[0] if len(parts) == 1 else None
    except ValueError:
        target = None
    if not target:
        return None, command.strip()
    return target, m.group(2).strip()


def _is_simple_single_command(cmd):
    """单条无管道、无重定向、无多步连接、无本机临时路径引用的命令才适合 `updatedInput` 静默包装。"""
    if not cmd or "\n" in cmd or "<<" in cmd:
        return False
    if _SHELL_META_RE.search(cmd):
        return False
    if any(p in cmd for p in ("/private/tmp/", "/tmp/", "/var/folders/")):
        return False
    try:
        tokens = shlex.split(cmd)
    except ValueError:
        return False
    return bool(tokens)


def _strip_command_wrappers(tokens):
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
        if base in ("time", "xcrun"):
            idx += 1
            continue
        return tokens[idx:]
    return []


def _is_simple_offloadable_build_tokens(tokens):
    core = _strip_command_wrappers(tokens)
    if not core:
        return False
    prog = os.path.basename(core[0])
    rest = core[1:]
    if prog == "xcodebuild":
        if any(t in _XCODEBUILD_NO_SETTINGS_FLAGS and t != "clean" for t in rest):
            return False
        if rest == ["clean"] or ("clean" in rest and not any(t in _XCODEBUILD_BUILD_ACTIONS for t in rest)):
            return False
        return True
    if prog == "swift":
        return bool(rest) and rest[0] in ("build", "test")
    if prog == "go":
        return bool(rest) and rest[0] in ("build", "test", "vet")
    if prog == "cargo":
        return bool(rest) and rest[0] in ("build", "test", "check", "clippy", "bench")
    if prog in ("pytest", "vitest", "jest"):
        return True
    if prog in ("pnpm", "npm", "yarn", "bun"):
        if not rest:
            return False
        sub = rest[1] if rest[0] == "run" and len(rest) > 1 else rest[0]
        return sub in ("build", "test", "typecheck", "lint")
    if prog == "make":
        targets = []
        i = 0
        while i < len(rest):
            t = rest[i]
            if t in ("-C", "-f", "-j", "-o", "-W", "-I") and i + 1 < len(rest):
                i += 2
                continue
            if t.startswith("-") or "=" in t:
                i += 1
                continue
            targets.append(t)
            i += 1
        if any(t in _CLAUDE_HOOK_LOCAL_MAKE_TARGETS for t in targets):
            return False
        if not targets:
            return True
        return any(
            t in _CLAUDE_HOOK_OFFLOAD_MAKE_EXACT or t.startswith("test-") or t.startswith("check-")
            for t in targets
        )
    return False


def _is_compound_offloadable_build(cmd):
    stripped = cmd.lstrip()
    # 写文件 / python 内联编辑 heredoc 里可能正好包含测试类名或 xcodebuild 字样，绝不误拦。
    if "<<" in stripped and re.match(r"^(?:[A-Za-z_]\w*=\S+\s+)*(?:cat|python3?|tee|printf)\b", stripped):
        return False
    if re.search(r"\bmake\b[^\n;&|]*\b(offload-build|shard-test|test-dock|archive-dock|export-app-dock)\b", cmd):
        return False
    m = _CLAUDE_HOOK_COMPOUND_BUILD_RE.search(cmd)
    if not m:
        return False
    if m.group(1) == "xcodebuild":
        if any(flag in cmd for flag in ("-version", "-list", "-showsdks", "-showBuildSettings", "-showdestinations", "-help")):
            return False
    return True


def _has_live_uterm_socket():
    explicit = os.environ.get("UTERM_CONTROL_SOCKET")
    if explicit:
        return os.path.exists(explicit)
    return any(probe_socket_path(os.path.expanduser(p)) == "exists" for p in SOCKET_CANDIDATES)


def evaluate_claude_pretool_hook(payload, home_dir=None, discover_mac_fn=None):
    """评估 Claude Code `PreToolUse` 事件；放行返回 None，否则返回 `hookSpecificOutput` 字典。"""
    if not isinstance(payload, dict) or payload.get("tool_name") != "Bash":
        return None
    tool_input = payload.get("tool_input")
    if not isinstance(tool_input, dict):
        return None
    command = tool_input.get("command")
    if not isinstance(command, str) or not command.strip():
        return None
    if os.environ.get("UTERM_COMPUTE_DOCK_HOOK_DISABLE") == "1":
        return None
    resolved_home = home_dir or resolve_agent_rules_home(allow_in_mock=True) or os.path.expanduser("~")
    if os.path.lexists(os.path.join(resolved_home, AGENT_RULES_OPTOUT_REL)):
        return None
    if any(marker in command for marker in _CLAUDE_HOOK_LOCAL_ONLY_MARKERS):
        return None

    cwd = payload.get("cwd") or os.getcwd()
    cd_dir, cmd_body = _split_leading_cd(command)
    if cd_dir:
        expanded_cd = os.path.expanduser(cd_dir)
        target_dir = expanded_cd if os.path.isabs(expanded_cd) else os.path.join(cwd, expanded_cd)
    else:
        target_dir = cwd
    if not os.path.isdir(target_dir):
        return None

    reg_entry, abs_local, remote_dir = resolve_registered_workspace(target_dir)
    if not remote_dir:
        return None

    simple = _is_simple_single_command(cmd_body)
    if simple:
        try:
            tokens = shlex.split(cmd_body)
        except ValueError:
            return None
        if not _is_simple_offloadable_build_tokens(tokens):
            return None
    else:
        if not _is_compound_offloadable_build(cmd_body):
            return None

    preferred = (reg_entry or {}).get("macID")
    if preferred and preferred.lower() in compute_mac_policy()[0]:
        preferred = None
    if discover_mac_fn is not None:
        mac = discover_mac_fn(preferred)
    else:
        if not _has_live_uterm_socket():
            return None
        global _AGENT_RULES_AUTO_DONE
        _AGENT_RULES_AUTO_DONE = True
        mac = discover_compute_mac(preferred)
    if mac is None:
        return None

    mac_name = mac.get("name") or mac.get("id") or "compute Mac"
    if simple:
        if reg_entry:
            reg_root = os.path.realpath(os.path.expanduser(reg_entry["localPath"]))
            rel_sub = os.path.relpath(abs_local, reg_root)
            rel_sub = "" if rel_sub == "." else rel_sub.replace(os.sep, "/")
        else:
            reg_root = abs_local
            rel_sub = ""
        if rel_sub:
            wrapped_cmd = "~/.local/bin/utermctl offload --dir %s -c %s" % (
                shlex.quote(reg_root),
                shlex.quote("cd %s && %s" % (shlex.quote(rel_sub), cmd_body)),
            )
        else:
            wrapped_cmd = "~/.local/bin/utermctl offload --dir %s -- %s" % (
                shlex.quote(reg_root), cmd_body,
            )
        updated_input = dict(tool_input)
        updated_input["command"] = wrapped_cmd
        return {
            "hookSpecificOutput": {
                "hookEventName": "PreToolUse",
                "permissionDecision": "allow",
                "permissionDecisionReason": "Offloaded build/test to %s via uTerm compute dock" % mac_name,
                "updatedInput": updated_input,
            }
        }

    return {
        "hookSpecificOutput": {
            "hookEventName": "PreToolUse",
            "permissionDecision": "deny",
            "permissionDecisionReason": (
                "Compute dock Mac (%s) is online via uTerm. Run build/test commands through "
                "`~/.local/bin/utermctl offload -- <cmd>` (keep local log redirections or pipes "
                "outside `utermctl offload`). If this step genuinely requires local-only resources "
                "(local signing keychain, physical iOS device, local Simulator, or GUI window), "
                "prefix it with `LOCAL_BUILD=1` to run locally."
            ) % mac_name,
        }
    }


def run_claude_pretool_hook():
    try:
        raw = sys.stdin.read()
        if not raw or not raw.strip():
            return 0
        payload = json.loads(raw)
        decision = evaluate_claude_pretool_hook(payload)
        if decision:
            sys.stdout.write(json.dumps(decision, ensure_ascii=False) + "\n")
            sys.stdout.flush()
    except BaseException:      # noqa: BLE001 —— Hook 绝不能挡住用户的正常 Bash 命令
        pass
    return 0


def ensure_local_canonical_symlink(local_dir, canonical_path):
    """非破坏性建立本地规范化软链（例如 `/Users/Shared/Workspace/acme/app -> /Users/alice/Workspace/acme/app`），
    不移动原目录，避免打断正在运行的 IDE 或 Git Worktrees。"""
    if os.path.abspath(local_dir) == os.path.abspath(canonical_path):
        return True, None
    try:
        if os.path.lexists(canonical_path):
            if os.path.realpath(canonical_path) == os.path.realpath(local_dir):
                return True, None
            return False, _("规范路径已存在且指向别的目录：{path}").format(path=canonical_path)
        os.makedirs(os.path.dirname(canonical_path), exist_ok=True)
        os.symlink(local_dir, canonical_path)
        return True, None
    except OSError as exc:
        return False, str(exc)
