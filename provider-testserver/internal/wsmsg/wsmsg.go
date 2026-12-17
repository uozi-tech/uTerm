// Package wsmsg 把一条 coder/websocket 的连接包成 msg.Conn。换别的 WebSocket 库（gorilla/websocket）时只换这一个包。
package wsmsg

import (
	"context"
	"errors"
	"sync"

	"github.com/coder/websocket"

	"uterm.local/provider-testserver/internal/msg"
)

// Wrap 把一条 WebSocket 包成 msg.Conn；它也实现 msg.Pinger。
func Wrap(c *websocket.Conn) msg.Conn {
	return &wsConn{c: c}
}

type wsConn struct {
	c    *websocket.Conn
	once sync.Once
}

func (w *wsConn) Read(ctx context.Context) (msg.Message, error) {
	kind, data, err := w.c.Read(ctx)
	if err != nil {
		if status := websocket.CloseStatus(err); status != -1 {
			var ce websocket.CloseError
			reason := ""
			if errors.As(err, &ce) {
				reason = ce.Reason
			}
			return msg.Message{}, &msg.CloseError{Code: int(status), Reason: reason}
		}
		return msg.Message{}, err
	}
	return msg.Message{Binary: kind == websocket.MessageBinary, Data: data}, nil
}

func (w *wsConn) Write(ctx context.Context, m msg.Message) error {
	kind := websocket.MessageText
	if m.Binary {
		kind = websocket.MessageBinary
	}
	return w.c.Write(ctx, kind, m.Data)
}

func (w *wsConn) Close(code int, reason string) error {
	var err error
	w.once.Do(func() { err = w.c.Close(websocket.StatusCode(code), reason) })
	return err
}

// Ping 发一个 WebSocket 层的 ping 并等 pong（6.4）。链路上的通道没有它：13.4 有自己的保活。
func (w *wsConn) Ping(ctx context.Context) error { return w.c.Ping(ctx) }
