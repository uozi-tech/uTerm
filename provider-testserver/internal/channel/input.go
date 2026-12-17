package channel

import (
	"context"
	"encoding/json"
	"math"

	"uterm.local/provider-testserver/internal/msg"
)

const (
	maxInputMessage = 1 << 20
	maxBadInputs    = 50
	maxClipboard    = 256 * 1024
)

type inputMessage struct {
	T      string   `json:"t"`
	X      *float64 `json:"x"`
	Y      *float64 `json:"y"`
	Button string   `json:"button"`
	Down   *bool    `json:"down"`
	DX     *float64 `json:"dx"`
	DY     *float64 `json:"dy"`
	Code   string   `json:"code"`
	Text   *string  `json:"text"`
}

// serveInput 是 7.2 的 pointer 档：参考 Provider 没有真的桌面，只核对消息合不合格，
// 不合格的回 error，连续 50 条不合格就断开。
func (s *Server) serveInput(conn msg.Conn) {
	ctx := context.Background()
	hello := map[string]any{"t": "hello"}
	if fx := s.cfg.Screen; fx != nil && fx.Width > 0 {
		hello["display"] = []int{fx.Width, fx.Height}
	}
	if msg.WriteJSON(ctx, conn, hello) != nil {
		return
	}
	bad := 0
	for {
		m, err := conn.Read(ctx)
		if err != nil {
			return
		}
		if problem := checkPointerInput(m); problem != "" {
			bad++
			if bad >= maxBadInputs {
				msg.End(conn, 4400, "bad_request", "too many invalid messages")
				return
			}
			if msg.WriteJSON(ctx, conn, map[string]string{"t": "error", "message": problem}) != nil {
				return
			}
			continue
		}
		bad = 0
	}
}

func checkPointerInput(m msg.Message) string {
	if m.Binary || len(m.Data) > maxInputMessage {
		return "expected a JSON text message"
	}
	var in inputMessage
	if json.Unmarshal(m.Data, &in) != nil {
		return "not JSON"
	}
	finite := func(v *float64) bool { return v != nil && !math.IsNaN(*v) && !math.IsInf(*v, 0) }
	switch in.T {
	case "move":
		if !finite(in.X) || !finite(in.Y) {
			return "move needs x and y"
		}
	case "button":
		if (in.Button != "left" && in.Button != "right" && in.Button != "middle") || in.Down == nil {
			return "button needs button and down"
		}
	case "wheel":
		if !finite(in.DX) || !finite(in.DY) || math.Abs(*in.DX) > 4000 || math.Abs(*in.DY) > 4000 {
			return "wheel needs dx and dy of at most 4000"
		}
	case "key":
		if in.Code == "" || in.Down == nil {
			return "key needs code and down"
		}
	case "clipboard":
		if in.Text == nil || len(*in.Text) > maxClipboard {
			return "clipboard needs text of at most 256 KiB"
		}
	case "release":
	default:
		return "unknown message"
	}
	return ""
}
