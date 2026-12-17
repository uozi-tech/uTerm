package server

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
	"time"

	"uterm.local/provider-testserver/internal/channel"
	"uterm.local/provider-testserver/internal/msg"
)

func withScreen(t *testing.T) func(*Config) {
	dir := t.TempDir()
	config := `{"codec":"h264","codecString":"avc1.640028","description":"AAAA","codedWidth":64,"codedHeight":32,
		"source":{"width":64,"height":32,"coordinateScale":1}}`
	os.WriteFile(filepath.Join(dir, "config.json"), []byte(config), 0o644)
	os.WriteFile(filepath.Join(dir, "0001.key.au"), []byte{0, 0, 0, 1, 0x65}, 0o644)
	os.WriteFile(filepath.Join(dir, "0002.au"), []byte{0, 0, 0, 1, 0x41}, 0o644)
	fx, err := channel.LoadFixture(dir)
	if err != nil {
		t.Fatal(err)
	}
	return func(c *Config) { c.Channel.Screen = fx }
}

type screenFrame struct {
	kind  byte
	flags byte
	epoch uint16
	seq   uint32
	body  []byte
}

// nextFrame 读下一个画面帧以外也照收；skip 里的类型（stats）跳过。
func nextFrame(t *testing.T, conn msg.Conn, skip ...byte) screenFrame {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	for {
		m, err := conn.Read(ctx)
		if err != nil {
			t.Fatalf("read: %v", err)
		}
		if !m.Binary || len(m.Data) < 16 {
			t.Fatalf("not a frame: %q", m.Data)
		}
		f := screenFrame{kind: m.Data[0], flags: m.Data[1], epoch: binary.BigEndian.Uint16(m.Data[2:]),
			seq: binary.BigEndian.Uint32(m.Data[4:]), body: m.Data[16:]}
		skipped := false
		for _, k := range skip {
			skipped = skipped || f.kind == k
		}
		if !skipped {
			return f
		}
	}
}

func TestScreenReplayHonoursWindow(t *testing.T) {
	s := start(t, withScreen(t))
	sess := open(t, authorized(t, s), "display", []string{"screen", "input"}, nil)
	conn := gateway(t, sess, "screen")
	send(t, conn, map[string]any{"t": "start", "protocol": 1, "codecs": []string{"hevc", "h264"}, "maxFps": 120, "window": 3})
	hello := nextFrame(t, conn)
	var helloBody struct{ Codecs []string }
	json.Unmarshal(hello.body, &helloBody)
	if hello.kind != 1 || len(helloBody.Codecs) != 2 {
		t.Fatalf("hello %+v %s", hello, hello.body)
	}
	config := nextFrame(t, conn, 5, 7)
	var cfg map[string]any
	json.Unmarshal(config.body, &cfg)
	if config.kind != 2 || cfg["window"] != float64(3) || cfg["maxFps"] != float64(120) {
		t.Fatalf("config %s", config.body)
	}
	// 录像两帧循环：奇数序号是关键帧。
	for want := uint32(1); want <= 3; want++ {
		f := nextFrame(t, conn, 5)
		if f.kind != 3 || f.seq != want || f.epoch != 1 || (want%2 == 1) != (f.flags&1 == 1) {
			t.Fatalf("frame %d: %+v", want, f)
		}
	}
	// 窗口满了：确认一帧才会来第四帧。
	send(t, conn, map[string]any{"t": "ack", "seq": 1})
	if f := nextFrame(t, conn, 5); f.seq != 4 {
		t.Fatalf("after ack: %+v", f)
	}
	send(t, conn, map[string]any{"t": "ping", "id": 9})
	if pong := nextFrame(t, conn, 3, 5); pong.kind != 7 {
		t.Fatalf("pong %+v", pong)
	}
}

func TestScreenWithoutUsableCodec(t *testing.T) {
	s := start(t, withScreen(t))
	sess := open(t, authorized(t, s), "display", []string{"screen"}, nil)
	conn := gateway(t, sess, "screen")
	send(t, conn, map[string]any{"t": "start", "protocol": 1, "codecs": []string{"hevc"}})
	nextFrame(t, conn) // hello
	got := collect(t, conn, 5*time.Second, func(s *stream) bool { return false })
	u := got.text("unavailable")
	if msg.CloseCode(got.err) != 4500 || u["helperCode"] != "encoder_unavailable" {
		t.Fatalf("%v %v", got.err, got.texts)
	}
}

func TestInputHelloAndErrors(t *testing.T) {
	s := start(t, withScreen(t))
	sess := open(t, authorized(t, s), "display", []string{"screen", "input"}, nil)
	if sess.Channels["input"] == nil {
		t.Fatalf("no input in %+v", sess)
	}
	var profile struct{ Profile string }
	json.Unmarshal(sess.Channels["input"], &profile)
	conn := gateway(t, sess, "input")
	var hello struct {
		T       string
		Display []int
	}
	readJSON(t, conn, &hello)
	if hello.T != "hello" || len(hello.Display) != 2 || profile.Profile != "pointer" {
		t.Fatalf("hello %+v profile %q", hello, profile.Profile)
	}
	send(t, conn, map[string]any{"t": "move", "x": 0.5, "y": 0.5})
	send(t, conn, map[string]any{"t": "touch", "phase": "down", "x": 0.5, "y": 0.5})
	var reply map[string]any
	readJSON(t, conn, &reply)
	if reply["t"] != "error" {
		t.Fatalf("a touch on a pointer target: %v", reply)
	}
}
