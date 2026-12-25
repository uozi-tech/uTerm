#!/usr/bin/env bash
# 起一台隔离的 SSH 主机（容器，只听 127.0.0.1），给 `AgentdSSHLiveTests` 用。主机上的编码工具是假的（`agy acp` 的替身，
# 来自 agent-core 的测试），不登录、不花额度，而且只在登录 shell 的 PATH 里。
#
#   scripts/agentd-ssh-host.sh start <agent-core 源码目录>   # 打印端口；账号 dev / dev
#   scripts/agentd-ssh-host.sh stop
#
#   TEST_RUNNER_UTERM_AGENTD_SSH_PORT=<端口> xcodebuild test-without-building … -only-testing:uTermTests/AgentdSSHLiveTests
set -euo pipefail

cd "$(dirname "$0")/.."
name="uterm-agentd-ssh"
case "${1:-}" in
    stop) docker rm -f "$name" >/dev/null 2>&1 || true; exit 0 ;;
    start) [ -f "${2:-}/cmd/agentd/providers_test.go" ] || { sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; } ;;
    *) sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2 ;;
esac
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cp holder/e2e/sshd/Dockerfile "$work/Dockerfile"
: > "$work/authorized_keys"
docker build -q -t uterm-agentd-ssh "$work" >/dev/null
docker rm -f "$name" >/dev/null 2>&1 || true
docker run -d --rm --name "$name" -p 127.0.0.1::22 uterm-agentd-ssh >/dev/null
arch="$(docker exec "$name" uname -m)"
case "$arch" in x86_64) arch=amd64 ;; *) arch=arm64 ;; esac
(cd "$2" && GOWORK=off GOOS=linux GOARCH="$arch" CGO_ENABLED=0 go test -c -o "$work/fake" ./cmd/agentd)
cat > "$work/agy" <<'EOF'
#!/bin/sh
AGENTD_FAKE_AGY=/tmp/agy.log exec /home/dev/tools/fake '-test.run=^TestAntigravityProcess$'
EOF
# 欢迎语混在输出前面；工具只有登录 shell 找得到。
printf 'echo "Welcome to this host"\n' > "$work/bashrc"
printf '. ~/.bashrc\nexport PATH="$HOME/tools:$PATH"\n' > "$work/profile"
chmod 755 "$work/fake" "$work/agy"
docker exec "$name" mkdir -p /home/dev/tools /home/dev/shop
docker cp -q "$work/fake" "$name:/home/dev/tools/fake"
docker cp -q "$work/agy" "$name:/home/dev/tools/agy"
docker cp -q "$work/bashrc" "$name:/home/dev/.bashrc"
docker cp -q "$work/profile" "$name:/home/dev/.bash_profile"
docker exec "$name" chown -R dev:dev /home/dev
docker port "$name" 22/tcp | sed 's/.*://'
