// Package msg 是「一条有消息边界的双向通道」：协议第 6、7、10–12 节的通道都只认这个接口，
// 所以同一份通道代码既跑在网关的 WebSocket 上，也跑在第 13 节链路的一个复用通道上。
package msg

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"time"
)

// Message 是通道里的一条消息：文本（一个 JSON 对象）或二进制。
type Message struct {
	Binary bool
	Data   []byte
}

// Conn 是一条通道。Write 可以并发调用；Read 只由一个 goroutine 调用。
// Read 的 ctx 被取消时通道随之关闭（WebSocket 的实现就是这样），所以等待超时不要用 ctx，用 EndAfter。
type Conn interface {
	Read(ctx context.Context) (Message, error)
	Write(ctx context.Context, m Message) error
	// Close 以关闭码结束通道。重复调用无害。
	Close(code int, reason string) error
}

// CloseError 是对方以关闭码结束了通道。没有关闭码就断了时 Read 返回别的错误。
type CloseError struct {
	Code   int
	Reason string
}

func (e *CloseError) Error() string { return fmt.Sprintf("closed with %d %s", e.Code, e.Reason) }

// CloseCode 取出对方的关闭码，没有时为 0。
func CloseCode(err error) int {
	var closed *CloseError
	if errors.As(err, &closed) {
		return closed.Code
	}
	return 0
}

// Text 编码一个 JSON 对象成文本消息。
func Text(value any) Message {
	body, err := json.Marshal(value)
	if err != nil {
		panic(err)
	}
	return Message{Data: body}
}

// WriteJSON 发一条文本消息。
func WriteJSON(ctx context.Context, c Conn, value any) error {
	return c.Write(ctx, Text(value))
}

// Unavailable 是 6.5 的结束消息。
type Unavailable struct {
	T          string `json:"t"`
	Code       string `json:"code"`
	Message    string `json:"message,omitempty"`
	Cause      string `json:"cause,omitempty"`
	HelperCode string `json:"helperCode,omitempty"`
}

// End 按 6.5 结束一路通道：先一条 unavailable，再以关闭码关闭。
func End(c Conn, closeCode int, code, message string) {
	EndWith(c, closeCode, Unavailable{Code: code, Message: message})
}

// EndWith 同 End，可以带 cause、helperCode。
func EndWith(c Conn, closeCode int, u Unavailable) {
	u.T = "unavailable"
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	_ = WriteJSON(ctx, c, u)
	_ = c.Close(closeCode, u.Code)
}

// EndAfter 在 d 之后以 4400 bad_request 结束通道，除非先调用了返回的 stop。
// 「start 必须握手后 5 秒内到」用它：Read 不能带超时（见 Conn）。
func EndAfter(c Conn, d time.Duration, message string) (stop func() bool) {
	timer := time.AfterFunc(d, func() { End(c, 4400, "bad_request", message) })
	return timer.Stop
}

// Head 只读一条文本消息里的 "t"，用来分派。
func Head(m Message) string {
	if m.Binary {
		return ""
	}
	var head struct {
		T string `json:"t"`
	}
	if json.Unmarshal(m.Data, &head) != nil {
		return ""
	}
	return head.T
}

// Pinger 是能发传输层 ping 的通道（WebSocket）。
type Pinger interface {
	Ping(ctx context.Context) error
}
