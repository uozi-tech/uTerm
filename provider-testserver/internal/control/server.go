// Package control 是协议的控制面（第 2–5 节、13.5 的交换地址）与网关（每通道一条 WebSocket）。
// 状态全在内存里，进程退出就没了。
package control

import (
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"strings"
	"sync"
	"time"

	"uterm.local/provider-testserver/internal/channel"
)

// Target 是目录里的一个目标（第 4 节）。
type Target struct {
	ID           string         `json:"id"`
	Kind         string         `json:"kind"`
	Name         string         `json:"name"`
	Group        string         `json:"group,omitempty"`
	Detail       string         `json:"detail,omitempty"`
	Privilege    string         `json:"privilege"`
	Features     []string       `json:"features"`
	Availability map[string]any `json:"availability"`
}

func (t Target) has(feature string) bool {
	for _, f := range t.Features {
		if f == feature {
			return true
		}
	}
	return false
}

func (t Target) ready() bool { return t.Availability["state"] == "ready" }

// Links 由端点一侧实现：给会话列出端点、替它回答 ICE、会话结束时断开它的链路。
type Links interface {
	Endpoints(s *Session, kinds []string) []map[string]any
	// AnswerICE 按 ticket 取 secret，回答一次 13.5 的地址交换。
	AnswerICE(ticket, attempt, offer string) (string, error)
	SessionEnded(s *Session)
}

// Config 是控制面的参数。
type Config struct {
	Name        string
	BasePath    string // <base> 的路径前缀，不带结尾的 /
	AutoApprove bool
	AccessTTL   time.Duration
	RefreshTTL  time.Duration
	TicketTTL   time.Duration // 一份连接凭据（与 links 的 ticket）的有效期
	MaxLifetime time.Duration // 5.1 的 maxLifetimeSeconds
	// SessionGrace 是凭据过期后等多久没有续就把会话记为结束（5.2）；13.1 的端点自己断开也是 60 秒。
	SessionGrace time.Duration
	Targets      []Target
	Gateway      bool // 给各通道的 url（走网关）
	// Links 为 nil 时像不认识 links 的老 Provider：请求里的 links 不理，应答里也没有。
	Links Links
}

// Server 是控制面与网关。
type Server struct {
	cfg      Config
	channels *channel.Server
	// PublicBase 是客户端添加的那个 <base>（scheme://host:port + BasePath），监听之后填上。
	PublicBase string

	mu       sync.Mutex
	auths    map[string]*authorization // deviceCode → 申请
	devices  map[string]*device
	pairs    map[string]*tokenPair // accessToken / refreshToken → 那一对
	idem     map[string]*idemEntry
	nonces   map[string]time.Time
	sessions map[string]*Session
	creds    map[string]*credential
	tickets  map[string]*ticketRecord

	targetsMu  sync.RWMutex
	targetList []Target
	stop       chan struct{}
}

// New 建控制面。
func New(cfg Config, channels *channel.Server) *Server {
	if cfg.AccessTTL <= 0 {
		cfg.AccessTTL = 5 * time.Minute
	}
	if cfg.RefreshTTL <= 0 {
		cfg.RefreshTTL = 30 * 24 * time.Hour
	}
	if cfg.TicketTTL <= 0 {
		cfg.TicketTTL = 5 * time.Minute
	}
	if cfg.MaxLifetime <= 0 {
		cfg.MaxLifetime = 15 * time.Minute
	}
	if cfg.SessionGrace <= 0 {
		cfg.SessionGrace = 60 * time.Second
	}
	s := &Server{cfg: cfg, channels: channels, auths: map[string]*authorization{}, devices: map[string]*device{},
		pairs: map[string]*tokenPair{}, idem: map[string]*idemEntry{}, nonces: map[string]time.Time{},
		sessions: map[string]*Session{}, creds: map[string]*credential{}, tickets: map[string]*ticketRecord{},
		targetList: cfg.Targets, stop: make(chan struct{})}
	go s.sweep()
	return s
}

// Targets 是此刻的目录。
func (s *Server) Targets() []Target {
	s.targetsMu.RLock()
	defer s.targetsMu.RUnlock()
	return s.targetList
}

// SetTargets 换掉目录（测试用：模拟权限或 features 变了）。
func (s *Server) SetTargets(targets []Target) {
	s.targetsMu.Lock()
	s.targetList = targets
	s.targetsMu.Unlock()
}

// Close 停掉后台清理。
func (s *Server) Close() { close(s.stop) }

// Handler 是整个 HTTP 面：控制面、批准页、网关。
func (s *Server) Handler() http.Handler {
	mux := http.NewServeMux()
	b := s.cfg.BasePath
	mux.HandleFunc("GET "+b+"/v1/meta", s.meta)
	mux.HandleFunc("POST "+b+"/v1/device/authorizations", s.authorize)
	mux.HandleFunc("POST "+b+"/v1/device/token", s.token)
	mux.HandleFunc("POST "+b+"/v1/device/refresh", s.refresh)
	mux.HandleFunc("DELETE "+b+"/v1/device", s.deleteDevice)
	mux.HandleFunc("GET "+b+"/v1/targets", s.targets)
	mux.HandleFunc("POST "+b+"/v1/targets/{id}/sessions", s.openSession)
	mux.HandleFunc("POST "+b+"/v1/sessions/{id}/renew", s.renewSession)
	mux.HandleFunc("DELETE "+b+"/v1/sessions/{id}", s.endSession)
	mux.HandleFunc("POST "+b+"/v1/sessions/{id}/actions/unlock", s.unlock)
	mux.HandleFunc("POST "+b+"/v1/sessions/{id}/ice", s.ice)
	mux.HandleFunc("GET "+b+"/authorize", s.approvePage)
	mux.HandleFunc("POST "+b+"/authorize", s.approveSubmit)
	mux.HandleFunc("GET "+b+"/v1/gateway/{channel}", s.gateway)
	// 不属于协议：给互通测试从外面掐断连接、看终端还在不在。这个服务只用于测试（见 README）。
	mux.HandleFunc("POST "+b+"/test/drop/{channel}", s.testDrop)
	mux.HandleFunc("GET "+b+"/test/terminals", s.testTerminals)
	return mux
}

func (s *Server) testDrop(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, 200, map[string]any{"dropped": s.channels.Drop(r.PathValue("channel"))})
}

func (s *Server) testTerminals(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, 200, map[string]any{"terminals": s.channels.TerminalIDs()})
}

func (s *Server) meta(w http.ResponseWriter, _ *http.Request) {
	kinds := []string{}
	seen := map[string]bool{}
	for _, t := range s.Targets() {
		if !seen[t.Kind] {
			seen[t.Kind] = true
			kinds = append(kinds, t.Kind)
		}
	}
	writeJSON(w, 200, map[string]any{"name": s.cfg.Name, "protocolVersions": []int{1},
		"transports": []string{"framed-ws-v1"}, "targetKinds": kinds})
}

// apiError 是第 8 节的错误体。
type apiError struct {
	status  int
	code    string
	message string
}

func (e *apiError) Error() string { return e.code }

func fail(status int, code, message string) *apiError {
	return &apiError{status: status, code: code, message: message}
}

var errAuth = fail(401, "DEVICE_AUTH_INVALID", "the request signature or token was not accepted")

func writeError(w http.ResponseWriter, err *apiError) {
	writeJSON(w, err.status, map[string]string{"code": err.code, "message": err.message})
}

func writeJSON(w http.ResponseWriter, status int, value any) {
	body, _ := json.Marshal(value)
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	w.Write(body)
}

func randomToken(n int) string {
	b := make([]byte, n)
	if _, err := rand.Read(b); err != nil {
		panic(err)
	}
	return base64.RawURLEncoding.EncodeToString(b)
}

func rfc3339(t time.Time) string { return t.UTC().Format(time.RFC3339Nano) }

// wsBase 是网关地址的前缀：把 PublicBase 的 http 换成 ws。
func (s *Server) wsBase() string {
	if rest, ok := strings.CutPrefix(s.PublicBase, "https://"); ok {
		return "wss://" + rest
	}
	return "ws://" + strings.TrimPrefix(s.PublicBase, "http://")
}

// sweep 定期清理过期的东西：没有续上的会话记为结束，旧的 nonce、幂等记录、凭据丢掉。
func (s *Server) sweep() {
	ticker := time.NewTicker(250 * time.Millisecond)
	defer ticker.Stop()
	for {
		select {
		case <-s.stop:
			return
		case <-ticker.C:
		}
		now := time.Now()
		var ended []*Session
		s.mu.Lock()
		for key, at := range s.nonces {
			if now.Sub(at) > nonceMemory {
				delete(s.nonces, key)
			}
		}
		for key, e := range s.idem {
			if !e.inProgress && now.Sub(e.at) > idemMemory {
				delete(s.idem, key)
			}
		}
		for key, c := range s.creds {
			if now.After(c.expires) {
				delete(s.creds, key)
			}
		}
		for key, t := range s.tickets {
			if now.After(t.info.ExpiresAt) {
				delete(s.tickets, key)
			}
		}
		for _, sess := range s.sessions {
			if !sess.ended && now.After(sess.ExpiresAt.Add(s.cfg.SessionGrace)) {
				ended = append(ended, s.endLocked(sess))
			}
		}
		s.mu.Unlock()
		s.notifyEnded(ended)
	}
}
