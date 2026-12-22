// worker 进程：消费 jobs 表（MVP 用 PG outbox + 轮询代替 MQ，§4.3）。
//
// Phase 0-4 注册两个任务：verify_asset（对象与台账复核）、purge_asset（回收站到期彻底删除）。
package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"log/slog"
	"os"
	"os/signal"
	"syscall"
	"time"

	dbgen "github.com/well-time/well-time/server/db/gen"
	"github.com/well-time/well-time/server/internal/jobs"
	"github.com/well-time/well-time/server/internal/platform/config"
	"github.com/well-time/well-time/server/internal/platform/log"
	"github.com/well-time/well-time/server/internal/platform/pg"
	"github.com/well-time/well-time/server/internal/platform/storefactory"
)

func main() {
	if err := run(); err != nil {
		fmt.Fprintf(os.Stderr, "worker 启动失败: %v\n", err)
		os.Exit(1)
	}
}

func run() error {
	once := flag.Bool("once", false, "只跑一轮任务后退出（本地验收用）")
	interval := flag.Duration("interval", 5*time.Second, "轮询间隔")
	flag.Parse()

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

	ipPepper, err := cfg.IPHashPepper.Bytes(32, "WT_IP_HASH_PEPPER")
	if err != nil {
		return err
	}
	store, _, err := storefactory.Build(cfg, ipPepper)
	if err != nil {
		return err
	}
	who, err := os.Hostname()
	if err != nil || who == "" {
		who = "worker"
	}
	runner := jobs.New(pool, dbgen.New(pool), store, who)

	if *once {
		n, err := runner.RunBatch(ctx, 100)
		if err != nil {
			return err
		}
		logger.Info("worker 单轮结束", slog.Int("handled", n))
		return nil
	}

	logger.Info("worker 已启动", slog.String("env", string(cfg.Env)),
		slog.String("registered_jobs", "verify_asset,purge_asset,purge_album"))
	ticker := time.NewTicker(*interval)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			logger.Info("worker 已退出")
			return nil
		case <-ticker.C:
			if _, err := runner.EnqueueDuePurges(ctx, 50); err != nil && !errors.Is(err, context.Canceled) {
				logger.Error("扫描到期素材失败", slog.String("err", err.Error()))
			}
			// 相册回收站 30 天（素材 60 天），到期只删相册行与引用。
			if _, err := runner.EnqueueDueAlbumPurges(ctx, 50); err != nil && !errors.Is(err, context.Canceled) {
				logger.Error("扫描到期相册失败", slog.String("err", err.Error()))
			}
			if _, err := runner.RunBatch(ctx, 50); err != nil && !errors.Is(err, context.Canceled) {
				logger.Error("执行任务失败", slog.String("err", err.Error()))
			}
		}
	}
}
