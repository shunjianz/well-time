// admin 进程：控制面（内网 + 堡垒机 + 2FA）。只做元数据与工单，无内容视图能力（R1）。
//
// Phase 0 只落进程骨架：健康检查 + 优雅退出，不暴露任何管理接口。
package main

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/go-chi/chi/v5"

	"github.com/well-time/well-time/server/internal/platform/config"
	"github.com/well-time/well-time/server/internal/platform/httpkit"
	"github.com/well-time/well-time/server/internal/platform/log"
	"github.com/well-time/well-time/server/internal/platform/pg"
)

func main() {
	if err := run(); err != nil {
		fmt.Fprintf(os.Stderr, "admin 启动失败: %v\n", err)
		os.Exit(1)
	}
}

func run() error {
	cfg, err := config.Load()
	if err != nil {
		return err
	}
	logger := log.New(os.Stdout, string(cfg.Env), os.Getenv("WT_LOG_LEVEL"))
	slog.SetDefault(logger)

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	pool, err := pg.NewPool(ctx, cfg.DatabaseURL.Reveal())
	if err != nil {
		return err
	}
	defer pool.Close()

	addr := os.Getenv("WT_ADMIN_ADDR")
	if addr == "" {
		addr = "127.0.0.1:8081"
	}

	r := chi.NewRouter()
	r.Use(httpkit.RequestID)
	r.Use(httpkit.Recoverer)
	r.Use(httpkit.AccessLog(logger))
	r.Get("/healthz", func(w http.ResponseWriter, req *http.Request) {
		pingCtx, cancel := context.WithTimeout(req.Context(), 3*time.Second)
		defer cancel()
		if err := pool.Ping(pingCtx); err != nil {
			httpkit.WriteError(w, req, httpkit.NewError("INTERNAL", err))
			return
		}
		httpkit.WriteData(w, http.StatusOK, map[string]any{"status": "ok"})
	})

	srv := &http.Server{
		Addr:              addr,
		Handler:           r,
		ReadHeaderTimeout: 5 * time.Second,
		ReadTimeout:       30 * time.Second,
		WriteTimeout:      60 * time.Second,
	}
	go func() {
		logger.Info("admin 已启动", slog.String("addr", addr))
		_ = srv.ListenAndServe()
	}()

	<-ctx.Done()
	shutdownCtx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	if err := srv.Shutdown(shutdownCtx); err != nil && !errors.Is(err, http.ErrServerClosed) {
		return fmt.Errorf("关闭 admin: %w", err)
	}
	return nil
}
