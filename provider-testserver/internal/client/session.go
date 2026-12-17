package client

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"strconv"

	"github.com/coder/websocket"

	"uterm.local/provider-testserver/internal/ice"
	"uterm.local/provider-testserver/internal/link"
	"uterm.local/provider-testserver/internal/msg"
	"uterm.local/provider-testserver/internal/relayuterm"
	"uterm.local/provider-testserver/internal/relayws"
	"uterm.local/provider-testserver/internal/wsmsg"
)

// Session 是 5.1 的应答。
type Session struct {
	Session            string                     `json:"session"`
	Transport          string                     `json:"transport"`
	Privilege          string                     `json:"privilege"`
	Subprotocols       []string                   `json:"subprotocols"`
	ExpiresAt          string                     `json:"expiresAt"`
	MaxLifetimeSeconds int                        `json:"maxLifetimeSeconds"`
	Links              *Links                     `json:"links"`
	Channels           map[string]json.RawMessage `json:"-"`
}

// Links 是 13.1 的 links。
type Links struct {
	Ticket    string           `json:"ticket"`
	Secret    string           `json:"secret"`
	Endpoints []map[string]any `json:"endpoints"`
}

// URL 是某个通道的网关地址，没有时为空。
func (s *Session) URL(name string) string {
	var entry struct{ URL string }
	json.Unmarshal(s.Channels[name], &entry)
	return entry.URL
}

// Open 打开一个会话；kinds 为 nil 时请求里不带 links。
func (d *Device) Open(target string, want, kinds []string) (*Session, *Response, error) {
	body := map[string]any{"want": want, "transports": []string{"framed-ws-v1"},
		"client": map[string]string{"platform": "macos", "appVersion": "0"}}
	if kinds != nil {
		body["links"] = map[string]any{"kinds": kinds}
	}
	resp, err := d.Authed("POST", "/v1/targets/"+target+"/sessions", body)
	if err != nil || resp.Status != 201 {
		return nil, resp, err
	}
	s, err := parseSession(resp.Body)
	return s, resp, err
}

// Renew 续会话。
func (d *Device) Renew(id string) (*Session, *Response, error) {
	resp, err := d.Authed("POST", "/v1/sessions/"+id+"/renew", nil)
	if err != nil || resp.Status != 200 {
		return nil, resp, err
	}
	s, err := parseSession(resp.Body)
	return s, resp, err
}

func parseSession(body []byte) (*Session, error) {
	var s Session
	if err := json.Unmarshal(body, &s); err != nil {
		return nil, err
	}
	var all map[string]json.RawMessage
	json.Unmarshal(body, &all)
	s.Channels = map[string]json.RawMessage{}
	for _, name := range []string{"screen", "input", "terminal", "files", "exec"} {
		if raw, ok := all[name]; ok {
			s.Channels[name] = raw
		}
	}
	return &s, nil
}

// DialGateway 连一个通道的网关：子协议原样提出，要求服务端选中第一项。httpClient 为 nil 时用默认的。
func DialGateway(ctx context.Context, url string, subprotocols []string, httpClient *http.Client) (msg.Conn, error) {
	c, resp, err := websocket.Dial(ctx, url, &websocket.DialOptions{Subprotocols: subprotocols, HTTPClient: httpClient})
	if err != nil {
		if resp != nil {
			return nil, &HandshakeError{Status: resp.StatusCode}
		}
		return nil, err
	}
	if c.Subprotocol() != subprotocols[0] {
		c.CloseNow()
		return nil, errors.New("gateway did not select the first subprotocol")
	}
	c.SetReadLimit(8 << 20)
	return wsmsg.Wrap(c), nil
}

// HandshakeError 是网关在握手阶段用 HTTP 状态码拒绝。
type HandshakeError struct{ Status int }

func (e *HandshakeError) Error() string { return fmt.Sprintf("handshake refused with %d", e.Status) }

func (s *Session) secret() []byte {
	raw, _ := base64.StdEncoding.DecodeString(s.Links.Secret)
	return raw
}

func (s *Session) endpoint(kind string) (map[string]any, error) {
	if s.Links == nil {
		return nil, errors.New("no links in the answer")
	}
	for _, ep := range s.Links.Endpoints {
		if ep["kind"] == kind {
			return ep, nil
		}
	}
	return nil, fmt.Errorf("no %s endpoint", kind)
}

func number(v any) int {
	f, _ := v.(float64)
	return int(f)
}

// DialLink 按某种走法建一条链路。ice 要经控制面交换地址，所以要 Device。
func (s *Session) DialLink(ctx context.Context, d *Device, kind string, opts link.Options, iceConfig ice.Config) (*link.Link, error) {
	ep, err := s.endpoint(kind)
	if err != nil {
		return nil, err
	}
	var stream io.ReadWriteCloser
	switch kind {
	case "tcp":
		var dialer net.Dialer
		stream, err = dialer.DialContext(ctx, "tcp", net.JoinHostPort(ep["host"].(string), strconv.Itoa(number(ep["port"]))))
	case "relay-ws":
		var protocols []string
		for _, p := range ep["subprotocols"].([]any) {
			protocols = append(protocols, p.(string))
		}
		var c *websocket.Conn
		c, err = relayws.Dial(ctx, ep["url"].(string), protocols[0], d.HTTP)
		if err == nil {
			stream = relayws.Stream(c)
		}
	case "relay-uterm":
		address := net.JoinHostPort(ep["host"].(string), strconv.Itoa(number(ep["port"])))
		stream, err = relayuterm.Dial(address, ep["relayID"].(string), ep["hostID"].(string), ep["key"].(string),
			ep["cert"].(string), int64(number(ep["exp"])))
	case "ice":
		attempt := randomString(24)
		stream, err = ice.Dial(ctx, iceConfig, s.secret(), attempt, func(offer string) (string, error) {
			resp, err := d.Authed("POST", "/v1/sessions/"+s.Session+"/ice", map[string]string{"ticket": s.Links.Ticket, "attempt": attempt, "offer": offer})
			if err != nil {
				return "", err
			}
			if resp.Status != 200 {
				return "", fmt.Errorf("ice exchange: %d %s", resp.Status, resp.Body)
			}
			var answer struct{ Answer string }
			return answer.Answer, resp.JSON(&answer)
		})
	default:
		return nil, fmt.Errorf("unknown kind %s", kind)
	}
	if err != nil {
		return nil, err
	}
	return link.Dial(stream, s.Links.Ticket, s.secret(), opts)
}
