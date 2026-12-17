// Package client 是测试用的一个小客户端：照协议签名、走设备授权、开会话、连网关与链路。
// 它只给 Go 自测用，帮着核对参考 Provider 的行为，不是 uTerm 客户端的替代。
package client

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"
)

// Device 是一个账户在一台设备上的身份：密钥、deviceId 与令牌。
type Device struct {
	Base    string
	HTTP    *http.Client
	ID      string
	Key     *ecdsa.PrivateKey
	TokenID string
	Access  string
	Refresh string
}

// NewDevice 生成新密钥与 deviceId。
func NewDevice(base string) *Device {
	key, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	return &Device{Base: base, HTTP: http.DefaultClient, ID: randomString(16), Key: key}
}

func randomString(n int) string {
	b := make([]byte, n)
	rand.Read(b)
	return base64.RawURLEncoding.EncodeToString(b)
}

// PublicKey 是 3 节的公钥写法：X9.63 未压缩点的 base64。
func (d *Device) PublicKey() string {
	raw, _ := d.Key.PublicKey.Bytes()
	return base64.StdEncoding.EncodeToString(raw)
}

// Req 是一次签名请求；零值的字段按正常的取（新 nonce、当前时间、设备的密钥）。
type Req struct {
	Method    string
	Path      string // 接在 Base 后面
	Body      any
	Bearer    string
	TokenID   string
	IdemKey   string
	Nonce     string
	Timestamp int64
	SignWith  *ecdsa.PrivateKey
	Header    map[string]string
}

// Response 是应答。
type Response struct {
	Status int
	Header http.Header
	Body   []byte
}

// Code 是错误体里的 code。
func (r *Response) Code() string {
	var body struct{ Code string }
	json.Unmarshal(r.Body, &body)
	return body.Code
}

// JSON 把应答体解到 v。
func (r *Response) JSON(v any) error { return json.Unmarshal(r.Body, v) }

// Do 签名并发出请求。
func (d *Device) Do(r Req) (*Response, error) {
	var body []byte
	switch b := r.Body.(type) {
	case nil:
	case []byte:
		body = b
	default:
		body, _ = json.Marshal(b)
	}
	target := d.Base + r.Path
	parsed, err := url.Parse(target)
	if err != nil {
		return nil, err
	}
	if r.Nonce == "" {
		r.Nonce = randomString(18)
	}
	if r.Timestamp == 0 {
		r.Timestamp = time.Now().Unix()
	}
	key := r.SignWith
	if key == nil {
		key = d.Key
	}
	digest := sha256.Sum256(body)
	lines := []string{strings.ToUpper(r.Method), parsed.EscapedPath(), hex.EncodeToString(digest[:]), d.ID, r.TokenID,
		strconv.FormatInt(r.Timestamp, 10), r.Nonce}
	if r.IdemKey != "" {
		lines = append(lines, "idempotency-key:"+r.IdemKey)
	}
	textDigest := sha256.Sum256([]byte(strings.Join(lines, "\n")))
	signature, err := ecdsa.SignASN1(rand.Reader, key, textDigest[:])
	if err != nil {
		return nil, err
	}
	req, err := http.NewRequest(r.Method, target, bytes.NewReader(body))
	if err != nil {
		return nil, err
	}
	req.Header.Set("UTerm-Device-Id", d.ID)
	if r.TokenID != "" {
		req.Header.Set("UTerm-Token-Id", r.TokenID)
	}
	req.Header.Set("UTerm-Timestamp", strconv.FormatInt(r.Timestamp, 10))
	req.Header.Set("UTerm-Nonce", r.Nonce)
	req.Header.Set("UTerm-Signature", base64.StdEncoding.EncodeToString(signature))
	if r.IdemKey != "" {
		req.Header.Set("Idempotency-Key", r.IdemKey)
	}
	if r.Bearer != "" {
		req.Header.Set("Authorization", "Bearer "+r.Bearer)
	}
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	for k, v := range r.Header {
		req.Header.Set(k, v)
	}
	resp, err := d.HTTP.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	data, err := io.ReadAll(resp.Body)
	return &Response{Status: resp.StatusCode, Header: resp.Header, Body: data}, err
}

// Authed 是带当前访问令牌的请求。
func (d *Device) Authed(method, path string, body any) (*Response, error) {
	return d.Do(Req{Method: method, Path: path, Body: body, Bearer: d.Access, TokenID: d.TokenID})
}

// Authorization 是 3.2 第 1 步的应答。
type Authorization struct {
	DeviceCode              string `json:"deviceCode"`
	UserCode                string `json:"userCode"`
	VerificationURI         string `json:"verificationUri"`
	VerificationURIComplete string `json:"verificationUriComplete"`
	IntervalSeconds         int    `json:"intervalSeconds"`
}

// Tokens 是换到的一对令牌。
type Tokens struct {
	TokenID      string `json:"tokenId"`
	AccessToken  string `json:"accessToken"`
	RefreshToken string `json:"refreshToken"`
	AccountName  string `json:"accountName"`
}

// StartAuthorization 发起设备授权。
func (d *Device) StartAuthorization() (*Authorization, error) {
	resp, err := d.Do(Req{Method: "POST", Path: "/v1/device/authorizations", Body: map[string]string{
		"deviceId": d.ID, "deviceName": "Go test", "publicKey": d.PublicKey(), "platform": "macos", "appVersion": "0"}})
	if err != nil {
		return nil, err
	}
	if resp.Status != 201 {
		return nil, fmt.Errorf("authorizations: %d %s", resp.Status, resp.Body)
	}
	var a Authorization
	return &a, resp.JSON(&a)
}

// PollToken 换一次令牌；200 时记下令牌。
func (d *Device) PollToken(deviceCode, idemKey string) (*Response, error) {
	resp, err := d.Do(Req{Method: "POST", Path: "/v1/device/token", Body: map[string]string{"deviceCode": deviceCode}, IdemKey: idemKey})
	if err == nil && resp.Status == 200 {
		d.take(resp)
	}
	return resp, err
}

func (d *Device) take(resp *Response) {
	var t Tokens
	resp.JSON(&t)
	d.TokenID, d.Access, d.Refresh = t.TokenID, t.AccessToken, t.RefreshToken
}

// Authorize 走完设备授权（Provider 要开着 -auto-approve）。
func (d *Device) Authorize() error {
	a, err := d.StartAuthorization()
	if err != nil {
		return err
	}
	resp, err := d.PollToken(a.DeviceCode, randomString(12))
	if err != nil {
		return err
	}
	if resp.Status != 200 {
		return fmt.Errorf("token: %d %s", resp.Status, resp.Body)
	}
	return nil
}

// RefreshTokens 刷新令牌；200 时记下新的一对。
func (d *Device) RefreshTokens(idemKey string) (*Response, error) {
	resp, err := d.Do(Req{Method: "POST", Path: "/v1/device/refresh", Bearer: d.Refresh, TokenID: d.TokenID, IdemKey: idemKey})
	if err == nil && resp.Status == 200 {
		d.take(resp)
	}
	return resp, err
}
