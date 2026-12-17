// Package ice 是 13.5：pion/ice 打洞，之上是加密的数据报（ChaCha20-Poly1305，密钥由 secret 经 HKDF 派生），
// 再之上是 KCP 的可靠字节流与自己的节奏控制。
package ice

import (
	"crypto/cipher"
	"crypto/hkdf"
	"crypto/sha256"
	"encoding/binary"
	"errors"

	"golang.org/x/crypto/chacha20poly1305"
)

// 数据报的 kind。
const (
	kindKCP    = 1
	kindReport = 2
	kindClose  = 3
	kindCheck  = 6
)

const (
	maxDatagram = 1200
	headerSize  = 9
	tagSize     = 16
	checkSize   = 1175
	replaySpan  = 4096
)

// keys 是一个方向的两把钥匙：业务与确认路径。
type keys struct {
	data  cipher.AEAD
	check cipher.AEAD
}

func deriveAEAD(secret []byte, attempt, info string) (cipher.AEAD, error) {
	key, err := hkdf.Key(sha256.New, secret, []byte(attempt), info, 32)
	if err != nil {
		return nil, err
	}
	return chacha20poly1305.New(key)
}

// directionKeys 派生「客户端发往端点」（c2e）或反方向（e2c）的钥匙。
func directionKeys(secret []byte, attempt, direction string) (keys, error) {
	data, err := deriveAEAD(secret, attempt, "uterm-ice-v1 data "+direction)
	if err != nil {
		return keys{}, err
	}
	check, err := deriveAEAD(secret, attempt, "uterm-ice-v1 check "+direction)
	return keys{data: data, check: check}, err
}

func nonceFor(seq uint64) []byte {
	nonce := make([]byte, 12)
	binary.BigEndian.PutUint64(nonce[4:], seq)
	return nonce
}

// sealer 加密一个方向发出去的数据报。业务的几种 kind 共用一个序号，check 另数。不是并发安全的。
type sealer struct {
	k        keys
	dataSeq  uint64
	checkSeq uint64
}

func (s *sealer) seal(kind byte, payload []byte) []byte {
	aead, seq := s.k.data, &s.dataSeq
	if kind == kindCheck {
		aead, seq = s.k.check, &s.checkSeq
	}
	*seq++
	out := make([]byte, headerSize, headerSize+len(payload)+tagSize)
	out[0] = kind
	binary.BigEndian.PutUint64(out[1:], *seq)
	return aead.Seal(out, nonceFor(*seq), payload, out[:headerSize])
}

// opener 解另一个方向的数据报，丢掉解不开的、收过的、比最大序号旧 4096 以上的。
type opener struct {
	k     keys
	data  window
	check window
}

var errDrop = errors.New("datagram dropped")

func (o *opener) open(datagram []byte) (kind byte, seq uint64, payload []byte, err error) {
	if len(datagram) < headerSize+tagSize || len(datagram) > maxDatagram {
		return 0, 0, nil, errDrop
	}
	kind, seq = datagram[0], binary.BigEndian.Uint64(datagram[1:headerSize])
	aead, w := o.k.data, &o.data
	if kind == kindCheck {
		aead, w = o.k.check, &o.check
	}
	if !w.fresh(seq) {
		return 0, 0, nil, errDrop
	}
	payload, err = aead.Open(nil, nonceFor(seq), datagram[headerSize:], datagram[:headerSize])
	if err != nil {
		return 0, 0, nil, errDrop
	}
	w.mark(seq)
	return kind, seq, payload, nil
}

// window 记最近 4096 个序号收没收过。
type window struct {
	max  uint64
	seen [replaySpan / 64]uint64
}

func (w *window) fresh(seq uint64) bool {
	if seq == 0 || seq+replaySpan <= w.max {
		return false
	}
	if seq > w.max {
		return true
	}
	return w.seen[(seq/64)%(replaySpan/64)]&(1<<(seq%64)) == 0
}

func (w *window) mark(seq uint64) {
	if seq > w.max {
		if seq-w.max >= replaySpan {
			w.seen = [replaySpan / 64]uint64{}
		} else {
			for s := w.max + 1; s < seq; s++ {
				w.seen[(s/64)%(replaySpan/64)] &^= 1 << (s % 64)
			}
		}
		w.max = seq
		w.seen[(seq/64)%(replaySpan/64)] &^= 1 << (seq % 64)
	}
	w.seen[(seq/64)%(replaySpan/64)] |= 1 << (seq % 64)
}
