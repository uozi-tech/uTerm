package ice

import (
	"bytes"
	"context"
	"crypto/rand"
	"io"
	"testing"
	"time"
)

func TestDatagramSealOpenAndReplay(t *testing.T) {
	secret := bytes.Repeat([]byte{3}, 32)
	attempt := "attempt-0123456789"
	c2e, _ := directionKeys(secret, attempt, "c2e")
	s := sealer{k: c2e}
	o := opener{k: c2e}
	first := s.seal(kindKCP, []byte("hello"))
	if len(first) != headerSize+5+tagSize {
		t.Fatalf("datagram is %d bytes", len(first))
	}
	if kind, seq, payload, err := o.open(first); err != nil || kind != kindKCP || seq != 1 || string(payload) != "hello" {
		t.Fatalf("open: %d %d %q %v", kind, seq, payload, err)
	}
	if _, _, _, err := o.open(first); err == nil {
		t.Fatal("a datagram was accepted twice")
	}
	// check 另数序号，不和业务的冲突。
	check := s.seal(kindCheck, make([]byte, checkSize))
	if len(check) != maxDatagram {
		t.Fatalf("check datagram is %d bytes, want %d", len(check), maxDatagram)
	}
	if _, seq, _, err := o.open(check); err != nil || seq != 1 {
		t.Fatalf("check: %d %v", seq, err)
	}
	// 另一个方向的钥匙解不开。
	e2c, _ := directionKeys(secret, attempt, "e2c")
	if _, _, _, err := (&opener{k: e2c}).open(s.seal(kindKCP, nil)); err == nil {
		t.Fatal("opened with the other direction's key")
	}
	// 比最大序号旧 4096 以上的丢掉。
	var old [][]byte
	for range 5000 {
		old = append(old, s.seal(kindReport, nil))
	}
	o.open(old[len(old)-1])
	if _, _, _, err := o.open(old[0]); err == nil {
		t.Fatal("accepted a datagram more than 4096 behind")
	}
	if _, _, _, err := o.open(old[len(old)-2]); err != nil {
		t.Fatalf("rejected a recent out-of-order datagram: %v", err)
	}
}

// 本机两端经 ICE 互通：交换地址、确认路径、KCP 上来回 4 MiB。
func TestLocalICEStream(t *testing.T) {
	secret := bytes.Repeat([]byte{5}, 32)
	attempt := "local-attempt-0123456789"
	cfg := Config{LoopbackOnly: true}
	served := make(chan io.ReadWriteCloser, 1)
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	client, err := Dial(ctx, cfg, secret, attempt, func(offer string) (string, error) {
		return Answer(cfg, secret, attempt, offer, func(rw io.ReadWriteCloser) { served <- rw })
	})
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	var endpoint io.ReadWriteCloser
	select {
	case endpoint = <-served:
	case <-ctx.Done():
		t.Fatal("endpoint never got the stream")
	}
	defer endpoint.Close()
	go io.Copy(endpoint, endpoint) // 端点原样回送
	data := make([]byte, 4<<20)
	rand.Read(data)
	go client.Write(data)
	back := make([]byte, len(data))
	if _, err := io.ReadFull(client, back); err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(back, data) {
		t.Fatal("echoed bytes differ")
	}
}
