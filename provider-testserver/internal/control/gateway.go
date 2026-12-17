package control

import (
	"net/http"
	"strings"
	"time"

	"github.com/coder/websocket"

	"uterm.local/provider-testserver/internal/msg"
	"uterm.local/provider-testserver/internal/wsmsg"
)

// gateway 是不走链路时每个通道一条的 WebSocket。凭据只在子协议里，服务端选中第一项（5.1）；
// 握手阶段的拒绝用 HTTP 状态码（6.6、7.1）。
func (s *Server) gateway(w http.ResponseWriter, r *http.Request) {
	name := r.PathValue("channel")
	offered := strings.Split(r.Header.Get("Sec-WebSocket-Protocol"), ",")
	cred := strings.TrimSpace(offered[0])
	s.mu.Lock()
	c := s.creds[cred]
	valid := c != nil && !c.session.ended && time.Now().Before(c.expires)
	s.mu.Unlock()
	if !s.cfg.Gateway || !valid {
		http.Error(w, "credential not accepted", http.StatusUnauthorized)
		return
	}
	grant := c.grant
	if t, ok := s.target(grant.Target); !ok {
		http.Error(w, "target gone", http.StatusNotFound)
		return
	} else if !t.ready() {
		http.Error(w, "target unavailable", http.StatusServiceUnavailable)
		return
	}
	release, status := s.channels.Admit(name, grant)
	if status != 0 {
		http.Error(w, http.StatusText(status), status)
		return
	}
	defer release()
	ws, err := websocket.Accept(w, r, &websocket.AcceptOptions{Subprotocols: []string{cred}})
	if err != nil {
		return
	}
	ws.SetReadLimit(4 << 20)
	conn := wsmsg.Wrap(ws)
	// 5.1：一条连接最长开 maxLifetimeSeconds，到点以 4408 lifetime 关闭。
	lifetime := time.AfterFunc(s.cfg.MaxLifetime, func() {
		msg.EndWith(conn, 4408, msg.Unavailable{Code: "client_timeout", Cause: "lifetime"})
	})
	defer lifetime.Stop()
	s.channels.Serve(name, conn, grant)
	conn.Close(1000, "")
}
