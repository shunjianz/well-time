// api 进程：对外 HTTP 接口。
//
// 已接入（Phase 0-5）：账号与密钥自举、上传主链、云图库读取（列表/用量/增量同步/批量下载地址）。
// 其余接口按 ARCHITECTURE 附录 E.2 的顺序逐步接入。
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

	"github.com/well-time/well-time/server/db/gen"
	"github.com/well-time/well-time/server/internal/albums"
	"github.com/well-time/well-time/server/internal/auth"
	"github.com/well-time/well-time/server/internal/keys"
	"github.com/well-time/well-time/server/internal/library"
	"github.com/well-time/well-time/server/internal/platform/config"
	"github.com/well-time/well-time/server/internal/platform/httpkit"
	"github.com/well-time/well-time/server/internal/platform/kms"
	"github.com/well-time/well-time/server/internal/platform/log"
	"github.com/well-time/well-time/server/internal/platform/pg"
	"github.com/well-time/well-time/server/internal/platform/ratelimit"
	"github.com/well-time/well-time/server/internal/platform/redisx"
	"github.com/well-time/well-time/server/internal/platform/storefactory"
	"github.com/well-time/well-time/server/internal/upload"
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
	queries := dbgen.New(pool)

	// 密钥注入：缺任何一把都直接失败，绝不带着空密钥启动。
	seed, err := cfg.JWTEd25519Seed.Bytes(32, "WT_JWT_ED25519_SEED")
	if err != nil {
		return err
	}
	phoneKey, err := cfg.PhoneHMACKey.Bytes(32, "WT_PHONE_HMAC_KEY")
	if err != nil {
		return err
	}
	ipPepper, err := cfg.IPHashPepper.Bytes(32, "WT_IP_HASH_PEPPER")
	if err != nil {
		return err
	}
	phoneEncKey, err := cfg.PhoneEncKey.Bytes(32, "WT_PHONE_ENC_KEY")
	if err != nil {
		return err
	}
	phoneCipher, err := kms.NewLocal(phoneEncKey)
	if err != nil {
		return err
	}

	// 限流：有 Redis 用共享计数，没有则退化为单进程（本地/测试）。
	var limiter ratelimit.Limiter = ratelimit.NewMemory()
	redisClient, err := redisx.New(ctx, cfg.RedisURL)
	if err != nil {
		return err
	}
	if redisClient != nil {
		defer func() { _ = redisClient.Close() }()
		limiter = ratelimit.NewRedis(redisClient)
		logger.Info("限流使用 Redis 共享计数")
	} else {
		logger.Warn("未配置 REDIS_URL，限流退化为单进程内存计数（仅适用于本地开发）")
	}

	// 短信通道：Phase 0 只有本地通道；生产环境必须接入合规供应商，否则不允许启动。
	if cfg.IsProd() {
		return errors.New("生产环境尚未接入短信通道（Phase 0 只提供本地日志通道），请先接入合规供应商")
	}
	var sender auth.SMSSender = auth.LogSender{Logger: logger}
	if cfg.DevSMSFixedCode != "" {
		logger.Warn("WT_DEV_SMS_FIXED_CODE 已生效：验证码固定，仅限本地联调")
	}

	tokens, err := auth.NewTokenIssuer(seed, cfg.AccessTokenTTL)
	if err != nil {
		return err
	}
	var wechat auth.WechatProvider
	if w := auth.NewWechat(cfg.WechatAppID, cfg.WechatAppSecret.Reveal()); w != nil {
		wechat = w
	} else {
		logger.Warn("未配置微信开放平台凭据，微信登录不可用")
	}

	authSvc, err := auth.NewService(auth.Deps{
		Pool:            pool,
		Queries:         queries,
		Limiter:         limiter,
		Tokens:          tokens,
		Sender:          sender,
		Wechat:          wechat,
		PhoneCipher:     phoneCipher,
		PhoneKey:        phoneKey,
		IPPepper:        ipPepper,
		RefreshTTL:      cfg.RefreshTokenTTL,
		DevSMSFixedCode: cfg.DevSMSFixedCode,
	})
	if err != nil {
		return err
	}
	keysSvc := keys.NewService(queries)

	// 对象存储：生产走 S3，本地/测试走本地目录（并挂一条临时直传路由）。
	objectStore, localStore, err := storefactory.Build(cfg, ipPepper)
	if err != nil {
		return err
	}
	// 相册先于上传构造：签名 URL 的相册口令闸门由相册服务实现（§8.16.2 P1-15）。
	albumsSvc, err := albums.NewService(albums.Deps{
		Pool: pool, Queries: queries, PhoneKey: phoneKey,
		Limiter: limiter, AuditPepper: ipPepper,
	})
	if err != nil {
		return err
	}
	uploadSvc, err := upload.NewService(upload.Deps{
		Pool: pool, Queries: queries, Store: objectStore, Limiter: limiter,
		AlbumGate: albumsSvc,
	})
	if err != nil {
		return err
	}
	librarySvc, err := library.NewService(library.Deps{Pool: pool, Queries: queries})
	if err != nil {
		return err
	}
	if localStore != nil {
		logger.Warn("使用本地对象存储（仅 dev/test）", slog.String("root", cfg.ObjectRoot))
	}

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
		httpkit.WriteData(w, http.StatusOK, map[string]any{"status": "ok", "env": string(cfg.Env)})
	})

	r.Route("/v1", func(r chi.Router) {
		auth.NewHTTP(authSvc).Routes(r)
		keys.NewHTTP(keysSvc, authSvc.RequireUser).Routes(r)
		upload.NewHTTP(uploadSvc, authSvc.RequireUser).Routes(r)
		library.NewHTTP(librarySvc, authSvc.RequireUser).Routes(r)
		albums.NewHTTP(albumsSvc, authSvc.RequireUser).Routes(r)
		if localStore != nil {
			upload.NewDevObjects(localStore).Routes(r)
		}
	})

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
