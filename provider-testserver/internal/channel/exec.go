package channel

import (
	"context"
	"encoding/json"
	"io"
	"os/exec"
	"syscall"
	"time"

	"uterm.local/provider-testserver/internal/msg"
)

const (
	maxCommand   = 1 << 20
	maxExecInput = 64 * 1024 // 第 12 节没给标准输入的上限，取与输出相同的 64 KiB
)

type execStart struct {
	Protocol int    `json:"protocol"`
	Command  string `json:"command"`
	Cwd      string `json:"cwd"`
	Stdin    bool   `json:"stdin"`
}

// execSignal 是第 12 节 signal 消息认的几个名字。
func execSignal(name string) (syscall.Signal, bool) {
	switch name {
	case "INT":
		return syscall.SIGINT, true
	case "TERM":
		return syscall.SIGTERM, true
	case "KILL":
		return syscall.SIGKILL, true
	case "HUP":
		return syscall.SIGHUP, true
	}
	return 0, false
}

func (s *Server) serveExec(conn msg.Conn, g Grant) {
	m, ok := readStart(conn)
	if !ok {
		return
	}
	var start execStart
	if json.Unmarshal(m.Data, &start) != nil || start.Protocol != 1 || start.Command == "" || len(start.Command) > maxCommand {
		msg.End(conn, 4400, "bad_request", "start needs protocol 1 and a command of at most 1 MiB")
		return
	}
	cmd := exec.Command(s.cfg.Shell, "-c", start.Command)
	cmd.Env = s.cfg.Env
	cmd.Dir = s.cfg.Home
	if start.Cwd != "" {
		cmd.Dir = start.Cwd
	}
	// 自己一个进程组：signal 与断开时的 HUP / KILL 发给整组。
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	out := &execOutput{conn: conn}
	cmd.Stdout = out.stream(1)
	cmd.Stderr = out.stream(2)
	// 命令退出后还有后台进程拿着输出管道时，不为它们无限等。
	cmd.WaitDelay = 2 * time.Second
	var stdin io.WriteCloser
	if start.Stdin {
		var err error
		if stdin, err = cmd.StdinPipe(); err != nil {
			msg.End(conn, 4500, "exec_failed", "")
			return
		}
	}
	if err := cmd.Start(); err != nil {
		s.logf("exec: could not start: %v", err)
		msg.End(conn, 4500, "exec_failed", "the command could not start")
		return
	}
	pid := cmd.Process.Pid
	finished := make(chan struct{})
	defer s.trackProcess(pid, finished)()
	if msg.WriteJSON(context.Background(), conn, map[string]string{"t": "hello"}) != nil {
		killGroup(pid, s.cfg.KillGrace)
		cmd.Wait()
		close(finished)
		return
	}

	go func() {
		defer close(finished)
		err := cmd.Wait()
		// Wait 返回时输出已经全部交给 conn：exit 在它们之后。
		code, signal := exitStatus(cmd.ProcessState, err)
		exit := map[string]any{"t": "exit"}
		if signal != "" {
			exit["signal"] = signal
		} else {
			exit["code"] = code
		}
		if msg.WriteJSON(context.Background(), conn, exit) == nil {
			conn.Close(1000, "")
		}
	}()

	for {
		m, err := conn.Read(context.Background())
		if err != nil {
			break
		}
		if m.Binary && len(m.Data) > maxExecInput {
			msg.End(conn, 4400, "bad_request", "a binary message is at most 64 KiB")
			break
		}
		if m.Binary {
			if stdin != nil {
				_, _ = stdin.Write(m.Data)
			}
			continue
		}
		switch msg.Head(m) {
		case "eof":
			if stdin != nil {
				stdin.Close()
			}
		case "signal":
			var body struct{ Name string }
			if json.Unmarshal(m.Data, &body) == nil {
				if sig, ok := execSignal(body.Name); ok {
					_ = syscall.Kill(-pid, sig)
				}
			}
		}
	}
	// 通道断了：命令接不回来，整组 HUP，5 秒后还在的 KILL。正常结束时进程组已经没了，这一步无害。
	select {
	case <-finished:
	default:
		killGroup(pid, s.cfg.KillGrace)
		<-finished
	}
}

// execOutput 把标准输出与标准错误分流成带来源字节的二进制消息，一条至多 64 KiB。
type execOutput struct {
	conn msg.Conn
}

type execStream struct {
	out    *execOutput
	source byte
}

func (o *execOutput) stream(source byte) io.Writer { return &execStream{out: o, source: source} }

func (s *execStream) Write(p []byte) (int, error) {
	written := 0
	for len(p) > 0 {
		n := min(len(p), 64*1024-1)
		body := append([]byte{s.source}, p[:n]...)
		if err := s.out.conn.Write(context.Background(), msg.Message{Binary: true, Data: body}); err != nil {
			// 连接没了：照常吞掉输出，让命令跑到被 HUP。
			return written + len(p), nil
		}
		written += n
		p = p[n:]
	}
	return written, nil
}
