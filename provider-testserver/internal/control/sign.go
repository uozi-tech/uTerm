package control

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"net/http"
	"strconv"
	"strings"
	"time"
)

const (
	clockSkew   = 120 * time.Second
	nonceMemory = 5 * time.Minute
	maxDeviceID = 100
)

// signed 是 3.1 的签名头。
type signed struct {
	deviceID  string
	tokenID   string
	timestamp string
	nonce     string
	signature []byte
	idemKey   string
	bodyHash  string
	method    string
	path      string
}

// readSigned 取出签名头，格式不对时返回 errAuth。
func readSigned(r *http.Request, body []byte) (*signed, error) {
	h := r.Header
	sig, err := base64.StdEncoding.DecodeString(h.Get("UTerm-Signature"))
	digest := sha256.Sum256(body)
	s := &signed{
		deviceID:  h.Get("UTerm-Device-Id"),
		tokenID:   h.Get("UTerm-Token-Id"),
		timestamp: h.Get("UTerm-Timestamp"),
		nonce:     h.Get("UTerm-Nonce"),
		signature: sig,
		idemKey:   h.Get("Idempotency-Key"),
		bodyHash:  hex.EncodeToString(digest[:]),
		method:    strings.ToUpper(r.Method),
		path:      requestPath(r),
	}
	if err != nil || s.deviceID == "" || len(s.deviceID) > maxDeviceID || s.timestamp == "" || !validNonce(s.nonce) {
		return nil, errAuth
	}
	seconds, err := strconv.ParseInt(s.timestamp, 10, 64)
	if err != nil {
		return nil, errAuth
	}
	if d := time.Since(time.Unix(seconds, 0)); d > clockSkew || d < -clockSkew {
		return nil, errAuth
	}
	return s, nil
}

// requestPath 是请求行里的路径，按发出去的转义形式原样取（3.1）。
func requestPath(r *http.Request) string {
	path, _, _ := strings.Cut(r.RequestURI, "?")
	return path
}

// validNonce：至少 16 字节随机数的 base64url。带不带填充都收。
func validNonce(nonce string) bool {
	raw, err := base64.RawURLEncoding.DecodeString(strings.TrimRight(nonce, "="))
	return err == nil && len(raw) >= 16
}

// text 是被签名的那段文本。
func (s *signed) text() []byte {
	lines := []string{s.method, s.path, s.bodyHash, s.deviceID, s.tokenID, s.timestamp, s.nonce}
	if s.idemKey != "" {
		lines = append(lines, "idempotency-key:"+s.idemKey)
	}
	return []byte(strings.Join(lines, "\n"))
}

// verify 核对签名并记下 nonce（5 分钟内重复即拒绝）。调用方持有 s.mu。
func (srv *Server) verifyLocked(s *signed, key *ecdsa.PublicKey) error {
	digest := sha256.Sum256(s.text())
	if key == nil || !ecdsa.VerifyASN1(key, digest[:], s.signature) {
		return errAuth
	}
	nonceKey := s.deviceID + "\x00" + s.nonce
	if _, seen := srv.nonces[nonceKey]; seen {
		return errAuth
	}
	srv.nonces[nonceKey] = time.Now()
	return nil
}

// parsePublicKey 解 3 节的公钥：X9.63 未压缩点（65 字节）的 base64。
func parsePublicKey(encoded string) (*ecdsa.PublicKey, error) {
	raw, err := base64.StdEncoding.DecodeString(encoded)
	if err != nil || len(raw) != 65 || raw[0] != 4 {
		return nil, errors.New("public key must be a 65-byte uncompressed P-256 point")
	}
	return ecdsa.ParseUncompressedPublicKey(elliptic.P256(), raw)
}

// bearer 取 Authorization: Bearer 的令牌。
func bearer(r *http.Request) string {
	token, ok := strings.CutPrefix(r.Header.Get("Authorization"), "Bearer ")
	if !ok {
		return ""
	}
	return token
}
