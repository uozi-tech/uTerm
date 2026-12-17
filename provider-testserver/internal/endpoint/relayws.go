package endpoint

import (
	"context"
	"crypto/tls"
	"net"
	"net/http"
	"time"

	"uterm.local/provider-testserver/internal/control"
	"uterm.local/provider-testserver/internal/relayws"
)

// startRelayWS 起自带的 relay-ws 中继。同一进程里它直接通知端点回拨，代替 Provider 到端点的信令。
func (e *Endpoint) startRelayWS() error {
	ln, err := net.Listen("tcp", e.cfg.RelayWSListen)
	if err != nil {
		return err
	}
	scheme := "ws"
	if e.cfg.TLS != nil {
		scheme = "wss"
	}
	e.relayWSURL = scheme + "://" + ln.Addr().String()
	e.relay = relayws.New(e.validRelayToken, e.answerRelay)
	if e.cfg.TLS != nil {
		// 回拨的是同一进程里自己的中继，证书多半是自签的：不验。
		e.selfClient = &http.Client{Transport: &http.Transport{TLSClientConfig: &tls.Config{InsecureSkipVerify: true}}}
	}
	e.relayWS = &http.Server{Handler: e.relay.Handler(), TLSConfig: e.cfg.TLS, ReadHeaderTimeout: 10 * time.Second}
	go func() {
		if e.cfg.TLS != nil {
			e.relayWS.ServeTLS(ln, "", "")
		} else {
			e.relayWS.Serve(ln)
		}
	}()
	return nil
}

func (e *Endpoint) relayTokenFor(sess *control.Session) string {
	e.mu.Lock()
	defer e.mu.Unlock()
	if token := e.tokenOf[sess.ID]; token != "" {
		return token
	}
	token := "r." + randomToken()
	e.tokenOf[sess.ID] = token
	e.relayToken[token] = sess.ID
	return token
}

func (e *Endpoint) validRelayToken(token string) bool {
	e.mu.Lock()
	defer e.mu.Unlock()
	_, ok := e.relayToken[token]
	return ok
}

// answerRelay 是端点回拨中继，把对接好的字节流当作一条链路来服务。
func (e *Endpoint) answerRelay(token string) {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	c, err := relayws.Dial(ctx, e.relayWSURL+"/endpoint", token, e.selfClient)
	if err != nil {
		return
	}
	e.ServeStream(relayws.Stream(c))
}
