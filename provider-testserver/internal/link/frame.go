package link

import (
	"encoding/binary"
	"errors"
)

// 13.4 的帧类型。
const (
	typeOpen   = 1
	typeAccept = 2
	typeData   = 3
	typeWindow = 4
	typeClose  = 5
	typePing   = 6
	typePong   = 7
	typeRenew  = 8
)

const (
	flagBinary = 1
	flagMore   = 2
)

const (
	// DefaultWindow 是 OPEN / ACCEPT 里给出的接收窗口。
	DefaultWindow = 1 << 20
	minWindow     = 65536
	maxCredit     = 1<<31 - 1
	// chunk 是一段 DATA 的负载上限：13.4 建议不超过 16 KiB。
	chunk = 16 * 1024
	// maxSegment 是一段 DATA 负载的上限（13.4）。
	maxSegment = 65000
	// MaxMessage 是一条消息合起来的上限（13.4）。各通道自己的上限更小，由通道代码自己核。
	MaxMessage = 4 << 20
)

type frame struct {
	kind    byte
	flags   byte
	channel uint32
	payload []byte
}

func (f frame) encode() []byte {
	out := make([]byte, 6, 6+len(f.payload))
	out[0], out[1] = f.kind, f.flags
	binary.BigEndian.PutUint32(out[2:], f.channel)
	return append(out, f.payload...)
}

func decodeFrame(b []byte) (frame, error) {
	if len(b) < 6 {
		return frame{}, errors.New("short frame")
	}
	return frame{kind: b[0], flags: b[1], channel: binary.BigEndian.Uint32(b[2:]), payload: b[6:]}, nil
}

func closePayload(code int, reason string) []byte {
	out := binary.BigEndian.AppendUint16(nil, uint16(code))
	return append(out, reason...)
}

func parseClose(payload []byte) (int, string) {
	if len(payload) < 2 {
		return 1005, ""
	}
	return int(binary.BigEndian.Uint16(payload)), string(payload[2:])
}
