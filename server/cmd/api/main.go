// api 进程：对外 HTTP 接口。
//
// Phase 0 只提供骨架能力：统一响应外壳、统一错误码、健康检查与优雅退出。
// 业务接口（登录、上传、素材、相册……）按 ARCHITECTURE 附录 E.2 的顺序逐步接入。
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
	"github.com/go-chi/chi/v5/middleware"

	"github.com/well-time/well-time/server/internal/platform/config"
	"github.com/well-time/well-time/server/internal/platform/httpkit"
	"github.com/well-time/well-time/server/internal/platform/log"
	"github.com/well-time/well-time/server/internal/platform/pg"
)

func main() {
	if err := run(); err != nil {
		fmt.Fprintf(os.Stderr, "api 启动失败: %v\n", err)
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

	r := chi.NewRouter()
	r.Use(middleware.RealIP)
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
		httpkit.WriteData(w, http.StatusOK, map[string]any{
			"status": "ok",
			"env":    string(cfg.Env),
		})
	})

	// /v1 下的业务路由在 Phase 0-3 起接入；在此之前没有任何可匿名访问的业务接口。
	r.Route("/v1", func(r chi.Router) {})

	srv := &http.Server{
		Addr:              cfg.HTTPAddr,
		Handler:           r,
		ReadHeaderTimeout: 5 * time.Second,
		ReadTimeout:       30 * time.Second,
		WriteTimeout:      60 * time.Second,
		IdleTimeout:       120 * time.Second,
	}

	errCh := make(chan error, 1)
	go func() {
		logger.Info("api 已启动", slog.String("addr", cfg.HTTPAddr), slog.String("env", string(cfg.Env)))
		if err := srv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			errCh <- err
		}
	}()

	select {
	case <-ctx.Done():
		logger.Info("收到退出信号，开始优雅关闭")
	case err := <-errCh:
		return err
	}

	shutdownCtx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	if err := srv.Shutdown(shutdownCtx); err != nil {
		return fmt.Errorf("关闭 HTTP 服务: %w", err)
	}
	logger.Info("api 已退出")
	return nil
}
