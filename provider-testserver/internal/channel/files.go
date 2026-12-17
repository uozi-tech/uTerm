package channel

import (
	"context"
	"io"
	"os/exec"
	"sync"

	"github.com/pkg/sftp"

	"uterm.local/provider-testserver/internal/msg"
)

// filesChunk 是一条消息的上限：11 节规定至多 256 KiB。
const filesChunk = 256 * 1024

func (s *Server) serveFiles(conn msg.Conn, g Grant) {
	stream := newByteStream(conn)
	defer conn.Close(1000, "")
	readOnly := g.Privilege != "control"
	if s.cfg.SFTPServer != "" {
		s.serveSFTPProgram(stream, readOnly)
		return
	}
	server := sftp.NewRequestServer(stream, newRootedFS(s.cfg.FilesRoot, s.filesHome(), readOnly),
		sftp.WithStartDirectory(s.filesHome()))
	_ = server.Serve()
	server.Close()
}

// filesHome 是 REALPATH "." 得到的目录：账户的主目录，限定了根目录又不在其下时用根目录。
func (s *Server) filesHome() string {
	if s.cfg.FilesRoot != "" && !within(s.cfg.FilesRoot, s.cfg.Home) {
		return s.cfg.FilesRoot
	}
	return s.cfg.Home
}

// serveSFTPProgram 把字节流接到一个 sftp-server 进程上（11 节允许这样做）。只读用它的 -R。
func (s *Server) serveSFTPProgram(stream *byteStream, readOnly bool) {
	args := []string{"-d", s.filesHome()}
	if readOnly {
		args = append(args, "-R")
	}
	cmd := exec.Command(s.cfg.SFTPServer, args...)
	cmd.Dir = s.filesHome()
	cmd.Stdin = stream
	cmd.Stdout = stream
	if err := cmd.Start(); err != nil {
		return
	}
	go func() {
		// 通道断了，sftp-server 读到 EOF 自己退出；兜底一下。
		<-stream.closed()
		cmd.Process.Kill()
	}()
	cmd.Wait()
}

// byteStream 把通道的二进制消息连成一条字节流（消息边界没有意义，文本消息忽略）。
type byteStream struct {
	conn    msg.Conn
	pending []byte
	once    sync.Once
	done    chan struct{}
}

func newByteStream(conn msg.Conn) *byteStream {
	return &byteStream{conn: conn, done: make(chan struct{})}
}

func (b *byteStream) closed() <-chan struct{} { return b.done }

func (b *byteStream) Read(p []byte) (int, error) {
	for len(b.pending) == 0 {
		m, err := b.conn.Read(context.Background())
		if err != nil {
			b.Close()
			return 0, io.EOF
		}
		if m.Binary && len(m.Data) > filesChunk {
			// 11 节：一条消息至多 256 KiB。
			msg.End(b.conn, 4400, "bad_request", "a message is at most 256 KiB")
			b.Close()
			return 0, io.EOF
		}
		if m.Binary {
			b.pending = m.Data
		}
	}
	n := copy(p, b.pending)
	b.pending = b.pending[n:]
	return n, nil
}

func (b *byteStream) Write(p []byte) (int, error) {
	written := 0
	for len(p) > 0 {
		n := min(len(p), filesChunk)
		if err := b.conn.Write(context.Background(), msg.Message{Binary: true, Data: append([]byte(nil), p[:n]...)}); err != nil {
			return written, err
		}
		written += n
		p = p[n:]
	}
	return written, nil
}

func (b *byteStream) Close() error {
	b.once.Do(func() { close(b.done) })
	return nil
}
