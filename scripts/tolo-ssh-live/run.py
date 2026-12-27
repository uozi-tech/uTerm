#!/usr/bin/env python3
"""SSH 主机上的 Tolo 走一遍完整流程（uTermTests 的 ToloSSHLiveTests）：装、开会话、断线、更新、换密钥、移除。

主机是本机一个断网的容器，SSH 经 docker exec 进去，不开端口；后端是 build/tolo 里真的那一套，临时目录；Claude 是假的，不登录、不花额度。
不下载任何东西，不登记后台任务。

  scripts/tolo-ssh-live/run.py <容器镜像> <连接器目录> <更新的连接器目录> <xctestrun>

连接器目录由 tolo 的 tools/embedded-host/build-hosts.sh 生成；第二个要是更新的版本。镜像里要有 sshd、bash。
"""
import os, pathlib, shutil, signal, socket, subprocess as sp, sys, tempfile, threading, time

here = pathlib.Path(__file__).resolve().parent
repo = here.parent.parent
image, first, second, testrun = sys.argv[1], *map(os.path.abspath, sys.argv[2:5])
name = "tolo-ssh-live"
work = pathlib.Path(tempfile.mkdtemp(prefix="tolo-live.", dir="/tmp"))
links = set()
signal.signal(signal.SIGTERM, lambda *_: sys.exit(1)) # 被停下时也收拾干净。

def docker(*args, user="root", **options):
    return sp.run(["docker", "exec", "-i", "-u", user, name, *args], capture_output=True, text=True, **options)

def serve(handler):
    """在 127.0.0.1 上随便一个端口，一条连接一个线程。"""
    listener = socket.create_server(("127.0.0.1", 0))
    def loop():
        while True:
            connection = listener.accept()[0]
            threading.Thread(target=handler, args=(connection,), daemon=True).start()
    threading.Thread(target=loop, daemon=True).start()
    return listener.getsockname()[1]

def ssh(connection):
    process = sp.Popen(["docker", "exec", "-i", name, "/usr/sbin/sshd", "-i", "-o", "PasswordAuthentication=yes", "-o", "UsePAM=no", "-o", "PermitEmptyPasswords=no"],
                       stdin=connection.fileno(), stdout=connection.fileno(), stderr=sp.DEVNULL)
    links.add(process)
    process.wait()
    links.discard(process)
    try: connection.shutdown(socket.SHUT_RDWR)
    except OSError: pass
    connection.close()

def bridge(connection):
    """测试宿主在沙盒里，连不上数据目录里的 socket：替它接。平时由辅助程序做。"""
    target = socket.socket(socket.AF_UNIX)
    target.connect(str(work / "data/run/runtime.sock"))
    def pump(a, b):
        try:
            while data := a.recv(65536): b.sendall(data)
        except OSError: pass
        for one in (a, b):
            try: one.shutdown(socket.SHUT_RDWR)
            except OSError: pass
    threading.Thread(target=pump, args=(target, connection), daemon=True).start()
    pump(connection, target)

def control(connection):
    """测试要做的几件它自己做不了的事。"""
    line = connection.makefile().readline().strip()
    if line == "cut":
        docker("pkill", "-9", "-f", "sshd.*: dev") # 线断了：两头都没有道别。
        for process in list(links): process.kill()
        reply = "ok"
    elif line == "newkey":
        docker("sh", "-c", "rm -f /etc/ssh/ssh_host_*; ssh-keygen -A")
        reply = "ok"
    else:
        reply = docker("sh", "-c", line.removeprefix("sh "), user="dev").stdout
    connection.sendall(reply.encode())
    connection.shutdown(socket.SHUT_RDWR)
    connection.close()

backend = None
status = 1
try:
    sp.run(["docker", "rm", "-f", name], capture_output=True)
    sp.run(["docker", "run", "-d", "--name", name, "--network", "none", "--entrypoint", "sleep", image, "1h"], check=True, capture_output=True)
    setup = "mkdir -p /run/sshd; id dev >/dev/null 2>&1 || useradd -m -s /bin/bash dev; echo dev:dev | chpasswd; ssh-keygen -A >/dev/null; mkdir -p /home/dev/.local/bin /home/dev/work"
    assert docker("sh", "-c", setup).returncode == 0
    machine = {"aarch64": "arm64", "x86_64": "amd64"}[docker("uname", "-m").stdout.strip()]
    (work / "claude").mkdir()
    shutil.copy(here / "fakeclaude.go", work / "claude/main.go")
    (work / "claude/go.mod").write_text("module fakeclaude\n\ngo 1.24\n")
    sp.run(["go", "build", "-o", "claude", "."], cwd=work / "claude", check=True, env={**os.environ, "GOWORK": "off", "GOOS": "linux", "GOARCH": machine, "CGO_ENABLED": "0"})
    sp.run(["docker", "cp", "-q", str(work / "claude/claude"), f"{name}:/home/dev/.local/bin/claude"], check=True)
    # 欢迎语混在输出前面；Claude 只有登录 shell 找得到。
    docker("sh", "-c", """printf 'echo "Welcome to this host"\\n' > /home/dev/.bashrc; printf '. ~/.bashrc\\nexport PATH="$HOME/.local/bin:$PATH"\\n' > /home/dev/.bash_profile; chown -R dev /home/dev""")

    (work / "home").mkdir()
    backend = sp.Popen([str(repo / "build/tolo/uterm-tolo"), "--data", str(work / "data"), "--ports", "28370-28379", "--computer", "这台 Mac"],
                       env={"CFFIXED_USER_HOME": str(work / "home"), "PATH": "/usr/bin:/bin", "USER": os.environ["USER"]}, stdout=open(work / "log", "w"), stderr=sp.STDOUT)
    for _ in range(600):
        if (work / "data/address").exists(): break
        time.sleep(0.1)
    ports = {"SSH": serve(ssh), "RUNTIME": serve(bridge), "CONTROL": serve(control)}
    values = {**{f"TOLO_LIVE_{key}": str(port) for key, port in ports.items()}, "TOLO_LIVE_ORIGIN": (work / "data/address").read_text(),
              "TOLO_LIVE_KEY": (work / "data/data/standalone.key").read_text(), "TOLO_LIVE_FIRST": first, "TOLO_LIVE_SECOND": second}
    environment = {**os.environ, "TEST_RUNNER_UTERM_REPO_ROOT": str(repo), **{"TEST_RUNNER_" + key: value for key, value in values.items()}}
    status = sp.run(["xcodebuild", "test-without-building", "-xctestrun", testrun, "-destination", "platform=macOS,arch=arm64",
                     "-only-testing:uTermTests/ToloSSHLiveTests"], env=environment, stdout=open(repo / "build/tolo-live.log", "w"), stderr=sp.STDOUT).returncode
    for line in open(repo / "build/tolo-live.log", errors="replace"):
        if line.startswith(("Test Case", "[tolo-live]")) or ": error:" in line or "Executed" in line: print(line.rstrip())
finally:
    if status and os.environ.get("KEEP_LOGS"):
        print(docker("sh", "-c", "tail -20 ~/.tolo-connect/connector.log", user="dev").stdout[-3000:])
        print((work / "data/logs/tolo-server.log").read_text()[-2000:])
    if backend:
        backend.terminate()
        backend.wait(40)
    sp.run(["docker", "rm", "-f", name], capture_output=True)
    shutil.rmtree(work, ignore_errors=True)
sys.exit(status)
