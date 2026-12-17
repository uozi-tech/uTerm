package server

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"math/big"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"uterm.local/provider-testserver/internal/client"
	"uterm.local/provider-testserver/internal/link"
)

// selfSigned 写一张给 127.0.0.1 的自签证书，返回文件路径与信任它的 HTTP 客户端。
func selfSigned(t *testing.T) (certFile, keyFile string, trusting *http.Client) {
	t.Helper()
	key, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	template := &x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "provider-testserver"},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour),
		IPAddresses: []net.IP{net.ParseIP("127.0.0.1")}, KeyUsage: x509.KeyUsageDigitalSignature,
		ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}}
	der, err := x509.CreateCertificate(rand.Reader, template, template, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	keyDER, _ := x509.MarshalECPrivateKey(key)
	dir := t.TempDir()
	certFile, keyFile = filepath.Join(dir, "cert.pem"), filepath.Join(dir, "key.pem")
	os.WriteFile(certFile, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}), 0o600)
	os.WriteFile(keyFile, pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: keyDER}), 0o600)
	parsed, _ := x509.ParseCertificate(der)
	pool := x509.NewCertPool()
	pool.AddCert(parsed)
	return certFile, keyFile, &http.Client{Transport: &http.Transport{TLSClientConfig: &tls.Config{RootCAs: pool}}}
}

// https 控制面、wss 网关、wss 的 relay-ws：凭据照常只在子协议里。
func TestOverTLS(t *testing.T) {
	certFile, keyFile, trusting := selfSigned(t)
	s := start(t, func(c *Config) {
		c.TLSCert, c.TLSKey = certFile, keyFile
		c.Endpoint.RelayWSListen = "127.0.0.1:0"
	})
	if !strings.HasPrefix(s.Base, "https://") {
		t.Fatalf("base %s", s.Base)
	}
	d := client.NewDevice(s.Base)
	d.HTTP = trusting
	if err := d.Authorize(); err != nil {
		t.Fatal(err)
	}
	sess := open(t, d, "shell", []string{"exec"}, []string{"relay-ws"})
	if !strings.HasPrefix(sess.URL("exec"), "wss://") {
		t.Fatalf("gateway url %s", sess.URL("exec"))
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	conn, err := client.DialGateway(ctx, sess.URL("exec"), sess.Subprotocols, trusting)
	if err != nil {
		t.Fatal(err)
	}
	run := runExec(t, conn, map[string]any{"command": "echo over-tls"}, nil)
	if run.stdout.String() != "over-tls\n" {
		t.Fatalf("stdout %q", run.stdout.String())
	}
	l, err := sess.DialLink(ctx, d, "relay-ws", link.Options{}, testICE)
	if err != nil {
		t.Fatalf("wss relay-ws: %v", err)
	}
	defer l.Close(1000, "")
	run = runExec(t, openChannel(t, l, "exec"), map[string]any{"command": "echo over-wss-relay"}, nil)
	if run.stdout.String() != "over-wss-relay\n" {
		t.Fatalf("stdout %q", run.stdout.String())
	}
}
