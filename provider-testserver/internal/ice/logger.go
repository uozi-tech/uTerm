package ice

import (
	"fmt"

	"github.com/pion/logging"
)

// pionLogger 把 pion 的日志接到 Config.Logf：只转 Warn 与 Error（pion 的 Info 以下太吵，而且带着地址）。
// Logf 为 nil 时一律不记，不会像 pion 默认那样往 stderr 写。
type pionLogger struct {
	scope string
	logf  func(format string, args ...any)
}

func (p pionLogger) NewLogger(scope string) logging.LeveledLogger {
	return pionLogger{scope: scope, logf: p.logf}
}

func (p pionLogger) emit(level, text string) {
	if p.logf != nil {
		p.logf("ice/%s %s: %s", p.scope, level, text)
	}
}

func (pionLogger) Trace(string)          {}
func (pionLogger) Tracef(string, ...any) {}
func (pionLogger) Debug(string)          {}
func (pionLogger) Debugf(string, ...any) {}
func (pionLogger) Info(string)           {}
func (pionLogger) Infof(string, ...any)  {}
func (p pionLogger) Warn(msg string)     { p.emit("warn", msg) }
func (p pionLogger) Warnf(f string, a ...any) {
	p.emit("warn", fmt.Sprintf(f, a...))
}
func (p pionLogger) Error(msg string) { p.emit("error", msg) }
func (p pionLogger) Errorf(f string, a ...any) {
	p.emit("error", fmt.Sprintf(f, a...))
}
