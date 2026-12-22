// migrate 进程：应用/回滚数据库迁移。
//
// 用法：
//
//	go run ./cmd/migrate -up          # 应用到最新
//	go run ./cmd/migrate -down        # 全部回滚（仅本地/CI）
//	go run ./cmd/migrate -version     # 查看当前版本
//	go run ./cmd/migrate -steps=-1    # 回滚一步
package main

import (
	"context"
	"flag"
	"fmt"
	"os"

	"github.com/well-time/well-time/server/db"
	"github.com/well-time/well-time/server/internal/platform/config"
)

func main() {
	var (
		up      = flag.Bool("up", false, "应用到最新版本")
		down    = flag.Bool("down", false, "回滚全部迁移（仅本地/CI）")
		version = flag.Bool("version", false, "打印当前版本")
		steps   = flag.Int("steps", 0, "迁移步数（正数前进，负数回退）")
	)
	flag.Parse()

	cfg, err := config.Load()
	if err != nil {
		fail(err)
	}
	ctx := context.Background()
	url := cfg.DatabaseURL.Reveal()

	switch {
	case *up:
		if err := db.Up(ctx, url); err != nil {
			fail(err)
		}
		fmt.Println("迁移已应用至最新版本")
	case *down:
		if err := db.Down(ctx, url); err != nil {
			fail(err)
		}
		fmt.Println("迁移已全部回滚")
	case *version:
		v, dirty, err := db.Version(ctx, url)
		if err != nil {
			fail(err)
		}
		fmt.Printf("version=%d dirty=%v\n", v, dirty)
	case *steps != 0:
		if err := db.Steps(ctx, url, *steps); err != nil {
			fail(err)
		}
		fmt.Printf("已迁移 %d 步\n", *steps)
	default:
		flag.Usage()
		os.Exit(2)
	}
}

func fail(err error) {
	fmt.Fprintf(os.Stderr, "迁移失败: %v\n", err)
	os.Exit(1)
}
