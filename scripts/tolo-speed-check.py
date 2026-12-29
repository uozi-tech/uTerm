#!/usr/bin/env python3
"""打开 Tolo 窗口要多久：签好名的自检包，真的后台，临时的数据目录，窗口在屏幕外面。

  scripts/tolo-speed-check.py <App> [--steps cold,reopen,stop] [--runs 3] [--data <现成的数据目录>] [--programs <后台程序目录>]

步骤：cold 刚启动后第一次开；warm 启动后先准备好再开；warmstop 准备好、后台又闲置退出后再开；reopen 关掉马上再开；stop 关掉、后台退出后再开；wait 关掉 12 秒再开；live 后台在跑、App 刚启动。
界面要用 TOLO_UI_CHECK=1 编。标识只收 com.uozi.uTermToloSpeed2：登记、撤登记都按标识来，别的 App 会遭殃。"""
import argparse, http.server, json, os, pathlib, plistlib, re, shutil, signal, subprocess, sys, tempfile, threading, time

REGISTER = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
p = argparse.ArgumentParser()
p.add_argument("app"); p.add_argument("--steps", default="cold,reopen,stop"); p.add_argument("--runs", type=int, default=3)
p.add_argument("--data"); p.add_argument("--programs"); p.add_argument("--shell", type=float, default=0.5, help="登录 shell 的启动文件要跑几秒")
p.add_argument("--verbose", action="store_true")
a = p.parse_args()
app = pathlib.Path(a.app).resolve()
if plistlib.loads((app / "Contents/Info.plist").read_bytes())["CFBundleIdentifier"] != "com.uozi.uTermToloSpeed2":
    sys.exit("只测标识是 com.uozi.uTermToloSpeed2 的包")
programs = pathlib.Path(a.programs or app / "Contents/Resources/tolo").resolve()
work = pathlib.Path(tempfile.mkdtemp(prefix="uterm-speed.", dir="/tmp"))  # 数据库 socket 的路径有长度限制，要短。
(work / "home").mkdir()
(work / "home/.zprofile").write_text(f"sleep {a.shell}\n")
data = work / "data"
process = None


def start():
    global process
    if process and process.poll() is None: return
    (data / "address").unlink(missing_ok=True)
    env = {"PATH": "/usr/bin:/bin", "USER": os.environ["USER"], "HOME": str(work / "home"), "CFFIXED_USER_HOME": str(work / "home"), "LANG": "zh_CN.UTF-8", "SHELL": "/bin/zsh"}
    process = subprocess.Popen([programs / "uterm-tolo", "--data", data, "--ports", "28380-28389", "--computer", "check", "--idle-exit", "600"],
                               env=env, stdout=open(work / "log", "a"), stderr=subprocess.STDOUT)


def stop():
    if process and process.poll() is None: process.send_signal(signal.SIGTERM); process.wait(30)


class Driver(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_): pass

    def do_GET(self):
        answer = ""
        if self.path == "/open":
            start()
            while not (data / "address").exists():
                if process.poll() is not None: sys.stderr.write(f"后台没有起来（{process.returncode}）：{(work / 'log').read_text()[-600:]}\n"); os._exit(1)
                time.sleep(0.1)  # 和 ToloLauncher 一样。
            answer = (data / "address").read_text() + "\n" + (data / "data/standalone.key").read_text()
        elif self.path == "/stop": stop()
        elif self.path == "/status": answer = "running" if process and process.poll() is None else ""
        body = answer.encode()
        self.send_response(200); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Driver)
threading.Thread(target=server.serve_forever, daemon=True).start()
subprocess.run([REGISTER, "-f", app], check=True)


def copy():
    shutil.rmtree(data, ignore_errors=True)
    shutil.copytree(a.data, data, symlinks=True, ignore=shutil.ignore_patterns("*.sock", ".s.PGSQL*", "postmaster.pid"))


# 画面上有这些就还不能用；「发送」不在，说明没有输入框。
WAITING = {"加载中", "正在加载消息", "正在重新连接…", "这台电脑没有连上。"}


def read(run, lines):
    """每一步：几毫秒后看得见、几毫秒后一直能用。"""
    steps, shown = [], set()
    for line in lines:
        step, at, what = line.split("\t", 2)
        if what == "window" or not steps or steps[-1]["ended"]: steps.append(dict(step=step, seen=None, usable=None, ended=False)); shown = set()
        now = steps[-1]
        if what.startswith("texts "):
            added, removed = re.fullmatch(r"texts \+(\[.*\]) -(\[.*\])", what, re.S).groups()
            shown = (shown | set(json.loads(added))) - set(json.loads(removed))
            now["seen"] = now["seen"] or int(at)
            if WAITING & shown or "发送" not in shown: now["usable"] = None
            elif now["usable"] is None: now["usable"] = int(at)
        if what in ("painted", "sent"): now[what] = int(at)
        if what == "closed": now["ended"] = True
    for one in steps: print(f"{run}\t{one['step']}\t看得见 {one['seen']} ms\t能用 {one['usable']} ms\t屏幕上有画面 {one.get('painted')} ms", flush=True)


try:
    if not a.data:
        start()  # 先建好数据库：第一次用才有的那几秒不算。
        while process.poll() is None and not (data / "address").exists(): time.sleep(0.1)
        time.sleep(8)
    for run in range(a.runs):
        stop()
        if a.data: copy()  # 每次都像隔了很久才打开：后台还没有这台电脑最近的消息。
        if a.steps.startswith("live"): start(); time.sleep(8)
        lines = subprocess.run([app / "Contents/MacOS/uTerm", "--check-tolo-speed"], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=400, text=True,
                               env={**os.environ, "UTERM_TOLO_SPEED": f"http://127.0.0.1:{server.server_port}", "UTERM_TOLO_STEPS": a.steps}).stdout.splitlines()
        if a.verbose: print("\n".join(lines))
        read(run, lines)
finally:
    stop()
    subprocess.run(["pluginkit", "-r", app / "Contents/Extensions/ToloUI.appex"], stderr=subprocess.DEVNULL)
    subprocess.run([REGISTER, "-u", app], stdout=subprocess.DEVNULL)
    shutil.rmtree(work, ignore_errors=True)
