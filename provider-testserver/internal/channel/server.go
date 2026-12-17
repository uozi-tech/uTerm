// Package channel 实现协议第 6、7、10–12 节的各种通道。每个通道只认 msg.Conn，
// 网关的 WebSocket 与链路上的复用通道走的是同一份代码。
package channel

import (
	"context"
	"os"
	"sync"
	"time"

	"uterm.local/provider-testserver/internal/msg"
)

// 通道名，与 5.1 的 want、13.4 的 OPEN 一致。
const (
	Screen   = "screen"
	Input    = "input"
	Terminal = "terminal"
	Files    = "files"
	Exec     = "exec"
)

// startTimeout 是「start 必须握手后 5 秒内到」。
const startTimeout = 5 * time.Second

// Grant 是一次会话给某个通道的授权：谁、在哪个目标上、开得了哪些通道。
type Grant struct {
	Session   string
	Account   string
	Device    string
	Target    string
	Privilege string // view 或 control
	Channels  map[string]bool
}

// owner 是终端归属的键：10.3 的接回只认账户与设备。
func (g Grant) owner() string { return g.Account + "\x00" + g.Target + "\x00" + g.Device }

// Config 是通道的运行参数。
type Config struct {
	Shell          string        // 账户的登录 shell
	Home           string        // 账户的主目录
	FilesRoot      string        // 文件通道限定在这个目录下；空为不限
	SFTPServer     string        // 不空时文件通道接这个 sftp-server 程序，而不是进程内的实现
	TerminalBuffer int           // 每个终端留多少输出，至少 1 MiB
	DetachSeconds  int           // 10.2 的 detachSeconds
	KillGrace      time.Duration // 先 HUP，过这么久还在就 KILL（第 12 节是 5 秒）
	Screen         *Fixture      // 画面回放；nil 时没有画面
	// Env 是终端与命令的基础环境变量（"K=V"），nil 时取本进程的。生产里应当给一份干净的，别把网关自己的环境漏进去。
	Env []string
	// Limits 是每个会话每种通道同时开的上限，超过答 429 / 4429；nil 时用 DefaultLimits。
	Limits map[string]int
	// Logf 记事件（终端起不来之类），可以为 nil。不会带上用户的输入与输出。
	Logf func(format string, args ...any)
}

// DefaultLimits 至少满足 11、12 节的「至少 4 条」「至少 8 条」。
func DefaultLimits() map[string]int {
	return map[string]int{Screen: 1, Input: 1, Terminal: 32, Files: 8, Exec: 16}
}

// Server 持有所有终端与每个会话开着的通道数。
type Server struct {
	cfg       Config
	terminals *terminals

	mu    sync.Mutex
	open  map[string]int                   // 会话 + 通道名 → 开着的路数
	procs map[int]chan struct{}            // 在跑的命令的进程组 → 结束时关闭
	live  map[string]map[msg.Conn]struct{} // 通道名 → 此刻开着的连接（测试用的掐断，见 Drop）
}

// New 建一个通道服务。
func New(cfg Config) *Server {
	if cfg.Shell == "" {
		cfg.Shell = os.Getenv("SHELL")
		if cfg.Shell == "" {
			cfg.Shell = "/bin/sh"
		}
	}
	if cfg.Home == "" {
		cfg.Home, _ = os.UserHomeDir()
	}
	switch {
	case cfg.TerminalBuffer == 0:
		cfg.TerminalBuffer = 8 << 20
	case cfg.TerminalBuffer < 1<<20:
		cfg.TerminalBuffer = 1 << 20 // 10.3：至少 1 MiB
	}
	if cfg.Env == nil {
		cfg.Env = os.Environ()
	}
	if cfg.Limits == nil {
		cfg.Limits = DefaultLimits()
	}
	if cfg.KillGrace <= 0 {
		cfg.KillGrace = 5 * time.Second
	}
	return &Server{cfg: cfg, terminals: newTerminals(), open: map[string]int{}, procs: map[int]chan struct{}{},
		live: map[string]map[msg.Conn]struct{}{}}
}

// Admit 在打开通道之前判定：0 表示放行（随后必须调 release），否则是 HTTP 状态码
// （404 不认识的通道名，403 没有这个通道，429 路数满了）。
func (s *Server) Admit(kind string, g Grant) (release func(), status int) {
	if _, known := s.cfg.Limits[kind]; !known {
		return nil, 404
	}
	if !g.Channels[kind] {
		return nil, 403
	}
	if (kind == Terminal || kind == Exec) && g.Privilege != "control" {
		return nil, 403
	}
	if kind == Screen && s.cfg.Screen == nil {
		return nil, 403
	}
	key := g.Session + "\x00" + kind
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.open[key] >= s.cfg.Limits[kind] {
		return nil, 429
	}
	s.open[key]++
	var once sync.Once
	return func() {
		once.Do(func() {
			s.mu.Lock()
			if s.open[key]--; s.open[key] <= 0 {
				delete(s.open, key)
			}
			s.mu.Unlock()
		})
	}, 0
}

// Serve 在一条已经放行的通道上跑到结束。
func (s *Server) Serve(kind string, conn msg.Conn, g Grant) {
	s.track(kind, conn)
	defer s.untrack(kind, conn)
	switch kind {
	case Terminal:
		s.serveTerminal(conn, g)
	case Exec:
		s.serveExec(conn, g)
	case Files:
		s.serveFiles(conn, g)
	case Screen:
		s.serveScreen(conn)
	case Input:
		s.serveInput(conn)
	default:
		conn.Close(4400, "unknown channel")
	}
}

func (s *Server) track(kind string, conn msg.Conn) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.live[kind] == nil {
		s.live[kind] = map[msg.Conn]struct{}{}
	}
	s.live[kind][conn] = struct{}{}
}

func (s *Server) untrack(kind string, conn msg.Conn) {
	s.mu.Lock()
	defer s.mu.Unlock()
	delete(s.live[kind], conn)
}

// Drop 以 1011 关掉某种通道此刻开着的全部连接，返回关了几条。测试用：模拟连接断了（终端还在，等人接回）。
func (s *Server) Drop(kind string) int {
	s.mu.Lock()
	conns := make([]msg.Conn, 0, len(s.live[kind]))
	for conn := range s.live[kind] {
		conns = append(conns, conn)
	}
	s.mu.Unlock()
	for _, conn := range conns {
		conn.Close(1011, "dropped by the test control")
	}
	return len(conns)
}

// TerminalIDs 是此刻还在（没结束、或结束了还留着等人接回）的终端编号。测试用。
func (s *Server) TerminalIDs() []string {
	s.terminals.mu.Lock()
	defer s.terminals.mu.Unlock()
	ids := make([]string, 0, len(s.terminals.all))
	for id := range s.terminals.all {
		ids = append(ids, id)
	}
	return ids
}

func (s *Server) logf(format string, args ...any) {
	if s.cfg.Logf != nil {
		s.cfg.Logf(format, args...)
	}
}

// Close 结束所有终端。
// 命令同样先 HUP、grace 之后 KILL，并等它们结束。
func (s *Server) Close() {
	s.mu.Lock()
	procs := make(map[int]chan struct{}, len(s.procs))
	for pid, done := range s.procs {
		procs[pid] = done
	}
	s.mu.Unlock()
	for pid := range procs {
		killGroup(pid, s.cfg.KillGrace)
	}
	s.terminals.closeAll(s.cfg.KillGrace)
	deadline := time.After(s.cfg.KillGrace + 2*time.Second)
	for _, done := range procs {
		select {
		case <-done:
		case <-deadline:
			return
		}
	}
}

// trackProcess 记下一个在跑的命令，返回的函数在它结束后调。
func (s *Server) trackProcess(pid int, done chan struct{}) func() {
	s.mu.Lock()
	s.procs[pid] = done
	s.mu.Unlock()
	return func() {
		s.mu.Lock()
		delete(s.procs, pid)
		s.mu.Unlock()
	}
}

// readStart 等第一条消息，必须是 t 为 start 的文本，5 秒内到；不然以 4400 结束并返回 false。
func readStart(conn msg.Conn) (msg.Message, bool) {
	stop := msg.EndAfter(conn, startTimeout, "start did not arrive in time")
	m, err := conn.Read(context.Background())
	if !stop() || err != nil {
		return msg.Message{}, false
	}
	if msg.Head(m) != "start" {
		msg.End(conn, 4400, "bad_request", "the first message must be start")
		return msg.Message{}, false
	}
	return m, true
}

// Home 是账户的主目录。
func (s *Server) Home() string { return s.cfg.Home }
