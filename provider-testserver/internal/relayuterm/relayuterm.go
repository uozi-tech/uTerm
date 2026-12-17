// Package relayuterm 是 13.1 的 relay-uterm：端点以主机身份注册到一台 uterm-relay（协议见 relay/PROTOCOL.md），
// 给每个会话的客户端签一张只能连这台主机的成员证书（member-v2）。
package relayuterm

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"strconv"
	"strings"
	"sync"
	"time"
)

// Config 是 `uterm-relay config` 打出来的那份配置。
type Config struct {
	Host    string `json:"host"`
	Port    int    `json:"port"`
	RelayID string `json:"relayID"`
	Key     string `json:"key"` // 成员私钥，32 字节标量的 base64
}

const (
	magic         = "UTRL"
	frameLimit    = 64 * 1024
	pingInterval  = 60 * time.Second
	requestWindow = 10 * time.Second
)

type frame struct {
	Role    string `json:"role,omitempty"`
	HostID  string `json:"hostID,omitempty"`
	HostKey string `json:"hostKey,omitempty"`
	Session string `json:"session,omitempty"`
	Ticket  string `json:"ticket,omitempty"`
	Sig     string `json:"sig,omitempty"`
	HostSig string `json:"hostSig,omitempty"`
	Member  string `json:"member,omitempty"`
	Cert    string `json:"cert,omitempty"`
	Scope   string `json:"scope,omitempty"`
	Expires int64  `json:"exp,omitempty"`
	Type    string `json:"type,omitempty"`
	OK      bool   `json:"ok,omitempty"`
	Reason  string `json:"reason,omitempty"`
}

// ParseKey 解成员私钥（32 字节标量的 base64）。
func ParseKey(encoded string) (*ecdsa.PrivateKey, error) {
	raw, err := base64.StdEncoding.DecodeString(encoded)
	if err != nil {
		return nil, err
	}
	return ecdsa.ParseRawPrivateKey(elliptic.P256(), raw)
}

// EncodeKey 是 ParseKey 的反面。
func EncodeKey(key *ecdsa.PrivateKey) string {
	raw, err := key.Bytes()
	if err != nil {
		panic(err)
	}
	return base64.StdEncoding.EncodeToString(raw)
}

// PublicKey 是公钥的 SubjectPublicKeyInfo DER 再 base64（中继的写法）。
func PublicKey(key *ecdsa.PrivateKey) string {
	der, err := x509.MarshalPKIXPublicKey(&key.PublicKey)
	if err != nil {
		panic(err)
	}
	return base64.StdEncoding.EncodeToString(der)
}

func sign(key *ecdsa.PrivateKey, text string) string {
	digest := sha256.Sum256([]byte(text))
	der, err := ecdsa.SignASN1(rand.Reader, key, digest[:])
	if err != nil {
		panic(err)
	}
	return base64.StdEncoding.EncodeToString(der)
}

func signedMessage(role, relayID, nonce, parameter string) string {
	return strings.Join([]string{"uterm-relay-v1", role, relayID, nonce, parameter}, "\n")
}

// Certify 签一张成员证书：key 是中继的成员密钥，member 是持证书那把钥匙的公钥。
func Certify(key *ecdsa.PrivateKey, relayID, member, scope string, exp int64) string {
	return sign(key, strings.Join([]string{"uterm-relay-member-v2", relayID, member, scope, strconv.FormatInt(exp, 10)}, "\n"))
}

func writeFrame(w io.Writer, value frame) error {
	body, err := json.Marshal(value)
	if err != nil {
		return err
	}
	out := binary.BigEndian.AppendUint32(nil, uint32(len(body)))
	_, err = w.Write(append(out, body...))
	return err
}

// readFrame 不带缓冲地读一帧：之后的原始字节流一个也不能多读。
func readFrame(r io.Reader) (frame, error) {
	var head [4]byte
	if _, err := io.ReadFull(r, head[:]); err != nil {
		return frame{}, err
	}
	n := binary.BigEndian.Uint32(head[:])
	if n == 0 || n > frameLimit {
		return frame{}, fmt.Errorf("bad frame length %d", n)
	}
	body := make([]byte, n)
	if _, err := io.ReadFull(r, body); err != nil {
		return frame{}, err
	}
	var f frame
	return f, json.Unmarshal(body, &f)
}

// open 连上中继、拿到挑战，返回 nonce。
func open(address string) (net.Conn, string, error) {
	conn, err := net.DialTimeout("tcp", address, 5*time.Second)
	if err != nil {
		return nil, "", err
	}
	conn.SetDeadline(time.Now().Add(requestWindow))
	if _, err := conn.Write(append([]byte(magic), 1)); err != nil {
		conn.Close()
		return nil, "", err
	}
	challenge := make([]byte, 32)
	if _, err := io.ReadFull(conn, challenge); err != nil {
		conn.Close()
		return nil, "", err
	}
	return conn, base64.StdEncoding.EncodeToString(challenge), nil
}

// request 发第一帧、等应答；ok 之后清掉时限，返回原始连接。
func request(conn net.Conn, f frame) error {
	if err := writeFrame(conn, f); err != nil {
		return err
	}
	answer, err := readFrame(conn)
	if err != nil {
		return errors.New("relay closed the connection: wrong key, certificate, or relay")
	}
	if !answer.OK {
		return fmt.Errorf("relay refused: %s", answer.Reason)
	}
	conn.SetDeadline(time.Time{})
	return nil
}

// Dial 是客户端一侧：持证书以 dial 连主机，接通之后是原始字节流。
func Dial(address, relayID, hostID, key, cert string, exp int64) (net.Conn, error) {
	member, err := ParseKey(key)
	if err != nil {
		return nil, err
	}
	conn, nonce, err := open(address)
	if err != nil {
		return nil, err
	}
	err = request(conn, frame{Role: "dial", HostID: hostID, Session: base64.RawURLEncoding.EncodeToString(randomBytes(12)),
		Member: PublicKey(member), Cert: cert, Scope: hostID, Expires: exp,
		Sig: sign(member, signedMessage("dial", relayID, nonce, hostID))})
	if err != nil {
		conn.Close()
		return nil, err
	}
	return conn, nil
}

func randomBytes(n int) []byte {
	b := make([]byte, n)
	rand.Read(b)
	return b
}

// Host 是注册在中继上的端点。
type Host struct {
	cfg     Config
	member  *ecdsa.PrivateKey
	hostKey *ecdsa.PrivateKey
	HostID  string
	serve   func(net.Conn)

	mu     sync.Mutex
	conn   net.Conn
	closed bool
	ready  chan struct{}
}

// NewHost 准备一个主机：hostID 是随机 UUID，主机密钥是新生成的。
func NewHost(cfg Config, serve func(net.Conn)) (*Host, error) {
	member, err := ParseKey(cfg.Key)
	if err != nil {
		return nil, fmt.Errorf("relay config key: %w", err)
	}
	hostKey, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	id := randomBytes(16)
	id[6] = id[6]&0x0f | 0x40
	id[8] = id[8]&0x3f | 0x80
	hostID := fmt.Sprintf("%X-%X-%X-%X-%X", id[0:4], id[4:6], id[6:8], id[8:10], id[10:16])
	return &Host{cfg: cfg, member: member, hostKey: hostKey, HostID: hostID, serve: serve, ready: make(chan struct{})}, nil
}

func (h *Host) address() string { return net.JoinHostPort(h.cfg.Host, strconv.Itoa(h.cfg.Port)) }

// Ready 在第一次注册成功时关闭。
func (h *Host) Ready() <-chan struct{} { return h.ready }

// Run 注册并保持在线，断了退避重连；被顶替（superseded）时不再重连。
func (h *Host) Run() {
	backoff := time.Second
	readyOnce := sync.Once{}
	for {
		h.mu.Lock()
		if h.closed {
			h.mu.Unlock()
			return
		}
		h.mu.Unlock()
		superseded, err := h.session(func() { readyOnce.Do(func() { close(h.ready) }) })
		if superseded {
			log.Printf("relay-uterm: another endpoint took host %s over; not reconnecting", h.HostID)
			return
		}
		h.mu.Lock()
		closed := h.closed
		h.mu.Unlock()
		if closed {
			return
		}
		if err != nil {
			log.Printf("relay-uterm: %v; retrying in %s", err, backoff)
		}
		time.Sleep(backoff)
		backoff = min(backoff*2, 30*time.Second)
	}
}

// Close 断开控制连接，不再重连。
func (h *Host) Close() {
	h.mu.Lock()
	h.closed = true
	if h.conn != nil {
		h.conn.Close()
	}
	h.mu.Unlock()
}

func (h *Host) session(registered func()) (superseded bool, err error) {
	conn, nonce, err := open(h.address())
	if err != nil {
		return false, err
	}
	defer conn.Close()
	message := signedMessage("host", h.cfg.RelayID, nonce, h.HostID)
	if err := request(conn, frame{Role: "host", HostID: h.HostID, HostKey: PublicKey(h.hostKey),
		Sig: sign(h.member, message), HostSig: sign(h.hostKey, message)}); err != nil {
		return false, err
	}
	h.mu.Lock()
	if h.closed {
		h.mu.Unlock()
		return false, nil
	}
	h.conn = conn
	h.mu.Unlock()
	registered()
	var writeMu sync.Mutex
	send := func(f frame) {
		writeMu.Lock()
		writeFrame(conn, f)
		writeMu.Unlock()
	}
	stopPing := make(chan struct{})
	defer close(stopPing)
	go func() {
		ticker := time.NewTicker(pingInterval)
		defer ticker.Stop()
		for {
			select {
			case <-stopPing:
				return
			case <-ticker.C:
				send(frame{Type: "ping"})
			}
		}
	}()
	for {
		conn.SetReadDeadline(time.Now().Add(pingInterval + 20*time.Second))
		f, err := readFrame(conn)
		if err != nil {
			return false, err
		}
		switch f.Type {
		case "incoming":
			go h.accept(f.Ticket)
		case "ping":
			send(frame{Type: "pong"})
		case "superseded":
			return true, nil
		}
	}
}

func (h *Host) accept(ticket string) {
	conn, nonce, err := open(h.address())
	if err != nil {
		return
	}
	if err := request(conn, frame{Role: "accept", Ticket: ticket,
		HostSig: sign(h.hostKey, signedMessage("accept", h.cfg.RelayID, nonce, ticket))}); err != nil {
		conn.Close()
		return
	}
	h.serve(conn)
}

// Issue 给一个会话的客户端发一把新的成员私钥与只能连这台主机的证书。
func (h *Host) Issue(exp time.Time) (key, cert string) {
	member, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	return EncodeKey(member), Certify(h.member, h.cfg.RelayID, PublicKey(member), h.HostID, exp.Unix())
}

// Endpoint 是 13.1 里 relay-uterm 那一项。
func (h *Host) Endpoint(exp time.Time) map[string]any {
	key, cert := h.Issue(exp)
	return map[string]any{"kind": "relay-uterm", "host": h.cfg.Host, "port": h.cfg.Port, "relayID": h.cfg.RelayID,
		"hostID": h.HostID, "key": key, "cert": cert, "exp": exp.Unix()}
}
