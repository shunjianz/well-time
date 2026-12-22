// Package log 提供结构化日志。日志里不出现密钥、明文与请求体（R3）。
package log

import (
	"io"
	"log/slog"
	"strings"
)

// New 按环境构造 logger：生产输出 JSON，开发输出便于阅读的文本。
func New(w io.Writer, env string, level string) *slog.Logger {
	lvl := slog.LevelInfo
	switch strings.ToLower(level) {
	case "debug":
		lvl = slog.LevelDebug
	case "warn":
		lvl = slog.LevelWarn
	case "error":
		lvl = slog.LevelError
	}
	opts := &slog.HandlerOptions{Level: lvl}
	var h slog.Handler
	if env == "prod" {
		h = slog.NewJSONHandler(w, opts)
	} else {
		h = slog.NewTextHandler(w, opts)
	}
	return slog.New(h).With(slog.String("service", "well-time"))
}
