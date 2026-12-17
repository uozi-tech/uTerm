package channel

import (
	"crypto/rand"
	"encoding/base64"
	"errors"
	"os"
	"os/exec"
	"sync"
	"syscall"
	"time"

	"github.com/creack/pty"
	"golang.org/x/sys/unix"

	"uterm.local/provider-testserver/internal/msg"
)

// ring 留着输出流最近的 cap 个字节：编号 o 的字节在 buf[o % cap]。
type ring struct {
	buf []byte
	end int64 // 输出流的末尾（下一个字节的编号）
}

func (r *ring) start() int64 { return max(0, r.end-int64(len(r.buf))) }

func (r *ring) write(p []byte) {
	size := int64(len(r.buf))
	if int64(len(p)) > size {
		r.end += int64(len(p)) - size
		p = p[int64(len(p))-size:]
	}
	for len(p) > 0 {
		at := r.end % size
		n := copy(r.buf[at:], p)
		p = p[n:]
		r.end += int64(n)
	}
}

// read 取 [from, to) 这一段，调用方保证它还在。
func (r *ring) read(from, to int64) []byte {
	out := make([]byte, 0, to-from)
	size := int64(len(r.buf))
	for from < to {
		at := from % size
		n := min(to-from, size-at)
		out = append(out, r.buf[at:at+n]...)
		from += n
	}
	return out
}

// terminal 是 10.3 里留着等人接回的一个终端。
type terminal struct {
	id    string
	owner string
	cmd   *exec.Cmd
	pty   *os.File

	mu       sync.Mutex
	cond     *sync.Cond
	out      ring
	attached *attachment
	exited   bool
	exitCode int
	signal   string
	detach   *time.Timer
	expired  bool          // 断开后的期限到了（或 detachSeconds 为 0）：不再等人接回
	done     chan struct{} // 进程结束、PTY 关掉之后关闭
	gone     bool          // 已从表里拿掉
}

// attachment 是接在终端上的一条连接，sent 是下一个要发的字节的编号。
type attachment struct {
	conn    msg.Conn
	sent    int64
	stopped bool
}

type terminals struct {
	mu  sync.Mutex
	all map[string]*terminal
}

func newTerminals() *terminals { return &terminals{all: map[string]*terminal{}} }

var errTerminalGone = errors.New("terminal gone")

// find 取一个还活着、归这个账户与设备的终端；别人的按不存在回答。
func (ts *terminals) find(id, owner string) (*terminal, error) {
	ts.mu.Lock()
	defer ts.mu.Unlock()
	t := ts.all[id]
	if t == nil || t.owner != owner {
		return nil, errTerminalGone
	}
	return t, nil
}

func (ts *terminals) remove(t *terminal) {
	ts.mu.Lock()
	delete(ts.all, t.id)
	ts.mu.Unlock()
}

func (ts *terminals) closeAll(grace time.Duration) {
	ts.mu.Lock()
	all := make([]*terminal, 0, len(ts.all))
	for _, t := range ts.all {
		all = append(all, t)
	}
	ts.mu.Unlock()
	for _, t := range all {
		t.kill(grace)
	}
	// 等它们真的结束：之后不再有进程碰主目录、不再有 fd 开着。
	deadline := time.After(grace + 2*time.Second)
	for _, t := range all {
		select {
		case <-t.done:
		case <-deadline:
			return
		}
	}
}

// spawn 起一个新终端。输出泵要等调用方接上连接、发完 hello 之后再 startPump：新开的终端 hello 里两个编号都是 0。
func (ts *terminals) spawn(cmd *exec.Cmd, owner string, cols, rows int, bufferSize int) (*terminal, error) {
	f, err := pty.StartWithSize(cmd, &pty.Winsize{Cols: uint16(cols), Rows: uint16(rows)})
	if err != nil {
		return nil, err
	}
	t := &terminal{id: newTerminalID(), owner: owner, cmd: cmd, pty: f, out: ring{buf: make([]byte, bufferSize)},
		done: make(chan struct{})}
	t.cond = sync.NewCond(&t.mu)
	ts.mu.Lock()
	ts.all[t.id] = t
	ts.mu.Unlock()
	return t, nil
}

func newTerminalID() string {
	b := make([]byte, 16)
	rand.Read(b)
	return base64.RawURLEncoding.EncodeToString(b)
}

// pump 把 PTY 的输出写进环。接着连接时，连接落后超过一整个环就等它：慢的客户端拖慢程序，不丢字节。
func (t *terminal) pump(ts *terminals) {
	defer close(t.done)
	buf := make([]byte, 32*1024)
	for {
		n, err := t.pty.Read(buf)
		if n > 0 {
			t.mu.Lock()
			for t.attached != nil && t.out.end+int64(n)-t.attached.sent > int64(len(t.out.buf)) {
				t.cond.Wait()
			}
			t.out.write(buf[:n])
			t.cond.Broadcast()
			t.mu.Unlock()
		}
		if err != nil {
			break
		}
	}
	waitErr := t.cmd.Wait()
	t.mu.Lock()
	t.pty.Close()
	t.exited = true
	t.exitCode, t.signal = exitStatus(t.cmd.ProcessState, waitErr)
	// 没人接着时，剩下的输出与退出码留到断开的期限到（10.3）；期限已经过了就到此为止。
	if t.attached == nil && t.expired {
		t.forgetLocked(ts)
	}
	t.cond.Broadcast()
	t.mu.Unlock()
}

// forgetLocked 从表里拿掉终端：之后接回答 terminal_gone。调用时持有 t.mu。
func (t *terminal) forgetLocked(ts *terminals) {
	if t.detach != nil {
		t.detach.Stop()
		t.detach = nil
	}
	t.gone = true
	ts.remove(t)
}

// expire 是断开后的期限到了：没结束的结束它，结束了的拿掉。
func (t *terminal) expire(ts *terminals, grace time.Duration) {
	t.mu.Lock()
	defer t.mu.Unlock()
	t.detach = nil
	if t.attached != nil || t.gone {
		return
	}
	t.expired = true
	if t.exited {
		t.forgetLocked(ts)
		return
	}
	go t.kill(grace)
}

// kill 结束终端的整个进程组：先 HUP，grace 之后还在就 KILL。已经结束的不动（进程号可能被别人用了）。
func (t *terminal) kill(grace time.Duration) {
	t.mu.Lock()
	exited := t.exited
	t.mu.Unlock()
	if !exited {
		killGroup(t.cmd.Process.Pid, grace)
	}
}

func killGroup(pid int, grace time.Duration) {
	_ = syscall.Kill(-pid, syscall.SIGHUP)
	time.AfterFunc(grace, func() {
		if syscall.Kill(-pid, 0) == nil {
			_ = syscall.Kill(-pid, syscall.SIGKILL)
		}
	})
}

// exitStatus 把进程的结束方式换成 exit 消息里的 code 或 signal（不带 SIG 前缀的大写名）。
func exitStatus(state *os.ProcessState, waitErr error) (int, string) {
	if state == nil {
		return -1, ""
	}
	if ws, ok := state.Sys().(syscall.WaitStatus); ok && ws.Signaled() {
		name := unix.SignalName(ws.Signal())
		if len(name) > 3 {
			name = name[3:]
		}
		return 0, name
	}
	return state.ExitCode(), ""
}
