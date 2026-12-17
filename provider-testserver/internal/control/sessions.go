package control

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"slices"
	"time"

	"uterm.local/provider-testserver/internal/channel"
)

// Session 是 5.1 打开的一次会话。ID、Account、Device、Secret 定下就不变；其余字段只在持有控制面的锁时读写，
// 外面要用的（端点）经 TicketInfo 拿快照。
type Session struct {
	ID      string
	Account string
	Device  string
	Secret  []byte
	// ExpiresAt 是当前这份凭据与 ticket 的期限。Endpoints 在持有锁时被调，可以读它。
	ExpiresAt time.Time
	// LinkKinds 是客户端在 links.kinds 里列出的走法；没要 links 时为 nil。
	LinkKinds []string

	want     []string
	target   Target
	channels map[string]bool
	ended    bool
}

// grantLocked 是此刻这次会话给通道的授权（快照）。
func (sess *Session) grantLocked() channel.Grant {
	channels := make(map[string]bool, len(sess.channels))
	for k, v := range sess.channels {
		channels[k] = v
	}
	return channel.Grant{Session: sess.ID, Account: sess.Account, Device: sess.Device, Target: sess.target.ID,
		Privilege: sess.target.Privilege, Channels: channels}
}

// credential 是一份网关凭据，带着发它那一刻的授权。
type credential struct {
	session *Session
	expires time.Time
	grant   channel.Grant
}

// TicketInfo 是端点由 ticket 得知的：哪个会话、到什么时候、能开哪些通道。每次续都发新的 ticket（13.1 允许换新），
// 所以端点只看 ticket 就知道期限。
type TicketInfo struct {
	Session   string
	Grant     channel.Grant
	ExpiresAt time.Time
}

type ticketRecord struct {
	session *Session
	info    TicketInfo
}

var allChannels = []string{channel.Screen, channel.Input, channel.Terminal, channel.Files, channel.Exec}

// inputFeatures 是 4 节里属于输入通道的 features。
var inputFeatures = []string{"pointer", "touch", "keyboard", "hardware", "text", "clipboard", "rotate"}

func (s *Server) targets(w http.ResponseWriter, r *http.Request) {
	if _, _, _, err := s.authenticate(r); err != nil {
		writeError(w, err)
		return
	}
	targets := s.Targets()
	if targets == nil {
		targets = []Target{}
	}
	listing, _ := json.Marshal(targets)
	digest := sha256.Sum256(listing)
	revision := hex.EncodeToString(digest[:8])
	etag := `"` + revision + `"`
	w.Header().Set("ETag", etag)
	if r.Header.Get("If-None-Match") == etag {
		w.WriteHeader(http.StatusNotModified)
		return
	}
	writeJSON(w, 200, map[string]any{"revision": revision, "targets": targets})
}

func (s *Server) target(id string) (Target, bool) {
	for _, t := range s.Targets() {
		if t.ID == id {
			return t, true
		}
	}
	return Target{}, false
}

// grantable 是这个目标能给的通道：features 里有、权限够。
func grantable(t Target, name string) bool {
	switch name {
	case channel.Screen, channel.Files:
		return t.has(name)
	case channel.Terminal, channel.Exec:
		return t.has(name) && t.Privilege == "control"
	case channel.Input:
		return t.Privilege == "control" && slices.ContainsFunc(inputFeatures, t.has)
	}
	return false
}

type openRequest struct {
	Want       []string `json:"want"`
	Transports []string `json:"transports"`
	Links      *struct {
		Kinds []string `json:"kinds"`
	} `json:"links"`
}

func (s *Server) openSession(w http.ResponseWriter, r *http.Request) {
	d, _, body, authErr := s.authenticate(r)
	if authErr != nil {
		writeError(w, authErr)
		return
	}
	var req openRequest
	if json.Unmarshal(body, &req) != nil || len(req.Want) == 0 {
		writeError(w, fail(400, "INVALID_REQUEST", "want is required"))
		return
	}
	for _, name := range req.Want {
		if !slices.Contains(allChannels, name) {
			writeError(w, fail(400, "INVALID_REQUEST", "unknown channel in want"))
			return
		}
	}
	if slices.Contains(req.Want, channel.Input) && !slices.Contains(req.Want, channel.Screen) {
		writeError(w, fail(400, "INVALID_REQUEST", "input needs screen"))
		return
	}
	if !slices.Contains(req.Transports, "framed-ws-v1") {
		writeError(w, fail(400, "UNSUPPORTED_TRANSPORT", "this Provider only speaks framed-ws-v1"))
		return
	}
	t, ok := s.target(r.PathValue("id"))
	if !ok {
		writeError(w, fail(404, "TARGET_NOT_FOUND", "no such target"))
		return
	}
	if !t.ready() {
		reason, _ := t.Availability["reason"].(string)
		writeError(w, fail(503, "TARGET_UNAVAILABLE", reason))
		return
	}
	if len(grantedChannels(t, req.Want)) == 0 {
		writeError(w, fail(403, "FORBIDDEN", "none of the wanted channels is available"))
		return
	}
	sess := &Session{ID: randomToken(16), Account: account, Device: d.id, Secret: randomSecret(), want: req.Want, target: t}
	if req.Links != nil && s.cfg.Links != nil {
		sess.LinkKinds = append([]string{}, req.Links.Kinds...)
	}
	s.mu.Lock()
	s.sessions[sess.ID] = sess
	answer, err := s.answerLocked(sess)
	if err != nil {
		// 不走网关，客户端又不会 links：这个 Provider 给不了任何能用的走法。
		s.endLocked(sess)
	}
	s.mu.Unlock()
	if err != nil {
		writeError(w, err)
		return
	}
	writeJSON(w, 201, answer)
}

// grantedChannels 是这个目标此刻能给的、又是客户端要了的通道。
func grantedChannels(t Target, want []string) map[string]bool {
	granted := map[string]bool{}
	for _, name := range want {
		if grantable(t, name) {
			granted[name] = true
		}
	}
	return granted
}

func randomSecret() []byte {
	b := make([]byte, 32)
	if _, err := rand.Read(b); err != nil {
		panic(err)
	}
	return b
}

// answerLocked 按目标此刻的样子重新判定授权，发一份新凭据与新 ticket，拼 5.1 的应答。
// 一条走法都给不出时返回 nil；一个通道都给不了时返回 nil 与 403。
func (s *Server) answerLocked(sess *Session) (map[string]any, *apiError) {
	t, ok := s.target(sess.target.ID)
	if !ok {
		return nil, fail(404, "TARGET_NOT_FOUND", "the target is gone")
	}
	if !t.ready() {
		reason, _ := t.Availability["reason"].(string)
		return nil, fail(503, "TARGET_UNAVAILABLE", reason)
	}
	sess.target, sess.channels = t, grantedChannels(t, sess.want)
	if len(sess.channels) == 0 {
		return nil, fail(403, "FORBIDDEN", "none of the wanted channels is available any more")
	}
	sess.ExpiresAt = time.Now().Add(s.cfg.TicketTTL)
	grant := sess.grantLocked()
	answer := map[string]any{"session": sess.ID, "transport": "framed-ws-v1", "privilege": t.Privilege,
		"expiresAt": rfc3339(sess.ExpiresAt), "maxLifetimeSeconds": int(s.cfg.MaxLifetime / time.Second)}
	if s.cfg.Gateway {
		cred := "c." + randomToken(24)
		s.creds[cred] = &credential{session: sess, expires: sess.ExpiresAt, grant: grant}
		answer["subprotocols"] = []string{cred}
	}
	var links map[string]any
	if sess.LinkKinds != nil {
		if endpoints := s.cfg.Links.Endpoints(sess, sess.LinkKinds); len(endpoints) > 0 {
			ticket := randomToken(18)
			s.tickets[ticket] = &ticketRecord{session: sess, info: TicketInfo{Session: sess.ID, Grant: grant, ExpiresAt: sess.ExpiresAt}}
			links = map[string]any{"ticket": ticket, "secret": base64.StdEncoding.EncodeToString(sess.Secret),
				"endpoints": endpoints}
			answer["links"] = links
		}
	}
	if !s.cfg.Gateway && links == nil {
		return nil, fail(400, "UNSUPPORTED_TRANSPORT", "this target is only reachable over links")
	}
	for name := range sess.channels {
		entry := map[string]any{}
		if s.cfg.Gateway {
			entry["url"] = s.wsBase() + "/v1/gateway/" + name
		}
		if name == channel.Input {
			entry["profile"] = "pointer"
			if t.Kind == "ios-vm" {
				entry["profile"] = "touch"
			}
		}
		answer[name] = entry
	}
	return answer, nil
}

// session 取这台设备的一个还没结束的会话。
func (s *Server) sessionLocked(id, deviceID string) (*Session, *apiError) {
	sess := s.sessions[id]
	if sess == nil || sess.Device != deviceID || sess.ended {
		return nil, fail(404, "SESSION_NOT_FOUND", "no such session")
	}
	return sess, nil
}

func (s *Server) renewSession(w http.ResponseWriter, r *http.Request) {
	d, _, _, authErr := s.authenticate(r)
	if authErr != nil {
		writeError(w, authErr)
		return
	}
	s.mu.Lock()
	sess, err := s.sessionLocked(r.PathValue("id"), d.id)
	if err != nil {
		s.mu.Unlock()
		writeError(w, err)
		return
	}
	// 每次续都重新判定：目标还在、还能用、权限还够。
	answer, apiErr := s.answerLocked(sess)
	var ended []*Session
	if apiErr != nil {
		ended = append(ended, s.endLocked(sess))
	}
	s.mu.Unlock()
	s.notifyEnded(ended)
	if apiErr != nil {
		writeError(w, apiErr)
		return
	}
	writeJSON(w, 200, answer)
}

func (s *Server) endSession(w http.ResponseWriter, r *http.Request) {
	d, _, _, authErr := s.authenticate(r)
	if authErr != nil {
		writeError(w, authErr)
		return
	}
	s.mu.Lock()
	sess := s.sessions[r.PathValue("id")]
	if sess == nil || sess.Device != d.id {
		s.mu.Unlock()
		writeError(w, fail(404, "SESSION_NOT_FOUND", "no such session"))
		return
	}
	var ended []*Session
	if !sess.ended {
		ended = append(ended, s.endLocked(sess))
	}
	s.mu.Unlock()
	s.notifyEnded(ended)
	w.WriteHeader(http.StatusNoContent)
}

func (s *Server) unlock(w http.ResponseWriter, r *http.Request) {
	d, _, _, authErr := s.authenticate(r)
	if authErr != nil {
		writeError(w, authErr)
		return
	}
	s.mu.Lock()
	sess, err := s.sessionLocked(r.PathValue("id"), d.id)
	s.mu.Unlock()
	if err != nil {
		writeError(w, err)
		return
	}
	s.mu.Lock()
	t := sess.target
	s.mu.Unlock()
	if !t.has("unlock") {
		writeError(w, fail(403, "FORBIDDEN", "this target has no unlock"))
		return
	}
	writeJSON(w, 200, map[string]string{"outcome": "skipped", "reason": ""})
}

// ice 是 13.5 的交换地址：把 offer 交给端点，带回它的 answer，至多 8 秒。
func (s *Server) ice(w http.ResponseWriter, r *http.Request) {
	d, _, body, authErr := s.authenticate(r)
	if authErr != nil {
		writeError(w, authErr)
		return
	}
	var req struct {
		Ticket  string `json:"ticket"`
		Attempt string `json:"attempt"`
		Offer   string `json:"offer"`
	}
	if json.Unmarshal(body, &req) != nil || !validAttempt(req.Attempt) || req.Offer == "" || len(req.Offer) > 4096 {
		writeError(w, fail(400, "INVALID_REQUEST", "attempt must be 16-64 visible ASCII characters, offer at most 4096 bytes"))
		return
	}
	s.mu.Lock()
	sess, err := s.sessionLocked(r.PathValue("id"), d.id)
	var ticketOK bool
	if err == nil {
		// 13.5：ticket 是客户端这次用的那一份，要属于这个会话、还没过期；端点按它取 secret。
		t := s.tickets[req.Ticket]
		ticketOK = t != nil && t.session == sess && time.Now().Before(t.info.ExpiresAt)
	}
	s.mu.Unlock()
	if err != nil {
		writeError(w, err)
		return
	}
	if !ticketOK {
		writeError(w, fail(400, "INVALID_REQUEST", "ticket does not belong to this session or has expired"))
		return
	}
	if s.cfg.Links == nil {
		writeError(w, fail(503, "TARGET_UNAVAILABLE", "this target has no endpoint"))
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 8*time.Second)
	defer cancel()
	type result struct {
		answer string
		err    error
	}
	done := make(chan result, 1)
	go func() {
		answer, err := s.cfg.Links.AnswerICE(req.Ticket, req.Attempt, req.Offer)
		done <- result{answer, err}
	}()
	select {
	case res := <-done:
		if res.err != nil {
			writeError(w, fail(503, "TARGET_UNAVAILABLE", "the endpoint did not answer"))
			return
		}
		writeJSON(w, 200, map[string]string{"answer": res.answer})
	case <-ctx.Done():
		writeError(w, fail(503, "TARGET_UNAVAILABLE", "the endpoint did not answer in time"))
	}
}

func validAttempt(a string) bool {
	if len(a) < 16 || len(a) > 64 {
		return false
	}
	for i := 0; i < len(a); i++ {
		if a[i] < 0x21 || a[i] > 0x7e {
			return false
		}
	}
	return true
}

// endLocked 把会话记为结束；调用方在放开锁之后交给 notifyEnded。
func (s *Server) endLocked(sess *Session) *Session {
	sess.ended = true
	for key, c := range s.creds {
		if c.session == sess {
			delete(s.creds, key)
		}
	}
	for key, t := range s.tickets {
		if t.session == sess {
			delete(s.tickets, key)
		}
	}
	return sess
}

// notifyEnded 让端点断开属于这些会话的链路（13.1）。
func (s *Server) notifyEnded(ended []*Session) {
	if s.cfg.Links == nil {
		return
	}
	for _, sess := range ended {
		s.cfg.Links.SessionEnded(sess)
	}
}

// LookupTicket 是端点认 13.2 开头里的 ticket，以及 RENEW 带来的新 ticket：会话还在、这张 ticket 没过期。
func (s *Server) LookupTicket(ticket string) ([]byte, TicketInfo, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	t := s.tickets[ticket]
	if t == nil || t.session.ended || !time.Now().Before(t.info.ExpiresAt) {
		return nil, TicketInfo{}, false
	}
	return t.session.Secret, t.info, true
}

// SessionAlive 说这个会话还在不在（测试用）。
func (s *Server) SessionAlive(id string) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	sess := s.sessions[id]
	return sess != nil && !sess.ended
}
