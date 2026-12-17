package relayws

import (
	"bytes"
	"context"
	"crypto/rand"
	"io"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

// 一次写 200 KiB：写端按 64 KiB 切成几条消息，中继（读上限 64 KiB）照样转过去，另一头连起来一字不差。
func TestStreamSplitsWritesAt64KiB(t *testing.T) {
	served := make(chan io.ReadWriteCloser, 1)
	var relay *Relay
	server := httptest.NewServer(nil)
	defer server.Close()
	url := "ws" + strings.TrimPrefix(server.URL, "http")
	relay = New(func(token string) bool { return token == "tok" }, func(token string) {
		c, err := Dial(context.Background(), url+"/endpoint", token, nil)
		if err == nil {
			served <- Stream(c)
		}
	})
	server.Config.Handler = relay.Handler()

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	c, err := Dial(ctx, url+"/client", "tok", nil)
	if err != nil {
		t.Fatal(err)
	}
	client := Stream(c)
	defer client.Close()
	var endpoint io.ReadWriteCloser
	select {
	case endpoint = <-served:
	case <-ctx.Done():
		t.Fatal("the endpoint was never paired")
	}
	defer endpoint.Close()
	data := make([]byte, 200*1024)
	rand.Read(data)
	go client.Write(data)
	got := make([]byte, len(data))
	if _, err := io.ReadFull(endpoint, got); err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got, data) {
		t.Fatal("bytes differ after the relay")
	}
}

func TestWrongTokenIsRefused(t *testing.T) {
	relay := New(func(string) bool { return false }, func(string) {})
	server := httptest.NewServer(relay.Handler())
	defer server.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if _, err := Dial(ctx, "ws"+strings.TrimPrefix(server.URL, "http")+"/client", "nope", nil); err == nil {
		t.Fatal("a wrong token was accepted")
	}
}
