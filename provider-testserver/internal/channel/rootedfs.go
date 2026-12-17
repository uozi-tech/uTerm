package channel

import (
	"io"
	"os"
	"path"
	"path/filepath"
	"strings"

	"github.com/pkg/sftp"
)

// rootedFS 是进程内 SFTP 服务的文件系统：所有路径限定在 root 之下（root 为空时不限），
// 只读时改动类的请求一律 SSH_FX_PERMISSION_DENIED（11 节）。
type rootedFS struct {
	root     string
	readOnly bool
	home     string
}

func newRootedFS(root, home string, readOnly bool) sftp.Handlers {
	fs := &rootedFS{root: root, readOnly: readOnly, home: home}
	return sftp.Handlers{FileGet: fs, FilePut: fs, FileCmd: fs, FileList: fs}
}

// within 判断 p 是否在 root 之下（含 root 本身），只看字面。
func within(root, p string) bool {
	root, p = filepath.Clean(root), filepath.Clean(p)
	return p == root || strings.HasPrefix(p, strings.TrimSuffix(root, "/")+"/")
}

// resolve 核对路径在根目录之下：先看字面，再顺着符号链接看真正落在哪（不存在的部分看它最近的存在的上级）。
func (fs *rootedFS) resolve(p string) (string, error) {
	p = filepath.Clean(p)
	if fs.root == "" {
		return p, nil
	}
	if !within(fs.root, p) {
		return "", sftp.ErrSSHFxPermissionDenied
	}
	realRoot, err := filepath.EvalSymlinks(fs.root)
	if err != nil {
		return "", err
	}
	probe := p
	for {
		real, err := filepath.EvalSymlinks(probe)
		if err == nil {
			if !within(realRoot, real) {
				return "", sftp.ErrSSHFxPermissionDenied
			}
			return p, nil
		}
		parent := filepath.Dir(probe)
		if parent == probe {
			return "", err
		}
		probe = parent
	}
}

func (fs *rootedFS) writable(p string) (string, error) {
	if fs.readOnly {
		return "", sftp.ErrSSHFxPermissionDenied
	}
	return fs.resolve(p)
}

func (fs *rootedFS) Fileread(r *sftp.Request) (io.ReaderAt, error) {
	p, err := fs.resolve(r.Filepath)
	if err != nil {
		return nil, err
	}
	return os.Open(p)
}

func (fs *rootedFS) Filewrite(r *sftp.Request) (io.WriterAt, error) {
	return fs.OpenFile(r)
}

// OpenFile 让同一个句柄既能读又能写（sftp.OpenFileWriter）。
func (fs *rootedFS) OpenFile(r *sftp.Request) (sftp.WriterAtReaderAt, error) {
	p, err := fs.writable(r.Filepath)
	if err != nil {
		return nil, err
	}
	flags := r.Pflags()
	mode := os.O_WRONLY
	if flags.Read {
		mode = os.O_RDWR
	}
	if flags.Creat {
		mode |= os.O_CREATE
	}
	if flags.Trunc {
		mode |= os.O_TRUNC
	}
	if flags.Excl {
		mode |= os.O_EXCL
	}
	// 不用 O_APPEND：请求服务按偏移 WriteAt，两者冲突。
	return os.OpenFile(p, mode, 0o644)
}

func (fs *rootedFS) Filecmd(r *sftp.Request) error {
	p, err := fs.writable(r.Filepath)
	if err != nil {
		return err
	}
	switch r.Method {
	case "Setstat":
		return fs.setstat(p, r)
	case "Rename":
		target, err := fs.writable(r.Target)
		if err != nil {
			return err
		}
		// 标准的 RENAME 不覆盖已有的文件；要覆盖用 posix-rename。
		if _, err := os.Lstat(target); err == nil {
			return sftp.ErrSSHFxFailure
		}
		return os.Rename(p, target)
	case "Rmdir":
		return os.Remove(p)
	case "Remove":
		if info, err := os.Lstat(p); err == nil && info.IsDir() {
			return sftp.ErrSSHFxFailure
		}
		return os.Remove(p)
	case "Mkdir":
		return os.Mkdir(p, 0o755)
	case "Link":
		target, err := fs.writable(r.Target)
		if err != nil {
			return err
		}
		return os.Link(p, target)
	case "Symlink":
		// pkg/sftp 里 Filepath 是链接指向的目标，Target 是链接本身的路径。
		link, err := fs.writable(r.Target)
		if err != nil {
			return err
		}
		return os.Symlink(r.Filepath, link)
	}
	return sftp.ErrSSHFxOpUnsupported
}

// PosixRename 是 posix-rename@openssh.com：覆盖已有的目标。
func (fs *rootedFS) PosixRename(r *sftp.Request) error {
	from, err := fs.writable(r.Filepath)
	if err != nil {
		return err
	}
	to, err := fs.writable(r.Target)
	if err != nil {
		return err
	}
	return os.Rename(from, to)
}

func (fs *rootedFS) setstat(p string, r *sftp.Request) error {
	attrs, flags := r.Attributes(), r.AttrFlags()
	if flags.Size {
		if err := os.Truncate(p, int64(attrs.Size)); err != nil {
			return err
		}
	}
	if flags.Permissions {
		if err := os.Chmod(p, attrs.FileMode().Perm()); err != nil {
			return err
		}
	}
	if flags.Acmodtime {
		if err := os.Chtimes(p, attrs.AccessTime(), attrs.ModTime()); err != nil {
			return err
		}
	}
	if flags.UidGid {
		if err := os.Chown(p, int(attrs.UID), int(attrs.GID)); err != nil {
			return err
		}
	}
	return nil
}

func (fs *rootedFS) Filelist(r *sftp.Request) (sftp.ListerAt, error) {
	p, err := fs.resolve(r.Filepath)
	if err != nil {
		return nil, err
	}
	switch r.Method {
	case "List":
		entries, err := os.ReadDir(p)
		if err != nil {
			return nil, err
		}
		infos := make([]os.FileInfo, 0, len(entries))
		for _, entry := range entries {
			if info, err := entry.Info(); err == nil {
				infos = append(infos, info)
			}
		}
		return listerAt(infos), nil
	case "Stat":
		info, err := os.Stat(p)
		if err != nil {
			return nil, err
		}
		return listerAt{info}, nil
	}
	return nil, sftp.ErrSSHFxOpUnsupported
}

func (fs *rootedFS) Lstat(r *sftp.Request) (sftp.ListerAt, error) {
	p, err := fs.resolve(r.Filepath)
	if err != nil {
		return nil, err
	}
	info, err := os.Lstat(p)
	if err != nil {
		return nil, err
	}
	return listerAt{info}, nil
}

func (fs *rootedFS) Readlink(p string) (string, error) {
	resolved, err := fs.resolve(p)
	if err != nil {
		return "", err
	}
	return os.Readlink(resolved)
}

// RealPath 把相对路径接在主目录后面（11 节：REALPATH "." 是主目录的绝对路径）。
func (fs *rootedFS) RealPath(p string) (string, error) {
	if !path.IsAbs(p) {
		p = path.Join(fs.home, p)
	}
	return fs.resolve(path.Clean(p))
}

type listerAt []os.FileInfo

func (l listerAt) ListAt(out []os.FileInfo, offset int64) (int, error) {
	if offset >= int64(len(l)) {
		return 0, io.EOF
	}
	n := copy(out, l[offset:])
	if n < len(out) {
		return n, io.EOF
	}
	return n, nil
}
