package ice

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/pion/ice/v4"
	"github.com/pion/stun/v4"
)

const (
	gatherWait  = 1200 * time.Millisecond
	connectWait = 30 * time.Second
	checkEvery  = 30 * time.Millisecond
	checkWait   = 1500 * time.Millisecond
	maxSDP      = 4096
)

// Config 是两端共用的 ICE 参数。
type Config struct {
	STUN []string // host:port
	// LoopbackOnly 只用回环地址的候选：只给本机互通的 Go 自测用。本机网卡多（虚拟网卡、IPv6）时 pion 要几秒才选出一对。
	LoopbackOnly bool
	// AllAddresses 关掉端点一侧对本机地址的筛选（见 addressFilter），给对比测量用。
	AllAddresses bool
	// Logf 收 pion 的警告与错误，可以为 nil（不记）。
	Logf func(format string, args ...any)
}

// newAgent 建一个 agent。endpoint 为 true 时（被叫的一方）只拿筛过的本机地址作候选，见 addressFilter。
func newAgent(cfg Config, endpoint bool) (*ice.Agent, error) {
	var urls []*stun.URI
	for _, server := range cfg.STUN {
		uri, err := stun.ParseURI("stun:" + server)
		if err != nil {
			return nil, err
		}
		urls = append(urls, uri)
	}
	opts := []ice.AgentOption{
		ice.WithNetworkTypes([]ice.NetworkType{ice.NetworkTypeUDP4, ice.NetworkTypeUDP6}),
		ice.WithCandidateTypes([]ice.CandidateType{ice.CandidateTypeHost, ice.CandidateTypeServerReflexive}),
		ice.WithUrls(urls),
		ice.WithMulticastDNSMode(ice.MulticastDNSModeDisabled),
		ice.WithLoggerFactory(pionLogger{logf: cfg.Logf}),
	}
	switch {
	case cfg.LoopbackOnly:
		opts = append(opts, ice.WithIncludeLoopback(),
			ice.WithInterfaceFilter(func(name string) bool { return name == "lo0" || name == "lo" }))
	case endpoint && !cfg.AllAddresses:
		opts = append(opts, ice.WithIPFilter(addressFilter()))
	}
	return ice.NewAgentWithOptions(opts...)
}

// gather 收集本端的候选地址（至多 1.2 秒），写成 RFC 8839 的属性行。
func gather(agent *ice.Agent) (string, error) {
	done := make(chan struct{})
	var once sync.Once
	if err := agent.OnCandidate(func(c ice.Candidate) {
		if c == nil {
			once.Do(func() { close(done) })
		}
	}); err != nil {
		return "", err
	}
	if err := agent.GatherCandidates(); err != nil {
		return "", err
	}
	select {
	case <-done:
	case <-time.After(gatherWait):
	}
	ufrag, pwd, err := agent.GetLocalUserCredentials()
	if err != nil {
		return "", err
	}
	// 拿一份当下的快照，之后来的不要了（不做 trickle）。
	snapshot, err := agent.GetLocalCandidates()
	if err != nil {
		return "", err
	}
	out := "a=ice-ufrag:" + ufrag + "\r\na=ice-pwd:" + pwd + "\r\n"
	for _, c := range snapshot {
		line := "a=candidate:" + c.Marshal() + "\r\n"
		if len(out)+len(line) > maxSDP {
			break
		}
		out += line
	}
	return out, nil
}

// applyRemote 解对方的属性行，加进候选地址，返回它的 ufrag 与 pwd。不认识的行忽略。
func applyRemote(agent *ice.Agent, sdp string) (string, string, error) {
	if len(sdp) > maxSDP {
		return "", "", errors.New("sdp too long")
	}
	var ufrag, pwd string
	for _, line := range strings.Split(strings.ReplaceAll(sdp, "\r\n", "\n"), "\n") {
		switch {
		case strings.HasPrefix(line, "a=ice-ufrag:"):
			ufrag = strings.TrimPrefix(line, "a=ice-ufrag:")
		case strings.HasPrefix(line, "a=ice-pwd:"):
			pwd = strings.TrimPrefix(line, "a=ice-pwd:")
		case strings.HasPrefix(line, "a=candidate:"):
			c, err := ice.UnmarshalCandidate(strings.TrimPrefix(line, "a="))
			if err != nil || c.Component() != 1 || !c.NetworkType().IsUDP() {
				continue
			}
			if err := agent.AddRemoteCandidate(c); err != nil {
				continue
			}
		}
	}
	if ufrag == "" || pwd == "" {
		return "", "", errors.New("sdp has no ice-ufrag or ice-pwd")
	}
	return ufrag, pwd, nil
}

// Answer 是端点一侧：收下客户端的 offer、给出 answer；连通、确认路径之后把字节流交给 serve。
func Answer(cfg Config, secret []byte, attempt, offer string, serve func(io.ReadWriteCloser)) (string, error) {
	agent, err := newAgent(cfg, true)
	if err != nil {
		return "", err
	}
	ufrag, pwd, err := applyRemote(agent, offer)
	if err != nil {
		agent.Close()
		return "", err
	}
	answer, err := gather(agent)
	if err != nil {
		agent.Close()
		return "", err
	}
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), connectWait)
		defer cancel()
		conn, err := agent.Accept(ctx, ufrag, pwd)
		if err != nil {
			agent.Close()
			return
		}
		s, err := newStream(conn, agent, false, secret, attempt)
		if err != nil {
			agent.Close()
			return
		}
		select {
		case <-s.path:
		case <-ctx.Done():
			s.Close()
			return
		}
		s.startKCP()
		serve(s)
	}()
	return answer, nil
}

// Dial 是客户端一侧：收集地址、经 exchange（POST …/ice）换回 answer、打洞，确认路径之后返回字节流。
func Dial(ctx context.Context, cfg Config, secret []byte, attempt string, exchange func(offer string) (string, error)) (*Stream, error) {
	agent, err := newAgent(cfg, false)
	if err != nil {
		return nil, err
	}
	offer, err := gather(agent)
	if err != nil {
		agent.Close()
		return nil, err
	}
	answer, err := exchange(offer)
	if err != nil {
		agent.Close()
		return nil, err
	}
	ufrag, pwd, err := applyRemote(agent, answer)
	if err != nil {
		agent.Close()
		return nil, err
	}
	conn, err := agent.Dial(ctx, ufrag, pwd)
	if err != nil {
		agent.Close()
		return nil, fmt.Errorf("ice: %w", err)
	}
	s, err := newStream(conn, agent, true, secret, attempt)
	if err != nil {
		agent.Close()
		return nil, err
	}
	// 确认路径：每 30 毫秒一个 1175 字节的 check，收到任何一个回应就算通了，1.5 秒没有就算不通。
	ticker := time.NewTicker(checkEvery)
	defer ticker.Stop()
	deadline := time.After(checkWait)
	for {
		s.send(kindCheck, make([]byte, checkSize))
		select {
		case <-s.path:
			s.startKCP()
			return s, nil
		case <-deadline:
			s.Close()
			return nil, errors.New("ice: path check got no answer")
		case <-ticker.C:
		}
	}
}

// HostPort 把 "host:port" 拆开，给 13.1 的 stun 列表用。
func HostPort(server string) (string, int, error) {
	host, port, err := net.SplitHostPort(server)
	if err != nil {
		return "", 0, err
	}
	p, err := strconv.Atoi(port)
	return host, p, err
}
