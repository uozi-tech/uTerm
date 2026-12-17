// Package endpoint 是第 13 节的端点：在 tcp、relay-ws、relay-uterm、ice 上收链路，
// 链路上的每个通道交给和网关同一份的通道代码。
package endpoint

import (
	"crypto/rand"
	"crypto/tls"
	"encoding/base64"
	"errors"
	"io"
	"net"
	"net/http"
	"sync"
	"sync/atomic"
	"time"

	"uterm.local/provider-testserver/internal/channel"
	"uterm.local/provider-testserver/internal/control"
	"uterm.local/provider-testserver/internal/ice"
	"uterm.local/provider-testserver/internal/link"
	"uterm.local/provider-testserver/internal/relayuterm"
	"uterm.local/provider-testserver/internal/relayws"
)

// maxEndpoints 是 13.1 的「endpoints 至多 16 个」。
const maxEndpoints = 16

// Config 选开哪几种走法；空值即关。
type Config struct {
	TCPListen     string   // 例如 ":47320"；空为不开 tcp
	TCPHosts      []string // 写进 endpoints 的地址；空时取本机网卡上的地址
	TCPScope      string   // lan 或 wan，默认 lan
	RelayWSListen string   // 自带 relay-ws 中继的监听地址；空为不开
	TLS           *tls.Config
	RelayUterm    *relayuterm.Config // 不为 nil 时注册到这台 uterm-relay
	ICE           bool
	ICEConfig     ice.Config
	Link          link.Options
	// TicketOnly 让端点只靠 ticket 知道会话的期限（13.1）：不理控制面的续与结束，客户端不发 RENEW 时，
	// 链路在最后知道的期限加 TicketGrace 之后以 4401 断开。
	TicketOnly  bool
	TicketGrace time.Duration // 默认 60 秒
}

// Endpoint 是端点。
type Endpoint struct {
	cfg      Config
	channels *channel.Server
	// Lookup 由 ticket 找会话，控制面建好之后填上。
	Lookup func(ticket string) ([]byte, control.TicketInfo, bool)

	tcp        net.Listener
	tcpPort    int
	hosts      []string
	relayWS    *http.Server
	relayWSURL string
	relay      *relayws.Relay
	selfClient *http.Client
	host       *relayuterm.Host

	mu         sync.Mutex
	links      map[string]map[*link.Link]struct{} // 会话 → 它的链路
	relayToken map[string]string                  // relay-ws 凭据 → 会话
	tokenOf    map[string]string                  // 会话 → relay-ws 凭据

	// Established 数建好（收到并解开第一条传输消息）的链路，测试用它确认「没有产生动作」。
	Established atomic.Int64
}

// Start 开所有选中的走法。
func Start(cfg Config, channels *channel.Server) (*Endpoint, error) {
	if cfg.TCPScope == "" {
		cfg.TCPScope = "lan"
	}
	if cfg.TicketGrace <= 0 {
		cfg.TicketGrace = 60 * time.Second
	}
	e := &Endpoint{cfg: cfg, channels: channels, links: map[string]map[*link.Link]struct{}{},
		relayToken: map[string]string{}, tokenOf: map[string]string{}}
	if cfg.TCPListen != "" {
		ln, err := net.Listen("tcp", cfg.TCPListen)
		if err != nil {
			return nil, err
		}
		e.tcp = ln
		e.tcpPort = ln.Addr().(*net.TCPAddr).Port
		e.hosts = cfg.TCPHosts
		if len(e.hosts) == 0 {
			e.hosts = interfaceAddresses()
		}
		go e.acceptTCP()
	}
	if cfg.RelayWSListen != "" {
		if err := e.startRelayWS(); err != nil {
			e.Close()
			return nil, err
		}
	}
	if cfg.RelayUterm != nil {
		host, err := relayuterm.NewHost(*cfg.RelayUterm, func(c net.Conn) { e.ServeStream(c) })
		if err != nil {
			e.Close()
			return nil, err
		}
		e.host = host
		go host.Run()
	}
	return e, nil
}

// RelayUtermReady 在注册到 uterm-relay 之后关闭；没开 relay-uterm 时为 nil。
func (e *Endpoint) RelayUtermReady() <-chan struct{} {
	if e.host == nil {
		return nil
	}
	return e.host.Ready()
}

// Close 停掉所有走法，断开所有链路（1001：端点在停机）。
func (e *Endpoint) Close() {
	if e.tcp != nil {
		e.tcp.Close()
	}
	if e.relayWS != nil {
		e.relayWS.Close()
	}
	if e.host != nil {
		e.host.Close()
	}
	e.mu.Lock()
	var all []*link.Link
	for _, set := range e.links {
		for l := range set {
			all = append(all, l)
		}
	}
	e.mu.Unlock()
	for _, l := range all {
		l.Close(1001, "endpoint stopping")
	}
}

func (e *Endpoint) acceptTCP() {
	for {
		conn, err := e.tcp.Accept()
		if err != nil {
			return
		}
		go e.ServeStream(conn)
	}
}

func (e *Endpoint) lookup(ticket string) ([]byte, any, bool) {
	secret, info, ok := e.Lookup(ticket)
	if !ok {
		return nil, nil, false
	}
	return secret, newLinkState(info), true
}

// ServeStream 在一条字节流上跑 13.2–13.4。握手不对的一律不作声地断开。
func (e *Endpoint) ServeStream(rw io.ReadWriteCloser) {
	l, err := link.Serve(rw, e.lookup, e.cfg.Link, link.Handlers{Open: e.open, Renew: e.renew})
	if err != nil {
		return
	}
	e.Established.Add(1)
	st := l.Session.(*linkState)
	st.mu.Lock()
	st.l = l
	st.mu.Unlock()
	if e.cfg.TicketOnly {
		st.armDeadline(e.cfg.TicketGrace)
	}
	e.mu.Lock()
	if e.links[st.session] == nil {
		e.links[st.session] = map[*link.Link]struct{}{}
	}
	e.links[st.session][l] = struct{}{}
	e.mu.Unlock()
	<-l.Done()
	st.stop()
	e.mu.Lock()
	delete(e.links[st.session], l)
	if len(e.links[st.session]) == 0 {
		delete(e.links, st.session)
	}
	e.mu.Unlock()
}

// open 处理客户端开的一个通道：判定放不放行（拒绝时 4000 + HTTP 状态码），然后交给通道代码。
func (e *Endpoint) open(name string, ch *link.Channel) {
	st := ch.Session().(*linkState)
	grant := st.currentGrant()
	release, status := e.channels.Admit(name, grant)
	if status != 0 {
		ch.Close(4000+status, "")
		return
	}
	defer release()
	defer st.track(ch, name)()
	ch.Accept()
	e.channels.Serve(name, ch, grant)
	ch.Close(1000, "")
}

// renew 是 RENEW（13.4）：新 ticket 属于同一个会话就换上它的期限与授权，不再允许的通道以 4403 关闭；
// 认不出的忽略，不断开。
func (e *Endpoint) renew(l *link.Link, ticket string) {
	st := l.Session.(*linkState)
	_, info, ok := e.Lookup(ticket)
	if !ok || info.Session != st.session {
		return
	}
	for _, ch := range st.renew(info) {
		ch.Close(4403, "no longer allowed")
	}
	if e.cfg.TicketOnly {
		st.armDeadline(e.cfg.TicketGrace)
	}
}

// SessionEnded 断开属于这个会话的链路（13.1），以 4401 结束。
func (e *Endpoint) SessionEnded(sess *control.Session) {
	if e.cfg.TicketOnly {
		return // 只靠 ticket 知道期限：听不到控制面
	}
	e.mu.Lock()
	var mine []*link.Link
	for l := range e.links[sess.ID] {
		mine = append(mine, l)
	}
	if token := e.tokenOf[sess.ID]; token != "" {
		delete(e.relayToken, token)
		delete(e.tokenOf, sess.ID)
	}
	e.mu.Unlock()
	for _, l := range mine {
		l.Close(4401, "session ended")
	}
}

// Endpoints 列出这个会话能用的走法，只列客户端在 kinds 里说会的。
func (e *Endpoint) Endpoints(sess *control.Session, kinds []string) []map[string]any {
	wanted := map[string]bool{}
	for _, k := range kinds {
		wanted[k] = true
	}
	var out []map[string]any
	add := func(entry map[string]any) {
		if len(out) < maxEndpoints {
			out = append(out, entry)
		}
	}
	if wanted["tcp"] && e.tcp != nil {
		for _, host := range e.hosts {
			add(map[string]any{"kind": "tcp", "scope": e.cfg.TCPScope, "host": host, "port": e.tcpPort})
		}
	}
	if wanted["ice"] && e.cfg.ICE {
		stun := []map[string]any{}
		for _, server := range e.cfg.ICEConfig.STUN {
			if host, port, err := ice.HostPort(server); err == nil {
				stun = append(stun, map[string]any{"host": host, "port": port})
			}
		}
		add(map[string]any{"kind": "ice", "stun": stun})
	}
	if wanted["relay-ws"] && e.relay != nil {
		add(map[string]any{"kind": "relay-ws", "url": e.relayWSURL + "/client", "subprotocols": []string{e.relayTokenFor(sess)}})
	}
	if wanted["relay-uterm"] && e.host != nil {
		// 证书只比会话的有效期略长（13.1）。
		add(e.host.Endpoint(sess.ExpiresAt.Add(5 * time.Minute)))
	}
	return out
}

// AnswerICE 回答一次 ICE 交换（13.5）：按客户端这次用的 ticket 取 secret；连通之后的字节流照常 ServeStream。
func (e *Endpoint) AnswerICE(ticket, attempt, offer string) (string, error) {
	if !e.cfg.ICE {
		return "", errICEOff
	}
	secret, _, ok := e.Lookup(ticket)
	if !ok {
		return "", errors.New("unknown ticket")
	}
	return ice.Answer(e.cfg.ICEConfig, secret, attempt, offer, func(rw io.ReadWriteCloser) { e.ServeStream(rw) })
}

var errICEOff = errors.New("ice is off")

// interfaceAddresses 是本机网卡上的地址，去掉回环与链路本地：13.1 不让客户端连回环。
func interfaceAddresses() []string {
	var out []string
	ifaces, _ := net.Interfaces()
	for _, iface := range ifaces {
		if iface.Flags&net.FlagUp == 0 || iface.Flags&net.FlagLoopback != 0 {
			continue
		}
		addrs, _ := iface.Addrs()
		for _, addr := range addrs {
			ipnet, ok := addr.(*net.IPNet)
			if !ok || ipnet.IP.IsLoopback() || ipnet.IP.IsLinkLocalUnicast() || ipnet.IP.To4() == nil {
				continue
			}
			out = append(out, ipnet.IP.String())
		}
	}
	return out
}

func randomToken() string {
	b := make([]byte, 24)
	if _, err := rand.Read(b); err != nil {
		panic(err)
	}
	return base64.RawURLEncoding.EncodeToString(b)
}
