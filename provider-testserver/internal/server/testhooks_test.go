package server

import (
	"context"
	"encoding/json"
	"net/http"
	"slices"
	"testing"
	"time"

	"uterm.local/provider-testserver/internal/msg"
)

// 互通测试用的控制口：掐断某种通道开着的连接（1011，终端留着等人接回），列出还在的终端。
func TestTestHooksDropConnectionsAndListTerminals(t *testing.T) {
	s := start(t, nil)
	sess := open(t, authorized(t, s), "shell", []string{"terminal"}, nil)
	conn := gateway(t, sess, "terminal")
	h := startTerminal(t, conn, nil)

	var listed struct{ Terminals []string }
	getJSON(t, s.Base+"/test/terminals", &listed)
	if !slices.Contains(listed.Terminals, h.Terminal) {
		t.Fatalf("terminal %q not listed: %v", h.Terminal, listed.Terminals)
	}

	resp, err := http.Post(s.Base+"/test/drop/terminal", "application/json", nil)
	if err != nil {
		t.Fatal(err)
	}
	var dropped struct{ Dropped int }
	json.NewDecoder(resp.Body).Decode(&dropped)
	resp.Body.Close()
	if dropped.Dropped != 1 {
		t.Fatalf("dropped %d", dropped.Dropped)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	for {
		if _, err := conn.Read(ctx); err != nil {
			if code := msg.CloseCode(err); code != 1011 {
				t.Fatalf("close code %d (%v)", code, err)
			}
			break
		}
	}
	// 掐断不是结束：终端还在，等人接回。
	getJSON(t, s.Base+"/test/terminals", &listed)
	if !slices.Contains(listed.Terminals, h.Terminal) {
		t.Fatalf("terminal gone after a drop: %v", listed.Terminals)
	}
}

func getJSON(t *testing.T, url string, into any) {
	t.Helper()
	resp, err := http.Get(url)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	if err := json.NewDecoder(resp.Body).Decode(into); err != nil {
		t.Fatal(err)
	}
}
