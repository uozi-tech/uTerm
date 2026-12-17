package server

import (
	"bytes"
	"context"
	"encoding/json"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"

	"uterm.local/provider-testserver/internal/msg"
)

// execRun 收集一条命令的输出：按来源字节分开，直到 exit。
type execRun struct {
	stdout, stderr bytes.Buffer
	exit           map[string]any
	afterExit      bool // exit 之后还有输出：违反「exit 在输出全部发完之后」
	closeCode      int
}

func runExec(t *testing.T, conn msg.Conn, start map[string]any, then func(msg.Conn)) *execRun {
	t.Helper()
	body := map[string]any{"t": "start", "protocol": 1}
	for k, v := range start {
		body[k] = v
	}
	send(t, conn, body)
	var h map[string]any
	readJSON(t, conn, &h)
	if h["t"] != "hello" {
		t.Fatalf("first message %v", h)
	}
	if then != nil {
		then(conn)
	}
	run := &execRun{}
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	for {
		m, err := conn.Read(ctx)
		if err != nil {
			run.closeCode = msg.CloseCode(err)
			return run
		}
		if m.Binary {
			if run.exit != nil {
				run.afterExit = true
			}
			switch m.Data[0] {
			case 1:
				run.stdout.Write(m.Data[1:])
			case 2:
				run.stderr.Write(m.Data[1:])
			default:
				t.Fatalf("unknown source byte %d", m.Data[0])
			}
			continue
		}
		var body map[string]any
		json.Unmarshal(m.Data, &body)
		if body["t"] == "exit" {
			run.exit = body
		}
	}
}

func TestExecSplitsOutputAndExitsAfterIt(t *testing.T) {
	s := start(t, nil)
	sess := open(t, authorized(t, s), "shell", []string{"exec"}, nil)
	run := runExec(t, gateway(t, sess, "exec"), map[string]any{"command": "echo out; echo err >&2; head -c 300000 /dev/zero; exit 7"}, nil)
	if run.stdout.Len() != len("out\n")+300000 || run.stderr.String() != "err\n" {
		t.Fatalf("stdout %d bytes, stderr %q", run.stdout.Len(), run.stderr.String())
	}
	if run.exit["code"] != float64(7) || run.afterExit || run.closeCode != 1000 {
		t.Fatalf("exit %v, output after exit %v, close %d", run.exit, run.afterExit, run.closeCode)
	}
}

func TestExecStdinAndEOF(t *testing.T) {
	s := start(t, nil)
	sess := open(t, authorized(t, s), "shell", []string{"exec"}, nil)
	run := runExec(t, gateway(t, sess, "exec"), map[string]any{"command": "tr a-z A-Z", "stdin": true}, func(c msg.Conn) {
		c.Write(context.Background(), msg.Message{Binary: true, Data: []byte("hello")})
		send(t, c, map[string]string{"t": "eof"})
	})
	if run.stdout.String() != "HELLO" || run.exit["code"] != float64(0) {
		t.Fatalf("stdout %q exit %v", run.stdout.String(), run.exit)
	}
}

func TestExecSignal(t *testing.T) {
	s := start(t, nil)
	sess := open(t, authorized(t, s), "shell", []string{"exec"}, nil)
	run := runExec(t, gateway(t, sess, "exec"), map[string]any{"command": "exec sleep 30"}, func(c msg.Conn) {
		send(t, c, map[string]string{"t": "signal", "name": "TERM"})
	})
	if run.exit["signal"] != "TERM" || run.exit["code"] != nil {
		t.Fatalf("exit %v", run.exit)
	}
}

func TestExecFailedToStart(t *testing.T) {
	s := start(t, nil)
	sess := open(t, authorized(t, s), "shell", []string{"exec"}, nil)
	conn := gateway(t, sess, "exec")
	send(t, conn, map[string]any{"t": "start", "protocol": 1, "command": "true", "cwd": "/no/such/dir"})
	got := collect(t, conn, 5*time.Second, func(s *stream) bool { return false })
	if msg.CloseCode(got.err) != 4500 || got.text("unavailable")["code"] != "exec_failed" {
		t.Fatalf("%v %v", got.err, got.texts)
	}
}

// 连接断开时整个进程组收 HUP：后台的子进程也跟着结束。
func TestExecDisconnectKillsProcessGroup(t *testing.T) {
	s := start(t, nil)
	sess := open(t, authorized(t, s), "shell", []string{"exec"}, nil)
	conn := gateway(t, sess, "exec")
	send(t, conn, map[string]any{"t": "start", "protocol": 1, "command": "sleep 300 & echo $!; wait"})
	got := collect(t, conn, 5*time.Second, func(s *stream) bool { return strings.Contains(s.out.String(), "\n") })
	pid, err := strconv.Atoi(strings.TrimSpace(string(bytes.TrimPrefix(got.out.Bytes(), []byte{1}))))
	if err != nil {
		t.Fatalf("pid from %q: %v", got.out.String(), err)
	}
	if syscall.Kill(pid, 0) != nil {
		t.Fatal("background process is not running")
	}
	conn.Close(1000, "")
	deadline := time.Now().Add(10 * time.Second)
	for syscall.Kill(pid, 0) == nil {
		if time.Now().After(deadline) {
			syscall.Kill(pid, syscall.SIGKILL)
			t.Fatal("the process group survived the disconnect")
		}
		time.Sleep(20 * time.Millisecond)
	}
}

func TestExecNeedsControlPrivilege(t *testing.T) {
	s := start(t, nil)
	_, resp, _ := authorized(t, s).Open("readonly", []string{"exec"}, nil)
	if resp.Status != 403 {
		t.Fatalf("%d %s", resp.Status, resp.Body)
	}
}
