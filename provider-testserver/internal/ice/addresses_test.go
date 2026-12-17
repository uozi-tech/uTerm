package ice

import (
	"bytes"
	"context"
	"io"
	"net"
	"os"
	"testing"
	"time"
)

func TestAddressFilterDropsUnusableAddresses(t *testing.T) {
	keep := addressFilter()
	for _, ip := range []string{"127.0.0.1", "::1", "fe80::1", "fd00::1", "169.254.1.1", "198.51.100.7"} {
		if keep(net.ParseIP(ip)) {
			t.Errorf("%s was kept", ip)
		}
	}
}

// 量端点筛不筛地址时本机连通要多久（UTERM_ICE_MEASURE=1 才跑）：真实网卡，不限回环。
func TestMeasureEndpointAddressFilter(t *testing.T) {
	if os.Getenv("UTERM_ICE_MEASURE") == "" {
		t.Skip("set UTERM_ICE_MEASURE=1")
	}
	for _, endpoint := range []Config{{AllAddresses: true}, {}} {
		secret := bytes.Repeat([]byte{5}, 32)
		attempt := "measure-attempt-0123456789"
		ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		var exchanged time.Time
		s, err := Dial(ctx, Config{}, secret, attempt, func(offer string) (string, error) {
			answer, err := Answer(endpoint, secret, attempt, offer, func(rw io.ReadWriteCloser) {})
			exchanged = time.Now()
			return answer, err
		})
		t.Logf("endpoint AllAddresses=%v: connected %v after the exchange (err %v)",
			endpoint.AllAddresses, time.Since(exchanged).Round(time.Millisecond), err)
		if s != nil {
			s.Close()
		}
		cancel()
	}
}
