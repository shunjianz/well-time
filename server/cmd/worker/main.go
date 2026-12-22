// worker 进程：消费 jobs 表（MVP 用 PG outbox + 轮询代替 MQ，§4.3）。
//
// Phase 0 只落进程骨架与退出协议；具体任务（回收站到期清理、对象回收、导出打包）
// 按 ARCHITECTURE 附录 E.2 在后续步骤注册。这里不注册任何处理器，也就不做任何"假动作"。
package main

import (
	"context"
	"fmt"
	"log/slog"
	"os"
	"os/signal"
	"syscall"

	"github.com/well-time/well-time/server/internal/platform/config"
	"github.com/well-time/well-time/server/internal/platform/log"
	"github.com/well-time/well-time/server/internal/platform/pg"
)

func main() {
	if err := run(); err != nil {
		fmt.Fprintf(os.Stderr, "worker 启动失败: %v\n", err)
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

	logger.Info("worker 已启动", slog.String("env", string(cfg.Env)),
		slog.String("registered_jobs", "none"))
	<-ctx.Done()
	logger.Info("worker 已退出")
	return nil
}
