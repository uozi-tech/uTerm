package server

import (
	"bytes"
	"context"
	"encoding/json"
	"strings"
	"testing"
	"time"

	"uterm.local/provider-testserver/internal/client"
	"uterm.local/provider-testserver/internal/msg"
)

// start 起一个参考 Provider：自动批准、走网关、/bin/sh、临时主目录。
func start(t *testing.T, mutate func(*Config)) *Server {
	t.Helper()
	cfg := Config{BasePath: "/prov"}
	cfg.Control.Name = "Test"
	cfg.Control.AutoApprove = true
	cfg.Control.Gateway = true
	cfg.Channel.Shell = "/bin/sh"
	cfg.Channel.Home = t.TempDir()
	cfg.Channel.DetachSeconds = 30
	cfg.Channel.KillGrace = time.Second
	if mutate != nil {
		mutate(&cfg)
	}
	s, err := Start(cfg)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(s.Close)
	return s
}

// authorized 是一台已经换到令牌的设备。
func authorized(t *testing.T, s *Server) *client.Device {
	t.Helper()
	d := client.NewDevice(s.Base)
	if err := d.Authorize(); err != nil {
		t.Fatal(err)
	}
	return d
}

func open(t *testing.T, d *client.Device, target string, want, kinds []string) *client.Session {
	t.Helper()
	sess, resp, err := d.Open(target, want, kinds)
	if err != nil {
		t.Fatal(err)
	}
	if sess == nil {
		t.Fatalf("open: %d %s", resp.Status, resp.Body)
	}
	return sess
}

func gateway(t *testing.T, sess *client.Session, name string) msg.Conn {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	conn, err := client.DialGateway(ctx, sess.URL(name), sess.Subprotocols, nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { conn.Close(1000, "") })
	return conn
}

func send(t *testing.T, conn msg.Conn, value any) {
	t.Helper()
	if err := msg.WriteJSON(context.Background(), conn, value); err != nil {
		t.Fatal(err)
	}
}

// readJSON 读下一条文本消息。
func readJSON(t *testing.T, conn msg.Conn, into any) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	for {
		m, err := conn.Read(ctx)
		if err != nil {
			t.Fatalf("read: %v", err)
		}
		if !m.Binary {
			if err := json.Unmarshal(m.Data, into); err != nil {
				t.Fatal(err)
			}
			return
		}
	}
}

// stream 收集一条通道上的二进制输出与文本消息，直到某个条件满足。
type stream struct {
	out   bytes.Buffer
	texts []map[string]any
	err   error
}

func (s *stream) has(text string) bool { return strings.Contains(s.out.String(), text) }

func (s *stream) text(t string) map[string]any {
	for _, m := range s.texts {
		if m["t"] == t {
			return m
		}
	}
	return nil
}

// collect 一直读，直到 done 返回 true、通道结束，或超时（超时算失败）。
func collect(t *testing.T, conn msg.Conn, timeout time.Duration, done func(*stream) bool) *stream {
	t.Helper()
	s := &stream{}
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	for !done(s) {
		m, err := conn.Read(ctx)
		if err != nil {
			s.err = err
			if ctx.Err() != nil {
				t.Fatalf("timed out; got %q", tail(s.out.String()))
			}
			return s
		}
		if m.Binary {
			s.out.Write(m.Data)
		} else {
			var body map[string]any
			json.Unmarshal(m.Data, &body)
			s.texts = append(s.texts, body)
		}
	}
	return s
}

func tail(s string) string {
	if len(s) > 300 {
		return "…" + s[len(s)-300:]
	}
	return s
}
