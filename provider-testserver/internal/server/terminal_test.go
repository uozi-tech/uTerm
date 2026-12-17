package server

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"uterm.local/provider-testserver/internal/msg"
)

type hello struct {
	T             string
	Terminal      string
	Offset        int64
	End           int64
	DetachSeconds int
}

func startTerminal(t *testing.T, conn msg.Conn, extra map[string]any) hello {
	t.Helper()
	body := map[string]any{"t": "start", "protocol": 1, "cols": 80, "rows": 24}
	for k, v := range extra {
		body[k] = v
	}
	send(t, conn, body)
	var h hello
	readJSON(t, conn, &h)
	if h.T != "hello" {
		t.Fatalf("first message %+v", h)
	}
	return h
}

func TestTerminalRunsCommandAndExits(t *testing.T) {
	s := start(t, nil)
	sess := open(t, authorized(t, s), "shell", []string{"terminal"}, nil)
	conn := gateway(t, sess, "terminal")
	h := startTerminal(t, conn, map[string]any{"command": "echo hello-$((40+2)); exit 3"})
	if h.Offset != 0 || h.End != 0 || h.Terminal == "" || h.DetachSeconds != 30 {
		t.Fatalf("hello %+v", h)
	}
	got := collect(t, conn, 10*time.Second, func(s *stream) bool { return s.text("exit") != nil })
	if !got.has("hello-42") || got.text("exit")["code"] != float64(3) {
		t.Fatalf("output %q, exit %v", got.out.String(), got.text("exit"))
	}
	if _, err := conn.Read(context.Background()); msg.CloseCode(err) != 1000 {
		t.Fatalf("after exit: %v", err)
	}
}

func TestTerminalTypedInputAndResize(t *testing.T) {
	s := start(t, nil)
	sess := open(t, authorized(t, s), "shell", []string{"terminal"}, nil)
	conn := gateway(t, sess, "terminal")
	// 输入可以在 hello 之前发；这里在 hello 之后打字。
	startTerminal(t, conn, nil)
	send(t, conn, map[string]any{"t": "resize", "cols": 101, "rows": 33})
	conn.Write(context.Background(), msg.Message{Binary: true, Data: []byte("stty size; echo typed-$((6*7))\n")})
	got := collect(t, conn, 10*time.Second, func(s *stream) bool { return s.has("typed-42") })
	if !got.has("33 101") {
		t.Fatalf("resize not applied: %q", got.out.String())
	}
}

// 断开后按收到的位置接回：两段拼起来就是整条输出，不缺也不重。
func TestTerminalReattachHasNoGapAndNoDuplicate(t *testing.T) {
	s := start(t, nil)
	d := authorized(t, s)
	sess := open(t, d, "shell", []string{"terminal"}, nil)
	const lines = 3000
	script := fmt.Sprintf(`i=0; while [ $i -lt %d ]; do echo line$i; i=$((i+1)); [ $((i %% 200)) -eq 0 ] && sleep 0.05; done; echo END; sleep 60`, lines)
	first := gateway(t, sess, "terminal")
	h := startTerminal(t, first, map[string]any{"command": script})
	part1 := collect(t, first, 10*time.Second, func(s *stream) bool { return s.has("line300\r\n") })
	first.Close(1000, "")

	second := gateway(t, sess, "terminal")
	h2 := startTerminal(t, second, map[string]any{"terminal": h.Terminal, "from": part1.out.Len()})
	if h2.Terminal != h.Terminal || h2.Offset != int64(part1.out.Len()) {
		t.Fatalf("reattach hello %+v after %d bytes", h2, part1.out.Len())
	}
	part2 := collect(t, second, 20*time.Second, func(s *stream) bool { return s.has("END\r\n") })
	all := part1.out.String() + part2.out.String()
	var want strings.Builder
	for i := range lines {
		fmt.Fprintf(&want, "line%d\r\n", i)
	}
	want.WriteString("END\r\n")
	if !strings.Contains(all, want.String()) || strings.Count(all, "line") != lines {
		t.Fatalf("stitched output is not the exact stream (%d bytes, %d lines)", len(all), strings.Count(all, "line"))
	}
}

// 断开期间的输出超过了留存的量：接回时 hello.offset 大于 from，中间缺一段。
func TestTerminalReattachAfterOverrunReportsGap(t *testing.T) {
	s := start(t, func(c *Config) { c.Channel.TerminalBuffer = 1 << 20 })
	sess := open(t, authorized(t, s), "shell", []string{"terminal"}, nil)
	home := s.Channels.Home()
	first := gateway(t, sess, "terminal")
	h := startTerminal(t, first, map[string]any{"command": `sleep 0.3; head -c 3000000 /dev/zero | tr '\0' a; echo DONE; touch written; sleep 60`})
	first.Close(1000, "")
	waitForFile(t, filepath.Join(home, "written"))

	second := gateway(t, sess, "terminal")
	h2 := startTerminal(t, second, map[string]any{"terminal": h.Terminal, "from": 0})
	if h2.Offset <= 0 || h2.End-h2.Offset != 1<<20 {
		t.Fatalf("hello %+v: want a gap and exactly 1 MiB kept", h2)
	}
	got := collect(t, second, 10*time.Second, func(s *stream) bool { return s.has("DONE") })
	if int64(got.out.Len()) < h2.End-h2.Offset {
		t.Fatalf("got %d bytes, hello promised %d", got.out.Len(), h2.End-h2.Offset)
	}
}

func waitForFile(t *testing.T, path string) {
	t.Helper()
	deadline := time.Now().Add(10 * time.Second)
	for {
		if _, err := os.Stat(path); err == nil {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("%s never appeared", path)
		}
		time.Sleep(20 * time.Millisecond)
	}
}

func TestTerminalSupersededAndGone(t *testing.T) {
	s := start(t, nil)
	sess := open(t, authorized(t, s), "shell", []string{"terminal"}, nil)
	first := gateway(t, sess, "terminal")
	h := startTerminal(t, first, map[string]any{"command": "sleep 60"})

	second := gateway(t, sess, "terminal")
	startTerminal(t, second, map[string]any{"terminal": h.Terminal})
	old := collect(t, first, 5*time.Second, func(s *stream) bool { return false })
	if msg.CloseCode(old.err) != 4409 || old.text("unavailable")["code"] != "superseded" {
		t.Fatalf("old connection: %v %v", old.err, old.texts)
	}

	send(t, second, map[string]any{"t": "terminate"})
	ended := collect(t, second, 10*time.Second, func(s *stream) bool { return s.text("exit") != nil })
	if ended.text("exit") == nil {
		t.Fatal("no exit after terminate")
	}
	third := gateway(t, sess, "terminal")
	send(t, third, map[string]any{"t": "start", "protocol": 1, "cols": 80, "rows": 24, "terminal": h.Terminal})
	gone := collect(t, third, 5*time.Second, func(s *stream) bool { return false })
	if msg.CloseCode(gone.err) != 4404 || gone.text("unavailable")["code"] != "terminal_gone" {
		t.Fatalf("reattach after the end: %v %v", gone.err, gone.texts)
	}
}

// 别的设备凭同一个 terminal 接不到，按不存在回答（10.3）。
func TestTerminalOtherDeviceCannotReattach(t *testing.T) {
	s := start(t, nil)
	sess := open(t, authorized(t, s), "shell", []string{"terminal"}, nil)
	h := startTerminal(t, gateway(t, sess, "terminal"), map[string]any{"command": "sleep 60"})
	other := open(t, authorized(t, s), "shell", []string{"terminal"}, nil)
	conn := gateway(t, other, "terminal")
	send(t, conn, map[string]any{"t": "start", "protocol": 1, "cols": 80, "rows": 24, "terminal": h.Terminal})
	got := collect(t, conn, 5*time.Second, func(s *stream) bool { return false })
	if msg.CloseCode(got.err) != 4404 {
		t.Fatalf("other device: %v", got.err)
	}
}

func TestTerminalBadStart(t *testing.T) {
	s := start(t, nil)
	sess := open(t, authorized(t, s), "shell", []string{"terminal"}, nil)
	conn := gateway(t, sess, "terminal")
	send(t, conn, map[string]any{"t": "start", "protocol": 2, "cols": 80, "rows": 24})
	got := collect(t, conn, 5*time.Second, func(s *stream) bool { return false })
	if msg.CloseCode(got.err) != 4400 || got.text("unavailable")["code"] != "bad_request" {
		t.Fatalf("%v %v", got.err, got.texts)
	}
}

func TestStartMustArriveWithinFiveSeconds(t *testing.T) {
	s := start(t, nil)
	sess := open(t, authorized(t, s), "shell", []string{"exec"}, nil)
	conn := gateway(t, sess, "exec")
	began := time.Now()
	got := collect(t, conn, 10*time.Second, func(s *stream) bool { return false })
	if msg.CloseCode(got.err) != 4400 || time.Since(began) < 4*time.Second {
		t.Fatalf("%v after %s", got.err, time.Since(began))
	}
}

// 断开期间自己结束的终端：剩下的输出与退出码留到期限，接回时补发再发 exit；有人收到过 exit 之后才算不存在。
func TestTerminalThatEndedWhileDetachedIsReplayed(t *testing.T) {
	s := start(t, nil)
	sess := open(t, authorized(t, s), "shell", []string{"terminal"}, nil)
	home := s.Channels.Home()
	first := gateway(t, sess, "terminal")
	h := startTerminal(t, first, map[string]any{"command": "sleep 0.3; echo last-words; touch finished; exit 5"})
	first.Close(1000, "")
	waitForFile(t, filepath.Join(home, "finished"))

	second := gateway(t, sess, "terminal")
	h2 := startTerminal(t, second, map[string]any{"terminal": h.Terminal, "from": 0})
	if h2.Offset != 0 || h2.End == 0 {
		t.Fatalf("hello %+v", h2)
	}
	got := collect(t, second, 10*time.Second, func(s *stream) bool { return s.text("exit") != nil })
	if !got.has("last-words") || got.text("exit")["code"] != float64(5) {
		t.Fatalf("output %q exit %v", got.out.String(), got.text("exit"))
	}
	third := gateway(t, sess, "terminal")
	send(t, third, map[string]any{"t": "start", "protocol": 1, "cols": 80, "rows": 24, "terminal": h.Terminal})
	gone := collect(t, third, 5*time.Second, func(s *stream) bool { return false })
	if msg.CloseCode(gone.err) != 4404 {
		t.Fatalf("after exit was delivered: %v", gone.err)
	}
}

func TestTerminalFailedToStart(t *testing.T) {
	s := start(t, func(c *Config) { c.Channel.Shell = "/no/such/shell" })
	sess := open(t, authorized(t, s), "shell", []string{"terminal"}, nil)
	conn := gateway(t, sess, "terminal")
	send(t, conn, map[string]any{"t": "start", "protocol": 1, "cols": 80, "rows": 24})
	got := collect(t, conn, 5*time.Second, func(s *stream) bool { return false })
	if msg.CloseCode(got.err) != 4500 || got.text("unavailable")["code"] != "terminal_failed" {
		t.Fatalf("%v %v", got.err, got.texts)
	}
}
