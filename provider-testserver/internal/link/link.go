package link

import (
	"crypto/rand"
	"encoding/binary"
	"encoding/json"
	"errors"
	"io"
	"sync"
	"time"

	"uterm.local/provider-testserver/internal/msg"
)

// Options 调保活与窗口；零值按 13.4 的数取。
type Options struct {
	PingInterval time.Duration // 多久没发过帧就发 PING，默认 10 秒
	DeadAfter    time.Duration // 多久没收到帧就当链路断了，默认 25 秒
	Window       int           // OPEN / ACCEPT 给对方的窗口，默认 DefaultWindow
	// MaxChannels 是一条链路上同时开着的通道上限（默认 64），超出的 OPEN 以 4429 拒绝。
	// 每个通道至多攒一条没收完的消息（4 MiB）加一个窗口，这个数决定一条链路最多占多少内存。
	MaxChannels int
	// Logf 记协议错误之类的事件，可以为 nil。不会带上内容或凭据。
	Logf func(format string, args ...any)
}

func (o Options) withDefaults() Options {
	if o.PingInterval <= 0 {
		o.PingInterval = 10 * time.Second
	}
	if o.DeadAfter <= 0 {
		o.DeadAfter = 25 * time.Second
	}
	if o.Window < minWindow {
		o.Window = DefaultWindow
	}
	if o.MaxChannels <= 0 {
		o.MaxChannels = 64
	}
	return o
}

// Handlers 是端点一侧处理对方请求的回调，都在单独的 goroutine 上调，可以阻塞。
type Handlers struct {
	// Open 处理客户端开的一个通道：调 ch.Accept() 之后照常读写，或直接 ch.Close(4000+状态码, …) 拒绝。
	Open func(name string, ch *Channel)
	// Renew 收到客户端的 RENEW（13.4）：新的 ticket。认不出就什么都不做，不断开。可以为 nil。
	Renew func(l *Link, ticket string)
}

var (
	errDead   = errors.New("link: peer silent")
	errBroken = errors.New("link: broken")
)

// Link 是一条建好的链路。
type Link struct {
	sec      *secure
	opts     Options
	handlers *Handlers // 端点一侧才有；Dial 一侧为 nil
	// Session 是 Serve 时 Lookup 给出的会话，Dial 一侧为 nil。
	Session any

	mu       sync.Mutex
	cond     *sync.Cond
	chans    map[uint32]*Channel
	lastID   uint32
	ctrl     []frame
	urgent   []*Channel
	normal   []*Channel
	closing  bool
	closed   bool
	err      error
	lastSent time.Time
	lastRecv time.Time
	done     chan struct{}
}

// Dial 以发起方建链路：发开头与握手，然后立刻发一个 PING（13.3：端点要等到第一条传输消息才动作）。
func Dial(rw io.ReadWriteCloser, ticket string, secret []byte, opts Options) (*Link, error) {
	sec, err := clientHandshake(rw, ticket, secret)
	if err != nil {
		rw.Close()
		return nil, err
	}
	l := newLink(sec, opts, nil)
	l.queueCtrl(frame{kind: typePing, payload: randomBytes(8)})
	l.start()
	return l, nil
}

// Serve 以端点建链路。握手不对、ticket 不认识、没等到第一条传输消息，都关掉 rw 并返回错误：
// 13.2 要求这些情况一律不作声地断开。
func Serve(rw io.ReadWriteCloser, lookup Lookup, opts Options, handlers Handlers) (*Link, error) {
	opts = opts.withDefaults()
	sec, session, first, err := serverHandshake(rw, lookup, opts.DeadAfter)
	if err != nil {
		rw.Close()
		return nil, err
	}
	l := newLink(sec, opts, &handlers)
	l.Session = session
	l.mu.Lock()
	l.handle(first)
	l.mu.Unlock()
	l.start()
	return l, nil
}

func newLink(sec *secure, opts Options, handlers *Handlers) *Link {
	now := time.Now()
	l := &Link{sec: sec, opts: opts.withDefaults(), handlers: handlers, chans: map[uint32]*Channel{},
		lastSent: now, lastRecv: now, done: make(chan struct{})}
	l.cond = sync.NewCond(&l.mu)
	return l
}

func (l *Link) start() {
	go l.readLoop()
	go l.writeLoop()
	go l.keepalive()
}

// Done 在链路结束时关闭。
func (l *Link) Done() <-chan struct{} { return l.done }

// Err 是链路结束的原因；以 channel 0 的 CLOSE 结束时（哪一方发的都算）是 *msg.CloseError。
func (l *Link) Err() error {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.err
}

// Close 以 channel 0 的 CLOSE 结束整条链路（4401 会话不再有效，1001 停机，4400 对方违反协议）。
func (l *Link) Close(code int, reason string) {
	l.mu.Lock()
	l.closeLocked(code, reason)
	l.mu.Unlock()
}

// closeLocked 排一个通道 0 的 CLOSE，写出去之后结束链路。调用时持有 l.mu。
func (l *Link) closeLocked(code int, reason string) {
	if l.closed || l.closing {
		return
	}
	l.ctrl = append(l.ctrl, frame{kind: typeClose, payload: closePayload(code, reason)})
	l.closing = true
	l.err = &msg.CloseError{Code: code, Reason: reason}
	l.cond.Broadcast()
	// 写不出去时也别一直挂着。
	time.AfterFunc(2*time.Second, func() { l.terminate(nil) })
}

// violate 是对方违反了协议（超出余量、超出消息上限、window 不够、重用编号……）：
// 以通道 0 的 CLOSE 4400 结束整条链路（13.4）。调用时持有 l.mu。
func (l *Link) violate(reason string) {
	if l.opts.Logf != nil && !l.closing && !l.closed {
		l.opts.Logf("link: peer broke the protocol (%s); closing with 4400", reason)
	}
	l.closeLocked(4400, reason)
}

// Renew 由客户端发一个 RENEW，带上续会话之后拿到的新 ticket（13.4）。
func (l *Link) Renew(ticket string) {
	l.queueCtrl(frame{kind: typeRenew, payload: []byte(ticket)})
}

// Open 由客户端开一个通道，等到 ACCEPT 或 CLOSE。被拒时返回 *msg.CloseError（4403、4429……）。
func (l *Link) Open(name string) (*Channel, error) {
	l.mu.Lock()
	if l.closed || l.closing {
		l.mu.Unlock()
		return nil, errBroken
	}
	l.lastID++
	ch := l.newChannel(l.lastID, name)
	body, _ := json.Marshal(map[string]any{"channel": name, "window": l.opts.Window})
	l.ctrl = append(l.ctrl, frame{kind: typeOpen, channel: ch.id, payload: body})
	l.cond.Broadcast()
	for !ch.ready && !ch.gotClose && ch.broken == nil {
		l.cond.Wait()
	}
	defer l.mu.Unlock()
	switch {
	case ch.ready:
		return ch, nil
	case ch.gotClose:
		return nil, &msg.CloseError{Code: ch.closeCode, Reason: ch.closeReason}
	default:
		return nil, ch.broken
	}
}

func (l *Link) newChannel(id uint32, name string) *Channel {
	ch := &Channel{l: l, id: id, name: name, allowance: int64(l.opts.Window),
		urgent: name == "input" || name == "terminal"}
	l.chans[id] = ch
	return ch
}

func (l *Link) queueCtrl(f frame) {
	l.mu.Lock()
	l.ctrl = append(l.ctrl, f)
	l.cond.Broadcast()
	l.mu.Unlock()
}

func (l *Link) enqueue(ch *Channel) {
	if !ch.queued {
		ch.queued = true
		if ch.urgent {
			l.urgent = append(l.urgent, ch)
		} else {
			l.normal = append(l.normal, ch)
		}
	}
	l.cond.Broadcast()
}

// next 取下一帧：控制帧先走，然后 input / terminal，再轮到其余通道，各通道之间轮着来。
func (l *Link) next() (frame, bool) {
	if len(l.ctrl) > 0 {
		f := l.ctrl[0]
		l.ctrl = l.ctrl[1:]
		return f, true
	}
	if l.closing {
		return frame{}, false
	}
	for _, list := range []*[]*Channel{&l.urgent, &l.normal} {
		if len(*list) == 0 {
			continue
		}
		ch := (*list)[0]
		*list = (*list)[1:]
		f := ch.pending[0]
		ch.pending = ch.pending[1:]
		if len(ch.pending) > 0 {
			*list = append(*list, ch)
		} else {
			ch.queued = false
		}
		return f, true
	}
	return frame{}, false
}

func (l *Link) writeLoop() {
	for {
		l.mu.Lock()
		f, ok := l.next()
		for !ok {
			if l.closed {
				l.mu.Unlock()
				return
			}
			if l.closing {
				// 控制帧（含 channel 0 的 CLOSE）都写出去了。
				l.mu.Unlock()
				l.terminate(nil)
				return
			}
			l.cond.Wait()
			f, ok = l.next()
		}
		l.mu.Unlock()
		if err := l.sec.writeMessage(f.encode()); err != nil {
			l.terminate(err)
			return
		}
		l.mu.Lock()
		l.lastSent = time.Now()
		l.mu.Unlock()
	}
}

func (l *Link) readLoop() {
	for {
		plain, err := l.sec.readMessage()
		if err != nil {
			l.terminate(err)
			return
		}
		l.mu.Lock()
		l.lastRecv = time.Now()
		l.handle(plain)
		l.mu.Unlock()
	}
}

func (l *Link) keepalive() {
	tick := min(l.opts.PingInterval, l.opts.DeadAfter) / 4
	ticker := time.NewTicker(tick)
	defer ticker.Stop()
	for {
		select {
		case <-l.done:
			return
		case <-ticker.C:
		}
		l.mu.Lock()
		dead := time.Since(l.lastRecv) >= l.opts.DeadAfter
		idle := time.Since(l.lastSent) >= l.opts.PingInterval
		if idle && !dead && !l.closing {
			l.ctrl = append(l.ctrl, frame{kind: typePing, payload: randomBytes(8)})
			l.cond.Broadcast()
		}
		l.mu.Unlock()
		if dead {
			l.terminate(errDead)
			return
		}
	}
}

// terminate 结束链路：通道上的读写都按「没有关闭码就断了」返回。
func (l *Link) terminate(cause error) {
	l.mu.Lock()
	if l.closed {
		l.mu.Unlock()
		return
	}
	l.closed = true
	if l.err == nil {
		l.err = cause
	}
	for _, ch := range l.chans {
		if ch.broken == nil {
			ch.broken = errBroken
		}
	}
	l.cond.Broadcast()
	l.mu.Unlock()
	l.sec.rw.Close()
	close(l.done)
}

// handle 处理一帧，调用时持有 l.mu。
func (l *Link) handle(plain []byte) {
	f, err := decodeFrame(plain)
	if err != nil {
		return
	}
	if f.kind == typePing && len(f.payload) <= 32 {
		l.ctrl = append(l.ctrl, frame{kind: typePong, payload: append([]byte(nil), f.payload...)})
		l.cond.Broadcast()
		return
	}
	if f.channel == 0 {
		if f.kind == typeRenew && l.handlers != nil && l.handlers.Renew != nil && validTicket(f.payload) {
			go l.handlers.Renew(l, string(f.payload))
			return
		}
		if f.kind == typeClose {
			code, reason := parseClose(f.payload)
			if l.err == nil {
				l.err = &msg.CloseError{Code: code, Reason: reason}
			}
			go l.terminate(nil)
		}
		return
	}
	if f.kind == typeOpen {
		l.handleOpen(f)
		return
	}
	ch := l.chans[f.channel]
	if ch == nil {
		return
	}
	switch f.kind {
	case typeAccept:
		var body struct {
			Window int64 `json:"window"`
		}
		if ch.ready || l.handlers != nil || json.Unmarshal(f.payload, &body) != nil || body.Window < minWindow {
			l.violate("bad ACCEPT")
			return
		}
		ch.credit = min(body.Window, maxCredit)
		ch.ready = true
	case typeData:
		ch.receive(f)
	case typeWindow:
		if len(f.payload) < 4 || ch.gotClose || ch.sentClose {
			return
		}
		ch.credit += int64(binary.BigEndian.Uint32(f.payload))
		if ch.credit > maxCredit {
			l.violate("credit above 2^31-1")
		}
	case typeClose:
		code, reason := parseClose(f.payload)
		ch.peerClosed(code, reason)
	}
	l.cond.Broadcast()
}

func (l *Link) handleOpen(f frame) {
	var body struct {
		Channel string `json:"channel"`
		Window  int64  `json:"window"`
	}
	if l.handlers == nil || f.channel <= l.lastID {
		// 只由客户端发；重用编号是协议错误。
		l.violate("bad OPEN")
		return
	}
	l.lastID = f.channel
	if json.Unmarshal(f.payload, &body) != nil || body.Window < minWindow || body.Channel == "" {
		l.violate("bad OPEN")
		return
	}
	if len(l.chans) >= l.opts.MaxChannels {
		l.ctrl = append(l.ctrl, frame{kind: typeClose, channel: f.channel, payload: closePayload(4429, "too many channels")})
		l.cond.Broadcast()
		return
	}
	ch := l.newChannel(f.channel, body.Channel)
	ch.credit = min(body.Window, maxCredit)
	go l.handlers.Open(body.Channel, ch)
}

// validTicket：13.1 的 ticket 是 1–255 字节的可见 ASCII。
func validTicket(b []byte) bool {
	if len(b) == 0 || len(b) > 255 {
		return false
	}
	for _, c := range b {
		if c < 0x21 || c > 0x7e {
			return false
		}
	}
	return true
}

func randomBytes(n int) []byte {
	b := make([]byte, n)
	if _, err := rand.Read(b); err != nil {
		panic(err)
	}
	return b
}
