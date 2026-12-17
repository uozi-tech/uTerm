package channel

import (
	"context"
	"encoding/json"
	"os"
	"os/exec"
	"strings"
	"time"

	"github.com/creack/pty"

	"uterm.local/provider-testserver/internal/msg"
)

const (
	// outputChunk 是一条输出消息的大小，10 节要求不超过 64 KiB。
	outputChunk        = 32 * 1024
	maxTerminalMessage = 64 * 1024
	maxTerminalID      = 128
	maxEnv             = 256
)

type terminalStart struct {
	Protocol int               `json:"protocol"`
	Cols     int               `json:"cols"`
	Rows     int               `json:"rows"`
	Term     string            `json:"term"`
	Terminal string            `json:"terminal"`
	From     *int64            `json:"from"`
	Cwd      string            `json:"cwd"`
	Command  string            `json:"command"`
	Env      map[string]string `json:"env"`
}

type terminalHello struct {
	T             string `json:"t"`
	Terminal      string `json:"terminal"`
	Offset        int64  `json:"offset"`
	End           int64  `json:"end"`
	DetachSeconds int    `json:"detachSeconds"`
}

func validSize(cols, rows int) bool { return cols >= 1 && cols <= 4096 && rows >= 1 && rows <= 4096 }

func (s *Server) serveTerminal(conn msg.Conn, g Grant) {
	m, ok := readStart(conn)
	if !ok {
		return
	}
	var start terminalStart
	if json.Unmarshal(m.Data, &start) != nil || start.Protocol != 1 || !validSize(start.Cols, start.Rows) ||
		len(start.Terminal) > maxTerminalID || len(start.Env) > maxEnv {
		msg.End(conn, 4400, "bad_request", "start needs protocol 1, cols and rows in 1-4096")
		return
	}
	fresh := start.Terminal == ""
	var t *terminal
	if fresh {
		var err error
		t, err = s.terminals.spawn(s.shellCommand(start), g.owner(), start.Cols, start.Rows, s.cfg.TerminalBuffer)
		if err != nil {
			s.logf("terminal: could not start %s: %v", s.cfg.Shell, err)
			msg.End(conn, 4500, "terminal_failed", "the terminal could not start")
			return
		}
	} else {
		found, err := s.terminals.find(start.Terminal, g.owner())
		if err != nil {
			msg.End(conn, 4404, "terminal_gone", "")
			return
		}
		t = found
		t.resize(start.Cols, start.Rows)
	}
	a, hello, ok := t.attach(conn, start.From, s.cfg.DetachSeconds)
	if !ok {
		msg.End(conn, 4404, "terminal_gone", "")
		return
	}
	helloErr := msg.WriteJSON(context.Background(), conn, hello)
	if fresh {
		// hello 发没发出去，泵都要起来：它负责收进程、关 PTY。
		go t.pump(s.terminals)
	}
	if helloErr != nil {
		t.detachConn(a, s.terminals, s.cfg.DetachSeconds, s.cfg.KillGrace)
		return
	}
	go t.send(a, s.terminals)
	for {
		m, err := conn.Read(context.Background())
		if err != nil {
			break
		}
		if m.Binary && len(m.Data) > maxTerminalMessage {
			msg.End(conn, 4400, "bad_request", "a binary message is at most 64 KiB")
			break
		}
		if m.Binary {
			// 原样写进终端；写不进去（程序已经退出）就丢掉，10.3 说断开前没收到的输入不重发。
			_, _ = t.pty.Write(m.Data)
			continue
		}
		switch msg.Head(m) {
		case "resize":
			var r struct{ Cols, Rows int }
			if json.Unmarshal(m.Data, &r) == nil && validSize(r.Cols, r.Rows) {
				t.resize(r.Cols, r.Rows)
			}
		case "terminate":
			t.kill(s.cfg.KillGrace)
		}
	}
	t.detachConn(a, s.terminals, s.cfg.DetachSeconds, s.cfg.KillGrace)
}

// resize 改 PTY 的尺寸。终端结束后 PTY 已经关了，不动它（Fd 与 Close 不能同时碰）。
func (t *terminal) resize(cols, rows int) {
	t.mu.Lock()
	defer t.mu.Unlock()
	if !t.exited {
		_ = pty.Setsize(t.pty, &pty.Winsize{Cols: uint16(cols), Rows: uint16(rows)})
	}
}

// shellCommand 起账户的登录 shell，或由它执行 command。
func (s *Server) shellCommand(start terminalStart) *exec.Cmd {
	args := []string{"-l"}
	if start.Command != "" {
		args = append(args, "-c", start.Command)
	}
	cmd := exec.Command(s.cfg.Shell, args...)
	cmd.Dir = s.cfg.Home
	if info, err := os.Stat(start.Cwd); start.Cwd != "" && err == nil && info.IsDir() {
		cmd.Dir = start.Cwd
	}
	term := start.Term
	if term == "" {
		term = "xterm-256color"
	}
	env := append(append([]string(nil), s.cfg.Env...), "TERM="+term, "HOME="+s.cfg.Home, "SHELL="+s.cfg.Shell)
	for k, v := range start.Env {
		if acceptedEnv(k) {
			env = append(env, k+"="+v)
		}
	}
	cmd.Env = env
	return cmd
}

// acceptedEnv 是 10.1 里「应当收」的那几个变量；其余忽略，不报错。
func acceptedEnv(name string) bool {
	switch name {
	case "LANG", "COLORTERM", "TERM_PROGRAM", "TERM_PROGRAM_VERSION":
		return true
	}
	return strings.HasPrefix(name, "LC_")
}

// attach 把连接接到终端上；已经有连接的，旧的那条以 4409 superseded 结束。
func (t *terminal) attach(conn msg.Conn, from *int64, detachSeconds int) (*attachment, terminalHello, bool) {
	t.mu.Lock()
	defer t.mu.Unlock()
	// 结束了而还没人收到 exit 的照样接得回来：补发剩下的输出，再发 exit。
	if t.gone || t.expired {
		return nil, terminalHello{}, false
	}
	if t.detach != nil {
		t.detach.Stop()
		t.detach = nil
	}
	if old := t.attached; old != nil {
		old.stopped = true
		go msg.End(old.conn, 4409, "superseded", "")
	}
	offset := t.out.start()
	if from != nil {
		offset = min(max(*from, offset), t.out.end)
	}
	a := &attachment{conn: conn, sent: offset}
	t.attached = a
	t.cond.Broadcast()
	return a, terminalHello{T: "hello", Terminal: t.id, Offset: offset, End: t.out.end, DetachSeconds: detachSeconds}, true
}

// send 把输出按编号顺序发给连接；终端结束且输出发完之后发 exit，再以 1000 关闭。
func (t *terminal) send(a *attachment, ts *terminals) {
	for {
		t.mu.Lock()
		for !a.stopped && a.sent >= t.out.end && !t.exited {
			t.cond.Wait()
		}
		if a.stopped {
			t.mu.Unlock()
			return
		}
		if a.sent < t.out.end {
			to := min(t.out.end, a.sent+outputChunk)
			chunk := t.out.read(a.sent, to)
			a.sent = to
			t.cond.Broadcast()
			t.mu.Unlock()
			if a.conn.Write(context.Background(), msg.Message{Binary: true, Data: chunk}) != nil {
				return
			}
			continue
		}
		exit := map[string]any{"t": "exit"}
		if t.signal != "" {
			exit["signal"] = t.signal
		} else {
			exit["code"] = t.exitCode
		}
		t.mu.Unlock()
		if msg.WriteJSON(context.Background(), a.conn, exit) != nil {
			return // 没送到：留着等人接回
		}
		// 有人收到过 exit 了，这个终端才算不存在（10.3）。
		t.mu.Lock()
		t.forgetLocked(ts)
		t.mu.Unlock()
		a.conn.Close(1000, "")
		return
	}
}

// detachConn 是连接断了：留着终端 detachSeconds 秒等人接回，0 就立刻结束它。
func (t *terminal) detachConn(a *attachment, ts *terminals, seconds int, grace time.Duration) {
	t.mu.Lock()
	defer t.mu.Unlock()
	a.stopped = true
	t.cond.Broadcast()
	if t.attached != a {
		return
	}
	t.attached = nil
	if t.gone {
		return
	}
	if seconds == 0 {
		t.expired = true
		if t.exited {
			t.forgetLocked(ts)
		} else {
			go t.kill(grace)
		}
		return
	}
	t.detach = time.AfterFunc(time.Duration(seconds)*time.Second, func() { t.expire(ts, grace) })
}
