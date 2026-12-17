package link

import (
	"bytes"
	"context"
	"crypto/rand"
	"io"
	"net"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"uterm.local/provider-testserver/internal/msg"
)

const testTicket = "t-123"

var testSecret = bytes.Repeat([]byte{7}, 32)

func lookupFor(secret []byte) Lookup {
	return func(ticket string) ([]byte, any, bool) {
		if ticket != testTicket {
			return nil, nil, false
		}
		return secret, "session-1", true
	}
}

// echo 接受每个通道，把收到的消息原样发回；名字是 "reject" 的以 4403 拒绝。
func echo(opened *atomic.Int32) Handlers {
	return Handlers{Open: func(name string, ch *Channel) {
		opened.Add(1)
		if name == "reject" {
			ch.Close(4403, "")
			return
		}
		ch.Accept()
		if name == "sink" {
			return // 收下但从不读：接收余量只减不还
		}
		for {
			m, err := ch.Read(context.Background())
			if err != nil {
				ch.Close(1000, "")
				return
			}
			if ch.Write(context.Background(), m) != nil {
				return
			}
		}
	}}
}

type pair struct {
	client, server *Link
	serverErr      error
	opened         atomic.Int32
}

func connect(t *testing.T, clientOpts, serverOpts Options) *pair {
	t.Helper()
	a, b := net.Pipe()
	p := &pair{}
	done := make(chan struct{})
	go func() {
		p.server, p.serverErr = Serve(b, lookupFor(testSecret), serverOpts, echo(&p.opened))
		close(done)
	}()
	client, err := Dial(a, testTicket, testSecret, clientOpts)
	if err != nil {
		t.Fatalf("dial: %v", err)
	}
	<-done
	if p.serverErr != nil {
		t.Fatalf("serve: %v", p.serverErr)
	}
	p.client = client
	t.Cleanup(func() { client.Close(1000, ""); p.server.Close(1000, "") })
	return p
}

func TestEchoTextAndBinary(t *testing.T) {
	p := connect(t, Options{}, Options{})
	ch, err := p.client.Open("terminal")
	if err != nil {
		t.Fatal(err)
	}
	ctx := context.Background()
	for _, m := range []msg.Message{{Data: []byte(`{"t":"start"}`)}, {Binary: true, Data: []byte{0, 1, 2}}, {Binary: true}} {
		if err := ch.Write(ctx, m); err != nil {
			t.Fatal(err)
		}
		got, err := ch.Read(ctx)
		if err != nil {
			t.Fatal(err)
		}
		if got.Binary != m.Binary || !bytes.Equal(got.Data, m.Data) {
			t.Fatalf("echo %+v, want %+v", got, m)
		}
	}
}

func TestMessageLargerThanWindow(t *testing.T) {
	p := connect(t, Options{Window: minWindow}, Options{Window: minWindow})
	ch, err := p.client.Open("files")
	if err != nil {
		t.Fatal(err)
	}
	big := make([]byte, 3<<20)
	rand.Read(big)
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	go ch.Write(ctx, msg.Message{Binary: true, Data: big})
	got, err := ch.Read(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got.Data, big) || !got.Binary {
		t.Fatalf("got %d bytes back, want %d", len(got.Data), len(big))
	}
}

func TestManyMessagesBeyondWindowKeepOrder(t *testing.T) {
	p := connect(t, Options{Window: minWindow}, Options{Window: minWindow})
	ch, err := p.client.Open("exec")
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	const count = 200
	go func() {
		for i := range count {
			ch.Write(ctx, msg.Message{Binary: true, Data: bytes.Repeat([]byte{byte(i)}, 5000)})
		}
	}()
	for i := range count {
		got, err := ch.Read(ctx)
		if err != nil {
			t.Fatal(err)
		}
		if len(got.Data) != 5000 || got.Data[0] != byte(i) {
			t.Fatalf("message %d: %d bytes starting %d", i, len(got.Data), got.Data[0])
		}
	}
}

// 协议错误一律以通道 0 的 CLOSE 4400 结束整条链路（13.4）。
func expectLinkViolation(t *testing.T, p *pair) {
	t.Helper()
	select {
	case <-p.client.Done():
	case <-time.After(5 * time.Second):
		t.Fatal("link stayed up after a protocol error")
	}
	if msg.CloseCode(p.client.Err()) != 4400 {
		t.Fatalf("link ended with %v, want 4400", p.client.Err())
	}
}

func TestSendingBeyondCreditEndsLink(t *testing.T) {
	p := connect(t, Options{}, Options{Window: minWindow})
	ch, err := p.client.Open("sink")
	if err != nil {
		t.Fatal(err)
	}
	// 绕过余量：假装对方给了很多。
	p.client.mu.Lock()
	ch.credit = 1 << 30
	p.client.mu.Unlock()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	for range 5 {
		ch.Write(ctx, msg.Message{Binary: true, Data: make([]byte, minWindow/4)})
	}
	expectLinkViolation(t, p)
}

func TestReusedChannelNumberEndsLink(t *testing.T) {
	p := connect(t, Options{}, Options{})
	if _, err := p.client.Open("terminal"); err != nil {
		t.Fatal(err)
	}
	p.client.mu.Lock()
	p.client.lastID = 0
	p.client.mu.Unlock()
	go p.client.Open("terminal")
	expectLinkViolation(t, p)
}

func TestSmallOpenWindowEndsLink(t *testing.T) {
	p := connect(t, Options{}, Options{})
	p.client.mu.Lock()
	p.client.opts.Window = 1000
	p.client.mu.Unlock()
	go p.client.Open("terminal")
	expectLinkViolation(t, p)
}

func TestMessageAboveFourMiBEndsLink(t *testing.T) {
	p := connect(t, Options{}, Options{})
	ch, err := p.client.Open("sink")
	if err != nil {
		t.Fatal(err)
	}
	if err := ch.Write(context.Background(), msg.Message{Binary: true, Data: make([]byte, MaxMessage+1)}); err == nil {
		t.Fatal("Write accepted a message above 4 MiB")
	}
	// 绕过发送端的检查：先把对方这个通道里没收完的消息推到上限附近，再补一段，合起来超过 4 MiB。
	p.server.mu.Lock()
	for _, sc := range p.server.chans {
		sc.partialOn, sc.partial, sc.allowance = true, make([]byte, MaxMessage-1000), 1<<30
	}
	p.server.mu.Unlock()
	p.client.mu.Lock()
	ch.credit = 1 << 30
	ch.pending = append(ch.pending, frame{kind: typeData, flags: flagBinary | flagMore, channel: ch.id, payload: make([]byte, 60000)})
	p.client.enqueue(ch)
	p.client.mu.Unlock()
	expectLinkViolation(t, p)
}

func TestRenewReachesHandler(t *testing.T) {
	a, b := net.Pipe()
	got := make(chan string, 1)
	served := make(chan *Link, 1)
	go func() {
		l, _ := Serve(b, lookupFor(testSecret), Options{}, Handlers{
			Open:  func(string, *Channel) {},
			Renew: func(_ *Link, ticket string) { got <- ticket },
		})
		served <- l
	}()
	client, err := Dial(a, testTicket, testSecret, Options{})
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close(1000, "")
	server := <-served
	defer server.Close(1000, "")
	client.Renew("bad ticket with spaces") // 不是可见 ASCII：忽略，不断开
	client.Renew("t-456")
	select {
	case ticket := <-got:
		if ticket != "t-456" {
			t.Fatalf("renew %q", ticket)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("RENEW never reached the handler")
	}
	select {
	case <-client.Done():
		t.Fatal("an unrecognized RENEW ended the link")
	default:
	}
}

func TestRejectedOpen(t *testing.T) {
	p := connect(t, Options{}, Options{})
	_, err := p.client.Open("reject")
	if msg.CloseCode(err) != 4403 {
		t.Fatalf("open error %v, want 4403", err)
	}
	// 被拒之后链路照常可用。
	if _, err := p.client.Open("terminal"); err != nil {
		t.Fatal(err)
	}
}

func TestLinkCloseCarriesCode(t *testing.T) {
	p := connect(t, Options{}, Options{})
	ch, err := p.client.Open("terminal")
	if err != nil {
		t.Fatal(err)
	}
	p.server.Close(4401, "session ended")
	<-p.client.Done()
	if msg.CloseCode(p.client.Err()) != 4401 {
		t.Fatalf("link error %v, want 4401", p.client.Err())
	}
	if _, err := ch.Read(context.Background()); err == nil || msg.CloseCode(err) != 0 {
		t.Fatalf("channel read %v, want a plain break", err)
	}
}

func TestWrongSecretIsDroppedSilently(t *testing.T) {
	a, b := net.Pipe()
	var opened atomic.Int32
	serverErr := make(chan error, 1)
	go func() {
		_, err := Serve(b, lookupFor(testSecret), Options{}, echo(&opened))
		serverErr <- err
	}()
	wrong := bytes.Repeat([]byte{8}, 32)
	if _, err := Dial(a, testTicket, wrong, Options{}); err == nil {
		t.Fatal("dial with the wrong secret succeeded")
	}
	if err := <-serverErr; err == nil {
		t.Fatal("serve accepted the wrong secret")
	}
	if opened.Load() != 0 {
		t.Fatal("a channel was opened")
	}
}

func TestUnknownTicketIsDroppedSilently(t *testing.T) {
	a, b := net.Pipe()
	go Serve(b, lookupFor(testSecret), Options{}, Handlers{})
	if _, err := Dial(a, "other", testSecret, Options{}); err == nil {
		t.Fatal("dial with an unknown ticket succeeded")
	}
}

// recorder 记下客户端写出的字节，用来重放。
type recorder struct {
	net.Conn
	mu  sync.Mutex
	out bytes.Buffer
}

func (r *recorder) Write(p []byte) (int, error) {
	r.mu.Lock()
	r.out.Write(p)
	r.mu.Unlock()
	return r.Conn.Write(p)
}

func TestReplayedFirstHandshakeMessageDoesNothing(t *testing.T) {
	// 录一次真的握手：开头 + 第一条握手消息是客户端最先写出的那一段。
	a, b := net.Pipe()
	rec := &recorder{Conn: a}
	var opened atomic.Int32
	go Serve(b, lookupFor(testSecret), Options{}, echo(&opened))
	client, err := Dial(rec, testTicket, testSecret, Options{})
	if err != nil {
		t.Fatal(err)
	}
	rec.mu.Lock()
	head := len(Opening(testTicket)) + 2 + 48 // 开头、长度、e(32) + 空负载的 tag(16)
	captured := append([]byte(nil), rec.out.Bytes()[:head]...)
	rec.mu.Unlock()
	client.Close(1000, "")

	// 重放给一个新的端点：它回第二条握手消息，但没有密钥的人发不出能解开的传输消息。
	c, d := net.Pipe()
	result := make(chan error, 1)
	var replayOpened atomic.Int32
	go func() {
		_, err := Serve(d, lookupFor(testSecret), Options{DeadAfter: 300 * time.Millisecond}, echo(&replayOpened))
		result <- err
	}()
	if _, err := c.Write(captured); err != nil {
		t.Fatal(err)
	}
	if _, err := readFramed(c); err != nil {
		t.Fatalf("no second handshake message: %v", err)
	}
	garbage := appendFramed(nil, bytes.Repeat([]byte{1}, 40))
	c.Write(garbage)
	if err := <-result; err == nil {
		t.Fatal("endpoint accepted a replayed handshake")
	}
	if replayOpened.Load() != 0 {
		t.Fatal("the replay opened a channel")
	}
	if rest, _ := io.ReadAll(c); len(rest) != 0 {
		t.Fatalf("endpoint said %d more bytes", len(rest))
	}
}

func TestKeepaliveKeepsIdleLinkAndDetectsSilence(t *testing.T) {
	fast := Options{PingInterval: 30 * time.Millisecond, DeadAfter: 200 * time.Millisecond}
	p := connect(t, fast, fast)
	select {
	case <-p.client.Done():
		t.Fatal("idle link died despite pings")
	case <-time.After(600 * time.Millisecond):
	}

	a, b := net.Pipe()
	frozen := &freezer{Conn: a}
	var opened atomic.Int32
	served := make(chan *Link, 1)
	go func() {
		l, _ := Serve(b, lookupFor(testSecret), fast, echo(&opened))
		served <- l
	}()
	client, err := Dial(frozen, testTicket, testSecret, Options{PingInterval: time.Hour, DeadAfter: time.Hour})
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close(1000, "")
	server := <-served
	frozen.freeze()
	select {
	case <-server.Done():
	case <-time.After(2 * time.Second):
		t.Fatal("endpoint did not notice a silent peer")
	}
}

// freezer 在 freeze 之后吞掉所有写出的字节，模拟对方没了动静。
type freezer struct {
	net.Conn
	frozen atomic.Bool
}

func (f *freezer) freeze() { f.frozen.Store(true) }

func (f *freezer) Write(p []byte) (int, error) {
	if f.frozen.Load() {
		return len(p), nil
	}
	return f.Conn.Write(p)
}

func TestTooManyChannelsAreRefused(t *testing.T) {
	p := connect(t, Options{}, Options{MaxChannels: 2})
	for range 2 {
		if _, err := p.client.Open("sink"); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := p.client.Open("sink"); msg.CloseCode(err) != 4429 {
		t.Fatalf("third channel: %v", err)
	}
}
