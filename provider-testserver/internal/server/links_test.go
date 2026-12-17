package server

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"sync"
	"testing"
	"time"

	"uterm.local/provider-testserver/internal/client"
	"uterm.local/provider-testserver/internal/ice"
	"uterm.local/provider-testserver/internal/link"
	"uterm.local/provider-testserver/internal/msg"
	"uterm.local/provider-testserver/internal/relayuterm"
)

var linkKinds = []string{"tcp", "ice", "relay-ws", "relay-uterm"}

// withLinks 开 tcp（只在回环上，测试里直接连）、relay-ws、ice（带回环候选）。
func withLinks(c *Config) {
	c.Endpoint.TCPListen = "127.0.0.1:0"
	c.Endpoint.TCPHosts = []string{"127.0.0.1"}
	c.Endpoint.RelayWSListen = "127.0.0.1:0"
	c.Endpoint.ICE = true
	c.Endpoint.ICEConfig = ice.Config{LoopbackOnly: true}
}

var testICE = ice.Config{LoopbackOnly: true}

func dialLink(t *testing.T, d *client.Device, sess *client.Session, kind string) *link.Link {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	l, err := sess.DialLink(ctx, d, kind, link.Options{}, testICE)
	if err != nil {
		t.Fatalf("%s link: %v", kind, err)
	}
	t.Cleanup(func() { l.Close(1000, "") })
	return l
}

func openChannel(t *testing.T, l *link.Link, name string) msg.Conn {
	t.Helper()
	ch, err := l.Open(name)
	if err != nil {
		t.Fatalf("open %s: %v", name, err)
	}
	return ch
}

// exerciseLink 在一条链路上跑终端与命令：同一份通道代码，经链路照样能用。
func exerciseLink(t *testing.T, l *link.Link) {
	t.Helper()
	term := openChannel(t, l, "terminal")
	startTerminal(t, term, map[string]any{"command": "echo over-the-link; exit 0"})
	got := collect(t, term, 10*time.Second, func(s *stream) bool { return s.text("exit") != nil })
	if !got.has("over-the-link") {
		t.Fatalf("terminal output %q", got.out.String())
	}
	run := runExec(t, openChannel(t, l, "exec"), map[string]any{"command": "head -c 2000000 /dev/zero"}, nil)
	if run.stdout.Len() != 2000000 || run.exit["code"] != float64(0) || run.afterExit {
		t.Fatalf("exec over the link: %d bytes, exit %v", run.stdout.Len(), run.exit)
	}
}

func TestLinkOverTCP(t *testing.T) {
	s := start(t, withLinks)
	d := authorized(t, s)
	sess := open(t, d, "shell", []string{"terminal", "exec"}, linkKinds)
	exerciseLink(t, dialLink(t, d, sess, "tcp"))
}

func TestLinkOverRelayWS(t *testing.T) {
	s := start(t, withLinks)
	d := authorized(t, s)
	sess := open(t, d, "shell", []string{"terminal", "exec"}, linkKinds)
	exerciseLink(t, dialLink(t, d, sess, "relay-ws"))
}

func TestLinkOverICE(t *testing.T) {
	s := start(t, withLinks)
	d := authorized(t, s)
	sess := open(t, d, "shell", []string{"terminal", "exec"}, linkKinds)
	exerciseLink(t, dialLink(t, d, sess, "ice"))
}

func TestLinkOverUtermRelay(t *testing.T) {
	config := startUtermRelay(t)
	s := start(t, func(c *Config) { c.Endpoint.RelayUterm = &config })
	select {
	case <-s.Endpoint.RelayUtermReady():
	case <-time.After(10 * time.Second):
		t.Fatal("endpoint did not register on the relay")
	}
	d := authorized(t, s)
	sess := open(t, d, "shell", []string{"terminal", "exec"}, []string{"relay-uterm"})
	exerciseLink(t, dialLink(t, d, sess, "relay-uterm"))
}

// startUtermRelay 编一个真的 uterm-relay（仓库里的 relay/），在回环上跑起来，返回它的配置。
func startUtermRelay(t *testing.T) relayuterm.Config {
	t.Helper()
	dir := t.TempDir()
	binary := filepath.Join(dir, "uterm-relay")
	build := exec.Command("go", "build", "-o", binary, "./cmd/uterm-relay")
	build.Dir = filepath.Join("..", "..", "..", "relay")
	build.Env = append(os.Environ(), "GOWORK=off")
	if out, err := build.CombinedOutput(); err != nil {
		t.Fatalf("building uterm-relay: %v\n%s", err, out)
	}
	probe, _ := net.Listen("tcp", "127.0.0.1:0")
	port := probe.Addr().(*net.TCPAddr).Port
	probe.Close()
	env := append(os.Environ(), "RELAY_DATA="+filepath.Join(dir, "data"), "RELAY_LISTEN=127.0.0.1:"+strconv.Itoa(port),
		"RELAY_PUBLIC_HOST=127.0.0.1", "RELAY_PUBLIC_PORT="+strconv.Itoa(port), "RELAY_RATE_PER_IP=0")
	serve := exec.Command(binary, "serve")
	serve.Env = env
	if err := serve.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { serve.Process.Kill(); serve.Wait() })
	deadline := time.Now().Add(10 * time.Second)
	for {
		status := exec.Command(binary, "status")
		status.Env = env
		if status.Run() == nil {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("uterm-relay did not come up")
		}
		time.Sleep(50 * time.Millisecond)
	}
	cfgCmd := exec.Command(binary, "config")
	cfgCmd.Env = env
	out, err := cfgCmd.Output()
	if err != nil {
		t.Fatal(err)
	}
	var config relayuterm.Config
	if err := json.Unmarshal(out, &config); err != nil {
		t.Fatal(err)
	}
	return config
}

// 终端在网关上开、在链路上接回：接回只认账户与设备，不管走哪条路。
func TestTerminalReattachAcrossTransports(t *testing.T) {
	s := start(t, withLinks)
	d := authorized(t, s)
	sess := open(t, d, "shell", []string{"terminal"}, linkKinds)
	first := gateway(t, sess, "terminal")
	h := startTerminal(t, first, map[string]any{"command": "echo before; read x; echo after-$x; sleep 60"})
	part := collect(t, first, 5*time.Second, func(s *stream) bool { return s.has("before\r\n") })
	first.Close(1000, "")
	term := openChannel(t, dialLink(t, d, sess, "tcp"), "terminal")
	h2 := startTerminal(t, term, map[string]any{"terminal": h.Terminal, "from": part.out.Len()})
	if h2.Offset != int64(part.out.Len()) {
		t.Fatalf("hello %+v", h2)
	}
	term.Write(context.Background(), msg.Message{Binary: true, Data: []byte("x1\n")})
	got := collect(t, term, 5*time.Second, func(s *stream) bool { return s.has("after-x1") })
	if bytes.Contains(got.out.Bytes(), []byte("before")) {
		t.Fatal("the reattached stream repeated output")
	}
}

func TestOldProviderGivesNoLinks(t *testing.T) {
	s := start(t, func(c *Config) { withLinks(c); c.NoLinks = true })
	sess := open(t, authorized(t, s), "shell", []string{"terminal"}, linkKinds)
	if sess.Links != nil || sess.URL("terminal") == "" {
		t.Fatalf("answer %+v", sess)
	}
}

func TestLinksOnlyWithoutGateway(t *testing.T) {
	s := start(t, func(c *Config) { withLinks(c); c.Control.Gateway = false })
	d := authorized(t, s)
	sess := open(t, d, "shell", []string{"terminal"}, []string{"tcp"})
	if sess.Links == nil || sess.URL("terminal") != "" || sess.Subprotocols != nil || sess.Channels["terminal"] == nil {
		t.Fatalf("answer %+v", sess)
	}
	for _, ep := range sess.Links.Endpoints {
		if ep["kind"] != "tcp" {
			t.Fatalf("endpoint of a kind the client did not ask for: %v", ep)
		}
	}
	// 客户端不会 links，又没有网关：给不出能用的走法。
	if _, resp, _ := d.Open("shell", []string{"terminal"}, nil); resp.Status != 400 || resp.Code() != "UNSUPPORTED_TRANSPORT" {
		t.Fatalf("%d %s", resp.Status, resp.Body)
	}
}

func TestEndingSessionClosesItsLinks(t *testing.T) {
	s := start(t, withLinks)
	d := authorized(t, s)
	sess := open(t, d, "shell", []string{"terminal"}, linkKinds)
	l := dialLink(t, d, sess, "tcp")
	openChannel(t, l, "terminal")
	if resp, _ := d.Authed("DELETE", "/v1/sessions/"+sess.Session, nil); resp.Status != 204 {
		t.Fatal(resp.Status)
	}
	select {
	case <-l.Done():
	case <-time.After(5 * time.Second):
		t.Fatal("link stayed up after the session ended")
	}
	if msg.CloseCode(l.Err()) != 4401 {
		t.Fatalf("link ended with %v", l.Err())
	}
}

func TestLinkRefusesChannelNotGranted(t *testing.T) {
	s := start(t, withLinks)
	d := authorized(t, s)
	sess := open(t, d, "shell", []string{"terminal"}, linkKinds)
	l := dialLink(t, d, sess, "tcp")
	if _, err := l.Open("exec"); msg.CloseCode(err) != 4403 {
		t.Fatalf("exec not in want: %v", err)
	}
}

// recordingConn 记下客户端写出的字节，用来重放第一条握手消息。
type recordingConn struct {
	net.Conn
	mu  sync.Mutex
	out bytes.Buffer
}

func (r *recordingConn) Write(p []byte) (int, error) {
	r.mu.Lock()
	r.out.Write(p)
	r.mu.Unlock()
	return r.Conn.Write(p)
}

// 录下的开头与第一条握手消息重放给端点：它回第二条握手消息，但等不到能解开的传输消息，不建链路、不开任何通道。
func TestEndpointIgnoresReplayedHandshake(t *testing.T) {
	s := start(t, withLinks)
	d := authorized(t, s)
	sess := open(t, d, "shell", []string{"terminal"}, linkKinds)
	var address string
	for _, ep := range sess.Links.Endpoints {
		if ep["kind"] == "tcp" {
			address = net.JoinHostPort(ep["host"].(string), strconv.Itoa(int(ep["port"].(float64))))
		}
	}
	raw, err := net.Dial("tcp", address)
	if err != nil {
		t.Fatal(err)
	}
	rec := &recordingConn{Conn: raw}
	secret := mustSecret(t, sess)
	genuine, err := link.Dial(rec, sess.Links.Ticket, secret, link.Options{})
	if err != nil {
		t.Fatal(err)
	}
	openChannel(t, genuine, "terminal")
	rec.mu.Lock()
	head := len(link.Opening(sess.Links.Ticket)) + 2 + 48
	captured := append([]byte(nil), rec.out.Bytes()[:head]...)
	rec.mu.Unlock()
	before := s.Endpoint.Established.Load()

	replay, err := net.Dial("tcp", address)
	if err != nil {
		t.Fatal(err)
	}
	defer replay.Close()
	replay.Write(captured)
	replay.Write([]byte{0, 40})
	replay.Write(make([]byte, 40))
	replay.SetReadDeadline(time.Now().Add(10 * time.Second))
	answer, _ := io.ReadAll(replay)
	if len(answer) == 0 || len(answer) > 2+48 {
		t.Fatalf("endpoint answered %d bytes; want only the second handshake message", len(answer))
	}
	if s.Endpoint.Established.Load() != before {
		t.Fatal("the replay established a link")
	}
}

func mustSecret(t *testing.T, sess *client.Session) []byte {
	t.Helper()
	var raw []byte
	if err := json.Unmarshal([]byte(strconv.Quote(sess.Links.Secret)), &raw); err != nil || len(raw) != 32 {
		t.Fatalf("secret: %v", err)
	}
	return raw
}

func TestLinkUnknownChannelName(t *testing.T) {
	s := start(t, withLinks)
	d := authorized(t, s)
	l := dialLink(t, d, open(t, d, "shell", []string{"terminal"}, linkKinds), "tcp")
	if _, err := l.Open("printer"); msg.CloseCode(err) != 4404 {
		t.Fatalf("unknown channel name: %v", err)
	}
}

// 续会话拿到的新 ticket 经 RENEW 交给端点；目标不再给某个通道时，开着的那个以 4403 关闭。
func TestRenewRevokesChannelsNoLongerAllowed(t *testing.T) {
	s := start(t, withLinks)
	d := authorized(t, s)
	sess := open(t, d, "shell", []string{"terminal", "exec"}, linkKinds)
	l := dialLink(t, d, sess, "tcp")
	term := openChannel(t, l, "terminal")
	startTerminal(t, term, map[string]any{"command": "sleep 60"})
	exec := openChannel(t, l, "exec")
	send(t, exec, map[string]any{"t": "start", "protocol": 1, "command": "sleep 60"})
	var hello map[string]any
	readJSON(t, exec, &hello)

	targets := Targets(false)
	targets[0].Features = []string{"terminal", "files"} // 不再给命令
	s.Control.SetTargets(targets)
	renewed, resp, _ := d.Renew(sess.Session)
	if renewed == nil || renewed.Links == nil || renewed.Links.Ticket == sess.Links.Ticket {
		t.Fatalf("renew: %v", resp)
	}
	l.Renew(renewed.Links.Ticket)
	got := collect(t, exec, 5*time.Second, func(s *stream) bool { return false })
	if msg.CloseCode(got.err) != 4403 {
		t.Fatalf("exec after renew: %v", got.err)
	}
	// 终端还在：RENEW 只关掉不再允许的。
	term.Write(context.Background(), msg.Message{Binary: true, Data: []byte("x")})
	select {
	case <-l.Done():
		t.Fatal("the link ended")
	default:
	}
}

// 端点只靠 ticket 知道期限：客户端不发 RENEW，链路在旧期限加宽限之后以 4401 断开，哪怕控制面续过了；
// 发了 RENEW 就跟着新期限走。
func TestTicketOnlyEndpointFollowsRenew(t *testing.T) {
	s := start(t, func(c *Config) {
		withLinks(c)
		c.Control.TicketTTL = 1500 * time.Millisecond
		c.Endpoint.TicketOnly = true
		c.Endpoint.TicketGrace = 300 * time.Millisecond
	})
	d := authorized(t, s)
	sess := open(t, d, "shell", []string{"terminal"}, linkKinds)
	opened := time.Now()
	silent := dialLink(t, d, sess, "tcp")
	renewing := dialLink(t, d, sess, "tcp")
	renewed, resp, _ := d.Renew(sess.Session)
	if renewed == nil {
		t.Fatalf("renew: %v", resp)
	}
	renewing.Renew(renewed.Links.Ticket)

	select {
	case <-silent.Done():
	case <-time.After(5 * time.Second):
		t.Fatal("a link without RENEW outlived its ticket")
	}
	lived := time.Since(opened)
	if msg.CloseCode(silent.Err()) != 4401 || lived < 1500*time.Millisecond {
		t.Fatalf("silent link ended after %s with %v", lived, silent.Err())
	}
	select {
	case <-renewing.Done():
		t.Fatalf("the renewed link ended with the old ticket: %v", renewing.Err())
	default:
	}
	select {
	case <-renewing.Done():
		if msg.CloseCode(renewing.Err()) != 4401 {
			t.Fatalf("renewed link ended with %v", renewing.Err())
		}
	case <-time.After(5 * time.Second):
		t.Fatal("the renewed link never expired")
	}
}

// 续过会话之后手里有新旧两份 ticket：旧的没过期前照样能用来打洞（13.5 按它取 secret）。
func TestICEWithOldTicketAfterRenew(t *testing.T) {
	s := start(t, withLinks)
	d := authorized(t, s)
	old := open(t, d, "shell", []string{"exec"}, linkKinds)
	renewed, resp, _ := d.Renew(old.Session)
	if renewed == nil || renewed.Links.Ticket == old.Links.Ticket {
		t.Fatalf("renew: %v", resp)
	}
	l := dialLink(t, d, old, "ice")
	run := runExec(t, openChannel(t, l, "exec"), map[string]any{"command": "echo old-ticket"}, nil)
	if run.stdout.String() != "old-ticket\n" {
		t.Fatalf("stdout %q", run.stdout.String())
	}
}

// ticket 不属于这个会话、或没给：400。
func TestICERejectsForeignTicket(t *testing.T) {
	s := start(t, withLinks)
	d := authorized(t, s)
	mine := open(t, d, "shell", []string{"exec"}, linkKinds)
	other := open(t, d, "shell", []string{"exec"}, linkKinds)
	for _, ticket := range []string{other.Links.Ticket, ""} {
		resp, _ := d.Authed("POST", "/v1/sessions/"+mine.Session+"/ice",
			map[string]string{"ticket": ticket, "attempt": "attempt-0123456789abcdef", "offer": "a=ice-ufrag:x\r\na=ice-pwd:y\r\n"})
		if resp.Status != 400 || resp.Code() != "INVALID_REQUEST" {
			t.Fatalf("ticket %q: %d %s", ticket, resp.Status, resp.Body)
		}
	}
}
