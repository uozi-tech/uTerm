package channel

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"math"
	"sync"
	"time"

	"uterm.local/provider-testserver/internal/msg"
)

// 6.2 的帧类型。
const (
	frameHello  = 1
	frameConfig = 2
	frameVideo  = 3
	frameStats  = 5
	framePong   = 7
)

const (
	maxClientMessage = 2048
	maxClientRate    = 200
	pauseLimit       = 10 * time.Minute
)

type screenStart struct {
	Protocol int      `json:"protocol"`
	Codecs   []string `json:"codecs"`
	MaxFps   int      `json:"maxFps"`
	Window   int      `json:"window"`
}

// screenState 是一路画面的流控状态（6.3），读写两个 goroutine 共用。
type screenState struct {
	mu       sync.Mutex
	sent     uint32 // 最后一个发出的画面帧序号
	acked    uint32
	paused   bool
	pausedAt time.Time
	restart  bool // 欠着一帧关键帧：下一帧从录像的第一帧（关键帧）开始
	maxFps   int
}

func screenFrame(kind byte, flags byte, epoch uint16, seq uint32, payload []byte) msg.Message {
	head := make([]byte, 16, 16+len(payload))
	head[0], head[1] = kind, flags
	binary.BigEndian.PutUint16(head[2:], epoch)
	binary.BigEndian.PutUint32(head[4:], seq)
	if seq != 0 {
		binary.BigEndian.PutUint64(head[8:], uint64(time.Now().UnixMicro()))
	}
	return msg.Message{Binary: true, Data: append(head, payload...)}
}

func jsonFrame(kind byte, value any) msg.Message {
	body, _ := json.Marshal(value)
	return screenFrame(kind, 0, 0, 0, body)
}

// serveScreen 回放录像：hello、config，然后按 maxFps 发画面帧，遵守确认窗口、暂停与关键帧请求。
func (s *Server) serveScreen(conn msg.Conn) {
	fx := s.cfg.Screen
	m, ok := readStart(conn)
	if !ok {
		return
	}
	var start screenStart
	if json.Unmarshal(m.Data, &start) != nil || start.Protocol != 1 {
		msg.End(conn, 4400, "bad_request", "start needs protocol 1")
		return
	}
	known := []string{}
	for _, c := range start.Codecs {
		if c == "hevc" || c == "h264" || c == "jpeg" {
			known = append(known, c)
		}
	}
	ctx := context.Background()
	if conn.Write(ctx, jsonFrame(frameHello, map[string]any{"protocol": 1, "version": "provider-testserver", "codecs": known})) != nil {
		return
	}
	usable := false
	for _, c := range known {
		usable = usable || c == fx.Codec
	}
	if !usable {
		msg.EndWith(conn, 4500, msg.Unavailable{Code: "helper_failed", HelperCode: "encoder_unavailable"})
		return
	}
	maxFps := start.MaxFps
	if maxFps <= 0 {
		maxFps = 30
	}
	maxFps = min(max(maxFps, 1), 120)
	window := start.Window
	if window <= 0 {
		window = min(max(int(math.Ceil(float64(maxFps)*0.3)), 3), 36)
	}
	config := map[string]any{}
	for k, v := range fx.Config {
		config[k] = v
	}
	config["maxFps"], config["window"] = maxFps, window
	if conn.Write(ctx, jsonFrame(frameConfig, config)) != nil {
		return
	}
	st := &screenState{maxFps: maxFps}
	done := make(chan struct{})
	go s.screenSender(conn, st, uint32(window), done)
	s.screenReader(conn, st)
	close(done)
}

func (s *Server) screenSender(conn msg.Conn, st *screenState, window uint32, done <-chan struct{}) {
	fx := s.cfg.Screen
	ctx := context.Background()
	stats := time.NewTicker(time.Second)
	defer stats.Stop()
	ping := time.NewTicker(8 * time.Second)
	defer ping.Stop()
	pinger, canPing := conn.(msg.Pinger)
	index := 0
	for {
		st.mu.Lock()
		interval := time.Second / time.Duration(st.maxFps)
		st.mu.Unlock()
		select {
		case <-done:
			return
		case <-stats.C:
			st.mu.Lock()
			body := map[string]any{"sent": st.sent, "acked": st.acked, "paused": st.paused}
			pausedTooLong := st.paused && time.Since(st.pausedAt) > pauseLimit
			st.mu.Unlock()
			if pausedTooLong {
				msg.EndWith(conn, 4408, msg.Unavailable{Code: "client_timeout", Cause: "paused"})
				return
			}
			if conn.Write(ctx, jsonFrame(frameStats, body)) != nil {
				return
			}
			continue
		case <-ping.C:
			if canPing {
				go func() {
					pingCtx, cancel := context.WithTimeout(ctx, 20*time.Second)
					defer cancel()
					if pinger.Ping(pingCtx) != nil {
						msg.End(conn, 4408, "client_timeout", "")
					}
				}()
			}
			continue
		case <-time.After(interval):
		}
		st.mu.Lock()
		owed := st.restart
		// 欠着一帧关键帧（key、resume）时可以越过满窗口一帧（6.3）。
		full := st.sent-st.acked >= window && !(owed && st.sent-st.acked == window)
		if st.paused || full {
			st.mu.Unlock()
			continue
		}
		if st.restart {
			index, st.restart = 0, false
		}
		st.sent++
		seq := st.sent
		st.mu.Unlock()
		f := fx.Frames[index]
		var flags byte
		if f.Key {
			flags = 1
		}
		if conn.Write(ctx, screenFrame(frameVideo, flags, 1, seq, f.Data)) != nil {
			return
		}
		index = (index + 1) % len(fx.Frames)
	}
}

func (s *Server) screenReader(conn msg.Conn, st *screenState) {
	ctx := context.Background()
	second, count := time.Now(), 0
	for {
		m, err := conn.Read(ctx)
		if err != nil {
			return
		}
		if time.Since(second) >= time.Second {
			second, count = time.Now(), 0
		}
		count++
		if m.Binary || len(m.Data) > maxClientMessage || count > maxClientRate {
			msg.End(conn, 4400, "bad_request", "message too large, too many, or binary")
			return
		}
		var body struct {
			T   string `json:"t"`
			Seq uint32 `json:"seq"`
			Max int    `json:"max"`
			ID  *int64 `json:"id"`
		}
		_ = json.Unmarshal(m.Data, &body)
		st.mu.Lock()
		switch body.T {
		case "ack":
			if body.Seq > st.acked && body.Seq <= st.sent {
				st.acked = body.Seq
			}
		case "fps":
			st.maxFps = min(max(body.Max, 1), 120)
		case "pause":
			if !st.paused {
				st.paused, st.pausedAt = true, time.Now()
			}
		case "resume":
			if st.paused {
				st.paused, st.restart = false, true
			}
		case "key":
			st.restart = true
		}
		st.mu.Unlock()
		if body.T == "ping" && body.ID != nil && *body.ID >= 0 {
			if conn.Write(ctx, jsonFrame(framePong, map[string]any{"id": *body.ID, "us": time.Now().UnixMicro()})) != nil {
				return
			}
		}
	}
}
