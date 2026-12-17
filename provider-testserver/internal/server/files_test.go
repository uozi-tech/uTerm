package server

import (
	"bytes"
	"context"
	"crypto/rand"
	"errors"
	"io"
	"os"
	"path/filepath"
	"testing"

	"github.com/pkg/sftp"

	"uterm.local/provider-testserver/internal/msg"
)

// pipe 是客户端一侧把通道当字节流：读拼接二进制消息，写按 256 KiB 切。
type pipe struct {
	conn    msg.Conn
	pending []byte
}

func (p *pipe) Read(b []byte) (int, error) {
	for len(p.pending) == 0 {
		m, err := p.conn.Read(context.Background())
		if err != nil {
			return 0, io.EOF
		}
		if m.Binary {
			p.pending = m.Data
		}
	}
	n := copy(b, p.pending)
	p.pending = p.pending[n:]
	return n, nil
}

func (p *pipe) Write(b []byte) (int, error) {
	for off := 0; off < len(b); off += 256 * 1024 {
		end := min(off+256*1024, len(b))
		if err := p.conn.Write(context.Background(), msg.Message{Binary: true, Data: append([]byte(nil), b[off:end]...)}); err != nil {
			return off, err
		}
	}
	return len(b), nil
}

func (p *pipe) Close() error { return p.conn.Close(1000, "") }

func sftpOver(t *testing.T, conn msg.Conn) *sftp.Client {
	t.Helper()
	p := &pipe{conn: conn}
	c, err := sftp.NewClientPipe(p, p)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.Close() })
	return c
}

func TestFilesReadWriteRename(t *testing.T) {
	s := start(t, nil)
	sess := open(t, authorized(t, s), "shell", []string{"files"}, nil)
	c := sftpOver(t, gateway(t, sess, "files"))
	home, err := c.RealPath(".")
	if err != nil || home != s.Channels.Home() {
		t.Fatalf("realpath . = %q %v, want %q", home, err, s.Channels.Home())
	}
	data := make([]byte, 3<<20)
	rand.Read(data)
	f, err := c.Create("big.bin")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := f.Write(data); err != nil {
		t.Fatal(err)
	}
	f.Close()
	if onDisk, _ := os.ReadFile(filepath.Join(home, "big.bin")); !bytes.Equal(onDisk, data) {
		t.Fatal("written file differs on disk")
	}
	r, err := c.Open(filepath.Join(home, "big.bin"))
	if err != nil {
		t.Fatal(err)
	}
	back, _ := io.ReadAll(r)
	r.Close()
	if !bytes.Equal(back, data) {
		t.Fatalf("read back %d bytes", len(back))
	}
	os.WriteFile(filepath.Join(home, "other"), []byte("x"), 0o644)
	if err := c.Rename("big.bin", "other"); err == nil {
		t.Fatal("plain rename overwrote an existing file")
	}
	if err := c.PosixRename("big.bin", "other"); err != nil {
		t.Fatalf("posix-rename: %v", err)
	}
	entries, err := c.ReadDir(".")
	if err != nil || len(entries) != 1 || entries[0].Name() != "other" {
		t.Fatalf("readdir %v %v", entries, err)
	}
}

func TestFilesReadOnlyTarget(t *testing.T) {
	s := start(t, nil)
	os.WriteFile(filepath.Join(s.Channels.Home(), "keep"), []byte("kept"), 0o644)
	sess := open(t, authorized(t, s), "readonly", []string{"files"}, nil)
	c := sftpOver(t, gateway(t, sess, "files"))
	if f, err := c.Open("keep"); err != nil {
		t.Fatal(err)
	} else {
		got, _ := io.ReadAll(f)
		f.Close()
		if string(got) != "kept" {
			t.Fatalf("read %q", got)
		}
	}
	// pkg/sftp 把 SSH_FX_PERMISSION_DENIED 换成 os.ErrPermission。
	if _, err := c.Create("new"); !errors.Is(err, os.ErrPermission) {
		t.Fatalf("create on a read-only target: %v", err)
	}
	if err := c.Remove("keep"); err == nil {
		t.Fatal("remove on a read-only target succeeded")
	}
}

func TestFilesConfinedToRoot(t *testing.T) {
	var root string
	s := start(t, func(c *Config) {
		root = filepath.Join(c.Channel.Home, "jail")
		os.Mkdir(root, 0o755)
		c.Channel.FilesRoot = root
	})
	os.WriteFile(filepath.Join(s.Channels.Home(), "secret"), []byte("no"), 0o644)
	os.Symlink(s.Channels.Home(), filepath.Join(root, "escape"))
	sess := open(t, authorized(t, s), "shell", []string{"files"}, nil)
	c := sftpOver(t, gateway(t, sess, "files"))
	if _, err := c.Stat(filepath.Join(root, "..", "secret")); err == nil {
		t.Fatal("reached a file above the root")
	}
	if _, err := c.Stat(filepath.Join(root, "escape", "secret")); err == nil {
		t.Fatal("a symlink led out of the root")
	}
	if f, err := c.Create(filepath.Join(root, "inside")); err != nil {
		t.Fatalf("inside the root: %v", err)
	} else {
		f.Close()
	}
}
