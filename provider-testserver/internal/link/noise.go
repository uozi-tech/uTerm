// Package link 是协议第 13.2–13.4 节：开头、Noise_NNpsk0 握手与加密、通道复用。
// 它跑在任何一条可靠的字节流上（TCP、relay-ws 的 WebSocket、uterm-relay、ICE 上的 KCP）。
package link

import (
	"crypto/rand"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"time"

	"github.com/flynn/noise"
)

const (
	magic   = "UTLK"
	version = 1
	// HandshakeTimeout 是 13.2 的「5 秒内没有收到完整的开头与第一条握手消息」。
	HandshakeTimeout = 5 * time.Second
	maxNoiseMessage  = 65535
)

var suite = noise.NewCipherSuite(noise.DH25519, noise.CipherChaChaPoly, noise.HashSHA256)

// Opening 是 13.2 的明文开头。
func Opening(ticket string) []byte {
	out := make([]byte, 0, 6+len(ticket))
	out = append(out, magic...)
	out = append(out, version, byte(len(ticket)))
	return append(out, ticket...)
}

func readOpening(r io.Reader) (prefix []byte, ticket string, err error) {
	head := make([]byte, 6)
	if _, err := io.ReadFull(r, head); err != nil {
		return nil, "", err
	}
	if string(head[:4]) != magic || head[4] != version || head[5] == 0 {
		return nil, "", errors.New("bad opening")
	}
	body := make([]byte, head[5])
	if _, err := io.ReadFull(r, body); err != nil {
		return nil, "", err
	}
	for _, b := range body {
		if b < 0x21 || b > 0x7e {
			return nil, "", errors.New("ticket is not visible ASCII")
		}
	}
	return append(head, body...), string(body), nil
}

func readFramed(r io.Reader) ([]byte, error) {
	var head [2]byte
	if _, err := io.ReadFull(r, head[:]); err != nil {
		return nil, err
	}
	body := make([]byte, binary.BigEndian.Uint16(head[:]))
	_, err := io.ReadFull(r, body)
	return body, err
}

func appendFramed(out, message []byte) []byte {
	out = binary.BigEndian.AppendUint16(out, uint16(len(message)))
	return append(out, message...)
}

// secure 是握手之后的一条加密流：每条 Noise 传输消息前有两字节长度。
// 只有一个读者、一个写者，各自独占自己的 CipherState，不用锁。
type secure struct {
	rw   io.ReadWriteCloser
	send *noise.CipherState
	recv *noise.CipherState
}

func (s *secure) readMessage() ([]byte, error) {
	sealed, err := readFramed(s.rw)
	if err != nil {
		return nil, err
	}
	return s.recv.Decrypt(nil, nil, sealed)
}

func (s *secure) writeMessage(plain []byte) error {
	sealed, err := s.send.Encrypt(nil, nil, plain)
	if err != nil {
		return err
	}
	if len(sealed) > maxNoiseMessage {
		return fmt.Errorf("noise message of %d bytes", len(sealed))
	}
	_, err = s.rw.Write(appendFramed(nil, sealed))
	return err
}

func handshakeState(initiator bool, prologue, secret []byte) (*noise.HandshakeState, error) {
	if len(secret) != 32 {
		return nil, errors.New("secret must be 32 bytes")
	}
	return noise.NewHandshakeState(noise.Config{
		CipherSuite:           suite,
		Random:                rand.Reader,
		Pattern:               noise.HandshakeNN,
		Initiator:             initiator,
		Prologue:              prologue,
		PresharedKey:          secret,
		PresharedKeyPlacement: 0,
	})
}

// clientHandshake 发开头与第一条握手消息，等第二条。
func clientHandshake(rw io.ReadWriteCloser, ticket string, secret []byte) (*secure, error) {
	prologue := Opening(ticket)
	hs, err := handshakeState(true, prologue, secret)
	if err != nil {
		return nil, err
	}
	first, _, _, err := hs.WriteMessage(nil, nil)
	if err != nil {
		return nil, err
	}
	if _, err := rw.Write(appendFramed(append([]byte(nil), prologue...), first)); err != nil {
		return nil, err
	}
	second, err := readFramed(rw)
	if err != nil {
		return nil, err
	}
	payload, c1, c2, err := hs.ReadMessage(nil, second)
	if err != nil {
		return nil, err
	}
	if len(payload) != 0 || c1 == nil {
		return nil, errors.New("unexpected handshake payload")
	}
	return &secure{rw: rw, send: c1, recv: c2}, nil
}

// Lookup 由 ticket 找会话的 secret 与会话本身；找不到、已失效时 ok 为 false。
type Lookup func(ticket string) (secret []byte, session any, ok bool)

// serverHandshake 读开头与第一条握手消息（限时 HandshakeTimeout）、回第二条，然后等第一条传输消息解开：
// 13.3 规定在那之前不执行任何动作，第一条握手消息可能是录下来重放的。
// 任何不对都返回错误，调用方不作声地断开。
func serverHandshake(rw io.ReadWriteCloser, lookup Lookup, firstWait time.Duration) (*secure, any, []byte, error) {
	timer := time.AfterFunc(HandshakeTimeout, func() { rw.Close() })
	prologue, ticket, err := readOpening(rw)
	if err != nil {
		timer.Stop()
		return nil, nil, nil, err
	}
	first, err := readFramed(rw)
	if !timer.Stop() || err != nil {
		return nil, nil, nil, errors.Join(err, errors.New("handshake timed out"))
	}
	secret, session, ok := lookup(ticket)
	if !ok {
		return nil, nil, nil, errors.New("unknown ticket")
	}
	hs, err := handshakeState(false, prologue, secret)
	if err != nil {
		return nil, nil, nil, err
	}
	if payload, _, _, err := hs.ReadMessage(nil, first); err != nil || len(payload) != 0 {
		return nil, nil, nil, errors.New("bad first handshake message")
	}
	second, c1, c2, err := hs.WriteMessage(nil, nil)
	if err != nil {
		return nil, nil, nil, err
	}
	if _, err := rw.Write(appendFramed(nil, second)); err != nil {
		return nil, nil, nil, err
	}
	s := &secure{rw: rw, send: c2, recv: c1}
	wait := time.AfterFunc(firstWait, func() { rw.Close() })
	plain, err := s.readMessage()
	if !wait.Stop() || err != nil {
		return nil, nil, nil, errors.Join(err, errors.New("no first transport message"))
	}
	return s, session, plain, nil
}
