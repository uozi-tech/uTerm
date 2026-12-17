// uterm-provider-testserver 是只照 docs/provider-protocol-v1.md 写的参考 Provider，用来和 uTerm 做互通测试。
// 不要部署它：批准页不登录，状态全在内存里。
package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"log"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"

	"uterm.local/provider-testserver/internal/channel"
	"uterm.local/provider-testserver/internal/relayuterm"
	"uterm.local/provider-testserver/internal/server"
)

func main() {
	var cfg server.Config
	var (
		readyFile     = flag.String("ready-file", "", "write {\"base\": …} here once listening")
		tcpHosts      = flag.String("link-tcp-host", "", "comma-separated addresses to advertise for tcp (default: this machine's interface addresses)")
		relayUterm    = flag.String("link-relay-uterm", "", "register as a host on the uterm-relay whose `uterm-relay config` JSON is in this file")
		iceSTUN       = flag.String("ice-stun", "", "comma-separated STUN servers (host:port) to list in the ice endpoint")
		screenFixture = flag.String("screen-fixture", "", "directory with config.json and *.au frames to replay on the screen channel")
		noGateway     = flag.Bool("no-gateway", false, "give no channel urls: targets are reachable over links only")
	)
	flag.StringVar(&cfg.Listen, "listen", "127.0.0.1:0", "address for the control plane and the gateway")
	flag.StringVar(&cfg.TLSCert, "tls-cert", "", "serve https/wss with this certificate")
	flag.StringVar(&cfg.TLSKey, "tls-key", "", "key for -tls-cert")
	flag.StringVar(&cfg.BasePath, "base-path", "", "path prefix of <base>, e.g. /provider")
	flag.StringVar(&cfg.Control.Name, "name", "Reference Provider", "name in /v1/meta")
	flag.BoolVar(&cfg.Control.AutoApprove, "auto-approve", false, "approve every device authorization at once")
	flag.DurationVar(&cfg.Control.AccessTTL, "access-ttl", 5*time.Minute, "access token lifetime")
	flag.DurationVar(&cfg.Control.TicketTTL, "ticket-ttl", 5*time.Minute, "session credential lifetime (expiresAt)")
	flag.DurationVar(&cfg.Control.MaxLifetime, "max-lifetime", 15*time.Minute, "maxLifetimeSeconds of a gateway connection")
	flag.DurationVar(&cfg.Control.SessionGrace, "session-grace", time.Minute, "how long after expiresAt an unrenewed session ends")
	flag.BoolVar(&cfg.NoLinks, "no-links", false, "behave like a Provider that does not know links")
	flag.StringVar(&cfg.Endpoint.TCPListen, "link-tcp", "", "listen for tcp links on this address, e.g. :47320")
	flag.StringVar(&cfg.Endpoint.TCPScope, "link-tcp-scope", "lan", "scope of the tcp endpoints: lan or wan")
	flag.StringVar(&cfg.Endpoint.RelayWSListen, "link-relay-ws", "", "run the bundled relay-ws relay on this address")
	flag.BoolVar(&cfg.Endpoint.ICE, "link-ice", false, "offer ice links")
	flag.BoolVar(&cfg.Endpoint.TicketOnly, "link-ticket-only", false, "the endpoint learns a session's expiry only from tickets (RENEW), not from the control plane")
	flag.DurationVar(&cfg.Endpoint.TicketGrace, "link-ticket-grace", time.Minute, "with -link-ticket-only: close a link this long after its last known expiry")
	flag.BoolVar(&cfg.Endpoint.ICEConfig.LoopbackOnly, "ice-loopback", false, "gather loopback candidates only (local tests only)")
	flag.StringVar(&cfg.Channel.Shell, "shell", "", "login shell for terminals and commands (default $SHELL)")
	flag.StringVar(&cfg.Channel.Home, "home", "", "home directory (default the current user's)")
	flag.StringVar(&cfg.Channel.FilesRoot, "root", "", "confine the files channel to this directory")
	flag.StringVar(&cfg.Channel.SFTPServer, "sftp-server", "", "pipe the files channel to this sftp-server program instead of the built-in one")
	flag.IntVar(&cfg.Channel.DetachSeconds, "detach-seconds", 300, "how long a detached terminal waits to be reattached")
	flag.IntVar(&cfg.Channel.TerminalBuffer, "terminal-buffer", 8<<20, "bytes of output kept per terminal (at least 1 MiB)")
	flag.Parse()

	cfg.Control.Gateway = !*noGateway
	cfg.Channel.Logf = log.Printf
	cfg.Endpoint.Link.Logf = log.Printf
	cfg.Endpoint.ICEConfig.Logf = log.Printf
	if *tcpHosts != "" {
		cfg.Endpoint.TCPHosts = strings.Split(*tcpHosts, ",")
	}
	if *iceSTUN != "" {
		cfg.Endpoint.ICEConfig.STUN = strings.Split(*iceSTUN, ",")
	}
	if *relayUterm != "" {
		body, err := os.ReadFile(*relayUterm)
		if err != nil {
			log.Fatal(err)
		}
		var rc relayuterm.Config
		if err := json.Unmarshal(body, &rc); err != nil {
			log.Fatalf("%s: %v", *relayUterm, err)
		}
		cfg.Endpoint.RelayUterm = &rc
	}
	if *screenFixture != "" {
		fx, err := channel.LoadFixture(*screenFixture)
		if err != nil {
			log.Fatalf("screen fixture: %v", err)
		}
		cfg.Channel.Screen = fx
	}

	s, err := server.Start(cfg)
	if err != nil {
		log.Fatal(err)
	}
	if ready := s.Endpoint.RelayUtermReady(); ready != nil {
		select {
		case <-ready:
		case <-time.After(10 * time.Second):
			log.Fatal("could not register on the uterm-relay")
		}
	}
	log.Printf("uterm-provider-testserver: %s (for tests only, do not deploy)", s.Base)
	info, _ := json.Marshal(map[string]string{"base": s.Base})
	fmt.Println(string(info))
	if *readyFile != "" {
		if err := os.WriteFile(*readyFile, info, 0o600); err != nil {
			log.Fatal(err)
		}
	}
	signals := make(chan os.Signal, 1)
	signal.Notify(signals, syscall.SIGINT, syscall.SIGTERM)
	<-signals
	s.Close()
}
