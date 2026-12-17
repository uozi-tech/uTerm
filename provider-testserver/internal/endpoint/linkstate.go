package endpoint

import (
	"sync"
	"time"

	"uterm.local/provider-testserver/internal/channel"
	"uterm.local/provider-testserver/internal/control"
	"uterm.local/provider-testserver/internal/link"
)

// linkState 是端点对一条链路知道的：属于哪个会话、此刻的授权与期限、开着哪些通道。
// 它由 ticket 而来，RENEW 换新（13.4）。
type linkState struct {
	session string

	mu      sync.Mutex
	l       *link.Link
	grant   channel.Grant
	expires time.Time
	timer   *time.Timer
	open    map[*link.Channel]string
}

func newLinkState(info control.TicketInfo) *linkState {
	return &linkState{session: info.Session, grant: info.Grant, expires: info.ExpiresAt, open: map[*link.Channel]string{}}
}

func (st *linkState) currentGrant() channel.Grant {
	st.mu.Lock()
	defer st.mu.Unlock()
	return st.grant
}

// track 记下一个开着的通道；返回的函数在它结束时调。
func (st *linkState) track(ch *link.Channel, name string) func() {
	st.mu.Lock()
	st.open[ch] = name
	st.mu.Unlock()
	return func() {
		st.mu.Lock()
		delete(st.open, ch)
		st.mu.Unlock()
	}
}

// armDeadline 在只靠 ticket 知道期限时用：期限加宽限之后以 4401 断开链路（13.1）。
func (st *linkState) armDeadline(grace time.Duration) {
	st.mu.Lock()
	defer st.mu.Unlock()
	if st.timer != nil {
		st.timer.Stop()
	}
	l := st.l
	st.timer = time.AfterFunc(time.Until(st.expires)+grace, func() { l.Close(4401, "session expired") })
}

func (st *linkState) stop() {
	st.mu.Lock()
	defer st.mu.Unlock()
	if st.timer != nil {
		st.timer.Stop()
	}
}

// renew 换上新 ticket 的期限与授权，返回不再允许、要以 4403 关闭的通道。
func (st *linkState) renew(info control.TicketInfo) []*link.Channel {
	st.mu.Lock()
	defer st.mu.Unlock()
	st.grant, st.expires = info.Grant, info.ExpiresAt
	var revoked []*link.Channel
	for ch, name := range st.open {
		if !info.Grant.Channels[name] {
			revoked = append(revoked, ch)
		}
	}
	return revoked
}
