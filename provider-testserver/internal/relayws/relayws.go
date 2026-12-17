// Package relayws 是 13.1 的 relay-ws：一个极简的中继，把客户端的一条 WebSocket 与端点回拨的一条 WebSocket 对接起来，
// 二进制消息连起来就是链路的字节流。中继只转发密文。
package relayws

import (
	"context"
	"errors"
	"io"
	"net"
	"net/http"
	"strings"
	"sync"
	"time"

	"github.com/coder/websocket"
)

// maxMessage 是一条二进制消息的上限：13.1 规定至多 64 KiB。
const maxMessage = 64 * 1024

// pairTimeout 是客户端等端点回拨的时限。
const pairTimeout = 10 * time.Second

// Relay 是中继本身。Validate 认客户端子协议里的凭据；有客户端连上时 OnClient 通知端点回拨（同一进程里代替 Provider 的信令）。
type Relay struct {
	Validate func(token string) bool
	OnClient func(token string)

	mu      sync.Mutex
	waiting map[string][]chan *leg
}

// leg 是端点回拨的那一条；done 在对接结束时关闭。
type leg struct {
	conn *websocket.Conn
	done chan struct{}
}

// New 建一个中继。
func New(validate func(string) bool, onClient func(string)) *Relay {
	return &Relay{Validate: validate, OnClient: onClient, waiting: map[string][]chan *leg{}}
}

// Handler 有两个路径：/client 给客户端，/endpoint 给端点回拨。
func (r *Relay) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /client", r.client)
	mux.HandleFunc("GET /endpoint", r.endpoint)
	return mux
}

func firstProtocol(req *http.Request) string {
	offered, _, _ := strings.Cut(req.Header.Get("Sec-WebSocket-Protocol"), ",")
	return strings.TrimSpace(offered)
}

func (r *Relay) client(w http.ResponseWriter, req *http.Request) {
	token := firstProtocol(req)
	if token == "" || !r.Validate(token) {
		http.Error(w, "credential not accepted", http.StatusUnauthorized)
		return
	}
	c, err := websocket.Accept(w, req, &websocket.AcceptOptions{Subprotocols: []string{token}})
	if err != nil {
		return
	}
	paired := make(chan *leg, 1)
	r.mu.Lock()
	r.waiting[token] = append(r.waiting[token], paired)
	r.mu.Unlock()
	go r.OnClient(token)
	select {
	case peer := <-paired:
		if peer == nil {
			c.Close(websocket.StatusTryAgainLater, "endpoint did not answer")
			return
		}
		splice(c, peer.conn)
		close(peer.done)
	case <-time.After(pairTimeout):
		r.mu.Lock()
		list := r.waiting[token]
		for i, ch := range list {
			if ch == paired {
				r.waiting[token] = append(list[:i], list[i+1:]...)
			}
		}
		r.mu.Unlock()
		// 端点恰好在超时的同时拿走了这个位置：放掉它那一条。
		select {
		case late := <-paired:
			if late != nil {
				late.conn.Close(websocket.StatusTryAgainLater, "")
				close(late.done)
			}
		default:
		}
		c.Close(websocket.StatusTryAgainLater, "endpoint did not answer")
	}
}

func (r *Relay) endpoint(w http.ResponseWriter, req *http.Request) {
	token := firstProtocol(req)
	r.mu.Lock()
	list := r.waiting[token]
	var paired chan *leg
	if len(list) > 0 {
		paired, r.waiting[token] = list[0], list[1:]
	}
	if len(r.waiting[token]) == 0 {
		delete(r.waiting, token)
	}
	r.mu.Unlock()
	if paired == nil {
		http.Error(w, "nobody is waiting", http.StatusNotFound)
		return
	}
	c, err := websocket.Accept(w, req, &websocket.AcceptOptions{Subprotocols: []string{token}})
	if err != nil {
		close(paired)
		return
	}
	l := &leg{conn: c, done: make(chan struct{})}
	paired <- l
	// 对接由客户端那一侧的 goroutine 做，这里等它结束。
	<-l.done
}

// splice 两个方向各自原样搬二进制消息，任一端结束两端一起关。
func splice(a, b *websocket.Conn) {
	a.SetReadLimit(maxMessage)
	b.SetReadLimit(maxMessage)
	done := make(chan struct{}, 2)
	pump := func(from, to *websocket.Conn) {
		for {
			kind, data, err := from.Read(context.Background())
			if err != nil || kind != websocket.MessageBinary || to.Write(context.Background(), websocket.MessageBinary, data) != nil {
				break
			}
		}
		done <- struct{}{}
	}
	go pump(a, b)
	go pump(b, a)
	<-done
	a.Close(websocket.StatusNormalClosure, "")
	b.Close(websocket.StatusNormalClosure, "")
}

// Stream 把一条 WebSocket 当成字节流：读拼接二进制消息，写按 64 KiB 切。客户端与端点都用它。
func Stream(c *websocket.Conn) io.ReadWriteCloser {
	return &splitWriter{Conn: websocket.NetConn(context.Background(), c, websocket.MessageBinary)}
}

type splitWriter struct{ net.Conn }

func (s *splitWriter) Write(p []byte) (int, error) {
	written := 0
	for len(p) > 0 {
		n, err := s.Conn.Write(p[:min(len(p), maxMessage)])
		written += n
		if err != nil {
			return written, err
		}
		p = p[n:]
	}
	return written, nil
}

// Dial 连中继的一个路径，提出 token 作子协议并要求被选中。httpClient 为 nil 时用默认的（按系统信任链验证书）。
func Dial(ctx context.Context, url, token string, httpClient *http.Client) (*websocket.Conn, error) {
	opts := &websocket.DialOptions{Subprotocols: []string{token}, HTTPClient: httpClient}
	c, _, err := websocket.Dial(ctx, url, opts)
	if err != nil {
		return nil, err
	}
	if c.Subprotocol() != token {
		c.CloseNow()
		return nil, errors.New("relay did not select the credential")
	}
	return c, nil
}
