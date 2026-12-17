// Package server 把控制面、网关、端点与通道装成一个参考 Provider。
package server

import (
	"crypto/tls"
	"errors"
	"net"
	"net/http"
	"strings"
	"time"

	"uterm.local/provider-testserver/internal/channel"
	"uterm.local/provider-testserver/internal/control"
	"uterm.local/provider-testserver/internal/endpoint"
)

// Config 是整个参考 Provider 的参数。
type Config struct {
	Listen   string // 控制面与网关的监听地址，默认 127.0.0.1:0
	TLSCert  string
	TLSKey   string
	BasePath string // <base> 的路径前缀，如 /provider
	Control  control.Config
	Channel  channel.Config
	Endpoint endpoint.Config
	// NoLinks 模拟不认识 links 的老 Provider。
	NoLinks bool
}

// Server 是跑起来的参考 Provider。
type Server struct {
	// Base 是客户端添加的地址。
	Base     string
	Control  *control.Server
	Endpoint *endpoint.Endpoint
	Channels *channel.Server
	http     *http.Server
}

// Targets 是参考 Provider 的目录：一台能跑命令的主机、一台只读文件的主机、一台暂不可用的；
// 有画面录像时再加一台 Mac。
func Targets(withScreen bool) []control.Target {
	ready := map[string]any{"state": "ready"}
	targets := []control.Target{
		{ID: "shell", Kind: "host", Name: "This machine", Group: "Test", Detail: "Reference Provider",
			Privilege: "control", Features: []string{"terminal", "files", "exec"}, Availability: ready},
		{ID: "readonly", Kind: "host", Name: "Read-only files", Group: "Test",
			Privilege: "view", Features: []string{"files"}, Availability: ready},
		{ID: "parked", Kind: "host", Name: "Parked", Group: "Test", Privilege: "control", Features: []string{"terminal"},
			Availability: map[string]any{"state": "unavailable", "code": "not_ready", "reason": "always parked"}},
	}
	if withScreen {
		targets = append(targets, control.Target{ID: "display", Kind: "mac", Name: "Replayed screen", Group: "Test",
			Privilege: "control", Features: []string{"screen", "pointer", "keyboard", "clipboard", "terminal", "files", "exec"},
			Availability: ready})
	}
	return targets
}

// Start 监听并开始服务。
func Start(cfg Config) (*Server, error) {
	if cfg.Listen == "" {
		cfg.Listen = "127.0.0.1:0"
	}
	var tlsConfig *tls.Config
	if cfg.TLSCert != "" || cfg.TLSKey != "" {
		cert, err := tls.LoadX509KeyPair(cfg.TLSCert, cfg.TLSKey)
		if err != nil {
			return nil, err
		}
		tlsConfig = &tls.Config{Certificates: []tls.Certificate{cert}}
	}
	channels := channel.New(cfg.Channel)
	cfg.Endpoint.TLS = tlsConfig
	ep, err := endpoint.Start(cfg.Endpoint, channels)
	if err != nil {
		return nil, err
	}
	cfg.Control.BasePath = strings.TrimSuffix(cfg.BasePath, "/")
	if cfg.Control.Targets == nil {
		cfg.Control.Targets = Targets(cfg.Channel.Screen != nil)
	}
	if !cfg.NoLinks {
		cfg.Control.Links = ep
	}
	ctrl := control.New(cfg.Control, channels)
	ep.Lookup = ctrl.LookupTicket

	ln, err := net.Listen("tcp", cfg.Listen)
	if err != nil {
		ep.Close()
		ctrl.Close()
		return nil, err
	}
	scheme := "http"
	if tlsConfig != nil {
		scheme = "https"
	}
	ctrl.PublicBase = scheme + "://" + ln.Addr().String() + cfg.Control.BasePath
	s := &Server{Base: ctrl.PublicBase, Control: ctrl, Endpoint: ep, Channels: channels,
		http: &http.Server{Handler: ctrl.Handler(), TLSConfig: tlsConfig, ReadHeaderTimeout: 10 * time.Second}}
	go func() {
		var err error
		if tlsConfig != nil {
			err = s.http.ServeTLS(ln, "", "")
		} else {
			err = s.http.Serve(ln)
		}
		if err != nil && !errors.Is(err, http.ErrServerClosed) {
			ln.Close()
		}
	}()
	return s, nil
}

// Close 停服务、断开链路、结束终端。
func (s *Server) Close() {
	s.http.Close()
	s.Endpoint.Close()
	s.Control.Close()
	s.Channels.Close()
}
