package link

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"

	"uterm.local/provider-testserver/internal/msg"
)

var (
	errClosedLocally = errors.New("link: channel closed")
	errTooLarge      = errors.New("link: message above 4 MiB")
)

// Channel 是链路上的一个通道，实现 msg.Conn：消息有边界、分文本与二进制、以关闭码结束。
// 状态全由 Link 的锁保护。
type Channel struct {
	l      *Link
	id     uint32
	name   string
	urgent bool

	// 发送：credit 是对方还允许我们发的字节数。
	ready     bool // 可以发 DATA 了（客户端收到 ACCEPT，端点调了 Accept）
	credit    int64
	pending   []frame
	queued    bool
	sentClose bool
	writing   chan struct{} // 一条消息的各段要连着排，Write 之间互斥

	// 接收：allowance 是我们还允许对方发的字节数。
	allowance     int64
	partial       []byte
	partialOn     bool
	partialBinary bool
	inbox         []inboxItem
	gotClose      bool
	closeCode     int
	closeReason   string
	broken        error
}

type inboxItem struct {
	m      msg.Message
	credit int
}

// Name 是 OPEN 里的通道名。
func (c *Channel) Name() string { return c.name }

// Accept 回 ACCEPT，之后才能发 DATA。
func (c *Channel) Accept() {
	l := c.l
	l.mu.Lock()
	defer l.mu.Unlock()
	if c.ready || c.sentClose || c.broken != nil {
		return
	}
	c.ready = true
	body, _ := json.Marshal(map[string]any{"window": l.opts.Window})
	c.pending = append([]frame{{kind: typeAccept, channel: c.id, payload: body}}, c.pending...)
	l.enqueue(c)
}

// Read 等下一条消息。对方 CLOSE 之后先把收到的读完，再返回 *msg.CloseError。
func (c *Channel) Read(ctx context.Context) (msg.Message, error) {
	l := c.l
	stop := context.AfterFunc(ctx, func() {
		l.mu.Lock()
		l.cond.Broadcast()
		l.mu.Unlock()
	})
	defer stop()
	l.mu.Lock()
	defer l.mu.Unlock()
	for len(c.inbox) == 0 && !c.gotClose && !c.sentClose && c.broken == nil && ctx.Err() == nil {
		l.cond.Wait()
	}
	if len(c.inbox) > 0 {
		item := c.inbox[0]
		c.inbox = c.inbox[1:]
		c.giveBack(item.credit)
		return item.m, nil
	}
	switch {
	case c.gotClose:
		return msg.Message{}, &msg.CloseError{Code: c.closeCode, Reason: c.closeReason}
	case c.broken != nil:
		return msg.Message{}, c.broken
	case c.sentClose:
		return msg.Message{}, errClosedLocally
	}
	return msg.Message{}, ctx.Err()
}

// Write 把一条消息切成不超过 16 KiB 的段，按对方给的余量发；余量用完就等 WINDOW。
func (c *Channel) Write(ctx context.Context, m msg.Message) error {
	l := c.l
	stop := context.AfterFunc(ctx, func() {
		l.mu.Lock()
		l.cond.Broadcast()
		l.mu.Unlock()
	})
	defer stop()
	l.mu.Lock()
	defer l.mu.Unlock()
	for c.writing != nil {
		wait := c.writing
		l.mu.Unlock()
		select {
		case <-wait:
		case <-ctx.Done():
			l.mu.Lock()
			return ctx.Err()
		}
		l.mu.Lock()
	}
	c.writing = make(chan struct{})
	defer func() {
		close(c.writing)
		c.writing = nil
	}()

	if len(m.Data) > MaxMessage {
		return errTooLarge
	}
	data := m.Data
	first := true
	for first || len(data) > 0 {
		for (!c.ready || (c.credit == 0 && len(data) > 0)) && c.writeErr() == nil && ctx.Err() == nil {
			l.cond.Wait()
		}
		if err := c.writeErr(); err != nil {
			return err
		}
		if err := ctx.Err(); err != nil {
			return err
		}
		n := min(int64(len(data)), chunk, c.credit)
		var flags byte
		if m.Binary {
			flags |= flagBinary
		}
		if n < int64(len(data)) {
			flags |= flagMore
		}
		c.pending = append(c.pending, frame{kind: typeData, flags: flags, channel: c.id, payload: append([]byte(nil), data[:n]...)})
		c.credit -= n
		data = data[n:]
		first = false
		l.enqueue(c)
	}
	return nil
}

func (c *Channel) writeErr() error {
	switch {
	case c.gotClose:
		return &msg.CloseError{Code: c.closeCode, Reason: c.closeReason}
	case c.broken != nil:
		return c.broken
	case c.sentClose:
		return errClosedLocally
	}
	return nil
}

// Close 发 CLOSE。排在这个通道已经排着的数据之后：exec 的 exit 要先于关闭到达。
func (c *Channel) Close(code int, reason string) error {
	l := c.l
	l.mu.Lock()
	defer l.mu.Unlock()
	c.closeLocked(code, reason)
	return nil
}

func (c *Channel) closeLocked(code int, reason string) {
	if c.sentClose || c.broken != nil {
		return
	}
	c.sentClose = true
	c.pending = append(c.pending, frame{kind: typeClose, channel: c.id, payload: closePayload(code, reason)})
	c.l.enqueue(c)
	c.forgetIfDone()
}

func (c *Channel) peerClosed(code int, reason string) {
	if c.gotClose {
		return
	}
	c.gotClose, c.closeCode, c.closeReason = true, code, reason
	if !c.sentClose {
		// 对方不再收这个通道的 DATA：排着的丢掉，只回一个 CLOSE。
		c.pending = nil
		c.closeLocked(code, reason)
	}
	c.forgetIfDone()
}

// forgetIfDone 在本端发过 CLOSE 之后从表里拿掉通道：此后它的帧一律忽略（13.4），
// 对方一直不回 CLOSE 也不会在表里攒着。
func (c *Channel) forgetIfDone() {
	if c.sentClose {
		delete(c.l.chans, c.id)
	}
}

func (c *Channel) receive(f frame) {
	if c.gotClose || c.sentClose {
		return
	}
	n := len(f.payload)
	if n > maxSegment || int64(n) > c.allowance {
		c.l.violate("DATA beyond the window")
		return
	}
	c.allowance -= int64(n)
	if f.flags&flagMore != 0 {
		if !c.partialOn {
			c.partialOn, c.partialBinary = true, f.flags&flagBinary != 0
		}
		if len(c.partial)+n > MaxMessage {
			c.l.violate("message above 4 MiB")
			return
		}
		c.partial = append(c.partial, f.payload...)
		// 没收完的消息的各段收到就还，否则比窗口大的消息永远收不完。
		c.giveBack(n)
		return
	}
	data, binaryMessage := append([]byte(nil), f.payload...), f.flags&flagBinary != 0
	if c.partialOn {
		data, binaryMessage = append(c.partial, f.payload...), c.partialBinary
		c.partial, c.partialOn = nil, false
		if len(data) > MaxMessage {
			c.l.violate("message above 4 MiB")
			return
		}
	}
	c.inbox = append(c.inbox, inboxItem{m: msg.Message{Binary: binaryMessage, Data: data}, credit: n})
}

func (c *Channel) giveBack(n int) {
	if n == 0 || c.gotClose || c.sentClose || c.broken != nil {
		return
	}
	c.allowance += int64(n)
	c.l.ctrl = append(c.l.ctrl, frame{kind: typeWindow, channel: c.id, payload: binary.BigEndian.AppendUint32(nil, uint32(n))})
	c.l.cond.Broadcast()
}

// Session 是这条链路所属的会话（Serve 时 Lookup 给出的）。
func (c *Channel) Session() any { return c.l.Session }
