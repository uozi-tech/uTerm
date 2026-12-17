package server

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"encoding/json"
	"errors"
	"net/http"
	"net/url"
	"strings"
	"testing"
	"time"

	"uterm.local/provider-testserver/internal/client"
	"uterm.local/provider-testserver/internal/msg"
)

func TestMetaNeedsNoSignature(t *testing.T) {
	s := start(t, nil)
	resp, err := http.Get(s.Base + "/v1/meta")
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	var meta struct {
		Name             string
		ProtocolVersions []int
		Transports       []string
		TargetKinds      []string
	}
	json.NewDecoder(resp.Body).Decode(&meta)
	if resp.StatusCode != 200 || meta.Name != "Test" || meta.ProtocolVersions[0] != 1 || meta.Transports[0] != "framed-ws-v1" {
		t.Fatalf("meta %d %+v", resp.StatusCode, meta)
	}
}

func TestDeviceAuthorizationWithApprovalPage(t *testing.T) {
	s := start(t, func(c *Config) { c.Control.AutoApprove = false })
	d := client.NewDevice(s.Base)
	a, err := d.StartAuthorization()
	if err != nil {
		t.Fatal(err)
	}
	if !strings.HasPrefix(a.VerificationURIComplete, s.Base+"/authorize?user_code=") || len(a.UserCode) != 9 {
		t.Fatalf("authorization %+v", a)
	}
	key := "poll-1"
	resp, _ := d.PollToken(a.DeviceCode, key)
	if resp.Status != 428 || resp.Code() != "AUTHORIZATION_PENDING" {
		t.Fatalf("before approval: %d %s", resp.Status, resp.Body)
	}
	approve, err := http.PostForm(s.Base+"/authorize", url.Values{"user_code": {a.UserCode}, "decision": {"approve"}})
	if err != nil {
		t.Fatal(err)
	}
	approve.Body.Close()
	first, _ := d.PollToken(a.DeviceCode, key)
	if first.Status != 200 || d.Access == "" {
		t.Fatalf("after approval: %d %s", first.Status, first.Body)
	}
	// 应答丢了：同一个 Idempotency-Key 重发拿到同一对。
	again, _ := d.PollToken(a.DeviceCode, key)
	if again.Status != 200 || string(again.Body) != string(first.Body) {
		t.Fatalf("replay: %d %s", again.Status, again.Body)
	}
	// 换了键：设备码已经用掉。
	other, _ := d.PollToken(a.DeviceCode, "poll-2")
	if other.Status != 410 || other.Code() != "AUTHORIZATION_EXPIRED" {
		t.Fatalf("new key: %d %s", other.Status, other.Body)
	}
}

func TestDeniedAuthorization(t *testing.T) {
	s := start(t, func(c *Config) { c.Control.AutoApprove = false })
	d := client.NewDevice(s.Base)
	a, _ := d.StartAuthorization()
	resp, _ := http.PostForm(s.Base+"/authorize", url.Values{"user_code": {a.UserCode}, "decision": {"deny"}})
	resp.Body.Close()
	got, _ := d.PollToken(a.DeviceCode, "k")
	if got.Status != 403 || got.Code() != "AUTHORIZATION_DENIED" {
		t.Fatalf("%d %s", got.Status, got.Body)
	}
}

func TestTokenNeedsIdempotencyKey(t *testing.T) {
	s := start(t, nil)
	d := client.NewDevice(s.Base)
	a, _ := d.StartAuthorization()
	resp, _ := d.PollToken(a.DeviceCode, "")
	if resp.Status != 400 || resp.Code() != "IDEMPOTENCY_KEY_REQUIRED" {
		t.Fatalf("%d %s", resp.Status, resp.Body)
	}
}

func TestSignatureChecks(t *testing.T) {
	s := start(t, nil)
	d := authorized(t, s)
	ok := func(r client.Req) client.Req {
		r.Method, r.Path, r.Bearer = "GET", "/v1/targets", d.Access
		if r.TokenID == "" {
			r.TokenID = d.TokenID
		}
		return r
	}
	if resp, _ := d.Do(ok(client.Req{})); resp.Status != 200 {
		t.Fatalf("plain request: %d %s", resp.Status, resp.Body)
	}
	other, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	cases := map[string]client.Req{
		"wrong key":      ok(client.Req{SignWith: other}),
		"clock skew":     ok(client.Req{Timestamp: time.Now().Add(-3 * time.Minute).Unix()}),
		"short nonce":    ok(client.Req{Nonce: "abc"}),
		"wrong token id": ok(client.Req{TokenID: "nope"}),
		"no token":       {Method: "GET", Path: "/v1/targets"},
	}
	for name, r := range cases {
		resp, _ := d.Do(r)
		if resp.Status != 401 || resp.Code() != "DEVICE_AUTH_INVALID" {
			t.Errorf("%s: %d %s", name, resp.Status, resp.Body)
		}
	}
	nonce := ok(client.Req{Nonce: "AAAAAAAAAAAAAAAAAAAAAAAA"})
	if resp, _ := d.Do(nonce); resp.Status != 200 {
		t.Fatalf("first use of a nonce: %d", resp.Status)
	}
	if resp, _ := d.Do(nonce); resp.Status != 401 {
		t.Fatalf("replayed nonce: %d", resp.Status)
	}
}

func TestRefreshRotatesAndReplaysWithSameKey(t *testing.T) {
	s := start(t, nil)
	d := authorized(t, s)
	oldAccess, oldRefresh, oldTokenID := d.Access, d.Refresh, d.TokenID
	first, _ := d.RefreshTokens("r-1")
	if first.Status != 200 || d.Access == oldAccess {
		t.Fatalf("refresh: %d %s", first.Status, first.Body)
	}
	// 旧访问令牌作废。
	if resp, _ := d.Do(client.Req{Method: "GET", Path: "/v1/targets", Bearer: oldAccess, TokenID: oldTokenID}); resp.Status != 401 {
		t.Fatalf("old access token still works: %d", resp.Status)
	}
	// 应答丢了：同一个刷新令牌、同一个键重发，拿到同一对。
	replay, _ := d.Do(client.Req{Method: "POST", Path: "/v1/device/refresh", Bearer: oldRefresh, TokenID: oldTokenID, IdemKey: "r-1"})
	if replay.Status != 200 || string(replay.Body) != string(first.Body) {
		t.Fatalf("replay: %d %s", replay.Status, replay.Body)
	}
	// 换了键之后旧的刷新令牌不再被接受。
	stale, _ := d.Do(client.Req{Method: "POST", Path: "/v1/device/refresh", Bearer: oldRefresh, TokenID: oldTokenID, IdemKey: "r-2"})
	if stale.Status != 401 {
		t.Fatalf("stale refresh token: %d %s", stale.Status, stale.Body)
	}
	if resp, _ := d.Authed("GET", "/v1/targets", nil); resp.Status != 200 {
		t.Fatalf("new access token: %d", resp.Status)
	}
}

func TestIdempotencyConflict(t *testing.T) {
	s := start(t, nil)
	d := authorized(t, s)
	if resp, _ := d.RefreshTokens("same"); resp.Status != 200 {
		t.Fatal(resp.Status)
	}
	resp, _ := d.Do(client.Req{Method: "DELETE", Path: "/v1/device", Bearer: d.Access, TokenID: d.TokenID, IdemKey: "same"})
	if resp.Status != 409 || resp.Code() != "IDEMPOTENCY_CONFLICT" {
		t.Fatalf("%d %s", resp.Status, resp.Body)
	}
}

func TestTargetsETag(t *testing.T) {
	s := start(t, nil)
	d := authorized(t, s)
	resp, _ := d.Authed("GET", "/v1/targets", nil)
	etag := resp.Header.Get("ETag")
	var listing struct {
		Revision string
		Targets  []map[string]any
	}
	resp.JSON(&listing)
	if resp.Status != 200 || etag == "" || len(listing.Targets) != 3 {
		t.Fatalf("%d %q %s", resp.Status, etag, resp.Body)
	}
	again, _ := d.Do(client.Req{Method: "GET", Path: "/v1/targets", Bearer: d.Access, TokenID: d.TokenID,
		Header: map[string]string{"If-None-Match": etag}})
	if again.Status != 304 {
		t.Fatalf("If-None-Match: %d", again.Status)
	}
}

func TestOpenRenewEndSession(t *testing.T) {
	s := start(t, func(c *Config) { c.Control.TicketTTL = time.Minute })
	d := authorized(t, s)
	sess := open(t, d, "shell", []string{"terminal", "exec", "screen"}, nil)
	if sess.Links != nil || sess.URL("terminal") == "" || sess.URL("exec") == "" || sess.Channels["screen"] != nil {
		t.Fatalf("answer %+v", sess)
	}
	if sess.MaxLifetimeSeconds != 900 || len(sess.Subprotocols) != 1 {
		t.Fatalf("answer %+v", sess)
	}
	renewed, resp, _ := d.Renew(sess.Session)
	if renewed == nil || renewed.Session != sess.Session || renewed.Subprotocols[0] == sess.Subprotocols[0] {
		t.Fatalf("renew: %+v %v", renewed, resp)
	}
	if resp, _ := d.Authed("DELETE", "/v1/sessions/"+sess.Session, nil); resp.Status != 204 {
		t.Fatalf("end: %d", resp.Status)
	}
	if _, resp, _ := d.Renew(sess.Session); resp.Status != 404 || resp.Code() != "SESSION_NOT_FOUND" {
		t.Fatalf("renew after end: %d %s", resp.Status, resp.Body)
	}
}

func TestOpenSessionErrors(t *testing.T) {
	s := start(t, nil)
	d := authorized(t, s)
	check := func(target string, body any, status int, code string) {
		t.Helper()
		resp, _ := d.Authed("POST", "/v1/targets/"+target+"/sessions", body)
		if resp.Status != status || resp.Code() != code {
			t.Errorf("%s %v: %d %s", target, body, resp.Status, resp.Body)
		}
	}
	check("shell", map[string]any{"want": []string{"terminal"}, "transports": []string{"other"}}, 400, "UNSUPPORTED_TRANSPORT")
	check("nope", map[string]any{"want": []string{"terminal"}, "transports": []string{"framed-ws-v1"}}, 404, "TARGET_NOT_FOUND")
	check("parked", map[string]any{"want": []string{"terminal"}, "transports": []string{"framed-ws-v1"}}, 503, "TARGET_UNAVAILABLE")
	check("readonly", map[string]any{"want": []string{"terminal"}, "transports": []string{"framed-ws-v1"}}, 403, "FORBIDDEN")
	check("shell", map[string]any{"want": []string{"input"}, "transports": []string{"framed-ws-v1"}}, 400, "INVALID_REQUEST")
	check("shell", map[string]any{"want": []string{"terminal", "printer"}, "transports": []string{"framed-ws-v1"}}, 400, "INVALID_REQUEST")
}

func TestUnrenewedSessionEnds(t *testing.T) {
	s := start(t, func(c *Config) {
		c.Control.TicketTTL = 300 * time.Millisecond
		c.Control.SessionGrace = 200 * time.Millisecond
	})
	d := authorized(t, s)
	sess := open(t, d, "shell", []string{"exec"}, nil)
	deadline := time.Now().Add(5 * time.Second)
	for {
		if !s.Control.SessionAlive(sess.Session) {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("an unrenewed session did not end")
		}
		time.Sleep(50 * time.Millisecond)
	}
	if _, resp, _ := d.Renew(sess.Session); resp.Status != 404 || resp.Code() != "SESSION_NOT_FOUND" {
		t.Fatalf("renew after expiry: %d %s", resp.Status, resp.Body)
	}
}

func TestDeleteDeviceRevokes(t *testing.T) {
	s := start(t, nil)
	d := authorized(t, s)
	resp, _ := d.Do(client.Req{Method: "DELETE", Path: "/v1/device", Bearer: d.Access, TokenID: d.TokenID, IdemKey: "bye"})
	if resp.Status != 204 {
		t.Fatalf("%d %s", resp.Status, resp.Body)
	}
	if resp, _ := d.Authed("GET", "/v1/targets", nil); resp.Status != 401 {
		t.Fatalf("after revocation: %d", resp.Status)
	}
}

func TestBasePathIsSigned(t *testing.T) {
	s := start(t, func(c *Config) { c.BasePath = "/a%20b" })
	if !strings.HasSuffix(s.Base, "/a%20b") {
		t.Fatalf("base %s", s.Base)
	}
	d := authorized(t, s)
	if resp, _ := d.Authed("GET", "/v1/targets", nil); resp.Status != 200 {
		t.Fatalf("%d %s", resp.Status, resp.Body)
	}
}

// 网关握手阶段的拒绝是 HTTP 状态码（6.6、7.1）：凭据不对 401，会话里没有这个通道 403。
func TestGatewayHandshakeRefusals(t *testing.T) {
	s := start(t, nil)
	sess := open(t, authorized(t, s), "shell", []string{"terminal"}, nil)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	var refused *client.HandshakeError
	if _, err := client.DialGateway(ctx, sess.URL("terminal"), []string{"c.wrong"}, nil); !errors.As(err, &refused) || refused.Status != 401 {
		t.Fatalf("wrong credential: %v", err)
	}
	execURL := strings.Replace(sess.URL("terminal"), "/terminal", "/exec", 1)
	if _, err := client.DialGateway(ctx, execURL, sess.Subprotocols, nil); !errors.As(err, &refused) || refused.Status != 403 {
		t.Fatalf("channel not in the session: %v", err)
	}
}

// 一条网关连接到了 maxLifetimeSeconds 由服务端以 4408、cause lifetime 关闭。
func TestGatewayConnectionLifetime(t *testing.T) {
	s := start(t, func(c *Config) { c.Control.MaxLifetime = 500 * time.Millisecond })
	sess := open(t, authorized(t, s), "shell", []string{"terminal"}, nil)
	conn := gateway(t, sess, "terminal")
	startTerminal(t, conn, map[string]any{"command": "sleep 60"})
	got := collect(t, conn, 5*time.Second, func(s *stream) bool { return false })
	if msg.CloseCode(got.err) != 4408 || got.text("unavailable")["cause"] != "lifetime" {
		t.Fatalf("%v %v", got.err, got.texts)
	}
}
