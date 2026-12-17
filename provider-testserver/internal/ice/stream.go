package ice

import (
	"encoding/binary"
	"errors"
	"io"
	"net"
	"sync"
	"time"

	"github.com/xtaci/kcp-go/v5"
)

// 13.5 的 KCP 参数。
const (
	kcpConv   = 0x7554524D
	kcpMTU    = 1175
	kcpMSS    = kcpMTU - 24
	kcpWindow = 2048
)

// 节奏控制：KCP 的拥塞控制关着，发送方按接收报告自己调速率。
const (
	initialRate = 4 << 20 // 字节每秒
	minRate     = 64 << 10
	maxRate     = 200 << 20
	reportDelay = 10 * time.Millisecond
	maxQueue    = 8192
	maxInbox    = 1 << 20
)

var errStreamClosed = errors.New("ice: stream closed")

// Stream 是一条 ICE 路径上的可靠字节流（13.2 开始的那条），实现 io.ReadWriteCloser。
type Stream struct {
	pc     net.Conn
	closer io.Closer // 关掉 ICE agent

	sendMu sync.Mutex
	seal   sealer
	open   opener // 只有读 goroutine 用

	path     chan struct{} // 确认路径通了
	pathOnce sync.Once

	mu     sync.Mutex
	cond   *sync.Cond
	kcp    *kcp.KCP
	inbox  []byte
	closed bool

	// 节奏
	queue  [][]byte
	rate   float64
	tokens float64
	refill time.Time

	// 我们收到的，写进接收报告
	rxMax, rxCount, rxBytes, rxLast uint64
	rxLastAt                        time.Time
	reportDue                       bool

	// 对方上一份报告
	peerMax, peerCount uint64
	peerSeen           bool
}

func newStream(pc net.Conn, closer io.Closer, client bool, secret []byte, attempt string) (*Stream, error) {
	send, recv := "e2c", "c2e"
	if client {
		send, recv = recv, send
	}
	sk, err := directionKeys(secret, attempt, send)
	if err != nil {
		return nil, err
	}
	rk, err := directionKeys(secret, attempt, recv)
	if err != nil {
		return nil, err
	}
	s := &Stream{pc: pc, closer: closer, seal: sealer{k: sk}, open: opener{k: rk}, path: make(chan struct{}),
		rate: initialRate, refill: time.Now()}
	s.cond = sync.NewCond(&s.mu)
	go s.readLoop(client)
	return s, nil
}

func (s *Stream) send(kind byte, payload []byte) error {
	s.sendMu.Lock()
	defer s.sendMu.Unlock()
	_, err := s.pc.Write(s.seal.seal(kind, payload))
	return err
}

// startKCP 在路径确认之后建 KCP，开始节奏与定时刷新。
func (s *Stream) startKCP() {
	s.mu.Lock()
	k := kcp.NewKCP(kcpConv, func(buf []byte, size int) {
		// 在 KCP 的方法里被调，调用方已持有 s.mu。
		if len(s.queue) < maxQueue {
			s.queue = append(s.queue, append([]byte(nil), buf[:size]...))
			s.cond.Broadcast()
		}
	})
	k.NoDelay(1, 10, 2, 1)
	k.WndSize(kcpWindow, kcpWindow)
	k.SetMtu(kcpMTU)
	s.kcp = k
	s.mu.Unlock()
	go s.updateLoop()
	go s.paceLoop()
}

func (s *Stream) updateLoop() {
	ticker := time.NewTicker(10 * time.Millisecond)
	defer ticker.Stop()
	for range ticker.C {
		s.mu.Lock()
		if s.closed {
			s.mu.Unlock()
			return
		}
		s.kcp.Update()
		s.mu.Unlock()
	}
}

// paceLoop 按当前速率把 KCP 的输出包发出去（令牌桶，桶容量 10 毫秒的量）。
func (s *Stream) paceLoop() {
	for {
		s.mu.Lock()
		for len(s.queue) == 0 && !s.closed {
			s.cond.Wait()
		}
		if s.closed {
			s.mu.Unlock()
			return
		}
		now := time.Now()
		burst := max(s.rate/100, 16<<10)
		s.tokens = min(s.tokens+s.rate*now.Sub(s.refill).Seconds(), burst)
		s.refill = now
		packet := s.queue[0]
		if s.tokens < float64(len(packet)) {
			wait := time.Duration((float64(len(packet)) - s.tokens) / s.rate * float64(time.Second))
			s.mu.Unlock()
			time.Sleep(wait)
			continue
		}
		s.tokens -= float64(len(packet))
		s.queue = s.queue[1:]
		s.mu.Unlock()
		if s.send(kindKCP, packet) != nil {
			s.Close()
			return
		}
	}
}

func (s *Stream) readLoop(client bool) {
	buf := make([]byte, 1500)
	for {
		n, err := s.pc.Read(buf)
		if err != nil {
			s.Close()
			return
		}
		kind, seq, payload, err := s.open.open(buf[:n])
		if err != nil {
			continue
		}
		if kind == kindCheck {
			if !client {
				// 端点：每收到一个回一个，包括路径建好之后重发的。
				s.send(kindCheck, make([]byte, checkSize))
			}
			s.pathOnce.Do(func() { close(s.path) })
			continue
		}
		s.mu.Lock()
		s.rxMax = max(s.rxMax, seq)
		s.rxCount++
		s.rxBytes += uint64(n)
		s.rxLast, s.rxLastAt = seq, time.Now()
		if kind != kindReport && !s.reportDue {
			s.reportDue = true
			time.AfterFunc(reportDelay, s.sendReport)
		}
		switch kind {
		case kindKCP:
			if s.kcp != nil {
				s.kcp.Input(payload, kcp.IKCP_PACKET_REGULAR, true)
				s.drainLocked()
			}
		case kindReport:
			s.reportLocked(payload)
		}
		s.mu.Unlock()
		if kind == kindClose {
			s.shutdown(false)
			return
		}
	}
}

// drainLocked 把 KCP 收好的消息挪进 inbox，攒到 maxInbox 就停：读的人不读，KCP 的接收窗口就会满，对方随之停下。
func (s *Stream) drainLocked() {
	buf := make([]byte, kcpMSS)
	for len(s.inbox) < maxInbox {
		n := s.kcp.Recv(buf)
		if n < 0 {
			break
		}
		s.inbox = append(s.inbox, buf[:n]...)
	}
	s.cond.Broadcast()
}

// sendReport 是 13.5 的接收报告：36 字节，全部大端。
func (s *Stream) sendReport() {
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return
	}
	body := binary.BigEndian.AppendUint64(nil, s.rxMax)
	body = binary.BigEndian.AppendUint64(body, s.rxCount)
	body = binary.BigEndian.AppendUint64(body, s.rxBytes)
	body = binary.BigEndian.AppendUint64(body, s.rxLast)
	body = binary.BigEndian.AppendUint32(body, uint32(time.Since(s.rxLastAt).Microseconds()))
	s.reportDue = false
	s.mu.Unlock()
	s.send(kindReport, body)
}

// reportLocked 由对方的报告估丢包：序号前进了多少、对方收到了多少。丢得多就降速，没丢且还有包排着就慢慢提速。
func (s *Stream) reportLocked(payload []byte) {
	if len(payload) < 36 {
		return
	}
	peerMax, peerCount := binary.BigEndian.Uint64(payload), binary.BigEndian.Uint64(payload[8:])
	if s.peerSeen && peerMax > s.peerMax {
		sent := float64(peerMax - s.peerMax)
		got := float64(peerCount - s.peerCount)
		loss := 1 - got/sent
		switch {
		case loss > 0.05:
			s.rate = max(s.rate*0.75, minRate)
		case len(s.queue) > 0:
			s.rate = min(s.rate*1.1, maxRate)
		}
	}
	s.peerMax, s.peerCount, s.peerSeen = peerMax, peerCount, true
}

// Read 读字节流。
func (s *Stream) Read(p []byte) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	for len(s.inbox) == 0 && !s.closed {
		s.cond.Wait()
	}
	if len(s.inbox) == 0 {
		return 0, io.EOF
	}
	n := copy(p, s.inbox)
	s.inbox = s.inbox[n:]
	if s.kcp != nil {
		s.drainLocked()
	}
	return n, nil
}

// Write 把字节切成不超过一个 MSS 的 KCP 消息；发送缓冲满了就等。
func (s *Stream) Write(p []byte) (int, error) {
	written := 0
	s.mu.Lock()
	defer s.mu.Unlock()
	for len(p) > 0 {
		for !s.closed && s.kcp.WaitSnd() >= kcpWindow {
			s.cond.Wait()
		}
		if s.closed {
			return written, errStreamClosed
		}
		n := min(len(p), kcpMSS)
		s.kcp.Send(p[:n])
		written += n
		p = p[n:]
	}
	return written, nil
}

// Close 告诉对方要关了（kind 3 发三遍，尽力而为），然后关掉路径。
func (s *Stream) Close() error {
	s.shutdown(true)
	return nil
}

func (s *Stream) shutdown(notify bool) {
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return
	}
	s.closed = true
	s.cond.Broadcast()
	s.mu.Unlock()
	if notify {
		for range 3 {
			s.send(kindClose, nil)
		}
	}
	s.pc.Close()
	if s.closer != nil {
		s.closer.Close()
	}
}
