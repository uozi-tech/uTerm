package control

import (
	"crypto/ecdsa"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"io"
	"net/http"
	"strings"
	"time"
)

const (
	authorizationLife = 10 * time.Minute
	pollInterval      = 5
	// idemMemory：刷新的重发 Provider 至少认 10 分钟（3.2 第 5 步）。
	idemMemory = 15 * time.Minute
	maxBody    = 2 << 20
	// account 是参考 Provider 唯一的账户；批准页不登录。
	account = "tester"
)

type authorization struct {
	deviceCode string
	userCode   string
	deviceID   string
	deviceName string
	key        *ecdsa.PublicKey
	expires    time.Time
	state      string // pending、approved、denied
	consumed   bool
}

type device struct {
	id      string
	name    string
	key     *ecdsa.PublicKey
	account string
}

type tokenPair struct {
	tokenID    string
	access     string
	refresh    string
	accessExp  time.Time
	refreshExp time.Time
	deviceID   string
	retired    bool // 刷新换掉了，或设备撤销了
}

type idemEntry struct {
	fingerprint string
	inProgress  bool
	status      int
	body        []byte
	at          time.Time
}

func readBody(r *http.Request) ([]byte, error) {
	return io.ReadAll(io.LimitReader(r.Body, maxBody))
}

// authorize 是 3.2 第 1 步：用请求体里的新公钥验签，证明持有私钥。
func (s *Server) authorize(w http.ResponseWriter, r *http.Request) {
	body, err := readBody(r)
	if err != nil {
		writeError(w, fail(400, "INVALID_REQUEST", "unreadable body"))
		return
	}
	var req struct {
		DeviceID   string `json:"deviceId"`
		DeviceName string `json:"deviceName"`
		PublicKey  string `json:"publicKey"`
		Platform   string `json:"platform"`
		AppVersion string `json:"appVersion"`
	}
	if json.Unmarshal(body, &req) != nil || req.DeviceID == "" || len(req.DeviceID) > maxDeviceID {
		writeError(w, fail(400, "INVALID_REQUEST", "deviceId is required, at most 100 bytes"))
		return
	}
	key, err := parsePublicKey(req.PublicKey)
	if err != nil {
		writeError(w, fail(400, "INVALID_REQUEST", err.Error()))
		return
	}
	sig, err := readSigned(r, body)
	if err != nil || sig.deviceID != req.DeviceID || sig.tokenID != "" {
		writeError(w, errAuth)
		return
	}
	s.mu.Lock()
	if err := s.verifyLocked(sig, key); err != nil {
		s.mu.Unlock()
		writeError(w, errAuth)
		return
	}
	a := &authorization{deviceCode: randomToken(24), userCode: newUserCode(), deviceID: req.DeviceID,
		deviceName: req.DeviceName, key: key, expires: time.Now().Add(authorizationLife), state: "pending"}
	if s.cfg.AutoApprove {
		a.state = "approved"
	}
	s.auths[a.deviceCode] = a
	s.mu.Unlock()
	uri := s.PublicBase + "/authorize"
	writeJSON(w, 201, map[string]any{
		"deviceCode": a.deviceCode, "userCode": a.userCode, "verificationUri": uri,
		"verificationUriComplete": uri + "?user_code=" + a.userCode,
		"expiresAt":               rfc3339(a.expires), "intervalSeconds": pollInterval,
	})
}

// newUserCode 是 ABCD-2345 这样的码，去掉容易看错的字符。
func newUserCode() string {
	const alphabet = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"
	raw := []byte(randomToken(8))
	out := make([]byte, 0, 9)
	for i, b := range raw[:8] {
		if i == 4 {
			out = append(out, '-')
		}
		out = append(out, alphabet[int(b)%len(alphabet)])
	}
	return string(out)
}

// token 是 3.2 第 3 步。
func (s *Server) token(w http.ResponseWriter, r *http.Request) {
	body, err := readBody(r)
	if err != nil {
		writeError(w, fail(400, "INVALID_REQUEST", "unreadable body"))
		return
	}
	var req struct {
		DeviceCode string `json:"deviceCode"`
	}
	_ = json.Unmarshal(body, &req)
	sig, err := readSigned(r, body)
	if err != nil {
		writeError(w, errAuth)
		return
	}
	s.mu.Lock()
	a := s.auths[req.DeviceCode]
	if a == nil {
		s.mu.Unlock()
		writeError(w, fail(400, "INVALID_REQUEST", "unknown deviceCode"))
		return
	}
	if sig.deviceID != a.deviceID || sig.tokenID != "" || s.verifyLocked(sig, a.key) != nil {
		s.mu.Unlock()
		writeError(w, errAuth)
		return
	}
	s.idempotent(w, sig, "", func() (int, any) {
		switch {
		case a.consumed:
			// 换了 Idempotency-Key 再来：设备码已经用掉。
			return 410, errorBody("AUTHORIZATION_EXPIRED", "this device code was already used")
		case time.Now().After(a.expires):
			return 410, errorBody("AUTHORIZATION_EXPIRED", "the device code expired")
		case a.state == "denied":
			return 403, errorBody("AUTHORIZATION_DENIED", "the request was denied")
		case a.state == "pending":
			return 428, errorBody("AUTHORIZATION_PENDING", "waiting for approval")
		}
		a.consumed = true
		// 同一个 deviceId 重新授权：旧的令牌作废，换成这次的密钥。
		s.retireDeviceLocked(a.deviceID)
		s.devices[a.deviceID] = &device{id: a.deviceID, name: a.deviceName, key: a.key, account: account}
		return 200, s.issueLocked(a.deviceID)
	})
}

func errorBody(code, message string) map[string]string {
	return map[string]string{"code": code, "message": message}
}

func (s *Server) issueLocked(deviceID string) map[string]any {
	now := time.Now()
	p := &tokenPair{tokenID: randomToken(12), access: "at_" + randomToken(32), refresh: "rt_" + randomToken(32),
		accessExp: now.Add(s.cfg.AccessTTL), refreshExp: now.Add(s.cfg.RefreshTTL), deviceID: deviceID}
	s.pairs[p.access] = p
	s.pairs[p.refresh] = p
	return map[string]any{"tokenId": p.tokenID, "accessToken": p.access, "accessTokenExpiresAt": rfc3339(p.accessExp),
		"refreshToken": p.refresh, "refreshTokenExpiresAt": rfc3339(p.refreshExp), "accountName": account}
}

func (s *Server) retireDeviceLocked(deviceID string) {
	for _, p := range s.pairs {
		if p.deviceID == deviceID {
			p.retired = true
		}
	}
}

// idempotent 按 Idempotency-Key 去重：同一个键配同一个请求，重放上一次的成功应答；配了别的请求答 409；
// 还在处理答 425。只记成功的应答，所以 428 之后同一个键还能接着轮询。调用方持有 s.mu，返回时已释放。
func (s *Server) idempotent(w http.ResponseWriter, sig *signed, credential string, do func() (int, any)) {
	if sig.idemKey == "" {
		s.mu.Unlock()
		writeError(w, fail(400, "IDEMPOTENCY_KEY_REQUIRED", "this request needs an Idempotency-Key"))
		return
	}
	credentialHash := sha256.Sum256([]byte(credential))
	fingerprint := strings.Join([]string{sig.method, sig.path, sig.bodyHash, hex.EncodeToString(credentialHash[:])}, "\n")
	key := sig.deviceID + "\x00" + sig.idemKey
	if e := s.idem[key]; e != nil {
		s.mu.Unlock()
		switch {
		case e.fingerprint != fingerprint:
			writeError(w, fail(409, "IDEMPOTENCY_CONFLICT", "this Idempotency-Key was used for another request"))
		case e.inProgress:
			writeError(w, fail(425, "IDEMPOTENCY_IN_PROGRESS", "the same request is still being handled"))
		default:
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(e.status)
			w.Write(e.body)
		}
		return
	}
	entry := &idemEntry{fingerprint: fingerprint, inProgress: true, at: time.Now()}
	s.idem[key] = entry
	status, value := do()
	var body []byte
	if value != nil {
		body, _ = json.Marshal(value)
	}
	if status/100 == 2 {
		entry.inProgress, entry.status, entry.body, entry.at = false, status, body, time.Now()
	} else {
		delete(s.idem, key)
	}
	s.mu.Unlock()
	if body == nil {
		w.WriteHeader(status)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	w.Write(body)
}

// refresh 是 3.2 第 5 步。刷新令牌已经被换掉之后，只有同一个 Idempotency-Key 的重发还拿得到那一对。
func (s *Server) refresh(w http.ResponseWriter, r *http.Request) {
	body, err := readBody(r)
	if err != nil {
		writeError(w, errAuth)
		return
	}
	sig, err := readSigned(r, body)
	if err != nil {
		writeError(w, errAuth)
		return
	}
	token := bearer(r)
	s.mu.Lock()
	p := s.pairs[token]
	d := s.devices[sig.deviceID]
	if p == nil || p.refresh != token || d == nil || p.deviceID != d.id || sig.tokenID != p.tokenID || s.verifyLocked(sig, d.key) != nil {
		s.mu.Unlock()
		writeError(w, errAuth)
		return
	}
	s.idempotent(w, sig, token, func() (int, any) {
		if p.retired || time.Now().After(p.refreshExp) {
			return 401, errorBody(errAuth.code, errAuth.message)
		}
		p.retired = true
		return 200, s.issueLocked(d.id)
	})
}

// deleteDevice 是 3.2 第 6 步。
func (s *Server) deleteDevice(w http.ResponseWriter, r *http.Request) {
	d, sig, _, authErr := s.authenticate(r)
	if authErr != nil {
		writeError(w, authErr)
		return
	}
	s.mu.Lock()
	var ended []*Session
	s.idempotent(w, sig, bearer(r), func() (int, any) {
		s.retireDeviceLocked(d.id)
		delete(s.devices, d.id)
		for _, sess := range s.sessions {
			if sess.Device == d.id && !sess.ended {
				ended = append(ended, s.endLocked(sess))
			}
		}
		return 204, nil
	})
	s.notifyEnded(ended)
}

// authenticate 核对访问令牌与签名，返回设备与请求体。
func (s *Server) authenticate(r *http.Request) (*device, *signed, []byte, *apiError) {
	body, err := readBody(r)
	if err != nil {
		return nil, nil, nil, errAuth
	}
	sig, err := readSigned(r, body)
	if err != nil {
		return nil, nil, nil, errAuth
	}
	token := bearer(r)
	s.mu.Lock()
	defer s.mu.Unlock()
	p := s.pairs[token]
	d := s.devices[sig.deviceID]
	if p == nil || p.access != token || p.retired || time.Now().After(p.accessExp) || d == nil ||
		p.deviceID != d.id || sig.tokenID != p.tokenID || s.verifyLocked(sig, d.key) != nil {
		return nil, nil, nil, errAuth
	}
	return d, sig, body, nil
}
